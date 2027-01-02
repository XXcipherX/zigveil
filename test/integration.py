#!/usr/bin/env python3
"""Linux integration tests for the daemon, sockets and connection lifecycle."""
import argparse
import contextlib
import errno
import json
import os
import re
import resource
import select
import signal
import socket
import ssl
import struct
import subprocess
import tempfile
import threading
import time
import unittest
from pathlib import Path

BINARY = "zig-out/bin/zigveil"
SPLICE = False
DIAGNOSTICS = False
SANITIZER_THREADS = 0
IO_OPERATIONS = ("client_read_errors", "client_write_errors", "backend_read_errors", "backend_write_errors",
                 "client_shutdown_errors", "backend_shutdown_errors", "client_socket_errors", "backend_socket_errors")
DISCONNECT_CAUSES = ("connection_resets", "broken_pipes")
REMAINING_CAUSES = ("not_connected", "connection_aborts", "socket_timeouts", "network_errors",
                    "other_io_errors", "zero_writes")
IO_CAUSES = DISCONNECT_CAUSES + REMAINING_CAUSES


def build_identity(output):
    match = re.fullmatch(r"zigveil (2\.0\.0) \(([0-9a-fA-F]{8}|unknown), ([\w.-]+), Zig 0\.17\.1, Linux epoll\)\n", output)
    if not match:
        raise AssertionError(f"unexpected --version output: {output!r}")
    return match.groups()


def hello(name="example.com", fragment=16384, padding=0):
    extension = b""
    if name is not None:
        raw = name.encode("ascii")
        entry = b"\0" + struct.pack("!H", len(raw)) + raw
        value = struct.pack("!H", len(entry)) + entry
        extension = struct.pack("!HH", 0, len(value)) + value
    if padding:
        extension += struct.pack("!HH", 21, padding) + bytes(padding)
    body = b"\x03\x03" + bytes(32) + b"\0\0\x02\x13\x01\x01\0"
    body += struct.pack("!H", len(extension)) + extension
    handshake = b"\x01" + len(body).to_bytes(3, "big") + body
    return b"".join(b"\x16\x03\x01" + struct.pack("!H", len(part)) + part
                    for part in (handshake[p:p + fragment] for p in range(0, len(handshake), fragment)))


def free_port(ipv6=False):
    with socket.socket(socket.AF_INET6 if ipv6 else socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("::1" if ipv6 else "127.0.0.1", 0))
        return sock.getsockname()[1]


def listening_inodes(pid, port):
    """Yield owned LISTEN sockets; callers handle a process disappearing."""
    owned = set()
    for fd in Path(f"/proc/{pid}/fd").iterdir():
        try:
            target = os.readlink(fd)
        except FileNotFoundError:
            continue
        if target.startswith("socket:["):
            owned.add(target[8:-1])
    for table in ("tcp", "tcp6"):
        for line in Path(f"/proc/{pid}/net/{table}").read_text().splitlines()[1:]:
            fields = line.split()
            if fields[3] == "0A" and int(fields[1].split(":")[1], 16) == port and fields[9] in owned:
                yield fields[9]


def exact(sock, count):
    result = bytearray()
    while len(result) < count:
        chunk = sock.recv(count - len(result))
        if not chunk:
            raise AssertionError(f"early EOF at {len(result)}/{count}")
        result.extend(chunk)
    return bytes(result)


def all_bytes(sock):
    result = bytearray()
    while True:
        chunk = sock.recv(65536)
        if not chunk:
            return bytes(result)
        result.extend(chunk)


def echo(sock):
    while True:
        chunk = sock.recv(4096)
        if not chunk:
            return
        sock.sendall(chunk)


def proxy_v2_header(source, destination, ipv6=False):
    family = socket.AF_INET6 if ipv6 else socket.AF_INET
    addresses = socket.inet_pton(family, source[0]) + socket.inet_pton(family, destination[0])
    payload = addresses + struct.pack("!HH", source[1], destination[1])
    return b"\r\n\r\n\0\r\nQUIT\n" + bytes((0x21, 0x21 if ipv6 else 0x11)) + struct.pack("!H", len(payload)) + payload


def read_proxy_v2(sock):
    # Independent receiver: consume exactly the preamble, leaving TLS/data in TCP.
    fixed = exact(sock, 16)
    if fixed[:13] != b"\r\n\r\n\0\r\nQUIT\n\x21" or fixed[13] not in (0x11, 0x21):
        raise AssertionError("invalid PROXY v2 signature/command/family")
    length = int.from_bytes(fixed[14:16], "big")
    if length != (12 if fixed[13] == 0x11 else 36):
        raise AssertionError("unexpected address length or TLV")
    return fixed + exact(sock, length)


class Origin:
    def __init__(self, handler=echo, ipv6=False):
        self.handler = handler
        self.errors = []
        self.workers = []
        self.stopped = threading.Event()
        self.socket = socket.socket(socket.AF_INET6 if ipv6 else socket.AF_INET, socket.SOCK_STREAM)
        self.socket.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.socket.bind(("::1" if ipv6 else "127.0.0.1", 0))
        self.port = self.socket.getsockname()[1]
        self.address = f"[::1]:{self.port}" if ipv6 else f"127.0.0.1:{self.port}"
        self.socket.listen(128)
        self.socket.settimeout(0.1)
        self.thread = threading.Thread(target=self.accept, daemon=True)
        self.thread.start()

    def accept(self):
        while not self.stopped.is_set():
            try:
                conn, _ = self.socket.accept()
            except socket.timeout:
                continue
            except OSError:
                return
            worker = threading.Thread(target=self.serve, args=(conn,), daemon=True)
            self.workers.append(worker)
            worker.start()

    def serve(self, conn):
        with conn:
            conn.settimeout(5)
            try:
                self.handler(conn)
            except (BrokenPipeError, ConnectionResetError):
                pass
            except Exception as exc:
                self.errors.append(exc)

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.stopped.set()
        self.socket.close()
        self.thread.join(timeout=2)
        deadline = time.monotonic() + 5
        for worker in self.workers:
            worker.join(timeout=max(0, deadline - time.monotonic()))
        if self.thread.is_alive() or any(worker.is_alive() for worker in self.workers):
            raise AssertionError("origin threads failed to drain")
        if self.errors:
            raise AssertionError(self.errors)


class Daemon:
    def __init__(self, backend, launch_prefix=(), stderr=None, **overrides):
        self.directory = tempfile.TemporaryDirectory()
        self.port = free_port()
        self.config = {"listen": f"127.0.0.1:{self.port}",
                       "routes": [{"sni": "example.com", "backend": backend}],
                       "max_connections": 32, "max_handshakes": 16,
                       "relay_buffer_bytes": 65536 if SPLICE else 4096, "stats_interval_ms": 0,
                       "log_format": "json"}
        self.config.update(overrides)
        self.port = int(self.config["listen"].rsplit(":", 1)[1])
        if self.config.get("log_format") is None:
            self.config.pop("log_format", None)
        path = Path(self.directory.name) / "config.json"
        path.write_text(json.dumps(self.config), encoding="utf-8")
        self.log_path = Path(self.directory.name) / "stderr.log"
        self.log_file = self.log_path.open("wb")
        self.process = subprocess.Popen([*launch_prefix, BINARY, str(path)], stderr=self.log_file if stderr is None else stderr)
        # Readiness is independent of verbosity, format and startup output.
        try:
            self.wait_for(self.listening)
        except BaseException:
            if self.process.poll() is None:
                self.process.terminate()
                try:
                    self.process.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    self.process.kill()
                    self.process.wait(timeout=2)
            self.log_file.close()
            self.directory.cleanup()
            raise

    def listening(self):
        try:
            return next(listening_inodes(self.process.pid, self.port), None) is not None
        except FileNotFoundError:
            return False

    def logs(self):
        return self.log_path.read_text(encoding="utf-8")

    def events(self):
        # A concurrent regular-file read can see the tail of an unfinished
        # write. Only newline-terminated records are ready for JSON parsing;
        # malformed complete records must still fail the test.
        return [json.loads(line) for line in self.logs().splitlines(keepends=True)
                if line.startswith("{") and line.endswith("\n")]

    def wait_for(self, predicate, timeout=5):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if predicate():
                return
            if self.process.poll() is not None:
                raise AssertionError(f"daemon exited: {self.logs()}")
            time.sleep(0.01)
        raise AssertionError(f"condition timed out: {self.logs()}")

    def connect(self):
        host = "::1" if self.config["listen"].startswith("[") else "127.0.0.1"
        sock = socket.create_connection((host, self.port), timeout=5)
        sock.settimeout(5)
        return sock

    def snapshot(self):
        # JSON fixtures disable periodic stats. Wait for this entire generation,
        # including worker records that follow the aggregate.
        start = len(self.events())
        workers = self.config.get("workers", 1)

        def complete():
            self.last_snapshot = self.events()[start:]
            return (self.records("stats") and (not DIAGNOSTICS or self.records("dataplane")) and
                    (workers == 1 or len(self.records("worker_stats")) == workers))

        self.process.send_signal(signal.SIGUSR1)
        self.wait_for(complete)
        counts, = self.records("stats")
        pools = self.records("pool_stats")
        denied, = self.records("rejection_stats")
        routes = self.records("route_stats")
        timers = {row["stage"]: row for row in self.records("timing_stats")}
        assert [p["worker"] for p in pools] == list(range(workers)), pools
        for key in ("max_connections", "max_handshakes"):
            assert sum(p[key] for p in pools) == self.config[key], pools
        assert sum(p["connections"] for p in pools) == counts["active"], pools
        for pool in pools:
            assert pool["connections"] <= pool["peak_connections"] <= pool["max_connections"], pool
            assert pool["handshakes"] <= pool["peak_handshakes"] <= pool["max_handshakes"], pool
            assert pool["hello"] + pool["connecting"] + pool["prefix"] == pool["handshakes"], pool
            assert pool["pressure_entries"] - pool["pressure_exits"] == (pool["adaptive"] == "pressure"), pool
        staged = sum(p["handshakes"] for p in pools)
        if workers > 1:
            totals, = self.records("pool_totals")
            assert totals["handshakes"] == staged, totals
            assert totals["workers_under_pressure"] == sum(p["adaptive"] == "pressure" for p in pools), totals
            errors = [int(re.search(r"\bio_errors=(\d+)", row["message"])[1]) for row in self.records("worker_stats")]
            assert sum(errors) == counts["io_errors"], errors
        summary, = self.records("socket_summary")
        client, = self.records("client_disconnects")
        backend, = self.records("backend_disconnects")
        assert summary["io_errors"] == counts["io_errors"], summary
        assert summary["resets_and_pipes"] == sum(counts[k] for k in DISCONNECT_CAUSES), summary
        assert summary["remaining"] == sum(counts[k] for k in REMAINING_CAUSES), summary
        assert summary["resets_and_pipes"] + summary["remaining"] == counts["io_errors"], summary
        for key in DISCONNECT_CAUSES:
            assert client[key] + backend[key] == counts[key], (client, backend)
        for side, row in (("client", client), ("backend", backend)):
            operations = sum(counts[k] for k in IO_OPERATIONS if k.startswith(side + "_"))
            assert 0 <= sum(row[k] for k in DISCONNECT_CAUSES) <= operations, row
        assert sum(value for key, value in denied.items() if key != "event") == counts["rejected"], denied
        assert sum(r["selected"] for r in routes) == counts["routed"], routes
        assert sum(r["connect_failures"] for r in routes) == counts["connect_failures"], routes
        assert sum(r["active"] for r in routes) + sum(p["hello"] for p in pools) == counts["active"], routes
        assert timers["staging"]["samples"] == counts["closed"] + counts["active"] - staged, timers
        for stage, following in (("hello", "connect"), ("connect", "prefix")):
            assert timers[stage]["samples"] - timers[stage]["incomplete"] == timers[following]["samples"], timers
        assert timers["staging"]["total_ms"] == sum(timers[s]["total_ms"] for s in ("hello", "connect", "prefix")), timers
        assert sum(r["prefix_complete"] for r in routes) == timers["staging"]["samples"] - timers["staging"]["incomplete"], timers
        return counts

    def records(self, event):
        return [row for row in self.last_snapshot if row.get("event") == event]

    def epoll_masks(self):
        """Read the single owner's watches keyed by the daemon's event tokens."""
        proc = Path(f"/proc/{self.process.pid}")
        for fd in (proc / "fd").iterdir():
            try:
                if os.readlink(fd) == "anon_inode:[eventpoll]":
                    info = (proc / "fdinfo" / fd.name).read_text()
                    return {int(token, 16): int(mask, 16) for mask, token in
                            re.findall(r"events:\s*([0-9a-f]+)\s+data:\s*([0-9a-f]+)", info)}
            except FileNotFoundError:
                continue
        raise AssertionError("no epoll descriptor for the running daemon")

    @contextlib.contextmanager
    def paused(self):
        # Queue RST before epoll resumes, instead of racing a read/send handler.
        self.process.send_signal(signal.SIGSTOP)
        try:
            self.wait_for(lambda: "State:\tT" in Path(f"/proc/{self.process.pid}/status").read_text())
            yield
        finally:
            if self.process.poll() is None:
                self.process.send_signal(signal.SIGCONT)

    def __enter__(self):
        return self

    def __exit__(self, *_):
        try:
            if self.process.poll() is None:
                self.process.send_signal(signal.SIGTERM)
                try:
                    self.process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    self.process.kill()
                    self.process.wait(timeout=2)
                    raise AssertionError(f"shutdown stalled: {self.logs()}")
            if self.process.returncode != 0:
                raise AssertionError(self.logs())
        finally:
            self.log_file.close()
            self.directory.cleanup()


class Integration(unittest.TestCase):
    def assert_io_dimensions(self, counts, total=None):
        self.assertEqual(counts["io_errors"], sum(counts[name] for name in IO_OPERATIONS))
        self.assertEqual(counts["io_errors"], sum(counts[name] for name in IO_CAUSES))
        if total is not None:
            self.assertEqual(total, counts["io_errors"])

    def assert_clean_drain(self, proxy):
        proxy.wait_for(lambda: proxy.snapshot()["active"] == 0)
        self.assert_io_dimensions(proxy.snapshot(), 0)

    def assert_closed(self, sock):
        try:
            self.assertEqual(b"", sock.recv(1))
        except ConnectionResetError:
            pass

    @contextlib.contextmanager
    def relay_pair(self, **options):
        """Give the test direct control of both TCP peers after prefix drain."""
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            listener.listen()
            listener.settimeout(5)
            endpoint = f"127.0.0.1:{listener.getsockname()[1]}"
            with Daemon(endpoint, **options) as proxy, proxy.connect() as client:
                wire = hello()
                client.sendall(wire)
                backend, _ = listener.accept()
                with backend:
                    backend.settimeout(5)
                    self.assertEqual(wire, exact(backend, len(wire)))
                    yield proxy, client, backend

    def test_closed_stderr_pipe_survives_logging_and_stop(self):
        reader, writer = os.pipe()
        os.close(reader)
        with os.fdopen(writer, "wb") as broken, Origin() as origin:
            result = subprocess.run([BINARY, "--version"], stderr=broken, timeout=5)
            self.assertEqual(0, result.returncode)
            with Daemon(origin.address, stderr=broken) as proxy, proxy.connect() as client:
                wire = hello()
                client.sendall(wire)
                self.assertEqual(wire, exact(client, len(wire)))

    def test_sigterm_without_connections_exits_and_releases_port(self):
        with Origin() as origin, Daemon(origin.address) as proxy:
            port = proxy.port
            proxy.process.send_signal(signal.SIGTERM)
            self.assertEqual(0, proxy.process.wait(timeout=5), proxy.logs())
            events = proxy.events()
            self.assertEqual(1, sum(event.get("event") == "stopping" for event in events))
            self.assertEqual(1, sum(event.get("event") == "stopped" for event in events))
            counts = [event for event in events if event.get("event") == "stats"][-1]
            self.assertEqual(0, counts["active"])
            self.assertEqual(0, counts["accepted"])
            self.assertEqual(0, counts["closed"])
            with Daemon(origin.address, listen=f"127.0.0.1:{port}") as replacement:
                with replacement.connect() as client:
                    wire = hello()
                    client.sendall(wire)
                    self.assertEqual(wire, exact(client, len(wire)))

    def test_stop_signals_close_live_hello_and_relay_connections(self):
        for stop_signal in (signal.SIGTERM, signal.SIGINT):
            with self.subTest(signal=stop_signal):
                backend_closed = threading.Event()
                payload = hello() + os.urandom(256 * 1024)
                def held_backend(sock):
                    # No peer sends FIN before the signal. EOF/reset must come
                    # from proxy shutdown, while the long-lived carrier is idle.
                    self.assertEqual(payload, exact(sock, len(payload)))
                    sock.sendall(payload)
                    self.assert_closed(sock)
                    backend_closed.set()
                with Origin(held_backend) as origin, Daemon(
                        origin.address, log_level="debug", hello_timeout_ms=60000,
                        idle_timeout_ms=0) as proxy:
                    port = proxy.port
                    with proxy.connect() as pending, proxy.connect() as relay:
                        relay.sendall(payload)
                        self.assertEqual(payload, exact(relay, len(payload)))
                        before = proxy.snapshot()
                        self.assertEqual(2, before["active"])
                        self.assertEqual(2, before["accepted"])
                        self.assertEqual(1, before["routed"])
                        # Five seconds tolerates runner scheduling but rejects
                        # the former 30-second drain. The success path has no sleep.
                        proxy.process.send_signal(stop_signal)
                        self.assertEqual(0, proxy.process.wait(timeout=5), proxy.logs())
                        self.assert_closed(pending)
                        self.assert_closed(relay)
                        self.assertTrue(backend_closed.wait(timeout=5), "backend socket remained open")
                        events = proxy.events()
                        self.assertEqual(1, sum(event.get("event") == "stopping" for event in events))
                        self.assertEqual(1, sum(event.get("event") == "stopped" for event in events))
                        closed = [event for event in events if event.get("event") == "connection_closed"]
                        self.assertEqual(2, len(closed))
                        for phase in ("hello", "relay"):
                            self.assertTrue(any(f"reason=stopping phase={phase}" in event["message"]
                                                for event in closed), closed)
                        final = [event for event in events if event.get("event") == "stats"][-1]
                        self.assertEqual(0, final["active"])
                        self.assertEqual(2, final["closed"])
                        self.assertEqual(before["accepted"], final["accepted"])
                        self.assertEqual(before["routed"], final["routed"])
                        for field in ("bytes_client_to_backend", "bytes_backend_to_client", "timeouts"):
                            self.assertEqual(before[field], final[field])
                        self.assert_io_dimensions(final, 0)
                    # Rebind while the old process has exited, then use the same
                    # listener for another real byte-preserving connection.
                    with Daemon(origin.address, listen=f"127.0.0.1:{port}") as replacement:
                        with replacement.connect() as client:
                            client.sendall(payload)
                            self.assertEqual(payload, exact(client, len(payload)))

    def test_byte_preservation_fragmentation_and_large_pq_shaped_prefix(self):
        with Origin() as origin, Daemon(origin.address) as proxy:
            for fragment in (16384, 2, 1000):
                # Two-byte records require a small hello to stay within 64 records.
                wire = hello("ExAmPle.COM", fragment, 0 if fragment == 2 else 24000)
                payload = wire + b"coalesced-extra" + bytes(range(256)) * 32
                with proxy.connect() as client:
                    if fragment == 2:
                        for p in range(0, len(wire), 7):
                            client.sendall(wire[p:p + 7])
                        client.sendall(payload[len(wire):])
                    else:
                        client.sendall(payload)
                    client.shutdown(socket.SHUT_WR)
                    self.assertEqual(payload, all_bytes(client))
            workers = proxy.config.get("workers", 1)
            serving_threads = 1 if workers == 1 else workers + 1
            self.assertEqual(serving_threads + SANITIZER_THREADS,
                             len(os.listdir(f"/proc/{proxy.process.pid}/task")))

    def test_unknown_missing_invalid_and_fallback(self):
        with Origin() as origin:
            with Daemon(origin.address) as proxy:
                for wire in (hello("unknown.example.com"), hello(None), b"not TLS", b"\x16\x03\x01\xff\xff", hello(fragment=1)):
                    with proxy.connect() as client:
                        client.sendall(wire)
                        self.assert_closed(client)
                counts = proxy.snapshot()
                self.assertEqual(1, counts["unknown_sni"])
                self.assertEqual(1, counts["missing_sni"])
                self.assertGreaterEqual(counts["invalid_client_hello"], 3)
            with Daemon(origin.address, fallback=origin.address) as proxy:
                wires = (hello("unknown.example.com"), hello(None), b"GET / HTTP/1.1\r\n\r\n",
                         b"\x16\x03\x01\xff\xff", b"\x16\x03\x01\0\x04\x02\0\0\0", hello(fragment=1),
                         hello("unknown.example.com", fragment=16000, padding=65450))
                for wire in wires:
                    with self.subTest(wire_size=len(wire)), proxy.connect() as client:
                        wire += b"opaque"
                        client.sendall(wire)
                        client.shutdown(socket.SHUT_WR)
                        self.assertEqual(wire, all_bytes(client))
                self.assert_clean_drain(proxy)
                counts = proxy.snapshot()
                self.assertEqual(len(wires), counts["fallback_routed"])
                self.assertEqual(1, counts["unknown_sni"])
                self.assertEqual(1, counts["missing_sni"])
                self.assertEqual(5, counts["invalid_client_hello"])

    def test_snapshot_separates_static_routes_from_fallback_and_live_hello(self):
        with Origin() as origin:
            routes = [{"sni": name, "backend": origin.address} for name in ("unused.example", "Fallback")]
            with Daemon(origin.address, routes=routes, fallback=origin.address, hello_timeout_ms=60000,
                        log_level="none") as proxy:
                with proxy.connect(), proxy.connect() as known, proxy.connect() as unknown:
                    for client, name in ((known, "FALLBACK"), (unknown, "private.invalid")):
                        wire = hello(name)
                        client.sendall(wire)
                        self.assertEqual(wire, exact(client, len(wire)))
                    proxy.wait_for(lambda: proxy.snapshot()["active"] == 3)
                    self.assertEqual(1, sum(p["hello"] for p in proxy.records("pool_stats")))
                    self.assertTrue(all(p["adaptive"] == "disabled" for p in proxy.records("pool_stats")))
                    rows = proxy.records("route_stats")
                    self.assertEqual(["fallback", "@fallback"], [row["route"] for row in rows])
                    for row in rows:
                        self.assertEqual((1, 1, 1), (row["selected"], row["active"], row["prefix_complete"]))
                    self.assertNotIn("private.invalid", proxy.logs())
                    self.assertNotIn("unused.example", proxy.logs())
                self.assert_clean_drain(proxy)
                self.assertEqual([0, 0], [r["active"] for r in proxy.records("route_stats")])
                times = {row["stage"]: (row["samples"], row["incomplete"]) for row in proxy.records("timing_stats")}
                self.assertEqual({"hello": (3, 1), "connect": (2, 0), "prefix": (2, 0), "staging": (3, 1)}, times)

    def test_json_debug_separates_reserved_sni_names_from_special_close_labels(self):
        cases = ((hello("FALLBACK"), "sni:fallback"),
                 (hello("Unselected"), "sni:unselected"),
                 (hello(), "example.com"),
                 (hello("private.invalid"), "fallback"),
                 (b"", "unselected"))
        with Origin() as origin:
            routes = [{"sni": name, "backend": origin.address}
                      for name in ("Fallback", "UNSELECTED", "example.com")]
            with Daemon(origin.address, routes=routes, fallback=origin.address, log_level="debug") as proxy:
                for wire, _ in cases:
                    with proxy.connect() as client:
                        client.sendall(wire)
                        client.shutdown(socket.SHUT_WR)
                        self.assertEqual(wire, all_bytes(client))
                self.assert_clean_drain(proxy)
                closed = [row for row in proxy.events() if row.get("event") == "connection_closed"]
                self.assertEqual(len(cases), len(closed))
                for (_, label), row in zip(cases, closed):
                    self.assertEqual("debug", row["level"])
                    self.assertIn(f" | route={label} | reason=", row["message"])
                self.assertNotIn("private.invalid", proxy.logs())
                # Only DEBUG messages escape the colliding names.
                self.assertCountEqual(["fallback", "unselected", "example.com", "@fallback"],
                                      [row["route"] for row in proxy.records("route_stats")])

    def test_partial_eof_timeout_and_empty_input_fallback_policy(self):
        received = []
        def after_fin(sock):
            received.append(all_bytes(sock))
            sock.sendall(b"reply after FIN")
            sock.shutdown(socket.SHUT_WR)

        with Origin(after_fin) as origin, Daemon(origin.address, fallback=origin.address,
                                               hello_timeout_ms=250, max_connections=2, max_handshakes=1) as proxy:
            fds = len(os.listdir(f"/proc/{proxy.process.pid}/fd"))
            prefix = hello()[:15]
            with proxy.connect() as client:
                client.sendall(prefix)
                client.shutdown(socket.SHUT_WR)
                self.assertEqual(b"reply after FIN", all_bytes(client))
            self.assert_clean_drain(proxy)
            with proxy.connect() as client:
                client.sendall(prefix)
                proxy.wait_for(lambda: proxy.snapshot()["fallback_routed"] == 2)
                # The hello deadline chose the backend without closing the read half.
                client.sendall(b"late bytes")
                client.shutdown(socket.SHUT_WR)
                self.assertEqual(b"reply after FIN", all_bytes(client))
            self.assert_clean_drain(proxy)
            for eof in (True, False):
                with proxy.connect() as client:
                    if eof:
                        client.shutdown(socket.SHUT_WR)
                    self.assert_closed(client)
                self.assert_clean_drain(proxy)
            self.assertEqual([prefix, prefix + b"late bytes"], received)
            counts = proxy.snapshot()
            self.assertEqual(4, counts["accepted"])
            self.assertEqual(2, counts["routed"])
            self.assertEqual(2, counts["fallback_routed"])
            self.assertEqual(1, counts["invalid_client_hello"])
            self.assertEqual(2, counts["timeouts"])
            self.assertEqual(fds, len(os.listdir(f"/proc/{proxy.process.pid}/fd")))

    def test_route_proxy_v2_mixed_framing_and_reuse(self):
        # Echo even the header so the same endpoint can expose any leaked framing.
        for ipv6 in (False, True):
            with self.subTest(ipv6=ipv6), Origin() as origin:
                listen = f"[::]:{free_port(True)}" if ipv6 else f"0.0.0.0:{free_port()}"
                routes = [{"sni": "framed.example.com", "backend": origin.address, "proxy_protocol": 2},
                          {"sni": "example.com", "backend": origin.address, "proxy_protocol": 0}]
                with Daemon(origin.address, listen=listen, routes=routes, fallback=origin.address,
                            max_connections=1, max_handshakes=1) as proxy:
                    total = 0
                    for name, framed in (("Framed.Example.com", True), ("example.com", False),
                                         (None, False), ("framed.example.com", True)):
                        with proxy.connect() as client:
                            header = proxy_v2_header(client.getsockname(), client.getpeername(), ipv6) if framed else b""
                            wire = hello(name, fragment=13) + b"opaque bytes"
                            total += len(wire)
                            client.sendall(wire)
                            client.shutdown(socket.SHUT_WR)
                            self.assertEqual(header + wire, all_bytes(client))
                        self.assert_clean_drain(proxy)
                    counts = proxy.snapshot()
                    self.assertEqual(total, counts["bytes_client_to_backend"])
                    self.assertEqual(4, counts["routed"])
                    self.assertEqual(1, counts["fallback_routed"])
                    if DIAGNOSTICS:
                        values, = proxy.records("dataplane")
                        self.assertEqual(2, values["getpeername"])
                        self.assertEqual(2, values["getsockname"])

    def test_fallback_proxy_v2_exact_socket_addresses_and_reused_slots(self):
        for ipv6 in (False, True):
            records = []
            def framed_echo(sock):
                records.append(read_proxy_v2(sock))
                echo(sock)

            with self.subTest(ipv6=ipv6), Origin(framed_echo, ipv6=ipv6) as origin:
                listen = f"[::]:{free_port(True)}" if ipv6 else f"0.0.0.0:{free_port()}"
                with Daemon(origin.address, listen=listen, routes=[], fallback=origin.address,
                            fallback_proxy_protocol=2, max_connections=1, max_handshakes=1, hello_timeout_ms=250) as proxy:
                    fds = len(os.listdir(f"/proc/{proxy.process.pid}/fd"))
                    for case in range(8):
                        with proxy.connect() as client:
                            expected = proxy_v2_header(client.getsockname(), client.getpeername(), ipv6)
                            wire = (hello(None), hello("unknown.example.com"), b"GET / HTTP/1.1\r\n\r\n",
                                    hello()[:15])[case % 4]
                            client.sendall(wire)
                            if case == 7:  # Let the partial hello reach its deadline before FIN.
                                self.assertEqual(wire, exact(client, len(wire)))
                                tail = b"later opaque bytes"
                                client.sendall(tail)
                                wire = tail
                            client.shutdown(socket.SHUT_WR)
                            self.assertEqual(wire, all_bytes(client))
                            self.assertEqual(expected, records[-1])
                        self.assert_clean_drain(proxy)
                        self.assertEqual(fds, len(os.listdir(f"/proc/{proxy.process.pid}/fd")))
                    counts = proxy.snapshot()
                    self.assertEqual(8, counts["routed"])
                    self.assertEqual(8, counts["fallback_routed"])
                    self.assertEqual(1, counts["timeouts"])
                    if DIAGNOSTICS:
                        values = [event for event in proxy.events() if event.get("event") == "dataplane"][-1]
                        self.assertEqual(8, values["getpeername"])
                        self.assertEqual(8, values["getsockname"])

    def test_fallback_cannot_bypass_staging_capacity(self):
        def framed_echo(sock):
            read_proxy_v2(sock)
            echo(sock)

        with Origin(framed_echo) as origin, Daemon(origin.address, routes=[], fallback=origin.address,
                                                  fallback_proxy_protocol=2, max_connections=2, max_handshakes=1) as proxy:
            fds = len(os.listdir(f"/proc/{proxy.process.pid}/fd"))
            with proxy.connect() as held:
                proxy.wait_for(lambda: proxy.snapshot()["active"] == 1)
                with proxy.connect() as rejected:
                    rejected.sendall(b"unclassified bytes")
                    self.assert_closed(rejected)
                counts = proxy.snapshot()
                self.assertEqual(1, counts["rejected"])
                self.assertEqual(0, counts["fallback_routed"])
                prefix = hello()[:15]
                held.sendall(prefix)
                held.shutdown(socket.SHUT_WR)
                self.assertEqual(prefix, all_bytes(held))
            self.assert_clean_drain(proxy)
            with proxy.connect() as client:
                wire = hello(None)
                client.sendall(wire)
                client.shutdown(socket.SHUT_WR)
                self.assertEqual(wire, all_bytes(client))
            self.assert_clean_drain(proxy)
            self.assertEqual(2, proxy.snapshot()["fallback_routed"])
            self.assertEqual(fds, len(os.listdir(f"/proc/{proxy.process.pid}/fd")))

    def test_known_route_never_receives_fallback_proxy_header(self):
        with Origin() as origin, Daemon(origin.address, fallback=origin.address, fallback_proxy_protocol=2) as proxy:
            with proxy.connect() as client:
                wire = hello() + b"ordinary route"
                client.sendall(wire)
                client.shutdown(socket.SHUT_WR)
                self.assertEqual(wire, all_bytes(client))
            self.assert_clean_drain(proxy)
            self.assertEqual(0, proxy.snapshot()["fallback_routed"])
            if DIAGNOSTICS:
                values = [event for event in proxy.events() if event.get("event") == "dataplane"][-1]
                self.assertEqual(0, values["getpeername"])
                self.assertEqual(0, values["getsockname"])

    def test_selected_backend_failure_never_switches_to_fallback(self):
        received = []
        def record(sock):
            received.append(all_bytes(sock))

        unused = f"127.0.0.1:{free_port()}"
        with Origin(record) as origin, Daemon(unused, fallback=origin.address, fallback_proxy_protocol=2) as proxy:
            with proxy.connect() as client:
                client.sendall(hello())
                self.assert_closed(client)
            proxy.wait_for(lambda: proxy.snapshot()["active"] == 0)
            counts = proxy.snapshot()
            self.assertEqual(1, counts["connect_failures"])
            self.assertEqual(0, counts["fallback_routed"])
            row, = proxy.records("route_stats")
            self.assertEqual(("example.com", 1, 0), (row["route"], row["connect_failures"], row["prefix_complete"]))
            self.assertEqual([], received)
        with Origin() as origin, Daemon(origin.address, fallback=unused, fallback_proxy_protocol=2) as proxy:
            with proxy.connect() as client:
                client.sendall(b"unclassified input")
                self.assert_closed(client)
            proxy.wait_for(lambda: proxy.snapshot()["active"] == 0)
            counts = proxy.snapshot()
            self.assertEqual(1, counts["routed"])
            self.assertEqual(1, counts["fallback_routed"])
            self.assertEqual(1, counts["connect_failures"])
            row, = proxy.records("route_stats")
            self.assertEqual(("@fallback", 1, 0), (row["route"], row["connect_failures"], row["prefix_complete"]))

    def test_optional_tcp_liveness_preserves_prefix_bulk_and_fin(self):
        keepalive = {"idle_seconds": 180, "interval_seconds": 15, "probes": 5}
        with Origin() as origin, Daemon(origin.address, tcp_keepalive=keepalive,
                                        tcp_user_timeout_ms=120000) as proxy:
            with proxy.connect() as client:
                wire = hello(padding=24000) + os.urandom(256 * 1024)
                client.sendall(wire)
                client.shutdown(socket.SHUT_WR)
                self.assertEqual(wire, all_bytes(client))
            self.assert_clean_drain(proxy)
            counts = proxy.snapshot()
            self.assertEqual(len(wire), counts["bytes_client_to_backend"])
            self.assertEqual(len(wire), counts["bytes_backend_to_client"])

    def test_client_half_close_then_backend_reply(self):
        received = []

        def after_fin(sock):
            received.append(all_bytes(sock))
            sock.sendall(b"reply after FIN")
            sock.shutdown(socket.SHUT_WR)

        with Origin(after_fin) as origin, Daemon(origin.address) as proxy:
            with proxy.connect() as client:
                wire = hello() + os.urandom(300000)
                client.sendall(wire)
                client.shutdown(socket.SHUT_WR)
                self.assertEqual(b"reply after FIN", all_bytes(client))
            self.assertEqual([wire], received)
            self.assert_clean_drain(proxy)

    def test_backend_half_close_then_client_continues(self):
        received = []
        done = threading.Event()

        def early_fin(sock):
            sock.sendall(b"server done")
            sock.shutdown(socket.SHUT_WR)
            received.append(all_bytes(sock))
            done.set()

        with Origin(early_fin) as origin, Daemon(origin.address) as proxy:
            with proxy.connect() as client:
                wire = hello()
                client.sendall(wire)
                self.assertEqual(b"server done", all_bytes(client))
                tail = os.urandom(70000)
                client.sendall(tail)
                client.shutdown(socket.SHUT_WR)
                self.assertTrue(done.wait(5))
            self.assertEqual([wire + tail], received)
            self.assert_clean_drain(proxy)

    def test_full_duplex_bulk_and_slow_consumer(self):
        received = []
        upload = hello() + os.urandom(2 * 1024 * 1024)
        download = os.urandom(2 * 1024 * 1024)
        sender_errors = []
        done = threading.Event()

        def duplex(sock):
            def send():
                try:
                    sock.sendall(download)
                    sock.shutdown(socket.SHUT_WR)
                except Exception as exc:
                    sender_errors.append(exc)
            sender = threading.Thread(target=send)
            sender.start()
            received.append(all_bytes(sock))
            sender.join(timeout=5)
            done.set()

        with Origin(duplex) as origin, Daemon(origin.address) as proxy:
            with proxy.connect() as client:
                client.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 32768)
                def send():
                    try:
                        client.sendall(upload)
                        client.shutdown(socket.SHUT_WR)
                    except Exception as exc:
                        sender_errors.append(exc)
                sender = threading.Thread(target=send)
                sender.start()
                time.sleep(0.1)
                self.assertEqual(download, all_bytes(client))
                sender.join(timeout=5)
                self.assertFalse(sender.is_alive())
                self.assertTrue(done.wait(5))
            self.assertEqual([upload], received)
            self.assertFalse(sender_errors)
            self.assert_clean_drain(proxy)

    def test_tcp_urgent_byte_and_following_data_cross_both_relay_directions(self):
        for side in ("client", "backend"):
            for queued_fin in (False, True):
                with self.subTest(side=side, queued_fin=queued_fin), self.relay_pair() as peers:
                    proxy, client, backend = peers
                    source, target = (client, backend) if side == "client" else (backend, client)
                    if SPLICE:
                        # Qualify this source with opaque data, then actually use the pipe.
                        bulk = bytes(range(256)) * 256
                        for _ in range(2):
                            with proxy.paused():
                                source.sendall(bulk)
                            self.assertEqual(bulk, exact(target, len(bulk)))
                        if DIAGNOSTICS:
                            proxy.snapshot()
                            self.assertGreater(proxy.records("dataplane")[0]["splice_read_bytes"], 0)
                    with proxy.paused():
                        source.sendall(b"before")
                        self.assertEqual(1, source.send(b"!", socket.MSG_OOB))
                        source.sendall(b"after")
                        if queued_fin:
                            source.shutdown(socket.SHUT_WR)
                    # In the open case the urgent mark must clear without waiting for FIN.
                    expected = b"before!after"
                    self.assertEqual(expected, exact(target, len(expected)))
                    if not queued_fin:
                        source.shutdown(socket.SHUT_WR)
                    self.assertEqual(b"", target.recv(1))
                    target.sendall(b"reply")
                    target.shutdown(socket.SHUT_WR)
                    self.assertEqual(b"reply", all_bytes(source))
                    self.assert_clean_drain(proxy)

    def test_reset_releases_paused_source_without_idle_expiry(self):
        for side in ("client", "backend"):
            with self.subTest(side=side), self.relay_pair(
                    idle_timeout_ms=0, relay_buffer_bytes=4096, max_connections=1, max_handshakes=1) as peers:
                proxy, client, backend = peers
                source, target = (client, backend) if side == "client" else (backend, client)
                target.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
                source.setblocking(False)
                source_role = int(source is backend)
                chunk = bytes(256 * 1024)

                def fill_ring():
                    # A blocked test sender alone says nothing about the relay ring.
                    with contextlib.suppress(BlockingIOError):
                        source.send(chunk)
                    masks = proxy.epoll_masks()
                    return any(token > 1 and (token & 1) == source_role and
                               mask & select.EPOLLET and not (mask & select.EPOLLIN) and
                               masks.get(token ^ 1, 0) & select.EPOLLOUT
                               for token, mask in masks.items())

                proxy.wait_for(fill_ring)
                # Keep the destination blocked through teardown. Only the reset
                # on the paused source can release this slot.
                with proxy.paused():
                    source.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                    source.close()
                proxy.wait_for(lambda: proxy.snapshot()["active"] == 0)
                counts = proxy.snapshot()
                self.assert_io_dimensions(counts, 1)
                self.assertEqual((1, 0, 1), (counts["closed"], counts["timeouts"], counts["connection_resets"]))
                self.assertEqual(1, counts[f"{side}_socket_errors"])
                self.assertEqual({0, 1}, set(proxy.epoll_masks()))

    def test_client_rst_has_exact_socket_side_and_errno_dimensions(self):
        with Origin() as origin, Daemon(origin.address) as proxy:
            with proxy.connect() as client:
                wire = hello()
                client.sendall(wire)
                self.assertEqual(wire, exact(client, len(wire)))
                self.assert_io_dimensions(proxy.snapshot(), 0)
                with proxy.paused():
                    client.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                    client.close()
            proxy.wait_for(lambda: proxy.snapshot()["active"] == 0)
            counts = proxy.snapshot()
            self.assert_io_dimensions(counts, 1)
            self.assertEqual(1, counts["client_socket_errors"])
            self.assertEqual(1, counts["connection_resets"])
            self.assertEqual(1, proxy.records("client_disconnects")[0]["connection_resets"])
            self.assertEqual(0, proxy.records("backend_disconnects")[0]["connection_resets"])
            self.assertEqual(0, counts["last_other_io_errno"])
            self.assertEqual(0, counts["connect_failures"])
            self.assertEqual(0, counts["accept_errors"])

    def test_backend_rst_has_exact_socket_side_and_errno_dimensions(self):
        release = threading.Event()
        reset_done = threading.Event()
        wire = hello()

        def reset_backend(sock):
            self.assertEqual(wire, exact(sock, len(wire)))
            sock.sendall(wire)
            if not release.wait(5):
                raise AssertionError("backend reset was not released")
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
            sock.close()
            reset_done.set()

        with Origin(reset_backend) as origin, Daemon(origin.address, log_level="none") as proxy:
            with proxy.connect() as client:
                try:
                    client.sendall(wire)
                    self.assertEqual(wire, exact(client, len(wire)))
                    self.assert_io_dimensions(proxy.snapshot(), 0)
                    with proxy.paused():
                        release.set()
                        self.assertTrue(reset_done.wait(5))
                    self.assert_closed(client)
                finally:
                    release.set()
            proxy.wait_for(lambda: proxy.snapshot()["active"] == 0)
            counts = proxy.snapshot()
            self.assert_io_dimensions(counts, 1)
            self.assertEqual(1, counts["backend_socket_errors"])
            self.assertEqual(1, counts["connection_resets"])
            self.assertEqual(0, proxy.records("client_disconnects")[0]["connection_resets"])
            self.assertEqual(1, proxy.records("backend_disconnects")[0]["connection_resets"])
            self.assertEqual(0, counts["last_other_io_errno"])
            self.assertEqual(0, counts["connect_failures"])
            self.assertEqual(0, counts["accept_errors"])

    def test_deadlines_and_staging_admission_recovery(self):
        with Origin() as origin, Daemon(origin.address, max_connections=4, max_handshakes=2,
                                        hello_timeout_ms=250, idle_timeout_ms=250) as proxy:
            with contextlib.ExitStack() as stack:
                for _ in range(2):
                    sock = stack.enter_context(proxy.connect())
                    sock.sendall(b"\x16")
                proxy.wait_for(lambda: proxy.snapshot()["active"] == 2)
                with proxy.connect() as refused:
                    self.assert_closed(refused)
                time.sleep(0.6)
            counts = proxy.snapshot()
            self.assertGreaterEqual(counts["rejected"], 1)
            self.assertGreaterEqual(counts["timeouts"], 2)
            with proxy.connect() as client:
                wire = hello()
                client.sendall(wire)
                self.assertEqual(wire, exact(client, len(wire)))
                time.sleep(0.6)
                self.assert_closed(client)

    def test_connect_failure_reset_churn_and_fd_reclamation(self):
        with Daemon(f"127.0.0.1:{free_port()}") as proxy:
            with proxy.connect() as client:
                client.sendall(hello())
                self.assert_closed(client)
            counts = proxy.snapshot()
            self.assertEqual(1, counts["connect_failures"])
            self.assert_io_dimensions(counts, 0)
        with Origin() as origin, Daemon(origin.address) as proxy:
            baseline = len(os.listdir(f"/proc/{proxy.process.pid}/fd"))
            for n in range(200):
                with proxy.connect() as client:
                    client.sendall(hello() + b"payload")
                    if n % 3 == 0:
                        client.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                    else:
                        self.assertEqual(hello() + b"payload", exact(client, len(hello()) + 7))
            proxy.wait_for(lambda: proxy.snapshot()["active"] == 0)
            self.assertEqual(baseline, len(os.listdir(f"/proc/{proxy.process.pid}/fd")))
            self.assert_io_dimensions(proxy.snapshot())

    def test_text_startup_banner_matches_binary_and_process_config(self):
        version = subprocess.run([BINARY, "--version"], capture_output=True, text=True, check=True, timeout=5)
        release, revision, target = build_identity(version.stderr)
        limits = {"max_handshakes": 12, "max_connections": 24, "rate_per_second": 20, "burst": 40}
        protected = {"per_ip": limits, "adaptive_admission": True}
        cases = (
            ("error", {}, ["Per-IP       disabled", "Adaptive     disabled"]),
            ("warn", protected, ["Per-IP       12 handshakes · 24 connections", "Rate         20/s · burst 40",
                                 "Adaptive     enabled · 87.5% / 75%"]),
            ("info", {"per_ip": {"rate_per_second": 20}},
             ["Per-IP       rate only", "Rate         20/s · burst 20", "Adaptive     disabled"]),
            ("debug", {"adaptive_admission": True}, ["Per-IP       disabled", "Adaptive     enabled · 87.5% / 75%"]),
            ("none", protected, []),
        )
        for level, options, admission in cases:
            with self.subTest(level=level), Daemon(
                    "192.0.2.1:443", fallback="192.0.2.2:443", fallback_proxy_protocol=2,
                    log_format=None, log_level=level, relay_buffer_bytes=65536,
                    hello_timeout_ms=250, connect_timeout_ms=5000, idle_timeout_ms=0, **options) as proxy:
                # The acknowledgement follows startup on every owner, even at none.
                proxy.process.send_signal(signal.SIGUSR2)
                proxy.wait_for(lambda: "log level changed to " in proxy.logs())
                logs = proxy.logs()
                lines = logs.splitlines()
                self.assertIn("log level changed to ", lines[-1])
                if level == "none":
                    self.assertEqual(1, len(lines))
                    continue
                self.assertEqual("", lines[0])
                self.assertEqual(f"  ┌─ Zigveil {release} ─────────────────────────── {revision}", lines[1])
                self.assertEqual(1, logs.count("┌─ Zigveil"))
                self.assertEqual(["  ├─ Runtime", "  ├─ Routing", "  ├─ Resources", "  ├─ Admission"],
                                 [line for line in lines if line.startswith("  ├─")])
                self.assertEqual(["  │  " + field for field in admission] + ["  │"],
                                 lines[lines.index("  ├─ Admission") + 1:-2])
                self.assertEqual(f"  └─ Logging      {level} · SIGUSR1 for statistics", lines[-2])
                self.assertNotIn("listening on", logs)
                self.assertNotIn("example.com", logs)
                self.assertNotIn("192.0.2.", logs)
                self.assertNotIn("\x1b", logs)
                self.assertRegex(logs, rf"Target       {re.escape(target)} · (debug|safe|fast|small)\n")
                self.assertRegex(logs, r"Started      \d{4}-\d\d-\d\d \d\d:\d\d:\d\d UTC\n")
                for field in (f"Listening    127.0.0.1:{proxy.port}", f"Workers      {proxy.config.get('workers', 1)}",
                              "SNI          1 route", "Fallback     enabled · PROXY v2",
                              "Connections  32", "Handshakes   16", "Buffers      5 MiB reserved",
                              "Timeouts     hello 250ms · connect 5s · idle disabled"):
                    self.assertIn("  │  " + field, lines)

        routes = [{"sni": "example.com", "backend": "192.0.2.1:443"},
                  {"sni": "framed.example.com", "backend": "192.0.2.2:443", "proxy_protocol": 2}]
        with Daemon("192.0.2.1:443", routes=routes, log_format="text", log_level="warn") as proxy:
            proxy.wait_for(lambda: "SIGUSR1 for statistics" in proxy.logs())
            self.assertIn("SNI          2 routes · PROXY v2 on 1\n", proxy.logs())
            self.assertIn("Fallback     disabled\n", proxy.logs())

    def test_json_startup_preserves_filtered_events(self):
        for level in ("error", "warn", "info", "debug", "none"):
            with self.subTest(level=level), Daemon("192.0.2.1:443", log_level=level, adaptive_admission=True,
                                                   per_ip={"max_connections": 24, "rate_per_second": 20}) as proxy:
                proxy.snapshot()
                # Parse every complete line, including anything before the first event.
                events = [json.loads(line) for line in proxy.logs().splitlines(keepends=True) if line.endswith("\n")]
                starts = [event for event in events if event["event"] == "started"]
                workers = proxy.config.get("workers", 1)
                expected = [("info", None)] if level in ("info", "debug") else []
                if workers > 1 and level == "debug":
                    expected.extend(("debug", i) for i in range(workers))
                self.assertCountEqual(expected, [(event["level"], event.get("worker")) for event in starts])
                for event in starts:
                    fields = {"time", "level", "event", "message"}
                    if "worker" in event:
                        fields.add("worker")
                    self.assertEqual(fields, set(event))
                    self.assertRegex(event["message"], rf"^listening on 127\.0\.0\.1:{proxy.port}; "
                                     r"(?:workers=\d+ )?capacity=\d+ handshakes=\d+ buffers=[\d.]+[KM]iB$")

    def test_text_logs_show_rates_cumulative_traffic_and_explicit_totals(self):
        with Origin() as origin, Daemon(origin.address, log_format=None, stats_interval_ms=1000) as proxy:
            wire = hello() + bytes(range(256)) * 8
            with proxy.connect() as client:
                client.sendall(wire)
                client.shutdown(socket.SHUT_WR)
                self.assertEqual(wire, all_bytes(client))
            proxy.wait_for(lambda: "Active 0 | New 1/" in proxy.logs())
            logs = proxy.logs()
            self.assertRegex(logs, r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ INFO  Active 0 \| New 1/\d+s \| "
                             r"↑ [\d.]+ [KMGTPE]?i?B/s  ↓ [\d.]+ [KMGTPE]?i?B/s \| Total ↑ 2\.\d\d KiB  ↓ 2\.\d\d KiB")
            self.assertNotIn("accepted=", logs)
            self.assertNotIn("routed=", logs)
            self.assertNotIn("closed=", logs)
            self.assertNotIn('{"event"', logs)
            self.assertNotIn("DEBUG", logs)
            self.assertNotIn("io_errors=0", logs)
            self.assertNotIn("Zigveil Statistics", logs)
            old = len(logs)
            old_diagnostics = len([e for e in proxy.events() if e.get("event") == "dataplane"])
            proxy.process.send_signal(signal.SIGUSR1)
            proxy.wait_for(lambda: "└─ Other I/O errors  0\n" in proxy.logs()[old:] and
                           (not DIAGNOSTICS or len([e for e in proxy.events() if e.get("event") == "dataplane"]) > old_diagnostics))
            report = proxy.logs()[old:]
            self.assertIn("┌─ Zigveil Statistics", report)
            self.assertIn("Accepted     1    Routed  1    Closed  1", report)
            self.assertIn("Traffic      ↑ 2.", report)
            self.assertNotIn("Disconnects", report)
            self.assertNotIn("pool_stats", report)
            self.assertRegex(report, r"W0 +0 +1 +32 +0 +1 +16 +1 +0\n")
            self.assertRegex(report, r"Staging +\d+\.\d\d +\d+ +1 +0\n")
            self.assertRegex(report, r"│ +1 +0 +0 +0 +1 +example\.com\n")
            # Idle timer ticks must not repeat the same totals or status line.
            stable = proxy.logs()
            time.sleep(1.3)
            self.assertEqual(stable, proxy.logs())
            # An established idle connection also stays quiet between changes.
            with proxy.connect() as client:
                client.sendall(wire)
                self.assertEqual(wire, exact(client, len(wire)))
                hundredths = 2 * len(wire) * 100 // 1024
                total = f"{hundredths // 100}.{hundredths % 100:02d} KiB"
                proxy.wait_for(lambda: any("Active 1 | New " in line and
                                          f"Total ↑ {total}  ↓ {total}\n" in line
                                          for line in proxy.logs()[len(stable):].splitlines(keepends=True)))
                live = proxy.logs()
                time.sleep(1.3)
                self.assertEqual(live, proxy.logs())
                client.shutdown(socket.SHUT_WR)
                self.assertEqual(b"", all_bytes(client))

    def test_live_warning_batches_and_level_filters(self):
        backend = f"127.0.0.1:{free_port()}"
        for level in ("info", "warn", "error", "none"):
            with self.subTest(level=level), Daemon(backend, log_level=level, log_format="text") as proxy:
                if level != "none":
                    proxy.wait_for(lambda: "SIGUSR1 for statistics" in proxy.logs())
                startup = proxy.logs()
                if level == "none":
                    self.assertEqual("", startup)
                for _ in range(5):
                    with proxy.connect() as client:
                        client.sendall(hello())
                        self.assert_closed(client)
                if level in ("info", "warn"):
                    proxy.wait_for(lambda: "WARN  Connect failures 5" in proxy.logs())
                    stable = proxy.logs()
                    self.assertIn(f"last connect {backend} · ECONNREFUSED (111)", stable)
                    time.sleep(1.1)
                    self.assertEqual(stable, proxy.logs())
                    self.assertEqual(1, stable.count("WARN  Connect failures"))
                else:
                    time.sleep(1.3)
                    self.assertEqual(startup, proxy.logs())
                if level == "warn":
                    self.assertNotIn("INFO", proxy.logs())

    def test_runtime_level_cycle_and_snapshot_while_muted(self):
        with Origin() as origin, Daemon(origin.address, log_level="none") as proxy:
            self.assertEqual("", proxy.logs())
            counts = proxy.snapshot()  # An explicit diagnostic bypasses none.
            self.assertEqual(0, counts["accepted"])
            for level in ("error", "warn", "info", "debug", "none"):
                proxy.process.send_signal(signal.SIGUSR2)
                proxy.wait_for(lambda: any(event.get("event") == "log_level" and
                                          event.get("message") == f"log level changed to {level}"
                                          for event in proxy.events()))
            events = proxy.events()
            self.assertEqual(["error", "warn", "info", "debug", "none"],
                             [event["message"].rsplit(" ", 1)[-1] for event in events if event["event"] == "log_level"])
            muted = proxy.logs()
            with proxy.connect() as client:
                wire = hello()
                client.sendall(wire)
                client.shutdown(socket.SHUT_WR)
                self.assertEqual(wire, all_bytes(client))
            time.sleep(0.3)
            self.assertEqual(muted, proxy.logs())
            self.assertEqual(1, proxy.snapshot()["accepted"])
            proxy.process.send_signal(signal.SIGTERM)
            proxy.process.wait(timeout=5)
            self.assertNotIn('"event":"stopped"', proxy.logs())

    def test_text_report_tracks_both_deadlines_across_level_change(self):
        with Origin() as origin, Daemon(
                origin.address, fallback=origin.address, log_format="text", log_level="debug",
                max_connections=17, max_handshakes=9, hello_timeout_ms=250, idle_timeout_ms=250) as proxy:
            with proxy.connect() as client:
                wire = hello()[:10]
                client.sendall(wire)
                self.assertEqual(wire, exact(client, len(wire)))
                self.assert_closed(client)
            proxy.wait_for(lambda: "hello timeout → fallback" in proxy.logs())
            closes = [line for line in proxy.logs().splitlines() if " DEBUG " in line]
            self.assertEqual(1, len(closes))
            self.assertRegex(closes[0], r"#\d+ \| @fallback \| [\d.]+s \| timeout · idle ")
            self.assertRegex(closes[0], r"hello \d+ms connect \d+ms prefix \d+ms staging \d+ms$")
            proxy.process.send_signal(signal.SIGUSR2)
            proxy.wait_for(lambda: "log level changed to none" in proxy.logs())
            with proxy.connect() as client:
                self.assert_closed(client)
            old = len(proxy.logs())
            proxy.process.send_signal(signal.SIGUSR1)
            proxy.wait_for(lambda: "└─ Other I/O errors  0\n" in proxy.logs()[old:])
            report = proxy.logs()[old:]
            workers = proxy.config.get("workers", 1)
            self.assertEqual(1, report.count("┌─ Zigveil Statistics"))
            self.assertIn("Accepted     2    Routed  1    Closed  2", report)
            self.assertIn("Fallback     1 (100.00%)", report)
            self.assertIn("├─ Timeouts     3\n", report)
            self.assertIn("Hello        Empty 1 · Partial 1", report)
            self.assertIn("Connect      0    Prefix  0    Idle  1", report)
            self.assertRegex(report, r"│ +1 +0 +0 +0 +1 +@fallback\n")
            rows = re.findall(r"│  W(\d+) +0 +\d+ +(\d+) +0 +\d+ +(\d+) +(\d+) +0\n", report)
            self.assertEqual(workers, len(rows), report)
            self.assertEqual([17, 9, 2], [sum(int(row[i]) for row in rows) for i in (1, 2, 3)])
            self.assertNotIn(" DEBUG ", report)
            self.assertNotIn(" WARN ", proxy.logs())

    def test_hello_and_idle_deadlines_are_quiet_but_remain_in_diagnostics(self):
        for level in ("info", "debug"):
            with self.subTest(level=level), Origin() as origin, Daemon(
                    origin.address, log_level=level, hello_timeout_ms=250, idle_timeout_ms=250) as proxy:
                with proxy.connect() as client:
                    self.assert_closed(client)
                with proxy.connect() as client:
                    wire = hello()
                    client.sendall(wire)
                    self.assertEqual(wire, exact(client, len(wire)))
                    self.assert_closed(client)
                counts = proxy.snapshot()
                self.assertEqual(2, counts["timeouts"])
                self.assert_io_dimensions(counts, 0)
                events = proxy.events()
                self.assertFalse(any(event.get("level") in ("warn", "error") for event in events))
                closed = [event for event in events if event.get("event") == "connection_closed"]
                self.assertEqual(2 if level == "debug" else 0, len(closed))
                if closed:
                    self.assertIn("reason=timeout phase=hello", closed[0]["message"])
                    self.assertIn("route=example.com | reason=timeout phase=idle", closed[1]["message"])
                    self.assertNotIn("connect_ms=", closed[0]["message"])
                    first = dict(re.findall(r"(\w+_ms)=(\d+)", closed[0]["message"]))
                    self.assertEqual(first["hello_ms"], first["staging_ms"])
                    self.assertGreaterEqual(int(first["hello_ms"]), 250)
                    times = {k: int(v) for k, v in re.findall(r"(\w+_ms)=(\d+)", closed[1]["message"])}
                    self.assertEqual(times["hello_ms"] + times["connect_ms"] + times["prefix_ms"], times["staging_ms"])
                    staging = next(r for r in proxy.records("timing_stats") if r["stage"] == "staging")
                    self.assertEqual(int(first["staging_ms"]) + times["staging_ms"], staging["total_ms"])
                    for event in closed:
                        self.assertRegex(event["message"], r"duration=[\d.]+s")
                self.assertFalse(any(event.get("event") == "connection" for event in events))

    def test_per_ip_stage_connection_and_address_lifetimes(self):
        for ipv6 in (False, True):
            listen = f"[::1]:{free_port(True)}" if ipv6 else f"127.0.0.1:{free_port()}"
            with self.subTest(ipv6=ipv6), Origin() as origin, Daemon(
                    origin.address, listen=listen, hello_timeout_ms=60000, fallback=origin.address,
                    per_ip={"max_connections": 2, "max_handshakes": 1}) as proxy:
                wire = hello()
                with proxy.connect() as relay:
                    proxy.wait_for(lambda: proxy.snapshot()["active"] == 1)
                    with proxy.connect() as rejected:
                        self.assert_closed(rejected)
                    if not ipv6:
                        with socket.create_connection(("127.0.0.1", proxy.port), timeout=5,
                                                      source_address=("127.0.0.2", 0)) as other:
                            other.sendall(wire)
                            other.shutdown(socket.SHUT_WR)
                            self.assertEqual(wire, all_bytes(other))
                        proxy.wait_for(lambda: proxy.snapshot()["active"] == 1)
                    relay.sendall(wire)
                    self.assertEqual(wire, exact(relay, len(wire)))
                    # The prefix has drained. Its slot still counts for max_connections.
                    with proxy.connect() as second:
                        second.sendall(wire)
                        self.assertEqual(wire, exact(second, len(wire)))
                        with proxy.connect() as rejected:
                            self.assert_closed(rejected)
                        counts = proxy.snapshot()
                        self.assertEqual((2, 2, 0), (counts["active"], counts["rejected"], counts["fallback_routed"]))
                        reasons, = proxy.records("rejection_stats")
                        self.assertEqual((1, 1), (reasons["ip_connections"], reasons["ip_handshakes"]))
                    proxy.wait_for(lambda: proxy.snapshot()["active"] == 1)
                    with proxy.connect() as replacement:
                        replacement.sendall(wire)
                        replacement.shutdown(socket.SHUT_WR)
                        self.assertEqual(wire, all_bytes(replacement))
                    relay.sendall(b"still live")
                    self.assertEqual(b"still live", exact(relay, 10))
                self.assert_clean_drain(proxy)
                proxy.wait_for(lambda: all(f"{reason}=1" in proxy.logs() for reason in ("ip_connections", "ip_handshakes")))
                self.assertNotIn("127.0.0.2", proxy.logs())

    def test_per_ip_rate_survives_empty_close_and_refills(self):
        with Origin() as origin, Daemon(origin.address, per_ip={"rate_per_second": 1, "burst": 1}) as proxy:
            with proxy.paused():
                with proxy.connect():
                    pass
                second = proxy.connect()
            with second:
                self.assert_closed(second)
            proxy.wait_for(lambda: "ip_rate=1" in proxy.logs())
            self.assertEqual(1, proxy.snapshot()["rejected"])
            time.sleep(1.05)
            with proxy.connect() as client:
                client.sendall(hello())
                client.shutdown(socket.SHUT_WR)
                self.assertEqual(hello(), all_bytes(client))
            self.assert_clean_drain(proxy)

    def test_adaptive_staging_paces_a_batch_then_recovers_without_spending_ip_quota(self):
        with Origin() as origin, Daemon(
                origin.address, adaptive_admission=True, fallback=origin.address,
                per_ip={"rate_per_second": 1, "burst": 4}, hello_timeout_ms=60000,
                max_connections=16, max_handshakes=4) as proxy, contextlib.ExitStack() as stack:
            with proxy.paused():
                held = [stack.enter_context(proxy.connect()) for _ in range(3)]
                refused = stack.enter_context(proxy.connect())
                refused.sendall(b"never route to fallback")
            self.assert_closed(refused)
            counts = proxy.snapshot()
            self.assertEqual((3, 1, 0), (counts["active"], counts["rejected"], counts["fallback_routed"]))
            pool, = proxy.records("pool_stats")
            self.assertEqual(("pressure", 1, 0), (pool["adaptive"], pool["pressure_entries"], pool["pressure_exits"]))
            self.assertEqual(1, proxy.records("rejection_stats")[0]["admission_paced"])
            # Draining one prefix returns staging to the low mark, even though
            # the relay remains active. The fourth token is still available.
            held[0].sendall(hello())
            self.assertEqual(hello(), exact(held[0], len(hello())))
            with proxy.connect() as fourth:
                fourth.sendall(hello())
                fourth.shutdown(socket.SHUT_WR)
                self.assertEqual(hello(), all_bytes(fourth))
            stack.close()
            self.assert_clean_drain(proxy)
            proxy.wait_for(lambda: "admission_paced=1" in proxy.logs())
            self.assertEqual(1, proxy.snapshot()["rejected"])
            pool, = proxy.records("pool_stats")
            self.assertEqual(("normal", 2, 2), (pool["adaptive"], pool["pressure_entries"], pool["pressure_exits"]))
            self.assertEqual(3, pool["peak_handshakes"])

    def test_adaptive_live_relays_keep_forwarding_and_paced_admission_reopens(self):
        with Origin() as origin, Daemon(
                origin.address, adaptive_admission=True, max_connections=4, max_handshakes=4,
                per_ip={"max_connections": 3}, idle_timeout_ms=0) as proxy, contextlib.ExitStack() as stack:
            wire = hello()
            for _ in range(2):
                client = stack.enter_context(proxy.connect())
                client.sendall(wire)
                self.assertEqual(wire, exact(client, len(wire)))
            with proxy.paused():
                third = stack.enter_context(proxy.connect())
                third.sendall(wire)
                refused = stack.enter_context(proxy.connect())
            self.assert_closed(refused)
            self.assertEqual(wire, exact(third, len(wire)))
            client.sendall(b"still live")
            self.assertEqual(b"still live", exact(client, 10))
            proxy.wait_for(lambda: "admission_paced=1" in proxy.logs())
            time.sleep(1.05)
            # The expired interval allows one admission. An IP denial must
            # neither relax the static limit nor consume that opportunity.
            with proxy.connect() as refused_by_ip:
                self.assert_closed(refused_by_ip)
            with socket.create_connection(("127.0.0.1", proxy.port), timeout=5,
                                          source_address=("127.0.0.2", 0)) as other:
                other.sendall(wire)
                self.assertEqual(wire, exact(other, len(wire)))
                counts = proxy.snapshot()
                self.assertEqual((4, 2), (counts["active"], counts["rejected"]))
            stack.close()
            self.assert_clean_drain(proxy)
            proxy.wait_for(lambda: "ip_connections=1" in proxy.logs())

    def test_admission_warning_identifies_the_exhausted_pool(self):
        for capacity, cause in ((1, "connection_capacity"), (2, "handshake_capacity")):
            with self.subTest(cause=cause), Origin() as origin, Daemon(
                    origin.address, max_connections=capacity, max_handshakes=1) as proxy:
                with proxy.connect():
                    proxy.wait_for(lambda: proxy.snapshot()["active"] == 1)
                    with proxy.connect() as rejected:
                        self.assert_closed(rejected)
                    proxy.wait_for(lambda: any(event.get("event") == "failures" for event in proxy.events()))
                    warnings = [event for event in proxy.events() if event.get("event") == "failures"]
                    self.assertEqual(1, len(warnings))
                    self.assertIn(f"{cause}=1 | last: cause={cause} phase=accept", warnings[0]["message"])
                    self.assertEqual(1, proxy.snapshot()["rejected"])
                    self.assertEqual(1, proxy.records("rejection_stats")[0][cause])

    def test_debug_reset_details_do_not_change_accounting_or_log_payload(self):
        with Origin() as origin, Daemon(origin.address, log_level="debug") as proxy:
            wire = hello() + b"PRIVATE-PAYLOAD-MUST-NOT-APPEAR-IN-LOGS"
            with proxy.connect() as client:
                client.sendall(wire)
                self.assertEqual(wire, exact(client, len(wire)))
                with proxy.paused():
                    client.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                    client.close()
            proxy.wait_for(lambda: any(event.get("event") == "connection_closed" for event in proxy.events()))
            events = proxy.events()
            closed = [event for event in events if event["event"] == "connection_closed"]
            self.assertEqual(1, len(closed))
            self.assertEqual("debug", closed[0]["level"])
            self.assertRegex(closed[0]["message"], r"duration=[\d.]+s \| route=example.com \| reason=io_error phase=relay")
            self.assertIn("side=client operation=socket_error errno=104", closed[0]["message"])
            self.assertFalse(any(event.get("event") == "connection" for event in events))
            self.assertNotIn("PRIVATE-PAYLOAD", proxy.logs())
            self.assertNotIn('"level":"warn"', proxy.logs())
            self.assertFalse(any(e["event"] in ("socket_summary", "client_disconnects", "backend_disconnects") for e in events))
            counts = proxy.snapshot()
            self.assert_io_dimensions(counts, 1)
            self.assertEqual(1, counts["connection_resets"])

    def test_invalid_log_settings_fail_before_listening(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "config.json"
            base = {"listen": f"127.0.0.1:{free_port()}", "routes": [], "fallback": "127.0.0.1:9443"}
            for key, value in (("log_level", "verbose"), ("log_format", "pretty")):
                with self.subTest(key=key):
                    path.write_text(json.dumps({**base, key: value}), encoding="utf-8")
                    result = subprocess.run([BINARY, str(path)], capture_output=True, timeout=5)
                    self.assertNotEqual(0, result.returncode)
                    self.assertEqual(1, result.stderr.count(b"invalid config"))
                    self.assertNotIn(b"listening", result.stderr.lower())

    def test_idle_deadline_slides_with_activity_and_can_be_disabled(self):
        with Origin() as origin:
            with Daemon(origin.address, idle_timeout_ms=500) as proxy:
                with proxy.connect() as client:
                    wire = hello()
                    client.sendall(wire)
                    self.assertEqual(wire, exact(client, len(wire)))
                    for _ in range(10):
                        time.sleep(.1)
                        client.sendall(b"active")
                        self.assertEqual(b"active", exact(client, 6))
                    self.assertEqual(0, proxy.snapshot()["timeouts"])
                    time.sleep(.8)
                    self.assert_closed(client)
            with Daemon(origin.address, idle_timeout_ms=0) as proxy:
                with proxy.connect() as client:
                    wire = hello()
                    client.sendall(wire)
                    self.assertEqual(wire, exact(client, len(wire)))
                    time.sleep(.8)
                    client.sendall(b"still alive")
                    self.assertEqual(b"still alive", exact(client, 11))

    def test_backend_emfile_pauses_admission_for_route_and_timer_fallback(self):
        wire = hello()
        for timer in (False, True):
            with self.subTest(timer=timer), Origin() as origin, Daemon(
                    origin.address, fallback=origin.address, hello_timeout_ms=1000,
                    log_level="debug", max_connections=2, max_handshakes=1,
                    per_ip={"max_connections": 2, "max_handshakes": 1}) as proxy, proxy.connect() as live:
                live.sendall(wire)
                self.assertEqual(wire, exact(live, len(wire)))
                pid = proxy.process.pid
                old = resource.prlimit(pid, resource.RLIMIT_NOFILE)
                baseline = set(os.listdir(f"/proc/{pid}/fd"))
                # Leave exactly one free descriptor, even if the table has holes.
                free = next(i for i in range(len(baseline) + 1) if str(i) not in baseline)
                limit = (free + 1, old[1])
                self.assertIn(0, proxy.epoll_masks())
                with contextlib.ExitStack() as stack:
                    try:
                        with proxy.paused():
                            failed = stack.enter_context(proxy.connect())
                            failed.sendall(wire[:15] if timer else wire)
                            if not timer:
                                resource.prlimit(pid, resource.RLIMIT_NOFILE, limit)
                        if timer:
                            # Finish the accept loop before lowering the limit.
                            # Only the hello deadline should attempt the dial.
                            proxy.wait_for(lambda: proxy.snapshot()["active"] == 2)
                            resource.prlimit(pid, resource.RLIMIT_NOFILE, limit)
                        proxy.wait_for(lambda: 0 not in proxy.epoll_masks())
                        self.assert_closed(failed)
                        live.sendall(b"live")
                        self.assertEqual(b"live", exact(live, 4))
                    finally:
                        resource.prlimit(pid, resource.RLIMIT_NOFILE, old)
                counts = proxy.snapshot()
                self.assert_io_dimensions(counts, 0)
                self.assertEqual((2, 1, 1), (counts["accepted"], counts["active"], counts["closed"]))
                self.assertEqual((1, 0, 0), (counts["connect_failures"], counts["accept_errors"], counts["rejected"]))
                self.assertEqual((int(timer), int(timer)), (counts["timeouts"], counts["fallback_routed"]))
                self.assertEqual(["@fallback" if timer else "example.com"],
                                 [row["route"] for row in proxy.records("route_stats") if row["connect_failures"]])
                self.assertEqual(0, proxy.records("pool_stats")[0]["handshakes"])
                self.assertIn(f"errno={errno.EMFILE}(MFILE)", proxy.logs())
                self.assertEqual(baseline, set(os.listdir(f"/proc/{pid}/fd")))
                # The only free slot, stage and per-IP claims must all be reusable.
                with proxy.connect() as next_client:
                    next_client.sendall(wire)
                    self.assertEqual(wire, exact(next_client, len(wire)))
                    self.assertIn(0, proxy.epoll_masks())

    def test_fd_pressure_pauses_accept_without_busy_loop(self):
        with Origin() as origin, Daemon(origin.address) as proxy:
            pid = proxy.process.pid
            old = resource.prlimit(pid, resource.RLIMIT_NOFILE)
            with proxy.connect() as established:
                wire = hello()
                established.sendall(wire)
                self.assertEqual(wire, exact(established, len(wire)))
                baseline = len(os.listdir(f"/proc/{pid}/fd"))
                for cycle in range(2):
                    errors_before = proxy.snapshot()["accept_errors"]
                    try:
                        resource.prlimit(pid, resource.RLIMIT_NOFILE, (6, old[1]))
                        with proxy.connect() as pending:
                            time.sleep(0.55)
                            established.sendall(b"alive during pressure")
                            self.assertEqual(b"alive during pressure", exact(established, 21))
                            counts = proxy.snapshot()
                            self.assertGreater(counts["accept_errors"], errors_before)
                            self.assertEqual(1, counts["active"])
                            ticks0 = sum(int(x) for x in Path(f"/proc/{pid}/stat").read_text().split()[13:15])
                            time.sleep(0.55)
                            ticks1 = sum(int(x) for x in Path(f"/proc/{pid}/stat").read_text().split()[13:15])
                            self.assertLess((ticks1 - ticks0) / os.sysconf("SC_CLK_TCK"), 0.2)
                            resource.prlimit(pid, resource.RLIMIT_NOFILE, old)
                            payload = wire + bytes([cycle])
                            pending.sendall(payload)
                            self.assertEqual(payload, exact(pending, len(payload)))
                    finally:
                        resource.prlimit(pid, resource.RLIMIT_NOFILE, old)
                    proxy.wait_for(lambda: proxy.snapshot()["active"] == 1)
                    self.assertEqual(baseline, len(os.listdir(f"/proc/{pid}/fd")))

    def test_splice_partial_pipe_allocation_pressure_falls_back_and_reclaims_fds(self):
        if not SPLICE:
            self.skipTest("supply --splice with a splice build")
        payload = bytes(range(256)) * 1024
        with Origin() as origin, Daemon(origin.address, relay_buffer_bytes=65536) as proxy:
            pid = proxy.process.pid
            old = resource.prlimit(pid, resource.RLIMIT_NOFILE)
            with proxy.connect() as client:
                client.sendall(hello())
                self.assertEqual(hello(), exact(client, len(hello())))
                baseline = len(os.listdir(f"/proc/{pid}/fd"))
                try:
                    resource.prlimit(pid, resource.RLIMIT_NOFILE, (baseline + 2, old[1]))
                    with proxy.paused():
                        client.sendall(payload[:65536])
                    client.sendall(payload[65536:])
                    self.assertEqual(payload, exact(client, len(payload)))
                    self.assertEqual(baseline, len(os.listdir(f"/proc/{pid}/fd")))
                    if DIAGNOSTICS:
                        proxy.snapshot()
                        pressure, = proxy.records("dataplane")
                        self.assertGreaterEqual(pressure["pipe2"], 2)
                        self.assertGreater(pressure["pipe_fallbacks"], 0)
                        self.assertEqual(0, pressure["pipe_live"])
                finally:
                    resource.prlimit(pid, resource.RLIMIT_NOFILE, old)
                # The same worker must retry on the existing stream after
                # the one-second cooldown. No reconnect or restart is needed.
                time.sleep(1.05)
                client.sendall(payload)
                self.assertEqual(payload, exact(client, len(payload)))
                self.assertEqual(baseline + 4, len(os.listdir(f"/proc/{pid}/fd")))
                if DIAGNOSTICS:
                    proxy.snapshot()
                    recovered, = proxy.records("dataplane")
                    self.assertEqual(1, recovered["pipe_live"])
                    self.assertGreater(recovered["splice_read_bytes"], 0)
                client.shutdown(socket.SHUT_WR)
                self.assertEqual(b"", client.recv(1))
            proxy.wait_for(lambda: proxy.snapshot()["active"] == 0)
            # Only the two session sockets have gone away.
            self.assertEqual(baseline + 2, len(os.listdir(f"/proc/{pid}/fd")))
            self.assert_io_dimensions(proxy.snapshot(), 0)

    def test_splice_live_pipes_half_close_reset_and_repeated_slot_reuse(self):
        if not SPLICE:
            self.skipTest("supply --splice with a splice build")
        payload = bytes(range(256)) * 512
        with Origin() as origin, Daemon(origin.address, relay_buffer_bytes=65536) as proxy:
            for cycle in range(16):
                with proxy.connect() as client:
                    client.sendall(hello() + payload)
                    self.assertEqual(hello() + payload, exact(client, len(hello()) + len(payload)))
                    client.sendall(payload)
                    self.assertEqual(payload, exact(client, len(payload)))
                    self.assertGreaterEqual(len(os.listdir(f"/proc/{proxy.process.pid}/fd")), 12)
                    if cycle % 3 == 0:
                        client.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                    else:
                        client.shutdown(socket.SHUT_WR)
                        self.assertEqual(b"", client.recv(1))
                proxy.wait_for(lambda: proxy.snapshot()["active"] == 0)
                self.assertEqual(10, len(os.listdir(f"/proc/{proxy.process.pid}/fd")))
            self.assertEqual(16, proxy.snapshot()["closed"])

    def test_v6only_wildcard_routes_to_ipv4_backend_on_same_port(self):
        with Origin() as origin:
            for backend in (origin.address, f"[::ffff:127.0.0.1]:{origin.port}"):
                with Daemon(backend, listen=f"[::]:{origin.port}") as proxy:
                    with socket.create_connection(("::1", origin.port), timeout=5) as client:
                        payload = hello() + b"separate address families"
                        client.sendall(payload)
                        client.shutdown(socket.SHUT_WR)
                        self.assertEqual(payload, all_bytes(client))
                    proxy.wait_for(lambda: proxy.snapshot()["active"] == 0)
                    self.assertEqual(0, proxy.snapshot()["io_errors"])

    def test_hostname_routes_and_fallback_use_startup_resolution(self):
        with Origin() as origin:
            for fallback in (False, True):
                options = {"routes": [], "fallback": f"LoCaLhOsT:{origin.port}"} if fallback else {}
                with Daemon(f"LoCaLhOsT:{origin.port}", **options) as proxy:
                    for _ in range(3):
                        with proxy.connect() as client:
                            payload = hello() + b"hostname backend"
                            client.sendall(payload)
                            client.shutdown(socket.SHUT_WR)
                            self.assertEqual(payload, all_bytes(client))
                    self.assert_clean_drain(proxy)
                    self.assertEqual(1, len(os.listdir(f"/proc/{proxy.process.pid}/task")))

    def test_real_tls_passthrough_and_ipv6_backend(self):
        with tempfile.TemporaryDirectory() as directory:
            cert = str(Path(directory) / "cert.pem")
            key = str(Path(directory) / "key.pem")
            subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                            "-keyout", key, "-out", cert, "-days", "1", "-subj", "/CN=example.com"],
                           check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            server_context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            server_context.load_cert_chain(cert, key)
            def tls_echo(sock):
                with server_context.wrap_socket(sock, server_side=True) as encrypted:
                    encrypted.sendall(encrypted.recv(1024))
            with Origin(tls_echo, ipv6=True) as origin, Daemon(origin.address) as proxy:
                client_context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
                client_context.check_hostname = False
                client_context.verify_mode = ssl.CERT_NONE
                with client_context.wrap_socket(proxy.connect(), server_hostname="example.com") as client:
                    client.sendall(b"encrypted payload")
                    self.assertEqual(b"encrypted payload", client.recv(1024))

    def test_real_tls_raw_route_and_proxy_v2_on_route_and_fallback(self):
        with tempfile.TemporaryDirectory() as directory:
            cert = str(Path(directory) / "cert.pem")
            key = str(Path(directory) / "key.pem")
            subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                            "-keyout", key, "-out", cert, "-days", "1", "-subj", "/CN=example.com"],
                           check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            server_context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            server_context.load_cert_chain(cert, key)
            client_context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
            client_context.check_hostname = False
            client_context.verify_mode = ssl.CERT_NONE
            records = []
            def tls_echo(sock):
                with server_context.wrap_socket(sock, server_side=True) as encrypted:
                    encrypted.sendall(encrypted.recv(1024))
            def framed_tls(sock):
                records.append(read_proxy_v2(sock))
                tls_echo(sock)

            with Origin(tls_echo) as normal, Origin(framed_tls) as fallback:
                routes = [{"sni": "example.com", "backend": normal.address},
                          {"sni": "framed.example.com", "backend": fallback.address, "proxy_protocol": 2}]
                with Daemon(normal.address, routes=routes, fallback=fallback.address, fallback_proxy_protocol=2) as proxy:
                    for name in ("unknown.example.com", None, "framed.example.com", "example.com"):
                        with proxy.connect() as client:
                            expected = proxy_v2_header(client.getsockname(), client.getpeername())
                            with client_context.wrap_socket(client, server_hostname=name) as encrypted:
                                payload = b"encrypted application bytes"
                                encrypted.sendall(payload)
                                self.assertEqual(payload, exact(encrypted, len(payload)))
                            if name != "example.com":
                                self.assertEqual(expected, records[-1])
                    self.assertEqual(3, len(records))
                    counts = proxy.snapshot()
                    self.assertEqual(4, counts["routed"])
                    self.assertEqual(2, counts["fallback_routed"])
                    self.assertEqual(1, counts["unknown_sni"])
                    self.assertEqual(1, counts["missing_sni"])

    def test_config_check_and_rejection_before_bind(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "config.json"
            config = {"listen": f"127.0.0.1:{free_port()}", "routes": [],
                      "fallback": "127.0.0.1:9443", "max_connections": 4, "max_handshakes": 2}
            path.write_text(json.dumps(config), encoding="utf-8")
            result = subprocess.run([BINARY, "--check", str(path)], capture_output=True, timeout=5)
            self.assertEqual(0, result.returncode, result.stderr)
            self.assertIn(b"fallback=true fallback_proxy_protocol=0", result.stderr)
            self.assertIn(b"buffers=655360 bytes", result.stderr)
            self.assertNotIn(b"per-IP table=", result.stderr)
            self.assertNotIn(b"adaptive admission", result.stderr)
            self.assertNotIn(b"Zigveil ", result.stderr)
            config["fallback_proxy_protocol"] = 2
            path.write_text(json.dumps(config), encoding="utf-8")
            result = subprocess.run([BINARY, "--check", str(path)], capture_output=True, timeout=5)
            self.assertEqual(0, result.returncode, result.stderr)
            self.assertIn(b"fallback=true fallback_proxy_protocol=2", result.stderr)
            self.assertIn(b"buffers=655464 bytes", result.stderr)  # Two 52-byte PROXY v2 reservations.
            self.assertNotIn(b"PROXY v2 SNI routes=", result.stderr)
            config["routes"] = [{"sni": "example.com", "backend": "127.0.0.1:9444", "proxy_protocol": 2}]
            config.update(workers=2, per_ip={"max_connections": 3}, adaptive_admission=True)
            path.write_text(json.dumps(config), encoding="utf-8")
            result = subprocess.run([BINARY, "--check", str(path)], capture_output=True, timeout=5)
            self.assertEqual(0, result.returncode, result.stderr)
            self.assertIn(b"buffers=655464 bytes", result.stderr)
            self.assertIn(b"PROXY v2 SNI routes=1", result.stderr)
            self.assertRegex(result.stderr, rb"per-IP table=[1-9]\d* bytes")
            self.assertIn(b"adaptive admission enabled per worker", result.stderr)
            config["unexpected_key"] = True
            path.write_text(json.dumps(config), encoding="utf-8")
            result = subprocess.run([BINARY, str(path)], capture_output=True, timeout=5)
            self.assertNotEqual(0, result.returncode)
            self.assertIn(b"invalid config", result.stderr)
            self.assertNotIn(b"listening", result.stderr.lower())

    def test_check_validates_ipv6_listener_and_destination_socket_constraints(self):
        cases = (
            ("[ff02::1]:443", "[::1]:9443", b"IPv6MulticastListener"),
            ("[::ffff:127.0.0.1]:443", "[::1]:9443", b"IPv4MappedListenerRequiresIPv4"),
            ("[::ffff:7f00:1]:443", "[::1]:9443", b"IPv4MappedListenerRequiresIPv4"),
            ("[fe80::1]:443", "[::1]:9443", b"IPv6LinkLocalRequiresScope"),
            ("[::]:443", "[fe80::1]:9443", b"IPv6LinkLocalRequiresScope"),
            ("[::]:443", "[febf:ffff::1]:9443", b"IPv6LinkLocalRequiresScope"),
            ("[::]:443", "[ff02::1]:9443", b"BackendMustBeUnicast"),
            ("[::]:443", "[::ffff:127.0.0.1]:443", None),
            ("[::1]:443", "[::1]:9443", None),
            ("[2001:db8::192.0.2.1]:443", "[fd00::1]:9443", None),
        )
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "config.json"
            for listen, backend, error in cases:
                for fallback in (False, True):
                    with self.subTest(listen=listen, backend=backend, fallback=fallback):
                        config = {"listen": listen, "routes": [], "max_connections": 4, "max_handshakes": 2}
                        if fallback:
                            config["fallback"] = backend
                        else:
                            config["routes"].append({"sni": "example.com", "backend": backend})
                        path.write_text(json.dumps(config), encoding="utf-8")
                        result = subprocess.run([BINARY, "--check", str(path)], capture_output=True, timeout=5)
                        if error is None:
                            self.assertEqual(0, result.returncode, result.stderr)
                            self.assertIn(b"config valid", result.stderr)
                        else:
                            self.assertEqual(1, result.returncode, result.stderr)
                            self.assertIn(error, result.stderr)
                            self.assertNotIn(b"config valid", result.stderr)

    def test_invalid_proxy_protocol_settings_fail_before_bind(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "config.json"
            base = {"listen": f"127.0.0.1:{free_port()}", "routes": [], "fallback": "127.0.0.1:9444"}
            invalid = [{**base, "fallback_proxy_protocol": value} for value in (1, 3, -1, 256, True)]
            invalid += [{**base, "routes": [{"sni": "example.com", "backend": base["fallback"], "proxy_protocol": value}]}
                        for value in (1, 3, -1, 256, 2.0, True, None, "2")]
            invalid += [{"listen": base["listen"], "routes": [{"sni": "example.com", "backend": base["fallback"]}],
                         "fallback_proxy_protocol": 2},
                        {**base, "listen": "0.0.0.0:443", "fallback": "127.0.0.1:443", "fallback_proxy_protocol": 2}]
            for config in invalid:
                path.write_text(json.dumps(config), encoding="utf-8")
                for flags in ([], ["--check"]):
                    with self.subTest(config=config, flags=flags):
                        result = subprocess.run([BINARY, *flags, str(path)], capture_output=True, timeout=5)
                        self.assertNotEqual(0, result.returncode)
                        self.assertIn(b"invalid config", result.stderr)
                        self.assertNotIn(b"listening", result.stderr.lower())

    def test_self_routes_and_fallback_rejected_before_bind(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "config.json"
            port = free_port()
            cases = ((f"127.0.0.1:{port}", f"127.0.0.1:{port}"),
                     (f"0.0.0.0:{port}", f"127.0.0.2:{port}"),
                     (f"[::]:{port}", f"[::1]:{port}"),
                     (f"0.0.0.0:{port}", f"[::ffff:127.0.0.1]:{port}"))
            for listen, backend in cases:
                for fallback in (False, True):
                    config = {"listen": listen, "routes": [], "max_connections": 4, "max_handshakes": 2}
                    if fallback:
                        config["fallback"] = backend
                    else:
                        config["routes"] = [{"sni": "example.com", "backend": backend}]
                    path.write_text(json.dumps(config), encoding="utf-8")
                    for flags in ([], ["--check"]):
                        with self.subTest(listen=listen, backend=backend, fallback=fallback, flags=flags):
                            result = subprocess.run([BINARY, *flags, str(path)], capture_output=True, timeout=5)
                            self.assertNotEqual(0, result.returncode)
                            self.assertIn(b"BackendEqualsListener", result.stderr)
                            self.assertNotIn(b"listening", result.stderr.lower())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--binary", default=BINARY)
    parser.add_argument("--splice", action="store_true", help="enable kernel pipe ownership regressions")
    parser.add_argument("--diagnostics", action="store_true", help="also wait for the instrumented SIGUSR1 dataplane record")
    args, rest = parser.parse_known_args()
    BINARY = str(Path(args.binary).resolve())
    SPLICE = args.splice
    DIAGNOSTICS = args.diagnostics
    unittest.main(argv=[__file__, *rest], verbosity=2)
