//! Zig 0.17 Linux syscall boundary; no libc and no async runtime dependency.
const std = @import("std");
const linux = std.os.linux;
const config_mod = @import("config.zig");
const Address = config_mod.Address;
const Connect = @import("connection.zig").Connect;
const Result = @import("io_result.zig").Result;
const relay_pipe = @import("relay_pipe.zig");
const proxy_protocol = @import("proxy_protocol.zig");

const PipeState = union(enum) {
    retry_at_ms: u64,
    ready: relay_pipe.Pair,
    disabled,

    fn setupFailure(err: linux.E, now_ms: u64, comptime resizing: bool) PipeState {
        return switch (err) {
            .MFILE, .NFILE, .NOMEM, .NOBUFS, .AGAIN, .INTR => .{ .retry_at_ms = now_ms +| 1000 },
            // F_SETPIPE_SZ can report the user's temporary pipe page limit
            // or a persistent size policy. Probe that case less often.
            .PERM => if (resizing) .{ .retry_at_ms = now_ms +| 30_000 } else .disabled,
            else => .disabled,
        };
    }
};

pub const Io = struct {
    metrics: @import("metrics.zig").Metrics = .{},
    shared_pipes: if (relay_pipe.enabled) PipeState else void = if (relay_pipe.enabled) .{ .retry_at_ms = 0 } else {},
    tcp_keepalive: ?config_mod.TcpKeepalive = null,
    tcp_user_timeout_ms: u32 = 0,

    /// Once per admitted client or new backend, never in a relay callback.
    pub fn configureSocket(self: *const Io, fd: i32) Result(void) {
        switch (optionResult(fd, linux.IPPROTO.TCP, linux.TCP.NODELAY, 1)) {
            .ok => {},
            .err => |err| return .{ .err = err },
        }
        // The relay preserves stream bytes, including the byte at a TCP urgent mark.
        switch (optionResult(fd, linux.SOL.SOCKET, linux.SO.OOBINLINE, 1)) {
            .ok => {},
            .err => |err| return .{ .err = err },
        }
        if (self.tcp_keepalive) |keepalive| {
            const options = [_]struct { name: u32, value: u32 }{
                .{ .name = linux.TCP.KEEPIDLE, .value = keepalive.idle_seconds },
                .{ .name = linux.TCP.KEEPINTVL, .value = keepalive.interval_seconds },
                .{ .name = linux.TCP.KEEPCNT, .value = keepalive.probes },
            };
            for (options) |opt| switch (optionResult(fd, linux.IPPROTO.TCP, opt.name, @intCast(opt.value))) {
                .ok => {},
                .err => |err| return .{ .err = err },
            };
            switch (optionResult(fd, linux.SOL.SOCKET, linux.SO.KEEPALIVE, 1)) {
                .ok => {},
                .err => |err| return .{ .err = err },
            }
        }
        if (self.tcp_user_timeout_ms != 0)
            return optionResult(fd, linux.IPPROTO.TCP, linux.TCP.USER_TIMEOUT, @intCast(self.tcp_user_timeout_ms));
        return .{ .ok = {} };
    }

    pub fn recv(self: *Io, fd: i32, bytes: []u8) Result(usize) {
        while (true) {
            const rc = linux.recvfrom(fd, bytes.ptr, bytes.len, 0, null, null);
            self.metrics.recvResult(rc);
            if (linux.errno(rc) == .INTR) continue;
            return transferResult(rc);
        }
    }

    pub fn send(self: *Io, fd: i32, bytes: []const u8) Result(usize) {
        while (true) {
            const rc = linux.sendto(fd, bytes.ptr, bytes.len, linux.MSG.NOSIGNAL, null, 0);
            self.metrics.sendResult(rc, bytes.len);
            if (linux.errno(rc) == .INTR) continue;
            return transferResult(rc);
        }
    }

    pub fn shutdown(self: *Io, fd: i32) Result(void) {
        while (true) {
            self.metrics.add("shutdown", 1);
            const err = linux.errno(linux.shutdown(fd, 1)); // SHUT_WR
            if (err == .INTR) continue;
            return statusResult(err);
        }
    }

    pub fn startConnect(self: *Io, endpoint: Address) Result(Connect) {
        const addr = SockAddress.init(endpoint);
        const fd = switch (socketResult(addr.storage.family)) {
            .ok => |fd| fd,
            .err => |err| return .{ .err = err },
        };
        var transferred = false;
        defer if (!transferred) {
            self.metrics.add("close", 1);
            close(fd);
        };
        switch (self.configureSocket(fd)) {
            .ok => {},
            .err => |err| return .{ .err = err },
        }
        self.metrics.add("connect", 1);
        const rc = linux.connect(fd, &addr.storage, addr.len);
        const complete = switch (linux.errno(rc)) {
            .SUCCESS => true,
            .INPROGRESS, .INTR => false,
            else => |err| return .{ .err = err },
        };
        transferred = true;
        return .{ .ok = .{ .fd = fd, .complete = complete } };
    }

    pub fn finishConnect(self: *Io, fd: i32) Result(void) {
        return socketError(fd, &self.metrics);
    }

    pub fn checkSocketError(self: *Io, fd: i32) Result(void) {
        return socketError(fd, &self.metrics);
    }

    /// Only destinations with PROXY v2 query the accepted socket's addresses.
    pub fn prepareProxyHeader(self: *Io, fd: i32, header: *[proxy_protocol.max_header_bytes]u8) proxy_protocol.PrepareResult {
        const source = switch (self.socketAddress(fd, true)) {
            .ok => |address| address,
            .err => |err| return .{ .err = err },
            .unsupported => return .unsupported,
        };
        const destination = switch (self.socketAddress(fd, false)) {
            .ok => |address| address,
            .err => |err| return .{ .err = err },
            .unsupported => return .unsupported,
        };
        return .{ .ok = proxy_protocol.encode(header, source, destination) catch return .unsupported };
    }

    fn socketAddress(self: *Io, fd: i32, comptime peer: bool) union(enum) { ok: Address, err: linux.E, unsupported } {
        while (true) {
            var address: SockAddress = .{ .storage = std.mem.zeroes(linux.sockaddr.storage), .len = @sizeOf(linux.sockaddr.storage) };
            self.metrics.add(if (peer) "getpeername" else "getsockname", 1);
            const rc = if (peer)
                linux.getpeername(fd, @ptrCast(&address.storage), &address.len)
            else
                linux.getsockname(fd, @ptrCast(&address.storage), &address.len);
            const err = linux.errno(rc);
            if (err == .INTR) continue;
            if (err != .SUCCESS) return .{ .err = err };
            return .{ .ok = address.decode() orelse return .unsupported };
        }
    }

    pub fn openRelayPipes(self: *Io, capacity: usize, now_ms: u64) ?relay_pipe.Pair {
        if (!relay_pipe.enabled) return null;
        switch (self.shared_pipes) {
            .ready => |pipes| {
                self.metrics.add("pipe_reuses", 1);
                return pipes;
            },
            .disabled => return null,
            .retry_at_ms => |when| if (now_ms < when) return null,
        }
        return self.allocateRelayPipes(capacity, now_ms);
    }

    fn allocateRelayPipes(self: *Io, capacity: usize, now_ms: u64) ?relay_pipe.Pair {
        var pipes: relay_pipe.Pair = undefined;
        var opened: usize = 0;
        var complete = false;
        defer if (!complete) {
            for (pipes[0..opened]) |pipe| for (pipe.fds) |fd| {
                self.metrics.add("close", 1);
                close(fd);
            };
            self.metrics.add("pipe_fallbacks", 1);
        };
        for (&pipes) |*pipe| {
            self.metrics.add("pipe2", 1);
            const err = linux.errno(linux.pipe2(&pipe.fds, .{ .NONBLOCK = true, .CLOEXEC = true }));
            if (err != .SUCCESS) {
                self.shared_pipes = PipeState.setupFailure(err, now_ms, false);
                return null;
            }
            opened += 1;
            self.metrics.add("fcntl", 1);
            const rc = linux.fcntl(pipe.fds[0], linux.F.SETPIPE_SZ, capacity);
            // Never serve through tiny quota-reduced pipes. Both allocations
            // must meet the bounded configured capacity or use the ring path.
            const resize_err = linux.errno(rc);
            if (resize_err != .SUCCESS or rc != capacity) {
                self.shared_pipes = if (resize_err == .SUCCESS) .disabled else PipeState.setupFailure(resize_err, now_ms, true);
                return null;
            }
            pipe.capacity = capacity;
        }
        complete = true;
        self.metrics.add("pipe_activations", 1);
        self.metrics.add("pipe_live", 1);
        self.metrics.maximum("pipe_max_capacity", capacity);
        self.shared_pipes = .{ .ready = pipes };
        self.metrics.maximum("shared_pipe_capacity", capacity);
        return pipes;
    }

    fn destroyPipes(self: *Io, pipes: relay_pipe.Pair) void {
        self.metrics.add("pipe_live", std.math.maxInt(u64));
        for (pipes) |pipe| for (pipe.fds) |fd| {
            self.metrics.add("close", 1);
            close(fd);
        };
    }

    pub fn disableSharedPipes(self: *Io) void {
        if (relay_pipe.enabled) {
            if (self.shared_pipes == .ready) self.destroyPipes(self.shared_pipes.ready);
            self.shared_pipes = .disabled;
        }
    }

    pub fn deinit(self: *Io) void {
        self.disableSharedPipes();
    }

    pub fn readRelayPipe(self: *Io, fd: i32, bytes: []u8) Result(usize) {
        while (true) {
            self.metrics.add("pipe_read", 1);
            const rc = linux.read(fd, bytes.ptr, bytes.len);
            if (linux.errno(rc) == .INTR) continue;
            return transferResult(rc);
        }
    }

    pub fn spliceRead(self: *Io, source: i32, pipe: i32, bytes: usize) Result(usize) {
        return self.spliceTransfer(source, pipe, bytes, true);
    }

    pub fn spliceWrite(self: *Io, pipe: i32, target: i32, bytes: usize) Result(usize) {
        return self.spliceTransfer(pipe, target, bytes, false);
    }

    fn spliceTransfer(self: *Io, source: i32, target: i32, bytes: usize, comptime read: bool) Result(usize) {
        while (true) {
            // Linux splice ABI; null offsets for sockets/pipes. All four pipe
            // ends and both sockets are nonblocking. SPLICE_F_NONBLOCK = 2.
            const rc = linux.syscall6(.splice, @intCast(source), 0, @intCast(target), 0, bytes, 2);
            self.metrics.spliceResult(rc, bytes, read);
            if (linux.errno(rc) == .INTR) continue;
            return transferResult(rc);
        }
    }
};

fn transferResult(rc: usize) Result(usize) {
    const err = linux.errno(rc);
    return if (err == .SUCCESS) .{ .ok = rc } else .{ .err = err };
}

fn statusResult(err: linux.E) Result(void) {
    return if (err == .SUCCESS) .{ .ok = {} } else .{ .err = err };
}

const SockAddress = struct {
    storage: linux.sockaddr.storage,
    len: linux.socklen_t,

    fn init(endpoint: Address) SockAddress {
        var result: SockAddress = .{ .storage = std.mem.zeroes(linux.sockaddr.storage), .len = 0 };
        switch (endpoint) {
            .ip4 => |a| {
                const addr: linux.sockaddr.in = .{
                    .port = std.mem.nativeToBig(u16, a.port),
                    // sockaddr stores the address in network-order memory bytes.
                    .addr = std.mem.bytesToValue(u32, &a.bytes),
                };
                result.len = @sizeOf(@TypeOf(addr));
                @memcpy(std.mem.asBytes(&result.storage)[0..result.len], std.mem.asBytes(&addr));
            },
            .ip6 => |a| {
                const addr: linux.sockaddr.in6 = .{
                    .port = std.mem.nativeToBig(u16, a.port),
                    .flowinfo = 0,
                    .addr = a.bytes,
                    .scope_id = 0,
                };
                result.len = @sizeOf(@TypeOf(addr));
                @memcpy(std.mem.asBytes(&result.storage)[0..result.len], std.mem.asBytes(&addr));
            },
        }
        return result;
    }

    fn decode(self: *const SockAddress) ?Address {
        if (self.len < @sizeOf(@TypeOf(self.storage.family)) or self.len > @sizeOf(linux.sockaddr.storage)) return null;
        switch (self.storage.family) {
            linux.AF.INET => {
                if (self.len < @sizeOf(linux.sockaddr.in)) return null;
                const address: *const linux.sockaddr.in = @ptrCast(&self.storage);
                return .{ .ip4 = .{ .bytes = std.mem.toBytes(address.addr), .port = std.mem.bigToNative(u16, address.port) } };
            },
            linux.AF.INET6 => {
                if (self.len < @sizeOf(linux.sockaddr.in6)) return null;
                const address: *const linux.sockaddr.in6 = @ptrCast(&self.storage);
                return .{ .ip6 = .{ .bytes = address.addr, .port = std.mem.bigToNative(u16, address.port) } };
            },
            else => return null,
        }
    }
};

test "socket endpoint decoding preserves address memory bytes and validates returned lengths" {
    for ([_][]const u8{ "192.0.2.9:4660", "[2001:db8::7]:443", "[::ffff:192.0.2.9]:4660" }) |literal| {
        const endpoint = try Address.parseLiteral(literal);
        var address = SockAddress.init(endpoint);
        try std.testing.expect(std.meta.eql(endpoint, address.decode().?));
        address.len -= 1;
        try std.testing.expect(address.decode() == null);
        address.len = @sizeOf(linux.sockaddr.storage) + 1;
        try std.testing.expect(address.decode() == null);
        address.len = @sizeOf(linux.sockaddr.storage);
        address.storage.family = linux.AF.UNIX;
        try std.testing.expect(address.decode() == null);
    }
}

fn socket(family: u16) !i32 {
    return switch (socketResult(family)) {
        .ok => |fd| fd,
        .err => error.SocketCreateFailed,
    };
}

fn socketResult(family: u16) Result(i32) {
    const rc = linux.socket(family, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, linux.IPPROTO.TCP);
    const err = linux.errno(rc);
    return if (err == .SUCCESS) .{ .ok = @intCast(rc) } else .{ .err = err };
}

pub fn option(fd: i32, level: i32, name: u32, value: i32) !void {
    switch (optionResult(fd, level, name, value)) {
        .ok => {},
        .err => return error.SocketOptionFailed,
    }
}

fn optionResult(fd: i32, level: i32, name: u32, value: i32) Result(void) {
    const bytes = std.mem.asBytes(&value);
    return statusResult(linux.errno(linux.setsockopt(fd, level, name, bytes.ptr, @intCast(bytes.len))));
}

fn socketError(fd: i32, metrics: *@import("metrics.zig").Metrics) Result(void) {
    while (true) {
        metrics.add("getsockopt", 1);
        var value: i32 = 0;
        var len: linux.socklen_t = @sizeOf(i32);
        const err = linux.errno(linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.ERROR, @ptrCast(&value), &len));
        if (err == .INTR) continue;
        if (err != .SUCCESS) return .{ .err = err };
        // SO_ERROR is a positive errno (or zero), not a syscall return value.
        return statusResult(@fromBackingInt(@as(u16, @intCast(value))));
    }
}

pub fn listen(endpoint: Address, reuse_port: bool) !i32 {
    const addr = SockAddress.init(endpoint);
    const fd = try socket(addr.storage.family);
    errdefer close(fd);
    try option(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, 1);
    if (reuse_port) try option(fd, linux.SOL.SOCKET, linux.SO.REUSEPORT, 1);
    if (addr.storage.family == linux.AF.INET6) try option(fd, linux.IPPROTO.IPV6, linux.IPV6.V6ONLY, 1);
    if (linux.errno(linux.bind(fd, @ptrCast(&addr.storage), addr.len)) != .SUCCESS) return error.ListenerBindFailed;
    if (linux.errno(linux.listen(fd, 1024)) != .SUCCESS) return error.ListenerListenFailed;
    return fd;
}

pub const AcceptError = error{ WouldBlock, Interrupted, TransientConnectionError, ResourcePressure, FatalListenerError };

pub fn accept(fd: i32, peer: ?*?Address) AcceptError!i32 {
    // One attempt: EINTR and connection errors consume the server's accept budget.
    const flags = linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC;
    const out = peer orelse return acceptResult(linux.accept4(fd, null, null, flags));
    var address: SockAddress = .{ .storage = undefined, .len = @sizeOf(linux.sockaddr.storage) };
    const client = try acceptResult(linux.accept4(fd, @ptrCast(&address.storage), &address.len, flags));
    out.* = address.decode();
    return client;
}

/// One private hash key per protected process, before any listener exists.
pub fn admissionKey() ![16]u8 {
    var key: [16]u8 = undefined;
    var offset: usize = 0;
    while (offset < key.len) {
        const n = linux.getrandom(key[offset..].ptr, key.len - offset, 0);
        switch (linux.errno(n)) {
            .INTR => continue,
            .SUCCESS => if (n == 0) return error.AdmissionKeyFailed,
            else => return error.AdmissionKeyFailed,
        }
        offset += n;
    }
    return key;
}

fn acceptResult(rc: usize) AcceptError!i32 {
    return switch (linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        .INTR => error.Interrupted,
        .AGAIN => error.WouldBlock, // Linux EWOULDBLOCK is the same value.
        // accept(2)'s pending TCP/IP errors, plus aborted/reset/timed-out peers.
        // The privately owned listener is always SOCK_STREAM/IPPROTO_TCP, so
        // EOPNOTSUPP here follows the documented pending-network-error rule.
        .CONNABORTED, .CONNRESET, .TIMEDOUT, .NETDOWN, .PROTO, .NOPROTOOPT, .HOSTDOWN, .NONET, .HOSTUNREACH, .OPNOTSUPP, .NETUNREACH => error.TransientConnectionError,
        .MFILE, .NFILE, .NOBUFS, .NOMEM, .NOSR => error.ResourcePressure,
        // Invalid listener/arguments and policy failures cannot be repaired by
        // repeatedly accepting; unknown failures stop the server as well.
        else => error.FatalListenerError,
    };
}

pub fn close(fd: i32) void {
    // Linux releases the fd even on EINTR; retrying could close a reused fd.
    if (fd >= 0) _ = linux.close(fd);
}

pub fn nowNs() !u64 {
    var time: linux.timespec = undefined;
    if (linux.errno(linux.clock_gettime(.MONOTONIC, &time)) != .SUCCESS) return error.ClockFailed;
    return @as(u64, @intCast(time.sec)) * std.time.ns_per_s + @as(u64, @intCast(time.nsec));
}

pub fn nowMs() !u64 {
    return (try nowNs()) / std.time.ns_per_ms;
}

pub fn checkFdLimit(max_connections: u32) !void {
    const limit = try std.posix.getrlimit(.NOFILE);
    if (limit.cur < requiredFds(max_connections, 1)) {
        return if (relay_pipe.enabled)
            error.RaiseRLIMIT_NOFILEToAtLeastTwiceMaxConnectionsPlus12
        else
            error.RaiseRLIMIT_NOFILEToAtLeastTwiceMaxConnectionsPlus8;
    }
}

/// Threads share one descriptor table. Retain the old single-owner requirement.
pub fn requiredFds(max_connections: u32, workers: u8) u64 {
    const overhead: u64 = if (workers == 1)
        (if (relay_pipe.enabled) @as(u64, 12) else 8)
    else
        @as(u64, workers) * (if (relay_pipe.enabled) @as(u64, 8) else 4) + 8;
    return @as(u64, max_connections) * 2 + overhead;
}

pub fn checkWorkerFdLimit(max_connections: u32, workers: u8) !void {
    if (workers == 1) return checkFdLimit(max_connections);
    const limit = try std.posix.getrlimit(.NOFILE);
    if (limit.cur < requiredFds(max_connections, workers)) return error.RaiseRLIMIT_NOFILEForAllWorkers;
}

pub fn print(comptime format: []const u8, args: anytype) void {
    var storage: [4096]u8 = undefined;
    const bytes = std.mem.print(&storage, format, args) catch return;
    printBytes(bytes);
}

pub fn printBytes(bytes: []const u8) void {
    var offset: usize = 0;
    while (offset != bytes.len) {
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

test "IPv4 and IPv6 sockaddr preserve network byte order" {
    const v4 = SockAddress.init(try Address.parseLiteral("203.0.113.10:443"));
    const a4: *const linux.sockaddr.in = @ptrCast(&v4.storage);
    try std.testing.expectEqual(@as(u16, 443), std.mem.bigToNative(u16, a4.port));
    try std.testing.expectEqualSlices(u8, &.{ 203, 0, 113, 10 }, std.mem.asBytes(&a4.addr));
    const v6 = SockAddress.init(try Address.parseLiteral("[::1]:8443"));
    const a6: *const linux.sockaddr.in6 = @ptrCast(&v6.storage);
    try std.testing.expectEqual(@as(u16, 8443), std.mem.bigToNative(u16, a6.port));
    try std.testing.expectEqual(@as(u8, 1), a6.addr[15]);
}

test "production accept result distinguishes retry, network, pressure and fatal failures" {
    try std.testing.expectEqual(@as(i32, 42), try acceptResult(42));
    const cases = [_]struct { errno: linux.E, failure: AcceptError }{
        .{ .errno = .AGAIN, .failure = error.WouldBlock },
        .{ .errno = .INTR, .failure = error.Interrupted },
        .{ .errno = .CONNABORTED, .failure = error.TransientConnectionError },
        .{ .errno = .CONNRESET, .failure = error.TransientConnectionError },
        .{ .errno = .TIMEDOUT, .failure = error.TransientConnectionError },
        .{ .errno = .NETDOWN, .failure = error.TransientConnectionError },
        .{ .errno = .PROTO, .failure = error.TransientConnectionError },
        .{ .errno = .NOPROTOOPT, .failure = error.TransientConnectionError },
        .{ .errno = .HOSTDOWN, .failure = error.TransientConnectionError },
        .{ .errno = .NONET, .failure = error.TransientConnectionError },
        .{ .errno = .HOSTUNREACH, .failure = error.TransientConnectionError },
        .{ .errno = .OPNOTSUPP, .failure = error.TransientConnectionError },
        .{ .errno = .NETUNREACH, .failure = error.TransientConnectionError },
        .{ .errno = .MFILE, .failure = error.ResourcePressure },
        .{ .errno = .NFILE, .failure = error.ResourcePressure },
        .{ .errno = .NOBUFS, .failure = error.ResourcePressure },
        .{ .errno = .NOMEM, .failure = error.ResourcePressure },
        .{ .errno = .NOSR, .failure = error.ResourcePressure },
        .{ .errno = .BADF, .failure = error.FatalListenerError },
        .{ .errno = .NOTSOCK, .failure = error.FatalListenerError },
        .{ .errno = .INVAL, .failure = error.FatalListenerError },
        .{ .errno = .FAULT, .failure = error.FatalListenerError },
        .{ .errno = .PERM, .failure = error.FatalListenerError },
        .{ .errno = .ACCES, .failure = error.FatalListenerError },
        .{ .errno = .NOSYS, .failure = error.FatalListenerError },
        .{ .errno = .PROTONOSUPPORT, .failure = error.FatalListenerError },
        .{ .errno = .SOCKTNOSUPPORT, .failure = error.FatalListenerError },
        .{ .errno = .IO, .failure = error.FatalListenerError },
    };
    for (cases) |case| {
        const rc: usize = @bitCast(-@as(isize, @backingInt(case.errno)));
        try std.testing.expectError(case.failure, acceptResult(rc));
    }
}

test "Linux shutdown boundary reports ENOTCONN and keeps invalid descriptors fatal" {
    var io: Io = .{};
    for ([_]u16{ linux.AF.INET, linux.AF.INET6 }) |family| {
        const fd = try socket(family);
        defer close(fd);
        try std.testing.expectEqual(linux.E.NOTCONN, io.shutdown(fd).err);
        try std.testing.expectEqual(.ok, std.meta.activeTag(io.checkSocketError(fd)));
    }
    try std.testing.expectEqual(linux.E.BADF, io.shutdown(-1).err);
    try std.testing.expectEqual(linux.E.BADF, io.checkSocketError(-1).err);
}

test "transfer decoder preserves exact known, retry and unknown Linux errno" {
    try std.testing.expectEqual(@as(usize, 123), transferResult(123).ok);
    for ([_]linux.E{ .AGAIN, .INTR, .CONNRESET, .PIPE, .NOTCONN, .CONNABORTED, .TIMEDOUT, .NETRESET, .NETDOWN, .NETUNREACH, .HOSTUNREACH, .BADF, @fromBackingInt(@as(u16, 4090)) }) |err| {
        const rc: usize = @bitCast(-@as(isize, @backingInt(err)));
        try std.testing.expectEqual(err, transferResult(rc).err);
        try std.testing.expectEqual(err, statusResult(err).err);
    }
}

test "Linux send after local SHUT_WR returns typed EPIPE without SIGPIPE" {
    var fds: [2]i32 = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0, &fds)));
    defer close(fds[0]);
    defer close(fds[1]);
    var io: Io = .{};
    try std.testing.expectEqual(.ok, std.meta.activeTag(io.shutdown(fds[0])));
    try std.testing.expectEqual(linux.E.PIPE, io.send(fds[0], "queued byte").err);
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(linux.E.AGAIN, io.recv(fds[0], &byte).err);
    try std.testing.expectEqual(linux.E.BADF, io.recv(-1, &byte).err);
}

fn testIntegerOption(fd: i32, level: i32, name: u32) !i32 {
    var value: i32 = undefined;
    var len: linux.socklen_t = @sizeOf(i32);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.getsockopt(fd, level, name, @ptrCast(&value), &len)));
    try std.testing.expectEqual(@as(linux.socklen_t, @sizeOf(i32)), len);
    return value;
}

test "Linux TCP setup applies each opt-in independently on IPv4 and IPv6" {
    const keepalive: config_mod.TcpKeepalive = .{ .idle_seconds = 180, .interval_seconds = 15, .probes = 5 };
    const cases = [_]struct { keepalive: ?config_mod.TcpKeepalive, timeout: u32 }{
        .{ .keepalive = null, .timeout = 0 },
        .{ .keepalive = keepalive, .timeout = 0 },
        .{ .keepalive = null, .timeout = 120000 },
        .{ .keepalive = keepalive, .timeout = 120000 },
    };
    for ([_]u16{ linux.AF.INET, linux.AF.INET6 }) |family| for (cases) |case| {
        const fd = try socket(family);
        defer close(fd);
        const io: Io = .{ .tcp_keepalive = case.keepalive, .tcp_user_timeout_ms = case.timeout };
        try std.testing.expectEqual(.ok, std.meta.activeTag(io.configureSocket(fd)));
        try std.testing.expectEqual(@as(i32, 1), try testIntegerOption(fd, linux.IPPROTO.TCP, linux.TCP.NODELAY));
        try std.testing.expectEqual(@as(i32, @intFromBool(case.keepalive != null)), try testIntegerOption(fd, linux.SOL.SOCKET, linux.SO.KEEPALIVE));
        try std.testing.expectEqual(@as(i32, @intCast(case.timeout)), try testIntegerOption(fd, linux.IPPROTO.TCP, linux.TCP.USER_TIMEOUT));
        if (case.keepalive != null) {
            try std.testing.expectEqual(@as(i32, 180), try testIntegerOption(fd, linux.IPPROTO.TCP, linux.TCP.KEEPIDLE));
            try std.testing.expectEqual(@as(i32, 15), try testIntegerOption(fd, linux.IPPROTO.TCP, linux.TCP.KEEPINTVL));
            try std.testing.expectEqual(@as(i32, 5), try testIntegerOption(fd, linux.IPPROTO.TCP, linux.TCP.KEEPCNT));
        }
    };
}

test "default TCP setup leaves inherited keepalive and user timeout untouched" {
    const fd = try socket(linux.AF.INET);
    defer close(fd);
    try option(fd, linux.IPPROTO.TCP, linux.TCP.KEEPIDLE, 321);
    try option(fd, linux.IPPROTO.TCP, linux.TCP.KEEPINTVL, 17);
    try option(fd, linux.IPPROTO.TCP, linux.TCP.KEEPCNT, 7);
    try option(fd, linux.SOL.SOCKET, linux.SO.KEEPALIVE, 1);
    try option(fd, linux.IPPROTO.TCP, linux.TCP.USER_TIMEOUT, 234567);
    const io: Io = .{};
    try std.testing.expectEqual(.ok, std.meta.activeTag(io.configureSocket(fd)));
    try std.testing.expectEqual(@as(i32, 1), try testIntegerOption(fd, linux.SOL.SOCKET, linux.SO.KEEPALIVE));
    try std.testing.expectEqual(@as(i32, 321), try testIntegerOption(fd, linux.IPPROTO.TCP, linux.TCP.KEEPIDLE));
    try std.testing.expectEqual(@as(i32, 17), try testIntegerOption(fd, linux.IPPROTO.TCP, linux.TCP.KEEPINTVL));
    try std.testing.expectEqual(@as(i32, 7), try testIntegerOption(fd, linux.IPPROTO.TCP, linux.TCP.KEEPCNT));
    try std.testing.expectEqual(@as(i32, 234567), try testIntegerOption(fd, linux.IPPROTO.TCP, linux.TCP.USER_TIMEOUT));
    try std.testing.expectEqual(linux.E.BADF, io.configureSocket(-1).err);
}

test "pipe setup retries pressure and distinguishes resize policy from permanent errors" {
    for ([_]linux.E{ .MFILE, .NFILE, .NOMEM, .NOBUFS, .AGAIN, .INTR }) |err| {
        const retry: PipeState = .{ .retry_at_ms = 1042 };
        try std.testing.expectEqual(retry, PipeState.setupFailure(err, 42, false));
        try std.testing.expectEqual(retry, PipeState.setupFailure(err, 42, true));
    }
    try std.testing.expectEqual(PipeState{ .retry_at_ms = 30_042 }, PipeState.setupFailure(.PERM, 42, true));
    try std.testing.expectEqual(PipeState{ .retry_at_ms = std.math.maxInt(u64) }, PipeState.setupFailure(.MFILE, std.math.maxInt(u64) - 1, false));
    try std.testing.expect(PipeState.setupFailure(.PERM, 42, false) == .disabled);
    try std.testing.expect(PipeState.setupFailure(.INVAL, 42, true) == .disabled);
}

test "worker retries at the deadline, reuses both pipes and never reopens disabled pipes" {
    if (!relay_pipe.enabled) return error.SkipZigTest;
    var io: Io = .{ .shared_pipes = PipeState.setupFailure(.MFILE, 42, false) };
    defer io.deinit();
    const capacity = std.heap.pageSize();
    try std.testing.expect(io.openRelayPipes(capacity, 1041) == null);
    if (@import("metrics.zig").enabled) try std.testing.expectEqual(@as(u64, 0), io.metrics.get("pipe2"));
    const pipes = io.openRelayPipes(capacity, 1042) orelse return error.TestExpectedSharedPipes;
    const reused = io.openRelayPipes(capacity, 1043) orelse return error.TestExpectedSharedPipes;
    try std.testing.expectEqual(pipes, reused);
    io.disableSharedPipes();
    try std.testing.expect(io.openRelayPipes(capacity, std.math.maxInt(u64)) == null);
    for (pipes) |pipe| for (pipe.fds) |fd| {
        try std.testing.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(fd, linux.F.GETFD, 0)));
    };
    if (@import("metrics.zig").enabled) {
        try std.testing.expectEqual(@as(u64, 2), io.metrics.get("pipe2"));
        try std.testing.expectEqual(@as(u64, 0), io.metrics.get("pipe_live"));
    }
}

test "backend sockets are configured before connect and failed setup releases its fd" {
    for ([_][]const u8{ "127.0.0.1:0", "[::1]:0" }) |literal| {
        const listener = try listen(try Address.parseLiteral(literal), false);
        defer close(listener);
        var bound: SockAddress = .{ .storage = std.mem.zeroes(linux.sockaddr.storage), .len = @sizeOf(linux.sockaddr.storage) };
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.getsockname(listener, @ptrCast(&bound.storage), &bound.len)));
        const destination = bound.decode().?;
        var io: Io = .{ .tcp_keepalive = .{ .idle_seconds = 180, .interval_seconds = 15, .probes = 5 }, .tcp_user_timeout_ms = 120000 };
        const connected = io.startConnect(destination).ok;
        defer close(connected.fd);
        try std.testing.expectEqual(@as(i32, 1), try testIntegerOption(connected.fd, linux.SOL.SOCKET, linux.SO.KEEPALIVE));
        try std.testing.expectEqual(@as(i32, 180), try testIntegerOption(connected.fd, linux.IPPROTO.TCP, linux.TCP.KEEPIDLE));
        try std.testing.expectEqual(@as(i32, 15), try testIntegerOption(connected.fd, linux.IPPROTO.TCP, linux.TCP.KEEPINTVL));
        try std.testing.expectEqual(@as(i32, 5), try testIntegerOption(connected.fd, linux.IPPROTO.TCP, linux.TCP.KEEPCNT));
        try std.testing.expectEqual(@as(i32, 120000), try testIntegerOption(connected.fd, linux.IPPROTO.TCP, linux.TCP.USER_TIMEOUT));
        const next_fd = try socket(bound.storage.family);
        close(next_fd);
        // Bypass Config only to exercise the kernel's EINVAL and ownership path.
        var failed: Io = .{ .tcp_keepalive = .{ .idle_seconds = 0, .interval_seconds = 15, .probes = 5 } };
        try std.testing.expectEqual(linux.E.INVAL, failed.startConnect(destination).err);
        const probe = try socket(bound.storage.family);
        defer close(probe);
        try std.testing.expectEqual(next_fd, probe);
        if (@import("metrics.zig").enabled) {
            try std.testing.expectEqual(@as(u64, 1), failed.metrics.get("close"));
            try std.testing.expectEqual(@as(u64, 0), failed.metrics.get("connect"));
        }
    }
}
