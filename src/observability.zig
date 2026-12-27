//! Owner-local lifecycle data. Only an explicit snapshot copies the route rows.
const std = @import("std");
const Config = @import("config.zig").Config;
const Connection = @import("connection.zig").Connection;
const Counters = @import("counters.zig").Counters;
const Admission = @import("admission.zig").Admission;
const logging = @import("log.zig");

/// Dispatch intervals, including time spent waiting. Null means never reached.
pub const Setup = struct {
    hello_ms: u64,
    connect_ms: ?u64,
    prefix_ms: ?u64,
    staging_ms: u64,

    pub fn measure(conn: *const Connection, end: u64) Setup {
        const phase = conn.phase();
        const dialed = phase != .hello;
        const connected = dialed and phase != .connect;
        const selected = if (dialed) conn.selected_ms else end;
        const established = if (connected) conn.entered_ms else end;
        return .{
            .hello_ms = selected -| conn.accepted_ms,
            .connect_ms = if (dialed) established -| selected else null,
            .prefix_ms = if (connected) end -| established else null,
            .staging_ms = end -| conn.accepted_ms,
        };
    }
};

const Timing = struct {
    samples: u64 = 0,
    total_ms: u64 = 0,
    max_ms: u64 = 0,
    incomplete: u64 = 0,

    fn record(self: *Timing, ms: u64, finished: bool) void {
        self.samples +%= 1;
        self.total_ms +%= ms;
        self.max_ms = @max(self.max_ms, ms);
        self.incomplete +%= @intFromBool(!finished);
    }

    fn merge(self: *Timing, other: Timing) void {
        self.samples +%= other.samples;
        self.total_ms +%= other.total_ms;
        self.max_ms = @max(self.max_ms, other.max_ms);
        self.incomplete +%= other.incomplete;
    }
};

const Timings = struct {
    hello: Timing = .{},
    connect: Timing = .{},
    prefix: Timing = .{},
    staging: Timing = .{},
};

const Rejections = struct {
    connection_capacity: u64 = 0,
    handshake_capacity: u64 = 0,
    admission_paced: u64 = 0,
    ip_connections: u64 = 0,
    ip_handshakes: u64 = 0,
    ip_rate: u64 = 0,
    ip_table_full: u64 = 0,
    socket_setup: u64 = 0,
    metadata_failed: u64 = 0,
    epoll_pressure: u64 = 0,
};

pub const Disconnects = struct {
    connection_resets: u64 = 0,
    broken_pipes: u64 = 0,

    pub fn any(self: Disconnects) bool {
        return self.connection_resets != 0 or self.broken_pipes != 0;
    }
};

pub const RouteStats = struct {
    selected: u64 = 0,
    active: u64 = 0,
    connect_failures: u64 = 0,
    connect_timeouts: u64 = 0,
    prefix_complete: u64 = 0,
};

pub const Details = struct {
    admission: Admission,
    connecting: u32 = 0,
    prefix: u32 = 0,
    rejections: Rejections = .{},
    backend_disconnects: Disconnects = .{},
    timings: Timings = .{},
    routes: []RouteStats,

    pub fn reject(self: *Details, kind: logging.Warning) void {
        inline for (@typeInfo(Rejections).@"struct".field_names) |name| {
            if (kind == @field(logging.Warning, name)) {
                @field(self.rejections, name) +%= 1;
                return;
            }
        }
        unreachable;
    }

    /// Called once at drop, before filtering logs. The original cause totals
    /// already include both sockets, so only the backend subset needs storage.
    pub fn recordIoFailure(self: *Details, detail: @import("connection.zig").IoFailure) void {
        if (detail.side != .backend or detail.failure != .errno) return;
        switch (detail.failure.errno) {
            .CONNRESET => self.backend_disconnects.connection_resets +%= 1,
            .PIPE => self.backend_disconnects.broken_pipes +%= 1,
            else => {},
        }
    }

    /// Run only when the reconciled phase changes or the slot closes.
    /// An entire dial, prefix and close can fit in the very first dispatch.
    pub fn transition(self: *Details, conn: *const Connection, old: ?logging.Phase, next: ?logging.Phase) void {
        if (old == .connect) self.connecting -= 1;
        if (old == .prefix) self.prefix -= 1;
        if (next == .connect) self.connecting += 1;
        if (next == .prefix) self.prefix += 1;

        const row = if (conn.route) |route|
            &self.routes[route.index]
        else if (conn.fallback)
            &self.routes[self.routes.len - 1]
        else
            return;
        if (old == null or old == .hello) {
            row.selected +%= 1;
            row.active += 1;
        }
        if (old != .relay and conn.stage == null) row.prefix_complete +%= 1;
        if (next == null) {
            row.active -= 1;
            if (conn.reason == .connect_failed) row.connect_failures +%= 1;
            if (conn.reason == .timeout and conn.closed_phase == .connect) row.connect_timeouts +%= 1;
        }
    }

    pub fn returned(self: *Details, times: Setup, drained: bool) void {
        self.timings.hello.record(times.hello_ms, times.connect_ms != null);
        if (times.connect_ms) |ms| self.timings.connect.record(ms, times.prefix_ms != null);
        if (times.prefix_ms) |ms| self.timings.prefix.record(ms, drained);
        self.timings.staging.record(times.staging_ms, drained);
    }

    /// The controller owns the destination slice through join, independently
    /// of Server teardown. The mailbox generation publishes both parts.
    pub fn copyTo(self: *const Details, dest: *Details) void {
        const rows = dest.routes;
        @memcpy(rows, self.routes);
        dest.* = self.*;
        dest.routes = rows;
    }
};

pub const Owner = struct {
    active: u64,
    details: *const Details,
};

fn sum(target: anytype, source: @TypeOf(target.*)) void {
    inline for (@typeInfo(@TypeOf(source)).@"struct".field_names) |name| @field(target, name) +%= @field(source, name);
}

/// Read only owner-local data or acquired copies. Peaks from different owners
/// need not coincide. Totals and maxima of elapsed times do compose.
pub fn snapshot(log: *const logging.Logger, config: *const Config, counts: *const Counters, owners: []const Owner) void {
    var rejections: Rejections = .{};
    var backend_disconnects: Disconnects = .{};
    var timings: Timings = .{};
    var staged: u32 = 0;
    var pressured: u32 = 0;
    for (owners, 0..) |owner, i| {
        const d = owner.details;
        const a = &d.admission;
        const pressure = a.next_ms != null;
        const mode: []const u8 = if (!a.enabled) "disabled" else if (pressure) "pressure" else "normal";
        const share = @import("worker_control.zig").share;
        const raw = config.raw.value;
        log.snapshotDetail("pool_stats", .{
            .worker = i,
            .connections = owner.active,
            .peak_connections = a.peak_connections,
            .max_connections = share(raw.max_connections, raw.workers, @intCast(i)),
            .handshakes = a.staged,
            .peak_handshakes = a.peak_handshakes,
            .max_handshakes = share(raw.max_handshakes, raw.workers, @intCast(i)),
            .hello = a.staged - d.connecting - d.prefix,
            .connecting = d.connecting,
            .prefix = d.prefix,
            .adaptive = mode,
            .pressure_entries = a.pressure_entries,
            .pressure_exits = a.pressure_entries -% @intFromBool(pressure),
        });
        staged += a.staged;
        pressured += @intFromBool(pressure);
        sum(&rejections, d.rejections);
        sum(&backend_disconnects, d.backend_disconnects);
        inline for (@typeInfo(Timings).@"struct".field_names) |name| @field(timings, name).merge(@field(d.timings, name));
    }
    if (owners.len > 1) log.snapshotDetail("pool_totals", .{ .handshakes = staged, .workers_under_pressure = pressured });
    log.snapshotDetail("rejection_stats", rejections);
    inline for (@typeInfo(Timings).@"struct".field_names) |name| {
        const t = @field(timings, name);
        log.snapshotDetail("timing_stats", .{ .stage = @as([]const u8, name), .samples = t.samples, .total_ms = t.total_ms, .max_ms = t.max_ms, .incomplete = t.incomplete });
    }
    for (0..config.destinationCount()) |i| {
        var row: RouteStats = .{};
        for (owners) |owner| sum(&row, owner.details.routes[i]);
        if (row.selected == 0 and row.active == 0) continue;
        // '@' cannot occur in a configured name, even the valid SNI "fallback".
        const label: []const u8 = if (i < config.routes.len) config.routes[i].name.slice() else "@fallback";
        log.snapshotDetail("route_stats", .{
            .route = label,
            .selected = row.selected,
            .active = row.active,
            .connect_failures = row.connect_failures,
            .connect_timeouts = row.connect_timeouts,
            .prefix_complete = row.prefix_complete,
        });
    }
    log.snapshot(counts, backend_disconnects);
}

test "explicit copies own route rows and preserve timing peaks across generations" {
    var rows = [_]RouteStats{ .{ .selected = 2, .active = 1 }, .{ .selected = 1, .connect_failures = 1 } };
    var live: Details = .{ .admission = Admission.init(32, 4, true), .routes = &rows };
    live.admission.acquired(1, 0);
    live.recordIoFailure(.{ .side = .backend, .operation = .socket_error, .failure = .{ .errno = .CONNRESET } });
    inline for (@typeInfo(Rejections).@"struct".field_names) |name| live.reject(@field(logging.Warning, name));
    live.returned(.{ .hello_ms = 9, .connect_ms = 0, .prefix_ms = 4, .staging_ms = 13 }, true);
    var storage: [2]RouteStats = undefined;
    var copy: Details = .{ .admission = undefined, .routes = &storage };
    live.copyTo(&copy);
    live.routes[0].active = 0;
    live.recordIoFailure(.{ .side = .backend, .operation = .shutdown, .failure = .{ .errno = .PIPE } });
    live.reject(.ip_table_full);
    live.admission.released(0, true);
    live.returned(.{ .hello_ms = 5, .connect_ms = null, .prefix_ms = null, .staging_ms = 5 }, false);
    try std.testing.expectEqual(@as(u64, 1), copy.routes[0].active);
    try std.testing.expectEqual(@as(u64, 1), copy.backend_disconnects.connection_resets);
    try std.testing.expectEqual(@as(u64, 0), copy.backend_disconnects.broken_pipes);
    try std.testing.expectEqual(@as(u32, 1), copy.admission.staged);
    inline for (@typeInfo(Rejections).@"struct".field_names) |name| try std.testing.expectEqual(@as(u64, 1), @field(copy.rejections, name));
    var combined = copy.timings.staging;
    combined.merge(live.timings.staging);
    try std.testing.expectEqual(@as(u64, 3), combined.samples);
    try std.testing.expectEqual(@as(u64, 31), combined.total_ms);
    try std.testing.expectEqual(@as(u64, 13), combined.max_ms);
    try std.testing.expectEqual(@as(u64, 1), combined.incomplete);
    live.copyTo(&copy);
    try std.testing.expectEqual(@as(u64, 0), copy.routes[0].active);
    try std.testing.expectEqual(@as(u64, 1), copy.backend_disconnects.broken_pipes);
    try std.testing.expectEqual(@as(u64, 2), copy.rejections.ip_table_full);
    try std.testing.expectEqual(@as(u64, 1), copy.timings.connect.samples);
}
