#!/usr/bin/env bash
# Create .env from .env.example with random secrets. Refuses to overwrite; atomic write.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
command -v openssl >/dev/null || { echo "openssl is required" >&2; exit 1; }
[[ -e "$ROOT/.env" ]] && { echo ".env already exists; refusing to overwrite" >&2; exit 1; }
umask 077
tmp=$(mktemp "$ROOT/.env.XXXXXX")
trap 'rm -f "$tmp"' EXIT
while IFS= read -r line; do
  if [[ $line =~ ^([A-Z_]+_PASSWORD)=$ ]]; then
    pw=$(openssl rand -hex 24)
    printf '%s=%s\n' "${BASH_REMATCH[1]}" "$pw"
  else
    printf '%s\n' "$line"
  fi
done < "$ROOT/.env.example" > "$tmp"
mv "$tmp" "$ROOT/.env"; trap - EXIT
echo "wrote $ROOT/.env"
