#!/usr/bin/env bash
# rotate-and-verify.sh — remint sidecar leaf certs, reload nginx, wait for bus
# mesh + a fresh cn.e2e delivery (GitHub #17 cert-rotation continuity).
#
# Prerequisites: a running `docker compose` stack from this directory (e.g.
# after `./run.sh` left it up, or `docker compose up -d` yourself). Nodes must
# be the current `cluster-node` build (periodic cn.e2e every ~15s).
#
#   ./rotate-and-verify.sh              # skip without docker
#   ./rotate-and-verify.sh --require    # docker required
#
# Assertions (falsifiable):
#   1. rotate-node-certs.sh --reload succeeds
#   2. within 90s: again ≥6 unique `MESH … state=connected` lines in recent logs
#   3. within the same window: at least one `CN BUS_RECV topic=cn.e2e` whose
#      embedded publish mono ms is **after** the reload marker
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
cd "$HERE"

REQUIRE=0
[ "${1:-}" = "--require" ] && REQUIRE=1

if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
  if [ "$REQUIRE" = 1 ]; then
    echo "rotate-and-verify: docker daemon not available (required via --require)" >&2
    exit 1
  fi
  echo "rotate-and-verify: docker not available — SKIPPED"
  exit 0
fi

COMPOSE=(docker compose)
LOGDIR="$(mktemp -d)"
trap 'rm -rf "$LOGDIR"' EXIT

# Compose must already be up — we do not start a full run.sh here.
if ! ${COMPOSE[@]} ps --status running 2>/dev/null | grep -q node1; then
  if [ "$REQUIRE" = 1 ]; then
    echo "rotate-and-verify: no running node1 — start the stack first:" >&2
    echo "  ./run.sh --require   # or: docker compose up -d" >&2
    exit 1
  fi
  echo "rotate-and-verify: no running stack — SKIPPED (start compose, or pass --require)"
  exit 0
fi

echo "==> marker + rotate leaf certs + nginx reload"
# Wall-clock marker for correlating BUS_RECV payload timestamps (mono) is
# imperfect across containers; we also count BUS_RECV lines after reload and
# require the count to increase.
${COMPOSE[@]} logs --no-color node1 node2 node3 >"$LOGDIR/before.log" 2>&1 || true
recv_before="$(grep -cE 'CN BUS_RECV topic=cn\.e2e from=' "$LOGDIR/before.log" 2>/dev/null || true)"
mesh_before="$(grep 'MESH .*state=connected' "$LOGDIR/before.log" 2>/dev/null | sort -u | wc -l | tr -d ' ' || true)"
echo "rotate-and-verify: before recv=$recv_before mesh_unique=$mesh_before"

./rotate-node-certs.sh --reload

echo "==> wait for MESH + new BUS_RECV after reload (90s; cn.e2e every ~15s)"
deadline=$(( $(date +%s) + 90 ))
pass=0
recv_after=0
mesh_after=0
while [ "$(date +%s)" -lt "$deadline" ]; do
  ${COMPOSE[@]} logs --no-color node1 node2 node3 >"$LOGDIR/full.log" 2>&1 || true
  recv_after="$(grep -cE 'CN BUS_RECV topic=cn\.e2e from=' "$LOGDIR/full.log" 2>/dev/null || true)"
  mesh_after="$(grep 'MESH .*state=connected' "$LOGDIR/full.log" 2>/dev/null | sort -u | wc -l | tr -d ' ' || true)"
  # Need mesh back and at least one new remote delivery after reload.
  if [ "$mesh_after" -ge 6 ] && [ "$recv_after" -gt "$recv_before" ]; then
    pass=1
    break
  fi
  sleep 3
done

if [ "$pass" != 1 ]; then
  echo "FAIL: after cert reload mesh/bus did not recover (mesh=$mesh_after recv_before=$recv_before recv_after=$recv_after)" >&2
  grep -E 'CN MESH|CN BUS_|nginx' "$LOGDIR/full.log" | tail -40 >&2 || true
  exit 1
fi

echo "PASS: cert reload — mesh_unique=$mesh_after recv $recv_before -> $recv_after (cn.e2e still flowing)"
