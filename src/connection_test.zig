const std = @import("std");
const Config = @import("config.zig").Config;
const Address = @import("config.zig").Address;
const engine = @import("connection.zig");
const Counters = @import("counters.zig").Counters;
const fixture = @import("test_hello.zig");
const outcome = @import("io_result.zig");
const relay_pipe = @import("relay_pipe.zig");
const proxy_protocol = @import("proxy_protocol.zig");
const observations = @import("observability.zig");

const FakePipe = struct { data: [65536]u8 = undefined, len: usize = 0 };

const Endpoint = struct {
    input: []const u8 = "",
    offset: usize = 0,
    first_read: ?[*]u8 = null,
    output: [327680]u8 = undefined,
    length: usize = 0,
    max_read: usize = 65536,
    splice_zero_at: ?usize = null,
    max_write: usize = 65536,
    writes_left: ?usize = null,
    eof: bool = false,
    blocked: bool = false,
    read_error: ?outcome.Errno = null,
    write_error: ?outcome.Errno = null,
    shutdown_error: ?outcome.Errno = null,
    socket_error: ?outcome.Errno = null,
    fins: usize = 0,
    error_checks: usize = 0,
};

const Fake = struct {
    metrics: @import("metrics.zig").Metrics = .{},
    client: Endpoint = .{},
    backend: Endpoint = .{},
    connect_failed: bool = false,
    finish_failed: bool = false,
    immediate: bool = true,
    connects: usize = 0,
    completions: usize = 0,
    destination: ?Address = null,
    proxy_queries: usize = 0,
    proxy_error: ?outcome.Errno = null,
    proxy_unsupported: bool = false,
    peer: Address = .{ .ip4 = .{ .bytes = .{ 192, 0, 2, 9 }, .port = 4660 } },
    local: Address = .{ .ip4 = .{ .bytes = .{ 198, 51, 100, 7 }, .port = 443 } },
    use_pipes: bool = false,
    pipes: [2]FakePipe = .{ .{}, .{} },
    open_attempts: usize = 0,
    pipe_fds_closed: usize = 0,
    pipe_read_blocked: bool = false,
    pipe_page_full: bool = false,
    max_splice_read: usize = 32,
    pipe_capacity: usize = 32,
    splice_reads: usize = 0,
    splice_reads_by_direction: [2]usize = .{ 0, 0 },
    splice_bytes_by_direction: [2]usize = .{ 0, 0 },
    shared_open: bool = false,
    pipe_attempted: bool = false,
    reclaim_error: ?outcome.Errno = null,

    fn endpoint(self: *Fake, fd: i32) *Endpoint {
        std.debug.assert(fd == 1 or fd == 2);
        return if (fd == 1) &self.client else &self.backend;
    }

    pub fn recv(self: *Fake, fd: i32, bytes: []u8) outcome.Result(usize) {
        const e = self.endpoint(fd);
        if (e.read_error) |err| return .{ .err = err };
        const n = @min(bytes.len, @min(e.max_read, e.input.len - e.offset));
        if (n == 0) return if (e.eof) .{ .ok = 0 } else .{ .err = .AGAIN };
        if (e.first_read == null) e.first_read = bytes.ptr;
        @memcpy(bytes[0..n], e.input[e.offset..][0..n]);
        e.offset += n;
        return .{ .ok = n };
    }

    pub fn send(self: *Fake, fd: i32, bytes: []const u8) outcome.Result(usize) {
        const e = self.endpoint(fd);
        if (e.write_error) |err| return .{ .err = err };
        if (e.blocked or e.writes_left == 0) return .{ .err = .AGAIN };
        const n = @min(bytes.len, @min(e.max_write, e.output.len - e.length));
        @memcpy(e.output[e.length..][0..n], bytes[0..n]);
        e.length += n;
        if (e.writes_left) |*left| left.* -= 1;
        return .{ .ok = n };
    }

    pub fn shutdown(self: *Fake, fd: i32) outcome.Result(void) {
        const e = self.endpoint(fd);
        e.fins += 1;
        return if (e.shutdown_error) |err| .{ .err = err } else .{ .ok = {} };
    }

    pub fn checkSocketError(self: *Fake, fd: i32) outcome.Result(void) {
        const e = self.endpoint(fd);
        e.error_checks += 1;
        return if (e.socket_error) |err| .{ .err = err } else .{ .ok = {} };
    }

    pub fn prepareProxyHeader(self: *Fake, fd: i32, header: *[proxy_protocol.max_header_bytes]u8) proxy_protocol.PrepareResult {
        std.debug.assert(fd == 1);
        self.proxy_queries += 1;
        if (self.proxy_error) |err| return .{ .err = err };
        if (self.proxy_unsupported) return .unsupported;
        return .{ .ok = proxy_protocol.encode(header, self.peer, self.local) catch return .unsupported };
    }

    pub fn startConnect(self: *Fake, destination: Address) outcome.Result(engine.Connect) {
        self.connects += 1;
        self.destination = destination;
        if (self.connect_failed) return .{ .err = .CONNREFUSED };
        return .{ .ok = .{ .fd = 2, .complete = self.immediate } };
    }

    pub fn finishConnect(self: *Fake, _: i32) outcome.Result(void) {
        self.completions += 1;
        return if (self.finish_failed) .{ .err = .CONNREFUSED } else .{ .ok = {} };
    }

    pub fn openRelayPipes(self: *Fake, _: usize, _: u64) ?relay_pipe.Pair {
        if (!self.pipe_attempted) self.open_attempts += 1;
        if (self.pipe_attempted and !self.shared_open) return null;
        self.pipe_attempted = true;
        if (!self.use_pipes) return null;
        if (!self.shared_open) self.pipes = .{ .{}, .{} };
        self.shared_open = true;
        return .{ .{ .fds = .{ 10, 11 }, .capacity = self.pipe_capacity }, .{ .fds = .{ 12, 13 }, .capacity = self.pipe_capacity } };
    }

    pub fn readRelayPipe(self: *Fake, fd: i32, bytes: []u8) outcome.Result(usize) {
        if (self.reclaim_error) |err| return .{ .err = err };
        const pipe = &self.pipes[if (fd == 10) @as(usize, 0) else 1];
        const n = @min(bytes.len, pipe.len);
        @memcpy(bytes[0..n], pipe.data[0..n]);
        @memmove(pipe.data[0 .. pipe.len - n], pipe.data[n..pipe.len]);
        pipe.len -= n;
        return .{ .ok = n };
    }

    pub fn disableSharedPipes(self: *Fake) void {
        if (self.shared_open) self.pipe_fds_closed += 4;
        self.shared_open = false;
        self.use_pipes = false;
        self.pipes = .{ .{}, .{} };
    }

    pub fn spliceRead(self: *Fake, source: i32, fd: i32, bytes: usize) outcome.Result(usize) {
        self.splice_reads += 1;
        self.splice_reads_by_direction[@intFromBool(source == 2)] += 1;
        std.debug.assert(fd == 11 or fd == 13);
        const pipe = &self.pipes[if (fd == 11) @as(usize, 0) else 1];
        if (self.pipe_read_blocked or (self.pipe_page_full and pipe.len != 0)) return .{ .err = .AGAIN };
        // A TCP urgent mark with FIN can stop splice while recv still has data.
        const input = self.endpoint(source);
        if (input.splice_zero_at == input.offset) return .{ .ok = 0 };
        const result = self.recv(source, pipe.data[pipe.len..][0..@min(bytes, @min(self.max_splice_read, pipe.data.len - pipe.len))]);
        switch (result) {
            .ok => |n| {
                pipe.len += n;
                self.splice_bytes_by_direction[@intFromBool(source == 2)] += n;
            },
            .err => {},
        }
        return result;
    }

    pub fn spliceWrite(self: *Fake, fd: i32, target: i32, bytes: usize) outcome.Result(usize) {
        std.debug.assert(fd == 10 or fd == 12);
        const pipe = &self.pipes[if (fd == 10) @as(usize, 0) else 1];
        const result = self.send(target, pipe.data[0..@min(pipe.len, bytes)]);
        switch (result) {
            .ok => |n| {
                @memmove(pipe.data[0 .. pipe.len - n], pipe.data[n..pipe.len]);
                pipe.len -= n;
            },
            .err => {},
        }
        return result;
    }
};

const Rig = struct {
    stage: [65536 + proxy_protocol.max_header_bytes]u8 = undefined,
    input: [65536]u8 = undefined,
    forward: [32]u8 = undefined,
    reverse: [32]u8 = undefined,
    conn: engine.Connection = undefined,
    io: Fake = .{},
    counts: Counters = .{},
    now: u64 = 1,

    fn init(self: *Rig, options: fixture.Options) void {
        const wire = fixture.make(&self.input, options);
        self.conn = engine.Connection.init(1, &self.stage, &self.forward, &self.reverse, 0);
        self.io.client.input = wire;
    }

    fn drive(self: *Rig, config: *const Config, times: usize) void {
        for (0..times) |_| {
            self.conn.drive(&self.io, config, self.now, true, &self.counts);
        }
    }

    fn relay(self: *Rig) void {
        self.init(.{});
        self.conn.state = .relaying;
        self.conn.stage = null;
        self.conn.backend = 2;
        self.io.client.input = "";
    }
};

fn testConfig() !Config {
    return Config.parse(std.testing.allocator,
        \\{"listen":"127.0.0.1:8443","routes":[{"sni":"example.com","backend":"127.0.0.1:9443"}]}
    );
}

const operation_fields = [_][]const u8{ "client_read_errors", "client_write_errors", "backend_read_errors", "backend_write_errors", "client_shutdown_errors", "backend_shutdown_errors", "client_socket_errors", "backend_socket_errors" };
const cause_fields = [_][]const u8{ "connection_resets", "broken_pipes", "not_connected", "connection_aborts", "socket_timeouts", "network_errors", "other_io_errors", "zero_writes" };

fn expectIoConsistent(counts: Counters) !void {
    var operations: u64 = 0;
    inline for (operation_fields) |field| operations +%= @field(counts, field);
    var causes: u64 = 0;
    inline for (cause_fields) |field| causes +%= @field(counts, field);
    try std.testing.expectEqual(counts.io_errors, operations);
    try std.testing.expectEqual(counts.io_errors, causes);
}

fn expectIoEvent(counts: Counters, operation: []const u8, cause: []const u8) !void {
    try std.testing.expectEqual(@as(u64, 1), counts.io_errors);
    inline for (operation_fields) |field| try std.testing.expectEqual(@as(u64, if (std.mem.eql(u8, field, operation)) 1 else 0), @field(counts, field));
    inline for (cause_fields) |field| try std.testing.expectEqual(@as(u64, if (std.mem.eql(u8, field, cause)) 1 else 0), @field(counts, field));
    try expectIoConsistent(counts);
}

test "coalesced prefix survives blocked and partial writes; both FINs follow all bytes" {
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    var rig: Rig = .{};
    rig.init(.{ .name = "ExAmPle.com" });
    const hello_len = rig.io.client.input.len;
    @memcpy(rig.input[hello_len..][0..5], "EXTRA");
    rig.io.client.input = rig.input[0 .. hello_len + 5];
    rig.io.client.eof = true;
    rig.io.backend.input = "response-after-client-fin";
    rig.io.backend.eof = true;
    rig.io.backend.blocked = true;
    rig.drive(&config, 1);
    try std.testing.expectEqual(hello_len + 5, rig.conn.stage_len);
    try std.testing.expectEqual(@as(usize, 0), rig.io.backend.length);
    try std.testing.expect(!rig.conn.interest(false).read);
    try std.testing.expect(rig.conn.interest(true).write);
    rig.io.backend.blocked = false;
    rig.io.backend.max_write = 3;
    rig.io.client.max_write = 2;
    rig.drive(&config, 50);
    try std.testing.expectEqualSlices(u8, rig.io.client.input, rig.io.backend.output[0..rig.io.backend.length]);
    try std.testing.expectEqualStrings(rig.io.backend.input, rig.io.client.output[0..rig.io.client.length]);
    try std.testing.expectEqual(@as(usize, 1), rig.io.client.fins);
    try std.testing.expectEqual(@as(usize, 1), rig.io.backend.fins);
    try std.testing.expectEqual(engine.State.closed, rig.conn.state);
    try std.testing.expectEqual(engine.CloseReason.complete, rig.conn.reason);
    try std.testing.expectEqual(@as(u64, hello_len + 5), rig.counts.bytes_client_to_backend);
    try std.testing.expectEqual(@as(u64, 0), rig.counts.io_errors);
    try expectIoConsistent(rig.counts);
}

test "one byte TCP deliveries and multi-record parsing route exactly once" {
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    var rig: Rig = .{};
    rig.init(.{ .fragment_bytes = 3 });
    rig.io.client.max_read = 1;
    rig.drive(&config, 100);
    try std.testing.expectEqual(@as(usize, 1), rig.io.connects);
    try std.testing.expectEqual(@as(u64, 1), rig.counts.routed);
    try std.testing.expectEqualSlices(u8, rig.io.client.input, rig.io.backend.output[0..rig.io.backend.length]);
}

test "backpressure bounds read-ahead, and client half-close permits a later reply" {
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    var rig: Rig = .{};
    rig.relay();
    rig.io.client.input = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    rig.io.client.eof = true;
    rig.io.backend.blocked = true;
    rig.drive(&config, 10);
    try std.testing.expectEqual(@as(usize, 32), rig.io.client.offset);
    try std.testing.expectEqual(@as(usize, 32), rig.conn.to_backend.buffer.len);
    try std.testing.expect(!rig.conn.interest(false).read);
    try std.testing.expect(rig.conn.interest(true).write);
    rig.io.backend.blocked = false;
    rig.io.backend.max_write = 1;
    rig.drive(&config, 10);
    try std.testing.expectEqual(@as(usize, 1), rig.io.backend.fins);
    try std.testing.expectEqual(engine.State.relaying, rig.conn.state);
    rig.io.backend.input = "reply";
    rig.io.backend.eof = true;
    rig.drive(&config, 10);
    try std.testing.expectEqual(engine.State.closed, rig.conn.state);
    try std.testing.expectEqualStrings("reply", rig.io.client.output[0..rig.io.client.length]);
    try std.testing.expectEqualSlices(u8, rig.io.client.input, rig.io.backend.output[0..rig.io.backend.length]);
}

test "byte fairness yields before another read and lets the opposite FIN progress" {
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    var rig: Rig = .{};
    rig.relay();
    var payload: [engine.relay_byte_budget + 23]u8 = undefined;
    for (&payload, 0..) |*byte, i| byte.* = @truncate(i);
    var forward: [65536]u8 = undefined;
    rig.conn.to_backend.buffer = .{ .data = &forward };
    rig.io.client.input = &payload;
    rig.io.client.eof = true;
    rig.io.backend.input = "reply";
    rig.io.backend.eof = true;
    rig.drive(&config, 1);
    try std.testing.expectEqual(@as(usize, engine.relay_byte_budget), rig.io.client.offset);
    try std.testing.expectEqual(@as(usize, 0), rig.conn.to_backend.buffer.len);
    try std.testing.expect(rig.conn.interest(false).read);
    try std.testing.expect(!rig.conn.interest(true).write);
    try std.testing.expectEqualStrings("reply", rig.io.client.output[0..rig.io.client.length]);
    try std.testing.expectEqual(@as(usize, 1), rig.io.client.fins);
    try std.testing.expectEqual(@as(usize, 0), rig.io.backend.fins);
    rig.drive(&config, 1);
    try std.testing.expectEqualSlices(u8, &payload, rig.io.backend.output[0..rig.io.backend.length]);
    try std.testing.expectEqual(@as(usize, 1), rig.io.backend.fins);
    try std.testing.expectEqual(engine.State.closed, rig.conn.state);
}

test "tiny reads never accumulate into splice eligibility; a large opaque read qualifies" {
    if (!relay_pipe.enabled) return error.SkipZigTest;
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    var rig: Rig = .{};
    rig.relay();
    var forward: [65536]u8 = undefined;
    rig.conn.to_backend.buffer = .{ .data = &forward };
    const payload: [32768]u8 = @splat(0xa7);
    rig.io.client.input = &payload;
    rig.io.client.max_read = 64;
    rig.drive(&config, 12);
    try std.testing.expectEqual(payload.len, rig.io.backend.length);
    try std.testing.expect(!rig.conn.to_backend.splice_eligible);
    try std.testing.expectEqual(@as(usize, 0), rig.io.open_attempts);
    rig.io.client.offset = 0;
    rig.io.client.max_read = 16384;
    rig.drive(&config, 1);
    try std.testing.expect(rig.conn.to_backend.splice_eligible);
    try std.testing.expectEqual(@as(usize, 1), rig.io.open_attempts);
    rig.drive(&config, 1);
    try std.testing.expectEqual(@as(usize, 1), rig.io.open_attempts);
}

test "shared pipes spill before yielding and never mix two connections" {
    if (!relay_pipe.enabled) return error.SkipZigTest;
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    var rig: Rig = .{};
    rig.relay();
    rig.conn.to_backend.splice_eligible = true;
    rig.conn.to_client.splice_eligible = true;
    rig.io.use_pipes = true;
    const first = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    rig.io.client.input = first;
    rig.io.backend.blocked = true;
    rig.drive(&config, 1);
    const first_offset = rig.io.client.offset;
    try std.testing.expectEqual(@as(usize, 32), rig.conn.to_backend.buffer.len);
    try std.testing.expectEqual(@as(usize, 0), rig.io.pipes[0].len);
    try std.testing.expectEqual(@as(usize, 0), rig.io.pipes[1].len);
    var stage: [64]u8 = undefined;
    var forward: [32]u8 = undefined;
    var reverse: [32]u8 = undefined;
    var second = engine.Connection.init(1, &stage, &forward, &reverse, 0);
    second.stage = null;
    second.backend = 2;
    second.state = .relaying;
    second.to_backend.splice_eligible = true;
    second.to_client.splice_eligible = true;
    rig.io.backend.blocked = false;
    rig.io.client.input = "another connection";
    rig.io.client.offset = 0;
    second.drive(&rig.io, &config, 1, true, &rig.counts);
    try std.testing.expectEqualStrings("another connection", rig.io.backend.output[0..rig.io.backend.length]);
    second.close(.stopping);
    try std.testing.expectEqual(@as(usize, 0), rig.io.pipes[0].len);
    try std.testing.expectEqual(@as(usize, 0), rig.io.pipes[1].len);
    try std.testing.expectEqual(@as(usize, 0), rig.io.pipe_fds_closed);
    rig.io.client.input = first;
    rig.io.client.offset = first_offset;
    rig.io.client.eof = true;
    rig.io.backend.max_write = 3;
    rig.io.backend.input = "reverse after FIN";
    rig.io.backend.eof = true;
    rig.drive(&config, 10);
    try std.testing.expectEqualStrings("another connection" ++ first, rig.io.backend.output[0..rig.io.backend.length]);
    try std.testing.expectEqualStrings("reverse after FIN", rig.io.client.output[0..rig.io.client.length]);
    try std.testing.expectEqual(engine.State.closed, rig.conn.state);
    try std.testing.expectEqual(engine.CloseReason.complete, rig.conn.reason);
    try std.testing.expectEqual(@as(usize, 1), rig.io.client.fins);
    try std.testing.expectEqual(@as(usize, 1), rig.io.backend.fins);
    try std.testing.expectEqual(@as(usize, 1), rig.io.open_attempts);
    try std.testing.expectEqual(@as(usize, 0), rig.io.pipes[0].len);
    try std.testing.expectEqual(@as(usize, 0), rig.io.pipes[1].len);
    rig.io.disableSharedPipes();
    rig.io.disableSharedPipes();
    try std.testing.expectEqual(@as(usize, 4), rig.io.pipe_fds_closed);
}

test "shared pipe reset discards pending data; reclamation failure disables the fast path" {
    if (!relay_pipe.enabled) return error.SkipZigTest;
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    for (0..3) |fault| {
        const reclaim_failure = fault == 2;
        var rig: Rig = .{};
        rig.relay();
        rig.conn.to_backend.splice_eligible = true;
        rig.conn.to_client.splice_eligible = true;
        rig.io.use_pipes = true;
        rig.io.client.input = "pending bytes";
        if (reclaim_failure) {
            rig.io.backend.blocked = true;
            rig.io.reclaim_error = .BADF;
        } else rig.io.backend.write_error = if (fault == 0) .CONNRESET else .PIPE;
        rig.drive(&config, 1);
        try std.testing.expectEqual(engine.State.closed, rig.conn.state);
        try std.testing.expectEqual(@as(usize, 0), rig.io.pipes[0].len);
        try std.testing.expectEqual(@as(usize, 0), rig.io.pipes[1].len);
        try expectIoEvent(rig.counts, if (reclaim_failure) "client_read_errors" else "backend_write_errors", if (reclaim_failure) "other_io_errors" else if (fault == 0) "connection_resets" else "broken_pipes");
        try std.testing.expectEqual(@as(usize, if (reclaim_failure) 4 else 0), rig.io.pipe_fds_closed);
    }
}

test "short-message phase returns to buffering and a later large read restores splice" {
    if (!relay_pipe.enabled) return error.SkipZigTest;
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    var rig: Rig = .{};
    rig.relay();
    rig.conn.to_backend.splice_eligible = true;
    rig.io.use_pipes = true;
    const tiny_phase: [2240]u8 = @splat(0x31);
    rig.io.pipe_capacity = 65536;
    rig.io.client.input = &tiny_phase;
    rig.drive(&config, 1);
    try std.testing.expectEqual(@as(u8, 32), rig.conn.to_backend.short_reads);
    const splice_reads = rig.io.splice_reads;
    rig.drive(&config, 2);
    try std.testing.expect(!rig.conn.to_backend.splice_eligible);
    try std.testing.expectEqual(splice_reads, rig.io.splice_reads);
    try std.testing.expectEqualSlices(u8, &tiny_phase, rig.io.backend.output[0..rig.io.backend.length]);
    try std.testing.expectEqual(@as(usize, 0), rig.io.pipe_fds_closed);
    var ring: [65536]u8 = undefined;
    rig.conn.to_backend.buffer = .{ .data = &ring };
    const bulk_phase: [32768]u8 = @splat(0xc4);
    rig.io.client.input = &bulk_phase;
    rig.io.client.offset = 0;
    rig.io.backend.length = 0;
    rig.io.client.max_read = 16384;
    rig.io.max_splice_read = 65536;
    rig.drive(&config, 8);
    try std.testing.expect(rig.conn.to_backend.splice_eligible);
    try std.testing.expect(rig.io.splice_reads > splice_reads);
    try std.testing.expectEqualSlices(u8, &bulk_phase, rig.io.backend.output[0..rig.io.backend.length]);
    try std.testing.expectEqual(@as(usize, 1), rig.io.open_attempts);
}

test "direction drops the temporary borrow without growing buffered builds" {
    const PreviousDirection = struct {
        buffer: @import("buffer.zig").Buffer,
        eof: bool = false,
        fin: bool = false,
        splice_eligible: if (relay_pipe.enabled) bool else void,
        short_reads: if (relay_pipe.enabled) u8 else void,
        pipe: if (relay_pipe.enabled) ?relay_pipe.Borrowed else void = if (relay_pipe.enabled) null else {},
    };
    const removed = if (relay_pipe.enabled) @sizeOf(?relay_pipe.Borrowed) else 0;
    try std.testing.expectEqual(@sizeOf(PreviousDirection), @sizeOf(engine.Direction) + removed);
    try std.testing.expectEqual(@alignOf(PreviousDirection), @alignOf(engine.Direction));
}

test "bulk and short-message directions activate and deactivate independently" {
    if (!relay_pipe.enabled) return error.SkipZigTest;
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    for ([_]bool{ false, true }) |reverse| {
        var rig: Rig = .{};
        rig.relay();
        var forward: [65536]u8 = undefined;
        var backward: [65536]u8 = undefined;
        rig.conn.to_backend.buffer = .{ .data = &forward };
        rig.conn.to_client.buffer = .{ .data = &backward };
        rig.io.use_pipes = true;
        rig.io.pipe_capacity = 65536;
        rig.io.max_splice_read = 65536;
        const bulk_direction = if (reverse) &rig.conn.to_client else &rig.conn.to_backend;
        const short_direction = if (reverse) &rig.conn.to_backend else &rig.conn.to_client;
        const bulk_source = if (reverse) &rig.io.backend else &rig.io.client;
        const short_source = if (reverse) &rig.io.client else &rig.io.backend;
        const bulk_target = if (reverse) &rig.io.client else &rig.io.backend;
        const short_target = if (reverse) &rig.io.backend else &rig.io.client;
        const bulk_index = @intFromBool(reverse);
        const short_index = 1 - bulk_index;
        const bulk: [32768]u8 = @splat(0x9b);
        const tiny: [2240]u8 = @splat(0x31);
        bulk_source.input = &bulk;
        bulk_source.max_read = 16384;
        short_source.input = "ack";
        rig.drive(&config, 2);
        try std.testing.expect(bulk_direction.splice_eligible);
        try std.testing.expect(!short_direction.splice_eligible);
        try std.testing.expect(rig.io.splice_reads_by_direction[bulk_index] > 0);
        try std.testing.expectEqual(@as(usize, 0), rig.io.splice_reads_by_direction[short_index]);
        try std.testing.expectEqualSlices(u8, &bulk, bulk_target.output[0..bulk_target.length]);
        try std.testing.expectEqualStrings("ack", short_target.output[0..short_target.length]);

        // Qualify the other direction through actual large opaque reads.
        short_source.input = &bulk;
        short_source.offset = 0;
        short_source.max_read = 16384;
        short_target.length = 0;
        rig.drive(&config, 1);
        try std.testing.expect(short_direction.splice_eligible);
        try std.testing.expectEqualSlices(u8, &bulk, short_target.output[0..short_target.length]);

        // Bulk reads must neither reset the opposite short counter nor lose
        // their own eligibility when that short-message phase deactivates.
        short_source.input = &tiny;
        short_source.offset = 0;
        short_source.max_read = 64;
        short_target.length = 0;
        bulk_source.offset = 0;
        bulk_target.length = 0;
        rig.drive(&config, 1);
        try std.testing.expectEqual(@as(u8, 32), short_direction.short_reads);
        try std.testing.expectEqual(@as(u8, 0), bulk_direction.short_reads);
        const short_calls = rig.io.splice_reads_by_direction[short_index];
        const bulk_calls = rig.io.splice_reads_by_direction[bulk_index];
        rig.drive(&config, 1);
        try std.testing.expect(!short_direction.splice_eligible);
        try std.testing.expect(bulk_direction.splice_eligible);
        try std.testing.expectEqual(short_calls, rig.io.splice_reads_by_direction[short_index]);
        try std.testing.expect(rig.io.splice_reads_by_direction[bulk_index] > bulk_calls);
        try std.testing.expectEqualSlices(u8, &tiny, short_target.output[0..short_target.length]);
        try std.testing.expectEqualSlices(u8, &bulk, bulk_target.output[0..bulk_target.length]);
        bulk_source.eof = true;
        short_source.eof = true;
        rig.drive(&config, 2);
        try std.testing.expectEqual(engine.State.closed, rig.conn.state);
        try std.testing.expectEqual(@as(usize, 1), rig.io.client.fins);
        try std.testing.expectEqual(@as(usize, 1), rig.io.backend.fins);
        try std.testing.expectEqual(@as(u64, 0), rig.counts.io_errors);
        try std.testing.expectEqual(@as(u64, 2 * bulk.len), if (reverse) rig.counts.bytes_backend_to_client else rig.counts.bytes_client_to_backend);
        try std.testing.expectEqual(@as(u64, 3 + bulk.len + tiny.len), if (reverse) rig.counts.bytes_client_to_backend else rig.counts.bytes_backend_to_client);
        try std.testing.expectEqual(@as(usize, 0), rig.io.pipes[0].len);
        try std.testing.expectEqual(@as(usize, 0), rig.io.pipes[1].len);
        rig.io.disableSharedPipes();
        rig.io.disableSharedPipes();
        try std.testing.expectEqual(@as(usize, 4), rig.io.pipe_fds_closed);
    }
}

test "simultaneous bulk preserves both queues and FINs under partial writes" {
    if (!relay_pipe.enabled) return error.SkipZigTest;
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    var rig: Rig = .{};
    rig.relay();
    var forward: [65536]u8 = undefined;
    var backward: [65536]u8 = undefined;
    rig.conn.to_backend.buffer = .{ .data = &forward };
    rig.conn.to_client.buffer = .{ .data = &backward };
    rig.io.use_pipes = true;
    rig.io.pipe_capacity = 65536;
    rig.io.max_splice_read = 65536;
    const warmup: [16384]u8 = @splat(0x17);
    rig.io.client.input = &warmup;
    rig.io.backend.input = &warmup;
    rig.drive(&config, 1);
    try std.testing.expect(rig.conn.to_backend.splice_eligible and rig.conn.to_client.splice_eligible);
    try std.testing.expectEqualSlices(u8, &warmup, rig.io.backend.output[0..rig.io.backend.length]);
    try std.testing.expectEqualSlices(u8, &warmup, rig.io.client.output[0..rig.io.client.length]);
    const warmed_calls = rig.io.splice_reads_by_direction;
    rig.io.client.offset = 0;
    rig.io.backend.offset = 0;
    rig.io.client.length = 0;
    rig.io.backend.length = 0;
    const up: [131072]u8 = @splat(0x3a);
    const down: [131072]u8 = @splat(0xb4);
    rig.io.client.input = &up;
    rig.io.backend.input = &down;
    rig.io.client.max_read = 16384;
    rig.io.backend.max_read = 16384;
    rig.io.client.eof = true;
    rig.io.backend.eof = true;
    rig.io.client.blocked = true;
    rig.io.backend.blocked = true;
    rig.drive(&config, 1);
    try std.testing.expectEqual(@as(usize, 65536), rig.conn.to_backend.buffer.len);
    try std.testing.expectEqual(@as(usize, 65536), rig.conn.to_client.buffer.len);
    try std.testing.expect(rig.io.splice_reads_by_direction[0] > warmed_calls[0] and rig.io.splice_reads_by_direction[1] > warmed_calls[1]);
    try std.testing.expectEqual(@as(usize, 0), rig.io.client.fins);
    try std.testing.expectEqual(@as(usize, 0), rig.io.backend.fins);
    rig.io.client.blocked = false;
    rig.io.backend.blocked = false;
    // Drain each spilled ring before allowing more source data. Partial writes
    // plus buffered reads would otherwise refill it until EOF without reborrowing.
    rig.io.pipe_read_blocked = true;
    rig.drive(&config, 1);
    try std.testing.expectEqual(@as(usize, 0), rig.conn.to_backend.buffer.len);
    try std.testing.expectEqual(@as(usize, 0), rig.conn.to_client.buffer.len);
    const before_resume = rig.io.splice_bytes_by_direction;
    rig.io.pipe_read_blocked = false;
    rig.io.client.max_write = 8191;
    rig.io.backend.max_write = 8191;
    rig.drive(&config, 4);
    try std.testing.expect(rig.conn.to_backend.splice_eligible and rig.conn.to_client.splice_eligible);
    try std.testing.expectEqual(@as(usize, up.len - forward.len), rig.io.splice_bytes_by_direction[0] - before_resume[0]);
    try std.testing.expectEqual(@as(usize, down.len - backward.len), rig.io.splice_bytes_by_direction[1] - before_resume[1]);
    try std.testing.expectEqualSlices(u8, &up, rig.io.backend.output[0..rig.io.backend.length]);
    try std.testing.expectEqualSlices(u8, &down, rig.io.client.output[0..rig.io.client.length]);
    try std.testing.expectEqual(engine.State.closed, rig.conn.state);
    try std.testing.expectEqual(@as(usize, 1), rig.io.client.fins);
    try std.testing.expectEqual(@as(usize, 1), rig.io.backend.fins);
    try std.testing.expectEqual(@as(u64, 0), rig.counts.io_errors);
    try std.testing.expectEqual(@as(u64, warmup.len + up.len), rig.counts.bytes_client_to_backend);
    try std.testing.expectEqual(@as(u64, warmup.len + down.len), rig.counts.bytes_backend_to_client);
    try std.testing.expectEqual(@as(usize, 1), rig.io.open_attempts);
    try std.testing.expectEqual(@as(usize, 0), rig.io.pipes[0].len);
    try std.testing.expectEqual(@as(usize, 0), rig.io.pipes[1].len);
}

test "zero splice at an urgent mark spills earlier bytes and requires recv before FIN" {
    if (!relay_pipe.enabled) return error.SkipZigTest;
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    var rig: Rig = .{};
    rig.relay();
    rig.conn.to_backend.splice_eligible = true;
    rig.io.use_pipes = true;
    const before = "before";
    rig.io.max_splice_read = before.len;
    rig.io.client.input = before ++ "!after";
    rig.io.client.splice_zero_at = before.len;
    rig.io.client.eof = true;
    rig.io.backend.blocked = true;
    rig.io.backend.eof = true;
    rig.drive(&config, 1);
    try std.testing.expectEqual(@as(usize, 2), rig.io.splice_reads_by_direction[0]);
    try std.testing.expectEqual(before.len, rig.io.splice_bytes_by_direction[0]);
    try std.testing.expectEqual(@as(usize, 0), rig.io.pipes[0].len);
    try std.testing.expectEqualStrings(before, rig.conn.to_backend.buffer.readable());
    try std.testing.expect(!rig.conn.to_backend.eof);
    try std.testing.expectEqual(@as(usize, 0), rig.io.backend.fins);

    rig.io.backend.blocked = false;
    rig.drive(&config, 2);
    try std.testing.expectEqual(engine.State.closed, rig.conn.state);
    try std.testing.expectEqual(engine.CloseReason.complete, rig.conn.reason);
    try std.testing.expectEqualStrings(rig.io.client.input, rig.io.backend.output[0..rig.io.backend.length]);
    try std.testing.expectEqual(@as(u64, rig.io.client.input.len), rig.counts.bytes_client_to_backend);
    try std.testing.expectEqual(@as(usize, 1), rig.io.backend.fins);
    try std.testing.expectEqual(@as(usize, 1), rig.io.client.fins);
}

test "shared source EAGAIN and page-slot pressure retain independent FIN halves" {
    if (!relay_pipe.enabled) return error.SkipZigTest;
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    var rig: Rig = .{};
    rig.relay();
    rig.conn.to_backend.splice_eligible = true;
    rig.conn.to_client.splice_eligible = true;
    rig.io.use_pipes = true;
    rig.io.pipe_read_blocked = true;
    rig.io.backend.input = "reply before FIN";
    rig.io.backend.eof = true;
    rig.drive(&config, 1);
    try std.testing.expect(rig.conn.interest(true).read);
    try std.testing.expectEqual(@as(usize, 0), rig.io.client.fins);
    rig.io.pipe_read_blocked = false;
    rig.io.pipe_page_full = true;
    rig.io.max_splice_read = 8;
    rig.io.client.blocked = true;
    rig.drive(&config, 1);
    try std.testing.expectEqual(@as(usize, 8), rig.conn.to_client.buffer.len);
    try std.testing.expectEqual(@as(usize, 0), rig.io.pipes[1].len);
    try std.testing.expectEqual(@as(usize, 0), rig.io.client.fins);
    rig.io.client.blocked = false;
    rig.io.client.max_write = 1;
    rig.drive(&config, 3);
    try std.testing.expectEqualStrings("reply before FIN", rig.io.client.output[0..rig.io.client.length]);
    try std.testing.expectEqual(@as(usize, 1), rig.io.client.fins);
    try std.testing.expectEqual(engine.State.relaying, rig.conn.state);
    rig.io.client.input = "sending after the reply half closed";
    rig.io.client.eof = true;
    rig.drive(&config, 3);
    try std.testing.expectEqualSlices(u8, rig.io.client.input, rig.io.backend.output[0..rig.io.backend.length]);
    try std.testing.expectEqual(engine.State.closed, rig.conn.state);
    try std.testing.expectEqual(@as(u64, 0), rig.counts.io_errors);
}

test "spilled ring debt drains before splice resumes in the same callback" {
    if (!relay_pipe.enabled) return error.SkipZigTest;
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    var rig: Rig = .{};
    rig.relay();
    rig.conn.to_backend.splice_eligible = true;
    rig.conn.to_client.splice_eligible = true;
    rig.io.use_pipes = true;
    rig.io.client.input = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    rig.io.client.eof = true;
    rig.io.backend.blocked = true;
    rig.drive(&config, 1);
    try std.testing.expectEqual(@as(usize, 32), rig.conn.to_backend.buffer.len);
    const before = rig.io.splice_bytes_by_direction[0];
    rig.io.backend.blocked = false;
    rig.drive(&config, 1);
    try std.testing.expectEqual(rig.io.client.input.len - rig.forward.len, rig.io.splice_bytes_by_direction[0] - before);
    try std.testing.expectEqualSlices(u8, rig.io.client.input, rig.io.backend.output[0..rig.io.backend.length]);
    try std.testing.expectEqual(@as(usize, 1), rig.io.backend.fins);
    try std.testing.expectEqual(@as(usize, 0), rig.conn.to_backend.buffer.len);
    try std.testing.expectEqual(@as(usize, 0), rig.io.pipes[0].len);
}

test "uneven large splice reads stop at the byte quantum without forcing a copied tail" {
    if (!relay_pipe.enabled) return error.SkipZigTest;
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    var rig: Rig = .{};
    rig.relay();
    rig.conn.to_backend.splice_eligible = true;
    rig.conn.to_client.splice_eligible = true;
    rig.io.use_pipes = true;
    rig.io.pipe_capacity = 65536;
    rig.io.max_splice_read = 65536;
    rig.io.client.max_read = 31713;
    var forward: [65536]u8 = undefined;
    rig.conn.to_backend.buffer = .{ .data = &forward };
    const payload: [engine.relay_byte_budget + 63]u8 = @splat(0x9b);
    rig.io.client.input = &payload;
    rig.io.client.eof = true;
    rig.io.backend.input = "independent reply";
    rig.io.backend.eof = true;
    rig.now = 3;
    rig.drive(&config, 1);
    try std.testing.expectEqual(@as(usize, engine.relay_byte_budget), rig.io.backend.length);
    try std.testing.expectEqual(@as(usize, engine.relay_byte_budget), rig.io.client.offset);
    try std.testing.expectEqual(@as(usize, 0), rig.conn.to_backend.buffer.len);
    try std.testing.expectEqual(@as(usize, 0), rig.io.pipes[0].len);
    try std.testing.expectEqual(@as(usize, 1), rig.io.client.fins);
    rig.drive(&config, 1);
    try std.testing.expectEqualSlices(u8, &payload, rig.io.backend.output[0..rig.io.backend.length]);
    try std.testing.expectEqual(engine.State.closed, rig.conn.state);
    try std.testing.expectEqual(@as(u64, 0), rig.counts.io_errors);
}

test "explicit pipe disable persists for the serving owner; prefix debt cannot be overtaken" {
    if (!relay_pipe.enabled) return error.SkipZigTest;
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    var rig: Rig = .{};
    rig.init(.{});
    rig.conn.to_backend.splice_eligible = true;
    rig.conn.to_client.splice_eligible = true;
    rig.io.use_pipes = true;
    rig.io.backend.blocked = true;
    rig.drive(&config, 1);
    try std.testing.expect(rig.conn.stage != null);
    try std.testing.expectEqual(@as(usize, 0), rig.io.backend.length);
    try std.testing.expectEqual(@as(usize, 0), rig.io.pipes[0].len);
    rig.io.backend.blocked = false;
    rig.io.backend.max_write = 2;
    rig.drive(&config, 1);
    try std.testing.expectEqualSlices(u8, rig.io.client.input, rig.io.backend.output[0..rig.io.backend.length]);
    try std.testing.expectEqual(@as(usize, 1), rig.io.open_attempts);
    try std.testing.expectEqual(@as(usize, 0), rig.io.pipes[0].len);
    try std.testing.expectEqual(@as(usize, 0), rig.io.pipes[1].len);
    rig.io.disableSharedPipes();
    rig.relay();
    rig.conn.to_backend.splice_eligible = true;
    rig.conn.to_client.splice_eligible = true;
    rig.io.client.offset = 0;
    rig.io.client.input = "fallback still forwards";
    rig.io.backend.length = 0;
    rig.drive(&config, 3);
    try std.testing.expectEqual(@as(usize, 1), rig.io.open_attempts);
    try std.testing.expectEqualStrings("fallback still forwards", rig.io.backend.output[0..rig.io.backend.length]);
}

test "shared spilled FIN waits for debt and NOTCONN probes the actual destination half" {
    if (!relay_pipe.enabled) return error.SkipZigTest;
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    for ([_]bool{ false, true }) |reverse| for ([_]bool{ false, true }) |reset| {
        var rig: Rig = .{};
        rig.relay();
        rig.conn.to_backend.splice_eligible = true;
        rig.conn.to_client.splice_eligible = true;
        rig.io.use_pipes = true;
        const source = if (reverse) &rig.io.backend else &rig.io.client;
        const target = if (reverse) &rig.io.client else &rig.io.backend;
        const direction = if (reverse) &rig.conn.to_client else &rig.conn.to_backend;
        source.input = "debt before FIN";
        source.eof = true;
        target.input = "opposite";
        target.eof = true;
        target.blocked = true;
        target.max_write = 2;
        target.shutdown_error = .NOTCONN;
        if (reset) target.socket_error = .CONNRESET;
        rig.drive(&config, 1);
        try std.testing.expectEqual(source.input.len, direction.buffer.len);
        try std.testing.expectEqual(@as(usize, 0), target.fins);
        target.blocked = false;
        rig.drive(&config, 2);
        try std.testing.expectEqualSlices(u8, source.input, target.output[0..target.length]);
        try std.testing.expectEqual(@as(usize, 1), target.fins);
        try std.testing.expectEqual(@as(usize, 1), target.error_checks);
        try std.testing.expectEqual(engine.State.closed, rig.conn.state);
        if (reset) {
            try expectIoEvent(rig.counts, if (reverse) "client_socket_errors" else "backend_socket_errors", "connection_resets");
        } else {
            try std.testing.expectEqual(engine.CloseReason.complete, rig.conn.reason);
            try std.testing.expectEqual(@as(u64, 0), rig.counts.io_errors);
        }
        try std.testing.expectEqual(@as(usize, 0), rig.io.pipes[0].len);
        try std.testing.expectEqual(@as(usize, 0), rig.io.pipes[1].len);
    };
}

test "reverse backpressure and backend half-close preserve the client sending half" {
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    var rig: Rig = .{};
    rig.relay();
    rig.io.backend.input = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    rig.io.backend.eof = true;
    rig.io.client.blocked = true;
    rig.drive(&config, 10);
    try std.testing.expectEqual(@as(usize, 32), rig.io.backend.offset);
    try std.testing.expect(!rig.conn.interest(true).read);
    rig.io.client.blocked = false;
    rig.io.client.max_write = 2;
    rig.drive(&config, 10);
    try std.testing.expectEqual(@as(usize, 1), rig.io.client.fins);
    try std.testing.expectEqual(engine.State.relaying, rig.conn.state);
    rig.io.client.input = "last-client-payload";
    rig.io.client.eof = true;
    rig.drive(&config, 10);
    try std.testing.expectEqual(engine.State.closed, rig.conn.state);
    try std.testing.expectEqualSlices(u8, rig.io.backend.input, rig.io.client.output[0..rig.io.client.length]);
    try std.testing.expectEqualStrings(rig.io.client.input, rig.io.backend.output[0..rig.io.backend.length]);
}

test "connect readiness, immediate failure and asynchronous SO_ERROR failure" {
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    var pending: Rig = .{};
    pending.init(.{});
    pending.io.immediate = false;
    pending.conn.drive(&pending.io, &config, 1, false, &pending.counts);
    try std.testing.expectEqual(engine.State.connecting, pending.conn.state);
    try std.testing.expectEqual(@as(usize, 0), pending.io.completions);
    pending.io.finish_failed = true;
    pending.drive(&config, 1);
    try std.testing.expectEqual(engine.CloseReason.connect_failed, pending.conn.reason);
    try std.testing.expectEqual(outcome.Errno.CONNREFUSED, pending.conn.connect_errno.?);
    try std.testing.expectEqual(@import("log.zig").Phase.connect, pending.conn.closed_phase);
    try std.testing.expect(pending.conn.route == &config.routes[0]);
    try std.testing.expectEqual(@as(u64, 1), pending.counts.connect_failures);
    try std.testing.expectEqual(@as(u64, 0), pending.counts.io_errors);
    try expectIoConsistent(pending.counts);
    var failed: Rig = .{};
    failed.init(.{});
    failed.io.connect_failed = true;
    failed.drive(&config, 1);
    try std.testing.expectEqual(engine.CloseReason.connect_failed, failed.conn.reason);
    try std.testing.expectEqual(outcome.Errno.CONNREFUSED, failed.conn.connect_errno.?);
    try std.testing.expectEqual(@import("log.zig").Phase.connect, failed.conn.closed_phase);
    try std.testing.expectEqual(@as(u64, 0), failed.counts.io_errors);
    const setup = observations.Setup.measure(&failed.conn, failed.now);
    try std.testing.expectEqual(@as(?u64, 0), setup.connect_ms);
    try std.testing.expect(setup.prefix_ms == null);
    var rows = [_]observations.RouteStats{.{}};
    var details: observations.Details = .{ .routes = &rows, .admission = undefined };
    details.transition(&failed.conn, null, null);
    details.returned(setup, false);
    try std.testing.expectEqual(@as(u64, 1), rows[0].selected);
    try std.testing.expectEqual(@as(u64, 0), rows[0].active);
    try std.testing.expectEqual(@as(u64, 1), rows[0].connect_failures);
    try std.testing.expectEqual(@as(u64, 1), details.timings.connect.incomplete);
    try std.testing.expectEqual(@as(u64, 0), details.timings.prefix.samples);
    try expectIoConsistent(failed.counts);
}

test "client and backend resets in either relay operation close the connection" {
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    for (0..4) |fault| {
        var rig: Rig = .{};
        rig.relay();
        rig.io.client.input = "forward";
        rig.io.backend.input = "reverse";
        switch (fault) {
            0 => rig.io.client.read_error = .CONNRESET,
            1 => rig.io.backend.read_error = .CONNRESET,
            2 => rig.io.client.write_error = .CONNRESET,
            3 => rig.io.backend.write_error = .CONNRESET,
            else => unreachable,
        }
        rig.drive(&config, 4);
        try std.testing.expectEqual(engine.CloseReason.io_error, rig.conn.reason);
        try expectIoEvent(rig.counts, ([_][]const u8{ "client_read_errors", "backend_read_errors", "client_write_errors", "backend_write_errors" })[fault], "connection_resets");
    }
}

test "absolute hello, connect, prefix and idle deadlines; idle can be disabled" {
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    for ([_]engine.State{ .hello, .connecting, .relaying }) |state| {
        var rig: Rig = .{};
        rig.init(.{});
        rig.conn.state = state;
        rig.conn.expire(&rig.io, &config, 4999, &rig.counts);
        try std.testing.expect(rig.conn.state != .closed);
        rig.conn.expire(&rig.io, &config, 5000, &rig.counts);
        try std.testing.expectEqual(engine.CloseReason.timeout, rig.conn.reason);
        const expected: @import("log.zig").Phase = switch (state) {
            .hello => .hello,
            .connecting => .connect,
            .relaying => .prefix,
            .closed => unreachable,
        };
        try std.testing.expectEqual(expected, rig.conn.closed_phase);
        rig.conn.expire(&rig.io, &config, 6000, &rig.counts);
        try std.testing.expectEqual(@as(u64, 1), rig.counts.timeouts);
    }
    var idle: Rig = .{};
    idle.relay();
    idle.conn.expire(&idle.io, &config, 300000, &idle.counts);
    try std.testing.expectEqual(engine.CloseReason.timeout, idle.conn.reason);
    try std.testing.expectEqual(@import("log.zig").Phase.idle, idle.conn.closed_phase);
    idle.relay();
    config.raw.value.idle_timeout_ms = 0;
    idle.conn.expire(&idle.io, &config, 9_000_000, &idle.counts);
    try std.testing.expectEqual(engine.State.relaying, idle.conn.state);
}

test "deadline details count partial selection before a later timeout and never twice" {
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    var rows = [_]observations.RouteStats{ .{}, .{} };
    var details: observations.Details = .{ .routes = &rows, .admission = undefined };
    var rig: Rig = .{};
    for (0..2) |len| {
        rig.init(.{});
        rig.io.client.input = rig.io.client.input[0..len];
        rig.io.client.offset = 0;
        rig.drive(&config, 1);
        rig.conn.expire(&rig.io, &config, 5000, &rig.counts);
        details.transition(&rig.conn, .hello, null);
    }
    try std.testing.expectEqual(@as(u64, 1), details.expiries.hello_empty);
    try std.testing.expectEqual(@as(u64, 1), details.expiries.hello_partial);

    config.fallback = try Address.parseLiteral("127.0.0.1:9444");
    rig.io = .{ .immediate = false };
    rig.init(.{});
    rig.io.client.input = rig.io.client.input[0..5];
    rig.drive(&config, 1);
    rig.conn.expire(&rig.io, &config, 5000, &rig.counts);
    try std.testing.expectEqual(engine.State.connecting, rig.conn.state);
    details.transition(&rig.conn, .hello, .connect);
    try std.testing.expectEqual(@as(u64, 2), details.expiries.hello_partial);
    rig.conn.expire(&rig.io, &config, 10000, &rig.counts);
    details.transition(&rig.conn, .connect, null);
    try std.testing.expectEqual(@as(u64, 2), details.expiries.hello_partial);
    try std.testing.expectEqual(@as(u64, 1), rows[1].connect_timeouts);
    try std.testing.expectEqual(@as(u64, 4), rig.counts.timeouts);

    rig.relay();
    rig.conn.expire(&rig.io, &config, 300000, &rig.counts);
    details.transition(&rig.conn, .relay, null);
    try std.testing.expectEqual(@as(u64, 1), details.expiries.idle);
}

test "unknown and missing SNI reject without fallback and select fallback when configured" {
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    for ([_]?[]const u8{ "example.org", null }) |name| {
        var rig: Rig = .{};
        rig.init(.{ .name = name });
        rig.drive(&config, 1);
        try std.testing.expectEqual(engine.CloseReason.no_route, rig.conn.reason);
        try std.testing.expectEqual(@as(usize, 0), rig.io.connects);
    }
    config.fallback = try Address.parseLiteral("127.0.0.1:9444");
    for ([_]?[]const u8{ "example.org", null }) |name| {
        var rig: Rig = .{};
        rig.init(.{ .name = name });
        rig.drive(&config, 1);
        try std.testing.expectEqual(@as(usize, 1), rig.io.connects);
        try std.testing.expect(std.meta.eql(config.fallback.?, rig.io.destination.?));
        try std.testing.expectEqual(@as(u64, 1), rig.counts.fallback_routed);
        try std.testing.expectEqualSlices(u8, rig.io.client.input, rig.io.backend.output[0..rig.io.backend.length]);
    }
}

test "malformed framing, non-TLS, record limits and partial EOF preserve fallback input" {
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    for ([_]bool{ false, true }) |enabled| for (0..7) |case| {
        config.fallback = if (enabled) try Address.parseLiteral("127.0.0.1:9444") else null;
        var rig: Rig = .{};
        rig.init(.{});
        switch (case) {
            0 => rig.input[0] = 23,
            1 => rig.input[5] = 2,
            2 => rig.io.client.input = "GET / HTTP/1.1\r\n\r\n",
            3 => rig.io.client.input = "\x16\x03\x01\xff\xff",
            4 => rig.io.client.input = fixture.make(&rig.input, .{ .fragment_bytes = 1 }),
            5 => rig.io.client.input = fixture.make(&rig.input, .{ .duplicate_sni = true }),
            6 => {
                rig.io.client.input = rig.input[0..15];
                rig.io.client.eof = true;
            },
            else => unreachable,
        }
        const wire = rig.io.client.input;
        rig.io.backend.max_write = 3;
        rig.drive(&config, 16);
        try std.testing.expectEqual(@as(u64, 1), rig.counts.invalid_client_hello);
        try std.testing.expectEqual(@as(u64, if (enabled) 1 else 0), rig.counts.fallback_routed);
        if (enabled) {
            try std.testing.expectEqualSlices(u8, wire, rig.io.backend.output[0..rig.io.backend.length]);
            try std.testing.expectEqual(case == 6, rig.conn.to_backend.fin);
            try std.testing.expectEqual(@as(u64, wire.len), rig.counts.bytes_client_to_backend);
        } else {
            try std.testing.expectEqual(engine.CloseReason.invalid_hello, rig.conn.reason);
            try std.testing.expectEqual(@as(usize, 0), rig.io.connects);
        }
    };
}

test "over-limit wire input uses only the bounded inspection prefix then the ordinary relay" {
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    config.fallback = try Address.parseLiteral("127.0.0.1:9444");
    config.raw.value.fallback_proxy_protocol = 2;
    var input: [65541]u8 = undefined;
    const wire = fixture.make(&input, .{ .handshake_bytes = 65516, .fragment_bytes = 16000 });
    for ([_]bool{ false, true }) |ipv6| {
        var rig: Rig = .{};
        rig.init(.{});
        if (ipv6) {
            rig.io.peer = try Address.parseLiteral("[2001:db8::9]:4660");
            rig.io.local = try Address.parseLiteral("[2001:db8::7]:443");
        }
        const header_bytes: usize = if (ipv6) 52 else 28;
        rig.io.client.input = wire;
        rig.io.backend.blocked = true;
        rig.drive(&config, 1);
        try std.testing.expectEqual(@as(usize, 65536), rig.io.client.offset);
        try std.testing.expectEqual(65536 + header_bytes, rig.conn.stage_len);
        try std.testing.expectEqual(rig.io.client.first_read.?, rig.conn.stage.?.ptr + header_bytes);
        try std.testing.expectEqual(@as(u64, 1), rig.counts.invalid_client_hello);
        rig.io.backend.blocked = false;
        rig.drive(&config, 4);
        try std.testing.expect(rig.conn.stage == null);
        try std.testing.expectEqualSlices(u8, wire, rig.io.backend.output[header_bytes..rig.io.backend.length]);
        try std.testing.expectEqual(@as(u64, wire.len), rig.counts.bytes_client_to_backend);
    }
}

test "partial hello deadline selects bounded fallback once, empty EOF and timeout never connect" {
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    config.fallback = try Address.parseLiteral("127.0.0.1:9444");
    config.raw.value.idle_timeout_ms = 0;
    for ([_]bool{ false, true }) |partial| for ([_]bool{ false, true }) |eof| {
        var rig: Rig = .{};
        rig.init(.{});
        rig.io.client.input = rig.input[0..if (partial) @as(usize, 15) else 0];
        rig.io.client.eof = eof;
        rig.io.backend.blocked = true;
        rig.drive(&config, 1);
        rig.now = 5000;
        rig.drive(&config, 1);
        if (partial) {
            try std.testing.expectEqual(@as(usize, 1), rig.io.connects);
            try std.testing.expectEqual(@as(u64, 1), rig.counts.fallback_routed);
            try std.testing.expectEqual(@as(u64, if (eof) 0 else 1), rig.counts.timeouts);
            try std.testing.expectEqual(!eof, rig.conn.hello_timeout);
            try std.testing.expect(rig.conn.fallback and rig.conn.route == null);
            try std.testing.expectEqual(@as(u64, if (eof) 1 else 0), rig.counts.invalid_client_hello);
            try std.testing.expect(!rig.conn.to_backend.fin);
            try std.testing.expectEqual(@as(?u64, if (eof) 5001 else 10000), rig.conn.deadline(config.raw.value));
            rig.now = if (eof) 5001 else 10000;
            rig.drive(&config, 1);
            try std.testing.expectEqual(engine.CloseReason.timeout, rig.conn.reason);
            try std.testing.expectEqual(@as(usize, 1), rig.io.connects);
        } else {
            try std.testing.expectEqual(@as(usize, 0), rig.io.connects);
            try std.testing.expectEqual(if (eof) engine.CloseReason.complete else .timeout, rig.conn.reason);
            try std.testing.expectEqual(@as(u64, 0), rig.counts.invalid_client_hello);
        }
    };
}

test "queued client data with a pending reset cannot select or prepare fallback" {
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    config.fallback = try Address.parseLiteral("127.0.0.1:9444");
    const Input = enum { unknown, missing, invalid, partial_eof, deadline };
    for ([_]u8{ 0, 2 }) |protocol| for ([_]Input{ .unknown, .missing, .invalid, .partial_eof, .deadline }) |input| {
        config.raw.value.fallback_proxy_protocol = protocol;
        var rig: Rig = .{};
        rig.init(.{ .name = if (input == .missing) null else "unknown.example" });
        switch (input) {
            .unknown, .missing => {},
            .invalid => rig.input[0] = 23,
            .partial_eof, .deadline => {
                rig.io.client.input = rig.input[0..15];
                rig.io.client.eof = input == .partial_eof;
            },
        }
        // The first recv succeeds before an EPOLLERR event can be dispatched.
        rig.io.client.socket_error = .CONNRESET;
        rig.drive(&config, 1);
        try std.testing.expectEqual(rig.io.client.input.len, rig.io.client.offset);
        if (input == .deadline) {
            try std.testing.expectEqual(engine.State.hello, rig.conn.state);
            rig.conn.expire(&rig.io, &config, config.raw.value.hello_timeout_ms, &rig.counts);
        }
        try std.testing.expectEqual(engine.CloseReason.io_error, rig.conn.reason);
        try std.testing.expectEqual(.hello, rig.conn.closed_phase);
        try std.testing.expect(!rig.conn.fallback and !rig.conn.hello_timeout and rig.conn.route == null);
        try std.testing.expectEqual(@as(usize, 1), rig.io.client.error_checks);
        try std.testing.expectEqual(@as(usize, 0), rig.io.connects);
        try std.testing.expectEqual(@as(usize, 0), rig.io.proxy_queries);
        try std.testing.expectEqual(@as(u64, @intFromBool(input == .unknown)), rig.counts.unknown_sni);
        try std.testing.expectEqual(@as(u64, @intFromBool(input == .missing)), rig.counts.missing_sni);
        try std.testing.expectEqual(@as(u64, @intFromBool(input == .invalid or input == .partial_eof)), rig.counts.invalid_client_hello);
        inline for (.{ "routed", "fallback_routed", "timeouts", "connect_failures", "bytes_client_to_backend" }) |field|
            try std.testing.expectEqual(@as(u64, 0), @field(rig.counts, field));
        try expectIoEvent(rig.counts, "client_socket_errors", "connection_resets");
    };
}

test "fallback does not hide transport errors or retry failed selected backends" {
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    config.fallback = try Address.parseLiteral("127.0.0.1:9444");
    for (0..3) |case| {
        var rig: Rig = .{};
        rig.init(.{});
        rig.io.client.input = rig.input[0..15];
        if (case == 0) rig.io.client.read_error = .CONNRESET;
        // Pending socket failure at the partial hello deadline is fatal too.
        if (case != 0) {
            rig.io.client.socket_error = .CONNRESET;
            if (case == 1) rig.conn.checkSocketError(&rig.io, false, &rig.counts);
        }
        rig.drive(&config, 1);
        rig.now = 5000;
        rig.drive(&config, 1);
        try std.testing.expectEqual(engine.CloseReason.io_error, rig.conn.reason);
        try std.testing.expectEqual(@as(usize, 0), rig.io.connects);
        try expectIoConsistent(rig.counts);
    }
    for ([_]bool{ false, true }) |unknown| for ([_]bool{ false, true }) |async_connect| {
        var rig: Rig = .{};
        rig.init(.{ .name = if (unknown) "example.org" else "example.com" });
        rig.io.immediate = !async_connect;
        rig.io.connect_failed = !async_connect;
        rig.io.finish_failed = async_connect;
        rig.drive(&config, 1);
        try std.testing.expectEqual(engine.CloseReason.connect_failed, rig.conn.reason);
        try std.testing.expectEqual(@as(usize, 1), rig.io.connects);
        try std.testing.expectEqual(@as(usize, @intFromBool(unknown)), rig.io.client.error_checks);
        try std.testing.expectEqual(@as(u64, if (unknown) 1 else 0), rig.counts.fallback_routed);
        try std.testing.expect(std.meta.eql(if (unknown) config.fallback.? else config.routes[0].backend, rig.io.destination.?));
    };
}

test "maximum staged prefix is sent without copying into small relay buffers" {
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    var rig: Rig = .{};
    rig.init(.{ .handshake_bytes = 65516 });
    rig.io.backend.max_write = 701;
    rig.drive(&config, 100);
    try std.testing.expect(rig.conn.stage == null);
    try std.testing.expectEqualSlices(u8, rig.io.client.input, rig.io.backend.output[0..rig.io.backend.length]);
}

test "opted-in SNI sends one split PROXY header before a full stage without fallback" {
    var config = try Config.parse(std.testing.allocator,
        \\{"listen":"127.0.0.1:8443","routes":[{"sni":"example.com","backend":"127.0.0.1:9443","proxy_protocol":2}]}
    );
    defer config.deinit(std.testing.allocator);
    var rig: Rig = .{};
    rig.init(.{ .handshake_bytes = 65516 });
    rig.io.backend.max_write = 3;
    rig.io.backend.writes_left = 1;
    rig.drive(&config, 1);
    try std.testing.expectEqual(@as(usize, 3), rig.conn.stage_sent);
    try std.testing.expectEqual(@as(u64, 0), rig.counts.bytes_client_to_backend);
    try std.testing.expectEqual(rig.io.client.first_read.?, rig.conn.stage.?.ptr + 28);
    rig.io.backend.max_write = 65536;
    rig.io.backend.writes_left = null;
    rig.drive(&config, 4);
    try std.testing.expect(rig.conn.stage == null);
    try std.testing.expectEqual(@as(usize, 1), rig.io.proxy_queries);
    try std.testing.expectEqual(@as(u64, 0), rig.counts.fallback_routed);
    try std.testing.expectEqualSlices(u8, "\r\n\r\n\x00\r\nQUIT\n\x21\x11\x00\x0c\xc0\x00\x02\x09\xc6\x33\x64\x07\x12\x34\x01\xbb", rig.io.backend.output[0..28]);
    try std.testing.expectEqualSlices(u8, rig.io.client.input, rig.io.backend.output[28..rig.io.backend.length]);
    try std.testing.expectEqual(@as(u64, rig.io.client.input.len), rig.counts.bytes_client_to_backend);
}

test "SNI metadata failure never connects or switches to raw fallback" {
    var config = try Config.parse(std.testing.allocator,
        \\{"listen":"127.0.0.1:8443","routes":[{"sni":"example.com","backend":"127.0.0.1:9443","proxy_protocol":2}],"fallback":"127.0.0.1:9444"}
    );
    defer config.deinit(std.testing.allocator);
    var rig: Rig = .{};
    rig.init(.{});
    rig.io.proxy_error = .CONNRESET;
    rig.drive(&config, 1);
    try expectIoEvent(rig.counts, "client_socket_errors", "connection_resets");
    try std.testing.expectEqual(engine.State.closed, rig.conn.state);
    try std.testing.expectEqual(@as(usize, 0), rig.io.connects);
    try std.testing.expectEqual(@as(u64, 0), rig.counts.fallback_routed);
}

test "raw SNI stays raw when fallback shares its endpoint and enables PROXY v2" {
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    config.fallback = config.routes[0].backend;
    config.raw.value.fallback_proxy_protocol = 2;
    var rig: Rig = .{};
    rig.init(.{});
    rig.io.proxy_error = .CONNRESET;
    rig.drive(&config, 1);
    try std.testing.expectEqual(@as(usize, 0), rig.io.proxy_queries);
    try std.testing.expectEqual(@as(u64, 0), rig.counts.fallback_routed);
    try std.testing.expectEqual(@as(u8, 0), rig.conn.proxy_header_remaining);
    try std.testing.expectEqualSlices(u8, rig.io.client.input, rig.io.backend.output[0..rig.io.backend.length]);
    try std.testing.expectEqual(@as(u64, rig.io.client.input.len), rig.counts.bytes_client_to_backend);
}

test "PROXY debt precedes partial EOF prefix across async connect, EAGAIN, partial sends and independent reply" {
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    config.fallback = try Address.parseLiteral("127.0.0.1:9444");
    config.raw.value.fallback_proxy_protocol = 2;
    var rig: Rig = .{};
    rig.init(.{});
    const prefix = rig.input[0..15];
    rig.io.client.input = prefix;
    rig.io.client.eof = true;
    rig.io.immediate = false;
    rig.io.backend.blocked = true;
    rig.conn.drive(&rig.io, &config, 1, false, &rig.counts);
    try std.testing.expectEqual(engine.State.connecting, rig.conn.state);
    try std.testing.expectEqual(@as(usize, 0), rig.io.completions);
    try std.testing.expectEqual(@as(usize, 0), rig.io.backend.length);
    rig.conn.drive(&rig.io, &config, 2, false, &rig.counts);
    try std.testing.expectEqual(@as(usize, 0), rig.io.completions);
    rig.now = 12;
    rig.io.backend.input = "independent reply";
    rig.io.backend.eof = true;
    rig.drive(&config, 1);
    try std.testing.expectEqual(@as(usize, 1), rig.io.completions);
    try std.testing.expectEqualStrings("independent reply", rig.io.client.output[0..rig.io.client.length]);
    try std.testing.expect(rig.conn.to_client.fin);
    try std.testing.expect(!rig.conn.to_backend.fin);
    try std.testing.expect(rig.conn.interest(true).write);
    try std.testing.expect(!rig.conn.interest(false).read);
    rig.io.backend.blocked = false;
    rig.io.backend.max_write = 3;
    rig.io.backend.writes_left = 1;
    rig.drive(&config, 1);
    try std.testing.expectEqual(@as(usize, 3), rig.conn.stage_sent);
    try std.testing.expectEqual(@as(u64, 0), rig.counts.bytes_client_to_backend);
    try std.testing.expectEqual(@as(usize, 0), rig.io.backend.fins);
    rig.io.backend.max_write = 26;
    rig.io.backend.writes_left = 1;
    rig.drive(&config, 1);
    try std.testing.expectEqual(@as(usize, 29), rig.conn.stage_sent);
    try std.testing.expectEqual(@as(u64, 1), rig.counts.bytes_client_to_backend);
    try std.testing.expectEqual(@as(usize, 0), rig.io.backend.fins);
    rig.io.backend.max_write = 2;
    rig.io.backend.writes_left = null;
    rig.now = 35;
    rig.drive(&config, 1);
    try std.testing.expectEqualSlices(u8, "\r\n\r\n\x00\r\nQUIT\n\x21\x11\x00\x0c\xc0\x00\x02\x09\xc6\x33\x64\x07\x12\x34\x01\xbb", rig.io.backend.output[0..28]);
    try std.testing.expectEqualSlices(u8, prefix, rig.io.backend.output[28..rig.io.backend.length]);
    try std.testing.expectEqual(@as(u64, prefix.len), rig.counts.bytes_client_to_backend);
    try std.testing.expectEqual(@as(usize, 1), rig.io.proxy_queries);
    try std.testing.expectEqual(@as(usize, 1), rig.io.backend.fins);
    try std.testing.expect(rig.conn.stage == null);
    try std.testing.expectEqual(engine.CloseReason.complete, rig.conn.reason);
    try std.testing.expectEqual(engine.State.closed, rig.conn.state);
    const setup = observations.Setup.measure(&rig.conn, rig.now);
    try std.testing.expectEqual(@as(u64, 1), setup.hello_ms);
    try std.testing.expectEqual(@as(?u64, 11), setup.connect_ms);
    try std.testing.expectEqual(@as(?u64, 23), setup.prefix_ms);
    try std.testing.expectEqual(@as(u64, 35), setup.staging_ms);
    // The final dispatch drained the prefix and closed both halves.
    var rows = [_]observations.RouteStats{ .{}, .{ .selected = 1, .active = 1 } };
    var details: observations.Details = .{ .routes = &rows, .admission = undefined, .prefix = 1 };
    details.transition(&rig.conn, .prefix, null);
    try std.testing.expectEqual(@as(u32, 0), details.prefix);
    try std.testing.expectEqual(@as(u64, 0), rows[1].active);
    try std.testing.expectEqual(@as(u64, 1), rows[1].prefix_complete);
}

test "partial hello timeout with PROXY v2 sends its bytes once and permits later client data" {
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    config.fallback = try Address.parseLiteral("127.0.0.1:9444");
    config.raw.value.fallback_proxy_protocol = 2;
    var rig: Rig = .{};
    rig.init(.{});
    const prefix = rig.input[0..15];
    rig.io.client.input = prefix;
    rig.drive(&config, 1);
    rig.now = 5000;
    rig.drive(&config, 1);
    try std.testing.expectEqualSlices(u8, prefix, rig.io.backend.output[28..rig.io.backend.length]);
    rig.io.client.input = "later opaque bytes";
    rig.io.client.offset = 0;
    rig.drive(&config, 4);
    try std.testing.expectEqualSlices(u8, prefix, rig.io.backend.output[28..][0..prefix.len]);
    try std.testing.expectEqualStrings("later opaque bytes", rig.io.backend.output[28 + prefix.len .. rig.io.backend.length]);
    try std.testing.expectEqual(@as(u64, prefix.len + rig.io.client.input.len), rig.counts.bytes_client_to_backend);
    try std.testing.expectEqual(@as(u64, 1), rig.counts.timeouts);
    try std.testing.expectEqual(@as(u64, 0), rig.counts.invalid_client_hello);
    try std.testing.expectEqual(@as(usize, 1), rig.io.proxy_queries);
    try std.testing.expectEqual(@as(usize, 1), rig.io.connects);
}

test "PROXY metadata errors and header write reset close once without retry or stale pooled state" {
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    config.fallback = try Address.parseLiteral("127.0.0.1:9444");
    config.raw.value.fallback_proxy_protocol = 2;
    for (0..4) |fault| {
        var rig: Rig = .{};
        rig.init(.{ .name = "example.org" });
        switch (fault) {
            0 => rig.io.proxy_error = .BADF,
            1 => rig.io.proxy_unsupported = true,
            2 => rig.io.local = try Address.parseLiteral("[2001:db8::7]:443"),
            3 => {
                rig.io.backend.max_write = 3;
                rig.io.backend.writes_left = 1;
            },
            else => unreachable,
        }
        rig.drive(&config, 1);
        if (fault == 3) {
            rig.io.backend.write_error = .CONNRESET;
            rig.drive(&config, 1);
            try expectIoEvent(rig.counts, "backend_write_errors", "connection_resets");
            try std.testing.expectEqual(@as(usize, 3), rig.io.backend.length);
        } else {
            try std.testing.expectEqual(@as(usize, 0), rig.io.connects);
            if (fault == 0) try expectIoEvent(rig.counts, "client_socket_errors", "other_io_errors") else {
                try std.testing.expectEqual(@as(u64, 1), rig.counts.rejected);
                try std.testing.expectEqual(engine.CloseReason.proxy_metadata_failed, rig.conn.reason);
                try std.testing.expectEqual(@as(u64, 0), rig.counts.io_errors);
            }
        }
        try std.testing.expectEqual(engine.State.closed, rig.conn.state);
        try std.testing.expectEqual(@as(u64, 0), rig.counts.bytes_client_to_backend);
        const setup = observations.Setup.measure(&rig.conn, rig.now);
        try std.testing.expectEqual(fault == 3, setup.connect_ms != null);
        try std.testing.expectEqual(fault == 3, setup.prefix_ms != null);
        rig.io = .{};
        rig.counts = .{};
        rig.init(.{});
        try std.testing.expectEqual(@as(u8, 0), rig.conn.proxy_header_remaining);
        try std.testing.expectEqual(@as(usize, 0), rig.conn.stage_sent);
        rig.drive(&config, 1);
        try std.testing.expectEqual(@as(usize, 0), rig.io.proxy_queries);
        try std.testing.expectEqualSlices(u8, rig.io.client.input, rig.io.backend.output[0..rig.io.backend.length]);
    }
}

test "PROXY connect and blocked prefix deadlines stay absolute with established idle disabled" {
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    config.fallback = try Address.parseLiteral("127.0.0.1:9444");
    config.raw.value.fallback_proxy_protocol = 2;
    config.raw.value.connect_timeout_ms = 250;
    config.raw.value.idle_timeout_ms = 0;
    var rows = [_]observations.RouteStats{ .{}, .{} };
    var details: observations.Details = .{ .routes = &rows, .admission = undefined };
    for ([_]bool{ false, true }) |immediate| {
        var rig: Rig = .{};
        rig.init(.{ .name = "example.org" });
        rig.io.immediate = immediate;
        rig.io.backend.blocked = true;
        rig.conn.drive(&rig.io, &config, 1, false, &rig.counts);
        try std.testing.expect(rig.conn.stage != null);
        const phase = rig.conn.phase();
        details.transition(&rig.conn, null, phase);
        try std.testing.expectEqual(@as(u64, 1), rows[1].active);
        rig.conn.drive(&rig.io, &config, 251, false, &rig.counts);
        details.transition(&rig.conn, phase, null);
        details.returned(observations.Setup.measure(&rig.conn, 251), false);
        try std.testing.expectEqual(engine.CloseReason.timeout, rig.conn.reason);
        try std.testing.expectEqual(@as(usize, 1), rig.io.connects);
        try std.testing.expectEqual(@as(usize, 1), rig.io.proxy_queries);
        try std.testing.expectEqual(@as(u64, 1), rig.counts.timeouts);
        try std.testing.expectEqual(@as(u64, 0), rig.counts.io_errors);
        try std.testing.expectEqual(@as(usize, 0), rig.io.backend.length);
        try std.testing.expectEqual(@as(usize, 0), rig.io.backend.fins);
    }
    try std.testing.expectEqual(@as(u64, 0), rows[0].selected);
    try std.testing.expectEqual(@as(u64, 2), rows[1].selected);
    try std.testing.expectEqual(@as(u64, 0), rows[1].active);
    try std.testing.expectEqual(@as(u64, 1), rows[1].connect_timeouts);
    try std.testing.expectEqual(@as(u64, 0), rows[1].connect_failures);
    try std.testing.expectEqual(@as(u64, 1), details.expiries.prefix);
    try std.testing.expectEqual(@as(u64, 0), rows[1].prefix_complete);
    try std.testing.expectEqual(@as(u64, 2), details.timings.connect.samples);
    try std.testing.expectEqual(@as(u64, 1), details.timings.connect.incomplete);
    try std.testing.expectEqual(@as(u64, 250), details.timings.connect.total_ms);
    try std.testing.expectEqual(@as(u64, 250), details.timings.prefix.total_ms);
    try std.testing.expectEqual(@as(u64, 502), details.timings.staging.total_ms);
    try std.testing.expectEqual(@as(u64, 2), details.timings.staging.incomplete);
}

test "ENOTCONN finishes only a drained half and preserves reverse buffered data" {
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    for ([_]bool{ false, true }) |reverse| {
        var rig: Rig = .{};
        rig.relay();
        const source = if (reverse) &rig.io.backend else &rig.io.client;
        const target = if (reverse) &rig.io.client else &rig.io.backend;
        const direction = if (reverse) &rig.conn.to_client else &rig.conn.to_backend;
        source.input = "payload-before-half-close";
        source.eof = true;
        target.blocked = true;
        target.shutdown_error = .NOTCONN;
        rig.drive(&config, 1);
        try std.testing.expect(direction.eof);
        try std.testing.expectEqual(source.input.len, direction.buffer.len);
        try std.testing.expectEqual(@as(usize, 0), target.fins);
        target.blocked = false;
        target.max_write = 2;
        rig.drive(&config, 4);
        try std.testing.expectEqualSlices(u8, source.input, target.output[0..target.length]);
        try std.testing.expectEqual(@as(usize, 0), direction.buffer.len);
        try std.testing.expect(direction.fin);
        try std.testing.expectEqual(@as(usize, 1), target.fins);
        try std.testing.expectEqual(@as(usize, 1), target.error_checks);
        try std.testing.expectEqual(@as(u64, 0), rig.counts.io_errors);
        try expectIoConsistent(rig.counts);
        try std.testing.expectEqual(engine.State.relaying, rig.conn.state);
        target.input = "opposite-buffered-data";
        target.eof = true;
        rig.drive(&config, 4);
        try std.testing.expectEqualStrings(target.input, source.output[0..source.length]);
        try std.testing.expectEqual(@as(usize, 1), target.fins);
        try std.testing.expectEqual(@as(usize, 1), source.fins);
        try std.testing.expectEqual(engine.CloseReason.complete, rig.conn.reason);
        try std.testing.expectEqual(engine.State.closed, rig.conn.state);
        try std.testing.expectEqual(@as(u64, 0), rig.counts.io_errors);
    }
}

test "shutdown failures and ENOTCONN with pending reset remain I/O errors" {
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    for ([_]bool{ false, true }) |reverse| for ([_]outcome.Errno{ .PIPE, .CONNRESET, .BADF, .NOTCONN }) |failure| {
        var rig: Rig = .{};
        rig.relay();
        const source = if (reverse) &rig.io.backend else &rig.io.client;
        const target = if (reverse) &rig.io.client else &rig.io.backend;
        const direction = if (reverse) &rig.conn.to_client else &rig.conn.to_backend;
        source.input = "all-bytes-before-shutdown";
        source.eof = true;
        target.max_write = 3;
        target.shutdown_error = failure;
        if (failure == .NOTCONN) target.socket_error = .CONNRESET;
        rig.drive(&config, 4);
        try std.testing.expectEqualSlices(u8, source.input, target.output[0..target.length]);
        try std.testing.expectEqual(@as(usize, 0), direction.buffer.len);
        try std.testing.expect(!direction.fin);
        try std.testing.expectEqual(@as(usize, 1), target.fins);
        try std.testing.expectEqual(engine.State.closed, rig.conn.state);
        try std.testing.expectEqual(engine.CloseReason.io_error, rig.conn.reason);
        const operation = if (failure == .NOTCONN)
            (if (reverse) "client_socket_errors" else "backend_socket_errors")
        else
            (if (reverse) "client_shutdown_errors" else "backend_shutdown_errors");
        const cause = switch (failure) {
            .PIPE => "broken_pipes",
            .CONNRESET, .NOTCONN => "connection_resets",
            else => "other_io_errors",
        };
        try expectIoEvent(rig.counts, operation, cause);
    };
}

test "ENOTCONN cannot finish a half while the original prefix is blocked" {
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    var rig: Rig = .{};
    rig.init(.{});
    rig.io.client.eof = true;
    rig.io.backend.blocked = true;
    rig.io.backend.shutdown_error = .NOTCONN;
    rig.drive(&config, 4);
    try std.testing.expect(rig.conn.stage != null);
    try std.testing.expectEqual(@as(usize, 0), rig.io.backend.fins);
    rig.io.backend.blocked = false;
    rig.io.backend.max_write = 3;
    rig.drive(&config, 8);
    try std.testing.expect(rig.conn.stage == null);
    try std.testing.expectEqualSlices(u8, rig.io.client.input, rig.io.backend.output[0..rig.io.backend.length]);
    try std.testing.expect(rig.conn.to_backend.fin);
    try std.testing.expectEqual(@as(usize, 1), rig.io.backend.fins);
    try std.testing.expectEqual(@as(u64, 0), rig.counts.io_errors);
    try std.testing.expectEqual(engine.State.relaying, rig.conn.state);
}

test "read errno classes and exact unknown errno traverse the production engine" {
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    const cases = [_]struct { err: outcome.Errno, cause: []const u8 }{
        .{ .err = .CONNRESET, .cause = "connection_resets" },
        .{ .err = .NOTCONN, .cause = "not_connected" },
        .{ .err = .CONNABORTED, .cause = "connection_aborts" },
        .{ .err = .TIMEDOUT, .cause = "socket_timeouts" },
        .{ .err = .NETRESET, .cause = "network_errors" },
        .{ .err = .NETDOWN, .cause = "network_errors" },
        .{ .err = .NETUNREACH, .cause = "network_errors" },
        .{ .err = .HOSTDOWN, .cause = "network_errors" },
        .{ .err = .HOSTUNREACH, .cause = "network_errors" },
        .{ .err = .NONET, .cause = "network_errors" },
        .{ .err = .BADF, .cause = "other_io_errors" },
        .{ .err = @fromBackingInt(@as(u16, 4090)), .cause = "other_io_errors" },
    };
    for ([_]bool{ false, true }) |backend| for (cases) |case| {
        var rig: Rig = .{};
        rig.relay();
        (if (backend) &rig.io.backend else &rig.io.client).read_error = case.err;
        rig.drive(&config, 5);
        try std.testing.expectEqual(engine.CloseReason.io_error, rig.conn.reason);
        try expectIoEvent(rig.counts, if (backend) "backend_read_errors" else "client_read_errors", case.cause);
        const detail = rig.conn.io_failure.?;
        try std.testing.expectEqual(if (backend) outcome.Side.backend else outcome.Side.client, detail.side);
        try std.testing.expectEqual(outcome.Operation.read, detail.operation);
        try std.testing.expectEqual(case.err, detail.failure.errno);
        var details: observations.Details = .{ .admission = undefined, .routes = &.{} };
        details.recordIoFailure(detail);
        try std.testing.expectEqual(@as(u64, @intFromBool(backend and case.err == .CONNRESET)), details.backend_disconnects.connection_resets);
        try std.testing.expectEqual(@as(u64, 0), details.backend_disconnects.broken_pipes);
        try std.testing.expectEqual(@as(u64, if (std.mem.eql(u8, case.cause, "other_io_errors")) @backingInt(case.err) else 0), rig.counts.last_other_io_errno);
    };
}

test "EPIPE and zero writes identify the destination socket without double counting" {
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    for ([_]bool{ false, true }) |backend| for ([_]bool{ false, true }) |zero_write| {
        var rig: Rig = .{};
        rig.relay();
        rig.io.client.input = "forward";
        rig.io.backend.input = "reverse";
        const target = if (backend) &rig.io.backend else &rig.io.client;
        if (zero_write) target.max_write = 0 else target.write_error = .PIPE;
        rig.drive(&config, 5);
        try std.testing.expectEqual(engine.CloseReason.io_error, rig.conn.reason);
        try expectIoEvent(rig.counts, if (backend) "backend_write_errors" else "client_write_errors", if (zero_write) "zero_writes" else "broken_pipes");
        var details: observations.Details = .{ .admission = undefined, .routes = &.{} };
        details.recordIoFailure(rig.conn.io_failure.?);
        try std.testing.expectEqual(@as(u64, @intFromBool(backend and !zero_write)), details.backend_disconnects.broken_pipes);
        try std.testing.expectEqual(@as(u64, 0), details.backend_disconnects.connection_resets);
        try std.testing.expectEqual(@as(u64, 0), rig.counts.last_other_io_errno);
    };
}

test "hello reads and original prefix writes retain their actual socket operation" {
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    for ([_]bool{ false, true }) |prefix| {
        var rig: Rig = .{};
        rig.init(.{});
        if (prefix) rig.io.backend.write_error = .PIPE else rig.io.client.read_error = .CONNRESET;
        rig.drive(&config, 5);
        try expectIoEvent(rig.counts, if (prefix) "backend_write_errors" else "client_read_errors", if (prefix) "broken_pipes" else "connection_resets");
        try std.testing.expectEqual(@as(u64, if (prefix) 1 else 0), rig.counts.routed);
    }
}

test "socket error probes count once and do not invent a read or write failure" {
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    for ([_]bool{ false, true }) |backend| {
        var rig: Rig = .{};
        rig.relay();
        const target = if (backend) &rig.io.backend else &rig.io.client;
        rig.conn.checkSocketError(&rig.io, backend, &rig.counts);
        try std.testing.expectEqual(@as(u64, 0), rig.counts.io_errors);
        target.socket_error = .CONNRESET;
        rig.conn.checkSocketError(&rig.io, backend, &rig.counts);
        rig.conn.checkSocketError(&rig.io, backend, &rig.counts);
        rig.drive(&config, 5);
        try std.testing.expectEqual(@as(usize, 2), target.error_checks);
        try expectIoEvent(rig.counts, if (backend) "backend_socket_errors" else "client_socket_errors", "connection_resets");
    }
}

test "would-block and clean FIN keep every I/O error dimension zero" {
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    var rig: Rig = .{};
    rig.relay();
    rig.io.client.input = "forward";
    rig.io.backend.input = "reverse";
    rig.io.client.blocked = true;
    rig.io.backend.blocked = true;
    rig.drive(&config, 10);
    try std.testing.expectEqual(@as(u64, 0), rig.counts.io_errors);
    try expectIoConsistent(rig.counts);
    rig.io.client.blocked = false;
    rig.io.backend.blocked = false;
    rig.io.client.eof = true;
    rig.io.backend.eof = true;
    rig.drive(&config, 10);
    try std.testing.expectEqual(engine.CloseReason.complete, rig.conn.reason);
    try std.testing.expectEqualStrings("forward", rig.io.backend.output[0..rig.io.backend.length]);
    try std.testing.expectEqualStrings("reverse", rig.io.client.output[0..rig.io.client.length]);
    try std.testing.expectEqual(@as(u64, 0), rig.counts.io_errors);
    try expectIoConsistent(rig.counts);
}

test "mixed connection failures keep aggregate and both dimensions consistent" {
    var config = try testConfig();
    defer config.deinit(std.testing.allocator);
    var counts: Counters = .{};
    for ([_]outcome.Errno{ .CONNRESET, .PIPE, .NOTCONN, .CONNABORTED, .TIMEDOUT, .NETUNREACH, .BADF, @fromBackingInt(@as(u16, 4090)) }, 0..) |err, index| {
        var rig: Rig = .{};
        rig.relay();
        const backend = index % 2 != 0;
        (if (backend) &rig.io.backend else &rig.io.client).read_error = err;
        rig.conn.drive(&rig.io, &config, rig.now, true, &counts);
        rig.conn.drive(&rig.io, &config, rig.now, true, &counts);
        try expectIoConsistent(counts);
        try std.testing.expectEqual(@as(u64, index + 1), counts.io_errors);
    }
    try std.testing.expectEqual(@as(u64, 4), counts.client_read_errors);
    try std.testing.expectEqual(@as(u64, 4), counts.backend_read_errors);
    try std.testing.expectEqual(@as(u64, 2), counts.other_io_errors);
    try std.testing.expectEqual(@as(u64, 4090), counts.last_other_io_errno);
}
