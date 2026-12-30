---
name: zigveil-client-behavior
description: Evidence policy and compatibility expectations for ClientHello, encrypted tunnels and TCP half-close.
---

# Client compatibility

## Evidence policy

Separate standards-backed behavior, version-pinned implementation observations,
captured traffic and synthetic tests. A valid test fixture proves only its own
case. Do not assert that every client or post-quantum TLS stack
behaves the same without a versioned source or capture.

Record client name/version, offered outer SNI, total initial wire size, record
count, TCP delivery shape, hello/connect timing and FIN/reset order. Do not commit
user captures or payloads without explicit scope and appropriate sanitization.

## Admission contract

The optional `per_ip` controls use the TCP peer seen by accept4. All users
behind the same CGNAT, VPN or forwarder share a budget. A staging claim lasts
through prefix drain, even on fallback. A connection claim lasts through both
FIN halves. An admission refusal closes before reading or selecting a backend.
Do not treat IP, SNI or client-provided headers as an authenticated identity.

`adaptive_admission` can refuse new connections when the selected worker
is under pressure. A TCP connect can succeed before that close. The refusal
does not spend an IP token or interrupt other connections, even from the same
address. No application response or retry is generated.

TCP fragmentation is supported. ClientHello can span at most 64 TLS handshake
records and 64 KiB of inspected wire input. Each record payload is 1..16384 bytes.
Fields and hostnames may cross records. Trailing staged bytes survive routing.
Only host_name is used; names are strict canonical ASCII DNS labels, not Unicode,
wildcards, IP literals or names with trailing dots. Missing/unknown SNI follows
explicit fallback. Classification failure (including malformed framing/names and
inspection limits) also selects the default backend when configured. Partial clean
EOF forwards the prefix before FIN; partial hello expiry selects fallback without
closing the client read half. Empty EOF closes normally, empty expiry times out.
Fatal transport/capacity errors and failure of a selected backend close without rerouting.

The selected backend sees the exact original prefix. A route with `proxy_protocol`
set to 2 or fallback with `fallback_proxy_protocol` set to 2 receives a PROXY v2
header first. All other streams stay raw. The receiving listener must consume
the configured framing before TLS/data. TLS version/cipher/key-share
semantics are opaque. Later handshake flights, application records, early data
and protocol tunneling are not parsed. Encrypted inner SNI (ECH) is unavailable;
only the visible outer name can select a route.

## Relay expectations

Long silent intervals are governed by the configured idle timeout; set it to zero
when the application needs unbounded established idleness. Hello, connect and
prefix deadlines stay finite. EOF in one direction permits the other direction to
continue; this is required for request-then-FIN protocols and delayed replies.
Application resets may destroy queued data and are counted as I/O failures rather
than graceful FIN. TLS close_notify is application data and is forwarded unchanged.
`client_disconnects` and `backend_disconnects` identify the socket reporting
ECONNRESET or EPIPE. A client-side observation alone cannot establish user
intent or application failure. Compare deltas around a controlled transfer
and check the result at the endpoints.

## Diagnostics

Distinguish parser rejection, no route, connection failure, idle expiry and peer
reset with aggregate counters and a controlled reproduction. Validate the actual
backend service with its own client. Synthetic echo establishes byte preservation,
not real protocol interoperability. Current tests additionally complete real TLS
through an IPv6 backend and through PROXY v2-consuming SNI and default backends. These
tests do not imply compatibility with every client. Classification counters can
describe input that was successfully forwarded; use fallback_routed alongside them.
In `route_stats`, `prefix_complete` (text `Prefix sent`) means the proxy sent the full initial debt.
Only the endpoints can confirm a successful TLS or application handshake.
An empty hello timeout closes without a backend. Partial expiry can select
fallback, then the same stream can time out again. The text `Timeouts` table
counts deadlines. Its partial count also appears under Routing with fallback.
Neither a partial deadline nor a missing name alone identifies a client's intent.
An IP or pacing refusal occurs before a route is known. Compare changes in
`rejection_stats` with controlled client outcomes, especially behind CGNAT.
Never infer the identity or intent of a rejected client from these counters.
