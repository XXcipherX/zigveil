---
description: Controlled binary/config or host migration for static TLS passthrough routes.
---

# Service upgrades and host migration

For Zigveil 2.0.0, update any text log filters that expect a single INFO start
line or silent startup at warn/error. The banner is emitted once per process.
Allow for `Admission` between `Resources` and `Logging`, including an optional
`Rate` line when per-IP rate limiting is active.
Existing configurations and the JSON `stats` schema remain valid.

SNI routes remain raw when `proxy_protocol` is absent. Existing fallback framing
has no effect on them. Restrict a listener to trusted proxies, coordinate its
framing change with `"proxy_protocol": 2` on the matching route and verify
a real TLS connection. Save both configs for rollback. Older binaries reject the new route key
even at 0. Check the extra 52 bytes per staging slot when enabling PROXY v2
for the first time.

SIGUSR1 now includes typed `pool_stats`, multi-worker `pool_totals`,
`rejection_stats`, `timing_stats` and sparse `route_stats` before the original
totals. Check strict event allowlists and text parsers. Select the `stats`
event for the original JSON counters. DEBUG closes gain timing fields.
Allow the new `socket_summary`, `client_disconnects` and `backend_disconnects`
JSON events before `stats` on SIGUSR1. Text filters matching `socket causes`
should read `socket summary`, `client disconnects`, `backend disconnects` and
`remaining causes`. The original `io_errors` still includes resets and broken
pipes. Take new baselines after restart because counters and peaks start over.

Omitted `per_ip` keeps all source limits off. Older binaries reject this new
key, even with zero limits. Retain the old JSON for rollback. A restart resets
token history. Check `--check` for the additional table reservation when enabled.
`adaptive_admission` defaults to false. Omit it on rollback to an older binary.
If worker counts change, review each local pressure threshold and admission
interval. The process-wide source limits stay the same.

1. Preserve the current binary, commit identity and configuration for rollback.
2. Verify the new binary's CI, exact Zig 0.17.1 version and resource contract.
3. Validate the new config with `--check`; test each backend using the real client
   protocol and inspect aggregate counters on the new listener.
4. For host migration, route clients to the new IP only after it passes those checks.
   For in-place upgrades, replace the service binary/config and restart explicitly.
5. Account for long-lived tunnels: SIGTERM/SIGINT stop accepts and close active
   connections without waiting for natural completion. Clients must reconnect;
   established TCP sessions cannot migrate between processes or hosts.
6. Confirm new traffic, descriptor reclamation and no unexpected parser/timeout
   rejection before retiring the old service. Restore the saved binary/config and
   client destination if verification fails.

There is no config hot reload, connection handoff, dynamic discovery or automatic
DNS update. Repeated SIGTERM/SIGINT leave the immediate stop request unchanged.
Docker/systemd stop timeouts remain emergency watchdogs and do not delay an early
exit. In-place restart pauses new accepts until the replacement is ready.
