# P5 review (monitoring + alerts)

Self-review of the P5 diff plus defects found by running the acceptance test. No independent reviewer agent was run for this phase. Result: 0 critical, 1 high, 3 medium, 3 low. All fixed except the items under Deferred.

## Found by running `scripts/verify-p5.sh` (four runs to reach 56/56)

| # | Sev | Finding | Resolution |
|---|---|---|---|
| 1 | High | Monitoring containers took auto-assigned IPs from the same `172.28.0.0/16` pool as the static ones; `pgbackrest-exporter` grabbed pg2's address and pg2 failed to start (`Address already in use`) | `ip_range: 172.28.128.0/17` on the `ha` network for dynamic addresses |
| 2 | Medium | `WalArchiveFailing` fired on every fresh bootstrap (archive-push fails until the stanza exists, 7 failures) | Rule now needs failures **and** no archived segment in the same 5 m; self-healing bursts stay quiet. Unit test added |
| 3 | Medium | Prometheus `api` target used host port 3290; the container listens on 3000 | Target `api:3000` |
| 4 | Medium | Live lag test never fired: Patroni resumes `pg_wal_replay_pause()` within ~2 s, and reverts per-node `ALTER SYSTEM` within ~5 s | Test sets `recovery_min_apply_delay` cluster-wide via `patronictl edit-config`, then removes it |
| 5 | Low | `PostgresNoPrimary` is legitimately `pending` during a failover; the test required `inactive` | Test asserts "not firing" |
| 6 | Low | Steady-state check tripped on `DiskUsageHigh` (host disk really >80%) and `PatroniFailover` (bootstrap advances the timeline) | Both excluded from that check; failover step compares `PatroniFailover`'s value against a baseline |
| 7 | Low | Test cleanup left the `app`-profile `api` container behind | Script exports `COMPOSE_PROFILES=monitoring,app` |

## Findings that are properties of the design (documented, not bugs)
- `recovery_min_apply_delay` delays commit records only, so byte lag stays small and the delay shows as time lag. The live test therefore exercises the seconds branch of `ReplicaLagHigh`; the byte branch is covered by promtool unit tests.
- `PatroniFailover` also fires once after first bootstrap (timeline advances) and stays active 10 m.
- Testbed volumes share one host filesystem, so `DiskUsageHigh` reads the same for every volume.

## Security notes
- All UIs bind `127.0.0.1`. Grafana admin password is generated into `.env` (`GRAFANA_ADMIN_PASSWORD`); sign-up and update checks disabled.
- PgBouncer gains `stats_users = monitor` and a stored credential for `monitor` in `userlist.txt` (mode 0600, written at start). `monitor` can therefore also open pooled sessions to `appdb` through the pooler; it already holds `CONNECT` and `pg_monitor` directly. Tightening (dedicated stats-only role) is deferred to P7.
- Exporter passwords are passed as container environment variables (same exposure as the existing secrets; P7 moves them to files).

## Deferred
- Alertmanager production receiver (Slack/email) and TLS/auth on the UIs: P7.
- Dedicated PgBouncer stats role; secrets as files: P7.
- Live firing of `WalArchiveFailing`, `BackupTooOld`, `HAProxyBackendDown`, `ReplicationSlotWalHigh`, `DiskUsageHigh`, `PgBouncerClientsWaiting`, `TargetDown`: covered by promtool unit tests only. P6 chaos suite can exercise them on the live cluster.
- `DiskUsageHigh` on real per-volume filesystems: verify on the VM deployment (P7).

## Verification
- `scripts/test-alert-rules.sh`: rules valid, 19 unit tests pass.
- `scripts/verify-p5.sh`: 56/56 (targets, Alertmanager wiring, Grafana provisioning and every panel query, live alerts: `PatroniFailover`, `ReplicaLagHigh`, `EtcdMemberDown`, `SyncStandbyMissing`).
