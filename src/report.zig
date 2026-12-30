//! Text-only SIGUSR1 presentation. The controller or single serving owner
//! formats a stable snapshot. Only trusted, canonical names reach this sink.
const std = @import("std");
const logging = @import("log.zig");
const observations = @import("observability.zig");
const Config = @import("config.zig").Config;
const Counters = @import("counters.zig").Counters;

// Even a max-u64 count times 100 percent in hundredths fits in u128.
// A missing denominator is different from a measured zero.
fn ratio(buf: *[32]u8, value: u64, count: u64, comptime percent: bool) []const u8 {
    if (count == 0) return "-";
    const scale = if (percent) 10000 else 100;
    const scaled = (@as(u128, value) * scale + count / 2) / count;
    return std.mem.print(buf, "{d}.{d:0>2}" ++ (if (percent) "%" else ""), .{ scaled / 100, scaled % 100 }) catch unreachable;
}

pub const Report = struct {
    sink: logging.Sink,
    buffer: [4096]u8 = undefined,
    len: usize = 0,
    has_routes: bool = false,

    // Write only whole lines. A large route table must never hold the sink
    // lock across the entire report. The longest row has a 253-byte DNS name
    // and five decimal u64s. Failed partial prints are outside the used slice.
    fn line(self: *Report, comptime fmt: []const u8, args: anytype) void {
        const part = std.mem.print(self.buffer[self.len..], fmt ++ "\n", args) catch blk: {
            self.flush();
            break :blk std.mem.print(&self.buffer, fmt ++ "\n", args) catch unreachable;
        };
        self.len += part.len;
    }

    fn flush(self: *Report) void {
        if (self.len == 0) return;
        self.sink.write(self.sink.context, self.buffer[0..self.len]);
        self.len = 0;
    }

    fn nonzero(self: *Report, comptime label: []const u8, count: u64) void {
        if (count != 0) self.line("  │  {s: <22} {d}", .{ label, count });
    }

    pub fn begin(self: *Report, config: *const Config, c: *const Counters, owners: []const observations.Owner, totals: *const observations.Summary, uptime_ms: u64) void {
        const raw = config.raw.value;
        const stamp = logging.utcNow();
        const seconds = uptime_ms / 1000;
        var buf: [32]u8 = undefined;
        self.line("\n  ┌─ Zigveil Statistics ─────────────────── {s} {s} UTC", .{ stamp[0..10], stamp[11..19] });
        self.line("  │  Uptime       {d}h {d:0>2}m {d:0>2}s", .{ seconds / 3600, seconds / 60 % 60, seconds % 60 });
        self.line("  │\n  ├─ Overview", .{});
        self.line("  │  Active       {d} / {d}    Handshakes  {d} / {d}", .{ c.active, raw.max_connections, totals.staged, raw.max_handshakes });
        self.line("  │  Accepted     {d}    Routed  {d}    Closed  {d}", .{ c.accepted, c.routed, c.closed });
        self.line("  │  Rejected     {d} ({s})", .{ c.rejected, ratio(&buf, c.rejected, c.accepted, true) });
        self.line("  │  Traffic      ↑ {f}  ↓ {f}", .{ logging.Bytes.total(c.bytes_client_to_backend), logging.Bytes.total(c.bytes_backend_to_client) });
        self.nonzero("Accept errors", c.accept_errors);
        self.nonzero("Connect failures", c.connect_failures);

        self.line("  │\n  ├─ Workers", .{});
        self.line("  │           Connections          Handshakes", .{});
        self.line("  │           Now   Peak    Max    Now   Peak    Max   Accepted   Rejected", .{});
        for (owners, 0..) |owner, i| {
            const p = owner.pool(config, i);
            self.line("  │  W{d: <2}    {d: >5}  {d: >5}  {d: >5}  {d: >5}  {d: >5}  {d: >5}  {d: >9}  {d: >9}", .{
                i, p.connections, p.peak_connections, p.max_connections, p.handshakes, p.peak_handshakes, p.max_handshakes, owner.counts.accepted, owner.counts.rejected,
            });
            if (p.handshakes != 0)
                self.line("  │         Hello {d} · Connecting {d} · Prefix {d}", .{ p.hello, p.connecting, p.prefix });
            if (raw.adaptive_admission)
                self.line("  │         Adaptive {s} · Entries {d} · Exits {d}", .{ p.adaptive, p.pressure_entries, p.pressure_exits });
        }

        self.line("  │\n  ├─ Admission", .{});
        if (raw.adaptive_admission)
            self.line("  │  Adaptive     {d} / {d} workers under pressure", .{ totals.pressured, owners.len })
        else
            self.line("  │  Adaptive     disabled", .{});
        const r = totals.rejections;
        if (c.rejected == 0) self.line("  │  No rejections", .{}) else self.line("  │  Rejections by cause", .{});
        inline for (@typeInfo(observations.Rejections).@"struct".field_names) |name| {
            self.nonzero(logging.warningLabel(@field(logging.Warning, name)), @field(r, name));
        }

        self.line("  │\n  ├─ Routing", .{});
        const named = c.routed -% c.fallback_routed;
        self.line("  │  SNI          {d} ({s})", .{ named, ratio(&buf, named, c.routed, true) });
        if (config.fallback != null) {
            self.line("  │  Fallback     {d} ({s})", .{ c.fallback_routed, ratio(&buf, c.fallback_routed, c.routed, true) });
        } else self.line("  │  Fallback     disabled", .{});
        self.nonzero("  Unknown SNI", c.unknown_sni);
        self.nonzero("  Missing SNI", c.missing_sni);
        self.nonzero("  Invalid ClientHello", c.invalid_client_hello);
        if (config.fallback != null) self.nonzero("  Partial hello timeout", totals.expiries.hello_partial);

        self.line("  │\n  ├─ Setup timings (ms)", .{});
        self.line("  │                     Avg        Max     Samples   Incomplete", .{});
        self.timing("ClientHello", totals.timings.hello);
        self.timing("Connect", totals.timings.connect);
        self.timing("Prefix", totals.timings.prefix);
        self.timing("Staging", totals.timings.staging);
    }

    fn timing(self: *Report, label: []const u8, t: observations.Timing) void {
        var buf: [32]u8 = undefined;
        const avg = ratio(&buf, t.total_ms, t.samples, false);
        if (t.samples == 0) {
            self.line("  │  {s: <12}         -          -           0            0", .{label});
        } else self.line("  │  {s: <12} {s: >9}  {d: >9}  {d: >10}  {d: >11}", .{ label, avg, t.max_ms, t.samples, t.incomplete });
    }

    pub fn route(self: *Report, label: []const u8, row: observations.RouteStats) void {
        if (!self.has_routes) {
            self.line("  │\n  ├─ Routes", .{});
            self.line("  │  Selected  Active    Fail  Timeout  Prefix sent  Route", .{});
            self.has_routes = true;
        }
        // Keep the variable-width name last. Never truncate a distinguishing suffix.
        self.line("  │  {d: >8}  {d: >6}  {d: >6}  {d: >7}  {d: >11}  {s}", .{
            row.selected, row.active, row.connect_failures, row.connect_timeouts, row.prefix_complete, label,
        });
    }

    pub fn finish(self: *Report, c: *const Counters, totals: *const observations.Summary, connect_timeouts: u64, sockets: observations.Sockets) void {
        const t = totals.expiries;
        self.line("  │\n  ├─ Timeouts     {d}", .{c.timeouts});
        if (c.timeouts != 0) {
            self.line("  │  Hello        Empty {d} · Partial {d}", .{ t.hello_empty, t.hello_partial });
            self.line("  │  Connect      {d}    Prefix  {d}    Idle  {d}", .{ connect_timeouts, t.prefix, t.idle });
        }
        if (sockets.client.any() or sockets.backend.any()) {
            self.line("  │\n  ├─ Disconnects  {d}", .{sockets.resets_and_pipes});
            self.line("  │                Reset   Broken pipe      Total", .{});
            self.disconnects("Client", sockets.client);
            self.disconnects("Backend", sockets.backend);
        }
        if (c.io_errors != 0) {
            self.line("  │\n  ├─ I/O errors   {d} including disconnects", .{c.io_errors});
            self.line("  │                 Read    Write   Shutdown   Socket", .{});
            self.line("  │  Client     {d: >8} {d: >8} {d: >10} {d: >8}", .{ c.client_read_errors, c.client_write_errors, c.client_shutdown_errors, c.client_socket_errors });
            self.line("  │  Backend    {d: >8} {d: >8} {d: >10} {d: >8}", .{ c.backend_read_errors, c.backend_write_errors, c.backend_shutdown_errors, c.backend_socket_errors });
        }
        self.nonzero("Not connected", c.not_connected);
        self.nonzero("Aborted", c.connection_aborts);
        self.nonzero("Socket timeout", c.socket_timeouts);
        self.nonzero("Network errors", c.network_errors);
        self.nonzero("Unexpected errno", c.other_io_errors);
        self.nonzero("Zero writes", c.zero_writes);
        self.nonzero("Last unexpected errno", c.last_other_io_errno);
        self.line("  │\n  └─ Other I/O errors  {d}", .{sockets.remaining});
        self.flush();
    }

    fn disconnects(self: *Report, label: []const u8, d: observations.Disconnects) void {
        self.line("  │  {s: <10} {d: >8}  {d: >12}  {d: >9}", .{ label, d.connection_resets, d.broken_pipes, d.connection_resets +% d.broken_pipes });
    }
};

test "averages and percentages round only once and handle empty or max-width inputs" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("-", ratio(&buf, 0, 0, true));
    try std.testing.expectEqualStrings("0.00", ratio(&buf, 0, 1, false));
    try std.testing.expectEqualStrings("435.55", ratio(&buf, 4914264, 11283, false));
    try std.testing.expectEqualStrings("0.12%", ratio(&buf, 13, 11296, true));
    try std.testing.expectEqualStrings("1844674407370955161500.00%", ratio(&buf, std.math.maxInt(u64), 1, true));
}

test "large route tables split into bounded writes only between rows" {
    const name: [253]u8 = @splat('x');
    const Probe = struct {
        writes: usize = 0,
        rows: usize = 0,
        valid: bool = true,

        fn write(context: ?*anyopaque, bytes: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.writes += 1;
            self.valid = self.valid and bytes.len <= 4096 and std.mem.startsWith(u8, bytes, "  │") and std.mem.endsWith(u8, bytes, "\n");
            self.rows += std.mem.count(u8, bytes, &name);
        }
    };
    var probe: Probe = .{};
    var report: Report = .{ .sink = .{ .context = &probe, .write = Probe.write } };
    const max = std.math.maxInt(u64);
    for (0..1024) |_| report.route(&name, .{ .selected = max, .active = max, .connect_failures = max, .connect_timeouts = max, .prefix_complete = max });
    report.flush();
    try std.testing.expect(probe.valid and probe.writes > 1);
    try std.testing.expectEqual(@as(usize, 1024), probe.rows);
}
