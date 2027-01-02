#!/usr/bin/env python3
"""Focused Linux checks of the production multi-worker runtime."""
import argparse
import concurrent.futures
import contextlib
import json
import os
import re
import signal
import socket
import subprocess
import tempfile
import unittest
from pathlib import Path

import integration as base

SingleDaemon = base.Daemon


class WorkerDaemon(SingleDaemon):
    def __init__(self, backend, **options):
        options.setdefault("workers", 2)
        # A reused one-slot fixture becomes one slot per worker; zero local
        # capacity is invalid, and the same byte/lifetime contract is exercised.
        for key in ("max_connections", "max_handshakes"):
            if key in options:
                options[key] = max(options[key], options["workers"])
        super().__init__(backend, **options)

    def listening(self):
        # The base constructor owns cleanup if readiness fails before __enter__.
        return listener_count(self) == self.config["workers"]


def listener_count(daemon):
    try:
        return len(set(base.listening_inodes(daemon.process.pid, daemon.port)))
    except FileNotFoundError:
        return 0


def worker_snapshots(daemon):
    counts = daemon.snapshot()
    records = daemon.records("worker_stats")
    return counts, [{key: int(value) for key, value in re.findall(r"(\w+)=(\d+)", e["message"])}
                    for e in records]


class Workers(unittest.TestCase):
    def test_partial_listener_timeout_cleans_up_before_context_entry(self):
        fixture = None

        class IncompleteStartup(WorkerDaemon):
            def wait_for(self, predicate, timeout=5):
                nonlocal fixture
                # First let the real single listener bind. Only the harness
                # now expects a second one, so startup speed cannot decide
                # whether the guarded readiness check times out.
                super().wait_for(lambda: SingleDaemon.listening(self), timeout)
                fixture = self
                self.config["workers"] = 2
                super().wait_for(predicate, timeout=0.05)

        try:
            with self.assertRaisesRegex(AssertionError, "condition timed out"):
                IncompleteStartup("127.0.0.1:1", workers=1)
            self.assertIsNotNone(fixture)
            # poll() would reap an exited child and hide a missing wait().
            self.assertIsNotNone(fixture.process.returncode)
            self.assertTrue(fixture.log_file.closed)
            self.assertFalse(Path(fixture.directory.name).exists())
        finally:
            # A regression in the constructor must not leak the test process.
            if fixture is not None:
                if fixture.process.poll() is None:
                    fixture.process.kill()
                    fixture.process.wait(timeout=2)
                fixture.log_file.close()
                fixture.directory.cleanup()

    def test_adaptive_staging_uses_each_owners_actual_share(self):
        with base.Origin() as origin, WorkerDaemon(
                origin.address, workers=2, max_connections=32, max_handshakes=9, adaptive_admission=True,
                hello_timeout_ms=60000, log_level="none") as daemon, contextlib.ExitStack() as stack:
            with daemon.paused():
                for _ in range(32):
                    stack.enter_context(daemon.connect())
            daemon.wait_for(lambda: daemon.snapshot()["accepted"] == 32)
            counts, owners = worker_snapshots(daemon)
            # Staging splits 5 + 4. Each owner must independently stop this
            # burst at 4 and 3, even when the other owner is already pacing.
            for owner, pool in zip(owners, daemon.records("pool_stats")):
                high = 4 if owner["worker"] == 0 else 3
                self.assertEqual(min(high, owner["accepted"]), owner["active"], owners)
                self.assertEqual(high + 1, pool["max_handshakes"])
                self.assertEqual(owner["active"], pool["hello"])
                self.assertEqual(owner["active"], pool["peak_handshakes"])
                self.assertEqual("pressure" if owner["active"] == high else "normal", pool["adaptive"])
            self.assertEqual(32 - counts["active"], counts["rejected"])
            self.assertEqual(counts["rejected"], daemon.records("rejection_stats")[0]["admission_paced"])
            stack.close()
            daemon.wait_for(lambda: daemon.snapshot()["active"] == 0)
            for pool in daemon.records("pool_stats"):
                self.assertEqual("normal", pool["adaptive"])
                self.assertEqual(pool["pressure_entries"], pool["pressure_exits"])
            with daemon.connect() as client:
                client.sendall(base.hello())
                client.shutdown(socket.SHUT_WR)
                self.assertEqual(base.hello(), base.all_bytes(client))

    def test_per_ip_one_process_budget_under_reuseport(self):
        for setting in ("max_handshakes", "max_connections", "rate_per_second"):
            limits = {setting: 3} if setting != "rate_per_second" else {"rate_per_second": 1, "burst": 3}
            with self.subTest(setting=setting), base.Origin() as origin, WorkerDaemon(
                    origin.address, per_ip=limits, max_connections=64, max_handshakes=64,
                    hello_timeout_ms=60000, log_level="none") as daemon, contextlib.ExitStack() as stack:
                # Queue the entire burst before either owner can charge a token.
                with daemon.paused():
                    for _ in range(32):
                        stack.enter_context(daemon.connect())
                daemon.wait_for(lambda: daemon.snapshot()["accepted"] == 32)
                counts, owners = worker_snapshots(daemon)
                self.assertTrue(all(w["accepted"] > 0 for w in owners), owners)
                self.assertEqual((3, 29, 0), (counts["active"], counts["rejected"], counts["closed"]))
                reason = {"max_handshakes": "ip_handshakes", "max_connections": "ip_connections",
                          "rate_per_second": "ip_rate"}[setting]
                self.assertEqual(29, daemon.records("rejection_stats")[0][reason])
                self.assertEqual(3, sum(w["active"] for w in owners))
                stack.close()
                daemon.wait_for(lambda: daemon.snapshot()["closed"] == 3)
                if setting != "rate_per_second":
                    with daemon.connect() as client:
                        client.sendall(base.hello())
                        client.shutdown(socket.SHUT_WR)
                        self.assertEqual(base.hello(), base.all_bytes(client))

    def test_multiple_listeners_route_on_distinct_workers_and_aggregate_bytes(self):
        with base.Origin() as origin, WorkerDaemon(origin.address, max_connections=67, max_handshakes=35,
                                                   log_level="debug", relay_buffer_bytes=65536) as daemon:
            def transfer(index):
                with daemon.connect() as client:
                    wire = base.hello(padding=24000) + bytes([index]) * 65536
                    client.sendall(wire)
                    client.shutdown(socket.SHUT_WR)
                    self.assertEqual(wire, base.all_bytes(client))
                    return len(wire)
            with concurrent.futures.ThreadPoolExecutor(max_workers=8) as executor:
                byte_count = sum(executor.map(transfer, range(32)))
            daemon.wait_for(lambda: len([e for e in daemon.events() if e.get("event") == "connection_closed"]) == 32)
            counts, workers = worker_snapshots(daemon)
            self.assertEqual(0, counts["active"])
            self.assertEqual(32, counts["routed"])
            route, = daemon.records("route_stats")
            self.assertEqual(("example.com", 32, 32, 0),
                             (route["route"], route["selected"], route["prefix_complete"], route["active"]))
            self.assertEqual([34, 33], [p["max_connections"] for p in daemon.records("pool_stats")])
            self.assertEqual([18, 17], [p["max_handshakes"] for p in daemon.records("pool_stats")])
            self.assertEqual(byte_count, counts["bytes_client_to_backend"])
            self.assertEqual(byte_count, counts["bytes_backend_to_client"])
            self.assertEqual({0, 1}, {w["worker"] for w in workers if w["routed"]})
            self.assertEqual(counts["accepted"], sum(w["accepted"] for w in workers))
            self.assertEqual(counts["closed"], sum(w["closed"] for w in workers))
            closed = [e for e in daemon.events() if e.get("event") == "connection_closed"]
            self.assertEqual({0, 1}, {e["worker"] for e in closed})
            children = Path(f"/proc/{daemon.process.pid}/task/{daemon.process.pid}/children").read_text().strip()
            self.assertEqual("", children)

    def test_unequal_capacity_and_handshake_limits_are_global(self):
        with base.Origin() as origin, WorkerDaemon(origin.address, workers=3, max_connections=9,
                                                   max_handshakes=5, log_level="none") as daemon:
            with contextlib.ExitStack() as stack:
                clients = [stack.enter_context(daemon.connect()) for _ in range(24)]
                # Empty hellos retain staging until shutdown. Local imbalance
                # can reduce utilization but may never exceed the total ceiling.
                daemon.wait_for(lambda: sum(w["accepted"] for w in worker_snapshots(daemon)[1]) >= len(clients))
                counts, workers = worker_snapshots(daemon)
                self.assertLessEqual(counts["active"], 5)
                self.assertGreater(counts["rejected"], 0)
                self.assertEqual(counts["active"], sum(w["active"] for w in workers))

    def test_log_level_switch_acknowledges_all_workers_and_muted_snapshots(self):
        with base.Origin() as origin, WorkerDaemon(origin.address, log_level="info") as daemon:
            daemon.process.send_signal(signal.SIGUSR2)
            daemon.wait_for(lambda: any(e.get("event") == "log_level" and "debug" in e["message"] for e in daemon.events()))
            for _ in range(16):
                with daemon.connect() as client:
                    wire = base.hello()
                    client.sendall(wire)
                    client.shutdown(socket.SHUT_WR)
                    self.assertEqual(wire, base.all_bytes(client))
            daemon.wait_for(lambda: len([e for e in daemon.events() if e.get("event") == "connection_closed"]) == 16)
            daemon.process.send_signal(signal.SIGUSR2)
            daemon.wait_for(lambda: any(e.get("event") == "log_level" and "none" in e["message"] for e in daemon.events()))
            old = len([e for e in daemon.events() if e.get("event") == "connection_closed"])
            for _ in range(8):
                with daemon.connect() as client:
                    wire = base.hello()
                    client.sendall(wire)
                    client.shutdown(socket.SHUT_WR)
                    self.assertEqual(wire, base.all_bytes(client))
            counts, workers = worker_snapshots(daemon)
            self.assertEqual(24, counts["routed"])
            self.assertEqual(old, len([e for e in daemon.events() if e.get("event") == "connection_closed"]))
            self.assertEqual({0, 1}, {w["worker"] for w in workers})
            for expected in ("error", "warn", "info"):
                daemon.process.send_signal(signal.SIGUSR2)
                daemon.wait_for(lambda: any(e.get("event") == "log_level" and f"to {expected}" in e["message"]
                                           for e in daemon.events()))

    def test_connection_capacity_is_not_cloned_after_staging_is_released(self):
        with base.Origin() as origin, WorkerDaemon(origin.address, max_connections=5, max_handshakes=5,
                                                   log_level="none") as daemon:
            with contextlib.ExitStack() as stack:
                admitted = []
                for _ in range(20):
                    client = stack.enter_context(daemon.connect())
                    wire = base.hello()
                    try:
                        client.sendall(wire)
                        self.assertEqual(wire, base.exact(client, len(wire)))
                    except (ConnectionResetError, BrokenPipeError):
                        continue
                    except AssertionError as error:
                        if "early EOF" not in str(error):
                            raise
                        continue
                    admitted.append(client)
                counts, workers = worker_snapshots(daemon)
                self.assertGreater(len(admitted), 0)
                self.assertLessEqual(len(admitted), 5)
                self.assertEqual(len(admitted), counts["active"])
                self.assertEqual(counts["active"], sum(w["active"] for w in workers))
                self.assertGreater(counts["rejected"], 0)

    def test_signal_stops_hello_and_relay_workers_and_releases_port(self):
        for stop in (signal.SIGTERM, signal.SIGINT):
            with self.subTest(signal=stop), base.Origin() as origin:
                with WorkerDaemon(origin.address, log_level="debug") as daemon:
                    with contextlib.ExitStack() as stack:
                        clients = [stack.enter_context(daemon.connect()) for _ in range(8)]
                        for client in clients[:4]:
                            wire = base.hello() + b"live"
                            client.sendall(wire)
                            self.assertEqual(wire, base.exact(client, len(wire)))
                        counts, _ = worker_snapshots(daemon)
                        self.assertEqual(8, counts["active"])
                        with daemon.paused():
                            daemon.process.send_signal(stop)
                            daemon.process.send_signal(signal.SIGINT if stop == signal.SIGTERM else signal.SIGTERM)
                        daemon.process.wait(timeout=5)
                        self.assertEqual(0, daemon.process.returncode, daemon.logs())
                        for client in clients:
                            try:
                                self.assertEqual(b"", client.recv(1))
                            except ConnectionResetError:
                                pass
                        self.assertEqual(0, listener_count(daemon))
                        self.assertEqual(1, len([e for e in daemon.events() if e.get("event") == "stopped"]))
                        final = [e for e in daemon.events() if e.get("event") == "stats"][-1]
                        self.assertEqual(0, final["active"])
                        self.assertEqual(8, final["accepted"])
                        self.assertEqual(8, final["closed"])
                        self.assertEqual(0, final["io_errors"])
                        port = daemon.port
                with socket.socket() as sock:
                    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                    sock.bind(("127.0.0.1", port))

    def test_idle_shutdown_and_sixteen_workers(self):
        with base.Origin() as origin, WorkerDaemon(origin.address, workers=16, max_connections=32,
                                                   max_handshakes=16, log_level="none") as daemon:
            counts, workers = worker_snapshots(daemon)
            self.assertEqual(16, len(workers))
            self.assertEqual(0, counts["active"])

    def test_invalid_workers_and_aggregate_fd_requirement(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "config.json"
            config = {"listen": f"127.0.0.1:{base.free_port()}", "routes": [], "fallback": "127.0.0.1:1",
                      "max_connections": 32, "max_handshakes": 16}
            for workers in (0, 17, -1, 2.5):
                config["workers"] = workers
                path.write_text(json.dumps(config), encoding="utf-8")
                result = subprocess.run([base.BINARY, "--check", str(path)], capture_output=True, text=True, timeout=5)
                self.assertNotEqual(0, result.returncode)
            config.update(workers=2, max_connections=8, max_handshakes=4)
            path.write_text(json.dumps(config), encoding="utf-8")
            # 28 supports the former single-owner requirement, but not two
            # workers' complete listener/epoll/eventfd/pipe reservation.
            result = subprocess.run(["prlimit", "--nofile=28:28", base.BINARY, "--check", str(path)],
                                    capture_output=True, text=True, timeout=5)
            self.assertNotEqual(0, result.returncode, result.stderr)
            self.assertIn("RLIMIT_NOFILE", result.stderr)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True)
    parser.add_argument("--buffered", action="store_true")
    parser.add_argument("--diagnostics", action="store_true")
    parser.add_argument("--tsan", action="store_true", help="expect the ThreadSanitizer runtime's background thread")
    args = parser.parse_args()
    base.BINARY = str(Path(args.binary).resolve())
    base.SPLICE = not args.buffered
    base.DIAGNOSTICS = args.diagnostics
    base.SANITIZER_THREADS = 1 if args.tsan else 0
    base.Daemon = WorkerDaemon
    # Reuse real protocol/FIN/pressure checks without copying their harness.
    selected = (
        "test_snapshot_separates_static_routes_from_fallback_and_live_hello",
        "test_per_ip_stage_connection_and_address_lifetimes",
        "test_text_startup_banner_matches_binary_and_process_config",
        "test_text_report_tracks_both_deadlines_across_level_change",
        "test_json_startup_preserves_filtered_events",
        "test_byte_preservation_fragmentation_and_large_pq_shaped_prefix",
        "test_unknown_missing_invalid_and_fallback",
        "test_route_proxy_v2_mixed_framing_and_reuse",
        "test_fallback_proxy_v2_exact_socket_addresses_and_reused_slots",
        "test_known_route_never_receives_fallback_proxy_header",
        "test_optional_tcp_liveness_preserves_prefix_bulk_and_fin",
        "test_client_half_close_then_backend_reply",
        "test_backend_half_close_then_client_continues",
        "test_full_duplex_bulk_and_slow_consumer",
        "test_client_rst_has_exact_socket_side_and_errno_dimensions",
        "test_backend_rst_has_exact_socket_side_and_errno_dimensions",
        "test_real_tls_passthrough_and_ipv6_backend",
        "test_real_tls_raw_route_and_proxy_v2_on_route_and_fallback",
    )
    suite = unittest.TestSuite(base.Integration(name) for name in selected)
    suite.addTests(unittest.defaultTestLoader.loadTestsFromTestCase(Workers))
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    raise SystemExit(not result.wasSuccessful())
