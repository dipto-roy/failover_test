#!/bin/sh
# Render config from environment, start the HAProxy agent, then run PgBouncer in the foreground.
set -eu

require() {
  eval "val=\${$1:-}"
  [ -n "$val" ] || { echo "entrypoint: required variable $1 is not set" >&2; exit 1; }
}
require_int() {
  require "$1"
  case $val in *[!0-9]*) echo "entrypoint: $1 must be a positive integer, got '$val'" >&2; exit 1;; esac
}

require UPSTREAM_HOST
export UPSTREAM_HOST
require PGBOUNCER_AUTH_PASSWORD
require MONITOR_PASSWORD
for v in UPSTREAM_PORT PGB_MAX_CLIENT_CONN PGB_DEFAULT_POOL_SIZE PGB_MIN_POOL_SIZE \
         PGB_RESERVE_POOL_SIZE PGB_MAX_PREPARED_STATEMENTS; do
  require_int "$v"
done
for v in PGB_MAX_CLIENT_CONN PGB_DEFAULT_POOL_SIZE; do
  eval "val=\${$v}"
  [ "$val" -ge 1 ] || { echo "entrypoint: $v must be >= 1" >&2; exit 1; }
done
# userlist.txt is quote-delimited: refuse values that would break out of the field.
for v in PGBOUNCER_AUTH_PASSWORD MONITOR_PASSWORD; do
  eval "val=\${$v}"
  case $val in *\"*|*[![:print:]]*) echo "entrypoint: $v contains unsupported characters" >&2; exit 1;; esac
done

umask 077
envsubst < /opt/pgbouncer/pgbouncer.ini.tpl > /etc/pgbouncer/pgbouncer.ini
# Stored credentials: the auth_user, and `monitor` (stats_users: read-only SHOW commands for the
# exporter). App users are resolved via auth_query.
printf '"pgbouncer_auth" "%s"\n"monitor" "%s"\n' "$PGBOUNCER_AUTH_PASSWORD" "$MONITOR_PASSWORD" > /etc/pgbouncer/userlist.txt
unset PGBOUNCER_AUTH_PASSWORD MONITOR_PASSWORD

# Health endpoint for HAProxy. If the listener dies the container healthcheck fails.
# max-children + per-connection deadline: idle or slow clients cannot exhaust the container.
socat TCP-LISTEN:8009,fork,reuseaddr,max-children=16 EXEC:"timeout 4 /opt/pgbouncer/health.sh" &

exec pgbouncer /etc/pgbouncer/pgbouncer.ini
