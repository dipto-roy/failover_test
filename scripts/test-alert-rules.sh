#!/usr/bin/env bash
# Validate Prometheus config/rules and run the alert-rule unit tests with promtool (no running stack needed).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IMAGE=$(grep -m1 '^PROMETHEUS_IMAGE=' "$ROOT/.env" "$ROOT/.env.example" 2>/dev/null | head -1 | cut -d= -f2-)
[[ -n $IMAGE ]] || { echo "PROMETHEUS_IMAGE not set in .env or .env.example" >&2; exit 2; }
exec docker run --rm --entrypoint sh -v "$ROOT/config/prometheus:/p:ro" "$IMAGE" -c '
  set -e
  promtool check rules /p/alerts.yml
  promtool test rules /p/tests/alerts.test.yml'
