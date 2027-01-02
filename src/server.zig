const std = @import("std");
const linux = std.os.linux;
const net = @import("linux_io.zig");
const Config = @import("config.zig").Config;
const Connection = @import("connection.zig").Connection;
const Pool = @import("pool.zig").Pool;
const Timers = @import("timers.zig").Timers;
const Counters = @import("counters.zig").Counters;
const logging = @import("log.zig");
const metrics = @import("metrics.zig");
const relay_pipe = @import("relay_pipe.zig");
const Signals = @import("signals.zig").Signals;
const workers = @import("worker_control.zig");
const Table = @import("per_ip.zig").Table;
const Admission = @import("admission.zig").Admission;
const observations = @import("observability.zig");
const WatchFailure = struct { side: @import("io_result.zig").Side, errno: linux.E };
const Slot = struct {
    conn: Connection = undefined,
    staging: ?u32 = null,
    ip_index: u32 = undefined,
    registered: [2]bool = .{ false, false },
    masks: [2]u32 = .{ 0, 0 },
    // The last phase reconciled with the timer heap and lifecycle counters.
    phase: ?logging.Phase = null,
    stage_end_ms: u64 = undefined,
};

pub const Server = struct {
    allocator: std.mem.Allocator,
    config: *const Config,
    log: *logging.Logger,
    slots: []Slot,
    pool: Pool,
    stages: Pool,
    timers: Timers,
    relay_slab: []u8,
    stage_slab: []u8,
    epoll: i32,
    listener: i32,
    signals: i32,
    signal_owner: ?Signals,
    worker_control: ?*workers.Control = null,
    limits: ?*const Table,
    details: observations.Details,
    counts: Counters = .{},
    io: net.Io = .{},
    listener_registered: bool = true,
    accept_resume_ms: u64 = 0,
    stop_requested: bool = false,
    now_ms: u64 = 0,
    worker_heartbeat_ms: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, config: *const Config, log: *logging.Logger, mailbox: ?*workers.Control, limits: ?*const Table) !Server {
        const raw = config.raw.value;
        std.debug.assert(raw.per_ip.enabled() == (limits != null));
        if (mailbox == null) try net.checkFdLimit(raw.max_connections);
        const slots = try allocator.alloc(Slot, raw.max_connections);
        errdefer allocator.free(slots);
        @memset(slots, .{});
        var pool = try Pool.init(allocator, raw.max_connections);
        errdefer pool.deinit(allocator);
        var stages = try Pool.init(allocator, raw.max_handshakes);
        errdefer stages.deinit(allocator);
        var timers = try Timers.init(allocator, raw.max_connections);
        errdefer timers.deinit(allocator);
        const relay_slab = try allocator.alloc(u8, @as(usize, raw.max_connections) * 2 * raw.relay_buffer_bytes);
        errdefer allocator.free(relay_slab);
        const stage_slab = try allocator.alloc(u8, @as(usize, raw.max_handshakes) * config.stageBytes());
        errdefer allocator.free(stage_slab);
        const rows = try allocator.alloc(observations.RouteStats, config.destinationCount());
        errdefer allocator.free(rows);
        @memset(rows, .{});
        const epoll_rc = linux.epoll_create1(linux.EPOLL.CLOEXEC);
        if (linux.errno(epoll_rc) != .SUCCESS) return error.EpollCreateFailed;
        const epoll: i32 = @intCast(epoll_rc);
        errdefer net.close(epoll);
        var signal_owner: ?Signals = if (mailbox == null) try Signals.init() else null;
        errdefer if (signal_owner) |*owner| owner.deinit();
        const signals: i32 = if (mailbox) |port| port.fd else signal_owner.?.fd;
        const listener = try net.listen(config.listen, raw.reuse_port);
        errdefer net.close(listener);
        var io: net.Io = .{ .tcp_keepalive = raw.tcp_keepalive, .tcp_user_timeout_ms = raw.tcp_user_timeout_ms };
        try control(epoll, linux.EPOLL.CTL_ADD, listener, linux.EPOLL.IN, 0, &io.metrics);
        try control(epoll, linux.EPOLL.CTL_ADD, signals, linux.EPOLL.IN, 1, &io.metrics);
        return .{
            .allocator = allocator,
            .config = config,
            .log = log,
            .slots = slots,
            .pool = pool,
            .stages = stages,
            .timers = timers,
            .relay_slab = relay_slab,
            .stage_slab = stage_slab,
            .epoll = epoll,
            .listener = listener,
            .signals = signals,
            .signal_owner = signal_owner,
            .worker_control = mailbox,
            .limits = limits,
            .details = .{
                .admission = Admission.init(raw.max_connections, raw.max_handshakes, raw.adaptive_admission),
                .routes = rows,
            },
            .io = io,
        };
    }

    pub fn deinit(self: *Server) void {
        for (self.pool.entries, 0..) |entry, index| if (entry.used) self.drop(@intCast(index), null);
        self.io.deinit();
        net.close(self.listener);
        net.close(self.epoll);
        if (self.signal_owner) |*owner| owner.deinit();
        self.pool.deinit(self.allocator);
        self.stages.deinit(self.allocator);
        self.timers.deinit(self.allocator);
        self.allocator.free(self.slots);
        self.allocator.free(self.relay_slab);
        self.allocator.free(self.stage_slab);
        self.allocator.free(self.details.routes);
    }

    pub fn run(self: *Server) !void {
        return self.runLoop(false);
    }

    pub fn runWorker(self: *Server) !void {
        return self.runLoop(true);
    }

    fn refreshTime(self: *Server) !u64 {
        self.now_ms = try net.nowMs();
        return self.now_ms;
    }

    fn waitCount(result: usize) !usize {
        return switch (linux.errno(result)) {
            .SUCCESS => result,
            .INTR => 0, // Run due timers before computing another relative wait.
            else => error.EpollWaitFailed,
        };
    }

    fn runLoop(self: *Server, comptime threaded: bool) !void {
        var events: [256]linux.epoll_event = undefined;
        var now = try self.refreshTime();
        @import("startup.zig").announce(self.log, self.config);
        self.log.begin(now, &self.counts);
        var stats = now + self.config.raw.value.stats_interval_ms;
        if (threaded) self.worker_heartbeat_ms = now;
        serving: while (true) {
            if (threaded) {
                const mailbox = self.worker_control.?;
                if (now -| self.worker_heartbeat_ms >= 1000) {
                    mailbox.heartbeat.store(now, .monotonic);
                    self.worker_heartbeat_ms = now;
                }
                // Check control before replaying a returned data batch, even
                // when the wake fd would be last among ready events.
                if (mailbox.commands.load(.acquire) != 0) {
                    try self.workerCommands(now);
                    if (self.stop_requested) break :serving;
                }
            }
            if (self.stop_requested) break;
            now = try self.refreshTime();
            var wake = now +| 250;
            if (self.timers.first()) |timer| wake = @min(wake, timer.when);
            if (!self.listener_registered) wake = @min(wake, self.accept_resume_ms);
            if (self.config.raw.value.stats_interval_ms != 0) wake = @min(wake, stats);
            const timeout: i32 = @intCast(wake -| now);
            self.io.metrics.add("epoll_wait", 1);
            const rc = try waitCount(linux.epoll_wait(self.epoll, &events, events.len, timeout));
            self.io.metrics.add("epoll_events", rc);
            self.io.metrics.maximum("epoll_max_batch", rc);
            if (rc == events.len) self.io.metrics.add("epoll_full_batches", 1);
            if (threaded and self.worker_control.?.commands.load(.acquire) != 0) {
                try self.workerCommands(try self.refreshTime());
                if (self.stop_requested) break :serving;
            }
            for (events[0..rc]) |event| {
                const token = event.data.u64;
                if (token == 0) {
                    self.io.metrics.add("listener_events", 1);
                    if (self.listener_registered) try self.admit();
                    continue;
                }
                if (token == 1) {
                    self.io.metrics.add("signal_events", 1);
                    now = try self.refreshTime();
                    if (threaded) try self.workerCommands(now) else try self.signal(now);
                    if (self.stop_requested) break :serving;
                    continue;
                }
                const index = self.pool.resolve(token) orelse {
                    self.io.metrics.add("stale_events", 1);
                    continue;
                };
                self.io.metrics.add("connection_events", 1);
                const conn = &self.slots[index].conn;
                const backend = token & 1 != 0;
                // Only the connecting backend reserves SO_ERROR for finishConnect.
                if (event.events & linux.EPOLL.ERR != 0 and !(backend and conn.state == .connecting)) {
                    conn.checkSocketError(&self.io, backend, &self.counts);
                }
                // Linux splice stops at the urgent mark even with SO_OOBINLINE.
                if (relay_pipe.enabled and event.events & linux.EPOLL.PRI != 0)
                    conn.readDirection(backend).useBuffered();
                // Earlier events in this batch may have consumed an entire timeout.
                now = try self.refreshTime();
                conn.drive(&self.io, self.config, now, backend, &self.counts);
                try self.reconcile(index);
            }
            // Only due heap entries are visited. Activity can postpone an idle
            // deadline without touching the heap on every successful recv/send.
            now = try self.refreshTime();
            for (0..256) |_| {
                const timer = self.timers.first() orelse break;
                if (timer.when > now) break;
                const conn = &self.slots[timer.slot].conn;
                const old_state = conn.state;
                if (old_state == .hello and conn.stage_len != 0 and self.config.fallback != null)
                    now = try self.refreshTime();
                conn.expire(&self.io, self.config, now, &self.counts);
                if (conn.state != old_state) {
                    // A deadline can select fallback or fail its dial immediately.
                    // Reconcile both outcomes just like a socket event.
                    if (conn.state != .closed) conn.drive(&self.io, self.config, now, false, &self.counts);
                    try self.reconcile(timer.slot);
                } else self.timers.set(timer.slot, conn.deadline(self.config.raw.value));
            }
            if (!self.listener_registered and now >= self.accept_resume_ms) try self.resumeAdmission(now, controlStatus);
            if (self.config.raw.value.stats_interval_ms != 0 and now >= stats) {
                self.log.periodic(now, &self.counts);
                stats = now + self.config.raw.value.stats_interval_ms;
            }
            self.log.tick(now);
        }
        for (self.pool.entries, 0..) |entry, index| if (entry.used) self.drop(@intCast(index), null);
        if (threaded) self.log.flush() else self.log.stopped(&self.counts);
    }

    fn workerCommands(self: *Server, now: u64) !void {
        const mailbox = self.worker_control.?;
        const flags = try mailbox.take();
        if (flags & workers.stop != 0) {
            try self.stop();
            return;
        }
        if (flags & workers.level != 0) self.log.setLevel(@fromBackingInt(mailbox.desired_level.load(.monotonic)), now, &self.counts, false);
        if (flags & workers.snapshot != 0) {
            if (flags & workers.capture_details != 0) self.details.copyTo(&mailbox.details);
            try mailbox.publish(self.counts, self.io.metrics);
        }
    }

    pub fn stop(self: *Server) !void {
        if (self.stop_requested) return;
        self.stop_requested = true;
        if (self.listener_registered) try control(self.epoll, linux.EPOLL.CTL_DEL, self.listener, 0, 0, &self.io.metrics);
        self.listener_registered = false;
        net.close(self.listener);
        self.io.metrics.add("close", 1);
        self.listener = -1;
    }

    fn pauseAdmission(self: *Server, now: u64) !void {
        if (self.listener_registered) {
            try control(self.epoll, linux.EPOLL.CTL_DEL, self.listener, 0, 0, &self.io.metrics);
            self.listener_registered = false;
        }
        self.accept_resume_ms = now +| 250;
    }

    fn resumeAdmission(self: *Server, now: u64, comptime update: anytype) !void {
        const status = update(self.epoll, linux.EPOLL.CTL_ADD, self.listener, linux.EPOLL.IN, 0, &self.io.metrics);
        switch (status) {
            .SUCCESS => self.listener_registered = true,
            .NOSPC, .NOMEM => {
                self.log.warning(.epoll_pressure, .{ .phase = .accept, .errno = status });
                try self.pauseAdmission(now);
            },
            else => return error.EpollControlFailed,
        }
    }

    fn reject(self: *Server, fd: i32, reason: logging.Warning, errno: ?linux.E) void {
        self.counts.rejected +%= 1;
        self.details.reject(reason);
        self.log.warning(reason, .{ .phase = .accept, .side = if (errno != null) .client else null, .errno = errno });
        self.io.metrics.add("close", 1);
        net.close(fd);
    }

    fn admit(self: *Server) !void {
        for (0..64) |_| {
            self.io.metrics.add("accept4", 1);
            var peer: ?@import("config.zig").Address = undefined;
            const fd = net.accept(self.listener, if (self.limits != null) &peer else null) catch |err| {
                if (err == error.WouldBlock) return;
                if (err == error.Interrupted) continue;
                self.counts.accept_errors +%= 1;
                if (err == error.TransientConnectionError) continue;
                if (err != error.ResourcePressure) return err;
                self.log.warning(.accept_pressure, .{ .phase = .accept });
                return self.pauseAdmission(try self.refreshTime());
            };
            self.counts.accepted +%= 1;
            if (self.pool.free == null or self.stages.free == null) {
                self.reject(fd, if (self.pool.free == null) .connection_capacity else .handshake_capacity, null);
                continue;
            }
            // Use one sample for the per-IP bucket and millisecond deadlines.
            const now_ns = net.nowNs() catch |err| {
                self.io.metrics.add("close", 1);
                net.close(fd);
                return err;
            };
            const now = now_ns / std.time.ns_per_ms;
            self.now_ms = now;
            if (self.details.admission.limited(now)) {
                self.reject(fd, .admission_paced, null);
                continue;
            }
            var ip_index: u32 = undefined;
            if (self.limits) |table| {
                const address = peer orelse {
                    self.reject(fd, .metadata_failed, null);
                    continue;
                };
                switch (table.admit(address, now_ns)) {
                    .admitted => |index| ip_index = index,
                    .rejected => |reason| {
                        self.reject(fd, reason, null);
                        continue;
                    },
                }
            }
            switch (self.io.configureSocket(fd)) {
                .ok => {},
                .err => |err| {
                    if (self.limits) |table| table.release(ip_index, .both);
                    self.reject(fd, .socket_setup, err);
                    continue;
                },
            }
            const index = self.pool.acquire().?;
            const staging = self.stages.acquire().?;
            const stage_bytes = self.config.stageBytes();
            const bytes = self.config.raw.value.relay_buffer_bytes;
            const start = @as(usize, index) * 2 * bytes;
            self.slots[index] = .{
                .conn = Connection.init(fd, self.stage_slab[@as(usize, staging) * stage_bytes ..][0..stage_bytes], self.relay_slab[start..][0..bytes], self.relay_slab[start + bytes ..][0..bytes], now),
                .staging = staging,
                .ip_index = ip_index,
            };
            self.counts.active += 1;
            self.details.admission.acquired(self.counts.active, now);
            // Start immediately; already-arrived hello bytes need no extra turn.
            self.slots[index].conn.drive(&self.io, self.config, now, false, &self.counts);
            try self.reconcile(index);
            if (!self.listener_registered) return;
        }
    }

    fn reconcile(self: *Server, index: u32) !void {
        return self.reconcileWith(index, controlStatus);
    }

    fn reconcileWith(self: *Server, index: u32, comptime update: anytype) !void {
        const slot = &self.slots[index];
        if (slot.conn.state == .closed) {
            // accept4 can consume the last fd. Dropping this client alone
            // would let the next accept repeat the same failed backend dial.
            const connect_errno = slot.conn.connect_errno orelse .SUCCESS;
            self.drop(index, null);
            if (connect_errno == .MFILE or connect_errno == .NFILE) return self.pauseAdmission(self.now_ms);
            return;
        }
        if (slot.conn.stage == null) if (slot.staging) |staging| {
            self.stages.release(staging);
            slot.stage_end_ms = self.now_ms;
            self.details.returned(observations.Setup.measure(&slot.conn, self.now_ms), true);
            self.details.admission.released(self.counts.active, true);
            if (self.limits) |table| table.release(slot.ip_index, .staging);
            slot.staging = null;
        };
        const phase = slot.conn.phase();
        if (slot.phase != phase) {
            self.details.transition(&slot.conn, slot.phase, phase);
            self.timers.set(index, slot.conn.deadline(self.config.raw.value));
            slot.phase = phase;
        }
        for (0..2) |role| {
            const backend = role == 1;
            const fd = if (backend) slot.conn.backend else slot.conn.client;
            if (fd < 0) continue;
            const interest = slot.conn.interest(backend);
            var mask: u32 = 0;
            if (interest.read) {
                mask |= linux.EPOLL.IN | linux.EPOLL.RDHUP;
                if (relay_pipe.enabled and slot.conn.readDirection(backend).splice_eligible) mask |= linux.EPOLL.PRI;
            }
            if (interest.write) mask |= linux.EPOLL.OUT;
            // Linux always reports ERR/HUP on a registered fd. Keep resets
            // observable under backpressure without spinning on a latched HUP.
            // MOD restores level triggering as soon as either half has work.
            if (mask == 0) mask = linux.EPOLL.ET;
            if (!slot.registered[role] or slot.masks[role] != mask) {
                if (metrics.enabled and interest.write and slot.masks[role] & linux.EPOLL.OUT == 0) self.io.metrics.add("write_interest", 1);
                if (metrics.enabled and !interest.read and slot.masks[role] & linux.EPOLL.IN != 0) self.io.metrics.add("read_paused", 1);
                const op: u32 = if (slot.registered[role]) linux.EPOLL.CTL_MOD else linux.EPOLL.CTL_ADD;
                const status = update(self.epoll, op, fd, mask, self.pool.token(index, backend), &self.io.metrics);
                if (status != .SUCCESS) {
                    // ADD can run out of watches even when the fd budget is sufficient.
                    // Preserve fatal errors for invalid registrations and failed MODs.
                    if (op != linux.EPOLL.CTL_ADD or (status != .NOSPC and status != .NOMEM)) return error.EpollControlFailed;
                    self.counts.rejected +%= 1;
                    self.details.reject(.epoll_pressure);
                    slot.conn.close(.epoll_pressure);
                    self.drop(index, .{ .side = if (backend) .backend else .client, .errno = status });
                    return self.pauseAdmission(self.now_ms);
                }
                slot.registered[role] = true;
            }
            slot.masks[role] = mask;
        }
    }

    fn drop(self: *Server, index: u32, watch_failure: ?WatchFailure) void {
        const slot = &self.slots[index];
        if (slot.conn.state != .closed) slot.conn.close(.stopping);
        self.details.transition(&slot.conn, slot.phase, null);
        if (slot.staging != null) {
            // A prefix can drain and the stream close in the same dispatch.
            slot.stage_end_ms = self.now_ms;
            self.details.returned(observations.Setup.measure(&slot.conn, self.now_ms), slot.conn.stage == null);
        }
        var context: logging.Context = .{
            .phase = slot.conn.closed_phase,
            .backend = if (slot.conn.route) |route| route.backend else if (slot.conn.fallback) self.config.fallback else null,
            .errno = slot.conn.connect_errno,
        };
        var zero_write = false;
        if (watch_failure) |failure| {
            context.side = failure.side;
            context.errno = failure.errno;
            self.log.warning(.epoll_pressure, context);
        }
        if (slot.conn.io_failure) |detail| {
            self.details.recordIoFailure(detail);
            context.side = detail.side;
            context.operation = detail.operation;
            switch (detail.failure) {
                .errno => |err| context.errno = err,
                .zero_write => zero_write = true,
            }
            self.log.ioFailure(context, detail.failure);
        }
        switch (slot.conn.reason) {
            .connect_failed => self.log.warning(.connect_failures, context),
            .timeout => switch (context.phase) {
                .connect => self.log.warning(.connect_timeouts, context),
                .prefix => self.log.warning(.prefix_timeouts, context),
                else => {}, // Hello and ordinary idle expiry are diagnostic data.
            },
            .proxy_metadata_failed => {
                self.details.reject(.metadata_failed);
                self.log.warning(.metadata_failed, context);
            },
            else => {},
        }
        if (self.log.enabled(.debug)) {
            self.log.closed(.{
                .id = self.pool.token(index, false),
                .lifetime_ms = self.now_ms -| slot.conn.accepted_ms,
                .route = if (slot.conn.route) |route| route.name.slice() else if (slot.conn.fallback) "@fallback" else "@unselected",
                .reason = @tagName(slot.conn.reason),
                .context = context,
                .zero_write = zero_write,
                .hello_timeout = slot.conn.hello_timeout,
                .setup = observations.Setup.measure(&slot.conn, slot.stage_end_ms),
            });
        }
        self.timers.set(index, null);
        // DEL before close, and generation validation before every batch event.
        for (0..2) |role| if (slot.registered[role]) {
            self.io.metrics.add("epoll_del", 1);
            _ = linux.epoll_ctl(self.epoll, linux.EPOLL.CTL_DEL, if (role == 1) slot.conn.backend else slot.conn.client, null);
        };
        net.close(slot.conn.client);
        net.close(slot.conn.backend);
        self.io.metrics.add("close", @as(u64, 1) + @intFromBool(slot.conn.backend >= 0));
        if (slot.staging) |staging| self.stages.release(staging);
        if (self.limits) |table| table.release(slot.ip_index, if (slot.staging != null) .both else .connection);
        self.pool.release(index);
        self.counts.active -= 1;
        self.details.admission.released(self.counts.active, slot.staging != null);
        self.counts.closed +%= 1;
    }

    fn signal(self: *Server, now: u64) !void {
        for (0..32) |_| {
            var info: linux.signalfd_siginfo = undefined;
            const bytes = std.mem.asBytes(&info);
            const rc = linux.read(self.signals, bytes.ptr, bytes.len);
            switch (linux.errno(rc)) {
                .AGAIN => return,
                .INTR => continue,
                .SUCCESS => if (rc != bytes.len) return error.SignalReadFailed,
                else => return error.SignalReadFailed,
            }
            if (info.signo == @backingInt(linux.SIG.USR1)) {
                observations.snapshot(self.log, self.config, &self.counts, &.{.{ .counts = &self.counts, .details = &self.details }}, now);
                if (metrics.enabled) {
                    var storage: [metrics.capacity]u8 = undefined;
                    net.printBytes(self.io.metrics.snapshot(&storage));
                }
            } else if (info.signo == @backingInt(linux.SIG.USR2)) {
                self.log.cycle(now, &self.counts);
            } else if (!self.stop_requested) {
                try self.stop();
                self.log.message(.info, "stopping", "closing active connections; active={d}", .{self.counts.active});
                return;
            }
        }
    }
};

fn control(epoll: i32, operation: u32, fd: i32, mask: u32, token: u64, diagnostic: *metrics.Metrics) !void {
    if (controlStatus(epoll, operation, fd, mask, token, diagnostic) != .SUCCESS) return error.EpollControlFailed;
}

fn controlStatus(epoll: i32, operation: u32, fd: i32, mask: u32, token: u64, diagnostic: *metrics.Metrics) linux.E {
    switch (operation) {
        linux.EPOLL.CTL_ADD => diagnostic.add("epoll_add", 1),
        linux.EPOLL.CTL_MOD => diagnostic.add("epoll_mod", 1),
        linux.EPOLL.CTL_DEL => diagnostic.add("epoll_del", 1),
        else => unreachable,
    }
    var event: linux.epoll_event = .{ .events = mask, .data = .{ .u64 = token } };
    return linux.errno(linux.epoll_ctl(epoll, operation, fd, if (operation == linux.EPOLL.CTL_DEL) null else &event));
}

test "epoll interruption enters timer processing with an empty event batch" {
    const interrupted: usize = @bitCast(-@as(isize, @backingInt(linux.E.INTR)));
    try std.testing.expectEqual(@as(usize, 0), try Server.waitCount(interrupted));
    try std.testing.expectEqual(@as(usize, 7), try Server.waitCount(7));
    try std.testing.expectError(error.EpollWaitFailed, Server.waitCount(@bitCast(-@as(isize, @backingInt(linux.E.BADF)))));
}

test "admission configures accepted TCP sockets and rejects setup failure before taking a slot" {
    var config = try Config.parse(std.testing.allocator,
        \\{"listen":"127.0.0.1:9443","routes":[],"fallback":"127.0.0.1:9444",
        \\ "max_connections":4,"max_handshakes":4,"relay_buffer_bytes":4096,"stats_interval_ms":0,"adaptive_admission":true,
        \\ "per_ip":{"max_connections":2,"max_handshakes":2},
        \\ "tcp_keepalive":{"idle_seconds":180,"interval_seconds":15,"probes":5},"tcp_user_timeout_ms":120000}
    );
    defer config.deinit(std.testing.allocator);
    config.listen.ip4.port = 0;
    var log: logging.Logger = .{ .level = .warn };
    const table = (try Table.init(std.testing.allocator, config.raw.value)).?;
    defer table.deinit(std.testing.allocator);
    var server = try Server.init(std.testing.allocator, &config, &log, null, &table);
    defer server.deinit();
    var bound: linux.sockaddr.in = undefined;
    var length: linux.socklen_t = @sizeOf(linux.sockaddr.in);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.getsockname(server.listener, @ptrCast(&bound), &length)));
    var endpoint = config.listen;
    endpoint.ip4.port = std.mem.bigToNative(u16, bound.port);
    var clients: net.Io = .{};
    const first = clients.startConnect(endpoint).ok;
    defer net.close(first.fd);
    var ready = [_]linux.pollfd{.{ .fd = server.listener, .events = linux.POLL.IN }};
    try std.testing.expectEqual(@as(usize, 1), linux.poll(&ready, 1, 1000));
    const before = try net.nowMs();
    server.now_ms = 0;
    try server.admit();
    try std.testing.expectEqual(@as(u64, 1), server.counts.active);
    var accepted: ?i32 = null;
    for (server.pool.entries, 0..) |entry, index| if (entry.used) {
        const conn = &server.slots[index].conn;
        try std.testing.expect(conn.accepted_ms >= before);
        try std.testing.expectEqual(conn.accepted_ms + config.raw.value.hello_timeout_ms, server.timers.first().?.when);
        accepted = conn.client;
        break;
    };
    const options = [_]struct { level: i32, name: u32, expected: i32 }{
        .{ .level = linux.SOL.SOCKET, .name = linux.SO.KEEPALIVE, .expected = 1 },
        .{ .level = linux.IPPROTO.TCP, .name = linux.TCP.NODELAY, .expected = 1 },
        .{ .level = linux.IPPROTO.TCP, .name = linux.TCP.KEEPIDLE, .expected = 180 },
        .{ .level = linux.IPPROTO.TCP, .name = linux.TCP.KEEPINTVL, .expected = 15 },
        .{ .level = linux.IPPROTO.TCP, .name = linux.TCP.KEEPCNT, .expected = 5 },
        .{ .level = linux.IPPROTO.TCP, .name = linux.TCP.USER_TIMEOUT, .expected = 120000 },
    };
    for (options) |opt| {
        var value: i32 = undefined;
        var len: linux.socklen_t = @sizeOf(i32);
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.getsockopt(accepted.?, opt.level, opt.name, @ptrCast(&value), &len)));
        try std.testing.expectEqual(@as(linux.socklen_t, @sizeOf(i32)), len);
        try std.testing.expectEqual(opt.expected, value);
    }
    const free_slot = server.pool.free;
    const free_stage = server.stages.free;
    // Bypass validated config to exercise a real setsockopt failure on admission.
    server.io.tcp_keepalive.?.idle_seconds = 0;
    const second = clients.startConnect(endpoint).ok;
    defer net.close(second.fd);
    try std.testing.expectEqual(@as(usize, 1), linux.poll(&ready, 1, 1000));
    try server.admit();
    try std.testing.expectEqual(@as(u64, 2), server.counts.accepted);
    try std.testing.expectEqual(@as(u64, 1), server.counts.rejected);
    try std.testing.expectEqual(@as(u64, 1), server.counts.active);
    inline for (.{ "io_errors", "accept_errors", "connect_failures", "closed" }) |field|
        try std.testing.expectEqual(@as(u64, 0), @field(server.counts, field));
    try std.testing.expectEqual(free_slot, server.pool.free);
    try std.testing.expectEqual(free_stage, server.stages.free);
    try std.testing.expectEqual(logging.Warning.socket_setup, log.last_warning.?.kind);
    try std.testing.expectEqual(@as(?linux.E, .INVAL), log.last_warning.?.context.errno);
    try std.testing.expectEqual(@as(?@import("io_result.zig").Side, .client), log.last_warning.?.context.side);
    ready[0] = .{ .fd = second.fd, .events = linux.POLL.IN };
    try std.testing.expectEqual(@as(usize, 1), linux.poll(&ready, 1, 1000));
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), clients.recv(second.fd, &byte).ok);
    if (metrics.enabled) try std.testing.expectEqual(@as(u64, 1), server.io.metrics.get("close"));
    // Both reservations from the failed setup must already be available.
    try std.testing.expectEqual(@as(u32, 1), server.details.admission.staged);
    try std.testing.expect(server.details.admission.next_ms == null);
    try std.testing.expectEqual(@as(u64, 1), server.details.rejections.socket_setup);
    const now_ns = server.now_ms * std.time.ns_per_ms;
    const claim = table.admit(endpoint, now_ns).admitted;
    try std.testing.expectEqual(logging.Warning.ip_connections, table.admit(endpoint, now_ns).rejected);
    table.release(claim, .both);
}

test "epoll watch exhaustion drops only the affected slot and retries listener registration" {
    const Fault = struct {
        fn update(_: i32, op: u32, _: i32, _: u32, token: u64, _: *metrics.Metrics) linux.E {
            if (op != linux.EPOLL.CTL_ADD) return .INVAL;
            return if (token == 0) .NOMEM else .NOSPC;
        }
    };
    var config = try Config.parse(std.testing.allocator,
        \\{"listen":"127.0.0.1:9443","routes":[],"fallback":"127.0.0.1:9444",
        \\ "per_ip":{"max_connections":2,"max_handshakes":2},
        \\ "max_connections":4,"max_handshakes":4,"relay_buffer_bytes":4096,"adaptive_admission":true}
    );
    defer config.deinit(std.testing.allocator);
    config.listen.ip4.port = 0;
    var log: logging.Logger = .{ .level = .warn };
    const table = (try Table.init(std.testing.allocator, config.raw.value)).?;
    defer table.deinit(std.testing.allocator);
    var server = try Server.init(std.testing.allocator, &config, &log, null, &table);
    defer server.deinit();
    var bound: linux.sockaddr.in = undefined;
    var length: linux.socklen_t = @sizeOf(linux.sockaddr.in);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.getsockname(server.listener, @ptrCast(&bound), &length)));
    var endpoint = config.listen;
    endpoint.ip4.port = std.mem.bigToNative(u16, bound.port);
    var clients: net.Io = .{};
    var peers: [2]i32 = @splat(-1);
    defer for (peers) |fd| net.close(fd);
    var indices: [2]u32 = undefined;
    for (&peers, &indices) |*peer, *index| {
        index.* = server.pool.free.?;
        peer.* = clients.startConnect(endpoint).ok.fd;
        var ready = [_]linux.pollfd{.{ .fd = server.listener, .events = linux.POLL.IN }};
        try std.testing.expectEqual(@as(usize, 1), linux.poll(&ready, 1, 1000));
        try server.admit();
    }
    const survivor = server.pool.token(indices[0], false);
    const index = indices[1];
    const stale = server.pool.token(index, false);
    const slot = &server.slots[index];
    const client = slot.conn.client;
    const staging = slot.staging;
    try std.testing.expect(slot.registered[0]);
    var pair: [2]i32 = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM, 0, &pair)));
    defer net.close(pair[1]);
    slot.conn.backend = pair[0];
    slot.conn.state = .relaying;
    slot.conn.stage = null;
    server.now_ms = 10;
    try server.reconcileWith(index, Fault.update);
    try std.testing.expectEqual(@as(?linux.E, .NOSPC), log.last_warning.?.context.errno);
    try std.testing.expectEqual(.backend, log.last_warning.?.context.side.?);
    try std.testing.expectEqual(.epoll_pressure, slot.conn.reason);
    try std.testing.expect(server.pool.resolve(stale) == null);
    try std.testing.expectEqual(indices[0], server.pool.resolve(survivor).?);
    try std.testing.expectEqual(staging, server.stages.free);
    try std.testing.expectEqual(@as(u32, 1), server.details.admission.staged);
    try std.testing.expectEqual(@as(u64, 1), server.details.rejections.epoll_pressure);
    table.release(table.admit(endpoint, 10).admitted, .both);
    try std.testing.expectEqual(@as(usize, 1), server.timers.len);
    for ([_]i32{ client, pair[0] }) |fd| try std.testing.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(fd, linux.F.GETFD, 0)));
    try std.testing.expect(!server.listener_registered);
    try std.testing.expectEqual(@as(u64, 260), server.accept_resume_ms);
    try server.resumeAdmission(260, Fault.update);
    try std.testing.expect(!server.listener_registered);
    try std.testing.expectEqual(@as(u64, 510), server.accept_resume_ms);
    try std.testing.expectEqual(@as(?linux.E, .NOMEM), log.last_warning.?.context.errno);
    try server.resumeAdmission(510, controlStatus);
    try std.testing.expect(server.listener_registered);
    inline for (.{ "active", "rejected", "closed" }) |field| try std.testing.expectEqual(@as(u64, 1), @field(server.counts, field));
    inline for (.{ "io_errors", "accept_errors", "connect_failures" }) |field| try std.testing.expectEqual(@as(u64, 0), @field(server.counts, field));
}

test "stop signals close the listener once and release every connection phase" {
    var config = try Config.parse(std.testing.allocator,
        \\{"listen":"127.0.0.1:9443","routes":[{"sni":"example.com","backend":"127.0.0.1:9444"}],
        \\ "per_ip":{"max_connections":4,"max_handshakes":4},
        \\ "max_connections":4,"max_handshakes":4,"stats_interval_ms":0,"adaptive_admission":true}
    );
    defer config.deinit(std.testing.allocator);
    // The fixture binds an ephemeral port without changing public config validation.
    config.listen.ip4.port = 0;
    // Linux rounds F_SETPIPE_SZ up to at least one system page.
    const ring_bytes: usize = @max(4096, std.heap.pageSize());
    config.raw.value.relay_buffer_bytes = @intCast(ring_bytes);
    var log: logging.Logger = .{ .level = .none };
    const table = (try Table.init(std.testing.allocator, config.raw.value)).?;
    defer table.deinit(std.testing.allocator);
    var server = try Server.init(std.testing.allocator, &config, &log, null, &table);
    var live = true;
    defer if (live) server.deinit();
    const server_fds = [_]i32{ server.listener, server.signals, server.epoll };
    var clients: [4]i32 = @splat(-1);
    var backends: [4]i32 = @splat(-1);
    var peers: [8]i32 = @splat(-1);
    defer for (peers) |fd| net.close(fd);
    var tokens: [4]u64 = undefined;
    const phases = [_]logging.Phase{ .hello, .connect, .prefix, .relay };
    for (phases, 0..) |phase, at| {
        var pair: [2]i32 = undefined;
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0, &pair)));
        clients[at] = pair[0];
        peers[at * 2] = pair[1];
        const index = server.pool.acquire().?;
        const staging = server.stages.acquire().?;
        const start = at * 2 * ring_bytes;
        const rings = server.relay_slab[start..][0 .. 2 * ring_bytes];
        const slot = &server.slots[index];
        slot.* = .{
            .conn = Connection.init(pair[0], server.stage_slab[at * 65536 ..][0..65536], rings[0..ring_bytes], rings[ring_bytes..], 0),
            .staging = staging,
            .ip_index = table.admit(config.listen, 0).admitted,
        };
        server.counts.accepted += 1;
        server.counts.active += 1;
        server.details.admission.acquired(server.counts.active, 0);
        if (phase != .hello) {
            try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0, &pair)));
            backends[at] = pair[0];
            peers[at * 2 + 1] = pair[1];
            slot.conn.backend = pair[0];
            slot.conn.route = &config.routes[0];
            slot.conn.state = if (phase == .connect) .connecting else .relaying;
            server.counts.routed += 1;
            slot.conn.stage_len = 2;
            slot.conn.stage_sent = 1;
        }
        if (phase == .relay) {
            slot.conn.stage = null;
            // Queued bytes must not be flushed or counted as forwarded at shutdown.
            slot.conn.to_backend.buffer.len = 1;
            slot.conn.to_client.buffer.len = 1;
        }
        try server.reconcile(index);
        tokens[at] = server.pool.token(index, false);
    }
    var pipe_fds: [4]i32 = @splat(-1);
    if (relay_pipe.enabled) {
        const pipes = server.io.openRelayPipes(ring_bytes, server.now_ms) orelse return error.TestExpectedSharedPipes;
        for (pipes, 0..) |pipe, at| @memcpy(pipe_fds[at * 2 ..][0..2], &pipe.fds);
    }
    // Also cover a listener disarmed by accept backoff; integration covers the
    // ordinary registered listener through the real event loop.
    try control(server.epoll, linux.EPOLL.CTL_DEL, server.listener, 0, 0, &server.io.metrics);
    server.listener_registered = false;
    server.accept_resume_ms = std.math.maxInt(u64);
    const StopSink = struct {
        listener: *const i32,
        closed_before_log: bool = false,
        fn write(ctx: ?*anyopaque, _: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.closed_before_log = self.listener.* == -1;
        }
    };
    var sink: StopSink = .{ .listener = &server.listener };
    log.sink = .{ .context = &sink, .write = StopSink.write };
    log.level = .info;
    const stop_now = try net.nowMs();
    // Target the blocked serving thread even if the test runner owns other threads.
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.tgkill(linux.getpid(), linux.gettid(), .TERM)));
    try server.signal(stop_now);
    try std.testing.expect(sink.closed_before_log);
    log.level = .none;
    try std.testing.expect(server.stop_requested);
    try std.testing.expectEqual(@as(i32, -1), server.listener);
    try std.testing.expect(!server.listener_registered);
    try std.testing.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(server_fds[0], linux.F.GETFD, 0)));
    // Repeated termination signals leave listener ownership and the stop request intact.
    for ([_]linux.SIG{ .TERM, .INT }) |sig| {
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.tgkill(linux.getpid(), linux.gettid(), sig)));
        try server.signal(stop_now + 1);
        try std.testing.expect(server.stop_requested);
    }
    if (metrics.enabled) try std.testing.expectEqual(@as(u64, 1), server.io.metrics.get("close"));
    try server.run();
    try std.testing.expectEqual(@as(u64, 0), server.counts.active);
    try std.testing.expectEqual(@as(u64, 4), server.counts.closed);
    try std.testing.expectEqual(@as(u64, 0), server.counts.io_errors);
    try std.testing.expectEqual(@as(u64, 0), server.counts.timeouts);
    try std.testing.expectEqual(@as(u64, 0), server.counts.bytes_client_to_backend);
    try std.testing.expectEqual(@as(u64, 0), server.counts.bytes_backend_to_client);
    try std.testing.expectEqual(@as(usize, 0), server.timers.len);
    for (server.pool.entries, phases, tokens, clients, backends) |entry, phase, token, client, backend| {
        try std.testing.expect(!entry.used);
        try std.testing.expect(server.pool.resolve(token) == null);
        const index: u32 = @intCast((token >> 1) & 0xffff);
        try std.testing.expectEqual(.stopping, server.slots[index].conn.reason);
        try std.testing.expectEqual(phase, server.slots[index].conn.closed_phase);
        try std.testing.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(client, linux.F.GETFD, 0)));
        if (backend >= 0) try std.testing.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(backend, linux.F.GETFD, 0)));
    }
    for (server.stages.entries) |entry| try std.testing.expect(!entry.used);
    try std.testing.expectEqual(@as(u32, 0), server.details.admission.staged);
    try std.testing.expect(server.details.admission.next_ms == null);
    try std.testing.expectEqual(@as(u32, 0), server.details.connecting);
    try std.testing.expectEqual(@as(u32, 0), server.details.prefix);
    try std.testing.expectEqual(@as(u64, 4), server.details.timings.staging.samples);
    try std.testing.expectEqual(@as(u64, 3), server.details.timings.staging.incomplete);
    try std.testing.expectEqual(@as(u64, 3), server.details.routes[0].selected);
    try std.testing.expectEqual(@as(u64, 0), server.details.routes[0].active);
    try std.testing.expectEqual(@as(u64, 1), server.details.routes[0].prefix_complete);
    var claims: [4]u32 = undefined;
    for (&claims) |*claim| claim.* = table.admit(config.listen, 1).admitted;
    for (claims) |claim| table.release(claim, .both);
    for (pipe_fds) |fd| if (fd >= 0) try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fcntl(fd, linux.F.GETFD, 0)));
    if (metrics.enabled) try std.testing.expectEqual(@as(u64, 8), server.io.metrics.get("close"));
    server.deinit();
    live = false;
    for (server_fds) |fd| try std.testing.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(fd, linux.F.GETFD, 0)));
    for (pipe_fds) |fd| if (fd >= 0) try std.testing.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(fd, linux.F.GETFD, 0)));
    if (metrics.enabled and relay_pipe.enabled) {
        try std.testing.expectEqual(@as(u64, 0), server.io.metrics.get("pipe_live"));
        try std.testing.expectEqual(@as(u64, 12), server.io.metrics.get("close"));
    }
}
