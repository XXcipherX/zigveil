//! Startup-only endpoint parsing and hostname resolution. Relay uses numeric IPs.
const std = @import("std");
const Address = std.Io.net.IpAddress;
const HostName = std.Io.net.HostName;
const startup_dns = @import("startup_dns.zig");

pub const Endpoint = union(enum) {
    address: Address,
    host: struct { name: HostName, port: u16 },

    pub fn parse(text: []const u8) !Endpoint {
        if (Address.parseLiteral(text)) |addr| {
            if (addr.getPort() == 0) return error.InvalidBackendAddress;
            return .{ .address = addr };
        } else |_| {}

        const colon = std.mem.findScalar(u8, text, ':') orelse return error.InvalidBackendAddress;
        const host = text[0..colon];
        const port_text = text[colon + 1 ..];
        if (host.len == 0 or port_text.len == 0) return error.InvalidBackendAddress;
        for (port_text) |c| if (!std.ascii.isDigit(c)) return error.InvalidBackendAddress;
        const port = std.fmt.parseInt(u16, port_text, 10) catch return error.InvalidBackendAddress;
        if (port == 0) return error.InvalidBackendAddress;
        // Do not turn malformed numeric addresses into DNS search queries.
        if (std.mem.findNone(u8, host, "0123456789.") == null) return error.InvalidBackendAddress;
        const length = host.len - @intFromBool(host[host.len - 1] == '.');
        if (length > 253) return error.InvalidBackendAddress;
        const name = HostName.init(host) catch return error.InvalidBackendAddress;
        return .{ .host = .{ .name = name, .port = port } };
    }

    pub fn resolve(self: Endpoint, resolver: anytype) !Address {
        return switch (self) {
            .address => |addr| addr,
            .host => |host| try resolver.resolve(host.name, host.port),
        };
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
