#!/usr/bin/env bash
# Run the pgBackRest TLS server and the backup scheduler; if either dies, exit so Docker restarts us.
set -euo pipefail

[[ -n ${PGBACKREST_REPO1_CIPHER_PASS:-} ]] || { echo "FATAL: PGBACKREST_REPO1_CIPHER_PASS is required" >&2; exit 64; }
[[ -f /etc/pgbackrest/pgbackrest.conf ]] || { echo "FATAL: /etc/pgbackrest/pgbackrest.conf missing" >&2; exit 64; }

# Empty named volume is root-owned only if the image dir was replaced; fail loudly if unwritable.
[[ -w /var/lib/pgbackrest ]] || { echo "FATAL: /var/lib/pgbackrest not writable by uid $(id -u) (chown the BACKUP_PATH)" >&2; exit 66; }

pgbackrest server &
server_pid=$!
supercronic /opt/backup/crontab &
cron_pid=$!

# Idempotent bootstrap (stanza-create, check, first full backup); retried until it succeeds.
(
  until /opt/backup/init.sh; do
    echo "[backup-init] failed; retrying in 15s" >&2
    sleep 15
  done
) &
init_pid=$!

trap 'kill "$server_pid" "$cron_pid" "$init_pid" 2>/dev/null || true; wait; exit 0' TERM INT
wait -n "$server_pid" "$cron_pid" || true
echo "FATAL: a backup-host process exited; restarting container" >&2
kill "$server_pid" "$cron_pid" "$init_pid" 2>/dev/null || true
exit 1
