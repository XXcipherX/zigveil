# Zigveil

[![Linux CI](https://github.com/XXcipherX/zigveil/actions/workflows/ci.yml/badge.svg)](https://github.com/XXcipherX/zigveil/actions/workflows/ci.yml)
[![Zig 0.17.1](https://img.shields.io/badge/Zig-0.17.1-f7a41d)](https://ziglang.org/news/0.17.1-released/)
[![MIT](https://img.shields.io/badge/license-MIT-blue)](LICENSE)

A small Linux TCP passthrough proxy in Zig. Zigveil inspects the first TLS
ClientHello, selects a fixed backend by SNI, then relays both byte streams unchanged.
An optional default backend receives unclassified input. Each SNI route and the
default backend can independently opt into [PROXY v2](#proxy-protocol-v2).
It is designed for long-lived encrypted tunnels, continuous downloads and opaque
TCP-over-TLS services.

```text
client ── TCP :443 ── Zigveil ── TCP ── selected backend
                      │
                 ClientHello → exact SNI lookup
                 all received bytes → backend unchanged
```

TLS stays between the client and backend. Zigveil has no certificates or private
keys, does not terminate or decrypt TLS, and does not inspect application traffic.
SNI routes require a compatible initial TLS ClientHello. An optional default
backend receives input that cannot select a route; after selection the stream is opaque.

## Scope

- IPv4/IPv6 or hostname backends, exact ASCII SNI names and an optional fallback.
- One process with 1..16 serving owners, each with its own level-triggered epoll.
- Startup-reserved pools and fixed rings; no serving-path heap allocation.
- Optional process-wide per-IP limits on staging, live connections and admission rate.
- Optional adaptive admission based on each worker's remaining local capacity.
- Partial I/O, bounded backpressure, independent EOF/FIN in both directions.
- Absolute hello/connect/prefix deadlines and optional relay idle timeout.
- Readable live logs, configurable levels and optional JSON counter snapshots.
- Standard library only; no third-party Zig dependencies or libc requirement.

There is no HTTP handling, TLS termination, DNS refresh while serving, routing reload, regex,
load balancing or QUIC/UDP support. Backend TCP peers see the proxy's IP address.
PROXY v2 lets a compatible listener recover the original TCP endpoints.

## Build and test

Use exactly **Zig 0.17.1**, without a prerelease or build suffix. Supported targets
are Linux x86_64 and aarch64.

```sh
git clone https://github.com/XXcipherX/zigveil.git
cd zigveil
zig build -Doptimize=fast
zig build test
zig build fuzz -Doptimize=safe
python3 test/integration.py --binary zig-out/bin/zigveil --splice
```

`zig build` also supports debug and safe. An explicit target can be supplied
with `-Dtarget=x86_64-linux`. The build rejects other operating systems and Zig
versions. No package manifest is needed because the build has no dependencies.
The default build uses a portable baseline CPU. Select `-Dcpu=x86_64_v3` explicitly
for that x86_64 profile; `-Dcpu=native` targets the build host's CPU.
Integration tests use Python 3 and OpenSSL; neither is required by the daemon.

`zigveil --version` reports the release, the first eight hex digits of the source
commit and the compiled CPU profile. For example, a v3 binary prints
`zigveil 2.0.0 (a1b2c3d4, amd64-v3, Zig 0.17.1, Linux epoll)`.
Baseline binaries report `amd64` or `arm64`. A baseline x86_64 binary still
reports `amd64` on a v3-capable host.
Native builds use the `-native` suffix and explicit feature overrides use `-custom`.
In a Git checkout the build reads `HEAD`. Local edits do not change this ID.
For a source archive, pass the full commit ID with `-Drevision=<commit>`.
The revision reads `unknown` when Git metadata is unavailable and no ID was supplied.

GitHub Actions verifies formatting, builds debug, safe and fast, runs
deterministic unit tests in all three modes, runs parser mutations with safety
checks, exercises real Linux sockets in debug and fast, and smoke-tests the benchmark
tools on native runners with amd64/arm64 baseline and amd64 `x86_64_v3` CPU settings.
It also exercises fast/safe Docker images for amd64, arm64 and
amd64-v3, checks PIE and verifies the Compose installer/update flow. Linux CI
caches the official Zig release archive and verifies its pinned SHA-256 checksum
before every extraction.

Changes limited to the root guides and Markdown under `docs/`, `.agent/`, or the
benchmark/test README files use a short documentation-only path. The **CI result**
job states which verification ran; code, configuration, tests, build and workflow
changes retain the complete matrix. A manual **Linux CI** run always selects full
verification, including for a documentation-only commit. A later push to the
same branch leaves earlier Linux CI runs active.

The manual **Benchmarks** workflow measures bulk, latency and connection churn
with direct-origin controls on native amd64/arm64 runners. Set the JSON options to
`{"compare":"workers"}` for a single process with 1/2/4 workers, or select amd64
and `{"compare":"amd64-v3"}` for a paired CPU profile run. Results and environment
metadata are saved as artifacts; see the [benchmark guide](bench/README.md#paired-measurements).

## Configure and run

```json
{
  "listen": "0.0.0.0:443",
  "routes": [
    { "sni": "example.com", "backend": "203.0.113.10:443" },
    { "sni": "example.org", "backend": "203.0.113.20:443" },
    { "sni": "example.net", "backend": "203.0.113.30:443" }
  ]
}
```

The addresses above are documentation examples; replace them with your backends.
Route names match case-insensitively after ASCII lowercasing. Use punycode for
internationalized domains. Wildcards, trailing dots, empty labels, IP literals as
SNI and labels longer than 63 bytes are rejected. Hostnames are at most 253 bytes.
Use `[2001:db8::10]:443` for IPv6 endpoints. Zig 0.17.1 also accepts a dotted
IPv4 suffix such as `[2001:db8::192.0.2.1]:443`. Of the IPv6 literals, only
IPv4-mapped addresses (`::ffff:0:0/96`) count as IPv4 for backend validation.
IPv6 listeners use `IPV6_V6ONLY`. Use a native IPv4 listener for a mapped address.
The IPv6 wildcard `[::]` is valid for listening. IPv6 multicast and link-local
addresses are rejected for listeners and backends. Zigveil has no interface
scope setting for link-local addresses.
Ports are mandatory and nonzero. Backends also accept `backend.example.com:443`.
The same formats work for `fallback`.
The listener remains a numeric IP endpoint. Backend names use ASCII DNS labels
or punycode; an optional final dot marks an absolute name. URLs, paths and omitted
ports are rejected. All ports, including the listener, must be ASCII decimal
digits in the range 1–65535. Leading zeros are allowed. Signs and underscores
are rejected.

Hostnames are resolved once during startup, including `--check`, using `/etc/hosts`
and `/etc/resolv.conf`. Routes and fallback share a result across case and port
variations. Names with and without a final dot are distinct. Hosts aliases are matched as whole fields, even on lines
longer than the read buffer. The first IPv4 result is preferred; if none exists, the
first IPv6 result is selected. Resolution failure prevents startup. The selected
IP undergoes the same unicast and self-target validation as a numeric backend.
Resolution runs synchronously and finishes before listening. Serving performs no
DNS lookup, address rotation or retry across alternative addresses; restart to
pick up DNS changes. `--check` verifies resolution and config, not TCP reachability.
Relative names follow the resolver's search/ndots settings. Invalid or overlong
search candidates are skipped before DNS query construction; the original name
is still tried. Each lookup uses one resolver configuration snapshot.
`attempts:0` in `/etc/resolv.conf` fails DNS-dependent startup with
`InvalidDnsAttempts`. Hosts-file and localhost matches do not need DNS settings.
Each queried name has an absolute DNS deadline based on the resolver timeout.
An immediate send failure for one nameserver still allows queries to the
remaining compatible nameservers within that attempt.
Truncation, malformed responses and SERVFAIL leave the query pending for
other servers or the next scheduled attempt. This UDP resolver has no TCP
fallback. The resolver's `attempts` setting bounds the number of rounds.
Retry deadlines stay within that limit; malformed packets and duplicate replies
cannot extend it. Expiry fails with `NameServerFailure` before listening.

```sh
# Default capacity needs at least 2060 fds; keep room for the service environment.
ulimit -n 4096
./zig-out/bin/zigveil --check examples/zigveil.json
./zig-out/bin/zigveil examples/zigveil.json
```

Binding port 443 needs the appropriate OS privilege. The supplied
[systemd unit](deploy/zigveil.service) grants only `CAP_NET_BIND_SERVICE` to a
dedicated user. For an unprivileged smoke deployment, change the listener to 8443.

Use JSON strings for addresses, SNI names and log settings, and JSON booleans
for switches. Integer fields require unsigned decimal digits without quotes,
fractions or exponents. Numeric log tags and byte arrays are rejected.

Configuration is fully validated before listening. Unknown or repeated JSON keys, duplicate
canonical route names, invalid endpoints and unreasonable resource limits fail
startup. The config file is capped at 1 MiB. `--check` validates without binding.
Changing configuration requires a restart.

## Serving workers

Set `"workers": 2`, `4` or `8` to use more serving CPUs when many active streams
saturate a single owner. The default remains `1`: no additional serving thread,
controller loop or worker atomics run in that mode. Explicit integers 1..16 are
supported; `0` is rejected. Affinity, CPU quotas, network limits and competing work
make CPU-count-only auto selection unreliable, so there is no auto mode or CPU pinning.
Additional workers do not accelerate the user-space relay of one TCP session.

One container named `zigveil` still runs one process. Each worker owns its listener,
epoll, connection/staging pools, rings, timers, counters and shared splice pair.
Linux SO_REUSEPORT selects a listener for new connections by a flow hash; it does
not balance bytes, inspect free slots or migrate accepted sessions between workers.
`workers > 1` enables reuseport internally regardless of `reuse_port`; with one
worker, `reuse_port` retains its existing explicit meaning.

`max_connections` and `max_handshakes` remain totals for the whole process.
Divide each by N, assigning its remainder to the first workers. No worker may have
zero capacity, so both totals must be at least N. The total buffer reservation is
unchanged: default 1024 connections/64 staging slots still reserve 132 MiB across
all workers. Local exhaustion can reject traffic while another worker has free
slots; there is no cross-worker socket or buffer transfer. Keep capacity headroom.
Metadata, stacks and kernel TCP memory are additional. Zig native threads reserve
16 MiB of virtual stack each by default; that is not a fixed RSS charge.

For N=1, the fd requirement remains `2*C+12` (`2*C+8` without splice).
For N>1, it is `2*C+8*N+8` (`2*C+4*N+8` without splice), including control fds
and per-owner pipes. `--check` validates this before serving.

The main thread receives process signals and wakes every owner through its own
eventfd. SIGTERM/SIGINT close active sessions immediately and join all workers;
there is no drain window. Failure of one event loop stops its peers. An owner
without progress for over 30 seconds triggers process exit; Docker/systemd can
then restart it. These limits are emergency bounds, not normal stop delays.

INFO traffic and explicit totals are process aggregates. SIGUSR1 shows each
[worker's pool occupancy](#reading-a-sigusr1-snapshot) in text. JSON also
includes `worker_stats` for each owner. Worker events include the worker ID.
SIGUSR2 changes every worker to the same level before announcing the change.
Log writes are serialized as complete bounded lines, with no log lock
on recv/send/splice. Slow stderr still causes logging backpressure.
If the reader of a stderr pipe exits, failed log writes are dropped and the
daemon continues serving.
Live snapshots cover nearby owner sampling times, not one atomic instant.
Final totals after joins are complete. The uncommon errno gauge reports the
latest published fatal cause and is never added across workers.

Compose pull/recreate and `systemctl restart zigveil` keep their current workflow.
Change workers in the mounted config and recreate the single container.

Validation rejects exact listener targets and same-port loopback targets covered
by wildcard listeners: IPv4 `127/8` and IPv6 `::1`. This applies to routes and
fallback, including mapped IPv4 destinations. IPv6 listeners are V6ONLY, so an
IPv4 backend on the same port remains independent. Other local interface addresses,
NAT and indirect routing loops require operator checks; interfaces are not discovered.

| Optional key | Default | Meaning |
| --- | --- | --- |
| `workers` | `1` | Serving owners per process; explicit integer 1..16; no auto mode |
| `fallback` | `null` | Default pre-routing backend; accepts an IP or hostname with port |
| `routes[].proxy_protocol` | `0` | `0` sends a raw stream, `2` prepends PROXY v2 on this SNI route |
| `fallback_proxy_protocol` | `0` | Same framing choice for fallback only. `2` requires `fallback` |
| `max_connections` | `1024` | Total slots per process; range 1..65536 |
| `max_handshakes` | `64` | Total staging slots per process; range 1..max_connections |
| `per_ip` | `{}` | Optional [source address limits](#per-ip-resource-protection), all disabled by default |
| `adaptive_admission` | `false` | Enable [worker-local pacing](#adaptive-admission-control) under pool pressure |
| `relay_buffer_bytes` | `65536` | Per direction; powers of two from 4096..65536 |
| `hello_timeout_ms` | `5000` | Absolute pre-routing deadline; range 250..60000 |
| `connect_timeout_ms` | `5000` | Separate absolute connect and prefix-send deadlines |
| `idle_timeout_ms` | `300000` | Successful-I/O idle deadline; `0` disables it |
| `tcp_keepalive` | `null` | Optional object with `idle_seconds`, `interval_seconds`, `probes`; enable TCP keepalive on both socket sides |
| `tcp_user_timeout_ms` | `0` | Optional Linux TCP retry/zero-window limit; range 0..2147483647 ms; `0` leaves kernel settings unchanged |
| `stats_interval_ms` | `30000` | Traffic summary interval; `0` disables summaries, while live warnings remain enabled |
| `log_level` | `"info"` | `error`, `warn`, `info`, `debug` or `none` |
| `log_format` | `"text"` | Readable `text` or machine-readable `json` |
| `reuse_port` | `false` | Allow independent processes to share a single-owner listener; multiple workers enable it internally |

TCP liveness options are independent and opt in. Omitting them preserves previous
behavior without extra socket-option calls. Both apply once to admitted client
sockets and backend sockets before connect; the listener is unchanged. A failed
setup closes that socket and reports the exact errno, rather than continuing with
partially applied settings.

An explicit example of optional fields to add to your config:

```json
{
  "tcp_keepalive": { "idle_seconds": 180, "interval_seconds": 15, "probes": 5 },
  "tcp_user_timeout_ms": 120000
}
```

All three keepalive fields are required when the object is present. Idle and
interval values are seconds in 1..32767; probes is 1..127. Keepalive checks a
quiet peer with kernel probes once the idle period expires; queued/unacknowledged
data uses TCP retransmission instead. It can detect silent disconnection when
application idle expiry is disabled or long, but sends extra packets. Short
settings can interrupt a healthy connection during a temporary outage.

`tcp_user_timeout_ms` limits unacknowledged transmitted data and kernel-buffered
data stalled by a zero window. It does not bound unsent data in Zigveil's rings
or detect a completely quiet peer by itself. With keepalive it replaces the
probe-count failure criterion: Linux evaluates elapsed idle time after at least
one unanswered probe, without changing probe cadence. These fields are not a
universal failure-time formula or a recommended preset for every network.

The existing hello/connect/prefix deadlines remain in force; some Linux SYN
retry paths also consult user timeout, so the kernel may fail a connect earlier.
`idle_timeout_ms` still measures successful stream I/O. Probes and ACKs do not
update that activity or traffic totals, and a healthy quiet connection can still
reach its configured application idle deadline. Kernel ETIMEDOUT follows ordinary
connect/I/O errno accounting; the `timeouts` counter tracks application deadlines.
See [Linux TCP options](https://man7.org/linux/man-pages/man7/tcp.7.html) and the
[kernel timers](https://github.com/torvalds/linux/blob/master/net/ipv4/tcp_timer.c).

### Per-IP resource protection

The optional `per_ip` object limits new TCP admissions across all workers of
one process. For example, a deployment with 64 staging slots and 1024 connection
slots could add this field after checking legitimate bursts on its busiest NAT.

```json
"per_ip": {
  "max_handshakes": 8,
  "max_connections": 64,
  "rate_per_second": 20,
  "burst": 40
}
```

| Integer field | Meaning |
| --- | --- |
| `max_handshakes` | Staging slots held by this IP, from admission through ClientHello, backend connect and complete prefix send. At most the process `max_handshakes`. |
| `max_connections` | Live slots including handshakes and half-closed streams. At most the process `max_connections`. |
| `rate_per_second` | New admissions per second averaged over time, up to 1,000,000. The token bucket computes refill from elapsed monotonic nanoseconds. |
| `burst` | Initial and maximum tokens. Omitted or zero uses one second of rate. A positive burst requires a rate and cannot exceed 60 seconds of rate or 1,000,000. |

Each of the first three limits is independent and defaults to zero (off).
The key is the TCP peer's exact IPv4 or IPv6 address, ignoring the port.
Mapped IPv4 uses the IPv4 key. A CGNAT gateway, VPN exit or upstream proxy can
represent many users. Size limits for their combined demand or leave them off.
Different IPv6 addresses have separate budgets. External reuseport processes
also have separate budgets. Client data cannot supply a different identity.

Local capacity and concurrent limits are checked before spending a token.
An admission consumes one token even if socket setup, parsing or connect fails.
Closing returns concurrent capacity immediately and leaves rate history intact.
Excess sockets close before routing, including when fallback is configured.
This operates after TCP accept and cannot protect the SYN queue.

`--check` reports the extra fixed table reservation separately from buffers.
A full hash bucket refuses a new address until a record has no live claims and
has refilled. See [table sizing and tradeoffs](docs/DESIGN.md#per-ip-accounting).
Refusals count in `accepted` and `rejected`. Grouped warnings distinguish
`ip_connections`, `ip_handshakes`, `ip_rate` and `ip_table_full` without logging IPs.

### Adaptive admission control

Set `"adaptive_admission": true` to slow new admissions when a worker is
running low on slots. It works with or without `per_ip`. Each worker tracks
its own live connections and staging slots, including pending connects and
prefixes. Long-lived connections keep their deadlines and continue forwarding.

* **Normal.** All available slots remain subject to the configured per-IP
  limits. Reaching the high mark in either pool switches the worker to pressure
  mode. The high mark is 7/8 of local capacity rounded down, at least one.
* **Under pressure.** The worker spaces successful admissions, closing excess
  sockets immediately. Normal admission resumes as soon as both pools are at
  or below 3/4 occupancy rounded down, capped at one below each high mark.

With the default single worker, 896 connections or 56 staging slots trigger
pacing. The worker admits at most one new connection every 125 ms until both
counts fall to 768 and 48 or lower. The interval spreads the staging places
remaining at the high mark over one second, with at least one opportunity
per second when capacity permits. Small pools can therefore see strict pacing.
See [the exact formula](docs/DESIGN.md#adaptive-admission).

Hard capacity checks come first. Paced refusals count as `rejected` and appear
as `admission_paced` in grouped warnings. They spend no per-IP tokens. Per-IP
failures leave the next admission opportunity available. A busy worker can
reject a new client while another worker admits traffic. Sustained arrivals
can still exhaust a pool. There is no waiting queue or priority by source.

### Fallback routing

Fallback is selected once, before connecting. It uses the same prefix and relay
engine as a known SNI route. The parser's limits constrain inspection rather than
the amount of opaque data a selected backend may receive.

| Pre-routing condition | With fallback | Without fallback |
| --- | --- | --- |
| Complete ClientHello with known SNI | Exact route | Exact route |
| Complete ClientHello with unknown or missing SNI | Fallback | Close: no route |
| Malformed framing/name, non-TLS bytes, wire/record limit exceeded | Fallback | Close: invalid hello |
| Clean EOF with a partial prefix | Fallback, then backend FIN after prefix drains | Close: invalid hello |
| Hello deadline with a partial prefix | Fallback; later client bytes remain allowed | Close: timeout |
| Clean EOF without bytes | Close normally; no backend connection | Same |
| Hello deadline without bytes | Close: timeout; no backend connection | Same |
| Fatal socket/read error or admission/staging exhaustion | Close | Same |
| Immediate/asynchronous failure of any selected backend | Close; no second destination | Same |

Before selecting fallback, Zigveil checks the client socket for a pending error
even if the last read returned data. A failed check closes the connection before
any backend dial and counts as a client socket error.

The hello deadline stays absolute. Partial input moves to fresh, bounded connect
and prefix-send deadlines; fallback cannot hold staging indefinitely, even with
idle timeout disabled. A timeout still counts when partial input is forwarded.
The backend decides how to answer any received input; Zigveil generates no TLS or
application response. An incomplete prefix can therefore receive a backend reply
only after EOF or the hello deadline.

### PROXY protocol v2

Enable `proxy_protocol` only on routes whose backend consumes PROXY v2 **before**
TLS or application data. In this example `example.com` receives raw TLS,
`example.org` receives PROXY v2 followed by TLS, and the fallback listener
independently expects PROXY v2.

```json
{
  "listen": "0.0.0.0:443",
  "routes": [
    { "sni": "example.com", "backend": "203.0.113.10:443" },
    { "sni": "example.org", "backend": "203.0.113.20:443", "proxy_protocol": 2 }
  ],
  "fallback": "127.0.0.1:9444",
  "fallback_proxy_protocol": 2
}
```

Both fields accept only the integers `0` (default, original stream) and `2`
(`[PROXY v2 header][original staged prefix][later client bytes]`). SNI routes
work without a fallback and never inherit its setting, even at the same address.
Zigveil sends one header per opted-in connection. It does not interpret incoming
PROXY headers, negotiate the format or retry with different framing.

Restrict the PROXY listener to trusted proxies. Anyone who can reach it could
claim a different source address. The header exposes addresses and ports in
cleartext before TLS. A backend used only by trusted proxies can keep its
existing port. Coordinate both ends of the change and verify a real client
connection before moving other routes. If direct clients also use the listener,
keep raw framing there. A listener requiring PROXY will reject direct TLS.

The [PROXY v2 format](https://www.haproxy.org/download/3.2/doc/proxy-protocol.txt)
uses the binary signature, version/PROXY command `0x21`, TCP/IPv4 `0x11` with
12 address bytes or TCP/IPv6 `0x21` with 36. Total header size is 28 or 52 bytes,
without TLVs. Source is `getpeername()` and destination is `getsockname()` of the
accepted client socket, including its real local address when listen is wildcard.
Addresses and ports use network byte order. A mapped pair uses IPv4; two IPv6
endpoints with only one mapped address retain IPv6. Unsupported/mixed native
families close instead of fabricating metadata. Query failures retain exact socket
errno accounting and close before opening a backend.

Zigveil queries these endpoints only when the selected destination enables
PROXY v2. It writes the header into reserved space immediately before the
client bytes without moving them. Partial sends and EAGAIN preserve the order
of the header, client data and FIN. Reverse traffic remains independent. The
backend still terminates TLS.
`--check` reports fallback framing, the number of enabled SNI routes when nonzero
and exact buffer bytes. It cannot verify the receiving listener.

## Docker image

The prebuilt image is `ghcr.io/xxcipherx/zigveil:latest`, with `linux/amd64` and
`linux/arm64` platforms. Mount a config; the image's documentation example is
outside the live config path and is never activated automatically.

```sh
docker run --rm --network host --read-only \
  --cap-drop ALL --cap-add NET_BIND_SERVICE --security-opt no-new-privileges:true \
  --ulimit nofile=65536:65536 \
  --mount "type=bind,source=$PWD/config.json,target=/etc/zigveil/config.json,readonly" \
  ghcr.io/xxcipherx/zigveil:latest
```

CI and published images embed the workflow's commit ID. The Docker context
excludes `.git`, so pass the revision explicitly when building a local image.

```sh
docker build --build-arg ZIGVEIL_REVISION="$(git rev-parse HEAD)" -t zigveil .
```

Select safety checks with `--build-arg PRODUCTION_MODE=safe`. Both production modes build PIE binaries.
The runtime uses `scratch`: only the daemon and documentation example are copied
into it. Image builds verify that the actual PIE has neither an ELF interpreter
nor shared-library dependencies. The daemon runs directly as PID 1, with
`/etc/zigveil/config.json` as its default argument. A different config path,
`--check`, `--help` or `--version` can be passed after the image name. A missing or
invalid config produces the daemon's own error and a nonzero exit.

Docker supplies `/etc/hosts` and `/etc/resolv.conf`; hostname startup resolution
uses those files without libc/NSS. UTC logs need no timezone files, and opaque
forwarding needs no CA bundle. There is no shell or diagnostic utility inside
the image: use `docker logs`, native CLI checks and tools on the host. Removing
the base distribution reduces image contents; it does not change TCP throughput
or the configured buffer reservation.

Before publishing, check successful full **Linux CI** for the code being published.
If the source commit has only documentation checks, use the full run for its
unchanged code revision or manually run full CI for that commit. Publish
with **Actions → Publish Docker image → Run workflow**. Linux CI runs separately;
publication neither repeats its test matrix nor queries or waits for its result.

It builds on native Ubuntu 26.04 amd64/arm64 runners, importing matching Docker
caches from CI and previous publications for the same Zig release, architecture,
CPU profile and fast/safe mode. Cache availability depends on GitHub's branch
access rules. Each image is pushed by digest and smoke-tested. The workflow
checks runnable platforms before applying
tags. Published tags include the selected tag, optional `latest`, and
`sha-<commit>`. An optional amd64 image uses the `x86_64_v3` CPU profile and receives
the corresponding `-amd64-v3` tags.
Generic images use baseline CPUs. Publishing runs are serialized.

## Docker Compose installer

On a Debian/Ubuntu Linux host with systemd:

```sh
curl -fsSL https://raw.githubusercontent.com/XXcipherX/zigveil/main/deploy/install_docker_compose.sh \
  | sudo env SNI=example.com BACKEND=203.0.113.10:443 bash
```

Replace the example name/backend with your route. For multiple routes or custom
limits, supply `CONFIG_SOURCE=/absolute/path/config.json` instead. The installer
creates `/opt/zigveil/config.json`, `compose.yml`, `.env` and a `zigveil.service`
Compose wrapper. It installs Docker Engine and Compose v2 if needed, pulls the
image, validates config and fd capacity, then starts or reloads the service.
Before reporting success it checks the running container twice, one second apart.
The process must have enough threads and own one listening socket per worker
on the configured port and address family. This check uses host `/proc`, works
with logging disabled and sends no traffic to the backend.
An existing config is preserved byte-for-byte on updates; edit it explicitly when
changing routes. A native `zigveil.service` is migrated after preflight succeeds;
its `/etc/zigveil/config.json` is reused when no source was specified.

| Variable | Default | Purpose |
| --- | --- | --- |
| `SNI`, `BACKEND` | required for a generated first config | One exact route to an IP or hostname with port |
| `CONFIG_SOURCE` | unset | Import a full config on first install |
| `LISTEN` | `0.0.0.0:443` | Listener in a generated first config |
| `INSTALL_DIR` | `/opt/zigveil` | Dedicated absolute directory under root-owned parents; no whitespace or group/other write access |
| `IMAGE` | automatic | Explicit image/tag/digest; disables CPU profile selection |
| `AUTO_IMAGE_CPU_VARIANT` | `true` | Use `latest-amd64-v3` on compatible x86_64 hosts only when its revision matches `latest` |
| `NOFILE_LIMIT` | `65536` | Container descriptor limit; must cover configured capacity |
| `INSTALL_DOCKER` | `true` | Set `false` to require Docker/Compose already installed |
| `GHCR_USER`, `GHCR_TOKEN` | unset | Optional registry login via password stdin |

Automatic selection pulls the generic tag first. On compatible hosts the
installer compares the full commit SHA in each image's
`org.opencontainers.image.revision` label. A missing, invalid or different
revision, or a failed v3 pull, keeps the generic image. If the generic pull
fails, installation stops before replacing the service. An explicit `IMAGE`
bypasses this selection and pulls only the specified reference.

Compose uses host networking, a read-only root filesystem/config mount, only the
bind-service capability, rotated logs and a 35-second stop watchdog. Installing
or updating in the same directory is serialized by a lock. The directory and its
parents must be root-owned and not writable by other users; symlinked lock files
are refused. Pull/preflight failure keeps the running service and deployment files
intact. Re-run the installer to update the image:

Updates recreate the container. SIGTERM closes the old listener and all active
connections without waiting for them to finish. The process releases its resources
and exits, then the replacement binds the same port. New connections pause until
the replacement is ready; existing clients must reconnect. This is not a
zero-downtime restart. The 35-second stop limit is an emergency watchdog, not a
required delay. Schedule updates when this interruption is acceptable.

```sh
sudo bash deploy/install_docker_compose.sh
systemctl status zigveil --no-pager
cd /opt/zigveil
sudo docker compose --env-file .env -f compose.yml logs -f
```

## Runtime and memory

The readiness handler performs consecutive nonblocking reads and writes until
EAGAIN, a full ring, EOF or its fairness limit. Each direction gets up to 128
socket operations and 256 KiB of sent data per dispatch. Write readiness is watched
only for queued bytes. A full destination ring suspends the corresponding source
read interest, letting TCP apply backpressure. Paused sockets still report resets
even with idle expiry disabled. Empty rings reset their head so the next read can
use one contiguous span.

After an opaque read of at least 16 KiB, that direction can use nonblocking
`splice` through two pipes shared by that worker's connections. Each callback returns the pipes empty:
blocked or partial output is saved in that connection's bounded ring. The
original prefix stays ordered, and connections never share pending bytes.
Each direction selects its mode independently. After 32 consecutive splice reads
smaller than 1 KiB, that drained direction returns to buffered forwarding; a later
large read can qualify again. Pipe setup failures leave buffered forwarding
available. After temporary fd or memory pressure, each worker can retry on bulk
traffic after one second. A pipe resize denied by policy or quota (EPERM) uses
a 30-second delay. A capacity mismatch or a failed pipe drain disables splice
for that worker. Build with `-Drelay_splice=false` to disable
this path for a controlled comparison.

EOF stops only that read half. Its remaining prefix/ring/pipe bytes are sent before
`shutdown(SHUT_WR)` forwards FIN; the reverse half remains usable. Both finished
halves, a reset, an I/O failure, or a timeout release the slot. Generation-tagged
epoll tokens reject stale batch events when a slot or fd is reused.

An already disconnected write half can finish after its queue drains if no pending
socket error exists. Resets and failed reads/writes still count as I/O failures.

Buffer reservation is:

```text
max_connections × 2 × relay_buffer_bytes
  + max_handshakes × (65536 + proxy_headroom)
```

`proxy_headroom` is 52 if any route or fallback enables PROXY v2, otherwise zero.
Multiple enabled destinations share the same reservation per staging slot.
Inspection remains capped at 65536 bytes; the spare bytes hold only the preamble.

Defaults reserve **132 MiB of buffer address space**: 128 MiB of relay rings and
4 MiB of staging, plus slot/config metadata. Pages are touched on use, so reservation
is not an RSS prediction. Kernel socket buffers and epoll storage are additional.
Buffer reservation above 1 GiB is rejected. A staging slot is returned after the
entire received prefix has been sent, or on teardown; established relays retain
only their two rings. Even with idle expiry disabled, prefix send remains bounded.
Each owner's shared pipes add at most twice the configured ring capacity in kernel
pipe storage and four descriptors. Single-owner startup requires at least
`2 × max_connections + 12` fds (`+ 8` with splice disabled); multiple owners use
the aggregate requirements in [serving workers](#serving-workers).

If a backend dial runs out of descriptors (EMFILE or ENFILE), the worker closes
that connection and pauses admission for 250 ms. The error appears in
`connect_failures`. Established connections continue forwarding.

Linux also limits epoll watches per user. If adding a client or backend watch
fails with ENOSPC or ENOMEM, the worker closes that connection, counts it as
`rejected` and pauses admission for 250 ms. Other connections continue.
Repeated listener registration failures under the same pressure retry at
250 ms intervals. Look for `epoll_pressure` warnings and check
`/proc/sys/fs/epoll/max_user_watches` for ENOSPC.

The default ring size is 64 KiB. See the
[dataplane choices](docs/DESIGN.md#dataplane-choices) for ownership and dispatch costs.
Smaller rings reduce memory
reservation and transfer sizes. The [benchmark guide](bench/README.md) explains
how to compare sizes and account for CPU, latency and memory together.

One process is the default. Increase `workers` when many streams saturate a serving
CPU; see [serving workers](#serving-workers). Linux schedules the owners without
forced affinity. Limits and aggregate counters remain **per process**. There is
no process supervisor or additional container.

## Logging

The default is readable text at `info`, written live to stderr with UTC timestamps
and aligned severity labels. Set these optional JSON keys:

```json
"log_level": "info",
"log_format": "text",
"stats_interval_ms": 30000
```

On successful startup, `text` prints one banner per process at `error`, `warn`,
`info` and `debug`. It starts with one blank line. For example,
`docker logs -f zigveil` can show the following startup at `warn`.

```text

  ┌─ Zigveil 2.0.0 ─────────────────────────── a1b2c3d4
  │  TCP passthrough · Linux epoll · Zig 0.17.1
  │
  ├─ Runtime
  │  Target       amd64-v3 · fast
  │  Started      2026-12-20 23:26:13 UTC
  │  Listening    0.0.0.0:443
  │  Workers      2
  │
  ├─ Routing
  │  SNI          3 routes
  │  Fallback     enabled · PROXY v2
  │
  ├─ Resources
  │  Connections  1024
  │  Handshakes   64
  │  Buffers      132 MiB reserved
  │  Timeouts     hello 5s · connect 5s · idle 5m
  │
  ├─ Admission
  │  Per-IP       disabled
  │  Adaptive     disabled
  │
  └─ Logging      warn · SIGUSR1 for statistics
```

The banner records initial settings. When at least one route enables PROXY v2,
the SNI line includes the count (for example `2 routes · PROXY v2 on 1`).
Fallback framing is shown separately. `Target` shows the compiled CPU profile
and Zig optimization mode. Connections, handshakes and reserved buffer space
cover all workers together. `Buffers` includes PROXY v2 headroom and rounds the
total to at most two decimal places in a single binary unit. Use `--check` for
the exact byte count. RSS and kernel memory are separate. Backend availability
requires an actual connection. To request current totals at any level, run
`docker kill --signal=USR1 zigveil` in another terminal. Changing the level
does not repeat the banner. `none`, JSON logs, CLI commands and failed startup
produce no banner. JSON keeps the process `started` event at INFO and individual
worker starts at DEBUG.

This example shows `Admission` with the [per-IP limits above](#per-ip-resource-protection)
and `"adaptive_admission": true`.

```text
  ├─ Admission
  │  Per-IP       8 handshakes · 64 connections
  │  Rate         20/s · burst 40
  │  Adaptive     enabled · 87.5% / 75%
```

`Per-IP` lists the enabled concurrency limits shared across all workers.
If only the rate limit is set, it reads `rate only`. The `Rate` line appears
only when enabled and shows the effective burst, which defaults to one second
of admissions. `Adaptive` shows the nominal thresholds for entering and leaving
pressure mode. Each worker [rounds them to its own pool sizes](#adaptive-admission-control).
The banner does not report current load.

| Level | Regular log output |
| --- | --- |
| `error` | Fatal service errors, unexpected socket errno and zero-byte nonempty writes |
| `warn` | Errors plus backend connect failures, connect/prefix deadlines, admission/resource pressure, metadata rejection and other network failures |
| `info` | Warnings/errors, JSON startup event, shutdown and compact traffic summaries |
| `debug` | Info plus one final record per admitted connection: ID, lifetime, configured route, final phase/reason and exact socket side/operation/errno |
| `none` | No automatic daemon output |

Periodic INFO shows live connections and the number of new TCP accepts in the
window. `New 84/30s` includes accepts later rejected, even connections which
closed without transferring data. The window label rounds to whole seconds
(minimum 1s). Rates divide byte deltas by the actual elapsed monotonic time.
`↑` means client to backend, `↓` means backend to client. Totals include the
original hello and exclude generated PROXY headers. No text summary repeats
when active count, accepts and traffic are unchanged.

```text
2026-10-11T13:17:27Z INFO  Active 59 | New 84/30s | ↑ 30.84 KiB/s  ↓ 1.05 MiB/s | Total ↑ 148.24 MiB  ↓ 12.43 GiB
2026-10-11T13:17:28Z WARN  Worker 1 | IP handshake limit 3 rejected
2026-10-11T13:17:28Z WARN  Worker 0 | Connect failures 2 | last connect 192.0.2.10:443 · ECONNREFUSED (111)
```

Each worker combines warnings and errors into at most one regular message per
severity per second. Counts cover the whole batch. `last` identifies only the
most recent event's cause, phase, backend and errno where applicable.
Shutdown and level changes flush pending counts. Connect and unsent-prefix timeouts
warn separately. Hello and ordinary idle timeouts, malformed/unknown names, resets
and broken pipes remain available in diagnostic totals and DEBUG close records;
they produce no routine WARN or INFO failure fields. They still close the affected
stream when fatal and remain in their original counters. Their severity does not
establish which application caused them. Ordinary FIN has no warning.

DEBUG emits one close record per admitted connection, including the worker-local
ID, configured route, lifetime, reason, phase and setup timings. Text uses
`@fallback` and `@unselected` for special destinations. A partial hello that
expired before selecting fallback adds `hello timeout → fallback`. JSON keeps
the original message keys including `hello_timeout=true`. In JSON close messages,
`route=fallback` and `route=unselected` retain their special meanings. Configured
SNI names matching those labels appear as `sni:fallback` and `sni:unselected`.
No client addresses, payloads or untrusted SNI values are logged.

```text
2026-10-11T13:17:29Z DEBUG Worker 0 | #3145732 | example.com | 42.315s | io error · relay 192.0.2.10:443 · backend socket · EPIPE (32) | hello 17ms connect 3ms prefix 0ms staging 20ms
```

`SIGUSR1` requests a [statistics report](#reading-a-sigusr1-snapshot) even at
`none`. Use `"log_format": "json"` for log collectors and existing scripts.
JSON keeps the complete original `stats` object
including zero fields and exact byte counts for explicit, periodic and final
reports. Ordinary log messages retain `time`, `level`, `event` and `message`.

`SIGUSR2` changes the running level in a cycle:
`info → debug → none → error → warn → info`. It prints one confirmation even when
entering `none`. A restart restores the config value; re-enabling logs does not
replay previously muted errors. Level changes flush pending output that is enabled
at the old level before switching. Explicit snapshots and CLI inspection commands
remain available at `none`. Other config changes require a restart.

```sh
# Native service: follow output; use the daemon PID for diagnostic signals.
journalctl -u zigveil -f
kill -USR1 "$PID"
kill -USR2 "$PID"

# Supplied Compose deployment.
cd /opt/zigveil
sudo docker compose --env-file .env -f compose.yml logs --follow
sudo docker kill --signal=USR1 zigveil
sudo docker kill --signal=USR2 zigveil
```

### Reading a SIGUSR1 snapshot

Text starts with a UTC timestamp, monotonic uptime and process totals. Use
`Workers` to compare each owner's current use, peak, limit and accepted or
rejected counts. A busy staging pool also shows how many slots are reading
the hello, connecting or sending the prefix. Enabled adaptive admission shows
the current mode and transitions for each worker. Here is a shortened example.

```text
  ┌─ Zigveil Statistics ─────────────────── 2026-10-11 13:17:30 UTC
  │  Uptime       2h 17m 30s
  │
  ├─ Overview
  │  Active       59 / 1024    Handshakes  0 / 256
  │  Accepted     12000    Routed  11950    Closed  11929
  │  Rejected     12 (0.10%)
  │  Traffic      ↑ 148.24 MiB  ↓ 12.43 GiB
  │
  ├─ Workers
  │           Connections          Handshakes
  │           Now   Peak    Max    Now   Peak    Max   Accepted   Rejected
  │  W0        31     85    512      0     41    128       6050          8
  │  W1        28     96    512      0     42    128       5950          4
```

`Rejected` is a share of accepted TCP sockets. SNI and fallback shares use
`Routed`. `Avg` is the cumulative stage mean in milliseconds, including incomplete
samples. A dash means no denominator. `Fail` and `Timeout` in the routes table
refer to backend connection setup. `Prefix sent` counts full initial writes.

`Timeouts` counts deadline events. `Empty` means zero client bytes at hello
expiry. `Partial` means some bytes arrived but classification was still pending.
With fallback enabled this same count also appears under Routing. One connection
can use fallback after a partial hello timeout and later hit a connect, prefix or
idle deadline. The total therefore cannot be interpreted as dropped connections.
A socket ETIMEDOUT is accounted for separately. Uptime, rounded percentages,
means and the deadline breakdown are text presentation features.

JSON retains its event names, field types, exact totals and worker records.
The following JSON details precede `stats` on request. Select by `event`.
Allow stderr to drain between requests. Counters and peaks cover the current
process lifetime across verbosity changes.

| Event | What to read |
| --- | --- |
| `pool_stats` | Each `worker`, starting at 0, reports `connections` and `handshakes` with their `peak_` and `max_` values. Staging occupancy equals `hello + connecting + prefix`. |
| `pool_totals` | With multiple workers, total `handshakes` and `workers_under_pressure`. Process connection occupancy is already in `stats.active`. |
| `rejection_stats` | Process totals by cause. The sum equals `stats.rejected`. |
| `timing_stats` | One row per setup stage with `samples`, `total_ms`, `max_ms` and `incomplete`. |
| `route_stats` | One row per configured destination selected at least once. The `route` is the canonical configured SNI or `@fallback`. |
| `socket_summary` | Process-wide `io_errors` split into `resets_and_pipes` and `remaining`. |
| `client_disconnects`, `backend_disconnects` | `connection_resets` (ECONNRESET) and `broken_pipes` (EPIPE) on the respective socket. |

**Capacity and protection.** Compare each peak with that worker's actual
share. Peaks can occur at different times, so adding them can overstate concurrent
use. `adaptive` is `disabled`, `normal` or `pressure`. `pressure_entries` and
`pressure_exits` count mode changes. Pressure can persist while an admission
is available. A brief transition can also occur without any refusal.

Compare two snapshots from the same process. Divide the increase in a cause
by the increase in `accepted` when positive to measure the fraction of accepted
sockets affected. `connection_capacity` and `handshake_capacity` identify
exhausted local pools. `admission_paced` counts adaptive refusals. `ip_handshakes`,
`ip_connections`, `ip_rate` and `ip_table_full` distinguish the three per-IP
limits and table pressure. `socket_setup`, `metadata_failed` and `epoll_pressure`
cover the remaining rejections. Only the first applicable cause counts.
Admission precedes SNI inspection. A shared IP can represent many legitimate
clients, so compare with client-side failures and NAT fan-in before tuning.

**Setup time.** Each returned staging slot contributes one sample to `staging`
and to each stage reached, including failed attempts. `hello` runs from admission
to backend selection or early close. `connect` covers the backend dial and
`prefix` covers sending the staged bytes including any PROXY v2 header.
`incomplete` counts attempts that ended before the next stage or before prefix
drain. A partial hello that proceeds to fallback reaches the dial stage.
`staging` ends at prefix drain or early close, even for tunnels that remain
open for hours. Monotonic event-loop timestamps include scheduling delay.
Stages in the same dispatch can take 0 ms. DEBUG omits unreached stages.
For an interval mean divide the change in `total_ms` by the change in `samples`
when positive. `max_ms` is a lifetime maximum. For ongoing stalls inspect
`pool_stats` since those slots have yet to return.

**Routes.** `selected` counts decisions before dialing. `active` includes
connecting, prefix and half-closed sessions. `connect_failures` counts setup
and socket connect errors, `connect_timeouts` counts proxy dial deadlines and
`prefix_complete` counts fully forwarded prefixes. Routes sharing a backend
stay separate. A completed prefix says nothing about the later TLS outcome.

**Socket errors.** This example shows ten fatal I/O outcomes across both sockets.

```text
  ├─ Disconnects  9
  │                Reset   Broken pipe      Total
  │  Client            2             6          8
  │  Backend           1             0          1
  │
  ├─ I/O errors   10 including disconnects
  │                 Read    Write   Shutdown   Socket
  │  Client            0        6          0        2
  │  Backend           1        0          0        1
  │  Socket timeout         1
  │
  └─ Other I/O errors  1
```

Eight resets or broken pipes occurred on client sockets and one on a backend
socket. The tenth outcome was a socket timeout. The operation rows describe
those same ten events. Count each event once.

Text always ends with `Other I/O errors`, equivalent to JSON `remaining`.
If either side recorded a reset or broken pipe, both disconnect rows appear.
JSON always emits all three socket records on SIGUSR1, including zeros. The
original `stats` object still contains every cause and operation.

Compare changes between snapshots around a workload. The side identifies
where Zigveil observed the error. It cannot establish who initiated the
disconnect or whether the application succeeded. A zero `remaining` means
all recorded I/O errors were resets or broken pipes. Clean FIN, backend
connect failures and proxy deadlines stay outside `io_errors`.

## ClientHello and security limits

The allocation-free parser accepts TLS 1.2/1.3 ClientHello across TCP fragments and
multiple handshake records, including fields spanning record boundaries. Its owned
hostname result cannot alias a recycled staging buffer. It validates framing,
length-prefixed vectors and hostname syntax, skips unrelated extensions by length,
and rejects duplicate SNI or malformed extensions even after finding a name.

Each plaintext record is capped at 16 KiB. The inspected wire prefix is capped at
64 KiB and 64 TLS records. These bound SNI inspection, not the maximum legal TLS
ClientHello size. Larger inputs and extreme one-byte record fragmentation cannot
select an SNI route; they use fallback when configured, otherwise close. Large key
shares do not get a special small limit. The parser is a routing
parser, not a complete TLS validator; it does not negotiate ciphers or authenticate
clients. After the first hello is selected, bytes are opaque, including a later
HelloRetryRequest flight. No received prefix byte is stripped or modified.

SNI is client-controlled routing metadata, **not authentication**. Expose only
backends you intend to make reachable, and ensure a backend does not point back to
the proxy. ECH exposes only an outer name; encrypted inner SNI cannot be routed.
No early TLS application bytes are decrypted or treated specially. Monotonic
deadlines are tracked in a bounded indexed queue, with event-batch scheduling delay.
Keepalive and TCP user timeout are explicit opt-ins; see [configuration](#configure-and-run).
Omitted options preserve OS defaults. Socket-buffer sizes are not overridden;
`TCP_NODELAY` is enabled to avoid holding small forwarding writes.
`SO_OOBINLINE` keeps TCP urgent bytes in the original byte stream on both sockets.
Zigveil forwards the bytes in order without reproducing the TCP urgent flag.

Logs go to stderr. See [Logging](#logging) for levels and explicit snapshots.
Counters include accepted,
active, routed, fallback_routed, unknown/missing SNI, invalid hello, connect failures, forwarded bytes,
timeouts, I/O errors, rejected admissions and closes. Forwarded byte counters count
successful original-stream sends, including the complete staged wire prefix and
excluding a generated PROXY header. `routed` counts selected endpoints before
connection attempts; `fallback_routed` is its fallback subset. Unknown/missing SNI,
invalid input and deadline counters describe observations even when fallback is
selected successfully. Clean empty EOF adds no invalid-hello event. Unsupported
PROXY metadata increments `rejected`; actual address-query failures increment
`client_socket_errors` and the matching I/O cause.

`io_errors` counts fatal socket outcomes once per failed connection. It covers
established streams and preserves the existing count of failed pre-routing client
reads. Every event also increments exactly one side/operation counter and one
cause counter. These are two views of the same events; sum each view separately,
not all the fields together. Connect and accept failures remain separate.

| Side/operation counters | Observed operation on that socket |
| --- | --- |
| `client_read_errors`, `backend_read_errors` | Failed recvfrom or socket-to-pipe splice; a failed pipe reclaim belongs to that direction's source |
| `client_write_errors`, `backend_write_errors` | Failed sendto or pipe-to-socket splice, including generated header and original prefix writes |
| `client_shutdown_errors`, `backend_shutdown_errors` | Fatal SHUT_WR result after the queue drains |
| `client_socket_errors`, `backend_socket_errors` | Failed SO_ERROR probe or its pending error; client also includes failed PROXY peer/local address queries |

| Cause counter | Linux result |
| --- | --- |
| `connection_resets` | ECONNRESET |
| `broken_pipes` | EPIPE |
| `not_connected` | Fatal ENOTCONN from read/write; drained shutdown with clear SO_ERROR remains uncounted |
| `connection_aborts` | ECONNABORTED |
| `socket_timeouts` | ETIMEDOUT; distinct from the proxy's deadline `timeouts` |
| `network_errors` | ENETRESET, ENETDOWN, ENETUNREACH, EHOSTDOWN, EHOSTUNREACH, ENONET |
| `other_io_errors` | Any other fatal errno |
| `zero_writes` | Zero-byte success from a nonempty send/splice write; no errno is invented |

`last_other_io_errno` is a gauge holding the exact most recent errno counted in
`other_io_errors`, including values unknown to Zig's enum; zero means none observed.
It is excluded from counter sums. The snapshot is bounded and allocation-free.
Connection lifecycle details appear only at `debug`. Clean FIN and EAGAIN/EINTR do not count as errors.
Reset and broken pipe are observed socket outcomes that remain fatal; the counters
do not declare them either proxy defects or harmless application behavior.

`SIGINT`/`SIGTERM` close the listener and all active connections without a drain
period. Teardown cancels timers, returns slots/staging, closes shared pipes and
releases the server's descriptors and buffer slabs. Repeated stop signals do not
repeat listener cleanup. Control signals remain blocked after signalfd closes
until the daemon exits. Pending userspace bytes may be discarded; completed
forwarded-byte counters remain intact and final logs follow the configured level.
Normal stderr delivery must remain available. Docker/systemd stop timeouts are
emergency limits and do not delay a process that exits earlier.

## Engineering documentation

- [Architecture and decisions](docs/DESIGN.md)
- [Test coverage and Linux verification](test/README.md)
- [Benchmark tools and methodology](bench/README.md)
- [Agent entry point](AGENTS.md)
- [Agent skills](.agent/skills/architecture/SKILL.md) and [workflows](.agent/workflows/development.md)
- [Contributing](CONTRIBUTING.md)

The design document records the runtime choices and their costs. Performance
claims require controlled measurements with reproducible workloads.

## License

[MIT](LICENSE).
