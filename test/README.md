# Verification

The Linux suites exercise per-IP staging release before connection close,
address isolation on loopback, IPv6 listeners, rate history across empty EOF
and simultaneous same-source accepts on separate reuseport workers. The worker
suite repeats the shared-budget checks under ThreadSanitizer in Linux CI.
Per-IP unit tests use explicit nanosecond timestamps to check a one-token
burst at maximum rate, fractional refill, reordered samples and saturation
at maximum debt.
Adaptive cases cover staggered worker capacities, a whole accept burst,
pressure from silent handshakes or established relays, recovery on prefix drain
and interaction with IP quotas. Existing relays exchange bytes during pacing.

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
The startup-timeout case requires two listeners after one real listener has
bound. It checks that the constructor reaps the child, closes the log and
removes the temporary directory before the context manager can take over.
The suite also reuses existing real TLS, route and fallback PROXY v2, duplex/backpressure, TCP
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
| Pending reset | Queued client bytes followed by a pending SO_ERROR on each fallback path. Preserve classifier counters and record one transport error without selecting a route, preparing PROXY v2 or connecting |
| PROXY v2 | Independent SNI and fallback selection, strict 0/2 settings, shared reservation and 1 GiB cap, IPv4/IPv6/mapped bytes, metadata failures, partial header/prefix writes, EAGAIN, async connect, reverse reply, FIN ordering and pooled reuse. Raw paths skip queries and headers |
| Hostname backends | Mandatory port, URLs rejected, startup resolution, IPv4 preference/IPv6-only selection, failure cleanup and resolved self-target validation |
| Self targets | Exact/wildcard-loopback and mapped aliases in routes/fallback; other ports, remote peers and V6ONLY family independence |
| Accept errors | Production raw-result decoder: interrupted, empty, per-connection, resource-pressure and fatal outcomes |
| Preservation | Hello plus coalesced tail, maximum prefix sent through small relay rings, unchanged receive address of the 65536-byte prefix after IPv4 and IPv6 PROXY v2 preparation |
| Partial I/O and pressure | Short sends in both directions, full ring suppressing source reads, resume |
| Adaptive direction selection | Bulk/short traffic in both orientations, independent activation and deactivation, later bulk reactivation, simultaneous bulk with EAGAIN/partial sends, exact bytes/FINs and a smaller Direction with splice and unchanged size in buffered builds |
| Shared pipes | Temporary and permanent setup errors, resize policy, retry boundary, pair reuse and final descriptor cleanup. The Linux suite forces a partial allocation and checks recovery on the same connection |
| EOF and FIN | Both half-close orders, drain before FIN/ENOTCONN, opposite buffered data, no repeated shutdown, zero splice at an urgent mark with earlier bytes still queued |
| Failures | Connect/read/write failures, fatal shutdown and ENOTCONN with pending reset on both peers |
| Error dimensions | Exact errno through production read/write/shutdown/SO_ERROR paths; both socket roles, unknown errno, zero writes, aggregate consistency and no double count |
| Socket summary | Mixed worker totals, disconnects by socket, remaining causes, empty sides, wrapping u64 arithmetic and unchanged raw JSON |
| Stats bounds | Maximum-width u64 values produce complete JSON within the fixed 4096-byte buffer |
| Startup banner | Disabled and independent per-IP limits, singular counts, effective burst and nominal adaptive thresholds |
| Lifecycle observations | Partial sends and async connect with deterministic timestamps, unreached stages, maxima, isolated mailbox copies, same-dispatch closes and bounded text/JSON |
| Logging | Severity filtering, fixed one-second failure batches, cumulative traffic and actual elapsed rates, idle suppression, control/JSON escaping and maximum-width context/units |
| Shared kernel queues | Exact prefix ordering, empty borrow/return, slow writes and ring spills, uneven reads at fairness boundaries, source EAGAIN and page pressure, both FIN orders, RST/EPIPE/ENOTCONN, allocation failure, reuse and small/large phase transitions |
| Time | Hello/connect/prefix/idle expiry and disabled established idle |
| Lifetime | Pool exhaustion, role/generation tokens and stale events after reuse |
| Per-IP accounting | Exact and mapped keys, collisions, fixed table exhaustion, partial refill, stale timestamps, concurrent spending, setup rollback, epoll pressure and all shutdown phases |
| Adaptive admission | Both occupancy thresholds and hysteresis, precise pacing boundaries, no accumulated credit, smallest pool, uneven shares and bounded arithmetic |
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
real TLS passthrough through an IPv6 backend, a raw SNI route and PROXY v2
receivers on both SNI and fallback. Mixed framing tests alternate destinations
on one endpoint and check wildcard IPv4/IPv6 client endpoints, payload accounting
and metadata query counts. Fallback cases cover classification limits, partial EOF/deadline,
empty input, fd/staging recovery with one slot, no unrelated connect failover and
config preflight/version validation. Certificates are generated temporarily
by OpenSSL. It does not require third-party Python packages.

IPv6 `--check` cases verify specific failures for multicast, mapped listeners
and link-local addresses without scope. They also cover valid native listeners
and mapped IPv4 destinations, both as SNI routes and as fallback.

Backend descriptor pressure cases reserve the last free fd for the accepted
client and force EMFILE on the routed or timer-selected backend. They check
listener suspension, continued traffic on another stream, exact failure
accounting and reuse of the slot, stage and per-IP claims after recovery.

Single- and multi-worker startup tests check one `Admission` section per text
banner, process-wide limits, silence at `none` and unchanged JSON `started`
events with protection enabled. Docker smoke checks the default banner and
restarts the same container with both controls enabled.

The JSON socket harness checks each explicit generation against process totals.
It reconciles route selections, active slots, connect failures, rejection causes,
returned staging slots, prefix completions and the sum of phase durations.
Tests distinguish configured SNI names `fallback` and `unselected` from the
special JSON DEBUG close labels on the same endpoint, check snapshot labels,
suppress raw unknown names, verify DEBUG timing fields and exercise
peak occupancy and pressure transitions at uneven worker capacities. Muted
snapshots retain IP and pacing refusal causes across workers and log levels.
For each SIGUSR1 the harness also reconciles both disconnect rows to the errno totals,
the remaining six causes to `remaining` and worker I/O totals to `stats.io_errors`.

Live logging tests check new accepts, compact cumulative text, rates, explicit reports,
quiet established idle connections, warning bursts with backend/errno context and
exhausted-pool identification, info/warn/error/none filtering, the SIGUSR2 cycle,
snapshots while muted, hello/idle expiry severity and one DEBUG close with lifetime,
configured route and precise RST details without payload leakage or changed accounting.
Single and multiple workers exercise one partial hello that reaches fallback
and later expires idle, plus a silent client at `none`. Check the three deadline
events against two connections. Unit tests cover the no-fallback case, a
second connect deadline, prefix expiry, uptime and wrapping accept deltas,
zero denominators, maximum-width ratios and 1024 long rows across bounded writes.
Invalid logging settings fail before bind. Readiness checks an owned socket without probe
traffic and works independently of INFO output. Single-owner readiness and worker
listener counts share the same PID/port-filtered LISTEN inode iterator.

Shutdown integration holds a silent hello and a live long-lived relay open until
SIGTERM/SIGINT, then requires exit within five seconds, both peers to close, final
active=0, consistent counters and DEBUG stopping records. Empty-listener SIGTERM
and immediate reuse of the old port are checked separately. These tests run for
both shared-splice and buffered binaries through the existing CI matrix. Native
Docker smoke also stops an open relay through the PID 1 entrypoint with a generous
ten-second bound, then restarts the container on the same port with two workers.
It requests SIGUSR1 at warn, checks both pools, one active route and a clean
I/O footer, then sends more bytes on that same stream. The shutdown
watchdog limits remain unchanged.

TCP urgent data cases send MSG_OOB from each peer with and without a queued
FIN. They require the urgent byte in order, the following bytes and a reply
after half-close. With `--splice`, bulk traffic first qualifies that direction
and diagnostic builds also check that splice transferred bytes.

Controlled client and backend RST tests use zero SO_LINGER after an echoed prefix.
The daemon is stopped temporarily with SIGSTOP while RST is queued, then resumed:
the existing EPOLLERR probe deterministically reports ECONNRESET on the correct
socket side. Each test checks exact operation/cause dimensions and the
corresponding disconnect row in single- and multi-worker mode, including a
muted backend reset. Separate single-worker cases block each direction in turn
with idle expiry disabled. They inspect epoll watches in /proc to confirm that
the source has paused reads while the target needs EPOLLOUT, then require a
reset to release the slot without draining the target.
Both FIN orders and full-duplex bulk additionally require
zero I/O errors after clean drain. EPIPE is checked through the production engine for both send
destinations and a real Linux socketpair after local SHUT_WR. A daemon-level EPIPE
race is not asserted: its existing error probe can consume reset before send.

```sh
python3 test/integration.py --binary zig-out/bin/zigveil --splice
```

Debug and fast CI use `--splice` to enable the shared-pipe regressions and
default the fixture to the daemon's 64 KiB relay buffers. Individual cases
can override the buffer size. Omit the flag for `-Drelay_splice=false`.
The ordinary diagnostic and buffered runs keep the 4 KiB fixture default.
The dedicated splice run adds `--diagnostics` to verify transfer counters.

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
after a DNS answer changes, large hosts lists, sequential names, exact
stream bytes, clean FIN and a single serving thread after resolver teardown.
No external DNS service is required. CI runs this suite in both build modes on
both architectures. The ordinary integration suite also checks localhost routes
and fallback.
Full Linux CI uses explicit baseline CPUs on amd64/arm64 and also runs the suite
on amd64 x86_64_v3, matching the production image profiles.
DNS regressions also cover oversized/invalid search candidates, valid search,
absolute names, hosts precedence and retries of only the incomplete family
after TC or a missing additional record, without a public resolver. Zero DNS attempts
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
The muted two-worker update first exposes one listening inode twice to the
installer, then restarts the container after a complete sample. Readiness
requires two fresh samples from the replacement. Explicit preflight errors
remain visible with log_level none.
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
