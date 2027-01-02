//! Process-wide admission only. A worker owns every socket, slot and stage
//! until release. A bucket contains no pointers back into those resources.
const std = @import("std");
const config = @import("config.zig");
const net = @import("linux_io.zig");
const Mutex = @import("worker_control.zig").Mutex;
const Warning = @import("log.zig").Warning;
const Address = config.Address;
const Key = [16]u8;
const ways = 32;
const unit: u64 = std.time.ns_per_s;

const Entry = struct {
    key: Key,
    connections: u32 = 0,
    handshakes: u32 = 0,
    updated_ns: u64 = 0,
    debt: u64 = 0,

    // One nanosecond retires rate units. The maximum burst owes 10^15
    // units, so a saturated refill always clears the entire debt.
    fn remaining(self: *const Entry, now_ns: u64, rate: u32) u64 {
        return self.debt -| ((now_ns - self.updated_ns) *| rate);
    }
};

const Bucket = struct {
    mutex: Mutex align(64) = .{},
    entries: [ways]Entry = undefined,
    used: u32 = 0,
    now_ns: u64 = 0,

    fn find(self: *Bucket, key: Key, rate: u32) ?u32 {
        var reusable: ?u32 = null;
        for (self.entries[0..self.used], 0..) |*entry, i| {
            if (std.mem.eql(u8, &entry.key, &key)) return @intCast(i);
            // Keep looking for a later exact match before recycling a hole.
            if (reusable == null and entry.connections == 0 and entry.handshakes == 0 and
                entry.remaining(self.now_ns, rate) == 0) reusable = @intCast(i);
        }
        const index = reusable orelse blk: {
            if (self.used == ways) return null;
            self.used += 1;
            break :blk self.used - 1;
        };
        self.entries[index] = .{ .key = key };
        return index;
    }
};

const Decision = union(enum) { admitted: u32, rejected: Warning };
const Release = enum { staging, connection, both };

pub const Table = struct {
    buckets: []Bucket,
    secret: Key,
    limits: config.PerIp,
    shared: bool,

    fn bucketCount(raw: config.Raw) usize {
        // Mean of at most eight distinct active IPs per 32-way bucket.
        // Leave extra history for short-lived clients on small relays.
        const minimum: usize = if (raw.per_ip.rate_per_second != 0) 128 else 1;
        return @max(minimum, (raw.max_connections + 7) / 8);
    }

    pub fn bytes(raw: config.Raw) usize {
        return if (raw.per_ip.enabled()) bucketCount(raw) * @sizeOf(Bucket) else 0;
    }

    pub fn init(allocator: std.mem.Allocator, raw: config.Raw) !?Table {
        if (!raw.per_ip.enabled()) return null;
        const secret = try net.admissionKey();
        const buckets = try allocator.alloc(Bucket, bucketCount(raw));
        @memset(buckets, .{});
        return .{ .buckets = buckets, .secret = secret, .limits = raw.per_ip, .shared = raw.workers > 1 };
    }

    pub fn deinit(self: *const Table, allocator: std.mem.Allocator) void {
        allocator.free(self.buckets);
    }

    pub fn admit(self: *const Table, peer: Address, now_ns: u64) Decision {
        const key = std.Io.net.Ip6Address.fromAny(peer).bytes;
        const hash = std.crypto.auth.siphash.SipHash64(2, 4).toInt(&key, &self.secret);
        const id: u32 = @intCast(hash % self.buckets.len);
        const bucket = &self.buckets[id];
        if (self.shared) bucket.mutex.lock();
        defer if (self.shared) bucket.mutex.unlock();

        // Different workers may sample the clock in the opposite order
        // from lock acquisition. Never issue the same refill interval twice.
        bucket.now_ns = @max(bucket.now_ns, now_ns);
        const limits = self.limits;
        const index = bucket.find(key, limits.rate_per_second) orelse return .{ .rejected = .ip_table_full };
        const entry = &bucket.entries[index];
        if (limits.max_connections != 0 and entry.connections >= limits.max_connections) return .{ .rejected = .ip_connections };
        if (limits.max_handshakes != 0 and entry.handshakes >= limits.max_handshakes) return .{ .rejected = .ip_handshakes };
        if (limits.rate_per_second != 0) {
            const debt = entry.remaining(bucket.now_ns, limits.rate_per_second);
            if (debt + unit > @as(u64, limits.capacity()) * unit) return .{ .rejected = .ip_rate };
            entry.debt = debt + unit;
            entry.updated_ns = bucket.now_ns;
        }
        if (limits.max_connections != 0) entry.connections += 1;
        if (limits.max_handshakes != 0) entry.handshakes += 1;
        return .{ .admitted = id * ways + index };
    }

    /// The corresponding nonzero count pins the entry until this release.
    /// Rate-only admissions never pin or dereference a recycled index.
    pub fn release(self: *const Table, index: u32, part: Release) void {
        const staging = part != .connection and self.limits.max_handshakes != 0;
        const connection = part != .staging and self.limits.max_connections != 0;
        if (!staging and !connection) return;
        const bucket = &self.buckets[index / ways];
        if (self.shared) bucket.mutex.lock();
        defer if (self.shared) bucket.mutex.unlock();
        const entry = &bucket.entries[index % ways];
        if (staging) entry.handshakes -= 1;
        if (connection) entry.connections -= 1;
    }
};

fn testTable(buckets: []Bucket, limits: config.PerIp) Table {
    return .{ .buckets = buckets, .limits = limits, .secret = @splat(0), .shared = true };
}

test "one exact key across ports and mapped addresses, two independent lifetimes" {
    var buckets: [1]Bucket = .{.{}};
    const table = testTable(&buckets, .{ .max_connections = 2, .max_handshakes = 1 });
    const a = try Address.parseLiteral("192.0.2.1:42");
    const mapped = try Address.parseLiteral("[::ffff:192.0.2.1]:43");
    const first = table.admit(a, 0).admitted;
    try std.testing.expectEqual(Warning.ip_handshakes, table.admit(mapped, 1).rejected);
    table.release(first, .staging);
    const second = table.admit(mapped, 2).admitted;
    try std.testing.expectEqual(first, second);
    try std.testing.expectEqual(Warning.ip_connections, table.admit(a, 3).rejected);
    const v6 = table.admit(try Address.parseLiteral("[2001:db8::1]:42"), 4).admitted;
    const neighbor = table.admit(try Address.parseLiteral("[2001:db8::2]:42"), 4).admitted;
    try std.testing.expect(v6 != neighbor and first != v6);
    table.release(first, .connection);
    try std.testing.expectEqual(Warning.ip_handshakes, table.admit(a, 5).rejected);
    table.release(second, .both);
    table.release(v6, .both);
    // A reusable earlier slot must not hide a matching live key.
    try std.testing.expectEqual(Warning.ip_handshakes, table.admit(try Address.parseLiteral("[2001:db8::2]:7"), 6).rejected);
    table.release(neighbor, .both);
    table.release(table.admit(a, 7).admitted, .both);
}

test "fractional refill survives close, reordering and denials without extending debt" {
    const ms = std.time.ns_per_ms;
    var buckets: [1]Bucket = .{.{}};
    const table = testTable(&buckets, .{ .max_connections = 1, .rate_per_second = 3, .burst = 2 });
    const peer = try Address.parseLiteral("127.0.0.1:1");
    const first = table.admit(peer, 1000 * ms).admitted;
    try std.testing.expectEqual(Warning.ip_connections, table.admit(peer, 1000 * ms).rejected);
    table.release(first, .both);
    table.release(table.admit(peer, 500 * ms).admitted, .both);
    try std.testing.expectEqual(Warning.ip_rate, table.admit(peer, 1333 * ms).rejected);
    table.release(table.admit(peer, 1334 * ms).admitted, .both);
    try std.testing.expectEqual(Warning.ip_rate, table.admit(peer, 1666 * ms).rejected);
    table.release(table.admit(peer, 1667 * ms).admitted, .both);
    const end = std.math.maxInt(u64);
    for (0..2) |_| table.release(table.admit(peer, end).admitted, .both);
    try std.testing.expectEqual(Warning.ip_rate, table.admit(peer, end).rejected);
}

test "one-token burst at maximum rate refills in a microsecond across millisecond boundaries" {
    var buckets: [1]Bucket = .{.{}};
    const table = testTable(&buckets, .{ .rate_per_second = 1_000_000, .burst = 1 });
    const peer = try Address.parseLiteral("127.0.0.1:42");
    const start = std.time.ns_per_ms - 500;
    const next = start + std.time.ns_per_us;
    try std.testing.expect(table.admit(peer, start) == .admitted);
    try std.testing.expectEqual(Warning.ip_rate, table.admit(peer, std.time.ns_per_ms).rejected);
    try std.testing.expectEqual(Warning.ip_rate, table.admit(peer, next - 1).rejected);
    try std.testing.expect(table.admit(peer, next) == .admitted);
    // A worker that sampled the clock earlier must not rewind the refill.
    try std.testing.expectEqual(Warning.ip_rate, table.admit(peer, start).rejected);
    try std.testing.expectEqual(Warning.ip_rate, table.admit(peer, next + std.time.ns_per_us - 1).rejected);
    try std.testing.expect(table.admit(peer, next + std.time.ns_per_us) == .admitted);
}

test "non-integral refill intervals carry the remainder through successful admissions" {
    var buckets: [1]Bucket = .{.{}};
    const table = testTable(&buckets, .{ .rate_per_second = 3, .burst = 2 });
    const peer = try Address.parseLiteral("[::1]:42");
    for (0..2) |_| try std.testing.expect(table.admit(peer, 0) == .admitted);
    for ([_]u64{ 333_333_334, 666_666_667, 1_000_000_000 }) |due| {
        try std.testing.expectEqual(Warning.ip_rate, table.admit(peer, due - 1).rejected);
        try std.testing.expect(table.admit(peer, due) == .admitted);
    }
}

test "maximum burst fits and a saturated refill clears the full debt" {
    var buckets: [1]Bucket = .{.{}};
    const table = testTable(&buckets, .{ .rate_per_second = 1_000_000, .burst = 1_000_000 });
    const peer = try Address.parseLiteral("127.0.0.1:42");
    const index = table.admit(peer, 0).admitted;
    // Seed all but the last charge without a million admissions.
    const entry = &buckets[0].entries[index];
    entry.debt = 999_999 * std.time.ns_per_s;
    try std.testing.expect(table.admit(peer, 0) == .admitted);
    try std.testing.expectEqual(@as(u64, 1_000_000 * std.time.ns_per_s), entry.debt);
    try std.testing.expectEqual(Warning.ip_rate, table.admit(peer, 0).rejected);
    // At this interval a wrapping multiplication by 1_000_000 gives zero.
    try std.testing.expect(table.admit(peer, 1 << 58) == .admitted);
    try std.testing.expectEqual(@as(u64, std.time.ns_per_s), entry.debt);
}

test "a full bucket protects outstanding counts and unrefilled rate history" {
    const ms = std.time.ns_per_ms;
    var buckets: [1]Bucket = .{.{}};
    const table = testTable(&buckets, .{ .max_handshakes = 1, .rate_per_second = 1 });
    var peer = try Address.parseLiteral("192.0.2.1:80");
    const pinned = table.admit(peer, 0).admitted;
    for (2..ways + 1) |i| {
        peer.ip4.bytes[3] = @intCast(i);
        table.release(table.admit(peer, 0).admitted, .staging);
    }
    peer.ip4.bytes[3] = 100;
    try std.testing.expectEqual(Warning.ip_table_full, table.admit(peer, 999 * ms).rejected);
    peer.ip4.bytes[3] = 2;
    try std.testing.expectEqual(Warning.ip_rate, table.admit(peer, 999 * ms).rejected);
    peer.ip4.bytes[3] = 100;
    const reused = table.admit(peer, 1000 * ms).admitted;
    try std.testing.expect(reused != pinned);
    table.release(reused, .staging);
    peer.ip4.bytes[3] = 1;
    try std.testing.expectEqual(Warning.ip_handshakes, table.admit(peer, 1000 * ms).rejected);
    table.release(pinned, .both);
}

test "rate alone cannot retain a connection reference or release a recycled entry" {
    var buckets: [1]Bucket = .{.{}};
    const table = testTable(&buckets, .{ .rate_per_second = 1_000_000, .burst = 1 });
    const first = table.admit(try Address.parseLiteral("[::1]:42"), 0).admitted;
    const peer = try Address.parseLiteral("127.0.0.1:1");
    const second = table.admit(peer, std.time.ns_per_us).admitted;
    try std.testing.expectEqual(first, second);
    table.release(first, .both);
    try std.testing.expectEqual(Warning.ip_rate, table.admit(peer, std.time.ns_per_us).rejected);
    table.release(second, .both);
}

test "concurrent owners spend one burst even when every connection immediately closes" {
    const Job = struct {
        fn run(table: *const Table, peer: Address, accepted: *u32) void {
            for (0..256) |_| switch (table.admit(peer, 123)) {
                .admitted => |index| {
                    accepted.* += 1;
                    table.release(index, .staging);
                    table.release(index, .connection);
                },
                .rejected => |reason| std.debug.assert(reason == .ip_rate),
            };
        }
    };
    var buckets: [1]Bucket = .{.{}};
    const table = testTable(&buckets, .{ .rate_per_second = 512, .max_connections = 4, .max_handshakes = 4 });
    const peer = try Address.parseLiteral("[::1]:42");
    var accepted: [4]u32 = @splat(0);
    var threads: [4]std.Thread = undefined;
    {
        var spawned: usize = 0;
        defer for (threads[0..spawned]) |thread| thread.join();
        for (&threads, &accepted) |*thread, *count| {
            thread.* = try std.Thread.spawn(.{}, Job.run, .{ &table, peer, count });
            spawned += 1;
        }
    }
    var total: u32 = 0;
    for (accepted) |count| total += count;
    try std.testing.expectEqual(@as(u32, 512), total);
    try std.testing.expectEqual(@as(u32, 0), buckets[0].entries[0].connections);
    try std.testing.expectEqual(@as(u32, 0), buckets[0].entries[0].handshakes);
}
