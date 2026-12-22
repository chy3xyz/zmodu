#!/usr/bin/env bash
# Fail CI if banned error-handling patterns appear in production hot paths:
#   - bare `catch {}`        — swallows errors silently
#   - `catch unreachable`    — turns runtime errors into panics
# and, over the whole tree with no ratchet tier:
#   - `std.Io.random(`       — not a CSPRNG: on failure it falls back to
#                              pid + wall-clock + ASLR, which is the exact
#                              defect class AGENTS.md "CSPRNG" bans
#   - `std.crypto.random`    — not declared by this toolchain at all
#   - seeding a non-crypto PRNG (`std.Random.DefaultPrng.init(…)` — an alias for
#     `Xoshiro256` — plus Xoroshiro128/Pcg/Isaac64/Sfc64/RomuTrio/SplitMix64 and
#     caller-seeded `DefaultCsprng`): the state is recoverable from a few
#     outputs and the seed is whatever the caller assembled (clock, pointer,
#     counter). That is how `src/web4/challenge.zig` shipped a *predictable*
#     anti-replay nonce while the older pattern list — which only knew about
#     `std.Io.random`/`std.crypto.random` — stayed green.
#   `std.Io.randomSecure(io, buf)` is the sanctioned form and never matches.
#   Entropy is enforced everywhere, unlike the catch ratchet below: a lock's
#   ownership id or an API-key salt derived from weak entropy is a security
#   defect regardless of which directory it lives in. `audit`'s b24 only walks
#   `src/modules/**` (application code), so this scan is what covers the
#   framework's own `src/` — that gap is how `DistributedLock` shipped one, and
#   it is the side `src/web4/challenge.zig` fell on too (b24 never sees it).
#   Reviewed non-security uses (balancing / jitter / identifier uniqueness) are
#   exempted one *usage* at a time by the ENTROPY_OK table in
#   scripts/lib/zig-scan.awk — that comment is the 口径, and its anchors are
#   deliberately narrow so a new weak-seed line in an exempted file still fails.
#
# A third scan (mode=inlinealloc, same shared lexer) flags an allocation built
# inline as the argument of a fallible `.append(`/`.put(`, or inside the
# argument list of a `*Owned` hand-over helper (`putOwned`) — the value is
# stranded when the outer call fails. The prefixes whose hits the batch series
# cleaned are enforced (see INLINE_ALLOC_ENFORCED below); the rest still warn.
#
# Scope (see scripts/lib/zig-scan.awk, shared with check-version.sh):
#   * whole file, not "up to the first `test \"` line" — that truncation used to
#     hide ~3000 lines of src/api/Server.zig and everything after the first test
#     in every other hot-path file.
#   * `test` blocks are skipped by brace balancing (top-level or indented),
#     string/char literals and `//` comments are stripped before counting, so
#     `"{}"` inside a test no longer unbalances the skip.
#   * multi-line empty catches are detected too:
#         foo() catch {
#         };
#         foo() catch
#             {};
#     (single-line matching alone let both shapes through).
#   * roots are `src` plus `tools/zmodu/src` — see SCAN_ROOTS below.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

fail=0

# The scanner itself — lexer, test-block skip, catch shapes — is shared with
# check-version.sh through scripts/lib/zig-scan.awk: one copy of "is this line
# production code?" keeps both gates agreeing on what a `test` block is.
LEX="$ROOT/scripts/lib/zig-scan.awk"

scan_file() {
  local file="$1" hits
  hits="$(awk -v mode=catch -f "$LEX" "$file" || true)"
  [[ -n "$hits" ]] || return 1
  printf '%s\n' "$hits"
}

# Server/sqlx are scanned with the same dynamic rule as every other hot path:
# the whole production surface of the file (test blocks skipped).
HOT_PATHS=(
  src/api/Server.zig
  src/sqlx/sqlx.zig
  src/redis/redis.zig
  src/messaging/Nats.zig
  src/core/ClusterMembership.zig
  src/core/DistributedEventBus.zig
  src/core/cluster/RaftElection.zig
  src/core/eventbus/WAL.zig
  src/persistence/Orm.zig
)

report() {
  local file="$1" hits="$2" mode="$3"
  local n
  n="$(printf '%s\n' "$hits" | wc -l | tr -d ' ')"
  if [[ "$mode" == "enforce" ]]; then
    echo "check-production: banned catch pattern in ${file}:" >&2
    fail=1
  else
    echo "check-production: WARN (not yet enforced) banned catch pattern in ${file}:" >&2
  fi
  printf '%s\n' "$hits" >&2
  echo "$n"
}

# Directories walked for the prefix rule below. `tools/zmodu/src/` is a separate
# Zig package with its own build.zig (built from the root as `zig build zmodu`),
# but it is the CLI the project ships, so it carries the same error-handling
# contract as `src/`.
SCAN_ROOTS=(src tools/zmodu/src)

# Everything else, same rule — but the rest of the tree is still being ratcheted,
# so a hit there reports a warning instead of failing the build. Promoting a path
# into ENFORCED_PREFIXES is the todo list: fix its hits, then add it here.
# src/ai/, src/extensions/, src/im/, src/log/ and src/runtime/ were promoted once
# their hits were fixed; tools/zmodu/src/ followed the same way (34 hits). The b10
# rule's own needle and its fixtures now spell the pattern from two pieces, so a
# raw grep over that root agrees with the scanner instead of reporting the
# linter's own sample source as a violation.
ENFORCED_PREFIXES=(src/ai/ src/api/ src/core/ src/extensions/ src/http/ src/im/ src/log/ src/metrics/ src/messaging/ src/runtime/ src/scheduler/ src/security/ tools/zmodu/src/)
is_enforced() {
  local f="$1"
  for pfx in "${ENFORCED_PREFIXES[@]}"; do
    [[ "$f" == ${pfx}* ]] && return 0
  done
  return 1
}

warned=0
while IFS= read -r f; do
  [[ -f "$f" ]] || continue
  is_enforced "$f" && continue
  case " ${HOT_PATHS[*]} " in *" $f "*) continue;; esac
  if hits="$(scan_file "$f")"; then
    warned=$(( warned + $(report "$f" "$hits" warn) ))
  fi
done < <(find "${SCAN_ROOTS[@]}" -name '*.zig' | sort)

# Enforced tree: HOT_PATHS above plus everything under the enforced prefixes.
for f in "${HOT_PATHS[@]}"; do
  [[ -f "$f" ]] || continue
  if hits="$(scan_file "$f")"; then
    report "$f" "$hits" enforce >/dev/null
  fi
done

while IFS= read -r f; do
  [[ -f "$f" ]] || continue
  is_enforced "$f" || continue
  case " ${HOT_PATHS[*]} " in *" $f "*) continue;; esac
  if hits="$(scan_file "$f")"; then
    report "$f" "$hits" enforce >/dev/null
  fi
done < <(find "${SCAN_ROOTS[@]}" -name '*.zig' | sort)

# Entropy sources: scanned across the *entire* tree, enforced tier or not —
# see the header. One hit fails the gate.
entropy_fail=0
while IFS= read -r f; do
  [[ -f "$f" ]] || continue
  hits="$(awk -v mode=entropy -f "$LEX" "$f" || true)"
  [[ -n "$hits" ]] || continue
  echo "check-production: banned entropy source in ${f}:" >&2
  printf '%s\n' "$hits" >&2
  entropy_fail=1
done < <(find "${SCAN_ROOTS[@]}" -name '*.zig' | sort)

if [[ "$entropy_fail" -ne 0 ]]; then
  echo "check-production: use std.Io.randomSecure(io, buf) — std.Io.random falls back to pid+wall-clock+ASLR, std.crypto.random does not exist here, and a seeded non-crypto PRNG (std.Random.DefaultPrng & co.) is predictable from a handful of outputs (AGENTS.md \"CSPRNG\")" >&2
  exit 1
fi

# Deterministic-runtime D1 gate (docs/reference/RUNTIME.md):
# production code under src/runtime/ reads time through the injected Clock
# (src/runtime/clock.zig), never core/Time.zig directly — a direct read is
# outside any replay. Per-usage exemptions (the Clock union's real branch, the
# PrecisionTimer real-clock primitive, and test helpers whose real-time
# budgets only guard hung tests) live in the DET_TIME_OK table in
# scripts/lib/zig-scan.awk. Test blocks are skipped by the shared lexer and
# *_test.zig harnesses are out of scope by construction, so a hit here is
# always production code.
dettime_fail=0
while IFS= read -r f; do
  [[ -f "$f" ]] || continue
  hits="$(awk -v mode=dettime -f "$LEX" "$f" || true)"
  [[ -n "$hits" ]] || continue
  echo "check-production: direct core/Time.zig read in runtime production code (D1: inject Clock) in ${f}:" >&2
  printf '%s\n' "$hits" >&2
  dettime_fail=1
done < <(find src/runtime -name '*.zig' ! -name '*_test.zig' | sort)

if [[ "$dettime_fail" -ne 0 ]]; then
  echo "check-production: runtime production code must read time via the injected Clock (src/runtime/clock.zig) — deterministic-runtime D1, docs/reference/RUNTIME.md" >&2
  exit 1
fi

# Inline allocation into a fallible append/put: `try list.append(allocator,
# try allocator.dupe(u8, s))` / `try map.put(allocator, try allocator.dupe(u8,
# k), …)`. When the outer call fails, the value the inner call just made has
# no owner and leaks — the "allocated then lost on the next fallible call"
# class that src/ai batches 80–83 chased (40+ instances). Bind the allocation
# to a local with its own errdefer (or route through a consuming helper such
# as skill.putJsonField / appendOwnedString / appendEntry) and append/put
# last. Test blocks are skipped by the shared scanner; the consuming helpers
# never match (they are not spelled `.append(` / `.put(`).
#
# Enforcement is scoped to the prefixes whose hits this ratchet has cleaned:
# src/ai/ first (batches 80–84), then src/core/, src/http/, src/messaging/,
# src/migration/, src/security/ and tools/zmodu/src/ in the batch that fixed the
# remaining 18. Everywhere else the scan still only warns — the rest of the tree
# happens to be clean today, but a prefix goes in here only once a batch has
# walked its hits, the same ratchet model as the catch rule above.
INLINE_ALLOC_ENFORCED=(src/ai/ src/core/ src/http/ src/messaging/ src/migration/ src/security/ tools/zmodu/src/)
inlinealloc_fail=0
while IFS= read -r f; do
  [[ -f "$f" ]] || continue
  hits="$(awk -v mode=inlinealloc -f "$LEX" "$f" || true)"
  [[ -n "$hits" ]] || continue
  enforced_here=0
  for pfx in "${INLINE_ALLOC_ENFORCED[@]}"; do
    [[ "$f" == ${pfx}* ]] && { enforced_here=1; break; }
  done
  if [[ "$enforced_here" -eq 1 ]]; then
    echo "check-production: inline allocation into fallible append/put in ${f}:" >&2
    printf '%s\n' "$hits" >&2
    inlinealloc_fail=1
  else
    echo "check-production: WARN (not yet enforced) inline allocation into fallible append/put in ${f}:" >&2
    printf '%s\n' "$hits" >&2
    warned=$(( warned + $(printf '%s\n' "$hits" | wc -l | tr -d ' ') ))
  fi
done < <(find "${SCAN_ROOTS[@]}" -name '*.zig' | sort)

if [[ "$inlinealloc_fail" -ne 0 ]]; then
  echo "check-production: bind the allocation to a local with its own errdefer (or use a consuming helper like skill.putJsonField) and append/put last — a value built inside the call's argument list is stranded when the call fails" >&2
  exit 1
fi

if [[ "$fail" -ne 0 ]]; then
  echo "check-production: replace catch {} / catch unreachable with logged catch |err| handling" >&2
  exit 1
fi

# Fuzz declarations are manual and silent when forgotten: `build.zig` decides which
# artifacts get the LLVM backend from `llvm_for_fuzz` (the default backend emits no
# `--fuzz` coverage sections on x86_64-linux), and a `std.testing.fuzz` block in an
# undeclared root simply gets no coverage — the nightly fuzz step stays green while
# testing nothing. So the set of files that *contain* fuzz blocks is a ratchet here:
# a new one means adding it below (and checking the artifact that compiles it is the
# one `-Dtest-llvm` reaches).
FUZZ_ROOTS=(
  src/api/Server.zig
  src/core/cluster/RaftTransport.zig
  src/core/DistributedEventBus.zig
  src/http/Hpack.zig
  src/http/Http2.zig
  src/http/HttpClient.zig
  src/http/Multipart.zig
  src/http/ws_uring.zig
  src/scheduler/Cron.zig
  src/security/SecurityModule.zig
  src/util/csv.zig
)
want="$(printf '%s\n' "${FUZZ_ROOTS[@]}" | sort)"
found="$(grep -rl 'std\.testing\.fuzz' --include='*.zig' "${SCAN_ROOTS[@]}" 2>/dev/null | sort || true)"
if [[ "$found" != "$want" ]]; then
  echo "check-production: the fuzz-block files moved; declared vs found:" >&2
  diff <(printf '%s\n' "$want") <(printf '%s\n' "$found") >&2 || true
  echo "check-production: a \`std.testing.fuzz\` block in an undeclared root gets no coverage (see build.zig llvm_for_fuzz) — update FUZZ_ROOTS and the artifact that compiles it" >&2
  exit 1
fi

# The AI core drives approval / risk / diagnosis through `ai/ports.zig`. A
# top-level import of the concrete engines in these files re-couples them; a
# test-scoped import (indented) is fine — tests may construct the real engine.
for f in src/ai/agent.zig src/ai/skill.zig src/ai/workflow.zig src/ai/llm.zig src/ai/proposal.zig; do
  if hits="$(grep -nE '^const [A-Za-z_]+ = @import\("(approval|risk|diagnose|reporter)\.zig"\);' "$f" || true)" && [[ -n "$hits" ]]; then
    echo "check-production: $f imports a concrete orchestration engine at top level (use ai/ports.zig):" >&2
    echo "$hits" >&2
    exit 1
  fi
done

# The AI core must not import the ops package: the ops layer binds
# `data.sqlx` and concrete business tables, the core does not. `ai.zig` is the
# barrel that re-exports both; anything under `src/ai/ops/` may import anywhere.
if offenders="$(grep -rn '@import("ops/' src/ai --include='*.zig' 2>/dev/null | grep -v '^src/ai/ai.zig:' | grep -v '^src/ai/ops/' || true)" && [[ -n "$offenders" ]]; then
  echo "check-production: a core AI file imports the ops package:" >&2
  echo "$offenders" >&2
  exit 1
fi

if [[ "$warned" -gt 0 ]]; then
  echo "check-production: OK (${warned} warning(s) in not-yet-enforced paths)"
else
  echo "check-production: OK"
fi
