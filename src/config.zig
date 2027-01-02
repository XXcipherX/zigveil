const std = @import("std");
const Name = @import("name.zig").Name;
const backend_mod = @import("backend.zig");
const logging = @import("log.zig");
pub const Address = std.Io.net.IpAddress;
pub const hello_bytes = @import("client_hello.zig").max_wire_bytes;

const JsonError = std.json.ParseError(std.json.Scanner);

// Config uses a complete input slice. Keep std.json's string decoding, array
// ownership and tokenization, but reject scalar coercions before they occur.
fn parseField(comptime T: type, allocator: std.mem.Allocator, source: *std.json.Scanner, options: std.json.ParseOptions) JsonError!T {
    if (@typeInfo(T) == .int) {
        const digits = switch (try source.next()) {
            .number => |bytes| bytes,
            else => return error.UnexpectedToken,
        };
        if (!std.json.isNumberFormattedLikeAnInteger(digits)) return error.InvalidNumber;
        return std.fmt.parseInt(T, digits, 10);
    }
    if (T == []const u8 or T == ?[]const u8 or @typeInfo(T) == .@"enum") {
        const tag = try source.peekNextTokenType();
        if (tag != .string and !(T == ?[]const u8 and tag == .null)) return error.UnexpectedToken;
        if (@typeInfo(T) == .@"enum") {
            const name = try std.json.innerParse([]const u8, allocator, source, options);
            return std.meta.stringToEnum(T, name) orelse error.InvalidEnumTag;
        }
    }
    return std.json.innerParse(T, allocator, source, options);
}

// All objects share the same strict field and default rules. Derive
// them from their declarations so no second list of settings can drift.
fn ConfigObject(comptime T: type) type {
    return struct {
        pub fn parse(allocator: std.mem.Allocator, source: *std.json.Scanner, options: std.json.ParseOptions) JsonError!T {
            if (.object_begin != try source.next()) return error.UnexpectedToken;
            const info = @typeInfo(T).@"struct";
            var result: T = undefined;
            var seen: [info.field_names.len]bool = @splat(false);
            while (true) {
                const token = try source.nextAllocMax(allocator, .alloc_if_needed, options.max_value_len.?);
                const key = switch (token) {
                    inline .string, .allocated_string => |bytes| bytes,
                    .object_end => break,
                    else => return error.UnexpectedToken,
                };
                inline for (info.field_names, info.field_types, 0..) |name, Field, i| {
                    if (std.mem.eql(u8, key, name)) {
                        if (seen[i]) return error.DuplicateField;
                        if (token == .allocated_string) allocator.free(token.allocated_string);
                        seen[i] = true;
                        @field(result, name) = try parseField(Field, allocator, source, options);
                        break;
                    }
                } else return error.UnknownField;
            }
            inline for (info.field_names, info.field_types, info.field_attrs, 0..) |name, Field, attrs, i| {
                if (!seen[i]) @field(result, name) = attrs.defaultValue(Field) orelse return error.MissingField;
            }
            return result;
        }
    };
}

const RawRoute = struct {
    sni: []const u8,
    backend: []const u8,
    proxy_protocol: u8 = 0,

    pub const jsonParse = ConfigObject(@This()).parse;
};

pub const TcpKeepalive = struct {
    idle_seconds: u32,
    interval_seconds: u32,
    probes: u32,

    pub const jsonParse = ConfigObject(@This()).parse;
};

pub const PerIp = struct {
    max_handshakes: u32 = 0,
    max_connections: u32 = 0,
    rate_per_second: u32 = 0,
    burst: u32 = 0,

    pub const jsonParse = ConfigObject(@This()).parse;

    pub fn enabled(self: PerIp) bool {
        return self.max_handshakes != 0 or self.max_connections != 0 or self.rate_per_second != 0;
    }

    pub fn capacity(self: PerIp) u32 {
        return if (self.burst == 0) self.rate_per_second else self.burst;
    }
};

pub const Raw = struct {
    listen: []const u8,
    routes: []const RawRoute,
    workers: u8 = 1,
    fallback: ?[]const u8 = null,
    fallback_proxy_protocol: u8 = 0,
    max_connections: u32 = 1024,
    max_handshakes: u32 = 64,
    per_ip: PerIp = .{},
    adaptive_admission: bool = false,
    relay_buffer_bytes: u32 = 65536,
    hello_timeout_ms: u32 = 5000,
    connect_timeout_ms: u32 = 5000,
    idle_timeout_ms: u32 = 300000,
    tcp_keepalive: ?TcpKeepalive = null,
    tcp_user_timeout_ms: u32 = 0,
    stats_interval_ms: u32 = 30000,
    log_level: logging.Level = .info,
    log_format: logging.Format = .text,
    reuse_port: bool = false,

    pub const jsonParse = ConfigObject(@This()).parse;
};

pub const Route = struct { name: Name, backend: Address, index: u16, proxy_v2: bool };
pub const Config = struct {
    pub const max_workers: u8 = 16;
    raw: std.json.Parsed(Raw),
    listen: Address,
    routes: []Route,
    fallback: ?Address,
    proxy_v2_routes: usize = 0,

    pub fn parse(allocator: std.mem.Allocator, bytes: []const u8) !Config {
        var resolver: backend_mod.Resolver = .{};
        defer resolver.deinit();
        return parseWithResolver(allocator, bytes, &resolver);
    }

    /// The resolver seam is startup-only; tests can provide deterministic DNS.
    pub fn parseWithResolver(allocator: std.mem.Allocator, bytes: []const u8, resolver: anytype) !Config {
        const parsed = try std.json.parseFromSlice(Raw, allocator, bytes, .{});
        errdefer parsed.deinit();
        const raw = parsed.value;
        if (raw.workers == 0 or raw.workers > max_workers) return error.WorkersMustBe1To16;
        if (raw.fallback_proxy_protocol != 0 and raw.fallback_proxy_protocol != 2) return error.FallbackProxyProtocolMustBeZeroOrTwo;
        if (raw.fallback_proxy_protocol != 0 and raw.fallback == null) return error.ProxyProtocolRequiresFallback;
        if (raw.max_connections == 0 or raw.max_connections > 65536) return error.MaxConnectionsOutOfRange;
        if (raw.max_handshakes == 0 or raw.max_handshakes > raw.max_connections) return error.MaxHandshakesOutOfRange;
        if (raw.max_connections < raw.workers or raw.max_handshakes < raw.workers) return error.WorkersExceedConnectionOrHandshakeCapacity;
        const ip = raw.per_ip;
        if (ip.max_connections > raw.max_connections) return error.PerIpConnectionsExceedCapacity;
        if (ip.max_handshakes > raw.max_handshakes) return error.PerIpHandshakesExceedCapacity;
        if (ip.rate_per_second > 1_000_000) return error.PerIpRateOutOfRange;
        if (ip.burst > 1_000_000 or ip.burst > 60 * ip.rate_per_second) return error.PerIpBurstOutOfRange;
        const n = raw.relay_buffer_bytes;
        if (n < 4096 or n > 65536 or n & (n - 1) != 0) return error.RelayBufferMustBePowerOfTwoBetween4And64KiB;
        if (raw.hello_timeout_ms < 250 or raw.hello_timeout_ms > 60000) return error.HelloTimeoutMustBe250To60000Ms;
        if (raw.connect_timeout_ms < 250 or raw.connect_timeout_ms > 60000) return error.ConnectTimeoutMustBe250To60000Ms;
        if (raw.idle_timeout_ms != 0 and raw.idle_timeout_ms < 250) return error.IdleTimeoutMustBeZeroOrAtLeast250Ms;
        if (raw.tcp_keepalive) |keepalive| {
            if (keepalive.idle_seconds == 0 or keepalive.idle_seconds > 32767 or keepalive.interval_seconds == 0 or keepalive.interval_seconds > 32767)
                return error.TcpKeepaliveSecondsMustBe1To32767;
            if (keepalive.probes == 0 or keepalive.probes > 127) return error.TcpKeepaliveProbesMustBe1To127;
        }
        if (raw.tcp_user_timeout_ms > 2147483647) return error.TcpUserTimeoutMustBeZeroTo2147483647Ms;
        if (raw.stats_interval_ms != 0 and raw.stats_interval_ms < 1000) return error.StatsIntervalMustBeZeroOrAtLeast1000Ms;
        if (raw.routes.len > 1024 or (raw.routes.len == 0 and raw.fallback == null)) return error.NeedOneTo1024RoutesOrFallback;
        const listen = switch (backend_mod.Endpoint.parse(raw.listen) catch return error.InvalidListenAddress) {
            .address => |addr| addr,
            .host => return error.InvalidListenAddress,
        };
        if (listen == .ip6) {
            // TCP listeners are V6ONLY and SockAddress has no interface scope.
            if (listen.ip6.isMultiCast()) return error.IPv6MulticastListener;
            if (listen.ip6.isLinkLocal()) return error.IPv6LinkLocalRequiresScope;
            if (std.Io.net.Ip4Address.fromIp6(listen.ip6) != null) return error.IPv4MappedListenerRequiresIPv4;
        }
        const fallback_endpoint = if (raw.fallback) |text| try backend_mod.Endpoint.parse(text) else null;
        if (fallback_endpoint) |endpoint| if (endpoint == .address) try validateTarget(listen, endpoint.address);
        const routes = try allocator.alloc(Route, raw.routes.len);
        errdefer allocator.free(routes);
        var config: Config = .{ .raw = parsed, .listen = listen, .routes = routes, .fallback = null };
        for (raw.routes, 0..) |route, i| {
            if (route.proxy_protocol != 0 and route.proxy_protocol != 2) return error.RouteProxyProtocolMustBeZeroOrTwo;
            const endpoint = try backend_mod.Endpoint.parse(route.backend);
            routes[i] = .{
                .name = Name.parse(route.sni) catch return error.InvalidRouteHostname,
                .backend = undefined,
                .index = @intCast(i),
                .proxy_v2 = route.proxy_protocol == 2,
            };
            if (routes[i].proxy_v2) config.proxy_v2_routes += 1;
            for (routes[0..i]) |previous| if (previous.name.eql(&routes[i].name)) return error.DuplicateRoute;
            if (endpoint == .address) try validateTarget(listen, endpoint.address);
        }
        if (config.bufferBytes() > 1024 * 1024 * 1024) return error.BufferReservationExceeds1GiB;
        // Validate every name/endpoint before doing any hostname lookup.
        var cache: backend_mod.LookupCache = .empty;
        defer cache.deinit(allocator);
        for (raw.routes, routes) |route, *dest| {
            const endpoint = try backend_mod.Endpoint.parse(route.backend);
            dest.backend = try endpoint.resolve(allocator, &cache, resolver);
            try validateTarget(listen, dest.backend);
        }
        config.fallback = if (fallback_endpoint) |endpoint| try endpoint.resolve(allocator, &cache, resolver) else null;
        if (config.fallback) |dest| try validateTarget(listen, dest);
        return config;
    }

    pub fn deinit(self: *Config, allocator: std.mem.Allocator) void {
        allocator.free(self.routes);
        self.raw.deinit();
    }

    pub fn destinationCount(self: *const Config) usize {
        return self.routes.len + @intFromBool(self.fallback != null);
    }

    pub fn lookupRoute(self: *const Config, name: ?*const Name) ?*const Route {
        if (name) |value| for (self.routes) |*route| {
            if (route.name.eql(value)) return route;
        };
        return null;
    }

    pub fn bufferBytes(self: *const Config) u64 {
        const raw = self.raw.value;
        return @as(u64, raw.max_connections) * 2 * raw.relay_buffer_bytes + @as(u64, raw.max_handshakes) * self.stageBytes();
    }

    // The destination is unknown on the first read. All slots share one stride.
    pub fn stageHeadroom(self: *const Config) usize {
        return if (self.proxy_v2_routes != 0 or self.raw.value.fallback_proxy_protocol == 2) @import("proxy_protocol.zig").max_header_bytes else 0;
    }

    pub fn stageBytes(self: *const Config) usize {
        return hello_bytes + self.stageHeadroom();
    }
};

fn validateTarget(listen: Address, addr: Address) !void {
    switch (effectiveBackend(addr)) {
        .ip4 => |a| if (std.mem.allEqual(u8, &a.bytes, 0) or a.bytes[0] >= 224) return error.BackendMustBeUnicast,
        .ip6 => |a| {
            if (std.mem.allEqual(u8, &a.bytes, 0) or a.isMultiCast()) return error.BackendMustBeUnicast;
            if (a.isLinkLocal()) return error.IPv6LinkLocalRequiresScope;
        },
    }
    if (backendTargetsListener(listen, addr)) return error.BackendEqualsListener;
}

// Mapped backend destinations use IPv4 routing; keep their configured form for I/O.
fn effectiveBackend(addr: Address) Address {
    return switch (addr) {
        .ip4 => addr,
        .ip6 => |a| Address.fromIp6(a),
    };
}

fn backendTargetsListener(listen: Address, backend: Address) bool {
    if (listen.getPort() != backend.getPort()) return false;
    if (std.meta.eql(listen, backend)) return true;
    const dest = effectiveBackend(backend);
    if (std.meta.eql(listen, dest)) return true;
    // Only syntactically certain local targets; no interface/routing discovery.
    // IPv6 listeners are V6ONLY, so IPv4/mapped destinations are independent.
    return switch (listen) {
        .ip4 => |bound| switch (dest) {
            .ip4 => |a| std.mem.allEqual(u8, &bound.bytes, 0) and a.bytes[0] == 127,
            .ip6 => false,
        },
        .ip6 => |bound| switch (dest) {
            .ip4 => false,
            .ip6 => |a| std.mem.allEqual(u8, &bound.bytes, 0) and std.mem.allEqual(u8, a.bytes[0..15], 0) and a.bytes[15] == 1,
        },
    };
}

test "exact canonical routes, missing and unknown names, fallback" {
    var config = try Config.parse(std.testing.allocator,
        \\{"listen":"127.0.0.1:8443","routes":[{"sni":"EXAMPLE.com","backend":"127.0.0.1:9443"}],"fallback":"[::1]:9444"}
    );
    defer config.deinit(std.testing.allocator);
    const known = try Name.parse("eXAMPLE.com");
    const unknown = try Name.parse("example.org");
    try std.testing.expectEqual(@as(u16, 9443), config.lookupRoute(&known).?.backend.getPort());
    try std.testing.expect(config.lookupRoute(&unknown) == null);
    try std.testing.expect(config.lookupRoute(null) == null);
    try std.testing.expect(config.fallback != null);
    try std.testing.expectEqual(@as(u64, 132 * 1024 * 1024), config.bufferBytes());
    try std.testing.expect(!config.routes[0].proxy_v2);
    try std.testing.expectEqual(@as(u8, 1), config.raw.value.workers);
    try std.testing.expect(!config.raw.value.per_ip.enabled());
    try std.testing.expect(!config.raw.value.adaptive_admission);
}

test "per-IP limits use process totals, zero disables, rate defaults to one second of burst" {
    var config = try Config.parse(std.testing.allocator,
        \\{"listen":"127.0.0.1:8443","routes":[],"fallback":"127.0.0.1:9443","workers":4,
        \\ "per_ip":{"max_connections":1024,"max_handshakes":64,"rate_per_second":1000000}}
    );
    defer config.deinit(std.testing.allocator);
    const ip = config.raw.value.per_ip;
    try std.testing.expect(ip.enabled());
    try std.testing.expectEqual(@as(u32, 1_000_000), ip.capacity());
}

test "configuration rejects JSON coercions and duplicate keys before DNS" {
    var resolver: TestResolver = .{ .target = try Address.parseLiteral("203.0.113.10:1") };
    for ([_][]const u8{
        "\"workers\":\"2\"",
        "\"hello_timeout_ms\":250.0",
        "\"max_connections\":1e3",
        "\"idle_timeout_ms\":-0",
        "\"fallback_proxy_protocol\":\"2\"",
        "\"log_level\":0",
        "\"log_level\":\"3\"",
        "\"log_format\":1",
        "\"log_format\":\"0\"",
        "\"reuse_port\":\"false\"",
        "\"adaptive_admission\":1",
        "\"adaptive_admission\":\"true\"",
        "\"adaptive_admission\":null",
        "\"per_ip\":null",
        "\"per_ip\":{\"max_connections\":1025}",
        "\"per_ip\":{\"max_handshakes\":65}",
        "\"per_ip\":{\"rate_per_second\":1000001}",
        "\"per_ip\":{\"burst\":1}",
        "\"per_ip\":{\"rate_per_second\":1,\"burst\":61}",
        "\"per_ip\":{\"rate_per_second\":1000000,\"burst\":1000001}",
        "\"per_ip\":{\"max_connections\":1.0}",
        "\"per_ip\":{\"rate_per_second\":\"4\"}",
        "\"per_ip\":{\"max_handshakes\":-1}",
        "\"per_ip\":{\"typo\":1}",
        "\"per_ip\":{\"burst\":0,\"burst\":0}",
        "\"workers\":1,\"\\u0077orkers\":2",
        "\"tcp_keepalive\":{\"idle_seconds\":10,\"interval_seconds\":\"1\",\"probes\":2}",
        "\"tcp_keepalive\":{\"idle_seconds\":10,\"interval_seconds\":1,\"probes\":2e0}",
    }) |setting| {
        var storage: [512]u8 = undefined;
        const input = try std.mem.print(&storage, "{{\"listen\":\"127.0.0.1:8443\",\"routes\":[],\"fallback\":\"backend.test:9443\",{s}}}", .{setting});
        if (Config.parseWithResolver(std.testing.allocator, input, &resolver)) |value| {
            var unexpected = value;
            unexpected.deinit(std.testing.allocator);
            return error.ExpectedConfigRejection;
        } else |_| {}
    }
    try std.testing.expectEqual(@as(usize, 0), resolver.calls);
    for ([_][]const u8{
        \\{"listen":[49,50,55,46,48,46,48,46,49,58,56,48],"routes":[],"fallback":"127.0.0.1:81"}
        ,
        \\{"listen":"127.0.0.1:81","routes":[],"fallback":[49,50,55,46,48,46,48,46,49,58,56,48]}
        ,
        \\{"listen":"127.0.0.1:81","routes":[{"sni":[97,46,110,101,116],"backend":"127.0.0.1:80"}]}
        ,
        \\{"listen":"127.0.0.1:81","routes":[{"sni":"a.net","backend":[49,50,55,46,48,46,48,46,49,58,56,48]}]}
        ,
    }) |input| try std.testing.expectError(error.UnexpectedToken, Config.parse(std.testing.allocator, input));

    var valid = try Config.parse(std.testing.allocator,
        \\{"listen":"127.0.0.1:81","routes":[{"sni":"a.\u006eet","backend":"127.0.0.1:80"}],"fallback":null,"\u0077orkers":2,"log_level":"i\u006efo"}
    );
    defer valid.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 2), valid.raw.value.workers);
    try std.testing.expectEqual(logging.Level.info, valid.raw.value.log_level);
}

test "workers validate before DNS and do not multiply reservations" {
    var resolver: TestResolver = .{ .target = try Address.parseLiteral("203.0.113.10:1") };
    for ([_][]const u8{
        "\"workers\":0",
        "\"workers\":17",
        "\"workers\":2,\"max_connections\":1,\"max_handshakes\":1",
        "\"workers\":4,\"max_handshakes\":3",
    }) |settings| {
        var storage: [512]u8 = undefined;
        const input = try std.mem.print(&storage, "{{\"listen\":\"127.0.0.1:8443\",\"routes\":[],\"fallback\":\"backend.test:9443\",{s}}}", .{settings});
        if (Config.parseWithResolver(std.testing.allocator, input, &resolver)) |value| {
            var unexpected = value;
            unexpected.deinit(std.testing.allocator);
            return error.ExpectedWorkerRejection;
        } else |_| {}
    }
    try std.testing.expectEqual(@as(usize, 0), resolver.calls);
    var config = try Config.parse(std.testing.allocator,
        \\{"listen":"127.0.0.1:8443","routes":[],"fallback":"127.0.0.1:9443","workers":16}
    );
    defer config.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u64, 132 * 1024 * 1024), config.bufferBytes());
}

test "reject unknown keys, duplicate routes, invalid endpoints and resource limits" {
    const inputs = [_][]const u8{
        \\{"listen":"0.0.0.0:443","routes":[],"fallback":"https://example.com:443"}
        ,
        \\{"listen":"0.0.0.0:443","routes":[],"fallback":"127.0.0.1:443","max_connections":0}
        ,
        \\{"listen":"0.0.0.0:443","routes":[],"fallback":"127.0.0.1:443","relay_buffer_bytes":6000}
        ,
        \\{"listen":"0.0.0.0:443","routes":[],"fallback":"127.0.0.1:443","typo":1}
        ,
        \\{"listen":"0.0.0.0:443","routes":[{"sni":"a.net","backend":"127.0.0.1:9443"},{"sni":"A.NET","backend":"127.0.0.2:9443"}]}
        ,
    };
    for (inputs) |input| {
        if (Config.parse(std.testing.allocator, input)) |value| {
            var unexpected = value;
            unexpected.deinit(std.testing.allocator);
            return error.ExpectedConfigRejection;
        } else |_| {}
    }
}

test "route PROXY v2 is independent of fallback and shares bounded stage headroom" {
    var config = try Config.parse(std.testing.allocator,
        \\{"listen":"0.0.0.0:443","routes":[
        \\  {"sni":"a.test","backend":"127.0.0.1:9443","proxy_protocol":2},
        \\  {"sni":"b.test","backend":"127.0.0.1:9443","proxy_protocol":0},
        \\  {"sni":"c.test","backend":"127.0.0.1:9443","proxy_protocol":2}
        \\]}
    );
    defer config.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), config.proxy_v2_routes);
    try std.testing.expect(config.routes[0].proxy_v2 and !config.routes[1].proxy_v2 and config.routes[2].proxy_v2);
    try std.testing.expectEqual(@as(usize, hello_bytes + 52), config.stageBytes());
    try std.testing.expectEqual(@as(u64, 132 * 1024 * 1024 + 64 * 52), config.bufferBytes());
}

test "fallback PROXY v2 requires fallback and reserves only bounded staging headroom" {
    var config = try Config.parse(std.testing.allocator,
        \\{"listen":"0.0.0.0:443","routes":[],"fallback":"127.0.0.1:9444","fallback_proxy_protocol":2}
    );
    defer config.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, hello_bytes + 52), config.stageBytes());
    try std.testing.expectEqual(@as(u64, 132 * 1024 * 1024 + 64 * 52), config.bufferBytes());
    config.raw.value.fallback_proxy_protocol = 0;
    try std.testing.expectEqual(@as(usize, hello_bytes), config.stageBytes());
    try std.testing.expectEqual(@as(u64, 132 * 1024 * 1024), config.bufferBytes());
    const invalid = [_][]const u8{
        \\{"listen":"0.0.0.0:443","routes":[{"sni":"example.com","backend":"127.0.0.1:9443"}],"fallback_proxy_protocol":2}
        ,
        \\{"listen":"0.0.0.0:443","routes":[],"fallback":"127.0.0.1:9444","fallback_proxy_protocol":1}
        ,
        \\{"listen":"0.0.0.0:443","routes":[],"fallback":"127.0.0.1:9444","fallback_proxy_protocol":3}
        ,
        \\{"listen":"0.0.0.0:443","routes":[],"fallback":"127.0.0.1:9444","fallback_proxy_protocol":true}
        ,
        \\{"listen":"0.0.0.0:443","routes":[],"fallback":"127.0.0.1:443","fallback_proxy_protocol":2}
        ,
        \\{"listen":"0.0.0.0:443","routes":[],"fallback":"[::ffff:127.0.0.1]:443","fallback_proxy_protocol":2}
        ,
    };
    for (invalid) |json| {
        if (Config.parse(std.testing.allocator, json)) |value| {
            var unexpected = value;
            unexpected.deinit(std.testing.allocator);
            return error.ExpectedConfigRejection;
        } else |_| {}
    }
}

fn checkEndpointConfig(listen: []const u8, backend: []const u8, fallback: bool, rejection: ?anyerror) !void {
    var storage: [512]u8 = undefined;
    const json = if (fallback)
        try std.mem.print(&storage, "{{\"listen\":\"{s}\",\"routes\":[],\"fallback\":\"{s}\"}}", .{ listen, backend })
    else
        try std.mem.print(&storage, "{{\"listen\":\"{s}\",\"routes\":[{{\"sni\":\"example.com\",\"backend\":\"{s}\"}}]}}", .{ listen, backend });
    if (Config.parse(std.testing.allocator, json)) |value| {
        var config = value;
        defer config.deinit(std.testing.allocator);
        try std.testing.expect(rejection == null);
    } else |err| {
        try std.testing.expectEqual(rejection orelse return err, err);
    }
}

test "listener routes and fallback share strict decimal port syntax" {
    for ([_][]const u8{ "127.0.0.1:+443", "127.0.0.1:4_43", "[::1]:+443", "[::1]:4_43" }) |invalid| {
        try checkEndpointConfig(invalid, "127.0.0.1:9443", false, error.InvalidListenAddress);
        for ([_]bool{ false, true }) |fallback| {
            try checkEndpointConfig("127.0.0.1:9443", invalid, fallback, error.InvalidBackendAddress);
        }
    }
    try checkEndpointConfig("localhost:443", "127.0.0.1:9443", true, error.InvalidListenAddress);
    try checkEndpointConfig("[::1]:00443", "127.0.0.1:09443", false, null);
}

test "routes and fallback reject exact and wildcard-loopback self targets" {
    const cases = [_][2][]const u8{
        .{ "127.0.0.1:443", "127.0.0.1:443" },
        .{ "[::1]:443", "[0:0:0:0:0:0:0:1]:443" },
        .{ "0.0.0.0:443", "127.0.0.1:443" },
        .{ "0.0.0.0:443", "127.0.0.2:443" },
        .{ "0.0.0.0:443", "127.42.0.8:443" },
        .{ "[::]:443", "[::1]:443" },
        .{ "0.0.0.0:443", "[::ffff:127.0.0.1]:443" },
        .{ "127.0.0.1:443", "[::ffff:127.0.0.1]:443" },
        .{ "127.0.0.1:443", "[::ffff:7f00:1]:443" },
        .{ "[2001:db8::c000:201]:443", "[2001:db8::192.0.2.1]:443" },
    };
    for (cases) |case| for ([_]bool{ false, true }) |fallback| {
        try checkEndpointConfig(case[0], case[1], fallback, error.BackendEqualsListener);
    };
}

test "self target validation preserves other ports, remote peers and V6ONLY independence" {
    const cases = [_][2][]const u8{
        .{ "127.0.0.1:443", "127.0.0.1:9443" },
        .{ "[::1]:443", "[::1]:9443" },
        .{ "0.0.0.0:443", "127.0.0.1:9443" },
        .{ "[::]:443", "[::1]:9443" },
        .{ "0.0.0.0:443", "203.0.113.10:443" },
        .{ "[::]:443", "[2001:db8::10]:443" },
        .{ "127.0.0.1:443", "127.0.0.2:443" },
        .{ "[::]:443", "127.0.0.1:443" },
        .{ "[::]:443", "[::ffff:127.0.0.1]:443" },
        .{ "0.0.0.0:443", "[::1]:443" },
        .{ "0.0.0.0:443", "[::ffff:203.0.113.10]:443" },
        .{ "127.0.0.1:443", "[2001:db8::127.0.0.1]:443" },
    };
    for (cases) |case| for ([_]bool{ false, true }) |fallback| {
        try checkEndpointConfig(case[0], case[1], fallback, null);
    };
}

test "unspecified and mapped non-unicast backends remain invalid for routes and fallback" {
    for ([_][]const u8{ "0.0.0.0:9443", "[::]:9443", "[::ffff:0.0.0.0]:9443", "[::ffff:224.0.0.1]:9443" }) |backend| {
        for ([_]bool{ false, true }) |fallback| {
            try checkEndpointConfig("0.0.0.0:443", backend, fallback, error.BackendMustBeUnicast);
        }
    }
}

const TestResolver = struct {
    calls: usize = 0,
    target: Address,
    failure: ?anyerror = null,

    pub fn resolve(self: *TestResolver, _: std.Io.net.HostName, port: u16) !Address {
        self.calls += 1;
        if (self.failure) |err| return err;
        var addr = self.target;
        switch (addr) {
            .ip4 => |*a| a.port = port,
            .ip6 => |*a| a.port = port,
        }
        return addr;
    }
};

test "route PROXY validation and buffer accounting precede DNS" {
    var resolver: TestResolver = .{ .target = try Address.parseLiteral("203.0.113.10:1") };
    try std.testing.expectError(error.RouteProxyProtocolMustBeZeroOrTwo, Config.parseWithResolver(std.testing.allocator,
        \\{"listen":"0.0.0.0:443","routes":[{"sni":"a.test","backend":"backend:443","proxy_protocol":1}]}
    , &resolver));
    // Two 64 KiB stages and 8191 pairs of 64 KiB rings already fill 1 GiB.
    try std.testing.expectError(error.BufferReservationExceeds1GiB, Config.parseWithResolver(std.testing.allocator,
        \\{"listen":"0.0.0.0:443","max_connections":8191,"max_handshakes":2,
        \\ "routes":[{"sni":"a.test","backend":"backend:443","proxy_protocol":2}]}
    , &resolver));
    try std.testing.expectEqual(@as(usize, 0), resolver.calls);
}

test "host routes and fallback resolve at startup and retain only numeric endpoints" {
    var resolver: TestResolver = .{ .target = try Address.parseLiteral("203.0.113.10:1") };
    var config = try Config.parseWithResolver(std.testing.allocator,
        \\{"listen":"0.0.0.0:443","routes":[{"sni":"example.com","backend":"backend.example.com:9443"}],"fallback":"fallback.example.com:9444"}
    , &resolver);
    defer config.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), resolver.calls);
    const name = try Name.parse("example.com");
    for (0..10) |_| try std.testing.expectEqual(@as(u16, 9443), config.lookupRoute(&name).?.backend.getPort());
    try std.testing.expectEqual(@as(u16, 9444), config.fallback.?.getPort());
    try std.testing.expectEqual(@as(usize, 2), resolver.calls);
}

test "lookup cache shares routes and fallback per name but validates each port" {
    var resolver: TestResolver = .{ .target = try Address.parseLiteral("[::1]:1") };
    var config = try Config.parseWithResolver(std.testing.allocator,
        \\{"listen":"[::]:443","routes":[{"sni":"a.test","backend":"Backend:80"},{"sni":"b.test","backend":"backend.:81"}],"fallback":"BACKEND:82"}
    , &resolver);
    defer config.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), resolver.calls);
    try std.testing.expectEqual(@as(u16, 80), config.routes[0].backend.getPort());
    try std.testing.expectEqual(@as(u16, 81), config.routes[1].backend.getPort());
    try std.testing.expectEqual(@as(u16, 82), config.fallback.?.getPort());
    try std.testing.expectError(error.BackendEqualsListener, Config.parseWithResolver(std.testing.allocator,
        \\{"listen":"[::]:443","routes":[{"sni":"a.test","backend":"backend:80"}],"fallback":"BACKEND:443"}
    , &resolver));
    try std.testing.expectEqual(@as(usize, 3), resolver.calls);
}

test "numeric endpoints and invalid complete configs do not invoke a resolver" {
    var resolver: TestResolver = .{ .target = try Address.parseLiteral("203.0.113.10:1") };
    var numeric = try Config.parseWithResolver(std.testing.allocator,
        \\{"listen":"0.0.0.0:443","routes":[{"sni":"example.com","backend":"203.0.113.10:443"}]}
    , &resolver);
    numeric.deinit(std.testing.allocator);
    const cases = [_][]const u8{
        \\{"listen":"0.0.0.0:443","routes":[{"sni":"example.com","backend":"backend.example.com:443"},{"sni":"example.org","backend":"https://example.org:443"}]}
        ,
        \\{"listen":"0.0.0.0:443","routes":[{"sni":"example.com","backend":"backend.example.com:443"},{"sni":"EXAMPLE.COM","backend":"other.example.com:443"}]}
        ,
        \\{"listen":"example.com:443","routes":[],"fallback":"backend.example.com:443"}
        ,
    };
    for (cases) |input| {
        if (Config.parseWithResolver(std.testing.allocator, input, &resolver)) |value| {
            var unexpected = value;
            unexpected.deinit(std.testing.allocator);
            return error.ExpectedConfigRejection;
        } else |_| {}
    }
    try std.testing.expectEqual(@as(usize, 0), resolver.calls);
}

test "resolved self targets and non-unicast targets fail for routes and fallback" {
    for ([_][]const u8{ "127.0.0.1:1", "[::ffff:127.0.0.1]:1", "[::1]:1", "0.0.0.0:1", "[::]:1", "224.0.0.1:1" }) |target| for ([_]bool{ false, true }) |fallback| {
        var resolver: TestResolver = .{ .target = try Address.parseLiteral(target) };
        var storage: [512]u8 = undefined;
        const listen = if (std.mem.startsWith(u8, target, "[::1]")) "[::]:443" else "0.0.0.0:443";
        const input = if (fallback)
            try std.mem.print(&storage, "{{\"listen\":\"{s}\",\"routes\":[],\"fallback\":\"backend.example.com:443\"}}", .{listen})
        else
            try std.mem.print(&storage, "{{\"listen\":\"{s}\",\"routes\":[{{\"sni\":\"example.com\",\"backend\":\"backend.example.com:443\"}}]}}", .{listen});
        if (Config.parseWithResolver(std.testing.allocator, input, &resolver)) |value| {
            var unexpected = value;
            unexpected.deinit(std.testing.allocator);
            return error.ExpectedConfigRejection;
        } else |err| {
            const expected: anyerror = if (std.mem.eql(u8, target, "0.0.0.0:1") or std.mem.eql(u8, target, "[::]:1") or std.mem.eql(u8, target, "224.0.0.1:1")) error.BackendMustBeUnicast else error.BackendEqualsListener;
            try std.testing.expectEqual(expected, err);
        }
        try std.testing.expectEqual(@as(usize, 1), resolver.calls);
    };
}

test "DNS failure propagates and resolved IPv6 and alternate ports stay valid" {
    const input =
        \\{"listen":"0.0.0.0:443","routes":[],"fallback":"backend.example.com:9443"}
    ;
    var failed: TestResolver = .{ .target = try Address.parseLiteral("203.0.113.10:1"), .failure = error.UnknownHostName };
    try std.testing.expectError(error.UnknownHostName, Config.parseWithResolver(std.testing.allocator, input, &failed));
    for ([_][]const u8{ "127.0.0.1:1", "[::1]:1", "[2001:db8::10]:1" }) |target| {
        var resolver: TestResolver = .{ .target = try Address.parseLiteral(target) };
        var config = try Config.parseWithResolver(std.testing.allocator, input, &resolver);
        defer config.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(u16, 9443), config.fallback.?.getPort());
    }
}

test "TCP options preserve old defaults and accept explicit Linux bounds" {
    for ([_][]const u8{ "", ",\"tcp_keepalive\":null,\"tcp_user_timeout_ms\":0" }) |settings| {
        var storage: [512]u8 = undefined;
        const input = try std.mem.print(&storage, "{{\"listen\":\"127.0.0.1:8443\",\"routes\":[],\"fallback\":\"127.0.0.1:9443\"{s}}}", .{settings});
        var config = try Config.parse(std.testing.allocator, input);
        defer config.deinit(std.testing.allocator);
        try std.testing.expect(config.raw.value.tcp_keepalive == null);
        try std.testing.expectEqual(@as(u32, 0), config.raw.value.tcp_user_timeout_ms);
    }
    const cases = [_]struct { keepalive: TcpKeepalive, timeout: u32 }{
        .{ .keepalive = .{ .idle_seconds = 1, .interval_seconds = 1, .probes = 1 }, .timeout = 1 },
        .{ .keepalive = .{ .idle_seconds = 32767, .interval_seconds = 32767, .probes = 127 }, .timeout = 2147483647 },
    };
    for (cases) |case| {
        var storage: [512]u8 = undefined;
        const input = try std.mem.print(&storage, "{{\"listen\":\"127.0.0.1:8443\",\"routes\":[],\"fallback\":\"127.0.0.1:9443\",\"tcp_keepalive\":{{\"idle_seconds\":{d},\"interval_seconds\":{d},\"probes\":{d}}},\"tcp_user_timeout_ms\":{d}}}", .{ case.keepalive.idle_seconds, case.keepalive.interval_seconds, case.keepalive.probes, case.timeout });
        var config = try Config.parse(std.testing.allocator, input);
        defer config.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.keepalive, config.raw.value.tcp_keepalive.?);
        try std.testing.expectEqual(case.timeout, config.raw.value.tcp_user_timeout_ms);
    }
}

test "invalid TCP values and object fields fail before hostname resolution" {
    const cases = [_][]const u8{
        "\"tcp_keepalive\":{\"idle_seconds\":0,\"interval_seconds\":1,\"probes\":1}",
        "\"tcp_keepalive\":{\"idle_seconds\":32768,\"interval_seconds\":1,\"probes\":1}",
        "\"tcp_keepalive\":{\"idle_seconds\":1,\"interval_seconds\":0,\"probes\":1}",
        "\"tcp_keepalive\":{\"idle_seconds\":1,\"interval_seconds\":32768,\"probes\":1}",
        "\"tcp_keepalive\":{\"idle_seconds\":1,\"interval_seconds\":1,\"probes\":0}",
        "\"tcp_keepalive\":{\"idle_seconds\":1,\"interval_seconds\":1,\"probes\":128}",
        "\"tcp_keepalive\":{\"idle_seconds\":-1,\"interval_seconds\":1,\"probes\":1}",
        "\"tcp_keepalive\":{\"idle_seconds\":4294967296,\"interval_seconds\":1,\"probes\":1}",
        "\"tcp_keepalive\":{\"idle_seconds\":1,\"interval_seconds\":1}",
        "\"tcp_keepalive\":{\"idle_seconds\":1,\"interval_seconds\":1,\"probes\":1,\"typo\":1}",
        "\"tcp_keepalive\":true",
        "\"tcp_user_timeout_ms\":-1",
        "\"tcp_user_timeout_ms\":2147483648",
        "\"tcp_user_timeout_ms\":4294967296",
        "\"tcp_user_timeout_ms\":null",
    };
    var resolver: TestResolver = .{ .target = try Address.parseLiteral("203.0.113.10:1") };
    for (cases) |settings| {
        var storage: [512]u8 = undefined;
        const input = try std.mem.print(&storage, "{{\"listen\":\"127.0.0.1:8443\",\"routes\":[],\"fallback\":\"backend.test:9443\",{s}}}", .{settings});
        if (Config.parseWithResolver(std.testing.allocator, input, &resolver)) |value| {
            var unexpected = value;
            unexpected.deinit(std.testing.allocator);
            return error.ExpectedConfigRejection;
        } else |_| {}
    }
    try std.testing.expectEqual(@as(usize, 0), resolver.calls);
}
