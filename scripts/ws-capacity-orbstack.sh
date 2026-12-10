#!/usr/bin/env bash
# OrbStack / Docker Linux WS capacity soak (GitHub #14).
#
# Cross-compiles `ws-capacity` for linux/arm64|amd64, runs server + client in
# ONE Linux container (loopback), prints client JSON + /proc RSS/fd + optional
# /metrics scrapes. Labels evidence as OrbStack VM — not bare-metal.
#
# Usage:
#   bash scripts/ws-capacity-orbstack.sh                  # 1k idle, 60s hold
#   CONNS=5000 HOLD=120 RATE=1 bash scripts/ws-capacity-orbstack.sh
#   CONNS=10000 HOLD=300 RATE=1 bash scripts/ws-capacity-orbstack.sh
#   SKIP_BUILD=1 bash scripts/ws-capacity-orbstack.sh     # reuse zig-out binary
#
# Env:
#   CONNS HOLD RATE RAMP MAX_CONNECTIONS WS_POOL DEBIAN_IMAGE SKIP_BUILD
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

CONNS="${CONNS:-1000}"
HOLD="${HOLD:-60}"
RATE="${RATE:-0}"
RAMP="${RAMP:-5}"
MAX_CONNECTIONS="${MAX_CONNECTIONS:-12000}"
# Pool must cover concurrent WS holders: acquire failure ends the read loop
# (`Server` `pool.acquire() catch break`) — that is what capped the first 10k
# run at ~4096 alive when WS_POOL defaulted to 4096.
WS_POOL="${WS_POOL:-0}"
if [[ "$WS_POOL" == "0" ]]; then
  WS_POOL=$(( MAX_CONNECTIONS > CONNS ? MAX_CONNECTIONS : CONNS ))
fi
DEBIAN_IMAGE="${DEBIAN_IMAGE:-debian:bookworm-slim}"
RUNNER_TAG="zmodu-ws-capacity-runner:local"
SKIP_BUILD="${SKIP_BUILD:-0}"

arch="$(docker info --format '{{.Architecture}}' 2>/dev/null || echo arm64)"
case "$arch" in
  aarch64|arm64) ZIG_TARGET="aarch64-linux-gnu.2.34" ;;
  x86_64|amd64)  ZIG_TARGET="x86_64-linux-gnu.2.34" ;;
  *) echo "unsupported docker arch: $arch" >&2; exit 1 ;;
esac

echo "=== ws-capacity OrbStack soak ==="
echo "docker_arch=$arch zig_target=$ZIG_TARGET conns=$CONNS hold=$HOLD rate=$RATE"

# Install into a dedicated prefix so the Linux cross build does not overwrite
# host `zig-out/bin/zmodu` (that broke `check-deadcode` with Exec format error).
PREFIX_DIR="${PREFIX_DIR:-$ROOT/.zig-cache/ws-capacity-prefix}"
BIN="$PREFIX_DIR/bin/ws-capacity"

if [[ "$SKIP_BUILD" != "1" ]]; then
  echo "--- cross-compile ws-capacity ($ZIG_TARGET ReleaseFast -Ddb=none) ---"
  mkdir -p "$PREFIX_DIR"
  ZIG_GLOBAL_CACHE_DIR="${ZIG_GLOBAL_CACHE_DIR:-.zig-global-cache}" \
    zig build ws-capacity \
      -Doptimize=ReleaseFast \
      -Dtarget="$ZIG_TARGET" \
      -Ddb=none \
      --prefix "$PREFIX_DIR"
fi

if [[ ! -x "$BIN" ]]; then
  echo "missing $BIN — build failed or SKIP_BUILD without prior install" >&2
  exit 1
fi
file "$BIN" || true

if ! docker image inspect "$RUNNER_TAG" >/dev/null 2>&1; then
  echo "--- build runner image $RUNNER_TAG (python3 on $DEBIAN_IMAGE) ---"
  docker build \
    -f scripts/Dockerfile.ws-capacity-runner \
    --build-arg "DEBIAN_IMAGE=$DEBIAN_IMAGE" \
    -t "$RUNNER_TAG" \
    .
fi

OUT_DIR="$ROOT/.zig-cache/ws-capacity-soak"
mkdir -p "$OUT_DIR"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
RESULT="$OUT_DIR/result-$STAMP.json"
META="$OUT_DIR/meta-$STAMP.txt"

echo "--- run server+client in one Linux container (ulimit nofile=65535) ---"
docker run --rm \
  --ulimit nofile=65535:65535 \
  --name "zmodu-ws-cap-soak-$$" \
  -v "$BIN:/soak/ws-capacity:ro" \
  -v "$ROOT/scripts/ws-capacity-client.py:/soak/client.py:ro" \
  -e "CONNS=$CONNS" \
  -e "HOLD=$HOLD" \
  -e "RATE=$RATE" \
  -e "RAMP=$RAMP" \
  -e "MAX_CONNECTIONS=$MAX_CONNECTIONS" \
  -e "WS_POOL=$WS_POOL" \
  "$RUNNER_TAG" \
  bash -c '
set -euo pipefail
ulimit -n 65535
echo "uname=$(uname -a)"
echo "ulimit_n=$(ulimit -n)"
/soak/ws-capacity --port 8080 --max-connections "$MAX_CONNECTIONS" --ws-pool "$WS_POOL" &
SPID=$!
trap "kill $SPID 2>/dev/null || true" EXIT

# Wait until accept is up (health or TCP).
for i in $(seq 1 100); do
  if python3 -c "import socket; s=socket.create_connection((\"127.0.0.1\",8080),1); s.close()" 2>/dev/null; then
    break
  fi
  sleep 0.1
done

RSS_KB_BEFORE=$(awk "/^VmRSS:/ {print \$2}" /proc/$SPID/status 2>/dev/null || echo 0)
FD_BEFORE=$(ls /proc/$SPID/fd 2>/dev/null | wc -l | tr -d " ")

# Peak RSS/fd/active while the client still holds sockets open.
: > /tmp/peak.txt
(
  peak_rss=$RSS_KB_BEFORE
  peak_fd=$FD_BEFORE
  peak_active=0
  while true; do
    rss=$(awk "/^VmRSS:/ {print \$2}" /proc/$SPID/status 2>/dev/null || echo 0)
    fd=$(ls /proc/$SPID/fd 2>/dev/null | wc -l | tr -d " ")
    active=$(python3 - <<'\''PY'\'' 2>/dev/null || echo 0
import urllib.request,re
t=urllib.request.urlopen("http://127.0.0.1:8080/metrics", timeout=1).read().decode()
m=re.search(r"^http_active_connections\s+([0-9.]+)", t, re.M)
print(int(float(m.group(1))) if m else 0)
PY
)
    if [ "$rss" -gt "$peak_rss" ] 2>/dev/null; then peak_rss=$rss; fi
    if [ "$fd" -gt "$peak_fd" ] 2>/dev/null; then peak_fd=$fd; fi
    if [ "$active" -gt "$peak_active" ] 2>/dev/null; then peak_active=$active; fi
    echo "peak_rss_kb=$peak_rss peak_fd=$peak_fd peak_active=$peak_active" > /tmp/peak.txt
    sleep 0.5
  done
) &
SAMPLER=$!

set +e
python3 /soak/client.py \
  --url ws://127.0.0.1:8080/ws \
  --conns "$CONNS" \
  --rate "$RATE" \
  --hold "$HOLD" \
  --ramp "$RAMP" \
  | tee /tmp/client.json
CLIENT_EC=$?
set -e

kill "$SAMPLER" 2>/dev/null || true
wait "$SAMPLER" 2>/dev/null || true

python3 - <<'\''PY'\'' >/tmp/metrics_after.txt 2>/dev/null || true
import urllib.request
print(urllib.request.urlopen("http://127.0.0.1:8080/metrics", timeout=2).read().decode())
PY

echo "--- proc ---"
echo "rss_kb_before=$RSS_KB_BEFORE fd_before=$FD_BEFORE"
cat /tmp/peak.txt 2>/dev/null || true
echo "--- metrics (end) ---"
grep -E "http_active_connections|http_connections_rejected_total" /tmp/metrics_after.txt || true
exit "$CLIENT_EC"
' | tee "$OUT_DIR/log-$STAMP.txt"

{
  echo "stamp=$STAMP"
  echo "host=OrbStack-docker-linux"
  echo "docker_arch=$arch"
  echo "zig_target=$ZIG_TARGET"
  echo "conns=$CONNS hold=$HOLD rate=$RATE ramp=$RAMP"
  echo "max_connections=$MAX_CONNECTIONS ws_pool=$WS_POOL"
  echo "zig=$(zig version 2>/dev/null || true)"
} | tee "$META"

echo "log: $OUT_DIR/log-$STAMP.txt"
echo "meta: $META"
echo "Paste RSS/fd/p99/errors + this meta into GitHub #14; label as OrbStack VM aarch64/x86_64."
