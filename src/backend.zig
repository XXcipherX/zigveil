//! Startup-only endpoint parsing and hostname resolution. Relay uses numeric IPs.
const std = @import("std");
const Address = std.Io.net.IpAddress;
const HostName = std.Io.net.HostName;
const startup_dns = @import("startup_dns.zig");

// Keys borrow the parsed configuration. A trailing dot changes search rules.
pub const LookupCache = std.HashMapUnmanaged(HostName, Address, struct {
    pub fn hash(_: @This(), name: HostName) u64 {
        var buffer: [HostName.max_len]u8 = undefined;
        return std.hash_map.hashString(std.ascii.lowerString(&buffer, name.bytes));
    }

    pub fn eql(_: @This(), a: HostName, b: HostName) bool {
        return a.eql(b);
    }
}, std.hash_map.default_max_load_percentage);

pub const Endpoint = union(enum) {
    address: Address,
    host: struct { name: HostName, port: u16 },

    pub fn parse(text: []const u8) !Endpoint {
        // parseLiteral accepts signs and digit separators via std.fmt.parseInt.
        // Validate the same decimal suffix before selecting any address form.
        const host, const port_text = std.mem.cutScalarLast(u8, text, ':') orelse return error.InvalidBackendAddress;
        if (host.len == 0 or port_text.len == 0) return error.InvalidBackendAddress;
        for (port_text) |c| if (!std.ascii.isDigit(c)) return error.InvalidBackendAddress;
        if (Address.parseLiteral(text)) |addr| {
            if (addr.getPort() == 0) return error.InvalidBackendAddress;
            return .{ .address = addr };
        } else |_| {}

        const port = std.fmt.parseInt(u16, port_text, 10) catch return error.InvalidBackendAddress;
        if (port == 0) return error.InvalidBackendAddress;
        // Do not turn malformed numeric addresses into DNS search queries.
        if (std.mem.findNone(u8, host, "0123456789.") == null) return error.InvalidBackendAddress;
        const length = host.len - @intFromBool(host[host.len - 1] == '.');
        if (length > 253) return error.InvalidBackendAddress;
        const name = HostName.init(host) catch return error.InvalidBackendAddress;
        return .{ .host = .{ .name = name, .port = port } };
    }

    pub fn resolve(self: Endpoint, allocator: std.mem.Allocator, cache: *LookupCache, resolver: anytype) !Address {
        const host = switch (self) {
            .address => |addr| return addr,
            .host => |host| host,
        };
        const entry = try cache.getOrPut(allocator, host.name);
        if (!entry.found_existing) entry.value_ptr.* = try resolver.resolve(host.name, host.port);
        var address = entry.value_ptr.*;
        address.setPort(host.port);
        return address;
    }
};

pub const Resolver = struct {
    threaded: ?std.Io.Threaded = null,

    pub fn deinit(self: *Resolver) void {
        if (self.threaded) |*threaded| threaded.deinit();
        self.threaded = null;
    }

    pub fn resolve(self: *Resolver, host: HostName, port: u16) !Address {
        // Linux timed datagram batches use poll directly on this thread.
        if (self.threaded == null) self.threaded = std.Io.Threaded.init(std.heap.page_allocator, .{
            .async_limit = .nothing,
            .concurrent_limit = .nothing,
        });
        const io = self.threaded.?.io();
        var name_buffer: [HostName.max_len]u8 = undefined;
        for (host.bytes, name_buffer[0..host.bytes.len]) |c, *dest| dest.* = std.ascii.toLower(c);
        const name: HostName = .{ .bytes = name_buffer[0..host.bytes.len] };
        return startup_dns.lookup(name, io, port);
    }
};

test "IPv4 IPv6 and hostname ports accept only decimal digits in range" {
    for ([_][]const u8{ "127.0.0.1", "[::1]", "backend.test" }) |host| {
        var storage: [128]u8 = undefined;
        for ([_][]const u8{ "", "+80", "8_0", "-1", " 80", "80 ", "0", "000", "65536" }) |port| {
            const text = try std.mem.print(&storage, "{s}:{s}", .{ host, port });
            try std.testing.expectError(error.InvalidBackendAddress, Endpoint.parse(text));
        }
        for ([_][]const u8{ "00080", "65535" }, [_]u16{ 80, 65535 }) |port, expected| {
            const text = try std.mem.print(&storage, "{s}:{s}", .{ host, port });
            const actual = switch (try Endpoint.parse(text)) {
                .address => |addr| addr.getPort(),
                .host => |value| value.port,
            };
            try std.testing.expectEqual(expected, actual);
        }
    }
}

test "backend literals and hostnames require a port and reject URLs" {
    const ip4 = try Endpoint.parse("203.0.113.10:443");
    try std.testing.expectEqual(@as(u16, 443), ip4.address.getPort());
    const ip6 = try Endpoint.parse("[2001:db8::10]:9443");
    try std.testing.expectEqual(@as(u16, 9443), ip6.address.getPort());
    for ([_][]const u8{ "example.com:443", "Example.COM:9443", "localhost:443", "example.com.:443", "xn--e1afmkfd.example:65535" }) |text| {
        const endpoint = try Endpoint.parse(text);
        try std.testing.expect(endpoint.host.port != 0);
    }
    for ([_][]const u8{ "", "example.com", "example.com:", "example.com:0", "example.com:65536", "example.com:+443", "example.com:443/", "https://example.com:443", "tcp://example.com:443", "user@example.com:443", "bad_name.example:443", " example.com:443", ".example.com:443", "example..com:443", "пример.example:443", "127.0.0.999:443", "127.0.0.1:0", "[::1]:0", "::1:443", "[example.com]:443" }) |text| {
        try std.testing.expectError(error.InvalidBackendAddress, Endpoint.parse(text));
    }
    var long_label_endpoint: [76]u8 = @splat('a');
    @memcpy(long_label_endpoint[64..], ".example:443");
    try std.testing.expectError(error.InvalidBackendAddress, Endpoint.parse(&long_label_endpoint));
    var long_endpoint: [259]u8 = @splat('a');
    for (0..127) |i| long_endpoint[i * 2 + 1] = '.';
    @memcpy(long_endpoint[255..], ":443");
    try std.testing.expectError(error.InvalidBackendAddress, Endpoint.parse(&long_endpoint));
}
