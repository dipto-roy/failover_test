#!/usr/bin/env bash
# P5 acceptance test: monitoring stack + alerts.
#  - alert rules pass promtool unit tests
#  - every scrape target is up; Alertmanager is wired; Grafana dashboards are provisioned and their queries run
#  - alerts really fire (and resolve) on a live cluster: failover, replica lag, etcd member loss, no sync standby
# Needs a clean stack (no existing pgha volumes). Takes roughly 15 minutes.
# Usage: scripts/verify-p5.sh [--keep]   (--keep leaves the cluster running)
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
DC_FILES+=(-f "$ROOT/compose.monitoring.yml")
export COMPOSE_PROFILES=monitoring,app   # app: the api target is part of the scrape checks

KEEP=${1:-}
RTO_LIMIT=45
env_get() { grep -m1 "^$1=" "$ROOT/.env" | cut -d= -f2-; }
PROM="http://127.0.0.1:$(env_get PROMETHEUS_PORT)"
AM="http://127.0.0.1:$(env_get ALERTMANAGER_PORT)"
GRAF="http://127.0.0.1:$(env_get GRAFANA_PORT)"
GRAF_AUTH="admin:$(env_get GRAFANA_ADMIN_PASSWORD)"

cleanup() {
  local rc=$?
  if (( rc != 0 || FAIL != 0 )); then
    echo "== diagnostics"
    dc exec -T pg1 patronictl -c "$PATRONI_CFG" list 2>&1 | tail -8 || true
    dc ps -a 2>&1 | tail -30 || true
    curl -s "$PROM/api/v1/alerts" 2>&1 | head -c 1500 || true
  fi
  [[ $KEEP == "--keep" ]] || dc down -v >/dev/null 2>&1 || true
}
trap cleanup EXIT

if [[ -n $(docker volume ls -q --filter "name=^pgha_") ]]; then
  echo "refusing to run: existing pgha volumes found. Run 'docker compose down -v' first." >&2
  exit 2
fi

# ---- helpers ---------------------------------------------------------------
# prom_scalar <promql> : first sample value of an instant query, empty if no data; fails on a query error
prom_scalar() {
  curl -fsS --get --data-urlencode "query=$1" "$PROM/api/v1/query" | python3 -I -c "
import json,sys
d=json.load(sys.stdin)
assert d['status']=='success', d
r=d['data']['result']
print(r[0]['value'][1] if r else '')"
}
prom_eq() { [[ "$(prom_scalar "$1")" == "$2" ]]; }
prom_ge() { local v; v=$(prom_scalar "$1"); [[ -n $v ]] && python3 -I -c "import sys; sys.exit(0 if float(sys.argv[1])>=float(sys.argv[2]) else 1)" "$v" "$2"; }
# alert_state <name> : firing|pending|inactive per Prometheus
alert_state() {
  curl -fsS "$PROM/api/v1/alerts" | python3 -I -c "
import json,sys
a=[x['state'] for x in json.load(sys.stdin)['data']['alerts'] if x['labels']['alertname']==sys.argv[1]]
print('firing' if 'firing' in a else ('pending' if 'pending' in a else 'inactive'))" "$1"
}
alert_firing() { [[ "$(alert_state "$1")" == firing ]]; }
alert_not_firing() { ! alert_firing "$1"; }
# alert_value <name> : value of the alert's expression (PatroniFailover = timeline changes in the last 10 m), 0 if absent
alert_value() {
  curl -fsS "$PROM/api/v1/alerts" | python3 -I -c "
import json,sys
v=[float(x['value']) for x in json.load(sys.stdin)['data']['alerts'] if x['labels']['alertname']==sys.argv[1]]
print(int(max(v)) if v else 0)" "$1"
}
alert_inactive() { [[ "$(alert_state "$1")" == inactive ]]; }
am_has_alert() {
  curl -fsS "$AM/api/v2/alerts?active=true" | python3 -I -c "
import json,sys
sys.exit(0 if any(a['labels']['alertname']==sys.argv[1] for a in json.load(sys.stdin)) else 1)" "$1"
}
targets_down() {
  curl -fsS "$PROM/api/v1/targets" | python3 -I -c "
import json,sys
bad=[t['labels']['job']+'/'+t['labels']['instance'] for t in json.load(sys.stdin)['data']['activeTargets'] if t['health']!='up']
print(' '.join(bad)); sys.exit(1 if bad else 0)"
}
cluster_healthy() {
  [[ "$(json_query "len(m)==3 and sum(x['Role']=='Leader' for x in m)==1 and all(x['State'] in ('running','streaming') for x in m)")" == True ]]
}
replica_nodes() { json_query "' '.join(x['Member'] for x in m if x['Role']!='Leader')"; }
is_writable() { [[ "$(psql_on "$1" -c "SELECT pg_is_in_recovery()")" == f ]]; }
grafana() { curl -fsS -u "$GRAF_AUTH" "$GRAF$1"; }

# ---- static: rule unit tests ----------------------------------------------
echo "== P5: alert rule unit tests (promtool)"
check "promtool: rules valid and all unit tests pass" "$ROOT/scripts/test-alert-rules.sh"

# ---- bring up --------------------------------------------------------------
echo "== P5: bring up cluster + monitoring"
ensure_certs
dc up -d --build --wait --wait-timeout 300 >/dev/null 2>&1 || { echo "stack failed to start"; exit 1; }
dc up -d --build api >/dev/null 2>&1 || { echo "api failed to start"; exit 1; }
wait_for 120 "cluster healthy" cluster_healthy || true
init_done() { dc logs backup 2>&1 | grep -q '\[backup-init\] done'; }
wait_for 240 "backup bootstrap finished" init_done || true
check "cluster healthy (1 leader, 2 replicas)" cluster_healthy
check "backup bootstrap completed" init_done
for s in prometheus alertmanager grafana pgbackrest-exporter node-exporter; do
  check "$s container is running" test "$(docker inspect -f '{{.State.Status}}' "$s")" = running
done

echo "== P5: scrape targets"
wait_for 120 "all targets up" targets_down || true
check "every scrape target is up (patroni, postgres, pgbouncer, haproxy, etcd, pgbackrest, node, api)" targets_down
check "3 patroni targets" prom_eq 'count(up{job="patroni"} == 1)' 3
check "3 postgres_exporter targets" prom_eq 'count(up{job="postgres"} == 1)' 3
check "3 pgbouncer_exporter targets" prom_eq 'count(up{job="pgbouncer"} == 1)' 3
check "3 etcd targets" prom_eq 'count(up{job="etcd"} == 1)' 3
check "exporters connect to PostgreSQL (pg_up = 1 on all)" prom_eq 'min(pg_up{job="postgres"})' 1
check "exporters connect to PgBouncer (pgbouncer_up = 1 on all)" prom_eq 'min(pgbouncer_up{job="pgbouncer"})' 1
check "exactly one primary per Patroni" prom_eq 'sum(patroni_primary{job="patroni"})' 1
check "two quorum/sync standbys" prom_eq 'sum(patroni_sync_standby{job="patroni"}) + sum(patroni_quorum_standby{job="patroni"})' 2
check "HAProxy primary backend has 1 healthy server" prom_eq 'haproxy_backend_active_servers{proxy="primary"}' 1
check "api exposes db_tx metrics" wait_for 60 "api metrics" prom_ge 'count({__name__=~"db_tx_.*",job="api"})' 1
check "backup age metric present and under 26 h" wait_for 90 "backup metric" prom_ge 'count(pgbackrest_backup_since_last_completion_seconds{job="pgbackrest"} < 93600)' 1
check "backup stanza status ok (0)" prom_eq 'pgbackrest_stanza_status{job="pgbackrest"}' 0
check "disk usage metric exists for data and backup volumes" prom_ge 'count(node_filesystem_size_bytes{job="node",mountpoint=~"/(data|backup).*"})' 4

echo "== P5: alert rules + Alertmanager"
RULES=$(curl -fsS "$PROM/api/v1/rules" | python3 -I -c "
import json,sys
print(sum(1 for g in json.load(sys.stdin)['data']['groups'] for r in g['rules'] if r['type']=='alerting'))")
check "Prometheus reports 12 alerting rules" test "$RULES" = 12
check "Prometheus is connected to Alertmanager" test "$(curl -fsS "$PROM/api/v1/alertmanagers" | python3 -I -c "import json,sys; print(len(json.load(sys.stdin)['data']['activeAlertmanagers']))")" = 1
check "Alertmanager is ready" curl -fsS "$AM/-/ready"
# Excluded: DiskUsageHigh (testbed volumes share the host filesystem, which may legitimately be >80%) and
# PatroniFailover (bootstrap itself advances the timeline; the failover step below compares against a baseline).
steady_state_quiet() {
  [[ "$(curl -fsS "$PROM/api/v1/alerts" | python3 -I -c "
import json,sys
print(sum(1 for a in json.load(sys.stdin)['data']['alerts'] if a['state']=='firing' and a['labels']['alertname'] not in ('DiskUsageHigh','PatroniFailover')))")" == 0 ]]
}
check "no alert firing on a healthy cluster (bootstrap noise settles)" wait_for 120 "quiet" steady_state_quiet

echo "== P5: Grafana dashboards"
check "Grafana healthy" test "$(grafana /api/health | python3 -I -c "import json,sys; print(json.load(sys.stdin)['database'])")" = ok
check "Prometheus datasource provisioned" test "$(grafana /api/datasources | python3 -I -c "import json,sys; print(','.join(d['uid'] for d in json.load(sys.stdin)))")" = prometheus
check "2 dashboards provisioned" test "$(grafana '/api/search?type=dash-db' | python3 -I -c "import json,sys; print(len(json.load(sys.stdin)))")" = 2
panel_queries_ok() {
  local uid=$1 exprs expr bad=0
  exprs=$(grafana "/api/dashboards/uid/$uid" | python3 -I -c "
import json,sys
d=json.load(sys.stdin)['dashboard']
for p in d['panels']:
  for t in p.get('targets',[]): print(t['expr'])")
  [[ -n $exprs ]] || return 1
  while IFS= read -r expr; do
    prom_scalar "$expr" >/dev/null || { echo "query failed: $expr"; bad=1; }
  done <<<"$exprs"
  return $bad
}
check "cluster dashboard: every panel query is valid PromQL" panel_queries_ok pgha-cluster
check "edge dashboard: every panel query is valid PromQL" panel_queries_ok pgha-edge
check "datasource proxy returns data through Grafana" test "$(grafana '/api/datasources/proxy/uid/prometheus/api/v1/query?query=sum(patroni_primary)' | python3 -I -c "import json,sys; print(json.load(sys.stdin)['data']['result'][0]['value'][1])")" = 1

# ---- live alert: failover --------------------------------------------------
echo "== P5: live alert - failover (docker kill leader)"
OLD_LEADER=$(json_query "next(x['Member'] for x in m if x['Role']=='Leader')")
FAILOVERS_BEFORE=$(alert_value PatroniFailover)
dc kill "$OLD_LEADER" >/dev/null 2>&1
new_leader_up() { local l; l=$(json_query "next((x['Member'] for x in m if x['Role']=='Leader'), '')") || return 1; [[ -n $l && $l != "$OLD_LEADER" ]] && is_writable "$l"; }
check "new leader elected within ${RTO_LIMIT}s" wait_for "$RTO_LIMIT" "new leader" new_leader_up
failover_counted() { alert_firing PatroniFailover && (( $(alert_value PatroniFailover) > FAILOVERS_BEFORE )); }
check "PatroniFailover fires and counts the new timeline" wait_for 60 "PatroniFailover" failover_counted
check "PatroniFailover reaches Alertmanager" wait_for 60 "PatroniFailover in AM" am_has_alert PatroniFailover
check "PostgresNoPrimary did NOT fire (failover faster than 30 s)" alert_not_firing PostgresNoPrimary
dc start "$OLD_LEADER" >/dev/null 2>&1
check "old leader rejoined as replica" wait_for 120 "rejoin" cluster_healthy
check "targets recover after failover" wait_for 60 "targets" targets_down
check "SyncStandbyMissing not firing after recovery" wait_for 90 "sync standby back" alert_inactive SyncStandbyMissing

# ---- live alert: replica lag -----------------------------------------------
echo "== P5: live alert - replica lag (recovery_min_apply_delay)"
# pg_wal_replay_pause does not work here (Patroni resumes paused replay within seconds) and per-node
# ALTER SYSTEM is reverted by Patroni. A cluster-wide replay delay set through Patroni holds the lag:
# replicas still receive and flush WAL (commits keep working) but apply it 10 min late.
set_apply_delay() { dc exec -T "$LEADER" patronictl -c "$PATRONI_CFG" edit-config -s "postgresql.parameters.recovery_min_apply_delay=$1" --force; }
delay_is() { [[ "$(psql_on "$LAGGER" -c "SHOW recovery_min_apply_delay")" == "$1" ]]; }
LEADER=$(json_query "next(x['Member'] for x in m if x['Role']=='Leader')")
LAGGER=$(replica_nodes | awk '{print $1}')
echo "  info  leader=$LEADER lagging replica=$LAGGER"
set_apply_delay 10min >/dev/null
check "replay delay applied on $LAGGER" wait_for 60 "delay applied" delay_is 10min
psql_on "$LEADER" -d postgres -c "DROP TABLE IF EXISTS p5_lag; CREATE TABLE p5_lag(id serial, pad text); INSERT INTO p5_lag(pad) SELECT repeat('x', 1000) FROM generate_series(1, 40000)" >/dev/null
# A replay delay holds back commit records, so lag shows as time (replica view); the byte branch of the rule is unit-tested.
check "replay lag exceeds 10 s in metrics" wait_for 60 "lag seconds" prom_ge 'max(pg_replication_lag_seconds{job="postgres"})' 10
check "ReplicaLagHigh fires after 2 m" wait_for 210 "ReplicaLagHigh" alert_firing ReplicaLagHigh
check "ReplicaLagHigh reaches Alertmanager" wait_for 60 "ReplicaLagHigh in AM" am_has_alert ReplicaLagHigh
set_apply_delay null >/dev/null
check "replay delay removed on $LAGGER" wait_for 60 "delay removed" delay_is 0
check "ReplicaLagHigh resolves once the replica catches up" wait_for 120 "ReplicaLagHigh resolved" alert_inactive ReplicaLagHigh
psql_on "$LEADER" -d postgres -c "DROP TABLE p5_lag" >/dev/null

# ---- live alert: etcd member -----------------------------------------------
echo "== P5: live alert - etcd member down"
dc stop etcd3 >/dev/null 2>&1
check "EtcdMemberDown fires after 1 m" wait_for 120 "EtcdMemberDown" alert_firing EtcdMemberDown
check "EtcdMemberDown reaches Alertmanager" wait_for 60 "EtcdMemberDown in AM" am_has_alert EtcdMemberDown
check "cluster keeps its primary with one etcd member down" prom_eq 'sum(patroni_primary{job="patroni"})' 1
dc start etcd3 >/dev/null 2>&1
check "EtcdMemberDown resolves" wait_for 90 "EtcdMemberDown resolved" alert_inactive EtcdMemberDown

# ---- live alert: no sync standby -------------------------------------------
echo "== P5: live alert - both replicas down (no sync standby)"
LEADER=$(json_query "next(x['Member'] for x in m if x['Role']=='Leader')")
REPLICAS=$(replica_nodes)
# shellcheck disable=SC2086
dc stop $REPLICAS >/dev/null 2>&1
check "SyncStandbyMissing fires after 1 m" wait_for 150 "SyncStandbyMissing" alert_firing SyncStandbyMissing
check "SyncStandbyMissing reaches Alertmanager" wait_for 60 "SyncStandbyMissing in AM" am_has_alert SyncStandbyMissing
check "PostgresNoPrimary stays quiet (primary alive, writes continue)" alert_not_firing PostgresNoPrimary
check "primary still writable (non-strict sync mode)" is_writable "$LEADER"
# shellcheck disable=SC2086
dc start $REPLICAS >/dev/null 2>&1
check "cluster healthy again" wait_for 150 "healthy" cluster_healthy
check "SyncStandbyMissing resolves" wait_for 120 "SyncStandbyMissing resolved" alert_inactive SyncStandbyMissing
check "all targets up at the end" wait_for 90 "targets" targets_down

summary
