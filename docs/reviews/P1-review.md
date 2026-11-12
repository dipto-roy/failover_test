# P1 review (etcd x3 + Patroni x3)

Reviewer: code-reviewer agent. Verdict before fixes: WARNING (0 critical, 3 high). After fixes: all high resolved.

## Fixed
| # | Severity | Finding | Fix |
|---|---|---|---|
| 1 | HIGH | `wait_for ... test "$(query)"` evaluated once, never polled | Polling helper functions (`rows_eq`, `writes_ge`, ...) |
| 2 | HIGH | RPO=0 check did not prove quorum guarantee | Background writer records acked ids across `docker kill`; all acked ids must exist on new leader and rejoined node |
| 3 | HIGH | `pgbouncer_auth` lacked CONNECT on appdb (would break P2 auth_query) | Granted; asserted in test |
| 4 | MED | Unquoted env substituted into YAML | Quoted in template; entrypoint rejects chars outside `[A-Za-z0-9._~,:/-]` |
| 5 | MED | Passwords in psql argv and possible server-log leak | `\getenv` in psql; `log_statement=none`, `log_min_error_statement=panic` |
| 7 | MED | pg_hba too broad (superuser/replicator from whole subnet) | Per-user rules: replicator/rewind only from DB node IPs; subnet allows only app roles |
| 8 | MED | Spec §4 conformance and timeline untested | Test asserts DCS values, GUCs, grants, timeline advance, quorum restored after rejoin |
| 10 | MED | No cleanup trap / diagnostics; destructive `down -v` | `trap` cleanup, diagnostics on failure, refuses to run on existing volumes |
| 11 | MED | Partial `.env` on failure | Atomic `mktemp` + `mv`, openssl check |
| 12,14,17 | LOW | hardcoded bin_dir, broad `get_auth`, `.env.*` ignore, `test -a` | Fixed |

## Found while testing (not in review)
- `PATRONI_ETCD_HOSTS` env var silently switches Patroni to etcd v2 → renamed `DCS_ETCD3_HOSTS`.
- Patroni runs `post_bootstrap` before creating roles → replicator/rewind created in script.
- Patroni needs loopback `host replication replicator 127.0.0.1/32` in pg_hba.

## Deferred (tracked)
- #6 secrets in container env → compose secrets/`*_FILE` in P7.
- #8 pg_rewind-with-divergence (isolate old primary, write, reconnect) → chaos scenario 8 in P6.
- #9 RTO margin: measured 20 s vs 30 s limit; kept spec limit.
- #15 `ctl: insecure`, no `backup` role → P4/P7.
- #16 hardcoded 172.28.0.0/16 → revisit in P7 (host networking on VMs).
