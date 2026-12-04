# P4 review (pgBackRest + PITR)

Independent code review of the P4 diff (read-only reviewer). Result: 0 critical, 1 high, 6 medium, 6 low. The high finding and the actionable mediums are fixed; the rest are deferred with reasons.

| # | Sev | Finding | Resolution |
|---|---|---|---|
| 1 | High | Rebuild check grepped the whole victim log; a first-boot pgbackrest creation could mask a basebackup fallback | Count pgbackrest creations before `reinit`; require the count to increase |
| 2 | Medium | `cluster_healthy` could be true before the rebuild started | Wait for the victim to leave `streaming` first |
| 3 | Medium | `tls-init` mounted the CA private key | Mount only the four host dirs |
| 4 | Medium | Leaf keys 0644 on host; tmp dir leaked on abort | Keys 0600 (tls-init is root); `trap` cleans tmp |
| 7 | Medium | Drill gated on string-comparing `last_archived_wal` | Gate on the segment file existing in the repo archive |
| 5 | Medium | No negative TLS test | Deferred to P6 (chaos/negative suite) |
| 6 | Medium | Scratch container hardening (`--read-only`, cap-drop) | Deferred; repo is already `:ro`, `--network none`, archiving off |
| 8 | Medium | Stale persistent `BACKUP_PATH` repo vs fresh cluster loops in init | Deferred to P7 runbook (stanza-delete / repo wipe) |
| 9 | Medium | Cipher passphrase in env, loss makes repo unrecoverable | Deferred to P7 (secrets files); passphrase backup must be in the runbook |
| 10-13 | Low | Hard-coded drill pass counts; trap does not kill init child; healthcheck ignores cron; pinned apt version/cert expiry | Deferred (P5 `BackupTooOld` alert covers 12; P7 covers cert/version rotation) |

## Found during implementation (not by the review)
- pgBackRest refuses TLS keys not owned by the service user: bind-mounted host files fail. Fixed with a root `tls-init` one-shot copying keys into per-host volumes.
- `docker compose up --wait` treats an exited one-shot service as a failure; the stanza bootstrap now runs inside the `backup` container (idempotent, retried).
- Bootstrap raced replica startup, so the first full backup could come from the primary; `init.sh` now waits (max 60 s) for a replica.
- Patroni blanks `restore_command` on the primary; the test checks a replica.
- `pgbackrest check` aborts if any configured host is down; `backup` does not. Documented in the spec; the test runs `check` after the old leader rejoins.
- `--volumes-from backup:ro` made the scratch PGDATA read-only; the drill now mounts only the repo.
- Image tag cannot contain `+` (pgBackRest package version); tag by PostgreSQL version.

## Deferred
- Negative TLS tests, scratch hardening (P6/P7); secrets as files, cert/version rotation, stale-repo runbook (P7); backup-age alert (P5).
