---
description: Development, review and CI-parity checks for Zigveil.
---

# Development workflow

1. Read AGENTS.md and the applicable skills. Trace ownership and phase transitions
   before editing. Confirm the change serves the narrow passthrough workload.
2. Use Zig 0.17.1 API sources and Linux documentation to resolve uncertain signatures
   or semantics. Keep assumptions distinguishable from measured evidence.
3. Add focused tests for changed behavior through the production state machine.
   Parser tests must exercise malformed lengths and fragmentation under safety checks.
4. Run permitted checks on a Linux verification environment:

```sh
zig fmt --check build.zig src
zig build
zig build test
zig build -Doptimize=safe --prefix /tmp/zigveil-safe
zig build test -Doptimize=safe
zig build fuzz -Doptimize=safe
python3 -m py_compile test/*.py bench/*.py
python3 bench/harness.py smoke
python3 test/integration.py --binary zig-out/bin/zigveil --splice
sudo python3 test/dns_integration.py --binary zig-out/bin/zigveil
zig build -Doptimize=fast
zig build test -Doptimize=fast
python3 test/integration.py --binary zig-out/bin/zigveil --splice
sudo python3 test/dns_integration.py --binary zig-out/bin/zigveil
ulimit -n 8192
python3 test/bench_harness.py --binary zig-out/bin/zigveil
```

Keep `--splice` on the debug and fast socket runs to cover the default 64 KiB
rings and shared pipes. The ordinary diagnostics and buffered runs omit it
to retain 4 KiB ring coverage. The dedicated splice run uses both `--splice`
and `--diagnostics` to check kernel transfers against counters.

Docker/deployment changes additionally require shell syntax/lint, native image
builds, `python3 test/docker_smoke.py --image IMAGE`, and the Compose installer E2E
on a disposable systemd host. Full CI runs these checks on amd64/arm64.
The scope job skips Linux/Docker matrices only for an allowlist of Markdown guides.
Mixed changes, unknown paths, missing base history and manual dispatch select full
verification. Keep NUL-delimited paths and --no-renames so deleted/renamed code
cannot hide behind a new documentation path. CI result must fail on a failed or
cancelled required job and clearly identify a documentation-only result.
Keep Linux CI runs independent. A new push must not cancel an earlier run on
the same branch. Check the result for each requested SHA separately.
Full Linux validation explicitly selects amd64/arm64 baseline and amd64
x86_64_v3, matching production image profiles. Pass the matrix CPU to every build,
test, fuzz and optional benchmark-tool build. The default ordinary build is baseline.
Native images cover fast/safe on amd64/arm64 and amd64-v3; builds also verify PIE.

Linux CI caches the official Zig archive by release, host architecture and pinned
SHA-256. Both amd64 profiles use the same archive. Verify it before extraction
and download from ziglang.org on a cache miss or checksum mismatch. The 30-minute
Linux job limit allows for a slow download followed by a cold build.

Linux CI caches local/global Zig compilation artifacts by compiler release, runner
OS, architecture and CPU. Per-commit keys can restore earlier compatible entries;
Zig validates source/options dependencies. Cache misses must build normally.
Resolve runner.temp in step inputs and export the compiler cache path through
GITHUB_ENV; runner context is unavailable in job-level env expressions.
Keep test/fuzz Run.has_side_effects=true so compilation reuse cannot replace actual
test execution. Bump the cache schema when changing its compatibility assumptions;
do not cache success statuses or remove any verification mode to improve timings.
Scratch image builds additionally reject PT_INTERP and DT_NEEDED in the actual
production ELF. Smoke covers direct CLI/default and explicit config arguments,
missing/invalid config, Docker hosts and embedded DNS, read-only forwarding,
active SIGTERM and restart. No shell is available in the runtime.
Manual publication builds directly, while the operator checks that ordinary Linux
CI succeeded for the source code. A documentation-only source commit needs its
unchanged code revision's full run or a manual full run for that SHA. Do not repeat
the matrix or add run-status
queries/waits to publication. Keep Docker cache scopes aligned by Zig release, architecture,
CPU profile and fast/safe mode; published digests still need smoke and platform
checks.
Mandatory shared-splice workloads use --require-workloads, so topology refusal
cannot pass CI. Use one generator there to keep correctness coverage executable
on smaller runners; separate performance experiments may require more distinct CPUs.
In bench_lab, explicitly skip the two-generator subtest below four available CPUs.
Require both workload records and the requested generator count for every run.
Adaptive relay changes cover asymmetric bulk/short traffic in both orientations,
independent activation/deactivation/reactivation, simultaneous bulk, partial I/O,
pipe reclamation and both FIN halves. Preserve memory layout and compile-out in
buffered builds; operation-count regressions do not establish measured speedups.
Logging changes verify live levels, SIGUSR1/USR2, wrapping accepts, cumulative traffic, actual elapsed
rate windows, idle suppression with active connections, fixed failure batches and
their last-event context, bounded escaping/units and unchanged JSON counters.
Cover hello/idle versus connect/prefix severity and one DEBUG close with lifetime,
config-owned route and exact errno through actual sockets and artificial I/O.
Check the socket split with both real RST directions, artificial EPIPE on
both destinations, zero writes, mixed owners and wrapping totals. Reconcile
each disconnect cause to `stats` and all six other causes to `remaining`.
Keep rejecting benchmark trials with any `io_errors`.
Exercise the text report with one and multiple workers, muted logging and
uneven shares. Verify uptime across level changes, a no-traffic accept,
zero-sample means, full-length names across multiple writes and a partial
hello that selects fallback before a second timeout. Keep JSON consumers
and Docker smoke expectations aligned with their respective output modes.
Keep daemon readiness independent of log verbosity. Cover one text banner at
error/warn/info/debug, silence at none, no replay on level change and unchanged
JSON startup filtering in both worker modes. Cover disabled, rate-only and
combined per-IP settings, implicit and explicit burst, and adaptive admission
with and without IP limits. Check the new settings in Docker logs after
restarting with multiple workers. Check the single leading blank line, rounded
buffer reservation and exact `--check` bytes. Match the binary's revision,
CPU profile and optimization mode to the checkout and image matrix.
Lifecycle changes cover same-dispatch close, partial prefix writes, metadata
failure, asynchronous connect and distinct deadline phases. Check that returned
stages equal `closed + active - handshakes` and that rejection causes sum to
`rejected`. Exercise SIGUSR1 at none, repeated mailbox generations, uneven
shares and canonical route names including a literal `fallback`. Verify
peak preservation after drops, maximum-width output and the original JSON
counter schema. Keep diagnostic-only builds and ordinary builds in the matrix.
Shutdown changes cover SIGTERM/SIGINT with live connections and an empty listener,
repeated signals, all four connection phases, timer/pool/fd cleanup, retained
forwarded-byte counters/final logs and reuse of the listener port. Check shared
pipe ownership and buffered builds. Use broad bounded exit waits that detect a
drain-window regression without millisecond timing or sleeps on the success path.
DNS changes preserve bounded startup/check completion with a silent resolver and
continuous malformed or duplicate replies. Deterministic ready-I/O tests cover
retry deadlines, the overall limit and socket cleanup without wall-clock timing.
TCP option changes check old defaults, explicit bounds, invalid nested JSON before
DNS, actual IPv4/IPv6 getsockopt values, preserved inherited settings, outbound
and admitted socket paths, typed setup failure/fd cleanup and bulk/FIN with opt-ins.
Do not wait for real keepalive expiry or add per-relay option calls.

Per-IP changes need deterministic refill and collision tests, out-of-order
worker timestamps, concurrent same-key reservations, setup rollback, pressure
and stop cleanup. Run the IPv4/IPv6 tests in `test/integration.py` and reuseport
bursts in `test/workers.py` including TSan. For enabled revision measurements,
set `per_ip` and `baseline_per_ip` only on supported binaries. Keep ordinary
fast builds, exercise churn and treat any refusal as a failed performance trial.
For adaptive admission, check both pool boundaries, unequal worker shares,
same-batch pressure, prefix recovery and forwarding on existing relays.
Match both per-IP settings when benchmarking the incremental pacing cost.
Use low-pressure workloads there and exercise actual shedding in Linux CI.

5. Review the full diff for unchecked arithmetic, stale slices, prefix offsets,
   backpressure masks, FIN ordering, fd/token reuse, deadline progress and teardown.

Multi-worker changes require `test/workers.py` against debug/fast on every native
CPU profile, instrumented and buffered builds, and the scratch restart smoke.
The suite reuses existing real TLS, PROXY v2, FIN, reset and duplex cases, then
checks distinct owners, summed bytes, partition limits, acknowledged levels,
muted snapshots, repeated stop, no children and listener reclamation. Wait for
all worker listeners through the base Daemon constructor's guarded readiness
check so a startup timeout also reaps the child and releases the fixture. Unit tests
inject comptime init/spawn/event-loop failure through the production lifecycle.
Require the exact injected startup error before checking joins, signal scope,
completion fd and listener cleanup. Keep those hooks absent from shipping
config/environment. The baseline amd64 CI
also runs safe units and real multi-worker relay with `-Dtsan=true`. Pass `--tsan`
to the worker harness only for that binary; its exact thread count includes one
sanitizer background thread. Normal builds retain strict serving-thread counts.
6. Update README, design notes, agent guides and fixtures when their contract changes.
   Source is authoritative; documents must not describe an abandoned implementation.
   Routing changes must cover classification failure, partial/empty EOF and hello
   expiry, exact prefix debt, no connect failover and timer-driven fd reconciliation.
   Exercise PROXY v2 on SNI routes and fallback independently, including mixed
   settings on one endpoint, route-only reservation and the 1 GiB cap. Check exact
   bytes, real accepted endpoints, partial header/prefix writes, pooled reuse,
   metadata failure, TLS after header consumption and zero queries/header on raw
   selections. For both header sizes, check that the first client byte in the
   pending send slice still has the address passed to the first successful recv.
7. Check the actual workflow result for the final commit. Report which checks ran
   and any limits; absence of execution is not a passing test result.

Performance changes additionally follow the benchmark guide. Measure Zigveil
directly under reproducible workloads before making throughput claims. The manual
Benchmarks workflow records hosted-runner measurements and direct-origin controls;
inspect all repetitions and artifacts, and retain failures. Harness changes must
preserve bounded echo credit, failed-run JSON/nonzero status and cancellation cleanup.
Cover pre-measurement warmup failures as well: keep rates null, cancel/join every
owned warmup task before closing streams, and propagate external cancellation.
Python payload-pattern initialization is lazy but must finish before data warmup
and ready/go, including bulk with warmup disabled. Preserve its seed/content and
full byte validation; never move first-time generation into a measured window.

For dataplane work, compare baseline/candidate in one Benchmarks job. Verify
AB/BA ordering for two variants and one direct control per workload and repetition
when selected. Reverse only the ring sweep. Check separate
generator/origin CPU, measurement-window skew, repeated paired deltas, tail latency
under bulk load, exact payload validation and post-drain fd ownership.
For loaded-latency report the paired p99 and goodput verdicts independently,
including an inconclusive or missing interval for either metric.
Bracket each proxy byte-counter capture with CPU samples, including tick uncertainty
when schedstat is missing. Normalize the upper CPU bound only if the aggregate
bound width is at most 1%; retain wider ranges as raw data and leave CPU/Gbit null.
Keep generator/origin CPU independent of the proxy-byte denominator.
Measure
`-Ddataplane_metrics=true` observer overhead against ordinary fast. Perf
availability is a measured capability, not a prerequisite; missing counters are null.
Run `test/bench_lab.py` against an instrumented binary and instrumented unit tests in
debug, safe and fast. safe unit coverage also checks the
buffered control. For structural dataplane changes, select an explicit production
baseline compatible with Zig 0.17.1 and compare ordinary fast builds using the same
compiler. Keep the same CPU profile for revision comparisons. The explicit
amd64-v3 pair changes only the proxy CPU target on one compatible runner, using
one SHA and the same baseline workload tool. For worker scaling keep one process,
one binary and constant process limits. Account for all TIDs, check peer affinity
and report shared-CPU results as contention measurements. Baseline and
diagnostic benchmark builds are opt-in. Repeat and localize any sustained regression;
inspect generated code when that diagnosis requires it.
Keep one-off profiles, disassembly and measurement output in CI artifacts or an
ignored results directory, outside the maintained source and documentation.
