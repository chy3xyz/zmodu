#!/usr/bin/env bash
# bench-bus-fanout.sh — DistributedEventBus outbox / drain_batch delivered/s (#15/#23).
#
# Usage:
#   bash scripts/bench-bus-fanout.sh
#   bash scripts/bench-bus-fanout.sh -- --batch 64 --count 20000 --queue 1024
#   QUEUE_MATRIX=1 bash scripts/bench-bus-fanout.sh   # 1024 / 4096 / 16384 / auto
#   RUN_UNIT=1 bash scripts/bench-bus-fanout.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

cat <<'EOF'
=== Bus fan-out / outbox bench (#15 / #23) ===

  zig build bench-bus-fanout -Doptimize=ReleaseFast -- --batch 64 --count 20000
  # --queue 0 (default) = capacity ≥ count (raw drain; no drop pollution)
  # --queue 1024|4096|16384 = real deploy sizes — expect drops under flood

Sizing: queue_capacity ≥ msg/s × backlog_s  (see DISTRIBUTED.md §2.2)
  10k msg/s × 0.1 s → 1024; 10k × 1 s → ~10000

EOF

run_one() {
  local q="$1"
  echo "=== ReleaseFast batch=${BATCH:-64} count=${COUNT:-20000} queue=${q} ==="
  ZIG_GLOBAL_CACHE_DIR="${ZIG_GLOBAL_CACHE_DIR:-.zig-global-cache}" \
    zig build bench-bus-fanout -Doptimize=ReleaseFast -- \
    --batch "${BATCH:-64}" --count "${COUNT:-20000}" --queue "${q}"
}

if [[ "${QUEUE_MATRIX:-0}" == "1" ]]; then
  for q in 1024 4096 16384 0; do
    run_one "$q"
  done
else
  PASS_ARGS=()
  if [[ "${1:-}" == "--" ]]; then
    shift
    PASS_ARGS=("$@")
  fi
  ZIG_GLOBAL_CACHE_DIR="${ZIG_GLOBAL_CACHE_DIR:-.zig-global-cache}" \
    zig build bench-bus-fanout -Doptimize=ReleaseFast -- \
    --batch "${BATCH:-64}" --count "${COUNT:-20000}" "${PASS_ARGS[@]+"${PASS_ARGS[@]}"}"
fi

if [[ "${RUN_UNIT:-0}" == "1" ]]; then
  echo "=== RUN_UNIT=1 → drain_batch + peer metrics unit tests ==="
  bash scripts/test-fast.sh --db all --filter "drain_batch pops multiple"
  bash scripts/test-fast.sh --db all --filter "snapshotPeerOutboxes reports"
  bash scripts/test-fast.sh --db all --filter "peer gauges select top-N"
  echo "PASS: framework outbox unit slice green"
fi
