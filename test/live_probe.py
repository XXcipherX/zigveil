"""Read-only timing and TCP observations for the isolated live stream jobs."""
import json
import os
import signal
import socket
import struct
import time
from pathlib import Path


def tcp_info(data):
    # Linux include/uapi/linux/tcp.h, struct tcp_info. All runners are amd64.
    if len(data) < 236:
        raise RuntimeError(f"short TCP_INFO ({len(data)} bytes)")
    fields = {"rto_us": 8, "unacked": 24, "lost": 32, "rtt_us": 68,
              "rttvar_us": 72, "cwnd": 80, "total_retrans": 100, "notsent": 144,
              "snd_wnd": 228, "rcv_wnd": 232}
    result = {k: struct.unpack_from("=I", data, n)[0] for k, n in fields.items()}
    for key, offset in (("acked", 120), ("received", 128), ("busy_us", 168),
                        ("rwnd_us", 176), ("sndbuf_us", 184), ("retrans_bytes", 208)):
        result[key] = struct.unpack_from("=Q", data, offset)[0]
    return result


def relay_sockets(diag):
    # inet_diag_req_v2: established IPv4 TCP, request INET_DIAG_INFO.
    request = struct.pack("=IHHII4BI48x", 72, 20, 0x301, 1, 0,
                          socket.AF_INET, socket.IPPROTO_TCP, 2, 0, 2)
    diag.sendto(request, (0, 0))
    sockets = {}
    while True:
        packet = diag.recv(65536)
        pos = 0
        while pos < len(packet):
            size, kind = struct.unpack_from("=IH", packet, pos)
            if size < 16 or pos + size > len(packet) or kind == 2:
                raise RuntimeError("invalid SOCK_DIAG response")
            if kind == 3:  # NLMSG_DONE
                return sockets
            msg = packet[pos + 16:pos + size]
            pos += (size + 3) & ~3
            if kind != 20:
                continue
            local, remote = struct.unpack_from("!HH", msg, 4)
            if local != 8443 and remote != 9443:
                continue
            rx, tx = struct.unpack_from("=II", msg, 56)
            off = 72  # sizeof(struct inet_diag_msg)
            while off + 4 <= len(msg):
                length, attr = struct.unpack_from("=HH", msg, off)
                if length < 4 or off + length > len(msg):
                    raise RuntimeError("invalid inet_diag attribute")
                if attr == 2:
                    info = tcp_info(msg[off + 4:off + length])
                    sockets["front" if local == 8443 else "back"] = dict(info, recv_q=rx, send_q=tx)
                off += (length + 3) & ~3


def process_cpu(task):
    # /proc/PID/stat aggregates all threads, including exited threads.
    # After the parenthesized comm, fields 14/15 are at offsets 11/12.
    fields = (task / "stat").read_text().rsplit(")", 1)[1].split()
    return (int(fields[11]) + int(fields[12])) * 1_000_000_000 // os.sysconf("SC_CLK_TCK")


def observe(stop, start, proc, diag, origin, viewer, folder, metrics):
    quota = Path("/sys/fs/cgroup/cpu.stat")
    task = Path(f"/proc/{proc.pid}")
    next_signal = 0.5
    totals = {}
    peaks = {}
    initial = None
    both = 0
    peak_gap = 0
    previous = 0
    with (folder / "samples.jsonl").open("w") as out:
        while not stop.wait(0.1):
            t = time.monotonic() - start
            if t < 0:
                continue
            row = relay_sockets(diag)
            both += int("front" in row and "back" in row)
            for name, sock in (("origin", origin), ("viewer", viewer)):
                row[name] = tcp_info(sock.getsockopt(socket.IPPROTO_TCP, socket.TCP_INFO, 256))
            for side, info in row.items():
                totals[side] = info["total_retrans"]
                for field in ("rtt_us", "recv_q", "send_q", "notsent"):
                    if field in info:
                        key = f"{side}_{field}"
                        peaks[key] = max(peaks.get(key, 0), info[field])
            cpu = process_cpu(task)
            _, wait, slices = map(int, (task / "schedstat").read_text().split()[:3])
            if initial is None:
                initial = cpu, wait
            if quota.is_file():
                row["cgroup"] = {key: int(n) for key, n in
                                 (line.split() for line in quota.read_text().splitlines())
                                 if key in ("nr_throttled", "throttled_usec")}
            row.update(t=t, cpu_ns=cpu, leader_runqueue_ns=wait, leader_timeslices=slices,
                       rss_pages=int((task / "statm").read_text().split()[1]),
                       log_bytes=(folder / "relay.log").stat().st_size,
                       leader_wchan=(task / "wchan").read_text().strip())
            if metrics and t >= next_signal:
                proc.send_signal(signal.SIGUSR1)
                row["snapshot_requested"] = True
                next_signal = t + 1
            peak_gap = max(peak_gap, t - previous)
            previous = t
            print(json.dumps(row), file=out, flush=True)
    if not both:
        raise RuntimeError("missing relay TCP observations")
    return dict(retrans=totals, peaks=peaks, paired_samples=both,
                cpu_ms=round((cpu - initial[0]) / 1e6, 2),
                leader_runqueue_ms=round((wait - initial[1]) / 1e6, 2),
                max_probe_gap_ms=round(peak_gap * 1000, 1))
