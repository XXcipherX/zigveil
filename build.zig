const std = @import("std");
const builtin = @import("builtin");

fn shortRevision(b: *std.Build) []const u8 {
    const commit = b.option([]const u8, "revision", "Full Git commit ID for builds without a checkout") orelse git: {
        // HEAD can change through refs, packed refs or a linked worktree. A
        // cached configure result cannot track everything Git reads here.
        b.graph.poisonCache();
        b.root.access(b.graph.io, ".git", .{}) catch return "unknown";
        const root = b.root.toString(b.allocator) catch @panic("OOM");
        switch (b.runFallible(&.{ "git", "rev-parse", "--verify", "HEAD" }, .{
            .cwd = .{ .path = root },
            .stderr_behavior = .ignore,
        })) {
            .success => |out| break :git std.mem.trim(u8, out, "\r\n"),
            else => return "unknown",
        }
    };
    if (commit.len != 40 and commit.len != 64) @panic("Expected a full Git commit ID");
    for (commit) |c| if (!std.ascii.isHex(c)) @panic("Invalid Git commit ID");
    return commit[0..8];
}

fn targetLabel(b: *std.Build, target: std.Build.ResolvedTarget) []const u8 {
    const cpu = target.result.cpu;
    const arch: []const u8 = switch (cpu.arch) {
        .x86_64 => "amd64",
        .aarch64 => "arm64",
        else => @tagName(cpu.arch),
    };
    const q = target.query;
    if (!q.cpu_features_add.isEmpty() or !q.cpu_features_sub.isEmpty()) return b.fmt("{s}-custom", .{arch});
    if (q.cpu_model == .native or q.isNativeCpu()) return b.fmt("{s}-native", .{arch});
    if (std.mem.eql(u8, cpu.model.name, std.Target.Cpu.Model.baseline(cpu.arch, target.result.os).name)) return arch;
    if (cpu.arch == .x86_64 and std.mem.eql(u8, cpu.model.name, "x86_64_v3")) return "amd64-v3";
    return b.fmt("{s}-{s}", .{ arch, cpu.model.name });
}

pub fn build(b: *std.Build) void {
    const required_zig = "0.17.1";
    if (!std.mem.eql(u8, builtin.zig_version_string, required_zig))
        @panic("Zigveil requires exactly Zig " ++ required_zig);
    const target = b.standardTargetOptions(.{ .default_target = .{ .cpu_model = .baseline } });
    if (target.result.os.tag != .linux) @panic("Zigveil supports Linux; use -Dtarget=x86_64-linux or -Dtarget=aarch64-linux");
    const optimize = b.standardOptimizeOption(.{});
    const tsan = b.option(bool, "tsan", "Enable ThreadSanitizer for explicit Linux concurrency checks") orelse false;
    const options = b.addOptions();
    options.addOption([]const u8, "revision", shortRevision(b));
    options.addOption([]const u8, "target_label", targetLabel(b, target));
    options.addOption(bool, "dataplane_metrics", b.option(bool, "dataplane_metrics", "Compile diagnostic dataplane counters (default false)") orelse false);
    options.addOption(bool, "relay_splice", b.option(bool, "relay_splice", "Enable bounded Linux splice relay (default true)") orelse true);
    const exe = b.addExecutable(.{
        .name = "zigveil",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = tsan,
        }),
    });
    exe.root_module.addOptions("build_options", options);
    exe.pie = true;
    b.installArtifact(exe);
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
            .sanitize_thread = tsan,
        }),
    });
    tests.root_module.addOptions("build_options", options);
    const run_tests = b.addRunArtifact(tests);
    // Reuse compiled artifacts, never a previous run's OS/lifecycle test result.
    run_tests.has_side_effects = true;
    b.step("test", "Run parser, pool and deterministic connection tests").dependOn(&run_tests.step);
    const fuzz = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/fuzz.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    fuzz.root_module.addOptions("build_options", options);
    const run_fuzz = b.addRunArtifact(fuzz);
    run_fuzz.has_side_effects = true;
    b.step("fuzz", "Run bounded parser corpus/mutation checks (no external tools)").dependOn(&run_fuzz.step);
    if (b.option(bool, "bench_tools", "Build optional native Linux benchmark tool") orelse false) {
        const tool = b.addExecutable(.{
            .name = "zigveil-bench",
            .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
        });
        tool.root_module.addCSourceFile(.{ .file = b.path("bench/native.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
        tool.pie = true;
        b.installArtifact(tool);
    }
}
