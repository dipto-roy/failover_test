#!/usr/bin/env bash
# Shared helpers for test/verification scripts. Source, do not execute.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PATRONI_CFG=/etc/patroni/patroni.yml
PASS=0
FAIL=0

# Compose files; a script may append more (e.g. DC_FILES+=(-f "$ROOT/compose.monitoring.yml")).
DC_FILES=(-f "$ROOT/docker-compose.yml")
dc() { docker compose "${DC_FILES[@]}" --env-file "$ROOT/.env" "$@"; }

# ensure_certs : pgBackRest TLS material must exist before the stack starts (bind mounts)
ensure_certs() { "$ROOT/scripts/gen-certs.sh" >/dev/null; }

# psql_on <service> <psql args...> : run psql as postgres over the local socket
psql_on() {
  local node=$1; shift
  dc exec -T "$node" psql -U postgres -d postgres -Atq -v ON_ERROR_STOP=1 "$@"
}

# cluster_json : patronictl list as JSON, from the first reachable node
cluster_json() {
  local n
  for n in pg1 pg2 pg3; do
    if dc exec -T "$n" patronictl -c "$PATRONI_CFG" list --format json 2>/dev/null; then
      return 0
    fi
  done
  return 1
}

# json_query <python-expr over `m`=list of members> : evaluate against cluster_json
json_query() {
  local expr=$1 json
  json=$(cluster_json) || return 1
  python3 -I -c "import json,sys; m=json.loads(sys.argv[1]); print($expr)" "$json"
}

leader_node() { json_query "next((x['Member'] for x in m if x['Role']=='Leader'), '')"; }

# wait_for <timeout_s> <description> <command...> : poll until command succeeds
wait_for() {
  local timeout=$1 desc=$2; shift 2
  local start=$SECONDS
  until "$@" >/dev/null 2>&1; do
    if (( SECONDS - start >= timeout )); then
      echo "    timeout after ${timeout}s waiting for: $desc" >&2
      return 1
    fi
    sleep 1
  done
}

# check <description> <command...> : record pass/fail without aborting; show output on failure
check() {
  local desc=$1; shift
  local out
  if out=$("$@" 2>&1); then
    echo "  PASS  $desc"; PASS=$((PASS + 1))
  else
    echo "  FAIL  $desc"; FAIL=$((FAIL + 1))
    if [[ -n $out ]]; then printf '%s\n' "$out" | tail -5 | sed 's/^/        | /'; fi
  fi
}

summary() {
  echo; echo "Result: $PASS passed, $FAIL failed"
  [[ $FAIL -eq 0 ]]
}
