#!/usr/bin/env bash
# WS / HTTP connection capacity — planning notes + optional smokes (GitHub #14).
#
# Full Linux 10k / 50k WS soak numbers are NOT claimed here. This script prints
# the contract, optional modest HTTP smoke, and a Linux soak recipe zim (or CI)
# can run on a real host to fill the evidence gap.
#
# Usage:
#   bash scripts/ws-capacity-notes.sh
#   RUN_HTTP_SMOKE=1 bash scripts/ws-capacity-notes.sh
#   PRINT_LINUX_SOAK=1 bash scripts/ws-capacity-notes.sh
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

Known external baseline (zim, macOS Intel, ReleaseFast, #14 comment):
  1,100/1,100 WS soak 10m, 0 errors, p99 handshake 33 ms — NOT a 10k claim.

Evidence gap (2026-12-10): Linux 10k/50k numbers still absent in-tree.
  Use PRINT_LINUX_SOAK=1, run on a real Linux host, paste into GitHub #14.
  Do not publish 10k/50k claims from Darwin-only evidence.

TLS: terminate at LB/sidecar for capacity runs (examples/production-deploy/).
Docs: docs/reference/ROUTE_TABLE.md §5.1 · docs/guide/BEST_PRACTICES.md §4 item 9
HTTP smoke example: examples/http-stress-test (32×50 requests, not WS)

EOF

if [[ "${PRINT_LINUX_SOAK:-0}" == "1" ]]; then
  cat <<'EOF'
=== Linux 10k/50k soak recipe (fill #14 evidence; run on a Linux host) ===

  # 1) kernel / process budget
  ulimit -n 65535
  # optional: net.core.somaxconn / net.ipv4.tcp_max_syn_backlog

  # 2) server: max_connections=12000, ws_buffer_pool_max=4096,
  #    productionProfile, TLS at LB — see examples/http-stress-test / zim WS

  # 3) client (zim can drive the same shape):
  #    python scripts/load_test.py --conns 10000 --ws-rate 1 --hold 600
  #    record: RSS, fd (ls /proc/$pid/fd | wc), p99 handshake, p99 push, errors

  # 4) paste numbers back into GitHub #14 (machine specs + zig version + flags)
  #    Nightly: add a CI job only when the runner class matches the baseline host.

EOF
fi

if [[ "${RUN_HTTP_SMOKE:-0}" == "1" ]]; then
  echo "=== RUN_HTTP_SMOKE=1 → examples/http-stress-test ==="
  (cd examples/http-stress-test && zig build run)
else
  echo "(set RUN_HTTP_SMOKE=1 for http-stress-test; PRINT_LINUX_SOAK=1 for 10k recipe)"
fi
