---
name: zigveil-zig-gotchas
description: Zig 0.17.1 API and Linux syscall details relevant to this project's dataplane.
---

# Zig and Linux pitfalls

## Versioned API anchors

- `std.process.Init.Minimal`: argv/env without automatic std.Io.Threaded startup.
- `init.args.toSlice(allocator)`: startup-owned argument slices.
- `std.Io.net.IpAddress.parseLiteral` accepts IPv4 `IP:port` and IPv6 `[IP]:port`.
  Check the final port suffix for decimal digits first. Zig parseInt permits
  plus signs and underscores. Keep the listener numeric-only.
- `startup_dns.lookup`: project-owned bounded lookup using Zig networking/DNS types;
  accumulate the first address of each family directly on the caller.
- `std.os.linux`: raw errno-encoded syscall results; always call `linux.errno(rc)`.
- `std.Build.createModule` plus `addExecutable(.{ .root_module = ... })`.
- `std.json.parseFromSlice` can coerce strings and floats to integers, numeric
  tags to enums and arrays to byte strings. Keep the config object hooks on
  Raw, RawRoute, PerIp and TcpKeepalive. Reject duplicate and unknown keys after
  unescaping and retain the parsed owner through serving.

Check the installed 0.17.1 standard library or the tagged official source before
using a new API. ArrayList and std.Io APIs differ from older Zig releases.
Zig resolves literal imports in test declarations even while compiling a daemon.
Keep parser fixture-dependent cases in client_hello_test.zig, imported by the unit
and fuzz roots only. Excluding test fixtures from Docker requires that production
source files contain no imports of them, including inside test blocks.
Use `std.lang.Optimize` and the canonical `debug/safe/fast/small` names. The build
requires the exact stable release; prerelease/build suffixes are rejected.
`standardTargetOptions` defaults to a baseline CPU model. CI passes each production
CPU explicitly to every Zig build step; native CPU detection is an opt-in profile.
Derive the startup and CLI profile from the executable's resolved target and CPU
query. Distinguish baseline, x86_64_v3, native and feature overrides. Zig 0.17.1
can reuse the configure result across invocations. Keep `b.graph.poisonCache()`
on the automatic Git lookup path because `runFallible` does not track HEAD or
refs. A supplied full `-Drevision` is already a configuration input.
Reflection uses `field_names`/`field_types`/`field_attrs`, with parallel iteration
when names and types are both needed. Use `@splat` for repeated arrays,
`@backingInt`/`@fromBackingInt` for enum backing values, `std.mem.print` for fixed
format buffers, `std.mem.find`/`findScalar` for search and `@memmove` for overlap.
`@fromBackingInt(value)` infers its enum from the result context and needs the
exact backing integer type; it does not accept an explicit enum argument.
Large reflected diagnostic field loops may need a bounded
`@setEvalBranchQuota`; keep field classification at comptime.
On Linux the startup resolver uses poll-backed timed operations directly and
destroys its lazy `std.Io.Threaded` before Server.init. Avoid a concurrent task
per name. Future completion can precede the worker's busy_count decrement, so
a one-task pool can reject the next sequential request. Do not set the executable's
single_threaded compile option or move resolver operations into the relay.
Keep composed search names within HostName/DNS bounds before slicing. Pass the
same resolver snapshot to search and transport; a separate preflight followed by
an unchecked std lookup would read a second, potentially changed configuration.
The std resolver parser accepts `attempts:0`; reject it before DNS socket setup or
retry-time division. Preserve hosts/localhost precedence over resolver settings.
`sendManyTimeout` returns both an optional error and a completed message count.
Advance past completed datagrams even on error. Keep later nameservers reachable
after a failed send and use the same deadline for the remaining batch.
Zig 0.17.1 DnsResponse.init rejects question-only NOERROR replies and next
decrements answers_remaining even on failure. Validate the echoed question,
section lengths and record boundaries before completing either family. Preserve
empty NODATA and reject both DNS TC and socket truncation.
Keep SERVFAIL retries in the scheduled send loop. Respect both the configured
attempt count and the absolute lookup deadline, even with ready replies.
`receiveManyTimeout` may complete a ready operation after its deadline. Check the
boot clock explicitly while draining DNS and clamp each attempt to the lookup's
overall deadline; malformed/duplicate replies must not suppress retries or expiry.

## Integer and slice safety

Attacker lengths widen before arithmetic. Check `remaining >= n` before subtracting
or slicing. A TLS record's u16 payload length is not a staging total. Total wire cap
includes each record header. Handshake u24 lengths cannot dictate allocation.
Do not rely on debug assertions for untrusted input validation: fast removes
safety checks. Keep all attacker checks as ordinary branches.

For narrow integers, `value << 8` may itself be invalid; accumulate in a wider type
before narrowing. Ring offsets/counts stay inside the reserved slice. Avoid
returning slices into stack temporaries or by-value copied structs: owned `Name`
is accessed via a live pointer, and connection slices reference stable server slabs.

## Linux details

Raw sockaddr ports are network byte order; IPv4 bytes must preserve their memory
layout. IPv6 flow/scope are zero because scoped literals are unsupported.
Use Ip6Address.isLinkLocal and isMultiCast to reject unusable TCP endpoints.
Ip4Address.fromIp6 detects mapped literals, valid only on the backend side
because IPv6 listeners use V6ONLY. Keep the listener wildcard [::] valid.
getpeername/getsockname take `*sockaddr` and `*socklen_t`; initialize storage/length
for each attempt, retry EINTR, validate returned family/length before casting.
PROXY v2 uses the accepted socket's peer and local endpoint, including actual
wildcard destination. Native sockaddr storage is aligned; preserve IPv4 memory
bytes with toBytes when decoding. Never substitute the configured backend address.
Use `config.stageBytes()` for both slab allocation and slot slicing. The stride
includes one maximum header if any route or fallback enables PROXY v2. Always
skip unused headroom, including on raw selections sharing the same endpoint.
Zig 0.17 `@bitCast` uses logical bits, independent of byte order. Use
`std.mem.bytesToValue` for IPv4 sockaddr memory bytes, not an array-to-integer cast.
The remaining signed/unsigned scalar bitcasts only encode negative syscall errno
in test fixtures. Audit generated code as well as semantics after compiler changes.
Socket creation and accept4 include NONBLOCK and CLOEXEC atomically.
With `per_ip` enabled, pass storage and a fresh socklen to accept4. Validate
the length before reading family. `std.Io.net.Ip6Address.fromAny` normalizes
IPv4 into mapped bytes. Only these bytes form the key. Keep both pointers
null with protection off. Use the existing process-private futex primitive
for bucket locks and preserve acquire/release ordering.
TCP keepalive uses SO_KEEPALIVE at SOL.SOCKET and KEEPIDLE/KEEPINTVL/KEEPCNT at
IPPROTO.TCP. Linux accepts 1..32767 seconds and 1..127 probes; USER_TIMEOUT takes
0..INT_MAX milliseconds. Validate before narrowing to i32. A null keepalive or
zero user timeout performs no respective setsockopt and preserves inherited values.
Set explicit probe parameters before enabling keepalive. Keep setup errors typed;
do not continue after partial configuration. USER_TIMEOUT governs retransmit and
zero-window stalls and overrides the keepalive failure threshold after a probe,
without changing probe cadence. Current SYN retry code may also consult it;
retain absolute connect/prefix deadlines. Kernel probes do not refresh idle I/O.
EINTR retries I/O, not Linux close. MSG_NOSIGNAL makes EPIPE an ordinary error.
Neither splice nor stderr writes have MSG_NOSIGNAL. Ignore SIGPIPE at process
entry for all builds, including buffered-only and CLI output. Use nonblocking pipe/socket ends and null splice offsets.
A pipe can exhaust page slots before its byte capacity; source EAGAIN with debt
pauses reads until a successful write. Reclaim all pending bytes before returning
to epoll, including fatal/yield exits; teardown never closes borrowed handles.
Nonblocking connect success is checked with SO_ERROR only after that fd is ready.
Connect/recv/send/shutdown/SO_ERROR carry `Result(T)` with the exact non-exhaustive
Linux.E,
not generic errors or a shared mutable errno slot. SO_ERROR's returned integer is
a positive errno, unlike the negative raw syscall result. Reading SO_ERROR clears
it; do not add probes merely to collect diagnostics on successful I/O.

Runtime logging uses the single-owner Logger, not std.log's global settings or
stderr mutex. Multi-worker mode serializes complete bounded lines with its own cold
futex Writer; it does not share mutable Logger state. Keep raw counters separate from fixed failure batches and the traffic
baseline. Divide wrapping byte deltas by actual monotonic elapsed time; keep
cumulative totals intact and use `-%` for new accepts. Suppress text when
accepts, active count and both byte totals are unchanged. A zero-time
summary retains its pending window rather than fabricating a rate. Non-exhaustive
errno names use `std.enums.tagName(E, value)` with UNKNOWN fallback, never unchecked
`@tagName`. Keep the batch's last-event context explicit. DEBUG stores acceptance time,
config-owned route and final phase only at lifecycle boundaries. Validate
none/error/warn/info/debug and text/json before any startup resolution. Keep SIGUSR2 in the signalfd mask;
explicit snapshots and --check bypass automatic verbosity. Escape message control
bytes and preserve fixed-buffer worst-case bounds, including max-u64 byte units.
For flat JSON SIGUSR1 details, preserve the reflected fields and order.
`std.json.Stringify` writes to `std.Io.Writer.fixed`. Count punctuation and
the trailing newline when proving bounds. Only canonical ASCII route names
or fixed labels fit the unescaped string bound. A new string source needs
its own length and escaping analysis. Copy route slices with `@memcpy` into
distinct, equally sized storage before the release store.
Use `+%` and `-%` for the socket summary and per-errno client complements.
Test each side for nonzero fields when suppressing empty text rows because
the sum can wrap to zero. Keep batch labels within the compile-time size bound.
Use u128 intermediates for hundredths and guard zero denominators. A failed
`std.mem.print` can leave partial bytes. Flush only the complete used prefix
of a report buffer, then format the entire row again. A small name count does
not imply a small report. Test maximum DNS names and counter widths.

Linux accept4 may return pending per-connection network errors. Continue only
within the accept budget; back off for fd/memory pressure and propagate fatal
listener/policy failures. EAGAIN and EINTR do not increment accept_errors.
EINTR consumes an accept attempt instead of hiding an unlimited retry loop.

Shutdown ENOTCONN is distinct from EPIPE/ECONNRESET. After debt drains, the engine
probes SO_ERROR before completing the disconnected half; do not suppress pending
reset errors or finish a write half while its prefix/ring/pipe remains queued.

Keep paused sockets registered with EPOLLET alone for implicit ERR/HUP. DEL
would hide resets and a zero level-triggered mask would spin on persistent HUP.
Restore level triggering on MOD when reads or writes resume. Watch OUT only for
connect or debt. Stop IN/RDHUP at EOF or full queues. Check client ERR even
during connect and leave backend SO_ERROR to finishConnect. Cached events can
remain after close, so the token generation check is mandatory.

## Testing traps

Linux rounds F_SETPIPE_SZ up to at least one system page. Size real pipe
fixtures and their matching rings using std.heap.pageSize() when the test
requires exact capacity. Type the result of @max as usize before doubling it.
A comptime-known 4096 can produce u13, which cannot hold 8192. Preserve the
production fallback for size mismatches.

Never return a Rig/fixture by value after wiring slices into its own arrays.
Initialize it in place. Verify splice resumption from successful byte deltas in
each affected direction after the spill. Attempts can include EAGAIN, EOF and
unrelated reverse traffic. Fakes must return actual partial counts and typed EAGAIN,
not silently complete writes. A test must detect lost/duplicated bytes, FIN ordering,
deadlock, or lifetime misuse rather than merely mirror an implementation branch.
Run meaningful security checks with safety enabled and validate the production
fast path separately. Keep benchmark-generated numbers out of documentation
until recorded with a reproducible methodology.
