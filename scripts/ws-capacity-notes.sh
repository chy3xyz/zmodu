#!/usr/bin/env bash
# WS / HTTP connection capacity — planning notes + optional small smoke.
#
# Full 10k / 50k WS soak is NOT claimed here (GitHub #14). This script prints
# the contract knobs and, when RUN_HTTP_SMOKE=1, runs examples/http-stress-test
# as a cheap regression that the accept path still completes under modest load.
#
# Usage:
#   bash scripts/ws-capacity-notes.sh
#   RUN_HTTP_SMOKE=1 bash scripts/ws-capacity-notes.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

cat <<'EOF'
=== zmodu WS / HTTP capacity contract (planning) ===

Knobs (productionProfile / Server.Config):
  max_connections      hard accept cap; 0 = unlimited (do not ship unlimited)
  over_limit_response  .close (cheap under flood) | status body (e.g. 503)
  ws_buffer_pool_max   shared 4 KiB WS read buffers (omit = per-conn alloc)
  ws_write_timeout_ms  0 inherits response_write_timeout_ms (default 30s)
  socket_buffer_bytes  default 2048; 0 = OS default
  header/body/idle_*   slowloris / Slow-POST / keep-alive idle

Rough budget (validate on YOUR host — not a published bench):
  ~1 accepted TCP/WS ≈ 1 server fd
  pooled WS read ≈ min(live_ws, ws_buffer_pool_max) × 4 KiB
  planning thumb: 1k idle WS ≈ 1k fd + pool×4KiB + your handler state
  for 10k–50k: raise ulimit -n, somaxconn/backlog; set max_connections < fd ceil

TLS: terminate at LB/sidecar for capacity runs (examples/production-deploy/).
Docs: docs/reference/ROUTE_TABLE.md §5.1 · docs/guide/BEST_PRACTICES.md §4 item 9
HTTP smoke example: examples/http-stress-test (32×50 requests, not WS)

EOF

if [[ "${RUN_HTTP_SMOKE:-0}" == "1" ]]; then
  echo "=== RUN_HTTP_SMOKE=1 → examples/http-stress-test ==="
  (cd examples/http-stress-test && zig build run)
else
  echo "(set RUN_HTTP_SMOKE=1 to run examples/http-stress-test)"
fi
