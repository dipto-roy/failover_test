#!/usr/bin/env bash
# P3 acceptance test: NestJS reference app (migrate + api) on top of the P1/P2 cluster.
# Needs a clean stack (no existing pgha volumes). The unit/integration/e2e suites run separately:
#   (cd api && npm run test:all)
# Usage: scripts/verify-p3.sh [--keep]   (--keep leaves the cluster running)
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

KEEP=${1:-}
API_PORT=$(grep -m1 '^API_PORT=' "$ROOT/.env" | cut -d= -f2-); API=http://127.0.0.1:${API_PORT:-3290}
WORK=$(mktemp -d)
WRITER_PID=""
export COMPOSE_PROFILES=app

cleanup() {
  local rc=$?
  [[ -n $WRITER_PID ]] && kill "$WRITER_PID" 2>/dev/null || true
  if (( rc != 0 || FAIL != 0 )); then
    echo "== diagnostics"
    dc exec -T pg1 patronictl -c "$PATRONI_CFG" list 2>&1 | tail -8 || true
    dc ps -a 2>&1 | tail -20 || true
    dc logs --tail 20 migrate api 2>&1 | tail -50 || true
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
status_of() { curl -s -o /dev/null -w '%{http_code}' --max-time 40 "$@"; }
post_order() { # <key> <customer> <amount> -> prints "<http_code> <body>"
  curl -s -w ' %{http_code}' --max-time 40 -X POST "$API/orders" -H 'content-type: application/json' \
    -d "{\"idempotencyKey\":\"$1\",\"customerId\":\"$2\",\"amountCents\":$3}"
}
code_of() { awk '{print $NF}' <<<"$1"; }
id_of()   { python3 -I -c "import json,sys; print(json.loads(sys.argv[1].rsplit(' ',1)[0])['id'])" "$1"; }
sql_leader() { psql_on "$(leader_node)" -d appdb "$@"; }
api_ready() { [[ "$(status_of "$API/health/ready")" == 200 ]]; }
api_live()  { [[ "$(status_of "$API/health/live")" == 200 ]]; }
key_count() { sql_leader -c "SELECT count(*) FROM orders WHERE idempotency_key LIKE '$1%'"; }

# ---- bring up --------------------------------------------------------------
echo "== P3: bring up stack (database tier, then migrate + api)"
ensure_certs
COMPOSE_PROFILES= dc up -d --build --wait --wait-timeout 300 >/dev/null 2>&1 || { echo "database tier failed to start"; exit 1; }
wait_for 120 "cluster healthy" cluster_healthy || true
dc up -d --build api >/dev/null 2>&1 || { echo "api failed to start"; exit 1; }
wait_for 120 "api live" api_live || true
check "cluster healthy (1 leader, 2 replicas)" cluster_healthy
check "migrate completed with exit 0" test "$(docker inspect -f '{{.State.ExitCode}} {{.State.Status}}' migrate)" = "0 exited"
api_healthy() { [[ "$(docker inspect -f '{{.State.Health.Status}}' api)" == healthy ]]; }
check "api container healthy (<=60 s)" wait_for 60 "api healthy" api_healthy

echo "== P3: schema and privileges (spec §9.1)"
check "orders table exists, owned by migrator" test "$(sql_leader -c "SELECT tableowner FROM pg_tables WHERE tablename='orders'")" = migrator
check "app role has DML but no DDL on orders" test "$(sql_leader -c "SELECT has_table_privilege('app','orders','INSERT') AND has_table_privilege('app','orders','SELECT') AND NOT has_table_privilege('app','orders','TRUNCATE') AND NOT has_schema_privilege('app','public','CREATE')")" = t
check "unique idempotency constraint present" test "$(sql_leader -c "SELECT count(*) FROM pg_constraint WHERE conname='orders_idempotency_key_key' AND contype='u'")" = 1
check "api is not running as root" test "$(docker exec api id -u)" != 0

echo "== P3: API behaviour through HAProxy/PgBouncer"
check "GET /health/ready = 200" api_ready
check "GET /metrics exposes db_tx_retries_total" bash -c "curl -s --max-time 5 '$API/metrics' | grep -q '^# TYPE db_tx_retries_total counter'"
KEY="p3-basic-$RANDOM$RANDOM"
R1=$(post_order "$KEY" cust-1 1500); R2=$(post_order "$KEY" cust-1 1500); R3=$(post_order "$KEY" cust-1 9999)
check "POST /orders creates (201)" test "$(code_of "$R1")" = 201
check "idempotent replay returns 200 with the same id" test "$(code_of "$R2") $(id_of "$R2")" = "200 $(id_of "$R1")"
check "same key + different payload = 409" test "$(code_of "$R3")" = 409
check "exactly one row for the key" test "$(key_count "$KEY")" = 1
check "strong read (primary) sees the write immediately" test "$(status_of "$API/orders/$(id_of "$R1")?consistency=strong")" = 200
check_replica_read() { [[ "$(status_of "$API/orders/$(id_of "$R1")")" == 200 ]]; }
check "replica read converges (<=10 s)" wait_for 10 "replica read" check_replica_read
check "invalid body rejected (400)" test "$(post_order short c 5 | awk '{print $NF}')" = 400
check "unknown order = 404" test "$(status_of "$API/orders/00000000-0000-4000-8000-000000000000?consistency=strong")" = 404

echo "== P3: failover under API load (writes retry inside the 30 s budget, RPO=0)"
PREFIX="p3-fo-$RANDOM$RANDOM"
(
  i=0
  while :; do
    i=$((i + 1)); k="$PREFIX-$i"; t0=$(date +%s.%N)
    out=$(post_order "$k" cust-fo $((i + 100)) 2>/dev/null) || out="000"
    t1=$(date +%s.%N)
    printf '%s %s %s\n' "$k" "$(code_of "$out")" "$(python3 -I -c "print(round($t1-$t0,2))")" >>"$WORK/writes.log"
    sleep 0.1
  done
) &
WRITER_PID=$!
acks() { awk '$2==200||$2==201' "$WORK/writes.log" 2>/dev/null | wc -l; }
wait_acks() { (( $(acks) >= $1 )); }
wait_for 60 ">=15 acked writes before kill" wait_acks 15 || true
OLD_LEADER=$(leader_node)
BEFORE_KILL=$(acks)
KILL_AT=$SECONDS
docker kill "$OLD_LEADER" >/dev/null
new_leader() { local l; l=$(leader_node); [[ -n $l && $l != "$OLD_LEADER" ]]; }
wait_for 60 "new leader elected" new_leader || true
RTO=$((SECONDS - KILL_AT))
NEW_LEADER=$(leader_node)
wait_post_acks() { (( $(acks) >= BEFORE_KILL + 15 )); }
wait_for 60 ">=15 more acked writes after failover" wait_post_acks || true
kill "$WRITER_PID" 2>/dev/null || true; wait "$WRITER_PID" 2>/dev/null || true; WRITER_PID=""
echo "    old leader $OLD_LEADER -> new leader ${NEW_LEADER:-none}; leader change after ${RTO}s; acked before kill: $BEFORE_KILL, total: $(acks)"
check "new leader differs from killed one" test -n "$NEW_LEADER" -a "$NEW_LEADER" != "$OLD_LEADER"
check "failover within RTO (<=30 s)" test "$RTO" -le 30
check "writes acked after failover" test "$(acks)" -ge $((BEFORE_KILL + 15))
bad=$(awk '$2!=200 && $2!=201' "$WORK/writes.log" | wc -l)
check "no client-visible write errors (all retried inside the API)" test "$bad" -eq 0
slowest=$(awk '{ if ($3>m) m=$3 } END { print m+0 }' "$WORK/writes.log")
echo "    slowest request: ${slowest}s"
check "slowest request stayed under the 30 s retry budget + margin" python3 -I -c "import sys; sys.exit(0 if float('$slowest') < 35 else 1)"
# RPO = 0: every 2xx key is on the new leader
awk '$2==200||$2==201 {print $1}' "$WORK/writes.log" | sort -u >"$WORK/acked.txt"
sql_leader -c "SELECT idempotency_key FROM orders WHERE idempotency_key LIKE '$PREFIX-%'" | sort -u >"$WORK/present.txt"
check "RPO=0: every acked write exists on the new leader" test -z "$(comm -23 "$WORK/acked.txt" "$WORK/present.txt")"
check "no duplicate rows (idempotency)" test "$(sql_leader -c "SELECT count(*) - count(DISTINCT idempotency_key) FROM orders WHERE idempotency_key LIKE '$PREFIX-%'")" = 0
check "api container never restarted" test "$(docker inspect -f '{{.RestartCount}}' api)" = 0
check "api liveness unaffected" api_live
check "api readiness recovers (<=30 s)" wait_for 30 "ready" api_ready
check "db_tx metrics recorded retries during failover" bash -c "curl -s --max-time 5 '$API/metrics' | grep -qE '^db_tx_retries_total\{code=\"[^\"]+\"\} [1-9]'"

echo "== P3: old leader rejoins"
dc start "$OLD_LEADER" >/dev/null 2>&1 || true
check "cluster heals to 1 leader + 2 replicas (<=120 s)" wait_for 120 "cluster healthy" cluster_healthy

summary
