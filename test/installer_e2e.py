#!/usr/bin/env python3
"""Install, update and reject a bad preflight on a disposable Linux systemd host."""
import argparse
import json
import os
import socket
import subprocess
import tempfile
import time
import uuid
from pathlib import Path

from integration import Origin, all_bytes, free_port, hello

ROOT = Path(__file__).resolve().parent.parent


def command(*args, check=True, env=None):
    result = subprocess.run(args, capture_output=True, text=True, timeout=180, env=env)
    if check and result.returncode:
        raise AssertionError(result.stdout + result.stderr)
    return result


def verify_stream(port):
    with socket.create_connection(("127.0.0.1", port), timeout=5) as client:
        client.settimeout(5)
        payload = hello(fragment=2) + os.urandom(128 * 1024)
        client.sendall(payload)
        client.shutdown(socket.SHUT_WR)
        assert all_bytes(client) == payload


def verify_install_path_guards():
    # Hosted runners may deliberately make /opt group-writable for tool installs.
    with tempfile.TemporaryDirectory(prefix="zigveil-path-guards-", dir="/root") as directory:
        root = Path(directory)
        victim = root / "victim"
        victim.write_bytes(b"preserve this file\n")
        cases = []
        symlinked = root / "symlinked-lock"
        symlinked.mkdir(mode=0o700)
        (symlinked / ".install.lock").symlink_to(victim)
        cases.append((symlinked, "regular lock file"))
        writable = root / "writable"
        writable.mkdir()
        writable.chmod(0o777)
        cases.append((writable / "install", "group/other-writable"))
        unowned = root / "unowned"
        unowned.mkdir(mode=0o700)
        os.chown(unowned, 65534, 65534)
        cases.append((unowned, "root-owned"))
        for install_dir, error in cases:
            env = dict(os.environ, INSTALL_DIR=str(install_dir), INSTALL_DOCKER="false",
                       SNI="", BACKEND="", CONFIG_SOURCE="", GHCR_USER="", GHCR_TOKEN="")
            result = command("bash", str(ROOT / "deploy/install_docker_compose.sh"), env=env, check=False)
            assert result.returncode and error in result.stderr, result.stdout + result.stderr
            assert victim.read_bytes() == b"preserve this file\n"
        regular = root / "regular-lock"
        regular.mkdir(mode=0o700)
        lock = regular / ".install.lock"
        lock.write_bytes(b"keep lock contents\n")
        lock.chmod(0o600)
        env = dict(os.environ, INSTALL_DIR=str(regular), INSTALL_DOCKER="false",
                   SNI="", BACKEND="", CONFIG_SOURCE="", GHCR_USER="", GHCR_TOKEN="")
        result = command("bash", str(ROOT / "deploy/install_docker_compose.sh"), env=env, check=False)
        assert result.returncode and "First install needs" in result.stderr, result.stdout + result.stderr
        assert lock.read_bytes() == b"keep lock contents\n"


def verify_automatic_image_selection(image, repository, env, port):
    flags = next((line.split(":", 1)[1].split() for line in Path("/proc/cpuinfo").read_text().splitlines()
                  if line.startswith("flags") and ":" in line), [])
    required = set("cx16 lahf_lm popcnt pni ssse3 sse4_1 sse4_2 avx avx2 bmi1 bmi2 f16c fma movbe xsave".split())
    if os.uname().machine != "x86_64" or not required.issubset(flags) or not {"lzcnt", "abm"}.intersection(flags):
        print("Skipping automatic amd64-v3 selection on an incompatible CPU")
        return

    generic = repository + ":latest"
    optimized = generic + "-amd64-v3"
    automatic = dict(env, IMAGE="", DEFAULT_IMAGE_REPO=repository, DEFAULT_IMAGE_TAG="latest",
                     AUTO_IMAGE_CPU_VARIANT="true")

    def update(expected):
        result = command("bash", str(ROOT / "deploy/install_docker_compose.sh"), env=automatic)
        settings = (Path(env["INSTALL_DIR"]) / ".env").read_text().splitlines()
        assert f"ZIGVEIL_IMAGE={expected}" in settings, result.stdout + result.stderr
        running = command("docker", "inspect", "-f", "{{.Image}}", "zigveil").stdout.strip()
        assert running == command("docker", "image", "inspect", "-f", "{{.Id}}", expected).stdout.strip()
        verify_stream(port)

    # Use the same CI binary for both profiles. Only the revision labels change.
    def publish(tag, revision):
        command("docker", "commit", "--change", f"LABEL org.opencontainers.image.revision={revision}",
                container, tag)
        command("docker", "push", tag)

    container = command("docker", "create", image).stdout.strip()
    try:
        publish(generic, "a" * 40)
        publish(optimized, "a" * 40)
        update(optimized)
        # Only latest advanced. The previous v3 tag still pulls successfully.
        publish(generic, "b" * 40)
        update(generic)
        publish(optimized, "unknown")
        update(generic)
        print("Automatic image selection passed for matching, stale and invalid v3 revisions")
    finally:
        command("docker", "rm", container, check=False)


def run(image):
    assert os.geteuid() == 0, "Run on a disposable host as root"
    unit = Path("/etc/systemd/system/zigveil.service")
    assert not unit.exists(), "The test requires a host without Zigveil installed"
    assert command("docker", "inspect", "zigveil", check=False).returncode != 0, "A Zigveil container already exists"
    verify_install_path_guards()
    registry = "zigveil-registry-" + uuid.uuid4().hex[:12]
    registry_port = free_port()
    registry_image = f"127.0.0.1:{registry_port}/zigveil:e2e"
    command("docker", "run", "-d", "--name", registry, "-p", f"127.0.0.1:{registry_port}:5000", "registry:3")
    try:
        command("docker", "tag", image, registry_image)
        for attempt in range(30):
            pushed = command("docker", "push", registry_image, check=False)
            if pushed.returncode == 0:
                break
            time.sleep(.2)
        else:
            raise AssertionError(pushed.stdout + pushed.stderr)
        with tempfile.TemporaryDirectory(prefix="zigveil-installer-", dir="/root") as directory, Origin() as origin:
            install_dir = Path(directory) / "install"
            port = free_port()
            env = dict(os.environ, INSTALL_DIR=str(install_dir), REPO_RAW_URL=ROOT.as_uri(),
                       IMAGE=registry_image, INSTALL_DOCKER="false", LISTEN=f"127.0.0.1:{port}",
                       SNI="example.com", BACKEND=origin.address)
            try:
                result = command("bash", str(ROOT / "deploy/install_docker_compose.sh"), env=env)
                print(result.stdout)
                config = install_dir / "config.json"
                original = config.read_bytes()
                assert config.stat().st_mode & 0o777 == 0o600
                assert config.stat().st_uid == 0
                assert json.loads(original)["routes"][0]["backend"] == origin.address
                command("systemctl", "is-enabled", "--quiet", "zigveil.service")
                command("systemctl", "is-active", "--quiet", "zigveil.service")
                verify_stream(port)
                # An operator may mute logs before an update. Readiness and the
                # explicit --check preflight must not depend on INFO messages.
                muted = json.loads(original)
                muted["log_level"] = "none"
                muted["workers"] = 2
                config.write_text(json.dumps(muted), encoding="utf-8")
                original = config.read_bytes()
                environment = (install_dir / ".env").read_bytes()
                pid = command("docker", "inspect", "-f", "{{.State.Pid}}", "zigveil").stdout.strip()
                # Enough for the container runtime, below Zigveil's two-worker minimum.
                bad_env = dict(env, NOFILE_LIMIT="1024")
                bad = command("bash", str(ROOT / "deploy/install_docker_compose.sh"), env=bad_env, check=False)
                assert bad.returncode and "RaiseRLIMIT_NOFILE" in bad.stdout + bad.stderr, bad.stdout + bad.stderr
                assert config.read_bytes() == original
                assert (install_dir / ".env").read_bytes() == environment
                assert command("docker", "inspect", "-f", "{{.State.Pid}}", "zigveil").stdout.strip() == pid
                verify_stream(port)
                # Limit fault injection to this installer invocation. systemd
                # and the container still run the real service unmodified.
                probes = Path(directory) / "probes"
                update_env = dict(env, SNI="example.org", BACKEND="127.0.0.1:1",
                                  BASH_ENV=str(ROOT / "test/installer_readiness.bash"),
                                  PROBE_LOG=str(probes))
                result = command("bash", str(ROOT / "deploy/install_docker_compose.sh"), env=update_env)
                print(result.stdout)
                assert config.read_bytes() == original
                running = command("docker", "inspect", "-f", "{{.State.Pid}}", "zigveil").stdout.strip()
                samples = probes.read_text().splitlines()
                assert len(samples) >= 5 and samples[:3] == [samples[0]] * 3, samples
                # The update itself must replace the old PID even before the
                # extra restart injected between readiness samples.
                assert samples[0] != f"/proc/{pid}/fd" and running != pid, samples
                assert samples[0] != f"/proc/{running}/fd", samples
                assert samples[-2:] == [f"/proc/{running}/fd"] * 2, samples
                verify_stream(port)
                logs = command("docker", "logs", "zigveil")
                assert logs.stdout + logs.stderr == "", logs
                verify_automatic_image_selection(image, registry_image.rsplit(":", 1)[0], env, port)
                assert config.read_bytes() == original
            finally:
                print(command("journalctl", "-u", "zigveil.service", "--no-pager", "-n", "80", check=False).stdout)
                command("systemctl", "disable", "--now", "zigveil.service", check=False)
                command("docker", "rm", "-f", "zigveil", check=False)
                if unit.exists():
                    unit.unlink()
                command("systemctl", "daemon-reload")
                command("systemctl", "reset-failed", "zigveil.service", check=False)
    finally:
        command("docker", "rm", "-f", registry, check=False)
    print("Installer E2E passed: install, stream, failed preflight, preserved config and update")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--image", required=True)
    run(parser.parse_args().image)
