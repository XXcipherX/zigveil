//! Process startup identity and the one-time text banner.
const std = @import("std");
const builtin = @import("builtin");
const options = @import("build_options");
const Config = @import("config.zig").Config;
const PerIp = @import("config.zig").PerIp;
const logging = @import("log.zig");

const version = "2.0.0";
const zig_version = builtin.zig_version_string;
pub const cli_version = "zigveil " ++ version ++ " (" ++ options.revision ++ ", " ++ options.target_label ++ ", Zig " ++ zig_version ++ ", Linux epoll)";

const banner =
    \\
    \\  ┌─ Zigveil {[release]s} ─────────────────────────── {[revision]s}
    \\  │  TCP passthrough · Linux epoll · Zig {[zig]s}
    \\  │
    \\  ├─ Runtime
    \\  │  Target       {[target]s} · {[mode]s}
    \\  │  Started      {[date]s} {[time]s} UTC
    \\  │  Listening    {[listen]f}
    \\  │  Workers      {[workers]d}
    \\  │
    \\  ├─ Routing
    \\  │  SNI          {[routes]d} route{[routes_s]s}{[route_proxy]s}
    \\  │  Fallback     {[fallback]s}
    \\  │
    \\  ├─ Resources
    \\  │  Connections  {[connections]d}
    \\  │  Handshakes   {[handshakes]d}
    \\  │  Buffers      {[buffers]f} reserved
    \\  │  Timeouts     hello {[hello]f} · connect {[connect]f} · idle {[idle]f}
    \\  │
    \\  ├─ Admission
    \\  │  Per-IP       {[per_ip]f}
    \\  │  Adaptive     {[adaptive]s}
    \\  │
    \\  └─ Logging      {[level]s} · SIGUSR1 for statistics
    \\
;

pub fn announce(log: *const logging.Logger, config: *const Config) void {
    if (log.level == .none) return;
    const raw = config.raw.value;
    if (log.format == .json) {
        // Preserve the aggregate INFO and per-worker DEBUG events.
        if (raw.workers > 1 and log.worker_id == null) {
            log.message(.info, "started", "listening on {s}; workers={d} capacity={d} handshakes={d} buffers={f}", .{
                raw.listen, raw.workers, raw.max_connections, raw.max_handshakes, logging.Bytes{ .value = config.bufferBytes() },
            });
        } else {
            log.message(if (log.worker_id != null) .debug else .info, "started", "listening on {s}; capacity={d} handshakes={d} buffers={f}", .{
                raw.listen, raw.max_connections, raw.max_handshakes, logging.Bytes{ .value = config.bufferBytes() },
            });
        }
        return;
    }
    // Only the controller has unpartitioned totals in multi-worker mode.
    if (log.worker_id != null) return;
    var route_proxy_buf: [32]u8 = undefined;
    const route_proxy: []const u8 = if (config.proxy_v2_routes == 0)
        ""
    else
        std.mem.print(&route_proxy_buf, " · PROXY v2 on {d}", .{config.proxy_v2_routes}) catch unreachable;
    const fallback: []const u8 = if (config.fallback == null)
        "disabled"
    else if (raw.fallback_proxy_protocol == 2)
        "enabled · PROXY v2"
    else
        "enabled · raw TCP";

    const started = logging.utcNow(); // YYYY-MM-DDTHH:MM:SSZ
    // No raw configuration strings. Allow 64 bytes for the numeric endpoint,
    // 64 for identity/time, 256 for flags, counts, units and durations,
    // and 128 for admission settings including the optional rate line.
    var storage: [banner.len + options.target_label.len + 512]u8 = undefined;
    const bytes = std.mem.print(&storage, banner, .{
        .release = version,
        .revision = options.revision,
        .zig = zig_version,
        .target = options.target_label,
        .mode = @tagName(builtin.mode),
        .date = started[0..10],
        .time = started[11..19],
        .listen = config.listen,
        .workers = raw.workers,
        .routes = config.routes.len,
        .routes_s = if (config.routes.len == 1) "" else "s",
        .route_proxy = route_proxy,
        .fallback = fallback,
        .connections = raw.max_connections,
        .handshakes = raw.max_handshakes,
        .buffers = Reservation{ .bytes = config.bufferBytes() },
        .hello = Timeout{ .ms = raw.hello_timeout_ms },
        .connect = Timeout{ .ms = raw.connect_timeout_ms },
        .idle = Timeout{ .ms = raw.idle_timeout_ms },
        .per_ip = PerIpSummary{ .limits = raw.per_ip },
        // Nominal marks from admission.zig, before rounding to local pool sizes.
        .adaptive = if (raw.adaptive_admission) "enabled · 87.5% / 75%" else "disabled",
        .level = @tagName(log.level),
    }) catch unreachable;
    log.sink.write(log.sink.context, bytes);
}

const PerIpSummary = struct {
    limits: PerIp,

    pub fn format(self: PerIpSummary, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const ip = self.limits;
        if (!ip.enabled()) return w.writeAll("disabled");
        if (ip.max_handshakes != 0) {
            try w.print("{d} handshake{s}", .{ ip.max_handshakes, if (ip.max_handshakes == 1) "" else "s" });
        }
        if (ip.max_connections != 0) {
            if (ip.max_handshakes != 0) try w.writeAll(" · ");
            try w.print("{d} connection{s}", .{ ip.max_connections, if (ip.max_connections == 1) "" else "s" });
        }
        if (ip.rate_per_second != 0) {
            if (ip.max_handshakes == 0 and ip.max_connections == 0) try w.writeAll("rate only");
            try w.print("\n  │  Rate         {d}/s · burst {d}", .{ ip.rate_per_second, ip.capacity() });
        }
    }
};

const Timeout = struct {
    ms: u32,

    pub fn format(self: Timeout, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.ms == 0) return w.writeAll("disabled");
        if (self.ms % 60000 == 0) return w.print("{d}m", .{self.ms / 60000});
        if (self.ms % 1000 == 0) return w.print("{d}s", .{self.ms / 1000});
        try w.print("{d}ms", .{self.ms});
    }
};

const Reservation = struct {
    bytes: u64,

    pub fn format(self: Reservation, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const units = [_][]const u8{ "B", "KiB", "MiB", "GiB" };
        // Config caps the reservation at 1 GiB. Round from the exact byte
        // count at each scale so a carry to 1024 selects the next unit.
        const scaled = self.bytes * 100;
        var hundredths = scaled;
        var divisor: u64 = 1;
        var unit: usize = 0;
        while (hundredths >= 1024 * 100 and unit + 1 < units.len) : (unit += 1) {
            divisor *= 1024;
            hundredths = (scaled + divisor / 2) / divisor;
        }
        try w.print("{d}", .{hundredths / 100});
        const fraction = hundredths % 100;
        if (fraction != 0) {
            try w.print(".{d}", .{fraction / 10});
            if (fraction % 10 != 0) try w.print("{d}", .{fraction % 10});
        }
        try w.print(" {s}", .{units[unit]});
    }
};

test "banner shows only enabled per-IP limits and the effective burst" {
    try std.testing.expectFmt("disabled", "{f}", .{PerIpSummary{ .limits = .{} }});
    try std.testing.expectFmt("1 handshake", "{f}", .{PerIpSummary{ .limits = .{ .max_handshakes = 1 } }});
    try std.testing.expectFmt("1 connection", "{f}", .{PerIpSummary{ .limits = .{ .max_connections = 1 } }});
    const rate: PerIpSummary = .{ .limits = .{ .rate_per_second = 20 } };
    try std.testing.expectFmt("rate only\n  │  Rate         20/s · burst 20", "{f}", .{rate});
    const all: PerIpSummary = .{ .limits = .{ .max_handshakes = 8, .max_connections = 64, .rate_per_second = 20, .burst = 40 } };
    try std.testing.expectFmt("8 handshakes · 64 connections\n  │  Rate         20/s · burst 40", "{f}", .{all});
}

test "banner rounds the whole reservation to at most two decimals" {
    const mib = 1024 * 1024;
    try std.testing.expectFmt("132 MiB", "{f}", .{Reservation{ .bytes = 132 * mib + 64 * 52 }});
    try std.testing.expectFmt("132.5 MiB", "{f}", .{Reservation{ .bytes = 132 * mib + mib / 2 }});
    try std.testing.expectFmt("72.05 KiB", "{f}", .{Reservation{ .bytes = 72 * 1024 + 52 }});
    try std.testing.expectFmt("1.13 MiB", "{f}", .{Reservation{ .bytes = mib + mib / 8 }});
    try std.testing.expectFmt("1 MiB", "{f}", .{Reservation{ .bytes = mib - 1 }});
    try std.testing.expectFmt("1 GiB", "{f}", .{Reservation{ .bytes = 1024 * mib }});
}
