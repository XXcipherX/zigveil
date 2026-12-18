#!/usr/bin/env python3
"""Compare downstream burst delivery on a single clock with production binaries."""
import argparse
import contextlib
import json
import math
import os
import random
import socket
import time
from pathlib import Path

import integration as it


# (phase, burst count, bytes per burst, period in seconds, deliberate reader pause)
PHASES = [("paced", 120, 256 * 1024, 0.25, 0), ("pressure", 15, 4 * 1024 * 1024, 2, 0.20)]
SCHEDULE = [(name, size, period, pause) for name, count, size, period, pause in PHASES
            for _ in range(count)]
DATA = memoryview(random.Random(97).randbytes(max(s[1] for s in SCHEDULE) + len(SCHEDULE)))
HELLO = it.hello()
CLOCK = time.monotonic


def check(ok, detail):
    if not ok:
        raise AssertionError(detail)


def pipe_fds(proxy):
    return sum(os.readlink(fd).startswith("pipe:[")
               for fd in Path(f"/proc/{proxy.process.pid}/fd").iterdir())


def receive(sock, sent):
    rows = []
    previous = None
    for i, (phase, size, period, pause) in enumerate(SCHEDULE):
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
                         late=now > sent[i]["due"] + period))
    return rows


def run(label, binary):
    sent = []

    def stream(sock):
        sock.settimeout(10)
        check(it.exact(sock, len(HELLO)) == HELLO, "wrong ClientHello")
        due = CLOCK() + 0.1
        for i, (_, size, period, _) in enumerate(SCHEDULE):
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
        daemon = (it.Daemon(origin.address, workers=1, relay_buffer_bytes=65536,
                            stats_interval_ms=30000) if binary else contextlib.nullcontext())
        with daemon as proxy:
            initial = pipe_fds(proxy) if proxy else 0
            with socket.socket() as client:
                client.settimeout(10)
                client.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 65536)
                client.connect(("127.0.0.1", proxy.port if proxy else origin.port))
                client.sendall(HELLO)
                rows = receive(client, sent)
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
                check(extra == (4 if label == "splice" else 0), f"{label}: extra pipe fds {extra}")
    for row, record in zip(rows, sent, strict=True):
        row.update(send_ms=record["send_ms"],
                   source_late_ms=(record["started"] - record["due"]) * 1000)
    return rows


def summarize(rows):
    waits = sorted(r["wait_ms"] for r in rows)
    maxima = {f"max_{key}": round(max(r[key] for r in rows), 3)
              for key in ("wait_ms", "raw_gap_ms", "first_ms", "completion_ms", "send_ms", "source_late_ms")}
    return dict(**maxima, p99_wait_ms=round(waits[math.ceil(0.99 * len(waits)) - 1], 3),
                late=sum(r["late"] for r in rows), bursts=len(rows),
                stalls=sum(max(r["wait_ms"], r["first_ms"]) >= 2000 for r in rows))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--splice", required=True)
    parser.add_argument("--buffered", required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    failures = []
    with args.output.open("w") as out:
        for index, label in enumerate(("direct", "splice", "buffered", "buffered", "splice")):
            print(f"Starting {index} {label}", flush=True)
            rows = run(label, getattr(args, label, None))
            for row in rows:
                print(json.dumps(dict(run=index, mode=label, **row)), file=out)
            out.flush()
            for phase, *_ in PHASES:
                stats = summarize([r for r in rows if r["phase"] == phase])
                result = dict(profile=args.output.stem, run=index, mode=label, phase=phase, **stats)
                print("STREAM " + json.dumps(result), flush=True)
                if stats["stalls"]:
                    failures.append(result)
    check(not failures, failures)


if __name__ == "__main__":
    main()
