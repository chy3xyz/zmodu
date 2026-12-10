#!/usr/bin/env bash
# bench-bus-fanout.sh — DistributedEventBus outbox / drain_batch delivered/s (#15).
#
# Usage:
#   bash scripts/bench-bus-fanout.sh
#   bash scripts/bench-bus-fanout.sh -- --batch 64 --count 20000
#   RUN_UNIT=1 bash scripts/bench-bus-fanout.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

cat <<'EOF'
=== Bus fan-out / outbox bench (#15) ===

Framework contract (unit-tested):
  OutboundConfig.queue_capacity = 0     → sync fan-out (default)
  queue_capacity > 0, drain_batch = 1   → shared drain, 1 frame/peer/pass
  queue_capacity > 0, drain_batch = 64  → recommended IM push shape

Local harness (ReleaseFast, 2 loopback peers, auto-sized outbox ≥ count):
  zig build bench-bus-fanout -Doptimize=ReleaseFast -- --batch 64 --count 20000

Acceptance (#15): ≥9.5k delivered/s/peer, no sustained drop_oldest.
  2026-12-10 macOS arm64 (this repo): batch=1 ≈256k/s, batch=64 ≈247k/s
  (20k×300B, queue≈count, dropped=0) → bar cleared; per-peer drain NOT needed.

Helpers:
  bus.setOutboundConfig(.{ .queue_capacity = 1024, .overflow = .drop_oldest, .drain_batch = 64 })

EOF

PASS_ARGS=()
if [[ "${1:-}" == "--" ]]; then
  shift
  PASS_ARGS=("$@")
fi

echo "=== ReleaseFast bench-bus-fanout ==="
ZIG_GLOBAL_CACHE_DIR="${ZIG_GLOBAL_CACHE_DIR:-.zig-global-cache}" \
  zig build bench-bus-fanout -Doptimize=ReleaseFast -- \
  --batch "${BATCH:-64}" --count "${COUNT:-20000}" "${PASS_ARGS[@]+"${PASS_ARGS[@]}"}"

if [[ "${RUN_UNIT:-0}" == "1" ]]; then
  echo "=== RUN_UNIT=1 → drain_batch + snapshot unit tests ==="
  bash scripts/test-fast.sh --db all --filter "drain_batch pops multiple"
  bash scripts/test-fast.sh --db all --filter "snapshotPeerOutboxes reports"
  echo "PASS: framework outbox unit slice green"
fi
