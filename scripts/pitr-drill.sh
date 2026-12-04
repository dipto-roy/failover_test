#!/usr/bin/env bash
# PITR drill (spec §7): prove that data dropped on the live cluster can be recovered from the repo.
#   1. create a marker table with rows, record a timestamp
#   2. create a second table AFTER the timestamp, then drop the marker table
#   3. restore into an isolated scratch container with --type=time --target=<timestamp>
#   4. verify marker rows are back exactly and post-target changes are absent
# The live cluster is only touched to create/drop its own drill tables. The scratch container has no
# network, mounts the repo read-only, and has archiving disabled so it can never write to the repo.
# Usage: scripts/pitr-drill.sh        (needs a running stack with a completed backup-init)
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

ROWS=1000
ID=$(date +%s)
MARK="pitr_marker_$ID"
AFTER="pitr_after_$ID"
SCRATCH=pitr-scratch
# Mount only the repo (not the image's PGDATA volume) read-only: named volume, else bind source.
REPO_MOUNT=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/var/lib/pgbackrest"}}{{if .Name}}{{.Name}}{{else}}{{.Source}}{{end}}{{end}}{{end}}' backup)
[[ -n $REPO_MOUNT ]] || { echo "cannot locate backup repo mount" >&2; exit 1; }

CIPHER=$(grep -m1 '^PGBACKREST_CIPHER_PASSWORD=' "$ROOT/.env" | cut -d= -f2-)
[[ -n $CIPHER ]] || { echo "PGBACKREST_CIPHER_PASSWORD missing in .env" >&2; exit 1; }
export PGBACKREST_REPO1_CIPHER_PASS=$CIPHER

LEADER=""
cleanup() {
  docker rm -f "$SCRATCH" >/dev/null 2>&1 || true
  # Leave the live database clean even if the drill aborted midway.
  local l; l=$(leader_node 2>/dev/null || true)
  [[ -n $l ]] && psql_on "$l" -c "DROP TABLE IF EXISTS $MARK, $AFTER" >/dev/null 2>&1 || true
}
trap cleanup EXIT

LEADER=$(leader_node) || { echo "no leader" >&2; exit 1; }
echo "== PITR drill on leader $LEADER"

echo "  1. insert $ROWS marker rows"
psql_on "$LEADER" -c "CREATE TABLE $MARK(id int primary key, note text)" >/dev/null
psql_on "$LEADER" -c "INSERT INTO $MARK SELECT g, 'row-' || g FROM generate_series(1,$ROWS) g" >/dev/null
sleep 2
TARGET=$(psql_on "$LEADER" -c "SELECT to_char(clock_timestamp(), 'YYYY-MM-DD HH24:MI:SS.USOF')")
sleep 2
echo "     recovery target: $TARGET"

echo "  2. post-target changes: create $AFTER, drop $MARK"
psql_on "$LEADER" -c "CREATE TABLE $AFTER(id int)" >/dev/null
psql_on "$LEADER" -c "DROP TABLE $MARK" >/dev/null
# Recovery stops at the first commit after the target, so that WAL must be in the archive.
SEG=$(psql_on "$LEADER" -c "SELECT pg_walfile_name(pg_current_wal_lsn())")
psql_on "$LEADER" -c "SELECT pg_switch_wal()" >/dev/null
seg_archived() { dc exec -T backup sh -c "ls /var/lib/pgbackrest/archive/main/*/*/${SEG}-*" >/dev/null 2>&1; }
wait_for 90 "WAL segment $SEG archived" seg_archived || { echo "FAIL: WAL not archived" >&2; exit 1; }

echo "  3. restore to scratch container (isolated, repo read-only, archiving off)"
OUT=$(docker run --rm --name "$SCRATCH" --network none --user postgres \
  -v "$REPO_MOUNT:/var/lib/pgbackrest:ro" -e PGBACKREST_REPO1_CIPHER_PASS -e "TARGET=$TARGET" -e "MARK=$MARK" -e "AFTER=$AFTER" \
  --entrypoint bash "$(docker inspect -f '{{.Config.Image}}' backup)" -c '
set -euo pipefail
cat > /tmp/pgbackrest.conf <<CONF
[global]
repo1-path=/var/lib/pgbackrest
repo1-cipher-type=aes-256-cbc
log-level-console=info
log-path=/tmp
lock-path=/tmp
[main]
pg1-path=/var/lib/postgresql/data/pgdata
CONF
PGDATA=/var/lib/postgresql/data/pgdata
pgbackrest --config=/tmp/pgbackrest.conf --stanza=main --delta --type=time \
  --target="$TARGET" --target-action=promote restore
pg_ctl -D "$PGDATA" -w -t 120 -l /tmp/pg.log \
  -o "-c archive_mode=off -c archive_command=/bin/true -c listen_addresses= -c unix_socket_directories=/tmp -c port=5433 -c synchronous_standby_names=" start \
  || { tail -40 /tmp/pg.log; exit 1; }
for i in $(seq 1 120); do
  [[ "$(psql -h /tmp -p 5433 -U postgres -Atqc "SELECT pg_is_in_recovery()")" == f ]] && break
  sleep 1
done
q() { psql -h /tmp -p 5433 -U postgres -d postgres -Atqc "$1"; }
echo "RESULT marker_rows=$(q "SELECT count(*) FROM $MARK")"
echo "RESULT marker_ids=$(q "SELECT count(DISTINCT id) FROM $MARK WHERE note = '"'"'row-'"'"' || id")"
echo "RESULT after_table=$(q "SELECT to_regclass('"'"'$AFTER'"'"') IS NOT NULL")"
pg_ctl -D "$PGDATA" -m fast -w stop >/dev/null
' 2>&1) || { echo "$OUT" | tail -30; echo "FAIL: scratch restore failed" >&2; exit 1; }

echo "$OUT" | grep -E 'restore backup set|recovery target|RESULT' | sed 's/^/     /'
rows=$(sed -n 's/.*RESULT marker_rows=//p' <<<"$OUT")
ids=$(sed -n 's/.*RESULT marker_ids=//p' <<<"$OUT")
after=$(sed -n 's/.*RESULT after_table=//p' <<<"$OUT")

echo "  4. verify"
check "marker rows restored exactly ($rows == $ROWS)" test "$rows" = "$ROWS"
check "every marker row intact ($ids == $ROWS)" test "$ids" = "$ROWS"
check "post-target table absent from restore" test "$after" = f
check "marker table is really gone from the live cluster" \
  test "$(psql_on "$LEADER" -c "SELECT to_regclass('$MARK') IS NULL")" = t
summary
