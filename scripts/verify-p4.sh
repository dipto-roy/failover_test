#!/usr/bin/env bash
# P4 acceptance test: pgBackRest repo + schedule + replica rebuild from repo + PITR drill.
# Needs a clean stack (no existing pgha volumes).
# Usage: scripts/verify-p4.sh [--keep]   (--keep leaves the cluster running)
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

KEEP=${1:-}
RTO_LIMIT=30

cleanup() {
  local rc=$?
  if (( rc != 0 || FAIL != 0 )); then
    echo "== diagnostics"
    dc exec -T pg1 patronictl -c "$PATRONI_CFG" list 2>&1 | tail -8 || true
    dc ps -a 2>&1 | tail -15 || true
    dc logs --tail 40 backup 2>&1 | tail -60 || true
  fi
  [[ $KEEP == "--keep" ]] || dc down -v >/dev/null 2>&1 || true
}
trap cleanup EXIT

if [[ -n $(docker volume ls -q --filter "name=^pgha_") ]]; then
  echo "refusing to run: existing pgha volumes found. Run 'docker compose down -v' first." >&2
  exit 2
fi

# ---- helpers ---------------------------------------------------------------
bb() { dc exec -T backup pgbackrest --stanza=main "$@"; }
info_json() { bb info --output=json; }
# jq-free JSON probe over `info --output=json`: expression over `s` (the main stanza dict)
info_q() {
  local json; json=$(info_json) || return 1
  python3 -I -c "import json,sys; s=json.loads(sys.argv[1])[0]; print($1)" "$json"
}
cluster_healthy() {
  [[ "$(json_query "len(m)==3 and sum(x['Role']=='Leader' for x in m)==1 and all(x['State'] in ('running','streaming') for x in m)")" == True ]]
}
guc_is() { [[ "$(psql_on "$(leader_node)" -c "SHOW $1")" == "$2" ]]; }
replica_node() { json_query "next(x['Member'] for x in m if x['Role']!='Leader')"; }
# Patroni blanks restore_command on the primary, so check it where it applies.
replica_guc_is() { [[ "$(psql_on "$(replica_node)" -c "SHOW $1")" == "$2" ]]; }
cfg_has() { dc exec -T pg1 patronictl -c "$PATRONI_CFG" show-config | grep -qxF -- "$1"; }
backup_count() { info_q "len(s['backup'])"; }
archived_ok() {
  [[ "$(psql_on "$(leader_node)" -c "SELECT archived_count > 0 AND (last_failed_time IS NULL OR last_archived_time > last_failed_time) FROM pg_stat_archiver")" == t ]]
}
is_writable() { [[ "$(psql_on "$1" -c "SELECT pg_is_in_recovery()")" == f ]]; }
rows_eq() { [[ "$(psql_on "$1" -d postgres -c "SELECT count(*) FROM p4_probe")" == "$2" ]]; }
repo_has_history() { dc exec -T backup sh -c 'ls /var/lib/pgbackrest/archive/main/*/*.history' 2>/dev/null | grep -q history; }
archived_count() { psql_on "$(leader_node)" -c "SELECT archived_count FROM pg_stat_archiver"; }
archive_advances() {
  ARCH_BEFORE=$(archived_count)
  psql_on "$(leader_node)" -c "SELECT pg_switch_wal()" >/dev/null
  archive_grew() { [[ "$(archived_count)" -gt "$ARCH_BEFORE" ]]; }
  wait_for 60 "archived_count to grow" archive_grew
}

# ---- bring up --------------------------------------------------------------
echo "== P4: bring up stack"
ensure_certs
dc up -d --build --wait --wait-timeout 300 >/dev/null 2>&1 || { echo "stack failed to start"; exit 1; }
wait_for 120 "cluster healthy" cluster_healthy || true
init_done() { dc logs backup 2>&1 | grep -q '\[backup-init\] done'; }
wait_for 240 "backup bootstrap finished" init_done || true
check "cluster healthy (1 leader, 2 replicas)" cluster_healthy
check "backup bootstrap (stanza-create, check, first full) completed" init_done
check "backup host healthy" test "$(docker inspect -f '{{.State.Health.Status}}' backup)" = healthy

echo "== P4: configuration conformance (spec §4, §7)"
for kv in archive_mode=on archive_timeout=1min "archive_command=pgbackrest --stanza=main archive-push %p"; do
  check "pg ${kv%%=*} = ${kv#*=}" guc_is "${kv%%=*}" "${kv#*=}"
done
check 'replica restore_command = pgbackrest archive-get' \
  replica_guc_is restore_command 'pgbackrest --stanza=main archive-get %f "%p"'
check "patroni create_replica_methods: pgbackrest then basebackup" \
  test "$(dc exec -T pg1 sh -c "grep -A2 '^  create_replica_methods' $PATRONI_CFG | tr -d ' \r\n'")" = "create_replica_methods:-pgbackrest-basebackup"
check "repo encrypted (aes-256-cbc)" test "$(info_q "s['cipher']")" = aes-256-cbc
check "repo1-retention-full=2" dc exec -T backup grep -qx 'repo1-retention-full=2' /etc/pgbackrest/pgbackrest.conf
check "TLS client auth lists only the 3 DB nodes" \
  test "$(dc exec -T backup grep -c '^tls-server-auth=' /etc/pgbackrest/pgbackrest.conf | tr -d '\r')" = 3
check "full backup scheduled Sun 02:00" dc exec -T backup grep -qx '0 2 \* \* 0 pgbackrest --stanza=main backup --type=full' /opt/backup/crontab
check "differential scheduled Mon-Sat 02:00" dc exec -T backup grep -qx '0 2 \* \* 1-6 pgbackrest --stanza=main backup --type=diff' /opt/backup/crontab
check "supercronic accepts the crontab" dc exec -T backup supercronic -test /opt/backup/crontab

echo "== P4: stanza, archive and first backup"
check "stanza status ok" test "$(info_q "s['status']['code']")" = 0
check "pgbackrest check passes" bb check
check "WAL archiving works (archived_count>0, no unresolved failure)" wait_for 90 "archiving" archived_ok
check "first full backup exists" test "$(info_q "[b['type'] for b in s['backup']][0]")" = full
check "backup was taken from a standby" dc exec -T backup sh -c "grep -q 'wait for replay on the standby' /var/log/pgbackrest/main-backup.log"

echo "== P4: manual differential backup"
LEADER=$(leader_node)
psql_on "$LEADER" -d postgres -c "CREATE TABLE IF NOT EXISTS p4_probe(id serial primary key, note text)" >/dev/null
psql_on "$LEADER" -d postgres -c "INSERT INTO p4_probe(note) SELECT 'pre-' || g FROM generate_series(1,500) g" >/dev/null
check "differential backup succeeds" bb backup --type=diff
check "repo now holds 2 backups (full + diff)" test "$(backup_count)" = 2
check "pgbackrest verify finds no errors" bb verify

echo "== P4: replica rebuild from repo (patronictl reinit)"
VICTIM=$(json_query "next(x['Member'] for x in m if x['Role']!='Leader')")
echo "  info  rebuilding $VICTIM"
pgbr_created() { local out; out=$(dc logs "$VICTIM" 2>&1); grep -c 'replica has been created using pgbackrest' <<<"$out" || true; }
used_pgbackrest() { [[ "$(pgbr_created)" -gt "$PGBR_BEFORE" ]]; }
PGBR_BEFORE=$(pgbr_created)
check "reinit $VICTIM accepted" dc exec -T "$VICTIM" patronictl -c "$PATRONI_CFG" reinit "$(grep -m1 '^PATRONI_SCOPE=' "$ROOT/.env" | cut -d= -f2-)" "$VICTIM" --force
left_streaming() { [[ "$(json_query "next(x['State'] for x in m if x['Member']=='$VICTIM')")" != streaming ]]; }
check "$VICTIM leaves streaming (rebuild actually started)" wait_for 30 "rebuild start" left_streaming
check "$VICTIM streaming again within 120s" wait_for 120 "rebuild" cluster_healthy
check "Patroni used the pgbackrest method (new creation, not basebackup)" used_pgbackrest
check "rebuilt replica has all rows" wait_for 30 "rows on $VICTIM" rows_eq "$VICTIM" 500

echo "== P4: PITR drill (before failover)"
if "$ROOT/scripts/pitr-drill.sh"; then PASS=$((PASS + 4)); else FAIL=$((FAIL + 1)); echo "  FAIL  PITR drill"; fi

echo "== P4: failover keeps the archive chain intact (docker kill $LEADER)"
OLD_LEADER=$(leader_node)
T0=$SECONDS
dc kill "$OLD_LEADER" >/dev/null 2>&1
new_leader_up() { local l; l=$(leader_node) || return 1; [[ -n $l && $l != "$OLD_LEADER" ]] && is_writable "$l"; }
wait_for "$RTO_LIMIT" "new leader writable" new_leader_up || true
check "new leader elected within ${RTO_LIMIT}s" new_leader_up
NEW_LEADER=$(leader_node)
psql_on "$NEW_LEADER" -d postgres -c "INSERT INTO p4_probe(note) SELECT 'post-' || g FROM generate_series(1,200) g" >/dev/null
check "new primary archives WAL (archived_count grows)" archive_advances
check "timeline history file reached the repo" wait_for 60 "history" repo_has_history
check "backup works while a node is down" bb backup --type=incr
dc start "$OLD_LEADER" >/dev/null 2>&1
check "old leader rejoined as replica" wait_for 120 "rejoin" cluster_healthy
# pgbackrest check needs every configured host reachable, so run it once the node is back.
check "pgbackrest check passes on the new primary" wait_for 90 "check" bb check

echo "== P4: backup + PITR still work after failover"
check "incremental backup after failover" bb backup --type=incr
if "$ROOT/scripts/pitr-drill.sh"; then PASS=$((PASS + 4)); else FAIL=$((FAIL + 1)); echo "  FAIL  PITR drill (post-failover)"; fi

summary
