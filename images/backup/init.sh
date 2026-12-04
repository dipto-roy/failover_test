#!/usr/bin/env bash
# One-off, idempotent: create the stanza once a primary exists, verify archiving, take the first full backup.
set -euo pipefail

STANZA=main
NODES=(pg1 pg2 pg3)
WAIT_S=${INIT_WAIT_S:-240}

log() { printf '[backup-init] %s\n' "$*"; }

primary_up() {
  local n
  for n in "${NODES[@]}"; do
    curl -fsS --max-time 2 "http://${n}:8008/primary" >/dev/null 2>&1 && return 0
  done
  return 1
}

log "waiting up to ${WAIT_S}s for a Patroni primary"
for ((i = 0; i < WAIT_S; i++)); do
  primary_up && break
  sleep 1
done
primary_up || { log "no primary after ${WAIT_S}s"; exit 1; }

# Prefer a standby for backups (backup-standby=prefer): give replicas a moment to come up, then go on regardless.
replica_up() {
  local n
  for n in "${NODES[@]}"; do
    curl -fsS --max-time 2 "http://${n}:8008/replica" >/dev/null 2>&1 && return 0
  done
  return 1
}
for ((i = 0; i < 60; i++)); do replica_up && break; sleep 1; done

log "stanza-create"
pgbackrest --stanza="$STANZA" stanza-create

log "check (archive + connectivity)"
for ((i = 0; i < 12; i++)); do
  pgbackrest --stanza="$STANZA" check && break
  [[ $i -eq 11 ]] && { log "check failed"; exit 1; }
  sleep 5
done

if pgbackrest --stanza="$STANZA" info --output=json | grep -q '"type":"full"'; then
  log "a full backup already exists; nothing to do"
else
  log "taking first full backup"
  pgbackrest --stanza="$STANZA" backup --type=full
fi
log "done"
