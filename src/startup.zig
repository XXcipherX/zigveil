//! Process startup identity and the one-time text banner.
const std = @import("std");
const builtin = @import("builtin");
const options = @import("build_options");
const Config = @import("config.zig").Config;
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
    \\  │  SNI          {[routes]d} route{[routes_s]s}
    \\  │  Fallback     {[fallback]s}
    \\  │
    \\  ├─ Resources
    \\  │  Connections  {[connections]d}
    \\  │  Handshakes   {[handshakes]d}
    \\  │  Buffers      {[buffers]f} reserved
    \\  │  Timeouts     hello {[hello]f} · connect {[connect]f} · idle {[idle]f}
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
                raw.listen, raw.workers, raw.max_connections, raw.max_handshakes, logging.Bytes{ .value = Config.bufferBytes(raw) },
            });
        } else {
            log.message(if (log.worker_id != null) .debug else .info, "started", "listening on {s}; capacity={d} handshakes={d} buffers={f}", .{
                raw.listen, raw.max_connections, raw.max_handshakes, logging.Bytes{ .value = Config.bufferBytes(raw) },
            });
        }
        return;
    }
    // Only the controller has unpartitioned totals in multi-worker mode.
    if (log.worker_id != null) return;
    const fallback: []const u8 = if (config.fallback == null)
        "disabled"
    else if (raw.fallback_proxy_protocol == 2)
        "enabled · PROXY v2"
    else
        "enabled · raw TCP";

    const started = logging.utcNow(); // YYYY-MM-DDTHH:MM:SSZ
    // No raw configuration strings. Allow 64 bytes for the numeric endpoint,
    // 64 for identity/time and 256 for flags, counts, units and durations.
    var storage: [banner.len + options.target_label.len + 384]u8 = undefined;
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
        .fallback = fallback,
        .connections = raw.max_connections,
        .handshakes = raw.max_handshakes,
        .buffers = Reservation{ .bytes = Config.bufferBytes(raw) },
        .hello = Timeout{ .ms = raw.hello_timeout_ms },
        .connect = Timeout{ .ms = raw.connect_timeout_ms },
        .idle = Timeout{ .ms = raw.idle_timeout_ms },
        .level = @tagName(log.level),
    }) catch unreachable;
    log.sink.write(log.sink.context, bytes);
}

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

test "banner rounds the whole reservation to at most two decimals" {
    const mib = 1024 * 1024;
    try std.testing.expectFmt("132 MiB", "{f}", .{Reservation{ .bytes = 132 * mib + 64 * 52 }});
    try std.testing.expectFmt("132.5 MiB", "{f}", .{Reservation{ .bytes = 132 * mib + mib / 2 }});
    try std.testing.expectFmt("72.05 KiB", "{f}", .{Reservation{ .bytes = 72 * 1024 + 52 }});
    try std.testing.expectFmt("1.13 MiB", "{f}", .{Reservation{ .bytes = mib + mib / 8 }});
    try std.testing.expectFmt("1 MiB", "{f}", .{Reservation{ .bytes = mib - 1 }});
    try std.testing.expectFmt("1 GiB", "{f}", .{Reservation{ .bytes = 1024 * mib }});
}
