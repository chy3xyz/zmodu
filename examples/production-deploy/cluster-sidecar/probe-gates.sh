#!/usr/bin/env bash
# probe-gates.sh — falsifiable checks for the #17 / #12 production gates that
# do NOT need a live docker compose (the unit test is the proof).
#
#   ./probe-gates.sh
#
# What it asserts:
#   1. `ClusterBootstrap` refuses multi-node + non-loopback peer when
#      `allow_plaintext_cluster=false` → `error.PlaintextClusterForbidden`
#      (framework unit test; no docker).
#
# Why this is NOT part of `./run.sh`:
#   The sidecar compose dials **loopback** peer ports (127.0.0.1:1980x) on
#   purpose — the last hop is plaintext+HMAC inside the shared netns. The
#   plaintext gate only fires for non-loopback peers, so the compose topology
#   would never trip it. That is correct (A-2), not a hole: confidentiality
#   is the mTLS hop between sidecars + iptables lockdown of the plaintext
#   ports. See README.md 「明文闸门与 sidecar 拓扑」.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
cd "$ROOT"

echo "==> unit: allow_plaintext_cluster gate (non-loopback peers)"
bash scripts/test-fast.sh --db all --filter "allow_plaintext_cluster is false"
echo "PASS: PlaintextClusterForbidden on non-loopback multi-node start"
echo
echo "Note: cluster-sidecar compose peers are 127.0.0.1 — the gate does not"
echo "fire there by design. Cross-host without a sidecar must set"
echo "allow_plaintext_cluster=false (or deploy mTLS) before production."
