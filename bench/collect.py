#!/usr/bin/env python3
"""Sample Linux /proc for one or more externally launched proxy processes."""
import argparse
import json
import os
import platform
import time
from pathlib import Path

MAX_CPU_WINDOW_RELATIVE_UNCERTAINTY = .01


def cpu_topology(cpus):
    topology = {}
    for cpu in cpus:
        values = {}
        for name in ("physical_package_id", "core_id", "thread_siblings_list"):
            try:
                values[name] = Path(f"/sys/devices/system/cpu/cpu{cpu}/topology/{name}").read_text().strip()
            except OSError:
                values[name] = None
        topology[str(cpu)] = values
    return topology


def read_status(root):
    return dict(line.split(":", 1) for line in (root / "status").read_text().splitlines())


def task_counters(root, status):
    # /proc/PID/schedstat is only the leader. Include the controller exactly
    # once, and never combine a partial task scan with process-wide stat ticks.
    count = int(status["Threads"])
    tasks = [root] if count == 1 else sorted((root / "task").iterdir())
    if len(tasks) != count:
        raise ValueError("thread count changed during CPU sampling")
    runtimes = {}
    queue = slices = voluntary = involuntary = migrations = 0
    for task in tasks:
        current = status if count == 1 else read_status(task)
        voluntary += int(current["voluntary_ctxt_switches"])
        involuntary += int(current["nonvoluntary_ctxt_switches"])
        try:
            sched = dict(line.split(":", 1) for line in (task / "sched").read_text().splitlines() if ":" in line)
            if migrations is not None:
                migrations += int({k.strip(): v for k, v in sched.items()}["se.nr_migrations"])
        except (OSError, KeyError, ValueError):
            migrations = None
        try:
            runtime, waiting, switches = map(int, (task / "schedstat").read_text().split()[:3])
            runtimes[task.name] = runtime
            queue += waiting
            slices += switches
        except (OSError, ValueError):
            pass
    complete = len(runtimes) == count
    return dict(tids=[task.name for task in tasks], task_runtime_ns=runtimes if complete else None,
                runtime_ns=sum(runtimes.values()) if complete else None,
                runqueue_ns=queue if complete else None, timeslices=slices if complete else None,
                cpu_migrations=migrations, voluntary_switches=voluntary, involuntary_switches=involuntary)


def snapshot(pid):
    root = Path(f"/proc/{pid}")
    stat = (root / "stat").read_text()
    fields = stat[stat.rfind(")") + 2:].split()
    status = read_status(root)
    counters = task_counters(root, status)
    return {"sample_ns": time.monotonic_ns(), "user_ticks": int(fields[11]), "system_ticks": int(fields[12]),
            "minor_faults": int(fields[7]), "major_faults": int(fields[9]),
            **counters,
            "rss_bytes": int(status["VmRSS"].split()[0]) * 1024,
            "hwm_rss_bytes": int(status["VmHWM"].split()[0]) * 1024,
            "virtual_bytes": int(status["VmSize"].split()[0]) * 1024,
            "threads": int(status["Threads"]), "fds": len(list((root / "fd").iterdir()))}


def use_schedstat(samples):
    return all(s["runtime_ns"] is not None and s.get("tids") == samples[0].get("tids") for s in samples)


def difference(before, after, forwarded_bytes=None, peak_rss=None):
    seconds = (after["sample_ns"] - before["sample_ns"]) / 1e9
    hz = os.sysconf("SC_CLK_TCK")
    user = (after["user_ticks"] - before["user_ticks"]) / hz
    system = (after["system_ticks"] - before["system_ticks"]) / hz
    runtime = ((after["runtime_ns"] - before["runtime_ns"]) / 1e9
               if use_schedstat([before, after]) else None)
    cpu = runtime if runtime is not None else user + system
    result = {"seconds": seconds, "user_cpu_seconds": user, "system_cpu_seconds": system,
              "cpu_seconds": cpu, "cpu_source": "schedstat" if runtime is not None else "stat_ticks",
              "cpu_percent_one_core": cpu / seconds * 100 if seconds else None,
              "cpu_seconds_per_forwarded_gbit": cpu / (forwarded_bytes * 8 / 1e9) if forwarded_bytes else None,
              "rss_bytes": after["rss_bytes"], "virtual_bytes": after["virtual_bytes"],
              "peak_sampled_rss_bytes": peak_rss if peak_rss is not None else max(before["rss_bytes"], after["rss_bytes"]),
              "process_lifetime_peak_rss_bytes": after["hwm_rss_bytes"],
              "threads": after["threads"], "fds": after["fds"]}
    for key in ("voluntary_switches", "involuntary_switches", "minor_faults", "major_faults", "cpu_migrations", "runqueue_ns", "timeslices"):
        result[key] = after[key] - before[key] if before[key] is not None and after[key] is not None else None
    return result


def forwarded_cpu_window(samples, forwarded_bytes):
    """Normalize an enclosing CPU bound only when the boundary error is small."""
    lower = sum(s["cpu_seconds_lower_bound"] for s in samples)
    upper = sum(s["cpu_seconds_upper_bound"] for s in samples)
    uncertainty = upper - lower
    relative = uncertainty / upper if upper > 0 else None
    usable = bool(samples and forwarded_bytes and relative is not None
                  and relative <= MAX_CPU_WINDOW_RELATIVE_UNCERTAINTY)
    return dict(cpu_seconds_lower_bound=lower, cpu_seconds_upper_bound=upper,
                boundary_uncertainty_seconds=uncertainty, relative_uncertainty=relative,
                maximum_relative_uncertainty=MAX_CPU_WINDOW_RELATIVE_UNCERTAINTY,
                normalization="upper CPU bound over SIGUSR1 forwarded-byte windows",
                available=usable,
                reason=None if usable else "no CPU/forwarded bytes or boundary uncertainty exceeds 1%",
                cpu_seconds_per_forwarded_gbit=upper / (forwarded_bytes * 8 / 1e9) if usable else None)


def counter_window(before, after, forwarded_bytes, peak_rss=None):
    """CPU samples bracket each SIGUSR1 counter capture without interpolation."""
    samples = [before["cpu_before"], before["cpu_after"], after["cpu_before"], after["cpu_after"]]
    times = [s["sample_ns"] for s in samples]
    if times != sorted(times):
        raise ValueError("CPU counter-window samples are out of order")
    for boundary in (before, after):
        if not (boundary["cpu_before"]["sample_ns"] <= boundary["requested_ns"]
                <= boundary["sampled_ns"] <= boundary["cpu_after"]["sample_ns"]):
            raise ValueError("CPU samples do not enclose the counter capture")
    schedstat = use_schedstat(samples)
    unit = 1e9 if schedstat else os.sysconf("SC_CLK_TCK")
    values = [s["runtime_ns"] if schedstat else s["user_ticks"] + s["system_ticks"] for s in samples]
    if values != sorted(values):
        raise ValueError("CPU counters moved backwards")
    # Two separately quantized tick counters can each differ by one tick.
    margin = 0 if schedstat else 2 / unit
    lower = max(0, (values[2] - values[1]) / unit - margin)
    upper = (values[3] - values[0]) / unit + margin
    result = difference(samples[0], samples[3], peak_rss=peak_rss)
    result.update(cpu_seconds=(values[3] - values[0]) / unit,
                  cpu_source="schedstat" if schedstat else "stat_ticks",
                  cpu_seconds_lower_bound=lower, cpu_seconds_upper_bound=upper,
                  boundary_uncertainty_seconds=upper - lower)
    if schedstat and samples[0].get("task_runtime_ns"):
        result["task_cpu_seconds"] = {tid: (samples[3]["task_runtime_ns"][tid] - ns) / unit
                                      for tid, ns in samples[0]["task_runtime_ns"].items()}
    result["cpu_percent_one_core"] = result["cpu_seconds"] / result["seconds"] * 100 if result["seconds"] else None
    result["cpu_seconds_per_forwarded_gbit"] = forwarded_cpu_window([result], forwarded_bytes)["cpu_seconds_per_forwarded_gbit"]
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pid", type=int, action="append", required=True)
    parser.add_argument("--duration", type=float, default=30)
    parser.add_argument("--active-connections", type=int)
    parser.add_argument("--forwarded-bytes", type=int)
    parser.add_argument("--cycles", type=int)
    parser.add_argument("--syscalls", type=int)
    args = parser.parse_args()
    if args.duration < 0 or any(pid <= 0 for pid in args.pid) or len(args.pid) > 64:
        parser.error("duration >= 0 and 1..64 positive process IDs required")
    before = [snapshot(pid) for pid in args.pid]
    start = time.monotonic()
    deadline = start + args.duration
    peak_rss = sum(x["rss_bytes"] for x in before)
    after = before
    while time.monotonic() < deadline:
        time.sleep(min(.1, max(0, deadline - time.monotonic())))
        after = [snapshot(pid) for pid in args.pid]
        peak_rss = max(peak_rss, sum(x["rss_bytes"] for x in after))
    cpu_seconds = sum(difference(a, b)["cpu_seconds"] for a, b in zip(before, after))
    rss = sum(x["rss_bytes"] for x in after)
    result = {"pids": args.pid, "seconds": time.monotonic() - start, "cpu_seconds": cpu_seconds,
              "rss_bytes": rss, "peak_rss_bytes": peak_rss,
              "virtual_bytes": sum(x["virtual_bytes"] for x in after),
              "fds": sum(x["fds"] for x in after), "threads": sum(x["threads"] for x in after),
              "context_switches": sum(b["voluntary_switches"] + b["involuntary_switches"] -
                                      a["voluntary_switches"] - a["involuntary_switches"] for a, b in zip(before, after)),
              "rss_bytes_per_active_connection": rss / args.active_connections if args.active_connections else None,
              "kernel": platform.release()}
    if args.forwarded_bytes:
        result["cpu_seconds_per_forwarded_gbit"] = cpu_seconds / (args.forwarded_bytes * 8 / 1e9)
        if args.cycles is not None:
            result["cycles_per_forwarded_byte"] = args.cycles / args.forwarded_bytes
        if args.syscalls is not None:
            result["syscalls_per_forwarded_gib"] = args.syscalls / (args.forwarded_bytes / 1024 ** 3)
    print(json.dumps(result, sort_keys=True))


if __name__ == "__main__":
    main()
