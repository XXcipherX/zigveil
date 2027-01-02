---
name: zigveil-architecture
description: Runtime ownership, bounded resources, SNI routing and opaque TCP relay invariants.
---

# Architecture

## Stack and intent

- Zig 0.17.1, Linux x86_64/aarch64, standard library only, no libc dependency.
- One process, 1..16 independent level-triggered epoll owners; default one.
- Optional externally managed SO_REUSEPORT processes; limits remain per process.
- Static numeric addresses after startup hostname resolution; immutable JSON config.
- No termination or payload parsing after selection. Each route and fallback
  can independently prepend PROXY v2 before the unchanged client stream.

The complete rationale is [docs/DESIGN.md](../../../docs/DESIGN.md).

## Ownership and dependency boundaries

`main.zig` owns config lifetime and startup validation. `Config` owns its parsed
JSON and Route array; its values outlive `Server`. `lookupRoute` lends a const Route
pointer; configuration tests use the same lookup entry point as the production
connection engine. The server owns all fds, registrations, connection slots,
freelists and byte slabs. A slot borrows exactly
two relay slices and, while needed, one staging slice. Configuration endpoints and
owned `Name` values cannot refer into a recycled staging buffer.

`runtime.zig` coordinates multiple owners only when workers > 1. Its fixed worker
array and log writer must be initialized in place before spawn. Borrowed Config
views share immutable routes/JSON but contain partitioned C/H; never deinit them.
Each worker owns all Server cleanup. Close its listener and publish failure before
teardown logging. Only the finished state permits consuming the final snapshot.
The controller owns its signalfd, completion fd and each control fd until joins.
Initialize every worker before releasing START. STOP supersedes other commands.
Check every joined worker for a failure missed during stop. Preserve the first
observed failure and return WorkerFailed even if TERM won the signal race.
Preserve SNAPSHOT/LEVEL if they coalesce with START at the gate.

Schedule periodic worker snapshots only when INFO is enabled. Keep explicit
requests, level acknowledgements and heartbeats independent of that deadline.
Separate requested and final snapshots. Release/acquire generation publication
protects plain counters; never read Server.counts from the controller or overwrite
a requested snapshot before it is consumed. Only final counters are exact after
join. Live captures have nearby sampling times. Counter sums exclude errno;
diagnostic maxima use max. Keep the uncommon errno publication on failure only.
No atomic byte increments, socket handoff or shared relay pipe pair is allowed.
Single-owner runLoop(false) must compile out control/heartbeat work.

`main` owns the optional `per_ip.Table` for the full process lifetime. Pass
one borrowed handle through Runtime to every Server before spawning. Only the
address accounting is shared. Never partition per-IP budgets, inspect another
owner's pools or hold a bucket lock across I/O or logging. Single-owner mode
skips the mutex. Check capacity before charging, and roll back concurrent claims
on socket setup failure. Keep the token spent. Reconcile returns the handshake
claim with staging. Drop returns the connection claim plus any retained stage.
An index is valid only for a still-pinned dimension. Rate-only and released
dimensions must skip dereferencing it. Preserve full-key comparisons, bounded
search and unexpired debt. Pass monotonic nanoseconds to Table.admit and derive
millisecond pacing and slot deadlines from the same clock sample. Clamp bucket
time under the lock and use saturating refill against u64 token debt.
See [per-IP accounting](../../../docs/DESIGN.md#per-ip-accounting).

`admission.Admission` belongs to one Server and uses the partitioned C/H.
Maintain the stage gauge and both peaks even with pacing disabled.
An optional next-admission timestamp represents normal (absent) or pressure
(present, even after expiry). Enter at either high mark on acquisition. Leave
at both low marks on release. Count staging through prefix drain. Pass the
post-transition active count and whether a stage was returned, including
immediate closes and shutdown. Check hard capacity and pacing before per-IP.
Only acquiring both slots advances pacing. Do not alter session deadlines,
listener backoff or relay scheduling. See [adaptive admission](../../../docs/DESIGN.md#adaptive-admission).

`connection.zig` owns connection transitions, offsets, EOF/FIN and deadlines.
`linux_io.zig` supplies synchronous nonblocking operations. `server.zig` reconciles
interest and performs teardown. `pool.zig` retains generations between uses;
reinitializing an occupied connection must never reset that metadata.

Each owner's Io holds the configured optional TCP settings. configureSocket applies
NODELAY and SO_OOBINLINE once on admission or before backend connect. Keepalive
and user timeout are applied only if configured. Failed client setup closes before
pool acquisition and counts rejected with errno context; outgoing failure closes
before fd transfer and remains a connect failure. Keep stream deadlines and byte
accounting independent of kernel probes/ACKs; no relay-event socket setup is allowed.

The engine's I/O type seam exists for `connection_test.zig`. It is not an async
runtime or a generic event-loop backend. Avoid dependencies from parser/buffer/pool
modules back into Server.

`backend.zig` validates IP/hostname-plus-port syntax. Config checks the whole input
before calling the startup resolver. Cache only during config parsing. Share
results across case and ports, preserve the root dot and revalidate every port.
Resolve synchronously into a fixed two-address
selection before bind. The first IPv4, otherwise first
IPv6, is validated and stored as a numeric endpoint. Keep DNS resources and lookup
out of the serving path; changes to DNS require a restart. `--check` resolves names
but does not connect. Preserve unicast/self-target checks after resolution.
`startup_dns.zig` checks composed search names before copying or query encoding,
using one resolver snapshot per lookup. Preserve hosts/localhost precedence and
absolute names; skip invalid/overlong search candidates without querying them.
Keep hosts parsing bounded by field length. Match complete aliases across reader
refills, ignore comments and preserve the last line even without a newline.
Each queried name has an absolute DNS deadline; clamp retry deadlines to it and
check time before and after each receive. A final batch returned at or past
the lookup deadline cannot complete the lookup, even with both valid answers.

## State transitions

`hello → connecting → relaying → closed`, with immediate connect permitted.
`relaying` initially retains the staged prefix and an absolute prefix deadline.
The entire received range, not the parsed message length, is prefix debt. Sending
it directly avoids a staging-to-ring copy. Release staging only after debt is zero
or both fds close; later reads cannot overtake that debt.

Fallback is a default pre-routing destination: unknown/missing SNI, classifier
failure, partial EOF and partial hello deadline may select it. Empty input, fatal
transport errors and admission exhaustion never do. Selected backend failures
never reroute. Check client SO_ERROR on every fallback path before recording
selection, preparing PROXY v2 or dialing. Count a partial hello timeout only
after a clear probe. Server must reconcile the new fd and bounded phase timer.

Receive and parse up to 65536 bytes after `config.stageHeadroom()`. Keep the
client prefix at its receive address. Use the matched route flag or, only for
fallback, `fallback_proxy_protocol`. Both default to raw. Only an opted-in
selection queries the accepted peer/local endpoints and
places the 28/52-byte header immediately before the prefix. Slice off all unused
headroom before connecting, including the full reserve for raw streams. Count
`stage_sent` from the start of this slice and exclude generated bytes from payload
counters. Unsupported metadata rejects, exact query errno uses client/socket-error
accounting, and pooled init clears header state.

Each ring is independently bounded. Head advances and write offsets never
exceed one capacity. Use a single wrap, including for non-power-of-two fixtures. Full ring disables that source read; nonempty
ring/prefix enables destination OUT. Empty output never keeps OUT subscribed.
RDHUP/HUP is a hint, recv(0) is EOF. EOF plus drained debt causes one SHUT_WR;
reverse traffic remains allowed. Both FIN halves finish normally; errors close
both fds. Cached events validate generation and role before state access.

Bulk-eligible callbacks may borrow the serving owner's two empty splice pipes.
Always reclaim pending pipe bytes before returning, on every success/error/yield
path. Spill live debt into that connection's bounded ring; discard fatal debt.
Never carry another connection's bytes in a shared pipe across callbacks. Shared
pipes close once with Io, never with a slot. `relay_pipe.Pipe` is the owned handle;
Keep `Borrowed` local to a single pump. Its defer reclaims pending data before
interest calculation or teardown. Check both pipe lengths in the I/O fixture.
Adaptive eligibility and consecutive short-read counts belong to Direction.
Watch PRI only for readable splice-eligible sources. Switch that direction to
recv at urgent marks and confirm zero-byte TCP splice reads with recv before EOF.
Keep earlier pipe bytes ordered and charge the confirmation to the call budget.
Check deactivation at pump entry only against that direction's debt. Keep the
16 KiB activation, 1 KiB short-read and 32-read thresholds and owner-local pair.
Io owns the retry deadline for temporary pipe setup failures. Use dispatch time
and retry only on eligible reads after ring drain. Never cache failure on a
connection. Reclaim failures disable the pair permanently. Opposite traffic must not activate,
reset or deactivate its peer's adaptive state. Verify the smaller Direction
layout with splice and the unchanged buffered-only layout.
Short-message fallback, prefix order,
FIN-after-drain and typed socket failures remain the production state machine.

ENOTCONN after drained SHUT_WR completes only that half when SO_ERROR is clear;
pending errors remain fatal. Config self-target checks cover exact addresses and
wildcard loopback, with mapped IPv4 aliases and V6ONLY family separation. They do
not discover local interfaces or prove that indirect routing loops are absent.

`io_result.zig` carries either success or exact Linux errno, including unknown
values. One fatal close increments `io_errors`, one socket side/operation and one
cause. SO_ERROR probes have their own operation; do not pretend they were recv/send
failures. Connect/accept counters stay separate. Error dimensions must add to the
aggregate separately. PROXY v2 peer/local address queries use client/socket_error
too and preserve the exact errno. `last_other_io_errno` is a gauge, not a third event count.
Preserve FIN/reset semantics and classify only on failure. Stats retain a fixed
buffer with a compile-time worst-case bound.

For the SIGUSR1 socket split, `Server.drop` passes the retained I/O failure
once to `Details.recordIoFailure` before log filtering. Keep only the backend
ECONNRESET and EPIPE counts in owner-local details. Aggregate their acquired
copies alongside the matching raw counters. Subtract each from its process
cause total to recover the client side. Keep `Counters` and `worker_stats`
unchanged. A socket operation alone cannot identify its errno.

`startup.zig` owns the release string and the startup presentation. Keep the
text banner at one complete sink write per process after initialization,
including its single leading blank line. Show the compiled CPU profile and
`@tagName(builtin.mode)` together. Round only the displayed buffer total to
at most two decimals after including PROXY v2 headroom. Keep exact bytes in
`--check`. The controller uses the original Config before releasing START.
Worker views have partitioned limits and must never print a banner. Use the
typed numeric listener and bounded metadata only. Every text level except
none shows the banner once. Render `Admission` from process settings only.
Use `PerIp.capacity()` for the effective burst. Keep the nominal `Adaptive`
percentages aligned with `Marks.init` in `admission.zig` before local rounding.
Never read the shared table or live worker state to format the banner.
Preserve the existing INFO process and DEBUG worker started events in JSON.
Keep CLI diagnostics, signal changes and readiness independent of this output.

`log.zig` is owner-local; main retains the aggregate Logger in multi-worker mode.
Levels/formats come from config; SIGUSR2 changes all owners through an acknowledged
absolute-level command. The cold Writer mutex covers complete output records only.
Periodic text INFO shows new accepts and cumulative up/down totals with rates
from wrapping byte deltas over actual monotonic elapsed time. Round only the
`New` window label to whole seconds (minimum 1s). Retain actual milliseconds
for rate denominators and DEBUG lifetimes. Suppress the summary when accepts,
traffic and active count are unchanged. Keep pending deltas when
INFO remains visible across a same-millisecond level change. Reset the baseline
across muted intervals.
Keep the uptime origin across every level change. Retain the complete
previous snapshot for JSON change detection; JSON stats retain every original
counter. Use each severity’s last context as its pending flag. An empty group
requires no formatting or reset. Warning/error events enter fixed batches
on cold failure paths; each owner emits at most one line per severity per second. Counts cover
the batch and any last context describes only the most recent event. Hello/idle expiry
and reset/pipe outcomes stay in diagnostics/debug; connect/prefix expiry and actual
admission/resource pressure warn. No arbitrary reset-count escalation.
SIGUSR1 explicitly requests totals even at none. DEBUG emits one close record with
lifetime, configured route and final phase/reason, never per packet or every phase.
Acceptance time and config-owned route pointers are lifecycle metadata; the loop's
existing timestamp supplies close lifetime. Fatal connect/I/O errno is retained by
value for that close record without another probe or successful-I/O work.
All formatting is bounded and occurs after filtering; stderr writes may block.

`observability.zig` owns the [lifecycle snapshot contract](../../../docs/DESIGN.md#lifecycle-snapshots).
Update route rows on reconciled phase changes and drop. A dispatch can select,
fail or drain and close without an intervening reconcile. Use the same previous
phase for timers and accounting. Treat pending connects and prefixes as live
stages. Record durations once on staging return and retain the end timestamp
for DEBUG. Count refusals regardless of log level, including metadata and
epoll failures after reservation. A listener retry consumes no slot.

Count a partial hello timeout that selects fallback on the first selection
transition. A subsequent terminal timeout on the same connection also counts.
Empty/partial closes without selection use the staged length. Reuse the per-route
connect timeout counts in the existing route pass. Sum prefix and idle expiries
from the same worker snapshots. Reconcile all five groups to `timeouts`.

The explicit control bit adds details to the existing snapshot generation.
Keep live rows in Server and requested copies in controller-owned memory
through joins. Acquire all published generations before reading. Sum only
additive fields, take maxima for elapsed times and never combine pool peaks.
Do not copy route arrays on periodic or level requests. Keep route labels
canonical and configuration-owned, with `@fallback` as the reserved label.
`report.zig` renders text on request in whole-line blocks of at most 4096 bytes.
Do not lock while merging worker counts or building rows. Print the variable-length
route last, preserve each worker's own peaks and never scan live slots. JSON keeps
the original detailed records and exact worker counters.

SIGTERM/SIGINT set an immediate stop request, unregister/close the listener once
before logging the stop and leaving event dispatch. Do not drive further cached
socket events or expiry work. Existing drop handles hello/connect/prefix/relay:
cancel the timer, DEL registered socket roles, close both fds, return staging and
release the slot, updating active/closed once. Queued userspace bytes may be
discarded; stopping does not count as an I/O error. Final enabled logs follow drop.
Every pump has already returned its borrow, so shared pipes remain Io-owned until
Server.deinit closes its pipes/epoll and frees pools/slabs. The single owner also
owns its Signals scope. Close the controller signalfd only after all joins. Keep
control signals blocked through daemon exit. Reusable scopes restore the mask. Repeated
stop signals must not close the listener again. The stop state is a boolean request,
not a future deadline. There is no session drain window;
Docker/systemd timeouts are emergency limits.

## Resource and time model

Buffer capacity = `connections × 2 × ring_bytes + handshakes × (65536 + headroom)`.
Headroom is 52 if any route or fallback enables PROXY v2, otherwise zero.
All worker views share the compiled route flags and enabled route count.
Defaults: 1024/64 slots, 65536-byte rings, 132 MiB reserved buffer space.
Metadata and kernel socket memory are additional; virtual capacity is not RSS.
User-owned slabs allocate at startup. Splice acquires a fixed pair of kernel
pipes lazily, with at most two ring capacities and four fds per owner. Startup
checks `2 × max_connections + 12` fds for N=1 (`+ 8` when splice is disabled).
For N>1 use `2*C+8*N+8` or `2*C+4*N+8` without splice. requiredFds is the shared
formula. Server/Runtime validate before allocating serving resources; main checks
the same limit separately only for --check. C/H are process totals:
divide with remainders; require both >= N; never clone whole slabs per owner.
Explicit workers is 1..16 with default 1; no auto or forced affinity.
Do not introduce per-packet allocation, copies
for compaction, growing queues or hidden std.Io jobs.

An indexed heap holds one timer per active slot, updated on phase changes and
cancelled before release. Absolute hello/connect/prefix timestamps differ from
sliding relay activity. Positive recv/send/splice byte counts update activity; EAGAIN,
readiness and EOF do not. Idle deadlines are rechecked lazily when the stored
deadline is due, avoiding per-packet heap changes. Prefix expiry remains enabled
when idle expiry is disabled. Use fresh admission and dispatch timestamps.
Treat EINTR as an empty event batch and recompute the wait from absolute times.
Socket and expiration quotas bound each event batch.
Accept's 64-attempt budget includes EINTR and per-connection network failures.
Only resource pressure pauses listener interest; fatal accept failures stop serving.
Backend EMFILE/ENFILE also pause this owner's admission for 250 ms after ordinary
teardown, including fallback selected by a timer. Count only the connect failure.
On ENOSPC/ENOMEM adding a data watch, drop that slot, preserve the epoll errno
and end admission for 250 ms. Retry listener ADD under the same pressure without
dropping other slots. Keep initial registration and MOD failures fatal.

## Change review checklist

Trace ownership across every failure exit and pool release. Check both fd roles
and stale batched events. Check every partial-send offset and prefix ordering.
Exercise both FIN orders, resets, held buffers, timer expiry and slot reuse. If a
new bound or config key is necessary, validate it before bind and document units,
per-process semantics and the memory formula. Explain algorithmic costs and
ownership for structural changes; measure workloads before claiming a throughput
or latency improvement or choosing capacity limits from performance results.
Review the [dataplane choices](../../../docs/DESIGN.md#dataplane-choices) before
changing event dispatch, readiness handling, fairness quanta or pipe ownership.
Dataplane changes must preserve paired ordinary fast performance, including loaded
latency and CPU/Gbit, with an explicit Zig 0.17.1 baseline. Diagnostic benchmark
builds are opt-in and measure the observer effect.
