#!/usr/bin/env bash
# bench-bus-fanout.sh — draft matrix for DistributedEventBus outbox / drain_batch
# (GitHub #15 / plan §1.7). Not a CI gate; prints the recommended zim retest and
# runs the framework unit tests that lock the drain_batch contract.
#
# Usage:
#   bash scripts/bench-bus-fanout.sh
#   RUN_UNIT=1 bash scripts/bench-bus-fanout.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

cat <<'EOF'
=== Bus fan-out / outbox bench matrix (draft, #15) ===

Framework contract (unit-tested):
  OutboundConfig.queue_capacity = 0     → sync fan-out (v0.43 default)
  queue_capacity > 0, drain_batch = 1   → shared drain, 1 frame/peer/pass (~6k/s ceiling)
  queue_capacity > 0, drain_batch = 64  → recommended for ~10k msg/s IM push

zim / loopback retest (ReleaseFast, 2 peers, 300 B, 10s) — paste into #15:
  | mode                         | writers | publish/s | delivered | max latency |
  | sync                         | 1/8/32  |           |           |             |
  | outbox 1024 drop_oldest b=1  | 1/8/32  |           |           |             |
  | outbox 1024 drop_oldest b=64 | 1/8/32  |           |           |             |
  | outbox, 500-burst            | 1       |           | 500/500?  |             |

Acceptance hint (#15): 10k msg/s, 300 B, 10s → delivered ≥9.5k/s/peer, no sustained
drop_oldest; slow peer isolated in per-peer gauges / snapshotPeerOutboxes.

Helpers:
  bus.setOutboundConfig(.{ .queue_capacity = 1024, .overflow = .drop_oldest, .drain_batch = 64 })
  // or ClusterBootstrap.Config.outbound = same

EOF

if [[ "${RUN_UNIT:-0}" == "1" ]]; then
  echo "=== RUN_UNIT=1 → drain_batch + snapshot unit tests ==="
  bash scripts/test-fast.sh --db all --filter "drain_batch pops multiple"
  bash scripts/test-fast.sh --db all --filter "snapshotPeerOutboxes reports"
  echo "PASS: framework outbox unit slice green"
else
  echo "(set RUN_UNIT=1 to run drain_batch / snapshotPeerOutboxes tests)"
fi
