//! Owner-local admission pressure. No polling, queues or timer entries.
const std = @import("std");

const Marks = struct {
    high: u32,
    low: u32,

    fn init(capacity: u32) Marks {
        // Leave at least one place when possible. A one-place pool must
        // still admit its first client and recover as soon as it drains.
        const high = @max(1, capacity * 7 / 8);
        return .{ .high = high, .low = @min(high - 1, capacity * 3 / 4) };
    }
};

pub const Adaptive = struct {
    connections: Marks,
    handshakes: Marks,
    interval_ms: u32,
    staged: u32 = 0,
    // null = normal. Under pressure an elapsed deadline allows one new
    // admission, without banking any unused intervals.
    next_ms: ?u64 = null,

    pub fn init(connections: u32, handshakes: u32) Adaptive {
        const h = Marks.init(handshakes);
        // Pace the staging headroom over one second, rounded up to whole ms.
        const headroom = @max(1, handshakes - h.high);
        return .{
            .connections = Marks.init(connections),
            .handshakes = h,
            .interval_ms = (1000 + headroom - 1) / headroom,
        };
    }

    pub fn limited(self: *const Adaptive, now: u64) bool {
        return now < (self.next_ms orelse return false);
    }

    // Only successful slot + stage acquisition moves the deadline. Counts
    // are post-transition, so a burst in one accept batch sees each change.
    pub fn acquired(self: *Adaptive, active: u64, now: u64) void {
        self.staged += 1;
        if (self.next_ms != null or active >= self.connections.high or self.staged >= self.handshakes.high)
            self.next_ms = now +| self.interval_ms;
    }

    pub fn released(self: *Adaptive, active: u64, staging: bool) void {
        if (staging) self.staged -= 1;
        if (active <= self.connections.low and self.staged <= self.handshakes.low)
            self.next_ms = null;
    }
};

test "default capacity paces at 125 ms and needs both low marks for recovery" {
    var gate = Adaptive.init(1024, 64);
    // Leave 720 live relays, then add a burst of 56 silent handshakes.
    for (1..721) |active| {
        gate.acquired(active, 0);
        gate.released(active, true);
    }
    for (721..777) |active| {
        try std.testing.expect(!gate.limited(0));
        gate.acquired(active, 0);
    }
    try std.testing.expect(gate.limited(124));
    try std.testing.expect(!gate.limited(125));
    for (0..8) |_| gate.released(776, true);
    try std.testing.expect(gate.next_ms != null);
    for (0..8) |i| gate.released(775 - i, false);
    try std.testing.expect(gate.next_ms == null);
}

test "staging pressure paces successful admissions until both pools recover" {
    var gate = Adaptive.init(32, 16);
    for (1..15) |active| {
        try std.testing.expect(!gate.limited(100));
        gate.acquired(active, 100);
    }
    try std.testing.expect(gate.limited(100));
    gate.released(14, true);
    try std.testing.expect(gate.limited(599));
    try std.testing.expect(!gate.limited(600));
    // A long wait and denied attempts cannot accumulate a burst.
    try std.testing.expect(!gate.limited(5000));
    gate.acquired(15, 5000);
    try std.testing.expect(gate.limited(5000));
    gate.released(15, true);
    try std.testing.expect(gate.limited(5001));
    gate.released(15, true);
    try std.testing.expect(!gate.limited(5001));
    try std.testing.expect(gate.next_ms == null);
}

test "connection pressure persists through prefix release and the hysteresis band" {
    var gate = Adaptive.init(16, 8);
    for (1..15) |active| {
        gate.acquired(active, 0);
        gate.released(active, true);
    }
    try std.testing.expectEqual(@as(u32, 0), gate.staged);
    try std.testing.expect(gate.limited(999));
    gate.released(13, false);
    try std.testing.expect(gate.limited(999));
    gate.released(12, false);
    try std.testing.expect(!gate.limited(999));
    gate.acquired(13, 999);
    try std.testing.expect(!gate.limited(999));
}

test "unequal worker shares, one-slot pools and saturation arithmetic" {
    var small = Adaptive.init(1, 1);
    var other = Adaptive.init(9, 9);
    small.acquired(1, 1);
    try std.testing.expect(small.limited(1));
    try std.testing.expect(!other.limited(1));
    small.released(0, true);
    try std.testing.expect(!small.limited(1));
    for (1..8) |active| other.acquired(active, std.math.maxInt(u64) - 10);
    try std.testing.expect(other.limited(std.math.maxInt(u64) - 1));
    other.released(6, true);
    try std.testing.expect(!other.limited(1));
    for (1..65537) |n| {
        const capacity: u32 = @intCast(n);
        const gate = Adaptive.init(capacity, capacity);
        try std.testing.expect(gate.connections.low < gate.connections.high);
        try std.testing.expect(gate.connections.high <= capacity);
        try std.testing.expect(gate.interval_ms >= 1 and gate.interval_ms <= 1000);
    }
}
