---
description: Diagnose routing, pressure, timeout and relay failures with bounded aggregate data.
---

# Diagnostics workflow

Validate configuration and descriptor budget first:

```sh
zigveil --version
zigveil --check /etc/zigveil/config.json
systemctl status zigveil --no-pager
journalctl -u zigveil -n 100 --no-pager
journalctl -u zigveil -f
kill -USR1 "$PID"
kill -USR2 "$PID"
```

Check the latest text banner for the release, eight-digit source revision,
compiled CPU profile and optimization mode, UTC startup time, listener and
process limits. It also appears at warn and error. The `Buffers` value includes
PROXY v2 headroom before rounding. The SNI suffix `PROXY v2 on N` counts enabled
named routes only and is omitted at zero. Fallback framing appears separately.
Use `--check` for the exact reservation in bytes. Use SIGUSR1 for current
totals. JSON keeps level-filtered started events. With
none or rotated logs use `docker exec zigveil /usr/local/bin/zigveil --version`
to inspect the installed binary in the running container.

Read `Admission` alongside `Resources`. `Per-IP` limits apply across all
workers. With `rate only` there are no per-IP concurrency limits. `Rate`
appears only for a positive rate and includes the effective burst. The two
`Adaptive` percentages indicate pressure entry and recovery before rounding
to each worker's pool sizes. Look for `Adaptive refusals` in text or
`admission_paced` in JSON to confirm that pacing actually refused a connection.

Use an explicit PID for each process. Default info/text logs show lifecycle events,
active connections, new TCP accepts and cumulative traffic. `New N/30s` includes
rejections and connections gone by the next tick. Rates use the actual elapsed
window in milliseconds. Text stays quiet when accepts, active count and both
byte totals are unchanged. Each worker groups failures by severity once per
second. Any `last` context applies only to the last event. Connect/prefix timeouts and
admission/resource pressure warn. Hello and idle timeout observations stay diagnostic.
SIGUSR1 requests cumulative grouped totals, or complete JSON with log_format json,
even at log_level none. SIGUSR2 cycles info/debug/none/error/warn and confirms the
change; restart restores config verbosity. DEBUG shows one close per connection,
with ID, lifetime, configured route, final phase/reason and exact fatal connect/socket
metadata, without payloads or client IPs. Changing
verbosity does not reset counters or replay previously muted failures.
No packet logging or admin listener is available.

With multiple workers, INFO and raw stats are process aggregates. SIGUSR1
shows the Workers table in text or `worker_stats` in JSON. DEBUG records
contain worker identity, which scopes local
connection IDs. Each owner has its own failure batch. SIGUSR2 is announced only
after all owners acknowledge the absolute level. Live captures have nearby
sampling times; final totals after joins include all cleanup. Do not add errno
gauges or diagnostic maxima. Local pool exhaustion can happen below the total
capacity under reuseport imbalance. Hashing balances neither bytes nor free slots.
If an event loop fails, peers stop and the process exits with an error. The
controller checks 30-second heartbeats; log transport backpressure can also stall
control. Stop watchdogs remain the final external bound.

## Reading lifecycle details

Take two SIGUSR1 snapshots from the same process, allowing each to finish.
Text begins with `Zigveil Statistics`, UTC and monotonic uptime. Start with
Overview, then compare local peaks to the limits on each W row. `Avg` is the
lifetime mean in milliseconds including incomplete attempts. A dash means
no samples or an undefined percentage. Look at `Timeouts` for a breakdown.
One partial hello expiry forwarded to fallback counts once even though it also
appears in Routing. The same session can then hit another deadline. Check
`Other I/O errors` at the end of the report.
Filter JSON by `event`. The [snapshot reference](../../README.md#reading-a-sigusr1-snapshot)
defines the typed records and text fields. Match `pool_stats.worker` with the
ID inside `worker_stats`. Compare local peaks to local limits. Never add peaks.
High `hello` suggests slow or silent clients, `connecting` suggests delayed
backend establishment and `prefix` suggests initial write backpressure.
Compare `pressure_entries` and `pressure_exits` with `admission_paced`.
An owner can enter and leave pressure without rejecting a connection.

Use the change in `rejection_stats` over the change in `accepted` to estimate
the affected fraction when the denominator is positive. Compare that window
with known client failures and NAT concentration. Reconcile all causes to
`rejected` even if WARN was muted. Never attribute a pre-routing refusal to
a particular SNI.

For each `timing_stats.stage`, divide the change in `total_ms` by the change
in `samples` when positive. A high `incomplete` count changes interpretation.
Samples are added together when staging returns. Inspect live pool phases
for pending work. A zero-ms dial is possible. An absent DEBUG field means
the phase was never reached. Compare `route_stats.selected`, `active`,
`connect_failures`, `connect_timeouts` and `prefix_complete` across the
configured destinations. `@fallback` identifies the default destination.

## Failure diagnosis

Hostname backends resolve once during startup and `--check`, using the environment's
hosts/resolver files. Resolution errors prevent listening; a DNS change requires a
restart. The selected IPv4 (otherwise IPv6) still undergoes self-target checks.

| Counter | Investigate |
| --- | --- |
| `unknown_sni` / `missing_sni` | Client's visible name and configured route/fallback |
| `routed` / `fallback_routed` | All selected endpoints / fallback subset; selection precedes connect |
| `invalid_client_hello` | Framing/name/inspection failure or partial EOF, including successfully forwarded fallback input |
| `connect_failures` | Check fd limits for EMFILE/ENFILE (250 ms admission pause), otherwise target IP, routing/firewall and backend listener |
| `rejected` | Per-IP limits, local capacity or pacing, socket setup, epoll watch pressure or unsupported peer/PROXY metadata |
| `accept_errors` | Pending connection errors or fd/memory pressure; only resource pressure backs off |
| `timeouts` | Absolute hello/connect/prefix or established idle deadline |
| `io_errors` | Aggregate fatal socket outcomes; inspect side/operation and cause below |
| forwarded bytes | Successful original-stream sends including the hello; generated PROXY header is excluded |

Grouped warnings distinguish `ip_handshakes` (staging through prefix drain),
`ip_connections` (including half-closes), `ip_rate` (burst exhausted) and
`ip_table_full` (no reusable record in the selected bucket). A full bucket can
reflect churn across many addresses. Check NAT fan-in and the configured burst
before raising limits. `connection_capacity` and `handshake_capacity` remain
local pool shortages. `metadata_failed` in phase accept means missing peer data.

`admission_paced` signals worker-local pressure. Compare `worker_stats` with
that owner's C/H shares, including remainders. A staging shortage can occur
with low active totals. Investigate hello, connect and prefix retention.
Pacing persists until both pools recover below their low marks or reach them.
It does not pause the listener, charge an IP token or close existing sessions.

Partial hello expiry can select fallback and still increments timeouts; empty
expiry closes. Classifier counters are observations, not necessarily drops. Debug
proxy_metadata_failed identifies unsupported endpoint metadata. Actual PROXY
address-query errors retain client_socket_errors and their exact errno cause;
they do not log addresses or header contents. Known-SNI backend failure never
reroutes to fallback. For immediate disconnects, compare the selected route's
`proxy_protocol` or the fallback's `fallback_proxy_protocol` with the listener.
A PROXY listener must read the preamble before TLS/data. A completed prefix
alone cannot confirm that the backend understood it.

For `io_errors`, use the [README counter tables](../../README.md#clienthello-and-security-limits).
`client_*` / `backend_*` name the actual socket: a forward send is a backend write,
not a client write. `*_socket_errors` is a failed SO_ERROR probe, its pending errno,
or a failed client peer/local endpoint query for PROXY v2; it is not proof that
recv/send failed. Each event increments one operation and one cause, so
sum each dimension separately against `io_errors`.

Use the text Disconnects and I/O errors tables or JSON `socket_summary`. The sum of
`resets_and_pipes` and `remaining` equals `io_errors`. Read both disconnect
rows to locate ECONNRESET and EPIPE. Text omits the pair when all four
values are zero. JSON always includes `client_disconnects` and
`backend_disconnects` on SIGUSR1. The text report lists nonzero
`not_connected`, `connection_aborts`, `socket_timeouts`, `network_errors`,
`other_io_errors` and `zero_writes`. The client and backend operation rows
still cover every fatal I/O event. Compare deltas from the same process
with workload outcomes before attributing disconnects to an endpoint.

`last_other_io_errno` records only the most recent unclassified numeric errno and
must not be summed. `socket_timeouts` (ETIMEDOUT) differ from proxy deadlines.
Explicit tcp_keepalive and tcp_user_timeout_ms apply to both socket sides; inspect
their values when diagnosing a silent-peer/kernel timeout. An errno alone cannot
identify which kernel mechanism fired. Probes/ACKs never refresh idle_timeout_ms
or traffic totals. A client setup failure reports socket_setup with its errno and
counts rejected before pool admission; outgoing setup failure counts connect_failures.
Clean FIN and retry outcomes remain uncounted; ECONNRESET/EPIPE stay fatal observed
socket outcomes. They appear in explicit totals/debug closes without routine INFO
fields or warnings. Other live failures are grouped at most once per severity per second,
independent of stats_interval_ms. Use a controlled reproduction and workload evidence to decide
whether these outcomes are expected; the snapshot cannot reconstruct old runs.

`FatalListenerError` exits the process instead of repeatedly resuming an invalid
or policy-denied listener. Check stderr and listener ownership/OS policy.
For `epoll_pressure`, check the per-user epoll watch limit on ENOSPC and memory
pressure on ENOMEM. Listener retries have phase accept and no socket side.

Check `/proc/$PID/fd`, `/proc/$PID/status` and OS TCP memory alongside counters.
Reserved buffer bytes, RSS and kernel socket memory measure different resources.
Each serving owner may retain four idle fds for its shared relay pipes after
bulk traffic, up to four times workers for the process. After pipe initialization
they must stay constant across connection churn; no connection may
retain bytes in them after its callback. Instrumented SIGUSR1 snapshots distinguish
splice traffic, ring spills, activation/fallback and the shared pipe capacity.
pipe_deactivations counts each direction returning to buffered mode; it does not
mean the shared pair was closed. Eligibility and short-read counts are independent
for client-to-backend and backend-to-client traffic.
Read/write dimensions cover both buffered socket operations and splice. Reclaim
failures count on that direction's source and disable the shared pipes; allocation
failure uses the buffered fallback and is visible in optional dataplane counters.
Capacity sums across SO_REUSEPORT processes. A staging shortage may occur while
established relays still have connection capacity; inspect slow hello/connect/prefix
progress rather than increasing every pool blindly.

For forwarding bugs, run the Linux integration suite, reproduce both FIN orders,
and compare byte streams at the controlled origin. For CPU or throughput concerns,
use bench/collect.py plus a controlled harness and optional perf. High generator or
origin CPU can make a proxy appear saturated when it is not. Keep payload contents
out of normal diagnostics.
The paired laboratory stores CPU bounds around each SIGUSR1 byte snapshot. Inspect
cpu_forwarded_window and measurement.proxy_counter_snapshots before comparing CPU/Gbit;
more than 1% boundary uncertainty makes that metric null without discarding valid
throughput or the raw CPU interval.
