#!/usr/bin/env python3
"""Controlled Linux DNS tests in a private mount namespace (requires root)."""
import argparse
import contextlib
import ipaddress
import json
import os
import socket
import struct
import subprocess
import tempfile
import threading
import unittest
from pathlib import Path

import integration
from integration import Daemon, Origin, all_bytes, free_port, hello


class NameServer:
    def __init__(self, reply_mode="normal"):
        self.reply_mode = reply_mode
        self.flooding = threading.Event()
        self.socket = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.address = f"127.200.{os.getpid() % 250}.{os.getpid() // 250 % 250 + 1}"
        self.socket.bind((self.address, 53))
        self.socket.settimeout(0.1)
        self.records = {}
        self.requests = []
        self.errors = []
        self.stopped = threading.Event()
        self.thread = threading.Thread(target=self.serve, daemon=True)
        self.thread.start()

    def serve(self):
        while not self.stopped.is_set():
            try:
                packet, peer = self.socket.recvfrom(4096)
            except socket.timeout:
                continue
            except OSError:
                return
            try:
                index, labels = 12, []
                while packet[index]:
                    size = packet[index]
                    labels.append(packet[index + 1:index + 1 + size].decode("ascii"))
                    index += size + 1
                index += 1
                kind, query_class = struct.unpack("!HH", packet[index:index + 4])
                if query_class != 1 or kind not in (1, 28):
                    raise AssertionError("unexpected DNS query")
                name = ".".join(labels).lower()
                self.requests.append((name, kind))
                if self.reply_mode == "silent" or (self.reply_mode == "duplicate_a" and kind == 28):
                    continue
                addresses = self.records.get(name)
                answers = []
                for text in addresses or ():
                    addr = ipaddress.ip_address(text)
                    if (kind == 1) != (addr.version == 4):
                        continue
                    answers.append(b"\xc0\x0c" + struct.pack("!HHIH", kind, 1, 60, len(addr.packed)) + addr.packed)
                flags = 0x8183 if addresses is None else 0x8180
                header = packet[:2] + struct.pack("!HHHHH", flags, 1, len(answers), 0, 0)
                response = header + packet[12:index + 4] + b"".join(answers)
                if kind == 1 and self.requests.count((name, kind)) == 1:
                    if self.reply_mode == "tc":
                        response = response[:2] + bytes([response[2] | 2]) + response[3:]
                    elif self.reply_mode == "bad_tail":
                        response = response[:10] + struct.pack("!H", 1) + response[12:]
                if self.reply_mode == "servfail":
                    response = packet[:2] + struct.pack("!HHHHH", 0x8182, 1, 0, 0, 0) + packet[12:index + 4]
                if self.reply_mode == "malformed":
                    response = b"\x00"
                self.socket.sendto(response, peer)
                if self.reply_mode in ("malformed", "duplicate_a"):
                    self.flooding.set()
                    while not self.stopped.is_set():
                        try:
                            self.socket.sendto(response, peer)
                        except ConnectionRefusedError:
                            # The timed-out child has already closed its DNS port.
                            return
            except Exception as exc:
                if not self.stopped.is_set():
                    self.errors.append(exc)

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.stopped.set()
        self.thread.join(timeout=2)
        self.socket.close()
        if self.thread.is_alive() or self.errors:
            raise AssertionError(self.errors or "DNS fixture failed to stop")


@contextlib.contextmanager
def namespace(server, hosts_text="", options="timeout:1 attempts:1", search=""):
    with tempfile.TemporaryDirectory() as directory:
        hosts = Path(directory) / "hosts"
        resolv = Path(directory) / "resolv.conf"
        hosts.write_text(hosts_text, encoding="ascii")
        resolv.write_text(f"nameserver {server.address}\noptions {options}\n"
                          + (f"search {search}\n" if search else ""), encoding="ascii")
        # Only this child's mount namespace sees these files; the host is unchanged.
        script = 'mount --bind "$1" /etc/hosts; mount --bind "$2" /etc/resolv.conf; shift 2; exec "$@"'
        yield ["unshare", "--mount", "--propagation", "private", "sh", "-eu", "-c", script,
               "zigveil-dns", str(hosts), str(resolv)]


class DnsIntegration(unittest.TestCase):
    def transfer(self, proxy):
        with proxy.connect() as client:
            wire = hello() + bytes(range(256)) * 32
            client.sendall(wire)
            client.shutdown(socket.SHUT_WR)
            self.assertEqual(wire, all_bytes(client))
        proxy.wait_for(lambda: proxy.snapshot()["active"] == 0)
        self.assertEqual(0, proxy.snapshot()["io_errors"])
        self.assertEqual(1, len(os.listdir(f"/proc/{proxy.process.pid}/task")))

    def test_dns_many_answers_prefers_ipv4_and_does_not_refresh_during_relay(self):
        with NameServer() as dns, namespace(dns) as prefix, Origin() as origin:
            name = "backend.example.test"
            dns.records[name] = ["127.0.0.1"] + [f"203.0.113.{n}" for n in range(1, 21)] + ["::1"]
            with Daemon(f"BaCkEnD.ExAmPlE.TeSt:{origin.port}", launch_prefix=prefix) as proxy:
                self.transfer(proxy)
                self.assertEqual({(name, 1), (name, 28)}, set(dns.requests))
                before = list(dns.requests)
                dns.records[name] = ["127.0.0.2"]
                self.transfer(proxy)
                self.transfer(proxy)
                self.assertEqual(before, dns.requests)

    def test_retry_only_incomplete_question_after_truncated_or_malformed_answer(self):
        for mode in ("tc", "bad_tail"):
            with (self.subTest(mode=mode), NameServer(mode) as dns,
                  namespace(dns, options="timeout:2 attempts:2") as prefix, Origin() as origin):
                name = "backend.example.test"
                dns.records[name] = ["127.0.0.1"]
                with Daemon(f"{name}:{origin.port}", launch_prefix=prefix) as proxy:
                    self.transfer(proxy)
                self.assertCountEqual([(name, 1), (name, 28), (name, 1)], dns.requests)

    def test_dns_ipv6_only_fallback(self):
        with NameServer() as dns, namespace(dns) as prefix, Origin(ipv6=True) as origin:
            name = "fallback.example.test"
            dns.records[name] = ["::1"]
            with Daemon(origin.address, launch_prefix=prefix, routes=[], fallback=f"{name}.:{origin.port}") as proxy:
                self.transfer(proxy)
                self.assertEqual({(name, 1), (name, 28)}, set(dns.requests))

    def test_overlong_search_candidate_is_skipped_before_bare_lookup(self):
        name = ".".join(("a" * 63, "b" * 63, "c" * 63, "d" * 30))
        with NameServer() as dns, namespace(dns, options="timeout:1 attempts:1 ndots:5", search="e" * 40) as prefix, Origin() as origin:
            dns.records[name] = ["127.0.0.1"]
            with Daemon(f"{name}:{origin.port}", launch_prefix=prefix) as proxy:
                self.transfer(proxy)
            self.assertEqual({(name, 1), (name, 28)}, set(dns.requests))

    def test_valid_search_then_absolute_name_and_hosts_bypass(self):
        with NameServer() as dns, Origin() as origin:
            dns.records["backend.example.test"] = ["127.0.0.1"]
            for endpoint, hosts in (("backend", ""), ("backend.example.test.", ""),
                                    ("backend", "127.0.0.1 BACKEND\n")):
                dns.requests.clear()
                with namespace(dns, hosts, search="bad..suffix example.test") as prefix:
                    with Daemon(f"{endpoint}:{origin.port}", launch_prefix=prefix) as proxy:
                        self.transfer(proxy)
                self.assertEqual(set() if hosts else {("backend.example.test", 1), ("backend.example.test", 28)}, set(dns.requests))

    def test_sequential_hostnames_share_one_synchronous_resolver(self):
        with NameServer() as dns, namespace(dns) as prefix, Origin() as origin:
            names = [f"service{i}.example.test" for i in range(8)]
            for name in names:
                dns.records[name] = ["127.0.0.1"]
            routes = [{"sni": "example.com" if i == 0 else f"site{i}.test",
                       "backend": f"{name}:{origin.port}"} for i, name in enumerate(names[:-1])]
            with Daemon(origin.address, launch_prefix=prefix, routes=routes,
                        fallback=f"{names[-1]}:{origin.port}") as proxy:
                self.transfer(proxy)
                self.assertEqual({(name, kind) for name in names for kind in (1, 28)}, set(dns.requests))

    def test_large_hosts_answer_list_is_drained_without_dns_or_worker_leaks(self):
        with NameServer() as dns, Origin() as origin:
            hosts = "127.0.0.1 backend.example.test\n" * 100
            with namespace(dns, hosts) as prefix, Daemon(f"backend.example.test:{origin.port}", launch_prefix=prefix) as proxy:
                self.transfer(proxy)
                self.assertFalse(dns.requests)

    def test_long_hosts_lines_match_whole_aliases_across_refills(self):
        name = "backend.example.test"
        with NameServer() as dns, Origin() as origin:
            for record in (f"127.0.0.1 {name} " + "alias " * 200 + "\n",
                           "127.0.0.1 ".ljust(508) + name.upper() + "\r\n",
                           "127.0.0.1 " + "x" * 1024 + "\t" + name):
                with self.subTest(length=len(record)), namespace(dns, record) as prefix:
                    with Daemon(f"{name}:{origin.port}", launch_prefix=prefix) as proxy:
                        self.transfer(proxy)
            self.assertFalse(dns.requests)

    def test_hosts_ignore_comments_invalid_addresses_and_oversized_aliases(self):
        name = "backend.example.test"
        hosts = ("127.0.0.2 #" + " " * 600 + name + "\n" +
                 "bad 127.0.0.2 " + name + "\n" +
                 "127.0.0.2 " + name + "x" * 1024 + "\n")
        with NameServer() as dns, Origin() as origin, namespace(dns, hosts) as prefix:
            dns.records[name] = ["127.0.0.1"]
            with Daemon(f"{name}:{origin.port}", launch_prefix=prefix) as proxy:
                self.transfer(proxy)
            self.assertEqual({(name, 1), (name, 28)}, set(dns.requests))

    def test_zero_dns_attempts_is_config_error_before_bind(self):
        with NameServer() as dns, namespace(dns, options="timeout:1 attempts:0 ndots:2", search="example.test") as prefix, tempfile.TemporaryDirectory() as directory:
            dns.records["backend.example.test"] = ["127.0.0.1"]
            for host in ("backend", "backend.example.test."):
                for fallback in (False, True):
                    port = free_port()
                    config = {"listen": f"0.0.0.0:{port}", "routes": [], "max_connections": 4, "max_handshakes": 2}
                    if fallback:
                        config["fallback"] = f"{host}:443"
                    else:
                        config["routes"] = [{"sni": "example.com", "backend": f"{host}:443"}]
                    path = Path(directory) / "config.json"
                    path.write_text(json.dumps(config), encoding="utf-8")
                    for flags in ([], ["--check"]):
                        with self.subTest(host=host, fallback=fallback, flags=flags):
                            result = subprocess.run([*prefix, integration.BINARY, *flags, str(path)],
                                                    capture_output=True, timeout=5)
                            self.assertNotEqual(0, result.returncode)
                            self.assertIn(b"invalid config", result.stderr)
                            self.assertIn(b"InvalidDnsAttempts", result.stderr)
                            self.assertNotIn(b"listening", result.stderr.lower())
            self.assertFalse(dns.requests)

    def test_hosts_and_localhost_do_not_require_dns_attempts(self):
        with NameServer() as dns, Origin() as origin:
            for endpoint, hosts in (("localhost", ""), ("backend.localhost.", ""),
                                    ("backend.example.test", "127.0.0.1 backend.example.test\n")):
                with namespace(dns, hosts, options="timeout:1 attempts:0") as prefix:
                    with Daemon(f"{endpoint}:{origin.port}", launch_prefix=prefix) as proxy:
                        self.transfer(proxy)
            self.assertFalse(dns.requests)

    def test_dns_deadline_survives_silence_and_continuous_discarded_replies(self):
        for reply_mode in ("silent", "malformed", "duplicate_a", "servfail"):
            for flags in ([], ["--check"]):
                with (self.subTest(reply_mode=reply_mode, flags=flags),
                      NameServer(reply_mode) as dns, namespace(dns) as prefix,
                      tempfile.TemporaryDirectory() as directory):
                    name = "backend.example.test"
                    dns.records[name] = ["127.0.0.1"]
                    config = {"listen": f"0.0.0.0:{free_port()}",
                              "routes": [{"sni": "example.com", "backend": f"{name}:443"}],
                              "max_connections": 4, "max_handshakes": 2}
                    path = Path(directory) / "config.json"
                    path.write_text(json.dumps(config), encoding="utf-8")
                    result = subprocess.run([*prefix, integration.BINARY, *flags, str(path)],
                                            capture_output=True, timeout=5)
                    self.assertNotEqual(0, result.returncode)
                    self.assertIn(b"NameServerFailure", result.stderr)
                    self.assertNotIn(b"listening", result.stderr.lower())
                    self.assertTrue(dns.requests)
                    self.assertEqual(reply_mode in ("malformed", "duplicate_a"), dns.flooding.is_set())
                    if reply_mode == "servfail":
                        self.assertCountEqual([(name, 1), (name, 28)], dns.requests)

    def test_dns_failures_and_resolved_self_targets_rejected_before_bind(self):
        with NameServer() as dns, namespace(dns) as prefix, tempfile.TemporaryDirectory() as directory:
            dns.records["self.example.test"] = ["127.0.0.1"]
            for host in ("missing.example.test", "self.example.test"):
                for fallback in (False, True):
                    port = free_port()
                    config = {"listen": f"0.0.0.0:{port}", "routes": [], "max_connections": 4, "max_handshakes": 2}
                    if fallback:
                        config["fallback"] = f"{host}:{port}"
                    else:
                        config["routes"] = [{"sni": "example.com", "backend": f"{host}:{port}"}]
                    path = Path(directory) / "config.json"
                    path.write_text(json.dumps(config), encoding="utf-8")
                    for flags in ([], ["--check"]):
                        with self.subTest(host=host, fallback=fallback, flags=flags):
                            result = subprocess.run([*prefix, integration.BINARY, *flags, str(path)],
                                                    capture_output=True, timeout=5)
                            self.assertNotEqual(0, result.returncode)
                            self.assertIn(b"invalid config", result.stderr)
                            if host.startswith("self."):
                                self.assertIn(b"BackendEqualsListener", result.stderr)
                            else:
                                self.assertIn(b"NoAddressReturned", result.stderr)
                            self.assertNotIn(b"listening", result.stderr.lower())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--binary", default=integration.BINARY)
    args, rest = parser.parse_known_args()
    if os.geteuid() != 0:
        parser.error("controlled DNS tests require a disposable root-capable Linux environment")
    integration.BINARY = str(Path(args.binary).resolve())
    unittest.main(argv=[__file__, *rest], verbosity=2)
