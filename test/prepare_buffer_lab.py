#!/usr/bin/env python3
"""Build input for the branch-only socket experiment. Never edit the checkout."""
import os
import shutil
from pathlib import Path


def replace(path, anchor, replacement):
    text = path.read_text()
    if text.count(anchor) != 1:
        raise RuntimeError(f"unexpected {path.name} layout at {anchor!r}")
    path.write_text(text.replace(anchor, replacement))


def main():
    root = Path(__file__).resolve().parents[1]
    lab = Path(os.environ["RUNNER_TEMP"]).resolve() / "buffer-lab"
    if os.environ.get("GITHUB_ACTIONS") != "true" or lab.is_relative_to(root):
        raise RuntimeError("expected an isolated Actions temporary directory")
    lab.mkdir()
    shutil.copyfile(root / "build.zig", lab / "build.zig")
    src = lab / "src"
    shutil.copytree(root / "src", src)

    config = src / "config.zig"
    replace(config, "n > 65536 or n &", "n > 262144 or n &")
    replace(config, "relay_buffer_bytes: u32 = 65536,", """relay_buffer_bytes: u32 = 65536,
    lab_rcvbuf: i32 = 0,
    lab_sndbuf: i32 = 0,""")

    server = src / "server.zig"
    replace(server, "var io: net.Io = .{ .tcp_keepalive = raw.tcp_keepalive,",
            "var io: net.Io = .{ .lab_rcvbuf = raw.lab_rcvbuf, .tcp_keepalive = raw.tcp_keepalive,")
    accept = "switch (self.io.configureSocket(fd)) {"
    replace(server, accept, """net.labBuffer(fd, linux.SO.SNDBUF, self.config.raw.value.lab_sndbuf, "client_sndbuf");
            """ + accept)

    io = src / "linux_io.zig"
    replace(io, "pub const Io = struct {", """pub const Io = struct {
    lab_rcvbuf: i32 = 0,""")
    connect = 'self.metrics.add("connect", 1);'
    replace(io, connect, """labBuffer(fd, linux.SO.RCVBUF, self.lab_rcvbuf, "backend_rcvbuf");
        """ + connect)
    with io.open("a") as out:
        out.write(r'''
pub fn labBuffer(fd: i32, name: u32, requested: i32, comptime label: []const u8) void {
    if (requested != 0) option(fd, linux.SOL.SOCKET, name, requested) catch @panic("lab setsockopt");
    var actual: i32 = 0;
    var len: linux.socklen_t = @sizeOf(i32);
    if (linux.errno(linux.getsockopt(fd, linux.SOL.SOCKET, name, @ptrCast(&actual), &len)) != .SUCCESS or
        len != @sizeOf(i32) or actual <= 0) @panic("lab getsockopt");
    print("LAB " ++ label ++ " {d}\n", .{actual});
}
''')


if __name__ == "__main__":
    main()
