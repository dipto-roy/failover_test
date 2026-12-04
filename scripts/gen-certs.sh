#!/usr/bin/env bash
# Generate a local CA and per-host TLS identities for pgBackRest (testbed).
# Output: secrets/pgbackrest/<host>/{ca.crt,tls.crt,tls.key}; the CA key stays in secrets/pgbackrest/ca/.
# Idempotent: existing material is kept unless --force is given.
# Keys are 0600. The compose `tls-init` one-shot (root) copies them into per-host volumes owned by the
# service user, because pgBackRest refuses keys not owned by that user. The CA key is never mounted.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="$ROOT/secrets/pgbackrest"
HOSTS=(backup pg1 pg2 pg3)
LEAF_DAYS=825
CA_DAYS=3650

command -v openssl >/dev/null || { echo "openssl is required" >&2; exit 1; }
[[ ${1:-} == --force ]] && rm -rf "$OUT"
umask 022
mkdir -p "$OUT/ca"
chmod 0700 "$OUT/ca"

if [[ ! -f $OUT/ca/ca.key ]]; then
  (umask 077; openssl ecparam -name prime256v1 -genkey -noout -out "$OUT/ca/ca.key")
  openssl req -x509 -new -key "$OUT/ca/ca.key" -sha256 -days "$CA_DAYS" \
    -subj "/CN=pgha-pgbackrest-ca" -out "$OUT/ca/ca.crt"
fi

for host in "${HOSTS[@]}"; do
  dir="$OUT/$host"
  [[ -f $dir/tls.crt && -f $dir/tls.key && -f $dir/ca.crt ]] && continue
  mkdir -p "$dir"
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  openssl ecparam -name prime256v1 -genkey -noout -out "$tmp/tls.key"
  openssl req -new -key "$tmp/tls.key" -subj "/CN=$host" -out "$tmp/tls.csr"
  printf 'subjectAltName=DNS:%s\nextendedKeyUsage=serverAuth,clientAuth\nbasicConstraints=CA:FALSE\n' "$host" > "$tmp/ext.cnf"
  openssl x509 -req -in "$tmp/tls.csr" -CA "$OUT/ca/ca.crt" -CAkey "$OUT/ca/ca.key" -CAcreateserial \
    -days "$LEAF_DAYS" -sha256 -extfile "$tmp/ext.cnf" -out "$tmp/tls.crt" 2>/dev/null
  install -m 0644 "$tmp/tls.crt" "$dir/tls.crt"
  install -m 0600 "$tmp/tls.key" "$dir/tls.key"
  install -m 0644 "$OUT/ca/ca.crt" "$dir/ca.crt"
  rm -rf "$tmp"
done
echo "pgBackRest TLS material ready in $OUT"
