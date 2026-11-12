#!/bin/sh
# HTTP health endpoint for HAProxy, served on :8009 (one invocation per connection via socat).
#   GET|OPTIONS|HEAD /primary | /replica | /replica?lag=<n><unit>
# 200 only if (a) PgBouncer answers on its own socket AND (b) Patroni on the local node
# returns 200 for the same path. Anything else -> 503. HAProxy therefore routes to a node
# only when both its pooler and its Patroni role are healthy; a dead pooler container
# (connection refused/timeout) or a frozen PgBouncer (probe times out) both take it out.
reply() { printf 'HTTP/1.0 %s\r\nConnection: close\r\nContent-Length: 0\r\n\r\n' "$1"; exit 0; }

read -r method path proto || reply "400 Bad Request"
# Drain request headers (bounded) so the client never sees a reset.
i=0
while [ $i -lt 32 ] && read -r line; do
  [ -z "${line%$(printf '\r')}" ] && break
  i=$((i + 1))
done

case $method in GET|OPTIONS|HEAD) ;; *) reply "405 Method Not Allowed" ;; esac
# Strict allow-list: the path is passed to curl, never to a shell.
printf '%s' "$path" | grep -Eq '^/(primary|replica)(\?lag=[0-9]+[A-Za-z]{0,2})?$' || reply "400 Bad Request"

pg_isready -q -h /run/pgbouncer -p 6432 -d pgbouncer -U pgbouncer -t 1 || reply "503 Service Unavailable"

code=$(curl -s -o /dev/null -m 1 -X "$method" -w '%{http_code}' "http://${UPSTREAM_HOST}:${PATRONI_PORT:-8008}${path}") || code=000
[ "$code" = 200 ] && reply "200 OK"
reply "503 Service Unavailable"
