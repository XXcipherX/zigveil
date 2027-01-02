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

Text log filters need updating for `Active` and `New` summaries, grouped
warnings, compact DEBUG closes and the multiline SIGUSR1 report. Look for
`Zigveil Statistics` through `Other I/O errors`. Worker rows replace separate
text `worker_stats` messages. Checks that need the full typed counter set
should use `"log_format": "json"`. JSON events and fields remain unchanged.
In JSON DEBUG `connection_closed` messages, collectors should map `sni:fallback`
and `sni:unselected` to the corresponding configured names. Bare `fallback`
and `unselected` remain special. The deadline breakdown and formatted means appear only in
text. Take new baselines after restart because counters and peaks start over.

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
