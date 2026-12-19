"""Branch-only paired loopback experiment. Run one workload per Actions job."""
import ctypes
import json
import os
from pathlib import Path
import sys
import time
import traceback

import ci
import collect

ROOT = Path(os.environ["RUNNER_TEMP"])
OUT = ROOT / "comparison"
NATIVE = "zig-out/bin/zigveil-bench"
SECONDS = 10
WARMUP = 2


def cpu_clock(pid):
    # Process CPU time includes user and kernel work across all threads, even
    # when the Go runtime creates or retires threads during a trial.
    clock = ctypes.c_int()
    error = ctypes.CDLL(None).clock_getcpuclockid(pid, ctypes.byref(clock))
    if error:
        raise OSError(error, os.strerror(error))
    return clock.value


def snapshot(actors, clocks):
    values = {}
    for name, process in actors.items():
        cpu = time.clock_gettime_ns(clocks[name])
        wall = time.monotonic_ns()
        info = collect.read_status(Path(f"/proc/{process.pid}"))
        values[name] = dict(cpu_ns=cpu, wall_ns=wall, threads=int(info["Threads"]),
                            rss_kib=int(info["VmRSS"].split()[0]), hwm_kib=int(info["VmHWM"].split()[0]))
    return values


def relay(kind, cpus, origin_port, directory, log):
    port = ci.free_port()
    path = directory / "config.json"
    n = len(cpus)
    env = os.environ.copy()
    if kind == "zigveil":
        config = dict(listen=f"127.0.0.1:{port}", workers=n, max_connections=2048, max_handshakes=64,
                      relay_buffer_bytes=65536, idle_timeout_ms=0, stats_interval_ms=0, log_level="none",
                      routes=[dict(sni="example.com", backend=f"127.0.0.1:{origin_port}")])
        command = ["zig-out/bin/zigveil", str(path)]
    else:
        inbound = dict(listen="127.0.0.1", port=port, protocol="dokodemo-door",
                       settings=dict(network="tcp", address="127.0.0.1", port=origin_port))
        config = dict(log=dict(loglevel="warning"), inbounds=[inbound],
                      outbounds=[dict(protocol="freedom", settings={})])
        command = [str(ROOT / "xray"), "run", "-c", str(path)]
        env["GOMAXPROCS"] = str(n)
    path.write_text(json.dumps(config, indent=2))
    return port, ci.spawn(command, cpus, stdout=log, stderr=log, env=env)


def metrics(result, window, before, end, drained, peaks, count):
    tx, rx = result["bytes_client_to_backend"], result["bytes_backend_to_client"]
    if not (result["valid"] and result["completed_streams"] == count and
            tx == rx == window["tx"] and 0 < window["rx"] <= tx):
        raise ValueError("incomplete or inconsistent echo totals")
    seconds = (window["end_ns"] - window["start_ns"]) / 1e9
    row = dict(seconds=seconds, drain_s=result["seconds"] - seconds,
               echo_gbps=window["rx"] * 8e-9 / seconds,
               forwarded_gbps=2 * window["rx"] * 8e-9 / seconds,
               outstanding_fraction=1 - window["rx"] / tx)
    for name, start in before.items():
        cpu = end[name]["cpu_ns"] - start["cpu_ns"]
        row[name + "_cores"] = cpu / (end[name]["wall_ns"] - start["wall_ns"])
    if "relay" in before:
        # Match all bytes to CPU through verified drain. Also expose the
        # active-window cost separately so teardown effects are visible.
        start = before["relay"]["cpu_ns"]
        row.update(cpu_s_per_gib=(drained["relay"]["cpu_ns"] - start) * 1e-9 * 2**30 / (tx + rx),
                   window_cpu_s_per_gib=(end["relay"]["cpu_ns"] - start) * 1e-9 * 2**30 / (2 * window["rx"]),
                   warm_rss_mib=before["relay"]["rss_kib"] / 1024,
                   peak_rss_mib=peaks["relay"] / 2**20, hwm_mib=drained["relay"]["hwm_kib"] / 1024)
    if result["mode"] == "latency":
        bins = result["rtt_us_counts"]
        total = sum(samples for _, samples in bins)
        # A partial reply at the window boundary contributes at most 63 bytes per stream.
        if not 0 <= window["rx"] - total * 64 <= 63 * count or total < 10000:
            raise ValueError(f"invalid or insufficient RTT sample count {total}")
        row.update(samples=total, rps=total / seconds)
        for permille in (500, 990, 999):
            cumulative = 0
            for us, samples in bins:
                cumulative += samples
                if cumulative * 1000 >= permille * total:
                    if us == result["overflow_us"]:
                        raise ValueError("RTT percentile overflow")
                    row[f"p{permille / 10:g}_us"] = us
                    break
    return row


def trial(directory, mode, count, kind, mask, peers):
    actors, peaks = {}, {}
    client = None
    with (directory / "origin.log").open("wb") as origin_log, (directory / "relay.log").open("wb") as log:
        try:
            port = ci.free_port()
            actors["origin"] = ci.spawn([NATIVE, "serve", "--port", str(port), "--echo-io", "buffered"],
                                        peers["origin"], stdout=origin_log, stderr=origin_log)
            ci.wait_for_listener(actors["origin"], port)
            if mask:
                port, actors["relay"] = relay(kind, mask, port, directory, log)
                ci.wait_for_listener(actors["relay"], port, len(mask) if kind == "zigveil" else 1)
            command = [NATIVE, "run", "--port", str(port), "--mode", mode, "--concurrency", str(count),
                       "--warmup", str(WARMUP), "--duration", str(SECONDS), "--drain-timeout", "30"]
            client = ci.Workload(directory, "generator", command, peers["generator"])
            actors["generator"] = client.process
            client.event("ready", 90)
            clocks = {k: cpu_clock(p.pid) for k, p in actors.items()}
            before = snapshot(actors, clocks)
            client.send("go")
            window = client.event("window", SECONDS + 10, actors, peaks)
            end = snapshot(actors, clocks)
            client.send("ack")
            client.event("drained", 35)
            drained = snapshot(actors, clocks)
            client.send("finish")
            result = client.result()
            raw = dict(before=before, window=window, end=end, drained=drained, peaks=peaks, command=command)
            (directory / "samples.json").write_text(json.dumps(raw, indent=2))
            if client.process.returncode or any(p.poll() is not None for k, p in actors.items() if k != "generator"):
                raise RuntimeError("unexpected process exit")
            return metrics(result, window, before, end, drained, peaks, count)
        finally:
            if client:
                client.close()
            ci.stop(actors.get("relay"))
            ci.stop(actors.get("origin"))


def main(mode, count):
    cpus = sorted(os.sched_getaffinity(0))
    topology = collect.cpu_topology(cpus)
    first = {}
    for cpu in cpus:
        info = topology[str(cpu)]
        first.setdefault((info["physical_package_id"], info["core_id"]), cpu)
    cpus.sort(key=lambda cpu: cpu not in first.values())
    if len(cpus) < 2:
        raise RuntimeError("need at least two logical CPUs")
    peers = dict(origin=cpus[-2], generator=cpus[-1])
    widths = [n for n in (1, 2, 4) if n <= len(cpus)]
    setup = dict(cpus=cpus, topology=topology, peers=peers, widths=widths, mode=mode, concurrency=count,
                 sha=os.environ["GITHUB_SHA"], xray=os.environ["XRAY_TAG"], warmup=WARMUP, seconds=SECONDS)
    print("HOST", json.dumps(setup), flush=True)
    (OUT / "setup.json").write_text(json.dumps(setup, indent=2))
    failed = False
    for repeat in range(4):
        order = ["zigveil", "xray"] if repeat in (0, 3) else ["xray", "zigveil"]
        sizes = widths if repeat % 2 == 0 else widths[::-1]
        cases = [(kind, n) for n in sizes for kind in order]
        cases.insert(0 if repeat % 2 == 0 else len(cases), ("direct", 0))
        for kind, n in cases:
            mask = cpus[:n]
            directory = OUT / f"{repeat + 1}-{kind}-{n}"
            directory.mkdir()
            row = dict(mode=mode, concurrency=count, repeat=repeat + 1, kind=kind, cpus=n,
                       affinity=mask, shared=sorted(set(mask).intersection(peers.values())))
            try:
                row.update(trial(directory, mode, count, kind, mask, peers))
            except Exception:
                failed = True
                row["error"] = traceback.format_exc()
                traceback.print_exc()
            with (OUT / "results.jsonl").open("a") as out:
                print(json.dumps(row), file=out)
            print("PERF", json.dumps(row), flush=True)
    return int(failed)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1], int(sys.argv[2])))
