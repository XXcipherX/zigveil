#!/usr/bin/env python3
"""Compare TCP relays on identical scheduled media and two independent links."""
import argparse
import contextlib
import json
import os
import random
import signal
import socket
import subprocess
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import integration as it
from live_probe import observe
from stream_pauses import check


FRONT = ("192.0.2.1", 8443)
BACK = ("198.51.100.2", 9443)
HELLO = it.hello()
CLOCK = time.monotonic
LOSS = {"loss01": "0.1%", "loss05": "0.5%", "loss1": "1%", "mixed": "0.5%"}
PORTS = ("viewer_in", "front_in", "back_in", "origin_in")


@contextlib.contextmanager
def network(name):
    with open("/proc/self/ns/net", "rb", buffering=0) as previous, \
            open(f"/run/netns/{name}", "rb", buffering=0) as target:
        os.setns(target.fileno(), os.CLONE_NEWNET)
        try:
            yield
        finally:
            os.setns(previous.fileno(), os.CLONE_NEWNET)


def tc(*args):
    subprocess.run(["tc", *args], check=True)


def path_delay(args, port, loss=None, op="add"):
    near = port in PORTS[:2]
    delay = ["delay", "20ms" if near else "55ms"]
    if args.profile in ("jitter", "mixed"):
        delay.append("5ms" if near else "30ms")
    if loss:
        delay += ["loss", "random", loss]
    tc("qdisc", op, "dev", port, "root", "handle", "1:", "netem", "limit", "1500",
       *delay, "seed", str(args.seed * 100 + PORTS.index(port)))
    if op == "add":
        # Preserve packet order despite netem's variable per-packet delays.
        tc("qdisc", "add", "dev", port, "parent", "1:1", "pfifo", "limit", "1500")


def rate(mbps, op="change"):
    tc("-n", "relay", "qdisc", op, "dev", "pfront_in", "root", "handle", "2:",
       "tbf", "rate", f"{mbps}mbit", "burst", "32kb", "limit", "512kb")


def stats():
    tc("-s", "qdisc", "show")
    tc("-n", "relay", "-s", "qdisc", "show", "dev", "pfront_in")


def disturb(args, start, stop):
    events = []
    windows = []
    if args.profile in LOSS:
        windows.extend([(40, 12, "back_in"), (110, 12, "viewer_in")])
    if args.profile in ("dip", "mixed"):
        windows.extend([(70, 5, "rate"), (145, 5, "rate")])
    for when, duration, leg in sorted(windows):
        event = dict(leg=leg, scheduled=when)
        for key, due in (("begin", when), ("end", when + duration)):
            if stop.wait(max(0, start + due - CLOCK())):
                return events
            if leg == "rate":
                rate(3 if key == "begin" else 18)
            else:
                path_delay(args, leg, LOSS[args.profile] if key == "begin" else None, "change")
            event[key] = CLOCK() - start
            print(f"Link {leg} {key} at {event[key]:.4f}s", flush=True)
            stats()
        events.append(event)
    return events


@contextlib.contextmanager
def relay(args):
    config = args.out / "relay.conf"
    if args.mode == "xray":
        # Xray occupies only the middle host and forwards the same opaque stream.
        config = args.out / "relay.json"
        inbound = dict(listen=FRONT[0], port=FRONT[1], protocol="dokodemo-door",
                       settings=dict(network="tcp", address=BACK[0], port=BACK[1]))
        config.write_text(json.dumps(dict(log=dict(loglevel="warning"), inbounds=[inbound],
                                          outbounds=[dict(protocol="freedom", settings={})])))
        command = [str(args.builds / "xray"), "run", "-c", str(config)]
    elif args.mode == "haproxy":
        config.write_text("""global
    nbthread 1
defaults
    mode tcp
    retries 0
    timeout connect 5s
    timeout client 90s
    timeout server 90s
listen stream
    bind 192.0.2.1:8443
    server origin 198.51.100.2:9443
""")
        command = ["haproxy", "-db", "-f", str(config)]
    else:
        config.write_text(json.dumps(dict(listen="192.0.2.1:8443", workers=1,
                                          relay_buffer_bytes=65536, log_format="json",
                                          routes=[dict(sni="example.com", backend="198.51.100.2:9443")])))
        command = [str(args.builds / args.mode / "bin/zigveil"), str(config)]
    config.chmod(0o644)
    log = args.out / "relay.log"
    with log.open("wb") as stream:
        with network("relay"):
            proc = subprocess.Popen(command, stdout=stream, stderr=stream, extra_groups=[],
                                    user=int(os.environ["SUDO_UID"]), group=int(os.environ["SUDO_GID"]))
        try:
            until = CLOCK() + 10
            while proc.poll() is None and CLOCK() < until:
                try:
                    if next(it.listening_inodes(proc.pid, FRONT[1]), None):
                        break
                except FileNotFoundError:
                    pass  # A transient startup descriptor closed during enumeration.
                time.sleep(0.02)
            else:
                raise RuntimeError(f"startup failed: {log.read_text()}")
            yield proc
            check(proc.poll() is None, log.read_text())
        finally:
            if proc.poll() is None:
                proc.send_signal(signal.SIGUSR1 if args.mode == "haproxy" else signal.SIGTERM)
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()
                    raise
    check(proc.returncode == 0, log.read_text())


def send_segments(sock, start, data, sizes, stop):
    sent = []
    for i, size in enumerate(sizes):
        if stop.wait(max(0, start + i - CLOCK())):
            return sent
        begin = CLOCK() - start
        sock.sendall(data[i:i + size])
        sent.append(dict(index=i, size=size, begin=begin, sent=CLOCK() - start))
    sock.shutdown(socket.SHUT_WR)
    return sent


def play(arrivals, reserve):
    # A full one-second segment is playable on arrival. Real stalls move
    # every subsequent deadline so the same deficit is not counted twice.
    startup = arrivals[reserve - 1]
    deadline = startup
    stalls = []
    for i, at in enumerate(arrivals):
        if at > deadline:
            stalls.append(dict(index=i, begin=deadline, end=at))
        deadline = max(at, deadline) + 1
    lengths = [x["end"] - x["begin"] for x in stalls]
    return dict(startup_s=round(startup, 4), count=len(stalls), total_s=round(sum(lengths), 4),
                max_s=round(max(lengths, default=0), 4), stalls=stalls)


def transfer(args, proc, diag, viewer, origin):
    rng = random.Random(args.seed)
    rates = list(range(4, 13)) * 20
    rng.shuffle(rates)
    sizes = [r * 125000 for r in rates]
    data = memoryview(rng.randbytes(max(sizes) + len(sizes)))
    stop = threading.Event()
    start = CLOCK() + 0.3
    metrics = args.mode.endswith("-metrics")
    arrivals, waits = [], []
    with ThreadPoolExecutor(max_workers=3) as pool:
        probe = pool.submit(observe, stop, start, proc, diag, origin, viewer, args.out, metrics)
        changes = pool.submit(disturb, args, start, stop)
        sender = pool.submit(send_segments, origin, start, data, sizes, stop)
        try:
            for i, size in enumerate(sizes):
                body = bytearray()
                longest = 0
                while len(body) < size:
                    before = CLOCK()
                    block = viewer.recv(min(65536, size - len(body)))
                    now = CLOCK()
                    check(block, f"early EOF in segment {i}")
                    longest = max(longest, now - max(before, start + i))
                    body.extend(block)
                arrivals.append(now - start)
                waits.append(longest)
                check(body == data[i:i + size], f"wrong segment {i}")
                for worker in (probe, changes, sender):
                    if worker.done():
                        worker.result()
        finally:
            stop.set()
        # The complete stream has been verified. Finish both directions without
        # requiring an intermediary to forward a half-close before its peer.
        viewer.shutdown(socket.SHUT_WR)
        check(viewer.recv(1) == b"", "unexpected extra data")
        check(origin.recv(1) == b"", "unexpected upload")
    rows, events, observed = sender.result(), changes.result(), probe.result()
    check(len(rows) == len(sizes), "incomplete send")
    for row, at in zip(rows, arrivals, strict=True):
        row.update(arrival=at, lag=at - row["index"], max_wait_s=waits[row["index"]])
    # Time after link restoration until three consecutive segments are on
    # schedule. Censor at the next disturbance rather than mixing two events.
    for index, event in enumerate(events):
        end = event["end"]
        limit = events[index + 1]["begin"] if index + 1 < len(events) else float("inf")
        event["recovered_s"] = next((round(arrivals[i] - end, 3) for i in range(len(rows) - 2)
                                     if i >= end and arrivals[i + 2] < limit and
                                     all(r["lag"] <= 1 for r in rows[i:i + 3])), None)
    players = {n: play(arrivals, n) for n in (1, 2, 4)}
    result = dict(profile=args.profile, seed=args.seed, mode=args.mode, pair=args.pair,
                  segments=len(rows),
                  payload=sum(sizes), events=events, **observed,
                  max_wait_ms=round(max(waits) * 1000, 2),
                  max_lag_s=round(max(r["lag"] for r in rows), 4),
                  max_send_late_s=round(max(r["begin"] - r["index"] for r in rows), 4),
                  late=sum(r["lag"] > 1 for r in rows))
    (args.out / "timeline.json").write_text(json.dumps(dict(**result, rows=rows, players=players)))
    result["players"] = {n: {k: v for k, v in p.items() if k != "stalls"} for n, p in players.items()}
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--builds", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--seed", type=int, required=True)
    parser.add_argument("--profile", choices=["clean", "jitter", "dip", *LOSS], required=True)
    parser.add_argument("--pair", type=int, choices=(0, 1, 2), default=0)
    parser.add_argument("--mode", choices=["xray", "haproxy", "splice", "buffered", "splice-metrics",
                                            "buffered-metrics"], required=True)
    args = parser.parse_args()
    args.out.mkdir()
    args.out.chmod(0o755)
    for port in PORTS:
        path_delay(args, port)
    rate(18, "add")
    stats()
    # Socket creation fixes the namespace. Switch only before starting threads.
    with contextlib.ExitStack() as stack:
        with network("origin"):
            listener = stack.enter_context(socket.socket())
            listener.bind(BACK)
            listener.listen(1)
            listener.settimeout(10)
        with network("viewer"):
            viewer = stack.enter_context(socket.socket())
        with network("relay"):
            diag = stack.enter_context(socket.socket(socket.AF_NETLINK, socket.SOCK_RAW, 4))
            diag.settimeout(3)
        with relay(args) as proc:
            viewer.settimeout(60)
            viewer.connect(FRONT)
            viewer.sendall(HELLO)
            origin = stack.enter_context(listener.accept()[0])
            origin.settimeout(60)
            check(it.exact(origin, len(HELLO)) == HELLO, "incorrect forwarded hello")
            result = transfer(args, proc, diag, viewer, origin)
    stats()
    if args.mode not in ("haproxy", "xray"):
        records = [json.loads(line) for line in (args.out / "relay.log").read_text().splitlines()
                   if line.startswith("{")]
        counts = [row for row in records if row["event"] == "stats"][-1]
        check(counts["bytes_backend_to_client"] == result["payload"] and
              counts["bytes_client_to_backend"] == len(HELLO) and
              counts["accepted"] == counts["closed"] == counts["routed"] == 1 and
              counts["timeouts"] == counts["io_errors"] == counts["rejected"] == 0, counts)
        if args.mode.endswith("-metrics"):
            snapshots = [row for row in records if row["event"] == "dataplane"]
            last = snapshots[-1]
            if args.mode == "buffered-metrics":
                check(last["splice_write_bytes"] == 0, last)
            result["observed_splice"] = last["splice_write_bytes"] > 0
            result["samples_dataplane"] = len(snapshots)
            result["counters"] = {k: last[k] for k in (
                "pump_write_again", "pump_byte_budget", "pump_call_budget", "read_paused",
                "pipe_spills", "pipe_spill_bytes", "splice_write_bytes", "drive_no_progress")}
    print("LIVE " + json.dumps(result), flush=True)


if __name__ == "__main__":
    main()
