//! Startup-only Linux lookup with bounded search names and one resolver snapshot.
const std = @import("std");
const Io = std.Io;
const net = Io.net;
const HostName = net.HostName;
const Address = net.IpAddress;

const Selection = struct {
    ip4: ?Address = null,
    ip6: ?Address = null,

    fn add(self: *Selection, address: Address) void {
        const effective = switch (address) {
            .ip4 => address,
            .ip6 => |ip6| Address.fromIp6(ip6),
        };
        switch (effective) {
            .ip4 => if (self.ip4 == null) {
                self.ip4 = address;
            },
            .ip6 => if (self.ip6 == null) {
                self.ip6 = address;
            },
        }
    }

    fn result(self: Selection) !Address {
        return self.ip4 orelse self.ip6 orelse return error.NoAddressReturned;
    }
};

pub fn lookup(name: HostName, io: Io, port: u16) !Address {
    var selection: Selection = .{};
    try collect(name, io, &selection, port);
    return selection.result();
}

fn collect(name: HostName, io: Io, results: *Selection, port: u16) !void {
    if (try lookupHosts(name, io, results, port)) return;
    const localhost = if (std.mem.endsWith(u8, name.bytes, ".")) "localhost." else "localhost";
    if (std.mem.endsWith(u8, name.bytes, localhost) and
        (name.bytes.len == localhost.len or name.bytes[name.bytes.len - localhost.len - 1] == '.'))
    {
        results.add(.{ .ip6 = .loopback(port) });
        results.add(.{ .ip4 = .loopback(port) });
        return;
    }

    const rc = HostName.ResolvConf.init(io) catch return error.ResolvConfParseFailed;
    // The std parser accepts zero; reject it before timeout division or DNS I/O.
    if (rc.attempts == 0) return error.InvalidDnsAttempts;
    const absolute = std.mem.endsWith(u8, name.bytes, ".");
    const bare = name.bytes[0 .. name.bytes.len - @intFromBool(absolute)];
    if (!absolute and std.mem.countScalar(u8, name.bytes, '.') < rc.ndots) {
        var buffer: [HostName.max_len]u8 = undefined;
        var suffixes = std.mem.tokenizeAny(u8, rc.search_buffer[0..rc.search_len], " \t");
        while (suffixes.next()) |suffix| {
            const candidate = searchName(&buffer, bare, suffix) orelse continue;
            lookupDns(candidate.bytes, io, &rc, results, port) catch |err| switch (err) {
                error.NoAddressReturned => continue,
                else => return err,
            };
            return;
        }
    }
    try lookupDns(bare, io, &rc, results, port);
}

fn searchName(buffer: *[HostName.max_len]u8, name: []const u8, suffix: []const u8) ?HostName {
    if (name.len >= buffer.len or suffix.len > buffer.len - name.len - 1) return null;
    @memcpy(buffer[0..name.len], name);
    buffer[name.len] = '.';
    @memcpy(buffer[name.len + 1 ..][0..suffix.len], suffix);
    return HostName.init(buffer[0 .. name.len + 1 + suffix.len]) catch null;
}

fn lookupHosts(name: HostName, io: Io, results: *Selection, port: u16) !bool {
    const file = Io.Dir.openFileAbsolute(io, "/etc/hosts", .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.AccessDenied => return false,
        else => return err,
    };
    defer file.close(io);
    var storage: [512]u8 = undefined;
    var file_reader = file.reader(io, &storage);
    const reader = &file_reader.interface;
    // Keep only the current field across refills. A length one past the
    // buffer marks an oversized token, which must never match by prefix.
    var field: [HostName.max_len]u8 = undefined;
    var len: usize = 0;
    var address: ?net.IpAddress = null;
    var skip_rest = false;
    var found = false;
    while (true) {
        const c = reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => if (len == 0) break else '\n',
            error.ReadFailed => return file_reader.err.?,
        };
        if (skip_rest and c != '\n') continue;
        switch (c) {
            ' ', '\t', '\r', '\n', '#' => {},
            else => {
                if (len < field.len) field[len] = c;
                if (len <= field.len) len += 1;
                continue;
            },
        }
        if (len != 0) {
            if (address) |ip| {
                if (len <= field.len and std.ascii.eqlIgnoreCase(field[0..len], name.bytes)) {
                    results.add(ip);
                    found = true;
                    skip_rest = true;
                }
            } else {
                if (len <= field.len) {
                    const text = field[0..len];
                    address = net.IpAddress.parseIp4(text, port) catch
                        (net.IpAddress.parseIp6(text, port) catch null);
                }
                skip_rest = address == null;
            }
            len = 0;
        }
        if (c == '#') skip_rest = true;
        if (c == '\n') {
            address = null;
            skip_rest = false;
        }
    }
    return found;
}

fn query(buffer: *[280]u8, name_with_root: []const u8, record: HostName.DnsRecord, id: [2]u8) ![]const u8 {
    const name = try HostName.init(name_with_root);
    const bytes = name.bytes[0 .. name.bytes.len - @intFromBool(std.mem.endsWith(u8, name.bytes, "."))];
    @memset(buffer[0..12], 0);
    buffer[0..2].* = id;
    buffer[2] = 1;
    buffer[5] = 1;
    var position: usize = 12;
    var labels = std.mem.splitScalar(u8, bytes, '.');
    while (labels.next()) |label| {
        buffer[position] = @intCast(label.len);
        position += 1;
        @memcpy(buffer[position..][0..label.len], label);
        position += label.len;
    }
    buffer[position] = 0;
    std.mem.writeInt(u16, buffer[position + 1 ..][0..2], @backingInt(record), .big);
    std.mem.writeInt(u16, buffer[position + 3 ..][0..2], 1, .big);
    return buffer[0 .. position + 5];
}

// A complete response can have no addresses (including RFC 2308 type 3).
// Keep it distinct from a datagram that leaves the question outstanding.
const Answer = struct { address: ?Address = null };

fn read16(bytes: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..2], .big);
}

// Return the end on the wire. Follow only references to earlier, disjoint
// suffixes, so even a chain of compression pointers has a finite bound.
fn nameEnd(packet: []const u8, start: usize) ?usize {
    var pos = start;
    var limit = packet.len;
    var suffix = start;
    var end: ?usize = null;
    var expanded: usize = 1; // root
    while (pos < limit) {
        const len = packet[pos];
        if (len == 0) return end orelse pos + 1;
        if (len & 0xc0 == 0xc0) {
            if (limit - pos < 2) return null;
            const target = read16(packet, pos) & 0x3fff;
            if (target < 12 or target >= suffix) return null;
            if (end == null) end = pos + 2;
            limit = suffix;
            pos = target;
            suffix = target;
            continue;
        }
        if (len > 63) return null;
        pos += 1 + len;
        expanded += 1 + len;
        if (expanded > 255) return null;
    }
    return null;
}

fn parseReply(packet: []const u8, request: []const u8, port: u16) ?Answer {
    // ID and nameserver were matched by the caller. Require a standard
    // response without TC and the one question we actually sent.
    if (packet.len < request.len or packet[2] & 0xfa != 0x80 or packet[3] & 0x40 != 0) return null;
    const rcode = packet[3] & 15;
    if (rcode != 0 and rcode != 3) return null;
    const qtype = request.len - 4;
    if (read16(packet, 4) != 1 or !std.ascii.eqlIgnoreCase(packet[12..qtype], request[12..qtype]) or
        !std.mem.eql(u8, packet[qtype..request.len], request[qtype..])) return null;

    const answers: usize = read16(packet, 6);
    const authority_end = answers + read16(packet, 8);
    const total = authority_end + read16(packet, 10);
    var pos = request.len;
    var selection: Selection = .{};
    var ns = false;
    var soa = false;
    for (0..total) |i| {
        pos = nameEnd(packet, pos) orelse return null;
        if (packet.len - pos < 10) return null;
        const kind = read16(packet, pos);
        const class = read16(packet, pos + 2);
        const len = read16(packet, pos + 8);
        pos += 10;
        if (len > packet.len - pos) return null;
        const data = packet[pos..][0..len];
        pos += len;
        if (class != 1) continue;
        switch (kind) {
            1 => if (len != 4) return null,
            28 => if (len != 16) return null,
            2, 5 => if ((nameEnd(packet, pos - len) orelse return null) != pos) return null,
            6 => {
                const mname = nameEnd(packet, pos - len) orelse return null;
                const rname = nameEnd(packet, mname) orelse return null;
                if (rname + 20 != pos) return null;
            },
            else => {},
        }
        if (i >= answers and i < authority_end) {
            ns = ns or kind == 2;
            soa = soa or kind == 6;
        }
        if (i >= answers or rcode != 0 or kind != read16(request, qtype)) continue;
        selection.add(switch (kind) {
            1 => .{ .ip4 = .{ .bytes = data[0..4].*, .port = port } },
            28 => .{ .ip6 = .{ .bytes = data[0..16].*, .port = port } },
            else => unreachable,
        });
    }
    if (pos != packet.len) return null;
    const address = selection.result() catch {
        if (rcode == 0 and ns and !soa) return null; // referral
        return .{};
    };
    return .{ .address = address };
}

fn lookupDns(name: []const u8, io: Io, rc: *const HostName.ResolvConf, results: *Selection, port: u16) !void {
    var ids: [4]u8 = undefined;
    io.random(&ids);
    if (std.mem.eql(u8, ids[0..2], ids[2..4])) ids[3] ^= 1;
    var query_buffers: [2][280]u8 = undefined;
    const queries = [_][]const u8{
        try query(&query_buffers[0], name, .A, ids[0..2].*),
        try query(&query_buffers[1], name, .AAAA, ids[2..4].*),
    };
    var mapped_buffer: [HostName.ResolvConf.max_nameservers]net.IpAddress = undefined;
    const mapped = mapped_buffer[0..rc.nameservers_len];
    var any_ip6 = false;
    for (rc.nameservers(), mapped) |ns, *dest| {
        dest.* = .{ .ip6 = .fromAny(ns) };
        any_ip6 = any_ip6 or ns == .ip6;
    }
    const socket = bound: {
        if (any_ip6) ip6: {
            const address: net.IpAddress = .{ .ip6 = .unspecified(0) };
            const handle = address.bind(io, .{ .ip6_only = false, .mode = .dgram }) catch |err| switch (err) {
                error.AddressFamilyUnsupported => break :ip6,
                else => return err,
            };
            break :bound handle;
        }
        any_ip6 = false;
        const address: net.IpAddress = .{ .ip4 = .unspecified(0) };
        break :bound try address.bind(io, .{ .mode = .dgram });
    };
    defer socket.close(io);
    const nameservers = if (any_ip6) mapped else rc.nameservers();
    var answers: [2]?Answer = @splat(null);
    var receive_storage: [2048]u8 = undefined;
    var remaining: usize = answers.len;
    const clock: Io.Clock = .boot;
    const deadline = clock.now(io).addDuration(.fromSeconds(rc.timeout_seconds));
    const attempt_duration: Io.Duration = .{
        .nanoseconds = (std.time.ns_per_s / rc.attempts) * @as(i96, rc.timeout_seconds),
    };
    send: for (0..rc.attempts) |attempt| {
        const now = clock.now(io);
        if (now.nanoseconds >= deadline.nanoseconds) return error.NameServerFailure;
        const attempt_deadline: Io.Timestamp = .{
            .nanoseconds = if (attempt + 1 == rc.attempts) deadline.nanoseconds else @min(deadline.nanoseconds, now.addDuration(attempt_duration).nanoseconds),
        };
        const timeout: Io.Timeout = .{ .deadline = .{ .raw = attempt_deadline, .clock = clock } };
        const max_messages = queries.len * HostName.ResolvConf.max_nameservers;
        var outgoing: [max_messages]net.OutgoingMessage = undefined;
        var count: usize = 0;
        for (queries, answers) |request, answer| {
            if (answer != null) continue;
            for (nameservers) |*ns| {
                if (!any_ip6 and ns.* == .ip6) continue;
                outgoing[count] = .{ .address = ns, .data_ptr = request.ptr, .data_len = request.len };
                count += 1;
            }
        }
        if (count == 0) return error.NameServerFailure;
        var next: usize = 0;
        while (next < count) {
            if (clock.now(io).nanoseconds >= attempt_deadline.nanoseconds) continue :send;
            const send_err, const sent = socket.sendManyTimeout(io, outgoing[next..count], .{}, timeout);
            next += sent;
            // A short success leaves the next message pending. On a send error
            // skip just the failed datagram so later resolvers still get queries.
            if (send_err) |err| switch (err) {
                error.Canceled => return err,
                error.Timeout => continue :send,
                else => next += 1,
            } else if (sent == 0) {
                // Bound an unexpected zero-progress completion as one failed send.
                next += 1;
            }
        }
        // A ready socket can complete a receive even with an expired I/O timeout.
        // Bound the drain explicitly so discarded replies cannot postpone retries.
        while (clock.now(io).nanoseconds < attempt_deadline.nanoseconds) {
            var incoming: [max_messages]net.IncomingMessage = @splat(.init);
            const recv_err, const received = socket.receiveManyTimeout(io, &incoming, &receive_storage, .{}, timeout);
            if (recv_err) |err| if (err == error.Canceled) return err;
            // A retry boundary controls sending. Only the absolute lookup
            // deadline invalidates a batch already returned by the socket.
            if (clock.now(io).nanoseconds >= deadline.nanoseconds) return error.NameServerFailure;
            for (incoming[0..received]) |*message| {
                const reply = message.data;
                if (message.flags.trunc or reply.len < 12) continue;
                for (nameservers) |*ns| {
                    if (message.from.eql(ns)) break;
                } else continue;
                const index = for (queries, 0..) |request, index| {
                    if (std.mem.eql(u8, reply[0..2], request[0..2])) break index;
                } else continue;
                if (answers[index] != null) continue;
                answers[index] = parseReply(reply, queries[index], port) orelse continue;
                remaining -= 1;
                if (remaining == 0) break :send;
            }
            if (recv_err) |err| if (err == error.Timeout) continue :send;
        }
    } else return error.NameServerFailure;

    var found = false;
    for (answers) |answer| {
        if (answer.?.address) |address| {
            results.add(address);
            found = true;
        }
    }
    if (!found) return error.NoAddressReturned;
}

test "resolved selection prefers the first IPv4 otherwise the first IPv6" {
    var selection: Selection = .{};
    try std.testing.expectError(error.NoAddressReturned, selection.result());
    const first6 = try Address.parseLiteral("[2001:db8::10]:443");
    selection.add(first6);
    selection.add(try Address.parseLiteral("[2001:db8::20]:443"));
    try std.testing.expect(std.meta.eql(first6, try selection.result()));
    const first4 = try Address.parseLiteral("203.0.113.10:443");
    selection.add(first4);
    selection.add(try Address.parseLiteral("203.0.113.20:443"));
    try std.testing.expect(std.meta.eql(first4, try selection.result()));
    var mapped: Selection = .{};
    mapped.add(first6);
    const alias = try Address.parseLiteral("[::ffff:203.0.113.10]:443");
    mapped.add(alias);
    try std.testing.expect(std.meta.eql(alias, try mapped.result()));
}

test "search candidates stay inside DNS and storage limits" {
    var storage: [HostName.max_len]u8 = undefined;
    const label63: [63]u8 = @splat('a');
    const label30: [30]u8 = @splat('b');
    const label40: [40]u8 = @splat('c');
    const label61: [61]u8 = @splat('d');
    const label62: [62]u8 = @splat('e');
    const dot = [_]u8{'.'};
    const boundary = label63 ++ dot ++ label63 ++ dot ++ label63;
    const long_name = boundary ++ dot ++ label30;
    try std.testing.expect(searchName(&storage, &long_name, &label40) == null);
    const valid = searchName(&storage, &boundary, &label61).?;
    try std.testing.expectEqual(@as(usize, 253), valid.bytes.len);
    try std.testing.expect(searchName(&storage, &boundary, &label62) == null);
    try std.testing.expect(searchName(&storage, "backend", "bad..suffix") == null);
    const rooted_suffix = label61 ++ dot;
    const rooted = searchName(&storage, &boundary, &rooted_suffix).?;
    try std.testing.expectEqual(@as(usize, 254), rooted.bytes.len);
    var wire: [280]u8 = undefined;
    const encoded = try query(&wire, rooted.bytes, .A, .{ 0x12, 0x34 });
    try std.testing.expectEqual(@as(usize, 271), encoded.len);
    try std.testing.expectEqualSlices(u8, &.{ 0x12, 0x34, 1, 0, 0, 1 }, encoded[0..6]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 0, 1 }, encoded[encoded.len - 4 ..]);
}

test "DNS completion distinguishes NODATA from incomplete or mismatched responses" {
    var storage: [280]u8 = undefined;
    const request = try query(&storage, "backend.example.test", .A, .{ 1, 2 });
    var wire: [512]u8 = undefined;
    @memcpy(wire[0..request.len], request);
    wire[2] |= 0x80;
    const empty = wire[0..request.len];
    try std.testing.expect(parseReply(empty, request, 443).?.address == null);
    wire[2] |= 2;
    try std.testing.expect(parseReply(empty, request, 443) == null);
    wire[2] &= ~@as(u8, 2);
    wire[13] ^= 1;
    try std.testing.expect(parseReply(empty, request, 443) == null);
    wire[13] ^= 1;
    wire[7] = 1;
    const rr = [_]u8{ 0xc0, 12, 0, 1, 0, 1, 0, 0, 0, 1, 0, 4, 192, 0, 2, 1 };
    const full = wire[0 .. request.len + rr.len];
    @memcpy(full[request.len..], &rr);
    for (request.len..full.len) |len| try std.testing.expect(parseReply(full[0..len], request, 443) == null);
    const address = parseReply(full, request, 443).?.address.?;
    try std.testing.expect(std.meta.eql(try Address.parseLiteral("192.0.2.1:443"), address));
    wire[11] = 1;
    try std.testing.expect(parseReply(full, request, 443) == null);
    wire[11] = 0;
    wire[request.len + 1] = @intCast(request.len);
    try std.testing.expect(parseReply(full, request, 443) == null);
}

test "DNS batches preserve unsent queries and enforce absolute retry deadlines" {
    const ReadyDns = struct {
        const Self = @This();
        const Reply = enum { wrong_id, duplicate_a, partial_send, late_complete, servfail };

        reply: Reply,
        time_ns: i96 = 0,
        receives: usize = 0,
        sends: usize = 0,
        backup_queries: usize = 0,
        closed: usize = 0,
        latest_timeout_ns: i96 = 0,

        const vtable: Io.VTable = table: {
            var value = Io.failing.vtable.*;
            value.now = now;
            value.netBindIp = bind;
            value.netClose = close;
            value.batchAwaitConcurrent = awaitBatch;
            break :table value;
        };

        fn context(userdata: ?*anyopaque) *Self {
            return @ptrCast(@alignCast(userdata.?));
        }

        fn now(userdata: ?*anyopaque, _: Io.Clock) Io.Timestamp {
            return .{ .nanoseconds = context(userdata).time_ns };
        }

        fn bind(_: ?*anyopaque, address: *const net.IpAddress, _: net.IpAddress.BindOptions) net.IpAddress.BindError!net.Socket {
            return .{ .handle = 123, .address = address.* };
        }

        fn close(userdata: ?*anyopaque, sockets: []const net.Socket) void {
            context(userdata).closed += sockets.len;
        }

        fn awaitBatch(userdata: ?*anyopaque, batch: *Io.Batch, timeout: Io.Timeout) Io.Batch.AwaitConcurrentError!void {
            const self = context(userdata);
            self.latest_timeout_ns = @max(self.latest_timeout_ns, timeout.deadline.raw.nanoseconds);
            const index = batch.submitted.head;
            const storage = &batch.storage[index.toIndex()];
            const result: Io.Operation.Result = switch (storage.submission.operation) {
                .net_send => |send| sent: {
                    self.sends += 1;
                    if (self.reply == .partial_send) {
                        if (self.sends > 4) return error.Canceled;
                        const message = send.messages[0];
                        if (message.address.ip4.port == 54) break :sent .{ .net_send = .{ error.NetworkUnreachable, 0 } };
                        // Only the first datagram reached the backup. Its next
                        // successful send must be AAAA, without repeating A.
                        const kind = message.data_ptr[message.data_len - 3];
                        if (kind != (if (self.backup_queries == 0) @as(u8, 1) else 28)) return error.Canceled;
                        self.backup_queries += 1;
                        break :sent .{ .net_send = .{ null, 1 } };
                    }
                    break :sent .{ .net_send = .{ null, send.messages.len } };
                },
                .net_receive => |receive| received: {
                    // Never return Timeout: model queued data even after expiry.
                    // This cap makes a missing deadline fail without hanging CI.
                    if (self.receives == 16) return error.Canceled;
                    self.receives += 1;
                    self.time_ns += if (self.reply == .partial_send) @as(i96, std.time.ns_per_ms) else 600 * std.time.ns_per_ms;
                    var packet: [280]u8 = undefined;
                    const complete = self.reply == .partial_send or self.reply == .late_complete;
                    const kind: HostName.DnsRecord = if (complete and self.receives == 2) .AAAA else .A;
                    const request = query(&packet, "backend.example.test", kind, .{ 0, 0 }) catch unreachable;
                    const data = receive.data_buffer[0..request.len];
                    @memcpy(data, request);
                    data[2] |= 0x80;
                    // Io.failing supplies zero random bytes, so the A ID is zero.
                    if (self.reply == .wrong_id) @memset(data[0..2], 0xff);
                    if (self.reply == .servfail) data[3] = 2;
                    if (self.reply == .partial_send and self.receives > self.backup_queries) return error.Canceled;
                    if (kind == .AAAA) data[1] = 1;
                    receive.message_buffer[0].from = .{ .ip4 = .loopback(53) };
                    receive.message_buffer[0].data = data;
                    receive.message_buffer[0].flags = @bitCast(@as(u8, 0));
                    break :received .{ .net_receive = .{ null, 1 } };
                },
                else => unreachable,
            };
            storage.* = .{ .completion = .{ .node = .{ .next = .none }, .result = result } };
            batch.submitted = .empty;
            batch.completed = .{ .head = index, .tail = index };
        }
    };

    for ([_]ReadyDns.Reply{ .wrong_id, .duplicate_a, .partial_send, .late_complete, .servfail }) |reply| {
        for ([_]u32{ 1, 2 }) |attempts| {
            var fake: ReadyDns = .{ .reply = reply };
            const io: Io = .{ .userdata = &fake, .vtable = &ReadyDns.vtable };
            var rc: HostName.ResolvConf = .{
                .attempts = attempts,
                .ndots = 1,
                .timeout_seconds = 1,
                .nameservers_buffer = undefined,
                .nameservers_len = 1,
                .search_buffer = undefined,
                .search_len = 0,
            };
            rc.nameservers_buffer[0] = .{ .ip4 = .loopback(53) };
            var results: Selection = .{};
            if (reply == .partial_send) {
                rc.nameservers_len = 2;
                rc.nameservers_buffer[0] = .{ .ip4 = .loopback(54) };
                rc.nameservers_buffer[1] = .{ .ip4 = .loopback(53) };
                // Both NODATA replies arrived from the backup within attempt one.
                try std.testing.expectError(error.NoAddressReturned, lookupDns("backend.example.test", io, &rc, &results, 443));
                try std.testing.expectEqual(@as(usize, 4), fake.sends);
                try std.testing.expectEqual(@as(usize, 2), fake.backup_queries);
                try std.testing.expectEqual(@as(usize, 1), fake.closed);
                continue;
            }
            try std.testing.expectError(error.NameServerFailure, lookupDns("backend.example.test", io, &rc, &results, 443));
            try std.testing.expectEqual(@as(usize, 2), fake.receives);
            try std.testing.expectEqual(@as(usize, attempts), fake.sends);
            try std.testing.expectEqual(@as(i96, std.time.ns_per_s), fake.latest_timeout_ns);
            try std.testing.expectEqual(@as(usize, 1), fake.closed);
        }
    }
}
