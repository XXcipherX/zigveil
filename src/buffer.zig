const std = @import("std");

/// Fixed ring. Short sends advance the head; no compaction or growing queues.
pub const Buffer = struct {
    data: []u8,
    head: usize = 0,
    len: usize = 0,

    pub fn readable(self: *const Buffer) []const u8 {
        return self.data[self.head..][0..@min(self.len, self.data.len - self.head)];
    }

    // Every offset is at most one capacity. Subtract the remaining span
    // first so wrapping needs no division or overflowing head + offset.
    fn advance(self: *const Buffer, offset: usize) usize {
        const span = self.data.len - self.head;
        return if (offset >= span) offset - span else self.head + offset;
    }

    pub fn writeIndex(self: *const Buffer) usize {
        return self.advance(self.len);
    }

    pub fn writable(self: *Buffer) []u8 {
        const tail = self.writeIndex();
        return self.data[tail..][0..@min(self.data.len - self.len, self.data.len - tail)];
    }

    pub fn produced(self: *Buffer, count: usize) void {
        std.debug.assert(count <= self.data.len - self.len);
        self.len += count;
    }

    pub fn consumed(self: *Buffer, count: usize) void {
        std.debug.assert(count <= self.len);
        self.len -= count;
        // An empty queue has no borrowed data. Reuse its full contiguous span
        // rather than splitting the next read at the previous short-send head.
        self.head = if (self.len == 0) 0 else self.advance(count);
    }
};

test "single wrap matches modulo for all small ring states and partial consumes" {
    var bytes: [17]u8 = undefined;
    for (1..bytes.len + 1) |capacity| {
        for (0..capacity) |head| {
            for (0..capacity + 1) |len| {
                var ring: Buffer = .{ .data = bytes[0..capacity], .head = head, .len = len };
                const tail = (head + len) % capacity;
                try std.testing.expectEqual(tail, ring.writeIndex());
                try std.testing.expectEqual(@min(capacity - len, capacity - tail), ring.writable().len);
                for (0..len + 1) |count| {
                    var copy = ring;
                    copy.consumed(count);
                    const expected = if (count == len) 0 else (head + count) % capacity;
                    try std.testing.expectEqual(expected, copy.head);
                    try std.testing.expectEqual(len - count, copy.len);
                }
            }
        }
    }
}

test "partial consumption, wrap and bounded backpressure" {
    var bytes: [8]u8 = undefined;
    var queue: Buffer = .{ .data = &bytes };
    @memcpy(queue.writable()[0..6], "abcdef");
    queue.produced(6);
    queue.consumed(5);
    @memcpy(queue.writable(), "gh");
    queue.produced(2);
    @memcpy(queue.writable()[0..5], "ijklm");
    queue.produced(5);
    try std.testing.expectEqual(@as(usize, 0), queue.writable().len);
    try std.testing.expectEqualStrings("fgh", queue.readable());
    queue.consumed(3);
    try std.testing.expectEqualStrings("ijklm", queue.readable());
}

test "a drained short or wrapped queue restores a full writable span" {
    var bytes: [7]u8 = undefined;
    var queue: Buffer = .{ .data = &bytes };
    @memcpy(queue.writable()[0..3], "abc");
    queue.produced(3);
    queue.consumed(3);
    try std.testing.expectEqual(@as(usize, 7), queue.writable().len);
    @memcpy(queue.writable()[0..6], "defghi");
    queue.produced(6);
    queue.consumed(5);
    @memcpy(queue.writable(), "j");
    queue.produced(1);
    @memcpy(queue.writable()[0..3], "klm");
    queue.produced(3);
    try std.testing.expectEqualStrings("ij", queue.readable());
    queue.consumed(2);
    try std.testing.expectEqualStrings("klm", queue.readable());
    queue.consumed(3);
    try std.testing.expectEqual(@as(usize, 0), queue.head);
    try std.testing.expectEqual(@as(usize, 7), queue.writable().len);
}
