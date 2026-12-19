# Verification

`zig build test` imports parser, name, config, buffer, pool, timers, connection, server and
Linux syscall-boundary tests.
Parser cases live in `src/client_hello_test.zig`, imported by both unit and fuzz
roots. Keep fixture imports out of production parser sources so Docker builds do
not need those test-only files.
Test and fuzz Run steps are explicitly uncached: every invocation executes them,
including when Linux CI restores compiled artifacts from a previous run.
The artificial socket implementation drives **the production Connection engine**;
it substitutes recv/send/connect/shutdown operations, not state transitions.

`python3 test/workers.py --binary BINARY` exercises the actual multi-worker daemon:
distinct reuseport listeners and serving owners, exact aggregate bytes, uneven
capacity partitions, log-level acknowledgements, muted snapshots, SIGINT/SIGTERM
with live slots, repeated signals, sixteen owners, fd limits and port reuse.
It also reuses existing real TLS, fallback PROXY v2, duplex/backpressure, TCP
options, both FIN orders and reset-accounting fixtures. Use `--buffered` for the
splice-disabled build and `--diagnostics` for instrumented snapshots.
Ordinary CI runs this on amd64 baseline/v3 and arm64; baseline amd64 additionally
runs unit/lifecycle and real multi-worker tests under ThreadSanitizer. Use `--tsan`
only with the sanitizer binary: the exact thread-count assertion includes its
one runtime background thread. Ordinary binaries retain the strict serving count.
Scratch
smoke restarts the same container with two owners and verifies one process with
multiple native threads. Comptime unit fault policies verify partial init/spawn
cleanup and peer shutdown on worker error, with allocator leak checking.

| Contract | Coverage |
| --- | --- |
| Complete/partial ClientHello | Every TCP prefix, single-byte deliveries, split record headers/fields |
| Record fragmentation | Multi-record valid input, split SNI, excessive record count |
| Process shutdown | Real signalfd stop requests and repeated SIGTERM/SIGINT; listener closes once; hello/connect/prefix/relay slots cancel timers, release staging and invalidate tokens; both socket roles close and shared pipes remain Io-owned until deinit |
| Input rejection | Record/handshake/vector lengths, duplicate SNI, malformed tail/name, over-limit input |
| Bounds | Maximum 65536-byte wire prefix and larger hostile input |
| Routing | Exact/unknown/missing names, default fallback for classifier failure and partial EOF/deadline; empty input, fatal errors and connect failure never reroute |
| Fallback preamble | Exact independent IPv4/IPv6/mapped PROXY v2 bytes, mixed/query failures, partial header/prefix writes, EAGAIN, async connect, reverse reply, FIN ordering and pooled reuse; ordinary routes never query or prepend |
| Hostname backends | Mandatory port, URLs rejected, startup resolution, IPv4 preference/IPv6-only selection, failure cleanup and resolved self-target validation |
| Self targets | Exact/wildcard-loopback and mapped aliases in routes/fallback; other ports, remote peers and V6ONLY family independence |
| Accept errors | Production raw-result decoder: interrupted, empty, per-connection, resource-pressure and fatal outcomes |
| Preservation | Hello plus coalesced tail, maximum prefix sent through small relay rings, unchanged receive address of the 65536-byte prefix after IPv4 and IPv6 PROXY v2 preparation |
| Partial I/O and pressure | Short sends in both directions, full ring suppressing source reads, resume |
| Adaptive direction selection | Bulk/short traffic in both orientations, independent activation and deactivation, later bulk reactivation, simultaneous bulk with EAGAIN/partial sends, exact bytes/FINs and unchanged Direction layout with splice enabled or disabled |
| EOF and FIN | Both half-close orders, drain before FIN/ENOTCONN, opposite buffered data, no repeated shutdown |
| Failures | Connect/read/write failures, fatal shutdown and ENOTCONN with pending reset on both peers |
| Error dimensions | Exact errno through production read/write/shutdown/SO_ERROR paths; both socket roles, unknown errno, zero writes, aggregate consistency and no double count |
| Stats bounds | Maximum-width u64 values produce complete JSON within the fixed 4096-byte buffer |
| Logging | Severity filtering, fixed one-second failure batches, cumulative traffic and actual elapsed rates, idle suppression, control/JSON escaping and maximum-width context/units |
| Shared kernel queues | Exact prefix ordering, empty borrow/return, slow writes and ring spills, uneven reads at fairness boundaries, source EAGAIN and page pressure, both FIN orders, RST/EPIPE/ENOTCONN, allocation failure, reuse and small/large phase transitions |
| Time | Hello/connect/prefix/idle expiry and disabled established idle |
| Lifetime | Pool exhaustion, role/generation tokens and stale events after reuse |
| Timers | Indexed insertion/update/cancellation/reuse against an independent randomized model |

`zig build fuzz -Doptimize=safe` runs seeded random input, structured field
mutations and maximum-size parser cases. `fuzz.check(bytes)` is a pure test entry
point suitable for an additional coverage-guided harness. This target is a bounded
mutation regression campaign; it is not a claim of exhaustive fuzz coverage.

The Python Linux suite starts actual daemon processes and loopback origins. It
checks raw-prefix preservation, fragmentation, simultaneous bulk streams, slow
consumers, both FIN orders, unknown/missing/invalid routing, fallback, timeout and
admission recovery, connect refusal, reset churn, fd reclamation, actual fd-quota
backoff without spinning through repeated recovery with an established stream,
self-target config rejection before bind, V6ONLY forwarding to IPv4/mapped backends
on the listener port, a single OS thread and
real TLS passthrough through an IPv6 backend and a PROXY v2-consuming fallback.
Fallback socket tests additionally check actual peer/local endpoints on wildcard
IPv4/IPv6 listeners, raw known routes, classification limits, partial EOF/deadline,
empty input, fd/staging recovery with one slot, no unrelated connect failover and
config preflight/version validation. Certificates are generated temporarily
by OpenSSL. It does not require third-party Python packages.

Live logging tests check compact cumulative text, rates, explicit grouped totals,
quiet established idle connections, warning bursts with backend/errno context and
exhausted-pool identification, info/warn/error/none filtering, the SIGUSR2 cycle,
snapshots while muted, hello/idle expiry severity and one DEBUG close with lifetime,
configured route and precise RST details without payload leakage or changed accounting.
Invalid logging settings fail before bind. Readiness checks an owned socket without probe
traffic and works independently of INFO output. Single-owner readiness and worker
listener counts share the same PID/port-filtered LISTEN inode iterator.

Shutdown integration holds a silent hello and a live long-lived relay open until
SIGTERM/SIGINT, then requires exit within five seconds, both peers to close, final
active=0, consistent counters and DEBUG stopping records. Empty-listener SIGTERM
and immediate reuse of the old port are checked separately. These tests run for
both shared-splice and buffered binaries through the existing CI matrix. Native
Docker smoke also stops an open relay through the PID 1 entrypoint with a generous
ten-second bound, then restarts the container and forwards on the same port. The
success path adds no shutdown sleep; watchdog limits remain unchanged.

Controlled client and backend RST tests use zero SO_LINGER after an echoed prefix.
The daemon is stopped temporarily with SIGSTOP while RST is queued, then resumed:
the existing EPOLLERR probe deterministically reports ECONNRESET on the correct
socket side. Each test checks exact operation/cause dimensions and both aggregate
sums. Both FIN orders and full-duplex bulk additionally require zero I/O errors
after clean drain. EPIPE is checked through the production engine for both send
destinations and a real Linux socketpair after local SHUT_WR. A daemon-level EPIPE
race is not asserted: its existing error probe can consume reset before send.

```sh
python3 test/integration.py --binary zig-out/bin/zigveil
```

Full CI runs builds and unit tests in debug, safe and fast, socket
tests in debug and fast, parser mutations in safe, a smoke test of
the benchmark workload, and focused harness regressions.
Native Docker smoke tests cover amd64/arm64 and amd64-v3 in fast and safe.
The amd64 fast image also runs the Compose installer/update E2E.
Documentation-only pushes/PRs use a short path with an explicit CI result instead
of these matrices. Manual Linux CI always runs the complete verification.
`test/bench_harness.py` checks bounded unreturned echo credit, delayed drain, failed
measurement JSON and exit status, cancellation/close cleanup, and 1000 real streams
through fast Zigveil with clean byte counts, FIN and I/O counters:

```sh
ulimit -n 8192
python3 test/bench_harness.py --binary zig-out/bin/zigveil
```

The manually dispatched Benchmarks workflow records actual workloads and direct
controls; see [the benchmark guide](../bench/README.md#paired-measurements).
It uses only Zig 0.17.1; revision baselines and diagnostic builds are opt-in.
Timing bounds in integration
tests allow event-batch delays and runner scheduling; throughput assertions and
performance numbers are intentionally absent. Production-host soak, real client
captures and controlled comparative benchmarks remain separate verification work.

`test/dns_integration.py` exercises actual DNS in a disposable root-capable Linux
environment. A private mount namespace supplies controlled hosts/resolver files
without modifying the runner's files. The local UDP fixture supplies A/AAAA, many
answers, IPv6-only, NXDOMAIN and self-target cases. Tests require unchanged routes
after a DNS answer changes, more hosts results than fit in the fixed queue, exact
stream bytes, clean FIN and a single serving thread after resolver teardown.
No external DNS service is required. CI runs this suite in both build modes on
both architectures. The ordinary integration suite also checks localhost routes
and fallback.
Full Linux CI uses explicit baseline CPUs on amd64/arm64 and also runs the suite
on amd64 x86_64_v3, matching the production image profiles.
DNS regressions also cover oversized/invalid search candidates, valid search,
absolute names and hosts precedence without a public resolver. Zero DNS attempts
must fail startup/check before queries; hosts and localhost still bypass DNS.
Startup/check deadlines are also tested with silence, continuous malformed packets
and duplicate A replies while AAAA is missing. A deterministic unit fixture drives
the production DNS loop with always-ready replies after timeout expiry, checking
retry progress, the overall deadline and socket closure without scheduling races.

```sh
sudo python3 test/dns_integration.py --binary zig-out/bin/zigveil
```

TCP liveness tests validate old/explicit defaults, numeric bounds
and nested fields before DNS. Linux unit tests read actual IPv4/IPv6 options,
check inherited settings, outbound setup/released fds and admission rejection with
unchanged pools/counters and exact errno. Socket integration and Docker smoke
forward a padded prefix and bulk data through opt-in settings with clean FINs;
none of these tests waits for keepalive expiry.

CI additionally builds native scratch images for amd64/arm64 and amd64-v3 in
fast/safe modes. Builder readelf checks require PIE without PT_INTERP or DT_NEEDED.
Smoke checks the direct daemon ENTRYPOINT, default/explicit config arguments,
help/version/check, missing/invalid config, hosts-backed forwarding and Docker's
embedded DNS on an isolated network. Read-only mounts, byte preservation, bulk,
FIN, active shutdown and restart remain covered; image size is printed in CI logs.
The installer E2E uses an ephemeral local registry and systemd host to verify first
install, actual traffic, refusal of insufficient fd capacity without disturbing a
running service, config preservation and a real container update.
On compatible amd64 hosts the registry also supplies matching, stale and invalid
v3 revisions. The test checks the selected Compose reference, running image ID
and traffic after each update.
The update also verifies log_level none, socket-based readiness and visible explicit
preflight failures without depending on a startup banner.
Path regressions reject writable/unowned installation parents and a symlinked
lock, and require an existing regular lock's contents to survive opening.

Python generator regressions require warmup timeout/corruption to produce failed
JSON without rates, join other warmup workers, and preserve external cancellation.
The laboratory's required-workload mode must fail unavailable topology; the
mandatory CI shared-splice run uses one generator and cannot pass by skipping it.
CPU-window regressions check counter-capture brackets, upper/lower normalization,
tick quantization, multi-proxy aggregation and suppression of uncertain CPU/Gbit.

The optional `-Ddataplane_metrics=true` build has separate engine and real-socket
coverage. `test/bench_lab.py` checks paired statistics, coordinated measurement
windows, native/Python interoperability, two generators, exact bulk echo,
under-load probes, ordinary baseline comparisons without diagnostics, and child/fd
cleanup. The worker sweep verifies one process with 1/2/4 serving workers on
runners with four logical CPUs. It checks aggregate and per-worker traffic, CPU
accounting and idle fd ownership. The v3 job exercises both production profiles
in a short AB/BA smoke run. CI checks the shared splice default and
the `-Drelay_splice=false` buffered control. Diagnostic counters compile out of
ordinary builds and keep the production stats schema intact.

## Downstream stream pauses

The initial stream comparison (CI #99) used two production amd64 baseline builds with
Zig 0.17.1 in fast mode. Only `-Drelay_splice=true/false` changes. Each delay
gets a separate runner. Both rates and all direct, splice, buffered, buffered,
splice runs for that delay share the runner. Compare the variants within each
profile. The direct control uses one TCP leg and Zigveil uses two.

In a private network namespace, netem adds 20, 40 or 80 ms one way per leg.
Only traffic to the receiver (127.0.0.2) passes through the 8 or 24 Mbit/s
rate limiter. Check the queue counters in the profile log. The configured
rate is a ceiling. TCP windows, packet sizes and scheduling affect delivery.

| Burst size | Count | Period | Reader pause per burst | Requested client SO_RCVBUF |
| --- | ---: | ---: | ---: | ---: |
| 256 KiB | 80 | 250 ms | 0 | 1 MiB |
| 1 MiB | 20 | 1 s | 0 | 1 MiB |
| 4 MiB | 5 | 4 s | 0 | 1 MiB |
| 4 MiB under pressure | 6 | 2 s | 200 ms after first read | 64 KiB |

The first three schedules offer the same 1 MiB/s (8.39 Mbit/s). The pressure
case doubles this rate and uses the smaller receive window from the original
experiment. At 8 Mbit/s the source intentionally outruns the configured cap.
Each case starts a fresh connection. Zigveil always uses one worker and 64 KiB
relay rings. The test checks byte order, FIN, counters and the two retained
pipes (four descriptors) only for splice. This checks pipe activation without
instrumenting production. It cannot count spliced bytes.

Artifacts include runner metadata, the actual client receive buffer, per-burst
JSONL and summary logs. Times are in milliseconds. `raw_gap_ms` includes source
silence and client pauses. `wait_ms` is the longest receive wait after a burst
starts, excluding deliberate sleeps. `first_ms` and `completion_ms` start at
the actual send attempt. `source_late_ms` records schedule slippage and
`send_ms` includes blocked sends. `scheduled_ms` measures delivery from the
planned start and `overdue_ms` measures lateness beyond the next planned start.
These observations include TCP and scheduling effects. Percentiles use nearest
rank and can equal the maximum for small samples. Timing is descriptive, with
no fixed stall threshold. Socket timeouts guard against hung tests.

## Relay backpressure

The original `test/backpressure.py` sweep (without `--buffers`) reuses the downstream test
with 20, 40 and 80 ms one-way delay per leg. Only delivery to the client is
capped, at 24 Mbit/s. Every fresh connection receives three 4 MiB bursts
spaced two seconds apart (16.78 Mbit/s offered). This keeps the scheduled
load below the cap. The test checks content, FIN, counters and pipe activation.

Within each delay the same runner crosses three client receive settings
(Linux defaults, 64 KiB and 1 MiB requested before connect) with zero or
200 ms of reader sleep after the first read of each burst. Each combination
gets a direct control and two production passes over 4, 8, 16, 32 and 64 KiB
relay rings. The second pass reverses ring and binary order. Both binaries
use fast amd64 baseline and one worker. Below 16 KiB the splice-enabled build
cannot reach its activation threshold. At larger sizes the pipe capacity
also follows the ring size. Use the buffered control to isolate ring size.

A separate replay uses the same builds with `-Ddataplane_metrics=true` and
one pass per case. Only these replays sample TCP. Compare production timings
separately. Each artifact includes environment, log summaries and JSONL with
one record per connection. `goodput_mbps` includes the time from the first
scheduled burst to final delivery. `bursts_raw` preserves individual timings.
Use `dataplane` for full-ring events, read pauses, blocked writes, pipe
spills and actual spliced bytes. These counters cover the whole connection.

The diagnostic `tcp` series samples the endpoints about every 25 ms from
the first scheduled send. Linux TCP_INFO gives the client's local advertised
window and the peer window seen by the origin (Zigveil's receive window in
proxied runs). Both are in bytes. SO_RCVBUF is a separate socket memory
setting. The series includes unread client bytes, unsent origin bytes and
cumulative origin time limited by the receive window or send buffer. One zero-window
episode can span multiple samples. Brief events
between samples can be missed. No fixed pause threshold determines success.

### Relay and socket buffer experiment

The buffer experiment in CI #102 passed `--buffers`. It kept
the same downstream schedule, delays and cap. Clients use Linux defaults
or request 64 KiB, with and without the reader pause. Each profile includes
direct delivery and unchanged 64 KiB binaries with splice on and off.

`test/prepare_buffer_lab.py` creates a disposable build tree in RUNNER_TEMP.
Only that copy accepts larger rings and two experimental socket settings.
Production config and the forwarding quota stay unchanged. Compare the
untuned 64 KiB copy with the original first, then compare within the copy.

- Compare 64, 128 and 256 KiB per direction. With splice enabled this also
  changes pipe capacity. Buffered runs isolate ring size under Linux defaults.
- At each size, splice trials request 1 MiB for Zigveil's backend SO_RCVBUF
  before connect, its accepted client SO_SNDBUF, both or neither. Zero leaves
  the option untouched. These options affect the download direction only.
- `lab` is null for unchanged controls and direct delivery. Otherwise it gives
  the requests in bytes. `socket_setup` records getsockopt at setup, including
  any kernel limits or doubling. It does not measure subsequent autotuning.
  `requested_rcvbuf` and `initial_rcvbuf` describe the separate test client.

CI #102 ran the 12 combinations of delay, client receive setting and reader
pause as independent jobs. Each runner keeps all 35 fast cases (direct
control plus both orders of 17 variants) and 18 diagnostic replays together.
Compare variants within a job. Different profiles can use different hosts.
Omit both `--receiver` and `--pause-ms` to cover all four profiles per delay
in one invocation. Compare deadline misses, accumulated
overdue time and waits in fast runs. Use the separate diagnostic replays to
interpret backpressure, TCP windows and pipe usage. The 12 MiB synthetic
flow does not model player buffering or establish a cause for a live stall.

## Live delivery comparison on codex/stream-pauses

The unshaped throughput and latency comparison is documented in
[bench/README.md](../bench/README.md#zigveil-and-xray-on-loopback).

The earlier live delivery job ran a client, one relay and an origin in separate Linux
network namespaces. Two bridges connect them with 1500-byte veth pairs.
Each run creates a fresh network. Netem sits on bridge ports facing the
receivers, with FIFO children to avoid deliberate packet reordering.
The viewer leg has 20 ms one-way delay and the backend leg 55 ms. A token
bucket limits relay output toward the viewer to 18 Mbit/s.

CI #103 compared Zigveil with and without splice against HAProxy. The
CI #104 job paired stock fast amd64 Zigveil (one worker, 64 KiB rings,
splice enabled) with [Xray-core v26.11.9](https://github.com/XTLS/Xray-core/releases/tag/v26.11.9).
The runner checks the official Linux amd64 ZIP against its pinned SHA-256
before extracting the executable. Xray uses a fixed TCP dokodemo-door
inbound and freedom outbound with default runtime settings. Both relays
forward the same opaque bytes to the same origin. Xray does not terminate
VLESS or TLS in this test.

Each profile gets two seeds on separate runners. On each runner, pairs 1
and 2 reverse the relay order. Seed 1 starts with Zigveil, seed 2 with Xray.
Compare within each pair, then check consistency across repeats and seeds.
Each repeat uses the same media schedule for its seed. Packetization can
change which bytes experience loss even with the same netem seed.

| Profile | Change from the clean path |
| --- | --- |
| clean | Fixed delays and rate |
| jitter | Uniform delay variation of 5 ms on the viewer leg and 30 ms on the backend leg, both directions |
| loss01, loss05, loss1 | Random 0.1%, 0.5%, 1% loss respectively, origin to relay at 40–52 s and relay to viewer at 110–122 s |
| dip | Viewer delivery limited to 3 Mbit/s at 70–75 s and 145–150 s |
| mixed | Jitter, 0.5% loss windows and both rate drops |

One TCP connection per leg carries a synthetic ClientHello followed by
180 one-second downstream segments. Each rate from 4 to 12 Mbit/s occurs
20 times in a seeded shuffle. The clock starts after the origin receives
the complete hello. The source keeps absolute deadlines even after a slow
send. The test checks all bytes, EOF at each end and Zigveil's final counters. After the last
segment the viewer finishes writing before checking EOF so the test does
not depend on either relay propagating a half-close immediately.
The model excludes actual Twitch, VLESS, adaptive bitrate and decoder work.

Each player starts when 1, 2 or 4 full segments have arrived. An underrun
delays playback until the missing segment arrives and shifts later playback
deadlines. A segment arriving more than one second after its scheduled send
counts as late independently of playback. Recovery measures the time from
restoration to delivery of the first of three consecutive on-time segments
scheduled after restoration. Null means no such sequence before the next
disturbance or end. Use actual change times in the timeline.

Each artifact includes versions, hashes, qdisc statistics, relay logs and
the following files per variant. No stream payload is stored.

- `timeline.json` contains scheduled indices, send times, segment arrivals,
  maximum blocked reads excluding scheduled silence, changes and playback
  stalls, all relative to the same monotonic clock in seconds.
- `samples.jsonl` records TCP_INFO at all four sockets about every 100 ms.
  The relay's `back` and `front` sockets face the origin and viewer respectively.
  SOCK_DIAG supplies their queues. Check receive and send queues, not-yet-sent
  bytes, RTT, retransmissions and window limits against CPU, RSS and log
  growth. CPU covers the whole relay process (user and system ticks from
  /proc/PID/stat, sampled during transfer, resolution given by CLK_TCK).
  The leader's scheduling and wait channel fields describe only that thread.
  Cgroup counters can include other tasks. Snapshots can miss brief events
  and sockets after FIN.
- Pair 0 is a separate Zigveil diagnostic replay for each seed. Exclude it
  from paired timing comparisons. SIGUSR1 requests roughly one snapshot per
  second. Match requests and log byte offsets to cumulative counters in
  `relay.log`. These observations cannot time individual syscalls.
