# Zigveil contributor and agent guide

Zigveil is a Zig 0.17.1 Linux TCP passthrough daemon. Keep its scope small: inspect
the initial ClientHello, choose a static SNI route or default backend, forward
every original byte unchanged. Each SNI route and fallback can opt into PROXY v2.

Read the relevant project guides before changing behavior:

- [.agent/skills/architecture/SKILL.md](.agent/skills/architecture/SKILL.md)
- [.agent/skills/zig-gotchas/SKILL.md](.agent/skills/zig-gotchas/SKILL.md)
- [.agent/skills/client-behavior/SKILL.md](.agent/skills/client-behavior/SKILL.md)
- [.agent/workflows/development.md](.agent/workflows/development.md)
- [.agent/workflows/diagnostics.md](.agent/workflows/diagnostics.md)
- [.agent/workflows/deployment.md](.agent/workflows/deployment.md)
- [.agent/workflows/migration.md](.agent/workflows/migration.md)

## Invariants

1. Client input is untrusted. Every length and slice is checked in fast too.
2. ClientHello parsing performs no I/O or allocation and never mutates its input.
3. The entire received prefix is sent once, in order, before later client bytes.
   Prepend PROXY v2 once only for a selected destination configured with `2`.
   `routes[].proxy_protocol` and `fallback_proxy_protocol` default to raw (`0`)
   independently, even on a shared endpoint. Raw paths skip metadata queries.
4. No serving-path heap allocation or growing queue; reservations stay bounded.
5. Read EOF and write FIN are independent in both directions. Drain before SHUT_WR.
   ENOTCONN completes only the drained write half after a clear SO_ERROR probe.
6. Slot generations must be validated before any cached epoll event touches state.
7. A blocked peer must suppress the appropriate source read; EAGAIN is not progress.
8. Absolute hello/connect/prefix deadlines must survive activity and disabled idle.
9. Each serving loop owns its mutable dataplane state. Workers never share sockets,
   rings, pools, timers or splice borrows. Process control and complete log writes
   are cold synchronization only; no payload handoff or atomic byte counters.
   Synchronous startup lookups must finish before any listener is bound.
   DNS receive drains obey absolute retry/lookup deadlines even while data is ready.
10. Keep docs/config/test expectations aligned with implemented behavior.
11. Preserve exact Linux errno by value. Count fatal I/O once, with one actual
    socket side/operation and one cause; keep accept/connect/deadline errors separate.
    Keep ECONNRESET and EPIPE in `io_errors`. On SIGUSR1 split these two causes
    by observed socket side. Derive client counts and `remaining` from the same
    generation as the backend subset. Keep benchmark checks on full `io_errors`.
12. Filter logs before formatting. Text INFO shows new accepts, cumulative traffic
    and rates over actual monotonic elapsed time. DEBUG emits one close record with lifetime and
    configured route. No payloads or client IPs. Preserve grouped warning rate limits,
    hello/idle versus connect/prefix severity, idle suppression, explicit snapshots
    and the complete unchanged JSON counter schema.
13. Each worker's Io owns two shared pipes, never a slot. A pump returns its borrow empty on
    every exit; deferred live bytes belong to that connection's fixed ring.
    Adaptive eligibility/short-read counts belong to each Direction; opposite
    traffic must not select its mode or gate its drained deactivation.
14. Dataplane diagnostics remain compile-time optional with zero production
    storage/work. Validate structural dataplane changes against an explicit
    production baseline using ordinary fast and paired measurements on the same runner.
15. Fallback is pre-routing only. Classifier failure and partial EOF/deadline may
    select it; empty input, fatal transport errors and capacity failures cannot.
    A selected backend's failure never retries a second destination. PPv2 metadata
    comes only from that accepted socket, never client-supplied metadata or guesses.
    Reserve 52 bytes per staging slot if any destination needs framing. Keep
    the full 65536-byte inspection window and exclude headers from payload totals.
16. SIGTERM/SIGINT close the listener once and leave dispatch for ordinary slot
    teardown immediately. Do not drain active sessions or replay cached events.
    Cancel timers and return staging/slots before final totals; Io alone closes
    shared pipes in Server.deinit. Repeated stop signals are idempotent. Deployment
    stop timeouts are watchdog limits, never a mandatory delay.
17. TCP keepalive/user timeout are explicit independent opt-ins, configured once
    on admitted clients and new backends before connect. Defaults add no calls or
    overwrite inherited options. Validate Linux int bounds before DNS/bind; preserve
    setup errno/fd ownership. Probes/ACKs never count as stream I/O or refresh idle.
18. workers defaults to 1; explicit 1..16 only. C/H are process totals divided with
    remainders, never cloned. Require at least one slot/stage per owner. Check the
    shared fd table for all listeners/epolls/eventfds/pipes before spawning.
19. Runtime addresses are stable after threads spawn. Gate serving until every
    worker exists. One process signal scope precedes spawn and outlives all joins.
    Each worker owns Server cleanup; the controller owns control/completion fds.
    Separate request snapshots from final snapshots. Acquire publication before
    reading; never overwrite until the controller consumes the old generation.
    On worker failure stop peers; close the failed listener before teardown.
20. Optional per_ip limits apply once per exact TCP peer across all workers.
    Keep the fixed table alive through all joins. Serialize only admission and
    release within a bucket. Never evict live claims or unpaid token debt.
    Handshakes own staging through prefix drain. Return outstanding claims on
    every setup failure and drop. No client addresses in logs or relay locks.
21. Adaptive admission is optional and worker-local. Use each owner's actual
    connection/staging shares and post-transition occupancy. Check hard capacity,
    pacing, then per-IP limits. Advance pacing only on successful reservations.
    Never evict, shorten deadlines or change forwarding for existing connections.
22. Lifecycle details are cumulative at every verbosity. Emit them only on
    SIGUSR1, with setup times also on the existing DEBUG close. Reuse dispatch
    timestamps and count each staging return and rejection cause exactly once.
    Keep peaks local, route keys limited to configured indices and fallback,
    and requested route copies alive through join. Preserve the existing
    JSON `stats`, `worker_stats` and optional `dataplane` records. Count a partial
    hello expiry at fallback selection even if a later deadline closes the same
    session. Keep uptime independent of level changes. Stream text reports in
    bounded writes between whole rows, using only configuration-owned labels. No slot scans,
    payload counters, shared log locks or clock reads on behalf of diagnostics
    in the relay pump.

## Change discipline

Use authoritative Zig 0.17.1 sources for API signatures. Do not translate old
`std.net`/`std.posix` examples by guesswork. Keep the raw syscall boundary focused.
Test behavior through the production engine with artificial partial I/O, then
verify OS interactions through Linux integration tests. Report actual test results;
do not infer that a check passed merely from successful compilation.

Do not add speculative event backends, zero-copy machinery, HTTP features, runtime
DNS refresh/discovery or alternative worker frameworks. Explain algorithmic costs and ownership for
structural choices. Quantified performance claims need controlled measurements
with workload, capacity, build mode, CPU/kernel versions and raw data. Keep the
architecture justified by this project's own requirements and measurements.

Use only Zig 0.17.1 throughout builds, CI and benchmarks. Optional benchmark
baselines must support that release and use the same compiler as the candidate.
Baseline builds, instrumentation and profiling are explicit comparison/diagnostic
choices. Keep one-off measurements and compiler-inspection output out of the source tree.

Keep ordinary Linux CI independent of manual Docker publication. The operator
checks successful full CI for the source code; a documentation-only CI result is
classification, not executable validation. Use the unchanged code revision's full
run or manual full CI for that SHA. Publication builds directly without repeating CI
or querying/waiting for runs. Retain smoke checks of built digests and platform
validation before tags. Docker cache scopes must match Zig release, architecture, CPU profile
and production mode.

The runtime is scratch with a direct exec-form daemon ENTRYPOINT and a default
config CMD. Keep actual ELF PIE/no-INTERP/no-NEEDED checks in the builder, and
native CLI, hosts/DNS, read-only forwarding and signal smoke checks. Do not add
a shell or distribution libraries without a demonstrated runtime requirement.

Honor the user's execution and publication constraints. Do not install tools,
change system settings, publish artifacts or operate external deployments without
task authorization. Repository instructions do not override an explicit user scope.
