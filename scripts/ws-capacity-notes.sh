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
  over_limit_response  .close (default, cheap under flood) | .unavailable (raw 503, no Retry-After)
  ws_buffer_pool_max   shared 4 KiB WS read buffers (omit = per-conn alloc)
  ws_write_timeout_ms  0 inherits response_write_timeout_ms (default 30s)
  socket_buffer_bytes  default 2048; 0 = OS default
  header/body/idle_*   slowloris / Slow-POST / keep-alive idle

Overload semantics (code-backed):
  hit max_connections → increment connections_rejected_total, then:
    .close       → TCP close, zero HTTP bytes (preferred under flood)
    .unavailable → best-effort raw "HTTP/1.1 503 …" then close (accept thread; never blocks io path)
  concurrent dispatch fail → same reject counter + same over_limit_response
    (never runs the fiber on the accept thread)
  Metrics (productionProfile prometheus): http_active_connections,
    http_connections_rejected_total (scraped gauges from Server atomics)

Darwin / macOS ceiling (#24):
  kern.num_taskthreads is often 4096. Threaded Io parks each blocked WS/HTTP
  connection on an OS thread → native soak tops out near handshake_ok≈4095 with
  ConcurrencyUnavailable sheds (rejected metric ticks; not silent). Multi-k WS
  production path remains Linux + ws_uring / OrbStack soak script.
  Code: zmodu.OsLimits.recommendedMaxConnections(); Preflight.threadedIoBudgetCheck.

Slow clients:
  set ws_write_timeout_ms; fan-out should probe WsFramer.isWritable() and drop
  frames — a stuck peer stalls that connection's writer fiber only, not the
  accept loop / other peers' registry shard forever.

Rough budget (validate on YOUR host — not a published bench):
  ~1 accepted TCP/WS ≈ 1 server fd
  pooled WS read ≈ min(live_ws, ws_buffer_pool_max) × 4 KiB
  planning thumb: 1k idle WS ≈ 1k fd + pool×4KiB + your handler state
  for 10k–50k: raise ulimit -n, somaxconn/backlog; set max_connections < fd ceil

Known external baseline (zim, macOS Intel, ReleaseFast, #14 comment):
  1,100/1,100 WS soak 10m, 0 errors, p99 handshake 33 ms — NOT a 10k claim.

OrbStack Linux 10k (2026-12-10, in-tree): see ROUTE_TABLE §5.1 evidence table.
  Driver: bash scripts/ws-capacity-orbstack.sh
  Client: python3 scripts/ws-capacity-client.py (stdlib only)
  Caveat: label as OrbStack VM — not bare-metal; ws_buffer_pool_max ≥ concurrent WS.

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

  # 3) preferred one-shot (server+client same Linux net):
  #    CONNS=10000 HOLD=60 RATE=0 bash scripts/ws-capacity-orbstack.sh
  #    CONNS=10000 HOLD=30 RATE=1 bash scripts/ws-capacity-orbstack.sh
  #    (WS_POOL defaults to max(CONNS, MAX_CONNECTIONS); do not leave at 4096)

  # 4) or split: zig build ws-capacity … && python3 scripts/ws-capacity-client.py …

  # 5) paste numbers into GitHub #14 (machine specs + zig version + flags)
  #    Nightly: add a CI job only when the runner class matches the baseline host.

EOF
fi

if [[ "${RUN_HTTP_SMOKE:-0}" == "1" ]]; then
  echo "=== RUN_HTTP_SMOKE=1 → examples/http-stress-test ==="
  (cd examples/http-stress-test && zig build run)
else
  echo "(set RUN_HTTP_SMOKE=1 for http-stress-test; PRINT_LINUX_SOAK=1 for 10k recipe)"
fi
