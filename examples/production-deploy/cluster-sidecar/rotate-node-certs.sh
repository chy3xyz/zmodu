#!/usr/bin/env bash
# rotate-node-certs.sh — remint node{1,2,3} leaf certs while keeping the demo CA
# and frame-auth `cluster.env` (GitHub #17 cert-rotation checklist).
#
#   ./rotate-node-certs.sh              # rewrite certs/node*.{crt,key}
#   ./rotate-node-certs.sh --reload     # also `nginx -s reload` in each sidecar
#                                       # (requires a running compose stack)
#
# What this proves / does not prove:
#   - Proves you can swap leaf certs under the same CA without regenerating
#     HMAC keys (transport identity ≠ frame identity).
#   - With `--reload`, nginx picks up new certs without restarting cluster-node.
#     Existing mTLS sessions may drop and re-handshake; mesh dials retry.
#   - Does NOT automate mid-flight publish continuity (that needs a longer soak).
#     After reload, re-run `./run.sh` bus E2E or watch `CN BUS_RECV` / MESH.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="$HERE/certs"
RELOAD=0
[ "${1:-}" = "--reload" ] && RELOAD=1

if [ ! -f "$OUT/ca.crt" ] || [ ! -f "$OUT/ca.key" ]; then
  echo "rotate-node-certs: missing CA — run ./gen-certs.sh first" >&2
  exit 1
fi

echo "==> remint node{1,2,3} leaves (CA + cluster.env unchanged)"
for i in 1 2 3; do
  ip="172.28.0.1$i"
  openssl genrsa -out "$OUT/node$i.key" 2048 2>/dev/null
  openssl req -new -key "$OUT/node$i.key" -subj "/CN=node$i" -out "$OUT/node$i.csr"
  ext="$(mktemp)"
  printf 'subjectAltName=IP:%s,DNS:%s\n' "$ip" "$ip" >"$ext"
  openssl x509 -req -in "$OUT/node$i.csr" -CA "$OUT/ca.crt" -CAkey "$OUT/ca.key" \
    -CAcreateserial -days 825 -sha256 -extfile "$ext" -out "$OUT/node$i.crt"
  rm -f "$ext" "$OUT/node$i.csr"
  chmod 600 "$OUT/node$i.key"
  chmod 644 "$OUT/node$i.crt"
done
rm -f "$OUT/ca.srl"
echo "rotate-node-certs: wrote new node{1,2,3}.crt/key"

if [ "$RELOAD" = 1 ]; then
  if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
    echo "rotate-node-certs: docker unavailable — certs written; reload sidecars by hand:" >&2
    echo "  docker compose exec sidecar1 nginx -s reload" >&2
    exit 1
  fi
  COMPOSE=(docker compose)
  cd "$HERE"
  for s in sidecar1 sidecar2 sidecar3; do
    echo "==> nginx -s reload ($s)"
    ${COMPOSE[@]} exec -T "$s" nginx -s reload
  done
  echo "rotate-node-certs: sidecars reloaded — watch MESH / BUS_RECV for re-handshake"
fi
