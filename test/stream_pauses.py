#!/usr/bin/env python3
"""Compare downstream burst delivery on a single clock with production binaries."""
import argparse
import contextlib
import json
import math
import os
import random
import socket
import statistics
import time
from pathlib import Path

import integration as it


# Each phase gets a fresh connection so backlog cannot bias the next size.
# name, count, bytes, period (s), reader pause (s), requested client SO_RCVBUF
MIB = 1024 * 1024
PHASES = [
    ("256k", 80, MIB // 4, 0.25, 0, MIB),
    ("1m", 20, MIB, 1, 0, MIB),
    ("4m", 5, 4 * MIB, 4, 0, MIB),
    ("pressure", 6, 4 * MIB, 2, 0.20, 65536),
]
DATA = memoryview(random.Random(97).randbytes(max(p[2] + p[1] for p in PHASES)))
HELLO = it.hello()
CLOCK = time.monotonic


def check(ok, detail):
    if not ok:
        raise AssertionError(detail)


def pipe_fds(proxy):
    return sum(os.readlink(fd).startswith("pipe:[")
               for fd in Path(f"/proc/{proxy.process.pid}/fd").iterdir())


def receive(sock, sent, case):
    phase, count, size, period, pause, _ = case
    rows = []
    previous = None
    for i in range(count):
        body = bytearray()
        longest_wait = longest_gap = 0.0
        while len(body) < size:
            before = CLOCK()
            chunk = sock.recv(min(size - len(body), 65536))
            now = CLOCK()
            check(chunk, f"early EOF in burst {i} at {len(body)}")
            # The sender publishes its start before sendall. Exclude source
            # silence and intentional client sleeps from the blocked-read time.
            started = sent[i]["started"]
            longest_wait = max(longest_wait, now - max(before, started))
            if previous is not None:
                longest_gap = max(longest_gap, now - previous)
            previous = now
            if not body:
                first = now
                if pause:
                    time.sleep(pause)
            body.extend(chunk)
        check(body == DATA[i:i + size], f"wrong bytes in burst {i}")
        rows.append(dict(phase=phase, burst=i, bytes=size, first_ms=(first - started) * 1000,
                         completion_ms=(now - started) * 1000, wait_ms=longest_wait * 1000,
                         raw_gap_ms=longest_gap * 1000,
                         scheduled_ms=(now - sent[i]["due"]) * 1000,
                         overdue_ms=max(0, now - (sent[i]["due"] + period)) * 1000,
                         late=now > sent[i]["due"] + period))
    return rows


def run(label, binary, case, ring=65536, probe=None, lab=None):
    _, count, size, period, _, rcvbuf = case
    sent = []
    source = []
    extra = 0

    def stream(sock):
        sock.settimeout(90)
        check(it.exact(sock, len(HELLO)) == HELLO, "wrong ClientHello")
        due = CLOCK() + 0.1
        if probe:
            source.append((sock, due))
        for i in range(count):
            time.sleep(max(0, due - CLOCK()))
            record = dict(due=due, started=CLOCK())
            sent.append(record)
            sock.sendall(DATA[i:i + size])
            record["send_ms"] = (CLOCK() - record["started"]) * 1000
            due += period
        sock.shutdown(socket.SHUT_WR)
        check(sock.recv(1) == b"", "unexpected upload")

    with it.Origin(stream) as origin:
        if binary:
            it.BINARY = binary
        daemon = (it.Daemon(origin.address, workers=1, relay_buffer_bytes=ring,
                            stats_interval_ms=30000, **(lab or {})) if binary else contextlib.nullcontext())
        with daemon as proxy:
            initial = pipe_fds(proxy) if proxy else 0
            with socket.socket() as client:
                client.settimeout(90)
                if rcvbuf is not None:
                    client.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, rcvbuf)
                # The isolated qdisc caps packets to this address only.
                client.bind(("127.0.0.2", 0))
                client.connect(("127.0.0.1", proxy.port if proxy else origin.port))
                actual_rcvbuf = client.getsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF)
                client.sendall(HELLO)
                observer = probe.observe(client, source) if probe else contextlib.nullcontext()
                with observer:
                    rows = receive(client, sent, case)
                client.shutdown(socket.SHUT_WR)
                check(client.recv(1) == b"", "trailing bytes")
            if proxy:
                proxy.wait_for(lambda: proxy.snapshot()["active"] == 0)
                counts = proxy.snapshot()
                check(counts["closed"] == 1 and counts["io_errors"] == counts["timeouts"] == 0, counts)
                check(counts["bytes_backend_to_client"] == sum(r["bytes"] for r in rows), counts)
                check(counts["bytes_client_to_backend"] == len(HELLO), counts)
                # Only the download can qualify. The owner retains both pipes after FIN.
                extra = pipe_fds(proxy) - initial
                eligible = label == "splice" and ring >= 16384
                check(extra == (4 if eligible else 0), f"{label}: extra pipe fds {extra}")
                if lab is not None:
                    setup = {}
                    for line in proxy.logs().splitlines():
                        if line.startswith("LAB "):
                            _, key, value = line.split()
                            check(key not in setup and int(value) > 0, line)
                            setup[key] = int(value)
                    check(set(setup) == {"backend_rcvbuf", "client_sndbuf"}, setup)
                    rows[0]["socket_setup"] = setup
                if probe:
                    probe.metrics = [e for e in proxy.events() if e.get("event") == "dataplane"][-1]
    for row, record in zip(rows, sent, strict=True):
        row.update(pipe_fds=extra, send_ms=record["send_ms"],
                   source_late_ms=(record["started"] - record["due"]) * 1000)
    return rows, actual_rcvbuf


def summarize(rows):
    maxima = {f"max_{key}": round(max(r[key] for r in rows), 3)
              for key in ("wait_ms", "raw_gap_ms", "first_ms", "completion_ms", "send_ms",
                          "source_late_ms", "scheduled_ms", "overdue_ms")}
    stats = dict(**maxima, late=sum(r["late"] for r in rows), bursts=len(rows))
    for key in ("wait_ms", "first_ms", "completion_ms", "scheduled_ms"):
        values = sorted(r[key] for r in rows)
        stats[f"median_{key}"] = round(statistics.median(values), 3)
        stats[f"p95_{key}"] = round(values[math.ceil(0.95 * len(values)) - 1], 3)
        stats[f"p99_{key}"] = round(values[math.ceil(0.99 * len(values)) - 1], 3)
    return stats


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--splice", required=True)
    parser.add_argument("--buffered", required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    with args.output.open("w") as out:
        for case in PHASES:
            phase, _, _, period, pause, _ = case
            for index, label in enumerate(("direct", "splice", "buffered", "buffered", "splice")):
                print(f"Starting {phase} {index} {label}", flush=True)
                rows, actual = run(label, getattr(args, label, None), case)
                meta = dict(profile=args.output.stem, run=index, mode=label, rcvbuf=actual,
                            period_ms=period * 1000, reader_pause_ms=pause * 1000)
                for row in rows:
                    print(json.dumps(dict(**meta, **row)), file=out)
                out.flush()
                print("STREAM " + json.dumps(dict(**meta, phase=phase, **summarize(rows))), flush=True)


if __name__ == "__main__":
    main()
