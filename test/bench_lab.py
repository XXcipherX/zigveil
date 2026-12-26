#!/usr/bin/env python3
"""Barrier coordination, diagnostic deltas, perf parsing and paired statistics."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "bench"))
import ci
import profiling

BINARY = None
NORMAL = NATIVE = None


def counter_boundaries(cpu_values, times):
    samples = []
    for cpu_ns, sample_ns in zip(cpu_values, times):
        samples.append(dict(sample_ns=sample_ns, runtime_ns=cpu_ns, user_ticks=cpu_ns // 10_000_000,
                            system_ticks=0, minor_faults=0, major_faults=0, cpu_migrations=0,
                            runqueue_ns=0, timeslices=0, rss_bytes=4096, hwm_rss_bytes=4096,
                            virtual_bytes=8192, voluntary_switches=0, involuntary_switches=0,
                            threads=1, fds=6))
    return [dict(cpu_before=left, cpu_after=right, requested_ns=left["sample_ns"] + 1_000_000,
                 sampled_ns=right["sample_ns"] - 1_000_000) for left, right in (samples[:2], samples[2:])]


class Laboratory(unittest.TestCase):
    def test_revision_admission_settings_are_independent(self):
        args = SimpleNamespace(topology_processes=1, baseline="old", binaries={"baseline": "old", "candidate": "new"})
        settings = {"max_handshakes": 48, "max_connections": 1024, "rate_per_second": 100000}
        ci.configure_comparison(args, {"per_ip": settings})
        self.assertEqual({"per_ip": settings}, args.admission)
        self.assertEqual({}, args.baseline_admission)
        ci.configure_comparison(args, {"per_ip": settings, "baseline_per_ip": settings})
        self.assertEqual(args.admission, args.baseline_admission)
        ci.configure_comparison(args, {"per_ip": settings, "baseline_per_ip": settings, "adaptive_admission": True})
        self.assertEqual({"per_ip": settings, "adaptive_admission": True}, args.admission)
        self.assertEqual({"per_ip": settings}, args.baseline_admission)
        with self.assertRaises(ValueError):
            ci.configure_comparison(args, {"adaptive_admission": 1})
        with self.assertRaises(ValueError):
            ci.configure_comparison(args, {"compare": "amd64-v3", "per_ip": settings})

    def test_cpu_includes_controller_and_workers_or_falls_back_as_a_group(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory) / "123"
            (root / "task").mkdir(parents=True)
            (root / "schedstat").write_text("1 0 1")
            for tid, ns in ((123, 1), (124, 101), (125, 202)):
                task = root / "task" / str(tid)
                task.mkdir()
                (task / "schedstat").write_text(f"{ns} 2 3")
                (task / "sched").write_text("se.nr_migrations : 1")
                (task / "status").write_text("voluntary_ctxt_switches: 2\nnonvoluntary_ctxt_switches: 3\n")
            status = {"Threads": 3}
            total = ci.collect.task_counters(root, status)
            self.assertEqual(304, total["runtime_ns"])
            self.assertEqual((6, 9, 3), (total["runqueue_ns"], total["timeslices"], total["cpu_migrations"]))
            self.assertEqual((6, 9), (total["voluntary_switches"], total["involuntary_switches"]))
            (root / "task/125/schedstat").unlink()
            partial = ci.collect.task_counters(root, status)
            self.assertIsNone(partial["runtime_ns"])
            self.assertIsNone(partial["task_runtime_ns"])
            self.assertFalse(ci.collect.use_schedstat([total, partial]))
            self.assertFalse(ci.collect.use_schedstat([total, dict(total, tids=["123", "124", "126"])]))

    def test_worker_topology_uses_fixed_peers_and_exact_idle_fd_sets(self):
        args = SimpleNamespace(available_cpus=list(range(8)), baseline_processes=1, processes=1,
                               topology_processes=1, topology_workers=4, generator_workers=1,
                               worker_counts={"workers-1": 1, "workers-2": 2, "workers-4": 4})
        for name, mask in zip(args.worker_counts, (0, [0, 1], [0, 1, 2, 3])):
            processes, workers, mapping, _ = ci.placement(args, "loaded-latency", 100, name)
            self.assertEqual((1, args.worker_counts[name]), (processes, workers))
            self.assertEqual(dict(proxy0=mask, origin=4, generator=5, probe=6), mapping)
        self.assertEqual([6, 10], ci.idle_fds(1, True))
        self.assertEqual([11, 15, 19], ci.idle_fds(2, True))
        self.assertEqual([17], ci.idle_fds(4, False))
        self.assertEqual([17, 21, 25, 29, 33], ci.idle_fds(4, True))

    def test_cpu_pair_guards_every_allowed_cpu_and_config(self):
        flags = "cx16 lahf_lm popcnt pni ssse3 sse4_1 sse4_2 avx avx2 bmi1 bmi2 f16c fma movbe xsave abm"
        info = f"processor: 0\nflags: {flags}\n\nprocessor: 2\nflags: {flags}"
        args = SimpleNamespace(topology_processes=1, baseline="base", build_cpu="x86_64_v3",
                               metrics_binary=None, profiling="basic", relay_splice=True,
                               binaries={"baseline": "base", "candidate": "v3"})
        with patch.object(ci.platform, "machine", return_value="x86_64"), patch.object(
                ci.os, "sched_getaffinity", return_value={0, 2}), patch.dict(os.environ, {
                    "BENCH_BASELINE_CPU": "baseline", "GITHUB_SHA": "same", "BENCH_BASELINE_SHA": "same",
                    "BENCH_BUILD_MODE": "fast", "BENCH_BASELINE_BUILD_MODE": "fast",
                    "BENCH_ZIG_VERSION": "0.17.1", "BENCH_BASELINE_ZIG_VERSION": "0.17.1"}):
            with patch.object(ci, "read_optional", return_value=info.replace("avx2", "", 1)):
                with self.assertRaisesRegex(ValueError, "CPU 0"):
                    ci.require_v3()
            with patch.object(ci, "read_optional", return_value=info):
                ci.configure_comparison(args, {"compare": "amd64-v3", "workers": 2})
                self.assertEqual(["baseline", "candidate"], args.variants)
                self.assertEqual({"baseline": 2, "candidate": 2}, args.worker_counts)
                with self.assertRaises(ValueError):
                    ci.configure_comparison(args, {"compare": "amd64-v3", "baseline_ring": 4096})
                with patch.dict(os.environ, {"BENCH_BASELINE_SHA": "different"}), self.assertRaises(ValueError):
                    ci.configure_comparison(args, {"compare": "amd64-v3"})
        args.topology_processes = 2
        with self.assertRaises(ValueError):
            ci.configure_comparison(args, {"workers": 2})

    def test_forwarded_cpu_uses_bracket_bounds_and_suppresses_uncertain_ratios(self):
        before, after = counter_boundaries([100_000_000, 102_000_000, 1_102_000_000, 1_104_000_000],
                                           [1_000_000_000, 1_003_000_000, 2_005_000_000, 2_008_000_000])
        value = ci.collect.counter_window(before, after, 125_000_000)
        self.assertAlmostEqual(1., value["cpu_seconds_lower_bound"])
        self.assertAlmostEqual(1.004, value["cpu_seconds_upper_bound"])
        self.assertAlmostEqual(1.004, value["cpu_seconds_per_forwarded_gbit"])
        self.assertEqual("schedstat", value["cpu_source"])
        record = dict(passed=True, result={}, cpu={"proxy0": value}, forwarded_bytes_window=125_000_000,
                      cpu_forwarded_window=ci.collect.forwarded_cpu_window([value], 125_000_000))
        self.assertAlmostEqual(1.004, ci.metric(record, "cpu_gbit"))
        # A delayed final capture includes enough extra CPU to invalidate the
        # point ratio, even though byte and CPU counters remain independently valid.
        after["cpu_after"]["runtime_ns"] = 1_304_000_000
        after["cpu_after"]["sample_ns"] = 2_505_000_000
        value = ci.collect.counter_window(before, after, 125_000_000)
        self.assertAlmostEqual(1., value["cpu_seconds_lower_bound"])
        self.assertAlmostEqual(1.204, value["cpu_seconds_upper_bound"])
        self.assertIsNone(value["cpu_seconds_per_forwarded_gbit"])
        record["cpu"]["proxy0"] = value
        record["cpu_forwarded_window"] = ci.collect.forwarded_cpu_window([value], 125_000_000)
        self.assertFalse(record["cpu_forwarded_window"]["available"])
        self.assertIsNone(ci.metric(record, "cpu_gbit"))

    def test_cpu_window_fallback_accounts_for_tick_quantization(self):
        before, after = counter_boundaries([100_000_000, 100_000_000, 10_100_000_000, 10_100_000_000],
                                           [1_000_000_000, 1_003_000_000, 11_005_000_000, 11_008_000_000])
        before["cpu_before"]["runtime_ns"] = None
        with patch.object(ci.collect.os, "sysconf", return_value=100):
            value = ci.collect.counter_window(before, after, 125_000_000)
        self.assertEqual("stat_ticks", value["cpu_source"])
        self.assertAlmostEqual(9.98, value["cpu_seconds_lower_bound"])
        self.assertAlmostEqual(10.02, value["cpu_seconds_upper_bound"])
        self.assertAlmostEqual(10.02, value["cpu_seconds_per_forwarded_gbit"])

    def test_cpu_window_bounds_aggregate_before_the_uncertainty_gate(self):
        samples = [dict(cpu_seconds_lower_bound=.497, cpu_seconds_upper_bound=.5),
                   dict(cpu_seconds_lower_bound=.499, cpu_seconds_upper_bound=.5)]
        value = ci.collect.forwarded_cpu_window(samples, 125_000_000)
        self.assertAlmostEqual(.996, value["cpu_seconds_lower_bound"])
        self.assertAlmostEqual(1., value["cpu_seconds_per_forwarded_gbit"])
        self.assertIsNone(ci.collect.forwarded_cpu_window(samples, 0)["cpu_seconds_per_forwarded_gbit"])

    def test_required_workloads_fail_when_topology_is_unavailable(self):
        for required in (False, True):
            with self.subTest(required=required), tempfile.TemporaryDirectory() as directory:
                argv = [ci.__file__, "--binary", "/unused/zigveil", "--duration", "1", "--repeats", "1",
                        "--workloads", "bulk:10", "--options", '{"generator_workers":2}', "--output", directory]
                if required:
                    argv.append("--require-workloads")
                with patch.object(sys, "argv", argv), patch.object(os, "sched_getaffinity", return_value={0}), patch.object(
                        ci.collect, "cpu_topology", return_value={}), patch.object(
                        ci.resource, "getrlimit", return_value=(32768, 32768)), patch.dict(os.environ, {}, clear=True), patch(
                        "builtins.print"):
                    status = ci.main()
                self.assertEqual(int(required), status)
                unavailable = json.loads((Path(directory) / "scale-out-unavailable.json").read_text())
                self.assertFalse(unavailable["available"])
                self.assertEqual(required, unavailable["required_workloads"])
                self.assertEqual([], list(Path(directory).glob("*/record.json")))

    def test_production_binary_omits_diagnostic_json(self):
        if NORMAL is None:
            self.skipTest("supply --normal-binary")
        self.assertNotIn(b'{"event":"dataplane"', Path(NORMAL).read_bytes())

    def test_paired_trials_alternate_across_repeats(self):
        for control in ("direct", "baseline"):
            args = SimpleNamespace(variants=[control, "candidate"], cases=[("bulk", 10)], rings=[65536], repeats=4)
            self.assertEqual([control, "candidate", "candidate", control] * 2,
                             [variant for _, _, variant, _, _ in ci.trial_order(args)])

    def test_ring_sweep_reverses_without_repeating_direct_control(self):
        args = SimpleNamespace(variants=["direct", "candidate"], cases=[("bulk", 10)], rings=[4096, 65536], repeats=2)
        self.assertEqual([("direct", 0), ("candidate", 4096), ("candidate", 65536),
                          ("candidate", 65536), ("candidate", 4096), ("direct", 0)],
                         [(variant, ring) for _, _, variant, ring, _ in ci.trial_order(args)])

    def test_paired_statistics_do_not_substitute_unpaired_medians(self):
        value = ci.paired([1, 10, 100], [2, 11, 100])
        self.assertAlmostEqual(10, value["delta_percent"])
        self.assertEqual(3, value["pairs"])
        self.assertEqual([1., 2.], [x / 100 + 1 for x in value["bootstrap_95_percent"]])
        self.assertIsNone(ci.paired([1, None], [2, 3]))
        self.assertIsNone(ci.spread([1, None]))

    def test_loaded_latency_reports_tail_and_goodput_independently(self):
        comparisons = {}
        group = dict(mode="loaded-latency", variant="candidate", passed=3, requested=3, vs_baseline=comparisons)
        higher = ci.paired([10.] * 3, [12.] * 3)
        lower = ci.paired([10.] * 3, [8.] * 3)
        comparisons["echo_goodput_gbit_s"] = higher
        self.assertEqual("p99 insufficient pairs / goodput gain", ci.decision(group))
        comparisons["latency_us_p99"] = higher
        self.assertEqual("p99 regression / goodput gain", ci.decision(group))
        comparisons.update(latency_us_p99=lower, echo_goodput_gbit_s=lower)
        self.assertEqual("p99 gain / goodput regression", ci.decision(group))
        comparisons["latency_us_p99"] = dict(bootstrap_95_percent=[-1., 1.])
        self.assertEqual("p99 no resolved change / goodput regression", ci.decision(group))
        self.assertEqual("control", ci.decision(dict(group, variant="direct")))
        self.assertEqual("incomplete / failed", ci.decision(dict(group, passed=2)))

    def test_exact_perf_counts_and_unavailable_events_are_distinct(self):
        counts, missing = profiling.parse_stat("123;;cycles;1;100\n<not supported>;;instructions;0;0\n0;;syscalls:sys_enter_close;1;100\n")
        self.assertEqual(123, counts["cycles"])
        self.assertEqual(0, counts["syscalls:sys_enter_close"])
        self.assertNotIn("instructions", counts)
        self.assertIn("instructions", missing)
        self.assertEqual(80, profiling.running_percent("123;;cycles;1;80\n")["cycles"])

    def test_missing_perf_permissions_and_executable_do_not_fail_workloads(self):
        with patch.object(profiling.shutil, "which", return_value="/missing/perf"), patch.object(
                profiling.subprocess, "run", side_effect=FileNotFoundError("perf disappeared")):
            value = profiling.capabilities("perf-stat")
        self.assertFalse(value["available"])
        self.assertIn("disappeared", value["reason"])
        self.assertEqual(dict(kernel_percent=96., user_percent=3., unknown_percent=1.),
                         profiling.dso_split(" 96.00% [kernel.kallsyms]\n 3.00% zigveil\n 1.00% [unknown]\n"))

    def test_summary_separates_baseline_change_observer_effect_and_failed_trials(self):
        records = []
        for variant, rate in (("baseline", 10.), ("candidate", 12.), ("metrics", 11.)):
            for repeat in (1, 2, 3):
                records.append(dict(mode="bulk", concurrency=100, variant=variant, ring=65536,
                                    configured_ring=16384 if variant == "baseline" else 65536, repeat=repeat,
                                    diagnostic_record=False, passed=True, result=dict(echo_goodput_gbit_s=rate)))
        with tempfile.TemporaryDirectory() as directory:
            args = SimpleNamespace(cases=[("bulk", 100)], rings=[65536], variants=["baseline", "candidate", "metrics"],
                                   repeats=3, output=Path(directory))
            ci.summarize(records, args)
            groups = json.loads((args.output / "summary.json").read_text())
            self.assertEqual(16384, groups[0]["configured_ring"])
            self.assertAlmostEqual(20., groups[1]["vs_baseline"]["echo_goodput_gbit_s"]["delta_percent"])
            self.assertAlmostEqual(-100 / 12., groups[2]["vs_candidate"]["echo_goodput_gbit_s"]["delta_percent"])
            records[3]["passed"] = False
            ci.summarize(records, args)
            failed = json.loads((args.output / "summary.json").read_text())[1]
            self.assertIsNone(failed["metrics"]["echo_goodput_gbit_s"])
            self.assertEqual({}, failed["vs_baseline"])
            self.assertEqual("incomplete / failed", ci.decision(failed))

    def test_wrapping_counters_and_lifetime_gauges(self):
        value = ci.delta(dict(recv_attempts=(1 << 64) - 1, recv_max=65536), dict(event="dataplane", recv_attempts=1, recv_max=65536))
        self.assertEqual(2, value["recv_attempts"])
        self.assertEqual(65536, value["recv_max"])

    def test_multiple_generator_rates_use_a_common_window_and_keep_failures(self):
        a = dict(concurrency=3, valid=True, errors=[], seconds=10., duration_requested_s=10.,
                 bytes_client_to_backend=100, bytes_backend_to_client=100, connections=3,
                 completed_streams=3, max_observed_inflight_bytes_per_stream=256)
        b = dict(a, concurrency=2, connections=2, completed_streams=2)
        windows = [dict(start_ns=0), dict(start_ns=100000000)]
        result = ci.combine_bulk([a, b], windows)
        self.assertEqual(5, result["concurrency"])
        self.assertEqual(5, result["completed_streams"])
        self.assertAlmostEqual(10.1, result["seconds"])
        self.assertAlmostEqual(200 * 8 / 10.1 / 1e9, result["echo_goodput_gbit_s"])
        result = ci.combine_bulk([a, dict(b, valid=False, errors=["corruption"], corruption_events=1)], windows)
        self.assertFalse(result["valid"])
        self.assertIsNone(result["echo_goodput_gbit_s"])
        self.assertEqual(1, result["corruption_events"])

    def test_coordinator_excludes_setup_and_reclaims_connections(self):
        if BINARY is None:
            self.skipTest("supply an instrumented --binary")
        with tempfile.TemporaryDirectory() as directory:
            result = subprocess.run([sys.executable, str(Path(ci.__file__)), "--binary", BINARY, "--metrics-binary", BINARY,
                                     "--duration", "1", "--repeats", "1", "--workloads", "bulk:10,loaded-latency:10,churn:1",
                                     "--profiling", "basic", "--options", '{"variants":["metrics"],"warmup":0.05}',
                                     "--output", directory], capture_output=True, text=True, timeout=60)
            self.assertEqual(0, result.returncode, result.stdout + result.stderr)
            records = [json.loads(p.read_text()) for p in Path(directory).glob("*/record.json")]
            self.assertEqual(3, len(records))
            for record in records:
                self.assertTrue(record["passed"], record)
                self.assertGreater(record["cpu"]["proxy0"]["cpu_seconds"], 0)
                for boundary in record["measurement"]["proxy_counter_snapshots"]["proxy0"].values():
                    self.assertLessEqual(boundary["cpu_before"]["sample_ns"], boundary["requested_ns"])
                    self.assertLessEqual(boundary["requested_ns"], boundary["sampled_ns"])
                    self.assertLessEqual(boundary["sampled_ns"], boundary["cpu_after"]["sample_ns"])
                cpu_window = record["cpu_forwarded_window"]
                self.assertGreaterEqual(cpu_window["cpu_seconds_upper_bound"], cpu_window["cpu_seconds_lower_bound"])
                if not cpu_window["available"]:
                    self.assertIsNone(ci.metric(record, "cpu_gbit"))
                self.assertGreater(record["dataplane"]["drive_calls"], 0)
                self.assertGreater(record["dataplane"]["recv_bytes"] + record["dataplane"].get("splice_read_bytes", 0), 0)
                self.assertEqual(0, record["after_drain"][0]["stats"]["active"])
                self.assertIn(record["after_drain"][0]["proc"]["fds"], record["after_drain"][0]["allowed_idle_fds"])
                if record["mode"] == "bulk":
                    self.assertEqual(0, record["stats_window"][0]["accepted"])
                    self.assertEqual(0, record["stats_window"][0]["routed"])
                    self.assertEqual(record["result"]["bytes_client_to_backend"], record["result"]["bytes_backend_to_client"])

    def test_native_tool_preserves_thousand_streams_and_interoperates_with_python(self):
        if NATIVE is None or BINARY is None:
            self.skipTest("supply --native-binary and --binary")
        for options in ('{"variants":["metrics"],"warmup":0.05}',
                        '{"variants":["metrics"],"warmup":0.05,"origin":"python"}',
                        '{"variants":["metrics"],"warmup":0.05,"generator":"python"}',
                        '{"variants":["metrics"],"warmup":0.05,"generator_workers":2,"origin_io":"splice"}'):
            settings = json.loads(options)
            workers = settings.get("generator_workers", 1)
            with self.subTest(options=settings), tempfile.TemporaryDirectory() as directory:
                if workers == 2 and len(os.sched_getaffinity(0)) < 4:
                    self.skipTest("two generators, proxy and origin need four distinct CPUs")
                result = subprocess.run([sys.executable, str(Path(ci.__file__)), "--binary", BINARY, "--metrics-binary", BINARY,
                                         "--native-binary", NATIVE, "--duration", "1", "--repeats", "1",
                                         "--workloads", "bulk:1000,loaded-latency:10", "--profiling", "basic",
                                         "--require-workloads", "--options", options, "--output", directory],
                                        capture_output=True, text=True, timeout=60)
                self.assertEqual(0, result.returncode, result.stdout + result.stderr)
                records = [json.loads(p.read_text()) for p in Path(directory).glob("*/record.json")]
                self.assertCountEqual([("bulk", 1000), ("loaded-latency", 10)],
                                      [(r["mode"], r["concurrency"]) for r in records])
                for record in records:
                    self.assertTrue(record["passed"], record)
                    self.assertEqual(0, record["result"]["corruption_events"])
                    self.assertEqual(record["result"]["bytes_client_to_backend"], record["result"]["bytes_backend_to_client"])
                    self.assertLessEqual(record["result"]["max_observed_inflight_bytes_per_stream"], 262144)
                    self.assertEqual(0, record["after_drain"][0]["stats"]["active"])
                    self.assertEqual(workers, len(record["generator_results"]))
                    self.assertEqual([0] * workers, record["generator_exit_codes"])
                    if workers == 2:
                        self.assertEqual(record["concurrency"], sum(r["concurrency"] for r in record["generator_results"]))
                        self.assertEqual(record["result"]["bytes_client_to_backend"],
                                         sum(r["bytes_client_to_backend"] for r in record["generator_results"]) +
                                         record.get("probe_result", {}).get("bytes_client_to_backend", 0))
                    if settings.get("origin_io") == "splice":
                        self.assertIn(record["origin_ready"]["echo_io"], ("shared-splice", "buffered"))

    def test_reuseport_pair_uses_distinct_proxy_cpus_and_reclaims_each_process(self):
        if BINARY is None or NATIVE is None or len(os.sched_getaffinity(0)) < 4:
            self.skipTest("supply native tools on four CPUs")
        with tempfile.TemporaryDirectory() as directory:
            result = subprocess.run([sys.executable, str(Path(ci.__file__)), "--binary", BINARY, "--baseline", BINARY,
                                     "--metrics-binary", BINARY, "--native-binary", NATIVE, "--processes", "2",
                                     "--duration", "1", "--repeats", "1", "--workloads", "bulk:100", "--profiling", "basic",
                                     "--options", '{"variants":["baseline","metrics"],"baseline_processes":1,"warmup":0.05}',
                                     "--output", directory], capture_output=True, text=True, timeout=30)
            self.assertEqual(0, result.returncode, result.stdout + result.stderr)
            records = {r["variant"]: r for r in (json.loads(p.read_text()) for p in Path(directory).glob("*/record.json"))}
            self.assertEqual(1, records["baseline"]["process_count"])
            self.assertEqual(2, records["metrics"]["process_count"])
            self.assertEqual(4, len(set(records["metrics"]["affinity"].values())))
            self.assertEqual(records["baseline"]["affinity"]["generator"], records["metrics"]["affinity"]["generator"])
            for record in records.values():
                self.assertTrue(record["passed"], record)
                self.assertTrue(all(s["stats"]["active"] == 0 and s["proc"]["fds"] in s["allowed_idle_fds"] for s in record["after_drain"]))

    def test_worker_sweep_uses_one_real_process_and_all_serving_threads(self):
        if NORMAL is None or NATIVE is None or len(os.sched_getaffinity(0)) < 4:
            self.skipTest("supply normal and native binaries on four logical CPUs")
        with tempfile.TemporaryDirectory() as directory:
            result = subprocess.run([sys.executable, ci.__file__, "--binary", NORMAL, "--native-binary", NATIVE,
                                     "--duration", "1", "--repeats", "1", "--workloads", "bulk:32",
                                     "--require-workloads", "--options", '{"compare":"workers","warmup":0.05}',
                                     "--output", directory], capture_output=True, text=True, timeout=45)
            self.assertEqual(0, result.returncode, result.stdout + result.stderr)
            records = [json.loads(p.read_text()) for p in Path(directory).glob("*/record.json")]
            self.assertCountEqual([1, 2, 4], [r["workers_per_process"] for r in records])
            summary = {g["variant"]: g for g in json.loads((Path(directory) / "summary.json").read_text())}
            for record in records:
                n = record["workers_per_process"]
                group = summary[record["variant"]]
                self.assertEqual(1, record["process_count"])
                self.assertEqual(1, group["passed"])
                self.assertEqual(0, record["after_drain"][0]["stats"]["active"])
                cpu = record["cpu"]["proxy0"]
                self.assertEqual(n + int(n > 1), cpu["threads"])
                self.assertGreater(cpu["cpu_seconds"], 0)
                if cpu["cpu_source"] == "schedstat":
                    self.assertEqual(cpu["threads"], len(cpu["task_cpu_seconds"]))
                    self.assertAlmostEqual(cpu["cpu_seconds"], sum(cpu["task_cpu_seconds"].values()))
                if n > 1:
                    self.assertEqual(n, len(record["affinity"]["proxy0"]))
                    self.assertEqual(n, len(record["worker_stats_window"]))
                    self.assertEqual(record["forwarded_bytes_window"],
                                     sum(w["up"] + w["down"] for w in record["worker_stats_window"]))
                    self.assertEqual(1, group["vs_baseline"]["echo_goodput_gbit_s"]["pairs"])
                    if record["shared_proxy_cpus"]:
                        self.assertIsNone(group["scaling_efficiency"])
                    else:
                        self.assertEqual(n, group["scaling_efficiency"]["workers_ratio"])

    def test_normal_baseline_reclaims_shared_fds_without_diagnostic_snapshot(self):
        if NORMAL is None or NATIVE is None:
            self.skipTest("supply --normal-binary and --native-binary")
        with tempfile.TemporaryDirectory() as directory:
            result = subprocess.run([sys.executable, str(Path(ci.__file__)), "--binary", NORMAL, "--baseline", NORMAL,
                                     "--native-binary", NATIVE, "--duration", "1", "--repeats", "1",
                                     "--workloads", "bulk:10", "--profiling", "basic",
                                     "--options", '{"variants":["baseline","candidate"],"warmup":0.05,'
                                                  '"adaptive_admission":true,'
                                                  '"per_ip":{"max_handshakes":48,"max_connections":1024,"rate_per_second":100000}}',
                                     "--output", directory], capture_output=True, text=True, timeout=30)
            self.assertEqual(0, result.returncode, result.stdout + result.stderr)
            records = [json.loads(p.read_text()) for p in Path(directory).glob("*/record.json")]
            self.assertEqual({"baseline", "candidate"}, {r["variant"] for r in records})
            for path in Path(directory).glob("*/config.json"):
                variant = json.loads(path.with_name("record.json").read_text())["variant"]
                self.assertEqual(variant == "candidate", "per_ip" in json.loads(path.read_text()))
                self.assertEqual(variant == "candidate", "adaptive_admission" in json.loads(path.read_text()))
            for record in records:
                self.assertTrue(record["passed"], record)
                self.assertNotIn("dataplane", record)
                drained = record["after_drain"][0]
                self.assertEqual(0, drained["stats"]["active"])
                self.assertEqual(drained["stats"]["accepted"], drained["stats"]["closed"])
                self.assertEqual(10, drained["proc"]["fds"], "exercise an allocated shared pair in the ordinary build")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary")
    parser.add_argument("--normal-binary")
    parser.add_argument("--native-binary")
    options = parser.parse_args()
    BINARY = str(Path(options.binary).resolve()) if options.binary else None
    NORMAL = str(Path(options.normal_binary).resolve()) if options.normal_binary else None
    NATIVE = str(Path(options.native_binary).resolve()) if options.native_binary else None
    unittest.main(argv=[sys.argv[0]], verbosity=2)
