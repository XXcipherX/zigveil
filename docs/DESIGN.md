# Architecture and decisions

## Workload and cost model

Zigveil forwards long-lived opaque TCP streams. Routing happens once; bulk copying,
kernel TCP work, syscall cost and queue scheduling dominate sustained traffic.
The proxy preserves the complete TCP byte sequence and holds no TLS secrets.

The implementation uses Zig 0.17.1 standard library types, pure parsers and direct
Linux syscalls. `std.process.Init.Minimal` passes arguments without initializing
`std.Io.Threaded` automatically. `std.Io.net.IpAddress.parseLiteral` supplies numeric
address parsing. Hostname backends use an explicitly scoped startup resolver that
is destroyed before the raw-syscall serving loop. Version-specific signatures were checked
against the 0.17.1 standard library.
See the [Zig 0.17.1 release announcement](https://ziglang.org/news/0.17.1-released/).

## Decision: level-triggered epoll

Readiness and completion are both viable for this workload. io_uring can batch
submissions, offers completion ownership and can later support registered buffers
or zero-copy sends. It also requires SQ/CQ sizing, buffer lifetime until completion,
cancellation discipline and completion/notification handling. Those mechanisms are
valuable when measured syscall or kernel-copy cost justifies them.

The serving loop uses epoll with nonblocking sockets. A handler can send a queued
chunk, receive the next chunk and send again without another notification round.
This is especially useful when one stream spans many buffers. It does not prove
epoll inherently faster than a pipelined io_uring implementation; strict serialized
completion relays are only one possible io_uring design.

Level triggering permits a bounded fairness quantum without an additional ready
queue. Edge triggering would require either unlimited draining or explicit retained
ready work when the quantum expires. Changing interest only when the mask changes
keeps steady bulk forwarding inexpensive. Source reads are disabled at full queues;
OUT is enabled for connect or queued output. With neither read nor write interest,
EPOLLET alone keeps the implicit ERR/HUP watch without repeating a persistent HUP.
A reset can therefore release the slot even when idle expiry is disabled. A clean
HUP leaves queued bytes and EOF handling to the pump. MOD restores level triggering
when work resumes, including readiness that arrived during the pause.
See [epoll_ctl(2)](https://man7.org/linux/man-pages/man2/epoll_ctl.2.html).

## Decision: one process, independent serving owners

Default `workers=1` runs the original owner in main. A comptime single-owner loop
omits worker command/heartbeat operations, and a noinline entry keeps the runtime
frame outside this stack path. Explicit `workers=2..16` creates native Linux
threads, each with its own Server, epoll, listener, pools, indexed timers, Logger
and Io. Connection.pump and its TCP state machine are unchanged.

The controller installs one signal scope before spawn. Worker config views borrow
the same immutable routes and resolved endpoints; they never deinit the original
parsed JSON. Connection/staging capacities divide the process totals exactly,
with remainders assigned by worker index. No zero-capacity owner is admitted.
There is no elastic pool transfer: local exhaustion can reject a new flow while
another owner has free slots. Linux reuseport hashes new connections; it does
not balance bytes or application capacity and never migrates accepted sessions.
Multiple workers enable reuseport automatically; with one owner the explicit
reuse_port flag retains its behavior. External processes still have independent
process limits and require coordinated route tables.

`runtime.zig` initializes every Server and thread before releasing a serving gate.
Partial init/spawn failure wakes STOP and joins the started prefix before restoring
signals or freeing controller fds. A failing worker closes its listener and
publishes failure before teardown can block on logging. Only the subsequent
finished state publishes the final counters with release ordering. A failed loop stops
its peers. Joining also checks for failures concurrent with a stop signal.
A failed worker makes an otherwise orderly shutdown return an error. Thirty-second heartbeat/cleanup bounds terminate a wedged process
instead of freeing memory still owned by a thread; ordinary shutdown has no drain
delay. Panic remains a process failure.

Each owner has a separate eventfd. Command bits coalesce START/STOP/SNAPSHOT/LEVEL,
with STOP taking priority. Requested snapshots publish a generation with release;
the controller acquires every owner and copies all values before a second request.
Final snapshots have separate storage so unexpected exit cannot race a reader.
No atomic byte accounting or payload handoff is added. Multi-owner loops check
commands per epoll batch and publish at most one heartbeat per second.

Live totals cover nearby sampling times. Periodic INFO is emitted once by the
controller. It schedules no periodic worker snapshots while INFO is muted.
A level acknowledgement starts a new interval when visible. SIGUSR1 still
requests a snapshot and identifies each worker. SIGUSR2 publishes one absolute
level and waits for snapshot acknowledgements before announcing it. Worker-local
failure batches retain their bounded rate. Complete log writes use a cold futex
mutex; no I/O/counter/command locks are held while joining. The uncommon errno
gauge is published atomically only on fatal uncommon errors, never summed.
stderr backpressure remains a transport limitation, including for the controller.

Auto mode is deliberately absent. Affinity count does not describe cgroup CPU
bandwidth, sibling competition, available memory or a network bottleneck.
Choosing explicit N at startup keeps the default behavior predictable.

## Ownership map

| Module | Owns or computes |
| --- | --- |
| `main.zig` | CLI, bounded config input, startup arena and daemon lifetime |
| `startup.zig` | Release and build identity, process banner and JSON startup events |
| `config.zig` | Immutable validated routes and numeric endpoints |
| `backend.zig` | IP/hostname endpoint syntax and startup-only name resolution |
| `startup_dns.zig` | Hosts/localhost lookup and bounded DNS search/query construction |
| `name.zig` | Owned canonical hostname and ASCII syntax rules |
| `client_hello.zig` | Pure bytes-to-verdict parser and bounded wire cursor |
| `proxy_protocol.zig` | Bounded outbound PROXY v2 encoding of accepted socket endpoints |
| `connection.zig` | Actual phase transitions, staged prefix, rings, EOF/FIN and deadlines |
| `buffer.zig` | Fixed ring indices and readable/writable spans |
| `pool.zig` | Single-owner freelist, token generations and stale-event checks |
| `per_ip.zig` | Optional process-wide admission table and token accounting |
| `admission.zig` | Worker-local occupancy, peaks and optional pacing |
| `observability.zig` | Lifecycle timings, rejection causes, indexed route rows and explicit snapshots |
| `report.zig` | Bounded text rendering of the process-wide SIGUSR1 report |
| `linux_io.zig` | Socket/clock/address syscall boundary and diagnostics |
| `relay_pipe.zig` | Owner-local pipe handles and callback-local borrowed debt |
| `runtime.zig` | Multi-owner startup gate, signal coordination, snapshots, stop/join |
| `signals.zig` | Process signal mask, signalfd and process-wide SIGPIPE disposition |
| `worker_control.zig` | Cold eventfd commands, snapshot publication and complete log writer |
| `io_result.zig` | Value result carrying an exact Linux errno; socket side and operation types |
| `counters.zig` | Single-owner counters, error dimensions and bounded stats formatting |
| `metrics.zig` | Compile-time optional dataplane diagnostics, zero storage when disabled |
| `log.zig` | Single-owner verbosity, interval baselines and bounded output |
| `timers.zig` | Fixed-capacity indexed deadline heap, updates and cancellation |
| `server.zig` | Admission, epoll registrations, slabs, deadlines, signals and teardown |
| `connection_test.zig` | Artificial socket operations for the same production engine |

The generic parameter in `Connection.drive` substitutes a small synchronous socket
interface for testing. It does not abstract epoll or introduce a second production
event backend. Fake operations cannot change the production phase logic.

## Connection lifecycle

```text
accept + staging slot
  → hello (absolute deadline)
  → canonical exact route or default pre-routing fallback
  → connecting (absolute deadline, SO_ERROR on readiness)
  → relaying with pending optional PROXY v2 header + original prefix (absolute deadline)
  → relaying with two bounded rings (optional sliding idle deadline)
  → close fds, return staging if retained, release connection slot
```

Admission reserves a connection slot and one staging slot. Both are startup-sized
freelists; lack of either rejects the accepted socket. No allocation occurs between
admission and release. Each batch attempts at most 64 accept4 calls, including
interrupted calls and failed pending connections. The Linux
[accept error contract](https://man7.org/linux/man-pages/man2/accept.2.html) determines
the response:

| Result | Response |
| --- | --- |
| EAGAIN/EWOULDBLOCK | End the batch without an error count |
| EINTR | Retry within the batch budget without an error count |
| ECONNABORTED, ECONNRESET, ETIMEDOUT; pending ENETDOWN, EPROTO, ENOPROTOOPT, EHOSTDOWN, ENONET, EHOSTUNREACH, EOPNOTSUPP, ENETUNREACH | Count and continue the bounded batch |
| EMFILE, ENFILE, ENOBUFS, ENOMEM, ENOSR | Count, remove listener interest, resume after 250 ms |
| Other errors, including EBADF, ENOTSOCK, EINVAL and policy denial | Count and propagate a fatal listener error; do not retry forever |

EOPNOTSUPP follows the pending-network rule because the privately owned listener
is always TCP/SOCK_STREAM. Permission failures can precede connection dequeue and
are not retried on a permanently readable listener.

If accept4 takes the last available fd, creating the backend socket can fail
with EMFILE or ENFILE. Releasing the client immediately frees one fd for another
accept. To avoid repeating this cycle, reconcile both timer and event-driven
dials through ordinary teardown, then pause that owner's listener for 250 ms
on these two errors. Keep the original connect failure and errno. The accept
succeeded, so neither `accept_errors` nor `rejected` increases.

During service, ENOSPC or ENOMEM on EPOLL_CTL_ADD for either socket closes
only that slot through ordinary teardown, including any earlier registration.
Count one rejection and one close, preserve the side and errno in the
epoll_pressure warning and pause admission for 250 ms. End the current accept
batch immediately. If re-adding the listener encounters the same pressure,
schedule another pause without charging a connection. Initial setup, failed
interest modifications and other registration errors still propagate.

Config validation rejects exact listener/backend equality and same-port loopback
destinations behind wildcard listeners (IPv4 127/8, IPv6 ::1), for routes and
fallback alike. Mapped IPv4 backends are checked as IPv4, including unicast checks.
V6ONLY keeps IPv4/mapped backends independent of an IPv6 listener on the same port.
Reject mapped and multicast IPv6 listeners before bind. Neither listener nor
backend sockets specify an interface or scope ID, so reject IPv6 link-local
addresses (`fe80::/10`) at validation, including a selected backend address.
The IPv6 wildcard remains valid for listening. These checks also apply to `--check`.
Different ports and remote addresses remain allowed. No interface, routing or NAT
discovery is performed, so this does not prove the absence of every routing loop.

Backends and fallback accept numeric endpoints or an ASCII hostname plus an
explicit nonzero decimal port. The listener and all destinations use the same
digits-only port check before numeric parsing. URLs are rejected. A final
hostname dot is allowed.
All config objects share a field parser over Zig's complete JSON scanner.
Enforce unsigned integer notation, named enum strings and string tokens for
text fields. Resolve escaped keys before duplicate and unknown-field checks.
All resource limits, route names and endpoint syntax are validated before DNS I/O.
The listener remains numeric. `Config.parseWithResolver` substitutes only startup
lookup for unit tests; the production route/relay types still contain numeric
`IpAddress` values.

The startup lookup uses Zig 0.17.1 networking/DNS types with project-owned
search-name bounds. It reads `/etc/hosts` first, handles localhost, then takes one
Linux resolver configuration snapshot for all search candidates and queries.
The hosts reader scans one field at a time across buffer refills. It retains
one address and up to HostName.max_len bytes of token data. Long aliases are
skipped individually. Comments end at LF and the final record may end at EOF.
Invalid or overlong composed names are skipped before copying/query encoding;
valid search/ndots behavior and the final bare-name lookup are preserved.
Reject zero DNS attempts before transport setup or retry-time division; this is a
normal startup error, including `--check`. Hosts/localhost resolution bypasses it.
Each queried name has a boot-clock deadline from the resolver timeout setting.
Send the outstanding A and AAAA queries to all compatible nameservers. Advance
by the completed datagram count on short sends. On an individual send error
skip that datagram and continue the batch within the same retry deadline.
Only the outer attempt loop sends requests, at most once per question and
configured server per round. Check the echoed question and walk all declared
records before committing an address. Accept question-only NODATA (RFC 2308
section 2.2). Truncation, invalid framing and SERVFAIL leave the question open to other
answers in that round. Retry only outstanding questions in the next round.
Clamp each retry deadline to that overall deadline and check the clock before
and after each receive batch. Reject batches returned at or beyond the absolute
lookup deadline. A retry boundary alone does not invalidate a reply because ready datagrams can complete an I/O operation even after its
timeout expires. Process timely messages before handling non-cancellation errors
because a later receive can fail after earlier datagrams succeeded.
Discarded packets, duplicate answers and immediate receive errors
must not keep a retry alive indefinitely. Exhaustion returns `NameServerFailure`.
A temporary map borrows hostnames from the parsed config and shares one lookup
per case-insensitive name across routes and fallback, including `--check`.
Preserve a trailing dot in the key. Apply the requested port and validate each
target separately. Release the map before returning the configuration. Lookup
errors prevent startup. The first IPv4 answer is selected, otherwise the first IPv6;
mapped IPv4 counts as IPv4. The selected address is checked for unicast and self
targets before it can enter a route. There is no reachability probe, rotation,
connect failover or TTL refresh. A restart applies DNS changes.

The startup thread streams hosts and DNS results into two optional addresses,
retaining only the first of each family. Storage stays constant with answer count.
Linux timed datagram operations use poll directly. This avoids a result queue and
a scheduling race when a completed future still occupies a limited worker pool.
Numeric-only startup skips I/O initialization. The lazy `std.Io.Threaded` instance
is destroyed before bind. All owners share the resolved immutable endpoints.

Each connection owns two ring slices throughout its life. The prefix slice is sent
directly before any later client bytes. It is not copied into a relay ring. The
whole accumulated range is forwarded, including bytes coalesced after ClientHello.
Reverse forwarding can proceed while the prefix is being flushed. Stage ownership
ends only after that range drains or both fds close.

### Per-IP accounting

The design combines the current-connection and rate distinction in
[HAProxy stick tables](https://www.haproxy.com/blog/introduction-to-haproxy-stick-tables),
the bounded binary-address zone in [NGINX Stream](https://nginx.org/en/docs/stream/ngx_stream_limit_conn_module.html)
and the process scope of [Envoy listener token buckets](https://www.envoyproxy.io/docs/envoy/latest/configuration/listeners/listener_filters/local_rate_limit_filter).
[OpenSSH](https://man.openbsd.org/sshd_config#PerSourceMaxStartups) separately
limits pre-authentication work. Here that scarce resource is a staging slot.
[mtproto.zig](https://github.com/sleep3r/mtproto.zig/blob/main/src/proxy/subnet_rate_limit.zig)
also bounds probes. Zigveil uses full addresses and preserves outstanding debt
on collisions. Subnet grouping would pool unrelated users behind even more
addresses. [Shared egress](https://github.com/sleep3r/mtproto.zig/blob/main/README.md)
already makes exact-IP limits deployment-specific.

`main` allocates one table before binding and frees it after all Server cleanup
and joins, including partial startup. Only enabled protection requests an address
from [accept4](https://man7.org/linux/man-pages/man2/accept.2.html). Validate
the returned length and family, reject missing metadata, and convert the peer to
16 network-order bytes with IPv4 mapped into IPv6. Ignore port and flow metadata.
PROXY v2 queries remain separate. The default pays no table allocation, hash,
entropy syscall, address copy from the kernel or locking.

SipHash-2-4 with a fresh 128-bit getrandom key selects one bucket. Check the
full key for equality. For process capacity C there are `ceil(C/8)` buckets,
with a minimum of 128 when rate history is enabled. Each holds 32 entries.
The table costs `bucket_count × @sizeOf(Bucket)` bytes plus a fixed handle
and one u32 index per slot. `--check` prints the array size. Four positions per
capacity slot on average leave room for hash imbalance. The minimum gives
small servers 4096 places for recent peers. High address churn can still fill
a bucket before the global capacity is reached.

One process-private futex mutex per bucket serializes check and charge across
workers. One owner skips locking. Search at most 32 entries, remembering an
idle, fully refilled candidate while checking for later exact matches.
Refuse on exhaustion. Evicting a live counter would lose its release target,
and discarding unexpired debt would reopen a burst. There is no sweep, queue,
timer, lock nesting, I/O or logging inside the critical section. Hot shared
addresses can contend on their bucket. Release is O(1) by index. Only enabled
concurrency dimensions pin entries. A rate-only decision never needs a release.

Represent token debt in billionths. Each admission adds 1,000,000,000 units.
Each elapsed nanosecond retires `rate_per_second` units down to zero. At
1,000,000/s a single token refills in one microsecond even with a burst of one.
Use one monotonic sample for this calculation and millisecond pacing and
deadlines. Clamp time to the bucket's previous maximum because workers can
reach the lock out of timestamp order. Saturating multiplication handles long
idle gaps. The burst bound keeps debt at or below 10^15 units in a u64 and
limits refill time to 60 seconds. Refusals spend nothing.
Socket setup failure rolls back both concurrency claims. Once admitted,
`slot.staging` determines whether drop still owes both releases. A drained
prefix releases only staging in reconcile. Fatal setup, stale events, deadline
fallback, epoll pressure and shutdown use the same ownership boundaries.
No relay pump reads admission state.

### Adaptive admission

Like [Envoy's overload manager](https://www.envoyproxy.io/docs/envoy/latest/intro/arch_overview/operations/overload_manager),
the admission decision considers the resource closest to exhaustion. Each
Server can spend only its own slots. Process totals could conceal an exhausted
worker, and an aggregate decision could throttle owners with spare capacity.
RSS depends on touched pages and kernel buffers. CPU and throughput cannot
distinguish productive forwarding from a shortage of staging slots. Use
actual local reservations, which also capture silent clients, slow connects
and stalled prefixes. Changes are synchronous with slot and stage ownership.

`adaptive_admission` defaults to false. Each Server keeps a local stage count
and reads its existing active count. The optional gate uses those same gauges
and marks computed after partitioning. For each local capacity `n` use
`high = max(1, floor(7n/8))` and `low = min(high - 1, floor(3n/4))`.
Acquiring both slots and reaching either high mark enters pressure. This
leaves about one eighth of each pool for further work and another eighth
between modes to avoid repeated switches. A one-place pool can only trigger
when full. Release staging on prefix drain or drop. After each release, both
counts at or below their low marks clear pressure and cancel pacing immediately.

In pressure mode each successful reservation sets the earliest next admission
to `now + ceil(1000 / max(1, H - high(H)))` milliseconds, where H is the local
staging capacity. The policy spreads a burst across roughly a second of
staging headroom, with a minimum interval of one millisecond. These are policy
choices, independent of client deadlines. One admission after a quiet interval
keeps progress possible even when long-lived relays hold occupancy high.
No credit accumulates. This limits the speed of new reservations, with no
guarantee that a sustained workload cannot fill the last slots.

Check hard capacity, then pacing, then the shared per-IP policy. Skip both
the table and socket setup for a paced refusal. Only successful slot allocation
advances the pacing deadline. Failed setup retains its existing per-IP token
cost. Reject excess accepts within the original 64-attempt budget. Keep
listener backoff for actual kernel pressure separate. Each decision costs
O(1) local work using the existing monotonic timestamp. No background sampling,
new timer, counters on relay I/O, cross-worker signal or queue is needed.
Established connections keep their original FIN, timeout and routing behavior.

[mtproto.zig pauses accepts near 90%](https://github.com/sleep3r/mtproto.zig/blob/1d83e14cda50ff1595c134fde1bc4d93df6fc771/src/proxy/proxy.zig#L3006-L3030)
and [resumes near 80%](https://github.com/sleep3r/mtproto.zig/blob/1d83e14cda50ff1595c134fde1bc4d93df6fc771/src/proxy/proxy.zig#L2930-L2936)
of global connection capacity. Zigveil has two independent local bottlenecks.
A full pause could strand unused slots behind long-lived tunnels with idle
expiry disabled. Pacing keeps that capacity reachable without scanning slots
or reclaiming already admitted clients.

### Default backend selection

Previously only `ok` with unknown/missing SNI could select fallback; invalid input,
EOF and hello expiry closed. Now classification failure can select the same
default endpoint before any backend exists. Known SNI remains an exact route.
Malformed/non-TLS input, wire/record caps and partial clean EOF select fallback
if configured; otherwise retain invalid-hello close. Empty clean EOF closes
normally without a backend or invalid event. Partial input at the absolute hello
deadline selects fallback after checking pending client SO_ERROR; empty expiry
still closes. Fatal transport errors and capacity exhaustion close without fallback.

Endpoint selection is shared by these paths and creates exactly one backend.
Immediate/asynchronous connect failure, a fallback failure and later relay errors
never retry another destination. Partial EOF records the forward read half as EOF;
the backend receives FIN only after header/prefix debt. Partial timeout keeps that
read half open. It enters fresh finite connect/prefix phases; a slow default backend
cannot retain staging indefinitely. Timer-driven selection must reconcile the new
backend fd, event roles, staging ownership and deadline just like event-driven
selection. Idle timer postponement remains lazy and the established pump unchanged.

`routed` retains all selected endpoints and `fallback_routed` is its subset.
Unknown/missing/invalid observations survive successful forwarding; partial hello
timeout increments `timeouts`, not `invalid_client_hello`. These classification
counters describe input, not the number of dropped connections.

### Optional PROXY v2 preamble

Startup validates `routes[].proxy_protocol` and `fallback_proxy_protocol`
as integers 0 or 2 before DNS. Both default to 0. Each compiled route carries
one flag. The count of opted-in routes determines staging size together with
the fallback setting. Worker views retain both when partitioning capacity.
No extra route lookup or address comparison is needed. Two names resolving
to the same backend can select different framing.

Only the selected entry determines whether to call getpeername and getsockname
on the accepted client fd. The destination is its actual local endpoint.
Raw connections skip both queries and header construction.
`proxy_protocol.zig` writes the standard v2 PROXY/TCP header without TLVs: 28 bytes
for IPv4 and 52 for IPv6, network-order addresses/ports and address length 12/36.
Mapped pairs normalize to IPv4; two raw IPv6 endpoints retain IPv6 when only one
is mapped. Mixed native/unsupported families reject without fabricated metadata
or errno. Query errors retain their exact client/socket-error cause. No backend fd
is created until preparation succeeds. No inbound PROXY header is interpreted.

The first read precedes route selection. If any destination enables PROXY v2,
each staging slot reserves its first 52 bytes once. Inspection reads up to
65536 client bytes directly after that space. The selected destination can
prepend a stack-encoded header immediately before the received bytes.
The send slice starts at offset 24 for IPv4, 0 for IPv6 or 52 for a raw stream.
The client bytes stay in place and `stage_sent` counts from the slice start.
The `proxy_header_remaining` counter excludes generated bytes from payload totals.
Send budgets, activity and diagnostic send bytes include the header. Partial
writes, EAGAIN and asynchronous connect use the same prefix and FIN handling as
raw connections. Reverse traffic stays independent. Once staging drains, the
buffered or splice relay runs without header processing. `Connection.init` resets
all offsets and header state when a pooled slot is reused.

The [PROXY v2 specification](https://www.haproxy.org/download/3.2/doc/proxy-protocol.txt)
defines this preamble. A backend must consume it before its TLS/data parser and
trust only authorized senders. Both modes preserve every original byte. The daemon
produces no protocol responses and does not terminate TLS.

## Parser bounds and record fragmentation

The record cursor skips five-byte TLS headers while reading logical handshake
fields. It can read a length or name across a record boundary without assembling a
second copy. A framing pass proves the declared handshake is available; only then
does a bounded body reader validate nested vector lengths. Incomplete deliveries
usually walk record headers instead of reparsing the full extension list.

The result is `need_more`, `invalid`, or `ok(?Name)`. Name is an owned 253-byte value;
no staging slice survives routing. Record/body arithmetic widens attacker lengths
to `usize`, subtracts only after bounds checks, and never forms an unchecked slice.
Unsupported extensions are skipped, not decoded. Duplicate SNI and malformed tails
are refused rather than ignored after an early match. This is framing and route
validation; duplicate unrelated TLS extensions and full version/cipher semantics
remain the backend's responsibility.

[RFC 8446](https://www.rfc-editor.org/rfc/rfc8446.html) allows handshake messages to
span records and limits plaintext record payload to 16384 bytes. A 64 KiB total wire
cap, including headers, and 64-record cap bound staging and CPU work. The theoretical
TLS ClientHello can exceed that cap. It is a documented SNI inspection bound, not a
claim that modern clients can never exceed it.

The [ECDHE-MLKEM specification](https://datatracker.ietf.org/doc/html/draft-ietf-tls-ecdhe-mlkem-04)
defines a 1216-byte X25519MLKEM768 client share. Other shares and extensions add to
that; no 4 KiB assumption is made. Tests include multi-record 24 KiB and maximum
64 KiB wire prefixes. Actual client compatibility still requires captures and
versioned evidence; a bounded synthetic fixture does not establish every client's
behavior. Names follow [RFC 6066](https://www.rfc-editor.org/rfc/rfc6066.html) with a
deliberately strict ASCII DNS admission policy.

## Backpressure, fairness and half-close

Each direction has independent ring, read EOF and propagated write FIN. Short
sends advance ring head or prefix offset. Short reads append only to free space.
No compaction, packet allocation or unbounded read-ahead exists. A blocked write
may fill the remaining ring, then suppresses source readability. The opposite
direction remains independently schedulable.

One pump attempts at most 128 socket transfer calls and sends at most 256 KiB per turn.
EAGAIN records a local stop condition so a pump does not repeatedly retry a blocked
operation within that turn. The level-triggered interest set resumes unfinished
work. HUP/RDHUP is a hint: actual zero-byte recv establishes EOF. Data already in
the queue must drain before [SHUT_WR](https://man7.org/linux/man-pages/man2/shutdown.2.html).
Only both completed halves or a fatal event end the connection.

## Shared splice relay

SO_OOBINLINE keeps the urgent byte in the stream in both relay modes. Linux
[TCP splice](https://codebrowser.dev/linux/linux/net/ipv4/tcp.c.html#1642)
stops at the urgent mark even with this option. Watch EPOLLPRI while a source
can read and is splice-eligible. That event returns just its direction to recv
until another bulk read qualifies it. A mark and FIN can arrive before an event
is dispatched, so a zero splice read requires confirmation by recv within the
call budget. Spill older pipe bytes first if needed. No urgent flag is forwarded.

An opaque buffered read of at least 16 KiB makes that direction eligible for splice;
prefix size and accumulated tiny messages do not. Activation waits for the prefix
and that direction's ring debt to drain. Splice can resume in the same callback
after draining a previous ring spill. Reads respect the remaining byte quantum
while the destination is writable, avoiding fairness-induced pipe debt.
Each serving owner lazily acquires two bounded
NONBLOCK/CLOEXEC pipes, resized to the configured ring capacity. Failure closes
partial allocations and leaves buffered forwarding available.

Each pump keeps a temporary optional borrow locally. The two directions in a
slot retain no pipe handle, pending count or pause flag across calls. Only ring
and prefix debt affect epoll interest after return. Socket-to-pipe and pipe-to-socket operations
share the usual call/byte budgets. A blocked write, partial drain, budget yield
or fatal socket error reclaims every pending pipe byte before another connection
can borrow it. Live debt goes into that direction's empty ring; fatal debt is
discarded. This bounded spill can require additional pipe reads at callback exit.
An unexpected reclamation failure disables that owner's pipe path and closes
the affected connection. Ring data always precedes subsequent source data and FIN.

Eligibility and consecutive short-read counts belong to Direction. After 32
consecutive splice reads below 1 KiB, that direction returns to buffered forwarding
once its own debt is empty; a later large opaque read can requalify it. Opposite
bulk reads cannot reset its counter, activate it or disable its bulk mode. This
avoids forcing short-message traffic through splice solely because the other
direction is bulk, and removes the other ring's emptiness from deactivation.
The thresholds and per-direction work budgets stay unchanged. Two adaptive fields
fit the existing Direction padding on supported CI targets; the corresponding
connection-wide fields are removed. One mode check runs at each pump entry,
replacing the connection-wide check. No new allocation, pipe, queue or syscall is
added by selection itself; actual CPU/throughput effects depend on traffic.
Each owner's Io holds a ready pair, an earliest retry time or a permanent
disablement flag. After descriptor or memory pressure or an interrupted
allocation, retry on the next eligible read at least one second later. EPERM
from F_SETPIPE_SZ can signal a [temporary page quota or a size policy](https://man7.org/linux/man-pages/man2/F_GETPIPE_SZ.2const.html),
so retry that case after 30 seconds. Unsupported operations, a rounded capacity
and failed reclamation disable splice for that owner. No timer, additional clock
read or per-connection failure flag is needed. During backoff both directions
use their rings and retain eligibility. Only actual failed allocation attempts
increment `pipe_fallbacks`. The shared pipes remain
owned by Io and close once at server teardown. Ignore SIGPIPE at executable
entry so both splice and stderr pipe failures return EPIPE in every build.
Socket errors retain typed accounting. Failed log writes stop at the sink.

On a previously connected TCP socket Linux
[inet_shutdown](https://github.com/torvalds/linux/blob/master/net/ipv4/af_inet.c)
sets the shutdown bits even when TCP_CLOSE causes ENOTCONN. After EOF and all
prefix/ring debt drains, ENOTCONN completes that write half only if SO_ERROR is
clear. A pending reset or a failed SO_ERROR probe is fatal. Other shutdown errors,
including EPIPE/ECONNRESET, remain fatal; EINTR is retried. Reverse buffered data
still drains independently. Completion means no more writes, not peer delivery acknowledgement.

Epoll data encodes a 47-bit generation, 16-bit slot and one-bit fd role. Every cached
event validates occupancy and generation before touching the connection. Close
removes registrations before releasing the slot; Linux close is never retried on
EINTR. At generation exhaustion a slot is retired instead of wrapping.

## Memory, socket policy and deadlines

Two 64 KiB rings cost 128 KiB per capacity slot. The separate default staging slab
costs 64 × 64 KiB = 4 MiB, not 64 KiB for every established stream. PROXY v2 adds
`52 × max_handshakes` bytes only when enabled (3328 bytes at default capacity).
All sizes are startup reservations. Virtual capacity, touched RSS and kernel
socket memory are different measurements. Buffer capacity above 1 GiB is rejected.
Startup checks `RLIMIT_NOFILE >= 2 × max_connections + 12`. Splice-disabled builds need `+ 8`.
Shared pipe capacity is two ring sizes per owner, with four owner-local fds
regardless of stream count. For N>1 check `2*C+8*N+8` fds, or `2*C+4*N+8` without
splice. Pool/connection/config metadata and native thread stacks are extra.

Startup uses NONBLOCK/CLOEXEC sockets, accept4 and a backlog of 1024. SO_REUSEADDR
permits restarting a listener; SO_REUSEPORT groups internal worker listeners and
can also support explicitly coordinated external processes.
IPv6 listeners are V6ONLY so the family is predictable. TCP_NODELAY avoids buffering
small forwarding writes; large streams are not expected to benefit from it alone.
Keepalive and TCP_USER_TIMEOUT are explicit opt-ins; see [Optional TCP liveness](#optional-tcp-liveness).
Omitted options preserve OS defaults; socket buffer sizes are not forced.
MSG_NOSIGNAL confines broken-pipe failure to the connection.

Hello and connect timestamps are absolute. Prefix flushing uses a fresh absolute
connect-timeout interval after connect completion, so a slow peer cannot pin all
staging indefinitely when idle expiry is disabled. Relay activity updates only on
successful byte I/O. A startup-reserved indexed min-heap holds at most one deadline
per connection slot. Insertion, cancellation and phase changes cost O(log active
timers); reading the next deadline is O(1). No periodic capacity scan remains.
On successful relay I/O only the activity timestamp changes. When the earlier
heap deadline comes due, the actual idle deadline is rechecked and postponed if
needed. This keeps ordinary packet forwarding free of heap updates. Phase changes
update immediately so a shorter connect/prefix deadline cannot hide behind an old
hello deadline. Teardown cancels before slot reuse; disabled idle removes the timer.
Read monotonic time for each admission and live event, and before a timer can
start fallback. A dispatch reuses its sample across both pumps. An interrupted
wait proceeds through timer processing and the next wait uses a fresh clock.
At most 256 due entries are processed per event batch, balancing expiration work
against socket/signal handling. These are algorithmic costs, not measured speedups.
Timer nodes and indices add 20 bytes per capacity slot on the supported 64-bit targets.

With workers=1, SIGINT/TERM/USR1/USR2 are blocked and consumed through signalfd
in the owning loop. Multi-owner signal flow is described above.
The first SIGINT/SIGTERM sets a boolean stop request, removes the
listener registration and closes the listener once before logging the stop.
The loop then leaves event dispatch immediately, without processing further socket
events or timers. The existing drop path marks live slots as stopping, cancels
their timers, removes both socket registrations, closes both fds and returns their
staging/connection reservations. Each close decrements active and increments closed
once; shutdown does not fabricate I/O errors or forwarded bytes. Unsent prefix/ring
bytes may be discarded. Repeat stop signals leave the stop request unchanged.
Pumps have already returned every shared-pipe borrow before signalfd is handled.
Server.deinit therefore owns pipe/epoll closure, pool/timer storage and both buffer
slabs. The signal owner closes signalfd after serving and all worker joins.
Daemon paths keep control signals blocked until process exit so a late signal
cannot trigger its default action. Reusable scopes restore their original mask. Server finds no live slots after
a normal run exit. SIGUSR1 requests totals, while SIGUSR2 cycles runtime verbosity.
Diagnostics use fixed-buffer stderr writes and need a functioning sink.
Enabled pending failure batches and final totals are logged after connection
cleanup. No connection-drain wait or shutdown configuration is added.
There is no packet logging or HTTP admin server.
The Compose installer updates by recreating its container. New accepts pause
through shutdown and replacement startup, and existing streams are interrupted.
SO_REUSEADDR permits the replacement to bind the released listener port. There is
no zero-downtime guarantee. Compose stop_grace_period=35s, native systemd's 35s
stop timeout and the Compose wrapper's 45s timeout remain emergency watchdogs;
they do not impose a minimum wait when the daemon exits earlier.

## Socket error observability

recvfrom/sendto and shutdown return `Result(T)`, a tagged union containing either
the successful value or the exact `std.os.linux.E`. This non-exhaustive enum retains
unrecognized numeric errno values as well. EINTR retries in the syscall wrapper;
EAGAIN ends only the current read/write drain. No mutable errno slot, allocation,
string construction or error logging crosses the boundary. Classification runs
only when a fatal result closes a connection. Successful relay operations add no
syscalls, formatting, lookup, locks or counter dimensions.

The behavior follows [recv(2)](https://man7.org/linux/man-pages/man2/recv.2.html),
[send(2)](https://man7.org/linux/man-pages/man2/send.2.html) and
[SO_ERROR](https://man7.org/linux/man-pages/man7/socket.7.html). SO_ERROR retrieves
and clears a pending error. Read it on connect readiness, EPOLLERR, drained
ENOTCONN and before fallback selection. A successful getsockopt can carry a nonzero
pending errno; the syscall can also fail itself. Both retain their exact errno and
use the socket-probe operation, rather than attributing the outcome to a recv/send
that did not report it. A pending error following shutdown ENOTCONN is counted once
as that probe's error, not as both errors. During connect only the backend's
SO_ERROR belongs to `connect_failures`. Client errors still count as I/O.

The same client/socket operation accounts for failed PROXY v2 endpoint queries
on routes and fallback. The first recv can return data before a pending reset,
even before epoll registration. Every fallback path probes client SO_ERROR before
counting routing or a partial timeout, preparing a header or creating a backend.
An exact SNI match needs no additional probe.

`io_errors` remains the aggregate of fatal socket outcomes after admission,
including pre-routing client reads as before. Each event has exactly one
side/operation (`client` or `backend`, then read/write/shutdown/socket query) and
one cause. The [README counter tables](../README.md#clienthello-and-security-limits)
define all fields. In each snapshot, the sum of the eight operation counters and
the sum of the eight cause counters separately equal `io_errors` (modulo u64 wrap).
The raw dimensions are independent totals. SIGUSR1 additionally breaks down
ECONNRESET and EPIPE by socket side.
`last_other_io_errno` is an exact last-value gauge for unclassified errno and is
not part of either sum. Zero-byte nonempty sends have their own `zero_writes` cause
without an invented Linux errno. Accept failures and proxy deadlines remain
separate categories.

Existing failure behavior is preserved. Reset, broken pipe and other fatal socket
results close both fds. Drained shutdown ENOTCONN with clear SO_ERROR completes
only that FIN half; ordinary FIN, retry and would-block outcomes remain uncounted.
The counters describe observed outcomes, not whether a workload should treat
them as expected or problematic.

Stats use the existing 4096-byte diagnostic capacity. A compile-time bound includes
every field name, punctuation, the newline and all u64 values at 20 digits; adding
too many fields is a compile error instead of silent truncation. A unit test formats
every field at maximum width and parses the complete JSON. Formatting happens only
for an explicitly requested or enabled JSON periodic/final snapshot.

## Live logging

`log.zig` owns the level, format, one previous counter snapshot and fixed warning/error
batches through a Logger borrowed by Server from its owner. The serving loop owns all
logger mutations. Multi-worker mode has one local Logger per owner and a controller
Logger for aggregate statistics; only complete writes share a cold mutex. There
is no logging thread, heap queue or per-packet formatting. Levels are filtered
before formatting or wall-clock I/O.

`startup.zig` emits one text banner after listener setup. In multi-worker mode
the controller emits it after all threads exist and before releasing START.
It uses the original process totals, a formatted numeric listener and bounded
metadata. One sink call carries the leading blank line and the complete block.
The banner has no severity and appears at every text level except `none`.
Individual worker starts remain DEBUG events in JSON only. The banner never
participates in periodic logging, signal handling or readiness checks.

`Admission` uses the validated process configuration. `Per-IP` lists only
active concurrency limits, with `rate only` and `disabled` for the two cases
without concurrency limits. A positive rate adds a `Rate` line using the same
`PerIp.capacity()` as the token bucket. `Adaptive` reports the nominal high
and low marks from [adaptive admission](#adaptive-admission) before rounding.
Rendering requires no access to the shared IP table or worker state.

The banner and `--version` share the release string and build options.
The banner also reads Zig's compile-time `builtin.mode`. Its buffer display
rounds the total reservation, including all PROXY v2 headroom, to the nearest
hundredth of a binary unit. The 1 GiB configuration cap keeps the scaled integer
within u64. `--check` retains exact bytes.

The build derives the profile from Zig's target and abbreviates the source revision to
eight hex digits. Docker receives the full revision as a build argument.
Automatic Git lookup disables reuse of Zig's configure result because Git may
resolve HEAD through external worktrees or packed refs. Compiled artifacts
remain cacheable. The daemon needs no Git executable, source tree or CPU probe.

Default text output has UTC timestamps, aligned severity labels and human-readable
byte volumes. Text INFO contains the current active gauge, new accepts, cumulative
original-stream bytes and average rates in each direction. Accept and byte deltas
wrap with their counters. Rate denominators use actual monotonic elapsed milliseconds,
including when the event loop wakes late. Only the `New` window label rounds to whole seconds,
with a minimum of 1s; DEBUG connection lifetimes retain millisecond precision.
Scaled totals and rates have two decimals.
Unchanged accepts, traffic and active count suppress the line even with live idle
connections. An accept followed by immediate close is still a new connection.
JSON periodic stats still observe changes in all original counters.

Server records warning/error events only on admission failures and teardown. Fixed
batches distinguish backend connect failure, connect/prefix expiry, the exhausted
connection/handshake pool, accept and epoll pressure, socket setup, unsupported
metadata and network I/O failure. One grouped line per severity is emitted at most
once per second. Its counts cover all events. The optional last context applies
only to the most recent event. A single admission limit with no further context
needs just its label and count. Batch storage is independent of route count.
Hello/idle expiry, invalid or unknown names, ECONNRESET and EPIPE remain in full
diagnostics/debug, without automatic warnings. Other unexpected I/O errors and zero
writes remain ERROR. No reset-count threshold escalates their severity.
Shutdown and level changes flush enabled pending batches. Disabled levels discard
events; advancing summary baselines and resetting batches on SIGUSR2 prevents replay
when logs resume. When both levels include INFO, a switch with zero elapsed
milliseconds keeps the pending traffic delta for the next sample. Raw counters
never reset.
The [README](../README.md#logging) defines the severity policy and signal cycle.

Detailed lifecycle output is opt-in at debug and emits one final record at teardown.
A slot retains acceptance time, the configured route pointer/fallback flag, final
phase and exact fatal connect/I/O result by value. Immediate and asynchronous connect
failures keep their errno, while remaining separate from relay `io_errors`.
Lifetime uses the loop's existing monotonic dispatch timestamp, without another clock
syscall per close. A partial hello deadline selecting fallback is retained as a flag.
The ID is the generation-tagged client token, so reused slots remain distinguishable.
Route pointers refer to immutable config that outlives Server; no staged name or
payload slice survives. No new successful recv/send/splice bookkeeping is needed.
JSON DEBUG close messages retain the special labels `fallback` and `unselected`.
Prefix only the two colliding configured names with `sni:`. A colon cannot occur
in a configured name and both escaped labels fit the existing 253-byte bound.
Text closes and route snapshots keep the `@` convention for special labels.
SIGUSR1 bypasses the verbosity threshold because it is an explicit diagnostic.
Text prints an overview first, followed by worker shares, admission, routing,
timings, used routes, deadlines and socket outcomes. Uptime uses the monotonic
start recorded once by `Logger.begin`. Level changes reset only activity
baselines and pending batches. Means and percentages use u128 intermediates
with integer rounding to hundredths. A zero denominator renders as a dash.
The JSON event stream retains its existing schema, order and exact byte counters.

Routine messages are bounded to 768 bytes and output lines to 4800. Counter groups have
compile-time maximum-width bounds; JSON/text escaping prevents newlines and control
bytes from forging events or terminal controls. The line bound covers six-byte JSON
escapes for every message byte. Byte-unit arithmetic remains safe at maximum u64.
Writes retry EINTR and partial writes, without growing storage; a blocked stderr can
still stall its owner and a shared sink can stall control. debug verbosity is intended for diagnosis.

Each worker creates its listener before spawning, so the first LISTEN socket
can appear during partial startup. The Compose installer matches distinct LISTEN
inodes on the configured port and family against the container PID's descriptors.
It requires one per worker and enough threads for the workers and any controller.
Two consecutive samples one second apart must refer to the same running container,
PID and start time. This checks local startup without opening a connection or
depending on startup logs. It does not check backend availability. Explicit
--check diagnostics stay visible even with log_level none.

### Lifecycle snapshots

[HAProxy](https://docs.haproxy.org/3.2/management.html#9.1) pairs current
sessions with high-water marks. [Zoxy](https://zoxy.io/docs/metrics/) relates
slot use to capacity and reasons for shedding. [Envoy](https://www.envoyproxy.io/docs/envoy/latest/configuration/operations/overload_manager/overload_manager)
reports overload state separately from actual shedding. These distinctions
matter with reuseport. Each owner records exact peaks at acquisition, even
when a connection closes on the first dispatch. Peaks never add across owners.
The pressure deadline's presence gives the mode. Counting entries suffices
because each owner starts in normal mode and exits alternate with entries.
The ten rejection causes partition `rejected` independently of warning filters
and flushes. Listener registration retries without a rejected slot are excluded.

`Counters.recordIo` owns the original errno and operation accounting.
`Server.drop` passes the retained I/O failure to `Details.recordIoFailure`
once before log filtering. Only backend ECONNRESET and EPIPE require extra
counts, two u64s per owner and the same in each requested mailbox copy.
The owner reconciles a failed connection before servicing snapshot requests.
The controller sums these counts from the same generation as `stats`. For
each errno the client count is the process total minus the backend count.
`resets_and_pipes` adds the two errno totals and `remaining` subtracts that
sum from `io_errors`. All arithmetic wraps modulo 2^64. This needs no extra
probe, per-connection storage or work on successful transfers.

The explicit JSON events `socket_summary`, `client_disconnects` and
`backend_disconnects` precede `stats`. Text omits the disconnect table when
both sides are empty. It shows the operation breakdown for nonzero I/O totals,
lists other nonzero causes and always ends with the remaining count.
Periodic and final reporting use the original counters alone.

Four u64 counters per owner and requested copy track empty and partial hello,
prefix and idle expiries. The connect count already exists on every destination
row and is summed during the route pass. A partial hello expiring with fallback
is counted on the first selection transition, including immediate dial failure.
A later connect, prefix or idle timeout is a separate event. Without fallback
the terminal hello phase and staged length distinguish empty and partial input.
No deadline accounting runs in the relay pump.

[NGINX Stream](https://nginx.org/en/docs/stream/ngx_stream_upstream_module.html#variables)
separates upstream connect time from session duration. Zigveil measures the
three phases that hold staging using existing monotonic dispatch samples.
Two additional u64 timestamps per slot retain selection and staging return.
`entered_ms` already records successful connect completion through the rest of
the relay. The final phase distinguishes a failed dial from a zero-ms success.
On the sole return of staging, record all reached intervals as one cohort.
This keeps the sums of phase durations equal to the sum of holding times,
including partial sends, failed dials and same-dispatch closes. A later DEBUG
close uses the saved end time. No clock call or measurement enters the byte
pump. Counts, sums and incomplete samples add across owners, maxima use max.
The [operator guide](../README.md#reading-a-sigusr1-snapshot) defines the fields.

[Traefik](https://doc.traefik.io/traefik/observability/metrics/overview/)
tracks open connections by TCP router. Zigveil keys rows by immutable route
index and reserves the final row for configured fallback. Even a route named
`fallback` is distinct from `@fallback`. Untrusted names never become labels
or keys. Comparing the previous reconciled phase with the current phase
serves both timers and accounting. Drop also processes an unobserved selection
or completed prefix, including immediate failure and a terminal dispatch that
skipped intermediate phases. A reconciled relay needs no per-route byte updates.

For N workers and D configured destinations (at most 1024 routes plus fallback),
reserve `40 × D × N` bytes for five u64 fields per row, doubled when N > 1 for
mailbox copies. The maximum row storage is 1,312,000 bytes. Other totals are
fixed per owner. The controller allocates each copy before spawn and frees it
after join, including partial startup. Only an explicit SNAPSHOT carries the
detail bit. The owner copies local data before the same release publication
as the normal counters. After all acquire loads the controller consumes that
generation before issuing another command. Final teardown can free live rows
without invalidating requested copies. Single-owner mode reads local data
directly. A request takes O(N × D) work and emits at most one line per used
destination. Periodic reporting and level changes never traverse the rows.

Text uses the same acquired worker counts and details as JSON. It renders
complete lines into a 4096-byte stack buffer, flushing only the complete prefix
before retrying a row that did not fit. No route list is built for display.
The worker writer serializes each block. Concurrent events can appear between
blocks of a large report. Only fixed labels, numeric values and canonical ASCII
names enter these lines. Names are printed in full in the final column.

## Optional TCP liveness

Raw config has a nullable tcp_keepalive object with explicit idle_seconds,
interval_seconds and probes, plus a separate tcp_user_timeout_ms defaulting to
zero. Validation precedes DNS/bind: keepalive seconds are 1..32767, probes 1..127,
and user timeout 0..2147483647 ms, matching Linux's positive int option bounds.
No partial object, unknown nested field or numeric overflow is accepted.

Each owner's Io stores these settings once. Its configureSocket sets NODELAY and SO_OOBINLINE,
sets the keepalive parameters before enabling SO_KEEPALIVE, and sets USER_TIMEOUT
only for a nonzero value. Defaults leave inherited keepalive and user timeout
options untouched. Server applies setup after capacity
checks but before acquiring a slot; outgoing setup runs before connect. A client
setup failure closes the fd, increments rejected and warns with client/errno
context. Outgoing setup returns its exact errno as a connect failure and closes
the untransferred fd once. No relay-event calls, allocations, connection policy
fields, added timers or counter schema changes are needed.

Keepalive operates on idle TCP peers without outstanding transmit work. User
timeout limits unacknowledged data and zero-window kernel queue stalls, including
TCP closing states; a quiet peer alone does not trigger it. With keepalive, Linux
checks elapsed idle time after an unanswered probe against user timeout instead
of the probe count. Neither changes the keepalive cadence. Current SYN retry
paths can also consult user timeout; it never replaces the proxy connect limit.
Kernel probes/ACKs do not pass through recv/send and do not refresh stream activity
or byte counters. All application phase/idle deadlines remain independent. Kernel
ETIMEDOUT uses existing typed connect or I/O accounting, not application timeouts.
Aggressive opt-in settings can abort healthy but temporarily disconnected peers;
no preset is enabled or presented as universally best.

Bounds and timing follow [tcp.c](https://github.com/torvalds/linux/blob/master/net/ipv4/tcp.c),
[tcp.h](https://github.com/torvalds/linux/blob/master/include/net/tcp.h) and
[tcp_timer.c](https://github.com/torvalds/linux/blob/master/net/ipv4/tcp_timer.c).

## Minimal container runtime

The production executable does not link libc; its Linux syscall boundary and
startup resolver require no distribution libraries or NSS modules. The Docker
builder checks the actual fast/safe PIE for ET_DYN, absence of PT_INTERP and
absence of DT_NEEDED before copying it to `scratch`. This gate covers baseline
amd64/arm64 and amd64-v3 images without changing executable build settings.

The runtime contains the binary and an inactive documentation example. Docker
provides hosts/resolver files; UTC formatting needs no timezone database and the
opaque stream needs no CA certificates. An exec-form ENTRYPOINT starts Zigveil as
PID 1; CMD supplies the default config path. Explicit arguments use the same
native CLI and bounded config diagnostics, including missing/invalid files.
No shell, writable startup setup or init process is required. Existing host
networking, read-only mounts, capabilities, signals and stop watchdogs are retained.
Operational inspection uses host tools and container logs. The smaller filesystem
does not change serving buffers or establish a forwarding performance gain.

## Measurement and compile-time diagnostics

The optional `-Ddataplane_metrics=true` build records syscall outcomes, pump exits,
readiness batches and interest transitions.
Each `linux_io.Io` owns its local counters; diagnostic snapshots are emitted only on
SIGUSR1 as a separate `event: dataplane` JSON object. Ordinary builds use a zero-size
metrics type and compile out counter updates. Production stats and
logging retain their existing schema and behavior. There are no per-packet clocks,
strings, allocation, atomics or locks in this instrumentation.

The benchmark coordinator establishes and warms all persistent streams before its
ready/go barrier. It samples proxy, generator and origin CPU around the payload
window, records boundary skew and tail drain separately, and verifies reclamation.
Both baseline and candidate use the same harness on the same runner, alternating
order across repetitions. Optional perf counters are gated at these boundaries.
Each proxy's SIGUSR1 counter capture is bracketed by CPU samples. Interior/exterior
CPU deltas give lower/upper bounds for the byte-counter interval, with tick
quantization accounted for if schedstat is unavailable. CPU/Gbit uses the upper
bound only when its uncertainty is at most 1%; wider bounds retain raw evidence
but no normalized point metric. Multiple proxies sum bounds before this gate.
Perf encloses counter collection and includes its diagnostic overhead;
capability failures remain explicit missing measurements. Metrics builds and perf
recording are diagnostic variants, with ordinary fast results retained
separately for performance comparisons.

The selected splice path has fixed owner-local kernel queues and bounded ring
spill. send_zc would introduce page/notification lifetime bookkeeping; multishot
recv would change buffer ownership and queue handling. Alternative submission
or event-loop designs require a measured bottleneck and paired verification.

## Dataplane choices

The retained dataplane uses 64 KiB rings, two owner-local pipes, a 256 KiB/128-call
quantum per direction and adaptive return to buffered I/O for short messages.
`relay_pipe.Pipe` stores handles owned by Io. Each pump keeps its `Borrowed`
handle copy, pending count and page-pressure pause on the stack. Its defer
empties the pipe on every exit. Tests inspect both pipe lengths before reuse.
Spilled bytes belong to the connection's ring and precede later socket input.
Exclusive serving ownership makes another connection's concurrent borrow of that pair impossible.

| Choice | Cost and ownership contract |
| --- | --- |
| Two owner-local pipes | Four extra fds per owner, independent of connection count; every callback returns its borrow empty. |
| Default 64 KiB rings | Startup-bounded storage; spills preserve byte order and resume the shared path after draining. |
| Direct event dispatch | Role/generation checks precede each drive; no second ready queue or cached per-direction readiness state. |
| 256 KiB / 128-call quantum | Bounds per-direction work per dispatch while allowing a stream to span several buffers. |
| Portable CPU baseline | The ordinary binary uses baseline CPU requirements; the Docker amd64-v3 profile is an explicit alternative. |
| Adaptive buffered I/O | Each drained short-message direction returns to buffered forwarding and may reactivate splice for later bulk data independently of its peer direction. |

For dataplane changes, select an explicit production revision supporting Zig 0.17.1
and compare ordinary fast builds on the same runner. Keep rings, chunk/credit,
process count and build settings matched. Measure loaded latency and actor CPU
alongside throughput; diagnostic builds are separate opt-in variants. Current
benchmark usage and output are documented in [bench/README.md](../bench/README.md).
