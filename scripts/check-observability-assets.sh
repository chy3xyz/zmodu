#!/usr/bin/env bash
# Guard Grafana + Prometheus deploy assets against silent drift.
#
# Catches the failure modes that already bit this repo once:
#   - dashboard Target-up using job="zigmodu" while scrape job_name is zmodu
#   - missing shed / durable / degrade panels after metric landings
#   - prometheus.yml without rule_files / alerts mount
#   - k8s PrometheusRule drifting from prometheus-alerts.yml names
#
# Uses python3 (CI + macOS have it). No promtool required.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

DASHBOARD="docs/grafana/zigmodu-overview.json"
ALERTS="examples/production-deploy/prometheus-alerts.yml"
PROM="examples/production-deploy/prometheus.yml"
COMPOSE="examples/production-deploy/docker-compose.yml"
K8S="examples/production-deploy/k8s.yaml"

fail=0
die() { echo "check-observability-assets: $*" >&2; fail=1; }

for f in "$DASHBOARD" "$ALERTS" "$PROM" "$COMPOSE" "$K8S"; do
  [ -f "$f" ] || die "missing $f"
done

[ "$fail" -eq 0 ] || exit 1

python3 - "$DASHBOARD" "$ALERTS" "$PROM" "$COMPOSE" "$K8S" <<'PY'
import json, sys, re
from pathlib import Path

dashboard, alerts, prom, compose, k8s = map(Path, sys.argv[1:])
errors = []

def err(msg):
    errors.append(msg)

# --- Grafana ---
try:
    d = json.loads(dashboard.read_text())
except Exception as e:
    err(f"grafana JSON parse failed: {e}")
    d = None

if d is not None:
    panels = d.get("panels") or []
    if len(panels) < 16:
        err(f"grafana expected >=16 panels, got {len(panels)}")
    exprs = []
    titles = []
    for p in panels:
        titles.append(p.get("title") or "")
        for t in p.get("targets") or []:
            e = t.get("expr") or ""
            if e:
                exprs.append(e)
    blob = "\n".join(exprs)
    title_blob = "\n".join(titles)
    if 'job="zigmodu"' in blob:
        err('grafana still has job="zigmodu" (scrape job is zmodu)')
    if 'up{job="zmodu"}' not in blob:
        err('grafana Target-up must use up{job="zmodu"}')
    required_metric_bits = [
        "http_active_connections",
        "http_connections_rejected_total",
        "zigmodu_cluster_bus_reliable_durable_enabled",
        "zigmodu_cluster_bus_reliable_durable_recovered_total",
        "zigmodu_cluster_bus_reliable_degraded_peer_unsupported_total",
        "zigmodu_cluster_bus_dropped_queue_full_total",
        "zigmodu_runtime_pool_starvation_events_high",
    ]
    for bit in required_metric_bits:
        if bit not in blob:
            err(f"grafana missing expr mentioning {bit}")
    for needle in ("HTTP connections", "durable", "degrade", "outbox drops"):
        if needle.lower() not in title_blob.lower():
            err(f"grafana missing panel title containing {needle!r}")

# --- prometheus.yml ---
prom_text = prom.read_text()
if "job_name: zmodu" not in prom_text:
    err("prometheus.yml must set job_name: zmodu")
if "prometheus-alerts.yml" not in prom_text:
    err("prometheus.yml must list prometheus-alerts.yml under rule_files")

# --- compose mount ---
compose_text = compose.read_text()
if "prometheus-alerts.yml" not in compose_text:
    err("docker-compose.yml must mount prometheus-alerts.yml into prometheus")

# --- alerts ---
alert_text = alerts.read_text()
required_alerts = [
    "ZmoduInstanceDown",
    "ZmoduHigh5xxRate",
    "ZmoduHighLatencyP95",
    "ZmoduHttpConnectionShed",
    "ZmoduOutboxBacklog",
    "ZmoduOutboxFailed",
    "ZmoduDbPoolSaturation",
    "ZmoduRuntimePoolStarvation",
    "ZmoduBusOutboxDrops",
    "ZmoduBusReliableDegrade",
    "ZmoduBusDurableRecoverSpike",
]
for name in required_alerts:
    if f"alert: {name}" not in alert_text and f"- alert: {name}" not in alert_text:
        # YAML may indent as `alert: Name`
        if re.search(rf"(?m)^\s*alert:\s*{re.escape(name)}\s*$", alert_text) is None:
            err(f"prometheus-alerts.yml missing alert {name}")
if 'job="zmodu"' not in alert_text:
    err('prometheus-alerts.yml Instance Down must use job="zmodu"')
if 'job="zigmodu"' in alert_text:
    err('prometheus-alerts.yml must not use job="zigmodu"')

# --- k8s PrometheusRule ---
k8s_text = k8s.read_text()
if "kind: PrometheusRule" not in k8s_text:
    err("k8s.yaml missing PrometheusRule")
for name in ("ZmoduHttpConnectionShed", "ZmoduBusDurableRecoverSpike", "ZmoduRuntimePoolStarvation"):
    if name not in k8s_text:
        err(f"k8s PrometheusRule missing {name}")

if errors:
    for e in errors:
        print(f"check-observability-assets: {e}", file=sys.stderr)
    sys.exit(1)
print(
    f"check-observability-assets: OK — grafana panels={len(d.get('panels') or [])} "
    f"exprs={len(exprs)} alerts={len(required_alerts)}"
)
PY
