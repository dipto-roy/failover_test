#!/usr/bin/env bash
# P2 acceptance test: PgBouncer x3 + HAProxy routing on top of the P1 cluster.
# Needs a clean stack (no existing pgha volumes).
# Usage: scripts/verify-p2.sh [--keep]   (--keep leaves the cluster running)
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

RTO_LIMIT=30
KEEP=${1:-}
CLIENT=p2-client
WORK=$(mktemp -d)
WRITER_RUNNING=0
HAP_IP=172.28.0.40
PGB_IPS="172.28.0.31 172.28.0.32 172.28.0.33"

# Load only the secrets this test needs (never echo them; pass to docker by name).
APP_PASSWORD=$(grep -m1 '^APP_PASSWORD=' "$ROOT/.env" | cut -d= -f2-)
MIGRATOR_PASSWORD=$(grep -m1 '^MIGRATOR_PASSWORD=' "$ROOT/.env" | cut -d= -f2-)
POSTGRES_SUPERUSER_PASSWORD=$(grep -m1 '^POSTGRES_SUPERUSER_PASSWORD=' "$ROOT/.env" | cut -d= -f2-)
[[ -n $APP_PASSWORD && -n $MIGRATOR_PASSWORD && -n $POSTGRES_SUPERUSER_PASSWORD ]] || { echo "missing secrets in .env" >&2; exit 1; }
export APP_PASSWORD MIGRATOR_PASSWORD POSTGRES_SUPERUSER_PASSWORD

cleanup() {
  local rc=$?
  docker rm -f "$CLIENT" >/dev/null 2>&1 || true
  if (( rc != 0 || FAIL != 0 )); then
    echo "== diagnostics"
    dc exec -T pg1 patronictl -c "$PATRONI_CFG" list 2>&1 | tail -8 || true
    dc ps 2>&1 | tail -15 || true
    dc logs --tail 10 haproxy pgbouncer1 pgbouncer2 pgbouncer3 2>&1 | tail -40 || true
  fi
  [[ $KEEP == "--keep" ]] || dc down -v >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

if [[ -n $(docker volume ls -q --filter "name=^pgha_") ]]; then
  echo "refusing to run: existing pgha volumes found. Run 'docker compose down -v' first." >&2
  exit 2
fi

# ---- helpers ---------------------------------------------------------------
cluster_healthy() {
  [[ "$(json_query "len(m)==3 and sum(x['Role']=='Leader' for x in m)==1 and all(x['State'] in ('running','streaming') for x in m)")" == True ]]
}
# cl <user> <passvar> <port> <sql> : run psql from the client container through haproxy.
cl() {
  local user=$1 passvar=$2 port=$3 sql=$4
  docker exec -e "PGPASSWORD=${!passvar}" -e PGCONNECT_TIMEOUT=3 "$CLIENT" \
    psql -h haproxy -p "$port" -U "$user" -d appdb -Atq -v ON_ERROR_STOP=1 -c "$sql"
}
app()  { cl app APP_PASSWORD "$1" "$2"; }
mig()  { cl migrator MIGRATOR_PASSWORD "$1" "$2"; }
# node_of_ip : map a postgres container IP to its name
node_of_ip() { case $1 in 172.28.0.11) echo pg1;; 172.28.0.12) echo pg2;; 172.28.0.13) echo pg3;; *) echo "$1";; esac; }
served_by() { node_of_ip "$(app "$1" "SELECT inet_server_addr()" | cut -d/ -f1)"; }
in_recovery() { app "$1" "SELECT pg_is_in_recovery()"; }
leader_ip() { case $(leader_node) in pg1) echo 172.28.0.11;; pg2) echo 172.28.0.12;; pg3) echo 172.28.0.13;; esac; }
# stats_csv : HAProxy stats as CSV; hap_field <proxy> <server> <column>
hap_field() {
  dc exec -T haproxy wget -qO- 'http://127.0.0.1:7000/;csv' |
    python3 -I -c "
import csv,sys
rows=list(csv.reader(sys.stdin)); hdr=[h.lstrip('# ') for h in rows[0]]
for r in rows[1:]:
    d=dict(zip(hdr,r))
    if d['pxname']==sys.argv[1] and d['svname']==sys.argv[2]:
        print(d[sys.argv[3]]); break
else: sys.exit(1)" "$1" "$2" "$3"
}
hap_up() { [[ "$(hap_field "$1" "$2" status)" == UP* ]]; }
hap_down() { [[ "$(hap_field "$1" "$2" status)" == DOWN* ]]; }
write_ok() { app 5000 "INSERT INTO p2_probe(note) VALUES ('$1')" >/dev/null; }
primary_routes_to_leader() { [[ "$(served_by 5000)" == "$(leader_node)" ]]; }
pgb_config() { dc exec -T pgbouncer1 psql -h /run/pgbouncer -p 6432 -U pgbouncer -d pgbouncer -Atq -c "SHOW CONFIG"; }
config_is() { [[ "$(pgb_config | awk -F'|' -v k="$1" '$1==k{print $2}')" == "$2" ]]; }

# ---- bring up --------------------------------------------------------------
echo "== P2: bring up stack"
ensure_certs
dc up -d --build --wait --wait-timeout 300 >/dev/null 2>&1 || { echo "stack failed to start"; exit 1; }
wait_for 120 "cluster healthy" cluster_healthy || true
docker run -d --name "$CLIENT" --network pgha_ha --entrypoint sleep "$(dc config --images | grep pgbouncer | head -1)" infinity >/dev/null
check "all services healthy" test -z "$(dc ps --format '{{.Name}} {{.Health}}' | grep -v ' healthy$' | grep -v "^$" || true)"
check "cluster healthy (1 leader, 2 replicas)" cluster_healthy

echo "== P2: pgbouncer configuration (spec §5.2)"
while IFS='=' read -r key val; do
  check "pgbouncer $key = $val" config_is "$key" "$val"
done <<'CFG'
pool_mode=transaction
auth_type=scram-sha-256
auth_user=pgbouncer_auth
auth_query=SELECT * FROM pgbouncer.get_auth($1)
max_client_conn=1000
default_pool_size=25
min_pool_size=5
reserve_pool_size=5
server_check_query=select 1
max_prepared_statements=200
CFG
check "userlist.txt is not world-readable" test "$(dc exec -T pgbouncer1 stat -c %a /etc/pgbouncer/userlist.txt | tr -d '\r')" = 600
check "pgbouncer runs as non-root" test "$(dc exec -T pgbouncer1 id -u | tr -d '\r')" != 0

echo "== P2: auth through PgBouncer (auth_query)"
mig 5002 "CREATE TABLE IF NOT EXISTS p2_probe(id serial primary key, note text)" >/dev/null 2>&1 || true
check "migrator created p2_probe via :5002" mig 5002 "SELECT 1 FROM p2_probe LIMIT 1"
check "app logs in via :5000 (auth_query + SCRAM)" app 5000 "SELECT 1"
check "app can INSERT into migrator-owned table (default privileges)" write_ok first
# rejects <user> <password-var-or-literal> <port> <expected-error-regex>: login must fail WITH that error.
rejects() {
  local err
  if err=$(docker exec -e "PGPASSWORD=$2" -e PGCONNECT_TIMEOUT=3 "$CLIENT" psql -h haproxy -p "$3" -U "$1" -d appdb -Atq -c "SELECT 1" 2>&1); then
    echo "login unexpectedly succeeded"; return 1
  fi
  grep -Eiq "$4" <<<"$err" || { echo "failed with unexpected error: $err"; return 1; }
}
bad_pw() { rejects app wrong 5000 'authentication failed|password'; }
check "wrong password rejected" bad_pw
check "superuser cannot log in through PgBouncer" rejects postgres "$POSTGRES_SUPERUSER_PASSWORD" 5000 'authentication failed|not allowed|no such user|password'
check "migrator cannot log in through the pooler on :5000 (direct :5002 only)" rejects migrator "$MIGRATOR_PASSWORD" 5000 'authentication failed|not allowed|no such user|password'
check "migrator cannot log in through the pooler on :5001" rejects migrator "$MIGRATOR_PASSWORD" 5001 'authentication failed|not allowed|no such user|password'
check "app has statement_timeout=30s through the pooler" test "$(app 5000 'SHOW statement_timeout')" = 30s

echo "== P2: routing (spec §5.1)"
LEADER=$(leader_node)
check ":5000 -> leader ($LEADER), writable" test "$(served_by 5000)" = "$LEADER" -a "$(in_recovery 5000)" = f
check ":5000 goes through PgBouncer (client addr is a pgbouncer)" \
  bash -c "[[ ' $PGB_IPS ' == *\" \$(docker exec -e PGPASSWORD=\$APP_PASSWORD $CLIENT psql -h haproxy -p 5000 -U app -d appdb -Atq -c 'SELECT inet_client_addr()' | cut -d/ -f1) \"* ]]"
check ":5002 -> leader directly (client addr is haproxy, not a pgbouncer)" \
  test "$(mig 5002 'SELECT inet_client_addr()' | cut -d/ -f1)" = "$HAP_IP"
check ":5002 -> leader ($LEADER)" test "$(node_of_ip "$(mig 5002 'SELECT inet_server_addr()' | cut -d/ -f1)")" = "$LEADER"
check ":5001 -> replica (in recovery)" test "$(in_recovery 5001)" = t
# spread: open 8 concurrent sessions on :5001 so leastconn must use every healthy replica.
spread() {
  local i; for i in $(seq 1 8); do app 5001 "SELECT pg_sleep(1)" >/dev/null 2>&1 & done; wait
}
sessions_total() { hap_field be_replicas "$1" stot; }
seen_replicas() { spread; local n; for n in pg1 pg2 pg3; do [[ $(sessions_total $n) -gt 0 ]] && echo -n "$n "; done; }
REPLICAS=$(json_query "' '.join(sorted(x['Member'] for x in m if x['Role']!='Leader'))")
check ":5001 never hits the leader and reaches both replicas" test "$(seen_replicas)" = "$REPLICAS "
check "leader has zero sessions in be_replicas" test "$(sessions_total "$LEADER")" = 0
ro_write_rejected() {
  local err
  err=$(app 5001 "INSERT INTO p2_probe(note) VALUES ('should-fail')" 2>&1) && { echo "write succeeded on :5001"; return 1; }
  grep -qi 'read-only transaction' <<<"$err" || { echo "unexpected error: $err"; return 1; }
}
check ":5001 rejects writes (read-only replica)" ro_write_rejected
check "HAProxy sees exactly 1 UP server on :5000 backend" test "$(for n in pg1 pg2 pg3; do hap_field primary $n status; done | grep -c '^UP')" = 1
check "HAProxy sees 2 UP servers in be_replicas" test "$(for n in pg1 pg2 pg3; do hap_field be_replicas $n status; done | grep -c '^UP')" = 2
# Pooler health endpoint (:8009): HAProxy's single health check per pooled server.
# 200 only when the pooler answers AND Patroni reports the requested role for its node.
pooler_http() { docker exec "$CLIENT" wget -q -S -O /dev/null --header 'Connection: close' "http://$1:8009$2" 2>&1 | awk '/HTTP\//{print $2; exit}'; }
LEADER_N=${LEADER#pg}
check "pooler$LEADER_N /primary -> 200 (leader's pooler)" test "$(pooler_http pgbouncer$LEADER_N /primary)" = 200
OTHER_N=$(( LEADER_N % 3 + 1 ))
check "pooler$OTHER_N /primary -> 503 (replica's pooler)" test "$(pooler_http pgbouncer$OTHER_N /primary)" = 503
check "pooler$OTHER_N /replica?lag=1MB -> 200" test "$(pooler_http pgbouncer$OTHER_N '/replica?lag=1MB')" = 200
check "pooler health endpoint rejects unknown paths (400)" test "$(pooler_http pgbouncer$OTHER_N '/config')" = 400

echo "== P2: planned switchover flips :5000"
CANDIDATE=$(json_query "next(x['Member'] for x in m if x['Role']!='Leader')")
dc exec -T "$LEADER" patronictl -c "$PATRONI_CFG" switchover --leader "$LEADER" --candidate "$CANDIDATE" --force >/dev/null 2>&1 || true
flipped() { [[ "$(leader_node)" == "$CANDIDATE" ]] && primary_routes_to_leader; }
check ":5000 now routes to $CANDIDATE" wait_for 40 "flip after switchover" flipped
check "writes work through :5000 after switchover" wait_for 20 "write" write_ok after-switchover
check "cluster healthy after switchover" wait_for 60 "healthy" cluster_healthy
LEADER=$(leader_node)
replicas_up_2() { [[ "$(for n in pg1 pg2 pg3; do hap_field be_replicas "$n" status; done | grep -c '^UP')" == 2 ]]; }
check "be_replicas back to 2 UP servers after switchover" wait_for 60 "2 replicas UP" replicas_up_2
never_leader_on_5001() { local i; for i in $(seq 1 10); do [[ "$(served_by 5001)" != "$LEADER" ]] || return 1; done; }
check ":5001 never hits the new leader ($LEADER)" never_leader_on_5001

echo "== P2: dead or wedged pooler on the leader is routed around (Patroni still healthy)"
LEADER_NUM=${LEADER#pg}
down_refused() {
  local err
  err=$(app 5000 "SELECT 1" 2>&1) && { echo "connection unexpectedly worked"; return 1; }
  grep -Eiq 'server closed|connection (refused|to server)|could not connect|no server available|timeout' <<<"$err" || { echo "unexpected error: $err"; return 1; }
}
dc stop "pgbouncer$LEADER_NUM" >/dev/null 2>&1
check "HAProxy marks $LEADER DOWN on :5000 (pooler stopped)" wait_for 20 "pooler down" hap_down primary "$LEADER"
check "Patroni still reports $LEADER as leader (no failover)" test "$(leader_node)" = "$LEADER"
check ":5000 refuses connections while the leader's pooler is down" down_refused
check ":5002 (direct) still works" mig 5002 "SELECT 1"
dc start "pgbouncer$LEADER_NUM" >/dev/null 2>&1
check "HAProxy marks $LEADER UP again after pooler returns" wait_for 40 "pooler up" hap_up primary "$LEADER"
check ":5000 works again" wait_for 20 "5000" app 5000 "SELECT 1"
# Wedged: PgBouncer process frozen but the container (and health listener) alive.
dc exec -T "pgbouncer$LEADER_NUM" sh -c 'kill -STOP $(pidof pgbouncer)' >/dev/null 2>&1
check "HAProxy marks $LEADER DOWN when PgBouncer is frozen" wait_for 25 "wedged down" hap_down primary "$LEADER"
dc exec -T "pgbouncer$LEADER_NUM" sh -c 'kill -CONT $(pidof pgbouncer)' >/dev/null 2>&1
check "HAProxy marks $LEADER UP when PgBouncer resumes" wait_for 40 "wedged up" hap_up primary "$LEADER"

echo "== P2: failover under continuous writes through :5000 (docker kill $LEADER)"
OLD_LEADER=$LEADER
docker exec "$CLIENT" sh -c 'rm -f /tmp/acked /tmp/stop; : > /tmp/acked'
docker exec -d -e "PGPASSWORD=$APP_PASSWORD" -e PGCONNECT_TIMEOUT=3 "$CLIENT" sh -c '
  i=0
  while [ ! -e /tmp/stop ]; do
    i=$((i+1))
    timeout 8 psql -h haproxy -p 5000 -U app -d appdb -Atq -v ON_ERROR_STOP=1 \
      -c "INSERT INTO p2_probe(note) VALUES ('"'"'f$i'"'"')" >/dev/null 2>&1 && echo "f$i $(date +%s)" >> /tmp/acked
  done'
WRITER_RUNNING=1
sleep 4
T0=$SECONDS
KILL_TS=$(date +%s)
dc kill "$OLD_LEADER" >/dev/null 2>&1
new_primary_ok() { local l; l=$(leader_node) || return 1; [[ -n $l && $l != "$OLD_LEADER" ]] && write_ok "post-kill"; }
wait_for "$RTO_LIMIT" "writable via :5000 on new leader" new_primary_ok || true
RTO=$((SECONDS - T0))
sleep 5
docker exec "$CLIENT" touch /tmp/stop
sleep 9
docker cp "$CLIENT:/tmp/acked" "$WORK/acked" >/dev/null
NEW_LEADER=$(leader_node || true)
check "new leader elected (was $OLD_LEADER, now ${NEW_LEADER:-none})" test -n "${NEW_LEADER:-}" -a "${NEW_LEADER:-}" != "$OLD_LEADER"
check "RTO through HAProxy :5000 = ${RTO}s <= ${RTO_LIMIT}s" test "$RTO" -le "$RTO_LIMIT"
check ":5000 routes to the new leader" primary_routes_to_leader
ACKED=$(wc -l < "$WORK/acked")
echo "  info  writer acknowledged $ACKED writes across the failover"
PRE=$(awk -v t="$KILL_TS" '$2<=t' "$WORK/acked" | wc -l)
POST=$(awk -v t="$KILL_TS" '$2>t+2' "$WORK/acked" | wc -l)
echo "  info  acks before kill: $PRE, acks >2s after kill: $POST"
check "writer acknowledged >=10 writes before the kill" test "$PRE" -ge 10
check "writer acknowledged >=10 writes after the failover (via :5000)" test "$POST" -ge 10
cut -d' ' -f1 "$WORK/acked" | sort > "$WORK/acked.sorted"
mig 5002 "SELECT note FROM p2_probe WHERE note LIKE 'f%'" | sort > "$WORK/present"
check "RPO=0: every write acknowledged via :5000 exists on new leader" test -z "$(comm -23 "$WORK/acked.sorted" "$WORK/present")"
check "killed leader's server is DOWN in HAProxy" hap_down primary "$OLD_LEADER"
check ":5001 serves from the surviving replica" test "$(in_recovery 5001)" = t -a "$(served_by 5001)" != "$NEW_LEADER" -a "$(served_by 5001)" != "$OLD_LEADER"

echo "== P2: old leader rejoins, read pool recovers"
dc start "$OLD_LEADER" >/dev/null 2>&1
rejoined() { [[ "$(json_query "any(x['Member']=='$OLD_LEADER' and x['State']=='streaming' for x in m)")" == True ]]; }
wait_for 90 "$OLD_LEADER streaming" rejoined || true
check "$OLD_LEADER rejoined as streaming replica" rejoined
check "HAProxy returns $OLD_LEADER to be_replicas" wait_for 40 "replica UP" hap_up be_replicas "$OLD_LEADER"
spread_again() { spread; [[ $(sessions_total "$OLD_LEADER") -gt 0 ]]; }
check ":5001 uses the rejoined $OLD_LEADER again" wait_for 40 "old leader serves reads" spread_again

echo "== P2: HAProxy operability"
check "stats page serves on 127.0.0.1:7000" test "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:7000/)" = 200
check "prometheus /metrics exposes haproxy_server_status" bash -c "curl -s http://127.0.0.1:7000/metrics | grep -q '^haproxy_server_status'"
check "published ports bind to loopback only" bash -c "! ss -ltn | grep -E ':(5000|5001|5002|7000)\b' | grep -vE '127\.0\.0\.1|\[::1\]'"

summary
