//! Single-owner, fixed-buffer stderr logging. No packet or payload logging.
const std = @import("std");
const linux = std.os.linux;
const counters_mod = @import("counters.zig");
const Counters = counters_mod.Counters;
const observations = @import("observability.zig");
const outcome = @import("io_result.zig");

pub const Level = enum(u8) { none, @"error", warn, info, debug };
pub const Format = enum { text, json };
const message_capacity = 768;
const line_capacity = 4800;

pub const Bytes = struct {
    value: u64,
    two_decimals: bool = false,
    spaced: bool = false,

    pub fn total(n: u64) Bytes {
        return .{ .value = n, .two_decimals = true, .spaced = true };
    }

    pub fn format(self: Bytes, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const units = [_][]const u8{ "B", "KiB", "MiB", "GiB", "TiB", "PiB", "EiB" };
        var unit: usize = 0;
        var divisor: u64 = 1;
        while (unit < units.len - 1 and self.value / divisor >= 1024) : (unit += 1) divisor *= 1024;
        const space: []const u8 = if (self.spaced) " " else "";
        if (unit == 0) return writer.print("{d}{s}B", .{ self.value, space });
        if (self.two_decimals) {
            const fraction: u64 = @intCast(@as(u128, self.value % divisor) * 100 / divisor);
            try writer.print("{d}.{d:0>2}{s}{s}", .{ self.value / divisor, fraction, space, units[unit] });
        } else {
            const fraction: u64 = @intCast(@as(u128, self.value % divisor) * 10 / divisor);
            try writer.print("{d}.{d}{s}", .{ self.value / divisor, fraction, units[unit] });
        }
    }
};

const Seconds = struct {
    ms: u64,

    pub fn format(self: Seconds, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.ms % 1000 == 0) return writer.print("{d}", .{self.ms / 1000});
        try writer.print("{d}.{d:0>3}", .{ self.ms / 1000, self.ms % 1000 });
    }
};

const Rate = struct {
    bytes: u64,
    elapsed_ms: u64,

    pub fn format(self: Rate, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const units = [_][]const u8{ "B", "KiB", "MiB", "GiB", "TiB", "PiB", "EiB" };
        // The numerator is at most u64 * 1000; its remainder * 100 also fits.
        const numerator = @as(u128, self.bytes) * 1000;
        var divisor: u128 = @max(self.elapsed_ms, 1);
        var unit: usize = 0;
        while (unit < units.len - 1 and numerator / divisor >= 1024) : (unit += 1) divisor *= 1024;
        try writer.print("{d}.{d:0>2} {s}/s", .{ numerator / divisor, numerator % divisor * 100 / divisor, units[unit] });
    }
};

pub const Phase = enum { accept, hello, connect, prefix, relay, idle };
pub const Context = struct {
    phase: Phase,
    backend: ?std.Io.net.IpAddress = null,
    errno: ?linux.E = null,
    side: ?outcome.Side = null,
    operation: ?outcome.Operation = null,
};
pub const Warning = enum {
    connect_failures,
    connect_timeouts,
    prefix_timeouts,
    connection_capacity,
    handshake_capacity,
    ip_connections,
    ip_handshakes,
    ip_rate,
    ip_table_full,
    admission_paced,
    accept_pressure,
    epoll_pressure,
    socket_setup,
    metadata_failed,
    network_failures,
};

pub fn warningLabel(kind: Warning) []const u8 {
    return switch (kind) {
        .connect_failures => "Connect failures",
        .connect_timeouts => "Connect timeouts",
        .prefix_timeouts => "Prefix timeouts",
        .connection_capacity => "Connection pool full",
        .handshake_capacity => "Handshake pool full",
        .ip_connections => "IP connection limit",
        .ip_handshakes => "IP handshake limit",
        .ip_rate => "IP rate limit",
        .ip_table_full => "IP table full",
        .admission_paced => "Adaptive refusals",
        .accept_pressure => "Accept pressure",
        .epoll_pressure => "Epoll pressure",
        .socket_setup => "Socket setup failed",
        .metadata_failed => "Metadata errors",
        .network_failures => "Network errors",
    };
}

const Warnings = struct {
    connect_failures: u64 = 0,
    connect_timeouts: u64 = 0,
    prefix_timeouts: u64 = 0,
    connection_capacity: u64 = 0,
    handshake_capacity: u64 = 0,
    ip_connections: u64 = 0,
    ip_handshakes: u64 = 0,
    ip_rate: u64 = 0,
    ip_table_full: u64 = 0,
    admission_paced: u64 = 0,
    accept_pressure: u64 = 0,
    epoll_pressure: u64 = 0,
    socket_setup: u64 = 0,
    metadata_failed: u64 = 0,
    network_failures: u64 = 0,
};
const Errors = struct { other_io_errors: u64 = 0, zero_writes: u64 = 0 };
pub const Closed = struct {
    id: u64,
    lifetime_ms: u64,
    route: []const u8,
    reason: []const u8,
    context: Context,
    zero_write: bool = false,
    hello_timeout: bool = false,
    setup: observations.Setup,
};

/// The sink seam captures the production logger in unit tests. Serving uses stderr.
pub const Sink = struct {
    context: ?*anyopaque = null,
    write: *const fn (?*anyopaque, []const u8) void = writeStderr,
};

pub const Logger = struct {
    level: Level = .info,
    format: Format = .text,
    sink: Sink = .{},
    worker_id: ?u8 = null,
    started_ms: u64 = 0,
    // Multi-worker gauge publication occurs only for uncommon fatal I/O.
    other_errno: ?*std.atomic.Value(u64) = null,
    previous_activity: Counters = .{},
    previous_activity_ms: u64 = 0,
    pending_warning: Warnings = .{},
    last_warning: ?struct { kind: Warning, context: Context } = null,
    pending_error: Errors = .{},
    last_error: ?Context = null,
    warning_due_ms: u64 = 0,

    pub fn enabled(self: *const Logger, level: Level) bool {
        return level != .none and @backingInt(level) <= @backingInt(self.level);
    }

    pub fn begin(self: *Logger, now: u64, counts: *const Counters) void {
        self.started_ms = now;
        self.resetWindow(now, counts);
    }

    fn resetWindow(self: *Logger, now: u64, counts: *const Counters) void {
        self.previous_activity = counts.*;
        self.previous_activity_ms = now;
        self.pending_warning = .{};
        self.last_warning = null;
        self.pending_error = .{};
        self.last_error = null;
        self.warning_due_ms = now +| 1000;
    }

    pub fn message(self: *const Logger, level: Level, comptime event: []const u8, comptime fmt: []const u8, args: anytype) void {
        if (!self.enabled(level)) return;
        self.forceMessage(level, event, fmt, args);
    }

    fn forceMessage(self: *const Logger, level: Level, comptime event: []const u8, comptime fmt: []const u8, args: anytype) void {
        var body: [message_capacity]u8 = undefined;
        const msg: []const u8 = std.mem.print(&body, fmt, args) catch "message exceeds log limit";
        self.emit(level, event, msg);
    }

    fn emit(self: *const Logger, level: Level, comptime event: []const u8, body: []const u8) void {
        var line: [line_capacity]u8 = undefined;
        const bytes = render(self.format, level, event, body, wallSeconds(), &line);
        if (self.worker_id) |id| {
            if (self.format == .json) {
                const tail = std.mem.print(line[bytes.len - 2 ..], ",\"worker\":{d}}}\n", .{id}) catch unreachable;
                self.sink.write(self.sink.context, line[0 .. bytes.len - 2 + tail.len]);
            } else {
                // The prefix is fixed ASCII; insert an identity without touching
                // the escaped message or widening its formatting buffer.
                const prefix: usize = 27;
                var label: [16]u8 = undefined;
                const tag = std.mem.print(&label, "Worker {d} | ", .{id}) catch unreachable;
                @memmove(line[prefix + tag.len ..][0 .. bytes.len - prefix], line[prefix..bytes.len]);
                @memcpy(line[prefix..][0..tag.len], tag);
                self.sink.write(self.sink.context, line[0 .. bytes.len + tag.len]);
            }
        } else self.sink.write(self.sink.context, bytes);
    }

    /// Record only cold failure paths; the full machine counters remain separate.
    pub fn warning(self: *Logger, kind: Warning, context: Context) void {
        if (!self.enabled(.warn)) return;
        inline for (@typeInfo(Warning).@"enum".field_names) |name| if (kind == @field(Warning, name)) {
            @field(self.pending_warning, name) +%= 1;
        };
        self.last_warning = .{ .kind = kind, .context = context };
    }

    pub fn ioFailure(self: *Logger, context: Context, failure: outcome.Failure) void {
        switch (failure) {
            .errno => |err| switch (err) {
                .CONNRESET, .PIPE => return,
                .NOTCONN, .CONNABORTED, .TIMEDOUT, .NETRESET, .NETDOWN, .NETUNREACH, .HOSTDOWN, .HOSTUNREACH, .NONET => {
                    self.warning(.network_failures, context);
                    return;
                },
                else => {
                    if (self.other_errno) |gauge| gauge.store(@backingInt(err), .monotonic);
                    if (!self.enabled(.@"error")) return;
                    self.pending_error.other_io_errors +%= 1;
                },
            },
            .zero_write => {
                if (!self.enabled(.@"error")) return;
                self.pending_error.zero_writes +%= 1;
            },
        }
        self.last_error = context;
    }

    /// Consume each batch once, with at most one line per severity per second.
    pub fn tick(self: *Logger, now: u64) void {
        if (now < self.warning_due_ms) return;
        self.flush();
        self.warning_due_ms = now +| 1000;
    }

    pub fn flush(self: *Logger) void {
        // Recording a failure always sets its last context. Empty groups need
        // neither a formatting pass nor a counter reset on the periodic tick.
        if (self.last_warning) |last| {
            if (self.enabled(.warn)) self.batch(.warn, self.pending_warning, last.kind, last.context);
            self.pending_warning = .{};
            self.last_warning = null;
        }
        if (self.last_error) |context| {
            if (self.enabled(.@"error")) self.batch(.@"error", self.pending_error, null, context);
            self.pending_error = .{};
            self.last_error = null;
        }
    }

    fn batch(self: *const Logger, comptime level: Level, counts: anytype, last: ?Warning, context: Context) void {
        const is_warning = level == .warn;
        const names = @typeInfo(@TypeOf(counts)).@"struct".field_names;
        // Reserve room for the last cause, phase, numeric backend, socket
        // operation and errno. Every count can reach twenty digits.
        comptime {
            var text_max: usize = 160;
            var json_max: usize = 218;
            for (names) |name| {
                text_max += batchLabel(level, name).len + 24;
                json_max += name.len + 22;
            }
            if (@max(text_max, json_max) > message_capacity) @compileError("Failure batch exceeds fixed buffer");
        }
        var body: Message = .{};
        const json = self.format == .json;
        if (json) body.append(if (is_warning) "warnings |" else "socket failures |", .{});
        var groups: usize = 0;
        inline for (names) |name| {
            const count = @field(counts, name);
            if (count != 0) {
                if (json) {
                    body.append(" " ++ name ++ "={d}", .{count});
                } else {
                    if (groups != 0) body.append(" | ", .{});
                    body.append("{s} {d}", .{ batchLabel(level, name), count });
                }
                groups += 1;
            }
        }
        if (groups == 0) return;
        if (!json and groups == 1) if (last) |kind| switch (kind) {
            .ip_handshakes, .ip_connections, .ip_rate, .ip_table_full, .connection_capacity, .handshake_capacity => body.append(" rejected", .{}),
            else => {},
        };
        if (json) {
            body.append(" | last:", .{});
            if (last) |kind| body.append(" cause={s}", .{@tagName(kind)});
            appendContext(&body, context);
        } else if (groups > 1 or context.phase != .accept or context.errno != null or context.side != null) {
            body.append(" | last ", .{});
            if (groups > 1) {
                const cause: []const u8 = if (last) |kind| warningLabel(kind) else if (context.errno == null) "Zero writes" else "Unexpected I/O";
                body.append("{s} · ", .{cause});
            }
            appendTextContext(&body, context);
        }
        self.emit(level, if (is_warning) "failures" else "io_failure", body.slice());
    }

    pub fn periodic(self: *Logger, now: u64, counts: *const Counters) void {
        // A level change can arrive in the same millisecond as a summary.
        // Retain its pending window rather than inventing an elapsed interval.
        if (now <= self.previous_activity_ms) return;
        const elapsed = now - self.previous_activity_ms;
        const accepted = counts.accepted -% self.previous_activity.accepted;
        const uploaded = counts.bytes_client_to_backend -% self.previous_activity.bytes_client_to_backend;
        const downloaded = counts.bytes_backend_to_client -% self.previous_activity.bytes_backend_to_client;
        const changed = if (self.format == .json)
            !std.meta.eql(counts.*, self.previous_activity)
        else
            accepted != 0 or counts.active != self.previous_activity.active or
                counts.bytes_client_to_backend != self.previous_activity.bytes_client_to_backend or
                counts.bytes_backend_to_client != self.previous_activity.bytes_backend_to_client;
        self.previous_activity = counts.*;
        self.previous_activity_ms = now;
        if (!self.enabled(.info) or !changed) return;
        if (self.format == .json) return self.jsonSnapshot(counts);
        // Round only the label; byte rates retain the exact elapsed milliseconds.
        const window_seconds = @max(1, elapsed / 1000 + @intFromBool(elapsed % 1000 >= 500));
        self.forceMessage(.info, "activity", "Active {d} | New {d}/{d}s | ↑ {f}  ↓ {f} | Total ↑ {f}  ↓ {f}", .{
            counts.active,                                    accepted,                                           window_seconds,
            Rate{ .bytes = uploaded, .elapsed_ms = elapsed }, Rate{ .bytes = downloaded, .elapsed_ms = elapsed }, Bytes.total(counts.bytes_client_to_backend),
            Bytes.total(counts.bytes_backend_to_client),
        });
    }

    pub fn stopped(self: *Logger, counts: *const Counters) void {
        self.flush();
        if (!self.enabled(.info)) return;
        if (self.format == .text) return self.forceMessage(.info, "stopped", "Stopped | Accepted {d} · Closed {d} | Total ↑ {f}  ↓ {f}", .{
            counts.accepted, counts.closed, Bytes.total(counts.bytes_client_to_backend), Bytes.total(counts.bytes_backend_to_client),
        });
        self.forceMessage(.info, "stopped", "stopped | accepted={d} closed={d} | total: up={f} down={f}", .{
            counts.accepted,                                                        counts.closed,
            Bytes{ .value = counts.bytes_client_to_backend, .two_decimals = true }, Bytes{ .value = counts.bytes_backend_to_client, .two_decimals = true },
        });
        self.jsonSnapshot(counts);
    }

    pub fn jsonTotals(self: *const Logger, counts: *const Counters, sockets: observations.Sockets) void {
        self.snapshotDetail("socket_summary", .{
            .io_errors = counts.io_errors,
            .resets_and_pipes = sockets.resets_and_pipes,
            .remaining = sockets.remaining,
        });
        self.snapshotDetail("client_disconnects", sockets.client);
        self.snapshotDetail("backend_disconnects", sockets.backend);
        self.jsonSnapshot(counts);
    }

    fn jsonSnapshot(self: *const Logger, counts: *const Counters) void {
        var bytes: [counters_mod.snapshot_capacity]u8 = undefined;
        self.sink.write(self.sink.context, counts.snapshot(&bytes));
    }

    /// JSON-only SIGUSR1 fields are fixed labels or canonical configured names.
    pub fn snapshotDetail(self: *const Logger, comptime event: []const u8, fields: anytype) void {
        const info = @typeInfo(@TypeOf(fields)).@"struct";
        comptime {
            var bound: usize = event.len;
            bound += 16;
            for (info.field_names, info.field_types) |key, T| {
                if (T != []const u8 and T != u64 and T != u32 and T != usize)
                    @compileError("Update the snapshot width bound for this field type");
                bound += key.len + 4;
                bound += if (T == []const u8) 255 else 20;
            }
            if (bound > message_capacity) @compileError("Snapshot detail exceeds fixed buffer");
        }
        var storage: [message_capacity]u8 = undefined;
        var writer = std.Io.Writer.fixed(&storage);
        var json: std.json.Stringify = .{ .writer = &writer };
        json.beginObject() catch unreachable;
        json.objectField("event") catch unreachable;
        json.write(event) catch unreachable;
        inline for (info.field_names) |key| {
            json.objectField(key) catch unreachable;
            json.write(@field(fields, key)) catch unreachable;
        }
        json.endObject() catch unreachable;
        writer.writeByte('\n') catch unreachable;
        self.sink.write(self.sink.context, writer.buffered());
    }

    /// One final lifecycle record; route names refer only to immutable config.
    pub fn closed(self: *const Logger, detail: Closed) void {
        if (!self.enabled(.debug)) return;
        // A configured DNS name is at most 253 bytes; CloseReason tags fit 32.
        std.debug.assert(detail.route.len <= 253 and detail.reason.len <= 32);
        comptime {
            if (253 + 32 + 20 + 24 + 100 + 160 + 20 + 136 > message_capacity) @compileError("Close context exceeds log message buffer");
        }
        var body: Message = .{};
        if (self.format == .text) {
            body.append("#{d} | {s} | {f}s | ", .{ detail.id, detail.route, Seconds{ .ms = detail.lifetime_ms } });
            const start = body.len;
            body.append("{s}", .{if (detail.zero_write) "zero_write" else detail.reason});
            for (body.bytes[start..body.len]) |*ch| {
                if (ch.* == '_') ch.* = ' ';
            }
            body.append(" · ", .{});
            appendTextContext(&body, detail.context);
            if (detail.hello_timeout) body.append(" | hello timeout → fallback", .{});
            body.append(" | hello {d}ms", .{detail.setup.hello_ms});
            if (detail.setup.connect_ms) |ms| body.append(" connect {d}ms", .{ms});
            if (detail.setup.prefix_ms) |ms| body.append(" prefix {d}ms", .{ms});
            body.append(" staging {d}ms", .{detail.setup.staging_ms});
            return self.emit(.debug, "connection_closed", body.slice());
        }
        body.append("connection id={d} | closed | duration={f}s | route={s} | reason={s}", .{
            detail.id, Seconds{ .ms = detail.lifetime_ms }, jsonCloseRoute(detail.route), if (detail.zero_write) "zero_write" else detail.reason,
        });
        appendContext(&body, detail.context);
        if (detail.hello_timeout) body.append(" hello_timeout=true", .{});
        body.append(" | hello_ms={d}", .{detail.setup.hello_ms});
        if (detail.setup.connect_ms) |ms| body.append(" connect_ms={d}", .{ms});
        if (detail.setup.prefix_ms) |ms| body.append(" prefix_ms={d}", .{ms});
        body.append(" staging_ms={d}", .{detail.setup.staging_ms});
        self.emit(.debug, "connection_closed", body.slice());
    }

    /// A temporary runtime setting; a restart restores the configuration value.
    pub fn cycle(self: *Logger, now: u64, counts: *const Counters) void {
        self.setLevel(nextLevel(self.level), now, counts, true);
    }

    pub fn setLevel(self: *Logger, value: Level, now: u64, counts: *const Counters, announce: bool) void {
        self.flush();
        const was_visible = self.enabled(.info);
        if (announce) self.periodic(now, counts);
        self.level = value;
        if (announce and was_visible and self.enabled(.info)) {
            // periodic owns the baseline, including an unreported zero-ms window.
            self.warning_due_ms = now +| 1000;
        } else {
            self.resetWindow(now, counts); // Never replay muted traffic.
        }
        if (announce) self.forceMessage(.info, "log_level", "log level changed to {s}", .{@tagName(value)});
    }

    pub fn workerSnapshot(self: *const Logger, id: u8, counts: *const Counters) void {
        self.forceMessage(.debug, "worker_stats", "worker={d} active={d} accepted={d} routed={d} closed={d} rejected={d} io_errors={d} up={d} down={d}", .{
            id, counts.active, counts.accepted, counts.routed, counts.closed, counts.rejected, counts.io_errors, counts.bytes_client_to_backend, counts.bytes_backend_to_client,
        });
    }
};

pub fn nextLevel(value: Level) Level {
    return switch (value) {
        .info => .debug,
        .debug => .none,
        .none => .@"error",
        .@"error" => .warn,
        .warn => .info,
    };
}

const Message = struct {
    bytes: [message_capacity]u8 = undefined,
    len: usize = 0,

    fn append(self: *Message, comptime fmt: []const u8, args: anytype) void {
        const part = std.mem.print(self.bytes[self.len..], fmt, args) catch unreachable;
        self.len += part.len;
    }

    fn slice(self: *const Message) []const u8 {
        return self.bytes[0..self.len];
    }
};

// Preserve the original JSON sentinel labels. Only the two colliding
// configured names need escaping, and ':' cannot occur in a valid SNI.
fn jsonCloseRoute(route: []const u8) []const u8 {
    if (std.mem.startsWith(u8, route, "@")) return route[1..];
    if (std.mem.eql(u8, route, "fallback")) return "sni:fallback";
    if (std.mem.eql(u8, route, "unselected")) return "sni:unselected";
    return route;
}

fn batchLabel(comptime level: Level, comptime name: []const u8) []const u8 {
    if (level == .warn) return warningLabel(@field(Warning, name));
    return if (std.mem.eql(u8, name, "zero_writes")) "Zero writes" else "Unexpected I/O";
}

fn appendTextContext(body: *Message, context: Context) void {
    body.append("{s}", .{@tagName(context.phase)});
    if (context.backend) |backend| body.append(" {f}", .{backend});
    if (context.side) |side| body.append(" · {s}", .{@tagName(side)});
    if (context.operation) |op| body.append(" {s}", .{if (op == .socket_error) "socket" else @tagName(op)});
    if (context.errno) |err| {
        if (std.enums.tagName(linux.E, err)) |name| {
            body.append(" · E{s} ({d})", .{ name, @backingInt(err) });
        } else body.append(" · errno {d}", .{@backingInt(err)});
    }
}

fn appendContext(body: *Message, context: Context) void {
    body.append(" phase={s}", .{@tagName(context.phase)});
    if (context.backend) |backend| body.append(" backend={f}", .{backend});
    if (context.side) |side| body.append(" side={s}", .{@tagName(side)});
    if (context.operation) |operation| body.append(" operation={s}", .{@tagName(operation)});
    if (context.errno) |err| body.append(" errno={d}({s})", .{ @backingInt(err), std.enums.tagName(linux.E, err) orelse "UNKNOWN" });
}

fn wallSeconds() u64 {
    var time: linux.timespec = undefined;
    if (linux.errno(linux.clock_gettime(.REALTIME, &time)) != .SUCCESS or time.sec < 0) return 0;
    // Keep calendar conversion bounded even if the host's wall clock is corrupt.
    return @min(@as(u64, @intCast(time.sec)), 253402300799); // 9999-12-31
}

pub fn utcNow() [20]u8 {
    return utcStamp(wallSeconds());
}

fn utcStamp(seconds: u64) [20]u8 {
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = seconds };
    const date = epoch.getEpochDay().calculateYearDay();
    const month = date.calculateMonthDay();
    const time = epoch.getDaySeconds();
    var stamp: [20]u8 = undefined;
    _ = std.mem.print(&stamp, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        date.year,              month.month.numeric(),     @as(u8, month.day_index) + 1,
        time.getHoursIntoDay(), time.getMinutesIntoHour(), time.getSecondsIntoMinute(),
    }) catch unreachable;
    return stamp;
}

fn render(format: Format, level: Level, comptime event: []const u8, body: []const u8, seconds: u64, out: *[line_capacity]u8) []const u8 {
    comptime {
        if (event.len > 64) @compileError("Log event name exceeds fixed prefix allowance");
        for (event) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '_') @compileError("Log event names must be ASCII identifiers");
        }
        if (message_capacity * 6 + 192 > line_capacity) @compileError("Escaped log message exceeds line buffer");
    }
    std.debug.assert(body.len <= message_capacity);
    const timestamp = utcStamp(seconds);
    const label = switch (level) {
        .none => "NONE",
        .@"error" => "ERROR",
        .warn => "WARN",
        .info => "INFO",
        .debug => "DEBUG",
    };
    const prefix = if (format == .text)
        std.mem.print(out, "{s} {s: <5} ", .{ timestamp, label }) catch unreachable
    else
        std.mem.print(out, "{{\"time\":\"{s}\",\"level\":\"{s}\",\"event\":\"{s}\",\"message\":\"", .{ timestamp, @tagName(level), event }) catch unreachable;
    var len = prefix.len;
    const hex = "0123456789abcdef";
    for (body) |byte| {
        if (byte < 32 or byte == 127 or (format == .json and (byte == '"' or byte == '\\'))) {
            const escaped = if (format == .json and (byte == '"' or byte == '\\'))
                std.mem.print(out[len..], "\\{c}", .{byte}) catch unreachable
            else if (format == .json)
                std.mem.print(out[len..], "\\u00{c}{c}", .{ hex[byte >> 4], hex[byte & 15] }) catch unreachable
            else
                std.mem.print(out[len..], "\\x{c}{c}", .{ hex[byte >> 4], hex[byte & 15] }) catch unreachable;
            len += escaped.len;
        } else {
            out[len] = byte;
            len += 1;
        }
    }
    const suffix = if (format == .json) "\"}\n" else "\n";
    @memcpy(out[len..][0..suffix.len], suffix);
    return out[0 .. len + suffix.len];
}

fn writeStderr(_: ?*anyopaque, bytes: []const u8) void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const rc = linux.write(2, bytes[offset..].ptr, bytes.len - offset);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return;
                offset += rc;
            },
            .INTR => continue,
            else => return,
        }
    }
}

test "log lines escape controls and JSON injection within the maximum buffer" {
    var out: [line_capacity]u8 = undefined;
    const payload = "bad\n\"event\":\"forged\"\\\x1b";
    const text = render(.text, .warn, "test", payload, 0, &out);
    try std.testing.expect(std.mem.startsWith(u8, text, "1970-01-01T00:00:00Z WARN  "));
    try std.testing.expect(std.mem.findScalar(u8, text[0 .. text.len - 1], '\n') == null);
    try std.testing.expect(std.mem.findScalar(u8, text, 27) == null);
    const hostile: [message_capacity]u8 = @splat(1);
    const json = render(.json, .@"error", "test", &hostile, 0, &out);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(&hostile, parsed.value.object.get("message").?.string);
    const injected = render(.json, .warn, "test", payload, 0, &out);
    const result = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, injected, .{});
    defer result.deinit();
    try std.testing.expectEqualStrings("test", result.value.object.get("event").?.string);
    try std.testing.expectEqualStrings(payload, result.value.object.get("message").?.string);
}

const Capture = struct {
    bytes: [16384]u8 = undefined,
    len: usize = 0,
    fn write(context: ?*anyopaque, bytes: []const u8) void {
        const self: *Capture = @ptrCast(@alignCast(context.?));
        @memcpy(self.bytes[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
    }
    fn slice(self: *const Capture) []const u8 {
        return self.bytes[0..self.len];
    }
};

test "explicit details fit maximum numeric and route widths at none" {
    var capture: Capture = .{};
    const logger: Logger = .{ .level = .none, .format = .json, .sink = .{ .context = &capture, .write = Capture.write } };
    const name: [253]u8 = @splat('z');
    const fields = .{ .route = @as([]const u8, &name), .active = @as(u64, std.math.maxInt(u64)) };
    logger.snapshotDetail("route_stats", fields);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, capture.slice(), .{ .parse_numbers = false });
    defer parsed.deinit();
    try std.testing.expectEqualStrings(&name, parsed.value.object.get("route").?.string);
    try std.testing.expectEqualStrings("18446744073709551615", parsed.value.object.get("active").?.number_string);
}

test "socket details combine workers by errno and keep operation totals independent" {
    const Config = @import("config.zig").Config;
    var config = try Config.parse(std.testing.allocator,
        \\{"listen":"127.0.0.1:8443","routes":[],"fallback":"127.0.0.1:9443","workers":2,"max_connections":32,"max_handshakes":16}
    );
    defer config.deinit(std.testing.allocator);
    const admission = @import("admission.zig").Admission.init(16, 8, false);
    var rows = [_]observations.RouteStats{ .{}, .{} };
    const first: observations.Details = .{
        .admission = admission,
        .routes = rows[0..1],
        .backend_disconnects = .{ .connection_resets = 1, .broken_pipes = 3 },
    };
    const second: observations.Details = .{
        .admission = admission,
        .routes = rows[1..],
        .backend_disconnects = .{ .connection_resets = 2, .broken_pipes = 1 },
    };
    const counts: Counters = .{
        .io_errors = 17,
        .connection_resets = 5,
        .broken_pipes = 9,
        .network_errors = 2,
        .zero_writes = 1,
        .client_socket_errors = 2,
        .client_write_errors = 5,
        .backend_socket_errors = 3,
        .backend_write_errors = 5,
        .backend_read_errors = 2,
    };
    var capture: Capture = .{};
    const logger: Logger = .{ .level = .none, .sink = .{ .context = &capture, .write = Capture.write } };
    const owner_counts: Counters = .{};
    observations.snapshot(&logger, &config, &counts, &.{
        .{ .counts = &owner_counts, .details = &first },
        .{ .counts = &owner_counts, .details = &second },
    }, 70_349_000);
    const text = capture.slice();
    try std.testing.expect(std.mem.find(u8, text, "Uptime       19h 32m 29s") != null);
    try std.testing.expect(std.mem.find(u8, text, "I/O errors   17 including disconnects") != null);
    try std.testing.expect(std.mem.find(u8, text, "Disconnects  14") != null);
    try std.testing.expect(std.mem.find(u8, text, "Client            2             5          7\n") != null);
    try std.testing.expect(std.mem.find(u8, text, "Backend           3             4          7\n") != null);
    try std.testing.expect(std.mem.find(u8, text, "Network errors         2\n") != null);
    try std.testing.expect(std.mem.find(u8, text, "Zero writes            1\n") != null);
    try std.testing.expect(std.mem.find(u8, text, "Client            0        5          0        2\n") != null);
    try std.testing.expect(std.mem.find(u8, text, "Backend           2        5          0        3\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, text, "Other I/O errors  3\n"));
}

test "disconnects alone show the empty side and preserve raw JSON across counter wrap" {
    var capture: Capture = .{};
    var logger: Logger = .{ .level = .none, .sink = .{ .context = &capture, .write = Capture.write } };
    const counts: Counters = .{ .io_errors = 75, .connection_resets = 6, .broken_pipes = 69, .client_socket_errors = 70, .client_write_errors = 5 };
    var report: @import("report.zig").Report = .{ .sink = logger.sink };
    report.finish(&counts, &.{}, 0, observations.Sockets.from(&counts, .{}));
    try std.testing.expect(std.mem.find(u8, capture.slice(), "Disconnects  75\n") != null);
    try std.testing.expect(std.mem.find(u8, capture.slice(), "Client            6            69         75\n") != null);
    try std.testing.expect(std.mem.find(u8, capture.slice(), "Backend           0             0          0\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, capture.slice(), "Other I/O errors  0\n"));

    capture.len = 0;
    logger.format = .json;
    const wrapped: Counters = .{ .io_errors = 0, .connection_resets = 0, .broken_pipes = 1, .network_errors = std.math.maxInt(u64) };
    logger.jsonTotals(&wrapped, observations.Sockets.from(&wrapped, .{ .connection_resets = 1 }));
    try std.testing.expect(std.mem.find(u8, capture.slice(), "\"remaining\":18446744073709551615") != null);
    try std.testing.expect(std.mem.find(u8, capture.slice(), "\"client_disconnects\",\"connection_resets\":18446744073709551615,\"broken_pipes\":1") != null);
    var buffer: [counters_mod.snapshot_capacity]u8 = undefined;
    try std.testing.expect(std.mem.endsWith(u8, capture.slice(), wrapped.snapshot(&buffer)));
}

test "worker identity is escaped bounded metadata in text and JSON" {
    var capture: Capture = .{};
    var logger: Logger = .{ .worker_id = 15, .sink = .{ .context = &capture, .write = Capture.write } };
    logger.message(.info, "test", "message\n", .{});
    try std.testing.expect(std.mem.find(u8, capture.slice(), "Worker 15 | message\\x0a") != null);
    capture.len = 0;
    logger.format = .json;
    logger.message(.info, "test", "message\n", .{});
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, capture.slice(), .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 15), parsed.value.object.get("worker").?.integer);
    try std.testing.expectEqualStrings("message\n", parsed.value.object.get("message").?.string);
}

test "logger consumes deltas once, limits bursts, filters severity and skips idle" {
    var capture: Capture = .{};
    var logger: Logger = .{ .sink = .{ .context = &capture, .write = Capture.write } };
    var counts: Counters = .{};
    logger.begin(0, &counts);
    logger.periodic(1, &counts);
    try std.testing.expectEqual(@as(usize, 0), capture.len);
    counts.connect_failures = 7;
    for (0..66) |_| counts.recordIo(.client, .socket_error, .{ .errno = .CONNRESET });
    for (0..6) |_| counts.recordIo(.client, .write, .{ .errno = .PIPE });
    for (0..7) |_| logger.warning(.connect_failures, .{ .phase = .connect, .errno = .CONNREFUSED });
    logger.ioFailure(.{ .phase = .relay, .errno = .CONNRESET }, .{ .errno = .CONNRESET });
    logger.ioFailure(.{ .phase = .relay, .errno = .PIPE }, .{ .errno = .PIPE });
    logger.tick(999);
    try std.testing.expectEqual(@as(usize, 0), capture.len);
    logger.tick(1000);
    try std.testing.expect(std.mem.find(u8, capture.slice(), "WARN  Connect failures 7 | last connect · ECONNREFUSED (111)") != null);
    try std.testing.expect(std.mem.find(u8, capture.slice(), "connection_resets") == null);
    const once = capture.len;
    logger.tick(2000);
    try std.testing.expectEqual(once, capture.len);
    logger.level = .@"error";
    counts.connect_failures += 1;
    counts.recordIo(.client, .read, .{ .errno = @fromBackingInt(4090) });
    logger.warning(.connect_failures, .{ .phase = .connect });
    logger.ioFailure(.{ .phase = .relay, .errno = @fromBackingInt(4090) }, .{ .errno = @fromBackingInt(4090) });
    logger.tick(3000);
    try std.testing.expect(std.mem.find(u8, capture.slice()[once..], "ERROR Unexpected I/O 1 | last relay · errno 4090") != null);
    try std.testing.expect(std.mem.find(u8, capture.slice()[once..], "Connect failures") == null);
    logger.level = .none;
    const muted = capture.len;
    logger.message(.@"error", "test", "fatal", .{});
    logger.periodic(4000, &counts);
    logger.stopped(&counts);
    try std.testing.expectEqual(muted, capture.len);
    var report: @import("report.zig").Report = .{ .sink = logger.sink };
    report.finish(&counts, &.{}, 0, observations.Sockets.from(&counts, .{}));
    try std.testing.expect(capture.len > muted);
}

test "failure groups flush independently and discard disabled batches" {
    var capture: Capture = .{};
    var logger: Logger = .{ .sink = .{ .context = &capture, .write = Capture.write } };
    logger.warning(.connect_failures, .{ .phase = .connect });
    logger.ioFailure(.{ .phase = .relay }, .zero_write);
    logger.level = .@"error";
    logger.flush();
    try std.testing.expect(std.mem.find(u8, capture.slice(), "Zero writes 1") != null);
    try std.testing.expect(std.mem.find(u8, capture.slice(), "Connect failures") == null);
    try std.testing.expect(logger.last_warning == null and logger.last_error == null);
    const once = capture.len;
    logger.level = .info;
    logger.flush();
    try std.testing.expectEqual(once, capture.len);
    logger.warning(.connect_failures, .{ .phase = .connect });
    logger.flush();
    try std.testing.expect(std.mem.find(u8, capture.slice()[once..], "Connect failures 1") != null);
}

test "maximum-width text totals, byte units and wrapping deltas stay bounded" {
    var capture: Capture = .{};
    var logger: Logger = .{ .level = .debug, .sink = .{ .context = &capture, .write = Capture.write } };
    var counts: Counters = .{};
    inline for (@typeInfo(Counters).@"struct".field_names) |field_name| @field(counts, field_name) = std.math.maxInt(u64);
    var report: @import("report.zig").Report = .{ .sink = logger.sink };
    report.finish(&counts, &.{}, 0, observations.Sockets.from(&counts, .{}));
    logger.periodic(1, &counts);
    try std.testing.expect(std.mem.find(u8, capture.slice(), "15.99 EiB") != null);
    const endpoint: std.Io.net.IpAddress = .{ .ip6 = .{ .bytes = @splat(255), .port = 65535 } };
    const context: Context = .{ .phase = .connect, .backend = endpoint, .errno = .NOTRECOVERABLE, .side = .backend, .operation = .socket_error };
    inline for (@typeInfo(Warnings).@"struct".field_names) |field_name| @field(logger.pending_warning, field_name) = std.math.maxInt(u64);
    logger.last_warning = .{ .kind = .connection_capacity, .context = context };
    logger.flush();
    const route: [253]u8 = @splat('a');
    const max = std.math.maxInt(u64);
    logger.closed(.{
        .id = max,
        .lifetime_ms = max,
        .route = &route,
        .reason = "proxy_metadata_failed",
        .context = context,
        .hello_timeout = true,
        .setup = .{ .hello_ms = max, .connect_ms = max, .prefix_ms = max, .staging_ms = max },
    });
    try std.testing.expect(std.mem.find(u8, capture.slice(), "message exceeds log limit") == null);
    try std.testing.expect(std.mem.find(u8, capture.slice(), "hello timeout → fallback") != null);
    try std.testing.expect(std.mem.find(u8, capture.slice(), "staging 18446744073709551615ms") != null);
    capture.len = 0;
    counts.bytes_client_to_backend = 2;
    counts.bytes_backend_to_client = 4;
    logger.periodic(1001, &counts);
    try std.testing.expect(std.mem.find(u8, capture.slice(), "New 0/1s | ↑ 3.00 B/s  ↓ 5.00 B/s | Total ↑ 2 B  ↓ 4 B") != null);
}

test "level changes flush visible pending failures without replaying muted counts" {
    var capture: Capture = .{};
    var logger: Logger = .{ .sink = .{ .context = &capture, .write = Capture.write } };
    var counts: Counters = .{ .accepted = 3, .closed = 3, .connect_failures = 3, .bytes_client_to_backend = 4096 };
    for (0..3) |_| logger.warning(.connect_failures, .{ .phase = .connect });
    logger.cycle(10, &counts); // info -> debug: preserve the current interval.
    try std.testing.expect(std.mem.find(u8, capture.slice(), "Connect failures 3") != null);
    try std.testing.expect(std.mem.find(u8, capture.slice(), "Active 0 | New 3/1s") != null);
    logger.cycle(20, &counts); // debug -> none
    counts.accepted += 7;
    counts.closed += 7;
    counts.connect_failures += 7;
    for (0..7) |_| logger.warning(.connect_failures, .{ .phase = .connect });
    const muted = capture.len;
    logger.cycle(30, &counts); // none -> error
    logger.cycle(40, &counts); // error -> warn
    logger.cycle(50, &counts); // warn -> info
    logger.tick(2000);
    logger.periodic(2000, &counts);
    const resumed = capture.slice()[muted..];
    try std.testing.expect(std.mem.find(u8, resumed, "Connect failures ") == null);
    try std.testing.expect(std.mem.find(u8, resumed, "Active ") == null);
}

test "same-millisecond visible level changes preserve one pending traffic window" {
    var capture: Capture = .{};
    var logger: Logger = .{ .sink = .{ .context = &capture, .write = Capture.write } };
    var counts: Counters = .{};
    logger.begin(100, &counts);
    counts.bytes_client_to_backend = 1024;
    logger.cycle(100, &counts);
    counts.bytes_client_to_backend += 1024;
    logger.setLevel(.info, 100, &counts, true);
    try std.testing.expect(std.mem.find(u8, capture.slice(), "Active ") == null);
    logger.periodic(1100, &counts);
    try std.testing.expect(std.mem.find(u8, capture.slice(), "New 0/1s | ↑ 2.00 KiB/s") != null);
    const reported = capture.len;
    logger.periodic(2100, &counts);
    try std.testing.expectEqual(reported, capture.len);
    logger.setLevel(.none, 2100, &counts, true);
    counts.bytes_client_to_backend += 512;
    logger.setLevel(.info, 2100, &counts, true);
    const resumed = capture.len;
    logger.periodic(3100, &counts);
    try std.testing.expectEqual(resumed, capture.len);
}

test "traffic totals accumulate and rates use actual elapsed time without repeating an idle active connection" {
    var capture: Capture = .{};
    var logger: Logger = .{ .sink = .{ .context = &capture, .write = Capture.write } };
    var counts: Counters = .{};
    logger.begin(100, &counts);
    counts.active = 1;
    counts.accepted = 1;
    counts.bytes_client_to_backend = 12800;
    counts.bytes_backend_to_client = 25600;
    logger.periodic(100, &counts); // No invented rate or lost data at zero elapsed.
    try std.testing.expectEqual(@as(usize, 0), capture.len);
    logger.periodic(12600, &counts);
    try std.testing.expect(std.mem.find(u8, capture.slice(), "Active 1 | New 1/13s | ↑ 1.00 KiB/s  ↓ 2.00 KiB/s | Total ↑ 12.50 KiB  ↓ 25.00 KiB") != null);
    const first = capture.len;
    counts.bytes_client_to_backend += 5120;
    counts.bytes_backend_to_client += 10240;
    logger.periodic(22600, &counts);
    try std.testing.expect(std.mem.find(u8, capture.slice()[first..], "New 0/10s | ↑ 512.00 B/s  ↓ 1.00 KiB/s | Total ↑ 17.50 KiB  ↓ 35.00 KiB") != null);
    const stable = capture.len;
    logger.periodic(32600, &counts);
    try std.testing.expectEqual(stable, capture.len);
    counts.accepted += 1;
    counts.closed += 1;
    counts.timeouts += 1;
    logger.periodic(42600, &counts);
    try std.testing.expect(std.mem.find(u8, capture.slice()[stable..], "Active 1 | New 1/10s | ↑ 0.00 B/s  ↓ 0.00 B/s") != null);
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("0.25 B/s", try std.mem.print(&buffer, "{f}", .{Rate{ .bytes = 1, .elapsed_ms = 4000 }}));
    for ([_]u64{ 29999, 30000, 30001, 30002, 30003 }) |elapsed| {
        capture.len = 0;
        counts = .{};
        logger.begin(0, &counts);
        counts.bytes_client_to_backend = elapsed;
        counts.bytes_backend_to_client = elapsed * 2;
        logger.periodic(elapsed, &counts);
        try std.testing.expect(std.mem.find(u8, capture.slice(), "New 0/30s | ↑ 1000.00 B/s  ↓ 1.95 KiB/s") != null);
    }
}

test "accepted deltas wrap and level changes never restart uptime" {
    var capture: Capture = .{};
    var logger: Logger = .{ .sink = .{ .context = &capture, .write = Capture.write } };
    var counts: Counters = .{ .accepted = std.math.maxInt(u64) };
    logger.begin(123, &counts);
    counts.accepted = 2;
    logger.periodic(1123, &counts);
    try std.testing.expect(std.mem.find(u8, capture.slice(), "New 3/1s") != null);
    logger.setLevel(.none, 2123, &counts, true);
    counts.accepted += 5;
    logger.setLevel(.info, 3123, &counts, true);
    const before = capture.len;
    logger.periodic(4123, &counts);
    try std.testing.expectEqual(before, capture.len);
    try std.testing.expectEqual(@as(u64, 123), logger.started_ms);
}

test "text warnings combine causes and identify only the last context" {
    var capture: Capture = .{};
    var logger: Logger = .{ .worker_id = 1, .sink = .{ .context = &capture, .write = Capture.write } };
    for (0..3) |_| logger.warning(.ip_handshakes, .{ .phase = .accept });
    logger.flush();
    try std.testing.expect(std.mem.endsWith(u8, capture.slice(), "WARN  Worker 1 | IP handshake limit 3 rejected\n"));
    logger.warning(.ip_handshakes, .{ .phase = .accept });
    logger.warning(.network_failures, .{ .phase = .relay, .side = .backend, .operation = .write, .errno = .TIMEDOUT });
    logger.flush();
    try std.testing.expect(std.mem.endsWith(u8, capture.slice(), "IP handshake limit 1 | Network errors 1 | last Network errors · relay · backend write · ETIMEDOUT (110)\n"));
}

test "JSON batches and close messages retain the original fields and fallback label" {
    var capture: Capture = .{};
    var logger: Logger = .{ .format = .json, .level = .debug, .sink = .{ .context = &capture, .write = Capture.write } };
    logger.warning(.ip_handshakes, .{ .phase = .accept });
    logger.ioFailure(.{ .phase = .relay }, .zero_write);
    logger.flush();
    logger.closed(.{
        .id = 7,
        .route = "@fallback",
        .lifetime_ms = 5050,
        .reason = "complete",
        .context = .{ .phase = .relay },
        .hello_timeout = true,
        .setup = .{ .hello_ms = 5000, .connect_ms = 5, .prefix_ms = 0, .staging_ms = 5005 },
    });
    try std.testing.expect(std.mem.find(u8, capture.slice(), "warnings | ip_handshakes=1 | last: cause=ip_handshakes phase=accept") != null);
    try std.testing.expect(std.mem.find(u8, capture.slice(), "socket failures | zero_writes=1 | last: phase=relay") != null);
    try std.testing.expect(std.mem.find(u8, capture.slice(), "duration=5.050s | route=fallback | reason=complete phase=relay hello_timeout=true | hello_ms=5000 connect_ms=5 prefix_ms=0 staging_ms=5005") != null);
}

test "periodic JSON preserves every original machine counter and exact bytes" {
    var capture: Capture = .{};
    var logger: Logger = .{ .format = .json, .sink = .{ .context = &capture, .write = Capture.write } };
    const counts: Counters = .{ .active = 1, .bytes_client_to_backend = 12345, .bytes_backend_to_client = 67890, .timeouts = 7 };
    logger.periodic(30000, &counts);
    var buffer: [counters_mod.snapshot_capacity]u8 = undefined;
    try std.testing.expectEqualStrings(counts.snapshot(&buffer), capture.slice());
    const stable = capture.len;
    logger.periodic(60000, &counts);
    try std.testing.expectEqual(stable, capture.len);
}
