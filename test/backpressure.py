#!/usr/bin/env python3
"""Pair fast runs, then observe TCP and relay queues in separate replays."""
import argparse
import contextlib
import fcntl
import json
import socket
import statistics
import struct
import termios
import threading
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import integration as it
import stream_pauses as stream


RINGS = (4096, 8192, 16384, 32768, 65536)
COUNTERS = ("ring_full", "ring_drained", "read_paused", "pump_buffer_full",
            "pump_write_again", "partial_sends", "pipe_spills", "pipe_spill_bytes",
            "shared_pipe_capacity", "splice_write_bytes", "pipe_fallbacks")


class Probe:
    def __init__(self):
        self.samples = []
        self.metrics = {}

    @contextlib.contextmanager
    def observe(self, client, source):
        stop = threading.Event()

        def sample():
            while not stop.wait(0.025):
                if not source:
                    continue
                origin, due = source[0]
                elapsed = stream.CLOCK() - due
                if elapsed < 0:
                    continue
                # Linux UAPI struct tcp_info (include/uapi/linux/tcp.h).
                # These are scaled window sizes in bytes, independent of SO_RCVBUF.
                up = origin.getsockopt(socket.IPPROTO_TCP, socket.TCP_INFO, 256)
                down = client.getsockopt(socket.IPPROTO_TCP, socket.TCP_INFO, 256)
                stream.check(min(len(up), len(down)) >= 236, "TCP_INFO lacks tcpi_rcv_wnd")
                busy, rwnd, sndbuf = struct.unpack_from("=QQQ", up, 168)
                pending = fcntl.ioctl(client, termios.FIONREAD, bytes(4))
                self.samples.append(dict(
                    ms=round(elapsed * 1000, 3),
                    origin_snd_wnd=struct.unpack_from("=I", up, 228)[0],
                    origin_notsent=struct.unpack_from("=I", up, 144)[0],
                    origin_busy_us=busy, origin_rwnd_limited_us=rwnd,
                    origin_sndbuf_limited_us=sndbuf,
                    client_rcv_wnd=struct.unpack_from("=I", down, 232)[0],
                    client_rcvbuf=client.getsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF),
                    client_unread=struct.unpack("=I", pending)[0]))

        with ThreadPoolExecutor(max_workers=1) as pool:
            future = pool.submit(sample)
            try:
                yield
            finally:
                stop.set()
                future.result()
        stream.check(self.samples, "no TCP window samples")

    def summary(self):
        result = {k: self.metrics[k] for k in COUNTERS if k in self.metrics}
        for field in ("origin_snd_wnd", "client_rcv_wnd"):
            values = [s[field] for s in self.samples]
            result[field] = dict(min=min(values), median=statistics.median(values),
                                 max=max(values), zeros=values.count(0))
        result.update(samples=len(self.samples),
                      max_unread=max(s["client_unread"] for s in self.samples),
                      max_notsent=max(s["origin_notsent"] for s in self.samples),
                      origin_sndbuf_ms=self.samples[-1]["origin_sndbuf_limited_us"] / 1000,
                      origin_rwnd_ms=self.samples[-1]["origin_rwnd_limited_us"] / 1000)
        return result


def trials(buffers):
    yield 0, "direct", 0, None
    if buffers:
        # Keep both the unmodified binary and a no-tuning lab control.
        variants = [("splice", 65536, None), ("buffered", 65536, None)]
        for ring in (65536, 131072, 262144):
            variants.append(("buffered", ring, dict(lab_rcvbuf=0, lab_sndbuf=0)))
            for rx, tx in ((0, 0), (stream.MIB, 0), (0, stream.MIB), (stream.MIB, stream.MIB)):
                variants.append(("splice", ring, dict(lab_rcvbuf=rx, lab_sndbuf=tx)))
        for repeat, order in enumerate((variants, reversed(variants)), 1):
            for mode, ring, lab in order:
                yield repeat, mode, ring, lab
        return
    for repeat, rings in enumerate((RINGS, reversed(RINGS)), 1):
        for ring in rings:
            modes = ("splice", "buffered")
            for mode in (modes if repeat == 1 else reversed(modes)):
                yield repeat, mode, ring, None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--builds", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--buffers", action="store_true", help="compare temporary socket and ring variants")
    parser.add_argument("--receiver", choices=("limited", "auto"))
    parser.add_argument("--pause-ms", type=int, choices=(0, 200))
    args = parser.parse_args()
    receivers = (None, 65536) if args.buffers else (65536, stream.MIB, None)
    if args.receiver is not None:
        receivers = (65536,) if args.receiver == "limited" else (None,)
    pauses = (0, 0.2) if args.pause_ms is None else (args.pause_ms / 1000,)
    with args.output.open("w") as out:
        for diagnostic in (False, True):
            for rcvbuf in receivers:
                for pause in pauses:
                    case = ("pressure", 3, 4 * stream.MIB, 2, pause, rcvbuf)
                    for repeat, mode, ring, lab in trials(args.buffers):
                        if diagnostic and repeat == 2:
                            continue
                        build = "metrics" if diagnostic else "fast"
                        folder = args.builds / ("lab" if lab is not None else ".")
                        binary = None if mode == "direct" else str(folder / build / mode / "bin/zigveil")
                        it.DIAGNOSTICS = diagnostic
                        probe = Probe() if diagnostic else None
                        meta = dict(profile=args.output.stem, build=build, repeat=repeat, mode=mode,
                                    ring=ring, requested_rcvbuf=rcvbuf, pause_ms=int(pause * 1000))
                        if args.buffers:
                            meta.update(lab=lab)
                        print("Starting", meta, flush=True)
                        rows, actual = stream.run(mode, binary, case, ring, probe, lab)
                        meta.update(initial_rcvbuf=actual, pipe_fds=rows[0]["pipe_fds"])
                        if lab is not None:
                            meta.update(socket_setup=rows[0]["socket_setup"])
                        # Last completion relative to the first scheduled burst includes backlog.
                        duration = (len(rows) - 1) * case[3] + rows[-1]["scheduled_ms"] / 1000
                        result = dict(**meta, goodput_mbps=round(8 * case[1] * case[2] / duration / 1e6, 3),
                                      **stream.summarize(rows))
                        raw = dict(**result, bursts_raw=rows)
                        if probe:
                            result.update(probe.summary())
                            if args.buffers and mode == "splice":
                                stream.check(result["shared_pipe_capacity"] == ring and
                                             result["splice_write_bytes"] > 0, result)
                            raw.update(tcp=probe.samples, dataplane=probe.metrics)
                        print(json.dumps(raw), file=out, flush=True)
                        print("PRESSURE " + json.dumps(result), flush=True)


if __name__ == "__main__":
    main()
