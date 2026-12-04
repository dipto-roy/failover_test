#!/usr/bin/env bash
# Render the Patroni config from the environment, then exec Patroni.
set -euo pipefail

REQUIRED=(
  PATRONI_SCOPE PATRONI_NAME DCS_ETCD3_HOSTS PATRONI_SUBNET
  PATRONI_REPLICATION_CIDRS
  POSTGRES_SUPERUSER_PASSWORD REPLICATION_PASSWORD REWIND_PASSWORD PATRONI_API_PASSWORD
  APP_PASSWORD MIGRATOR_PASSWORD PGBOUNCER_AUTH_PASSWORD MONITOR_PASSWORD
  PG_MAJOR PG_SHARED_BUFFERS PG_EFFECTIVE_CACHE_SIZE PG_WORK_MEM PG_MAX_CONNECTIONS PATRONI_WATCHDOG_MODE
)
missing=()
for v in "${REQUIRED[@]}"; do
  [[ -n "${!v:-}" ]] || missing+=("$v")
done
if (( ${#missing[@]} )); then
  echo "FATAL: missing required environment variables: ${missing[*]}" >&2
  exit 64
fi

# Values are substituted into YAML: allow only a conservative character set.
for v in "${REQUIRED[@]}"; do
  if [[ ! "${!v}" =~ ^[A-Za-z0-9._~,:/-]+$ ]]; then
    echo "FATAL: $v contains characters outside [A-Za-z0-9._~,:/-]" >&2
    exit 65
  fi
done

# Build one pg_hba line per replication source (comma-separated CIDRs).
PATRONI_REPLICATION_HBA=""
IFS=',' read -ra cidrs <<< "$PATRONI_REPLICATION_CIDRS"
for c in "${cidrs[@]}"; do
  PATRONI_REPLICATION_HBA+="    - host replication replicator ${c} scram-sha-256"$'\n'
  PATRONI_REPLICATION_HBA+="    - host postgres rewind ${c} scram-sha-256"$'\n'
done
export PATRONI_REPLICATION_HBA

umask 077
envsubst "$(printf '${%s} ' "${REQUIRED[@]}" PATRONI_REPLICATION_HBA)" \
  < /opt/patroni/patroni.yml.tpl > /etc/patroni/patroni.yml

# Data directory must be private for PostgreSQL.
mkdir -p "${PGDATA:-/var/lib/postgresql/data}/pgdata"
chmod 0700 "${PGDATA:-/var/lib/postgresql/data}/pgdata"

# pgBackRest TLS server (lets the repo host run backups against this node). Restarted if it dies;
# Patroni stays the foreground process so it receives Docker's stop signal directly.
if [[ -f /etc/pgbackrest/pgbackrest.conf ]]; then
  (
    while true; do
      pgbackrest server || true
      echo "pgbackrest server exited; restarting in 2s" >&2
      sleep 2
    done
  ) &
fi

exec patroni /etc/patroni/patroni.yml
