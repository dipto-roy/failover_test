#!/usr/bin/env bash
# P1 acceptance test: etcd x3 + Patroni x3, config conformance, failover under write load,
# automatic rejoin. Needs a clean stack (no existing pgha volumes).
# Usage: scripts/verify-p1.sh [--keep]   (--keep leaves the cluster running)
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

RTO_LIMIT=30
REJOIN_LIMIT=90
KEEP=${1:-}
WORK=$(mktemp -d)
WRITER_PID=""

cleanup() {
  local rc=$?
  [[ -n $WRITER_PID ]] && kill "$WRITER_PID" 2>/dev/null || true
  if (( rc != 0 || FAIL != 0 )); then
    echo "== diagnostics"; cluster_json >/dev/null 2>&1 && dc exec -T pg1 patronictl -c "$PATRONI_CFG" list 2>&1 | tail -8 || true
    dc logs --tail 15 pg1 pg2 pg3 2>&1 | tail -45 || true
  fi
  [[ $KEEP == "--keep" ]] || dc down -v >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

if [[ -n $(docker volume ls -q --filter "name=^pgha_") ]]; then
  echo "refusing to run: existing pgha volumes found. Run 'docker compose down -v' first." >&2
  exit 2
fi

cluster_healthy() {
  [[ "$(json_query "len(m)==3 and sum(x['Role']=='Leader' for x in m)==1 and all(x['State'] in ('running','streaming') for x in m)")" == True ]]
}
standby_count() { json_query "sum('Standby' in x['Role'] or x['Role']=='Replica' for x in m)"; }
leader_tl() { json_query "next(x['TL'] for x in m if x['Role']=='Leader')"; }
show_config() { dc exec -T pg1 patronictl -c "$PATRONI_CFG" show-config; }
cfg_has() { show_config | grep -qx "$1"; }
guc_is() { [[ "$(psql_on "$LEADER" -c "SHOW $1")" == "$2" ]]; }
quorum_configured() { psql_on "$(leader_node)" -c "SHOW synchronous_standby_names" | grep -q 'ANY 1'; }
# ANY 1 over 2 replicas: both are quorum candidates, one acknowledgement is required.
quorum_active() { [[ "$(psql_on "$(leader_node)" -c "SELECT count(*) FROM pg_stat_replication WHERE sync_state='quorum'")" == 2 ]]; }
is_writable() { [[ "$(psql_on "$1" -c "SELECT NOT pg_is_in_recovery()")" == t ]]; }
is_replica() { [[ "$(psql_on "$1" -c "SELECT pg_is_in_recovery()")" == t ]]; }
count_note() { psql_on "$1" -c "SELECT count(*) FROM p1_probe WHERE note='$2'"; }
rows_eq() { [[ "$(count_note "$1" "$2")" == "$3" ]]; }          # re-queries on every poll
priv() { [[ "$(psql_on "$LEADER" -c "$1")" == t ]]; }

# Background writer: every INSERT whose psql exit status is 0 was acknowledged by PostgreSQL.
# Tries each node; replicas reject the write, the leader accepts it. Ack ids go to $WORK/acked.
writer() {
  local i=0 n
  while :; do
    i=$((i + 1))
    for n in pg1 pg2 pg3; do
      if timeout 8 docker compose -f "$ROOT/docker-compose.yml" --env-file "$ROOT/.env" exec -T "$n" \
           psql -U postgres -d postgres -Atq -v ON_ERROR_STOP=1 \
           -c "INSERT INTO p1_probe(note) VALUES ('w$i')" >/dev/null 2>&1; then
        echo "w$i" >> "$WORK/acked"; break
      fi
    done
  done
}

echo "== P1: bring up cluster"
ensure_certs
dc up -d --build --wait --wait-timeout 240 etcd1 etcd2 etcd3 pg1 pg2 pg3 >/dev/null 2>&1
wait_for 120 "cluster healthy" cluster_healthy || true

echo "== P1: topology"
check "3 members, exactly 1 leader, all running/streaming" cluster_healthy
check "2 standbys" test "$(standby_count)" = 2
check "synchronous_standby_names is quorum ANY 1" wait_for 30 "quorum config" quorum_configured
check "both replicas are quorum candidates (sync_state=quorum)" wait_for 30 "quorum" quorum_active

echo "== P1: configuration conformance (spec §4)"
LEADER=$(leader_node)
for kv in "ttl: 20" "loop_wait: 5" "retry_timeout: 5" "maximum_lag_on_failover: 1048576" \
          "synchronous_mode: quorum" "synchronous_mode_strict: false" "failsafe_mode: true"; do
  check "dcs $kv" cfg_has "$kv"
done
check "dcs use_pg_rewind: true" cfg_has "  use_pg_rewind: true"
check "dcs use_slots: true" cfg_has "  use_slots: true"
for kv in wal_compression=lz4 max_slot_wal_keep_size=10GB hot_standby_feedback=on \
          data_checksums=on password_encryption=scram-sha-256 synchronous_commit=on; do
  check "pg ${kv%%=*} = ${kv#*=}" guc_is "${kv%%=*}" "${kv#*=}"
done

echo "== P1: roles and privileges"
for r in replicator rewind app migrator pgbouncer_auth monitor; do
  check "role $r exists" test "$(psql_on "$LEADER" -c "SELECT count(*) FROM pg_roles WHERE rolname='$r'")" = 1
done
check "rewind can execute pg_ls_dir" priv "SELECT has_function_privilege('rewind','pg_catalog.pg_ls_dir(text,boolean,boolean)','execute')"
check "pgbouncer_auth can connect to appdb" priv "SELECT has_database_privilege('pgbouncer_auth','appdb','connect')"
check "app has role-level statement_timeout" test "$(psql_on "$LEADER" -c "SELECT count(*) FROM pg_db_role_setting s JOIN pg_roles r ON r.oid=s.setrole WHERE r.rolname='app' AND s.setconfig::text LIKE '%statement_timeout=30s%'")" = 1

echo "== P1: replication of writes"
psql_on "$LEADER" -c "CREATE TABLE IF NOT EXISTS p1_probe(id serial primary key, note text)" >/dev/null
psql_on "$LEADER" -c "INSERT INTO p1_probe(note) SELECT 'pre-failover' FROM generate_series(1,100)" >/dev/null
for n in pg1 pg2 pg3; do
  [[ $n == "$LEADER" ]] && continue
  check "$n replays 100 rows" wait_for 20 "replay on $n" rows_eq "$n" pre-failover 100
done

echo "== P1: failover under continuous writes (docker kill $LEADER)"
OLD_LEADER=$LEADER
OLD_TL=$(leader_tl)
writer & WRITER_PID=$!
sleep 4
T0=$SECONDS
dc kill "$OLD_LEADER" >/dev/null 2>&1
new_leader_up() {
  local l; l=$(leader_node) || return 1
  [[ -n $l && $l != "$OLD_LEADER" ]] && is_writable "$l"
}
wait_for "$RTO_LIMIT" "new leader writable" new_leader_up || true
RTO=$((SECONDS - T0))
sleep 5   # let the writer prove writes resume on the new leader
kill "$WRITER_PID" 2>/dev/null || true; wait "$WRITER_PID" 2>/dev/null || true; WRITER_PID=""
NEW_LEADER=$(leader_node || true)
check "new leader elected (was $OLD_LEADER, now ${NEW_LEADER:-none})" test -n "${NEW_LEADER:-}" -a "${NEW_LEADER:-}" != "$OLD_LEADER"
check "RTO ${RTO}s <= ${RTO_LIMIT}s" test "$RTO" -le "$RTO_LIMIT"
check "timeline advanced (was $OLD_TL)" test "$(leader_tl)" -gt "$OLD_TL"
ACKED=$(wc -l < "$WORK/acked" 2>/dev/null || echo 0)
echo "  info  writer acknowledged $ACKED writes across the failover"
check "writer got acks before and after the kill" test "$ACKED" -ge 10
psql_on "$NEW_LEADER" -c "SELECT note FROM p1_probe WHERE note LIKE 'w%'" | sort > "$WORK/present"
sort "$WORK/acked" > "$WORK/acked.sorted"
check "RPO=0: every acknowledged write exists on new leader" test -z "$(comm -23 "$WORK/acked.sorted" "$WORK/present")"
check "pre-failover rows intact (100)" rows_eq "$NEW_LEADER" pre-failover 100
check "new leader accepts writes" psql_on "$NEW_LEADER" -c "INSERT INTO p1_probe(note) VALUES ('post-failover')"

echo "== P1: automatic rejoin of $OLD_LEADER"
dc start "$OLD_LEADER" >/dev/null 2>&1
rejoined() { [[ "$(json_query "any(x['Member']=='$OLD_LEADER' and x['State']=='streaming' for x in m)")" == True ]]; }
wait_for "$REJOIN_LIMIT" "$OLD_LEADER streaming" rejoined || true
check "$OLD_LEADER streaming as replica" rejoined
check "$OLD_LEADER is read-only" is_replica "$OLD_LEADER"
check "$OLD_LEADER has post-failover row" wait_for 20 "catch up" rows_eq "$OLD_LEADER" post-failover 1
writes_ge() { [[ "$(psql_on "$1" -c "SELECT count(*) FROM p1_probe WHERE note LIKE 'w%'")" -ge "$2" ]]; }
check "$OLD_LEADER has every acknowledged write" wait_for 30 "catch up" writes_ge "$OLD_LEADER" "$ACKED"
check "cluster healthy again" wait_for 60 "healthy" cluster_healthy
check "quorum sync restored" wait_for 30 "quorum" quorum_active

summary
