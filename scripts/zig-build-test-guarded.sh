#!/usr/bin/env bash
# Run `zig build test` under a hang watchdog, with a standalone-binary
# fallback when the build runner's listen protocol stalls.
#
# Why this exists: on some macOS hosts (observed on macOS 27 with the Zig
# 0.17.0 release toolchain, under multi-project CPU load) the build runner
# deadlocks while orchestrating test binaries over `--listen=-` — maker sits
# at 0% CPU in a futex wait while the freshly spawned test binary waits
# forever on stdin for a run message that never arrives. `-j1` does not
# prevent it; the same binary always passes when executed directly. The flake
# cost hours of release time, so the suite entry points now run through this
# guard: a hang is detected, the runner tree is killed, every test binary
# compiled during the attempt is executed standalone (no listen protocol),
# and the verdict comes from those runs.
#
# Usage:
#   bash scripts/zig-build-test-guarded.sh [guard options] [zig args...]
#
# Guard options:
#   --timeout SECS      overall watchdog budget for the `zig` invocation (default 900)
#   --idle-timeout SECS no new test output for this long once the run phase
#                       started means the listen protocol stalled (default 30;
#                       silent compile time before the first test does not count)
#   --dir PATH          working directory for the zig invocation (default: cwd);
#                       also searched for freshly compiled test binaries
#   --pass-on-fallback  exit 0 (instead of 75) when the watchdog fallback
#                       passes — for CI steps that only need a boolean verdict
#                       and stream the log (75 stays the default so interactive
#                       callers can tell the two greens apart)
#
# Everything after the guard options is passed verbatim to `zig` — e.g.
#   bash scripts/zig-build-test-guarded.sh build test --summary all -Ddb=all
#
# Exit codes:
#    0 — `zig build test` finished in time and passed
#    1 — failed (either zig itself, or a fallback standalone run)
#   75 — the watchdog fired and the standalone fallback passed (the streamed
#        log carries a loud `zm-test-guard:` banner; callers that need to
#        distinguish "green the normal way" from "green via fallback" can
#        test for this)
#
# Fallback verdicts are aggregated from the standalone binaries' exit codes,
# cross-checked against their "N passed; M skipped; K failed." summaries.
# Only binaries at least as new as the newest source file (and within the last
# 90 minutes) are considered — stale cache entries from older runs are never
# re-run. A binary that hangs standalone (per-binary timeout) is a REAL
# product hang and fails the run.
set -uo pipefail

TIMEOUT=900
IDLE_TIMEOUT=30
RUN_DIR="$PWD"
PASS_ON_FALLBACK=0
ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --timeout)
      [[ $# -ge 2 ]] || { echo "zig-build-test-guarded: --timeout needs a value" >&2; exit 64; }
      TIMEOUT="$2"; shift 2 ;;
    --timeout=*) TIMEOUT="${1#--timeout=}"; shift ;;
    --idle-timeout)
      [[ $# -ge 2 ]] || { echo "zig-build-test-guarded: --idle-timeout needs a value" >&2; exit 64; }
      IDLE_TIMEOUT="$2"; shift 2 ;;
    --idle-timeout=*) IDLE_TIMEOUT="${1#--idle-timeout=}"; shift ;;
    --dir)
      [[ $# -ge 2 ]] || { echo "zig-build-test-guarded: --dir needs a value" >&2; exit 64; }
      RUN_DIR="$2"; shift 2 ;;
    --dir=*) RUN_DIR="${1#--dir=}"; shift ;;
    --pass-on-fallback) PASS_ON_FALLBACK=1; shift ;;
    -h|--help) sed -n '2,45p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) ARGS=("$@"); break ;;
  esac
done

[[ ${#ARGS[@]} -gt 0 ]] || { echo "zig-build-test-guarded: no zig arguments given" >&2; exit 64; }

RUN_DIR="$(cd "$RUN_DIR" && pwd)"
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# Isolate the Zig cache by build arguments. Without this, a fallback harvest
# can pick up a valid test binary compiled from the same sources but with
# different options (e.g. `-Dnet-tests=false` vs default), producing a false
# failure on tests that the current options deliberately skip.
ARGS_SIG="$(printf '%s\n' "${ARGS[@]}" | shasum -a 256 | awk '{print substr($1,1,12)}')"
CACHE_DIR=""
for ((i = 0; i < ${#ARGS[@]}; i += 1)); do
  if [[ "${ARGS[i]}" == --cache-dir=* ]]; then
    CACHE_DIR="${ARGS[i]#--cache-dir=}"
  elif [[ "${ARGS[i]}" == --cache-dir && $((i + 1)) -lt ${#ARGS[@]} ]]; then
    CACHE_DIR="${ARGS[i + 1]}"
    break
  fi
done
if [[ -z "$CACHE_DIR" ]]; then
  CACHE_DIR="$RUN_DIR/.zig-cache/guard-$ARGS_SIG"
  mkdir -p "$CACHE_DIR"
  ARGS+=(--cache-dir "$CACHE_DIR")
fi

LOG="$(mktemp -t zm-guard.XXXXXX)"
# A cached replay can stall in `--listen=-` without rewriting any test binary,
# so "newer than this attempt" would miss valid cached artifacts. Instead,
# accept only binaries at least as new as the newest source file: cached
# binaries built from the current tree qualify, while binaries compiled from
# older source (or different -Ddb flags) are excluded.
NEWEST_SRC="$(find "$REPO_ROOT/src" "$REPO_ROOT/tools" "$REPO_ROOT/examples" \
    \( -name .zig-cache -o -name .zig-global-cache -o -name zig-pkg -o -name zig-out \) -prune -o \
    -type f \( -name '*.zig' -o -name 'build.zig' -o -name 'build.zig.zon' \) \
    -exec stat -f '%m' {} + 2>/dev/null | sort -n | tail -1)"
[[ -n "$NEWEST_SRC" ]] || NEWEST_SRC=0

echo "zig-build-test-guarded: zig ${ARGS[*]} (timeout ${TIMEOUT}s, idle ${IDLE_TIMEOUT}s, dir ${RUN_DIR})"

# `set -m` gives the background zig job its own process group, so the
# watchdog can kill the whole runner tree (maker + test binaries) at once.
set -m
: >"$LOG"
tail -f "$LOG" 2>/dev/null & TAIL_PID=$!
cd "$RUN_DIR"
START=$SECONDS
zig "${ARGS[@]}" >>"$LOG" 2>&1 &
ZPID=$!
HUNG=0
LAST_SIZE=0
LAST_CHANGE=$SECONDS
RUN_PHASE=0
while :; do
  if ! kill -0 "$ZPID" 2>/dev/null; then break; fi
  CUR_SIZE="$(wc -c < "$LOG" | tr -d '[:space:]')"
  if (( CUR_SIZE > LAST_SIZE )); then
    LAST_SIZE=$CUR_SIZE
    LAST_CHANGE=$SECONDS
  fi
  if (( RUN_PHASE == 0 )) && { grep -qE '^[0-9]+/[0-9]+ |zm-test-runner:' "$LOG" ||
      pgrep -f '/test --cache-dir.*--listen=-' >/dev/null 2>&1; }; then
    RUN_PHASE=1
    LAST_CHANGE=$SECONDS
  fi
  if (( SECONDS - START > TIMEOUT )); then HUNG=1; break; fi
  if (( RUN_PHASE == 1 && SECONDS - LAST_CHANGE > IDLE_TIMEOUT )); then
    echo "zm-test-guard: no test output for ${IDLE_TIMEOUT}s — listen protocol stalled" >>"$LOG"
    HUNG=1; break
  fi
  sleep 5
done

if (( HUNG == 0 )); then
  wait "$ZPID"; STATUS=$?
  kill "$TAIL_PID" 2>/dev/null
  exit "$STATUS"
fi

# ── watchdog fired ────────────────────────────────────────────────────────────
kill -- "-$ZPID" 2>/dev/null || kill "$ZPID" 2>/dev/null
sleep 2
# Sweep any orphaned test binaries whose cwd is this repo (the group kill
# normally gets them; orphans only appear when zig re-parented something).
while IFS= read -r p; do
  cwd="$(lsof -a -p "$p" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p')"
  [[ "$cwd" == "$REPO_ROOT"* ]] && kill "$p" 2>/dev/null
done < <(pgrep -f "/test --cache-dir" || true)

{
  echo ""
  echo "zm-test-guard: WATCHDOG FIRED after $((SECONDS - START))s — the build runner"
  echo "zm-test-guard: stalled on this host (known Zig 0.17.0 macOS listen flake)."
  echo "zm-test-guard: killing the runner tree and re-executing the freshly compiled"
  echo "zm-test-guard: test binaries standalone (no --listen protocol)."
} >>"$LOG"
echo "zig-build-test-guarded: watchdog fired after $((SECONDS - START))s — falling back to standalone test binaries" >&2

# ── standalone fallback ───────────────────────────────────────────────────────
# Harvest only the isolated cache for these exact build arguments.
CANDIDATE_DIRS=("$CACHE_DIR/o")

# A shared checkout's .zig-cache can hold foreign-format artifacts (a Linux
# container mounted over the repo, a cross-compile). Executing one fails with
# "cannot execute binary file" and must not count as a test failure — filter
# by the host's executable magic before running anything.
HOST_MAGIC=""
case "$(uname -s)" in
  Darwin) HOST_MAGIC="cf fa ed fe" ;; # Mach-O 64, little-endian
  Linux)  HOST_MAGIC="7f 45 4c 46" ;; # ELF
esac

# Native-format candidates for the standalone harvest. Zig prunes .zig-cache/o
# LRU-style, so binaries from an earlier attempt may be gone — callers must
# not assume this lists anything.
native_candidates() {
  find "${CANDIDATE_DIRS[@]}" -maxdepth 2 -type f -name test -mmin -90 2>/dev/null | while IFS= read -r bin; do
    [[ -x "$bin" ]] || continue
    bmtime="$(stat -f '%m' "$bin" 2>/dev/null || echo 0)"
    (( bmtime >= NEWEST_SRC )) || continue
    magic="$(od -An -tx1 -N4 "$bin" 2>/dev/null | tr -s '[:space:]' ' ' | sed 's/^ //;s/ $//')"
    [[ -z "$HOST_MAGIC" || "$magic" == "$HOST_MAGIC" ]] && printf '%s\n' "$bin"
  done
}

# If the killed pass left no native binaries behind (cache pruning between
# attempts, or the hang hit before the run phase materialized them), force
# one cached rebuild: compiles replay from cache and re-materialize the
# binaries within minutes, then the run phase either completes — verdict
# direct — or stalls again and leaves the binaries for the harvest.
if [[ -z "$(native_candidates | head -1)" ]]; then
  {
    echo "zm-test-guard: no fresh native test binaries under ${CACHE_DIR}/o (cache"
    echo "zm-test-guard: pruning or an early hang) — forcing one cached rebuild to"
    echo "zm-test-guard: re-materialize the artifacts before the standalone run."
  } >>"$LOG"
  START2=$SECONDS
  cd "$RUN_DIR"
  zig "${ARGS[@]}" >>"$LOG" 2>&1 &
  ZPID2=$!
  HUNG2=0
  LAST_SIZE2=0
  LAST_CHANGE2=$SECONDS
  RUN_PHASE2=0
  while kill -0 "$ZPID2" 2>/dev/null; do
    CUR_SIZE2="$(wc -c < "$LOG" | tr -d '[:space:]')"
    if (( CUR_SIZE2 > LAST_SIZE2 )); then
      LAST_SIZE2=$CUR_SIZE2
      LAST_CHANGE2=$SECONDS
    fi
    if (( RUN_PHASE2 == 0 )) && { grep -qE '^[0-9]+/[0-9]+ |zm-test-runner:' "$LOG" ||
        pgrep -f '/test --cache-dir.*--listen=-' >/dev/null 2>&1; }; then
      RUN_PHASE2=1
      LAST_CHANGE2=$SECONDS
    fi
    if (( SECONDS - START2 > 420 )) || (( RUN_PHASE2 == 1 && SECONDS - LAST_CHANGE2 > IDLE_TIMEOUT )); then
      HUNG2=1; break
    fi
    sleep 5
  done
  if (( HUNG2 == 0 )); then
    wait "$ZPID2"; STATUS2=$?
    kill "$TAIL_PID" 2>/dev/null
        exit "$STATUS2"
  fi
  kill -- "-$ZPID2" 2>/dev/null || kill "$ZPID2" 2>/dev/null
  sleep 2
  echo "zm-test-guard: rebuild stalled too — its compile materialized the binaries; harvesting." >>"$LOG"
fi

PASS_TOTAL=0
SKIP_TOTAL=0
FAIL_TOTAL=0
BIN_COUNT=0
FALLBACK_OK=1

while IFS= read -r bin; do
  [[ -n "$bin" && -x "$bin" ]] || continue
  # Skip hardlinked duplicates (zig cache hardlinks the same inode).
  inode="$(ls -i "$bin" | awk '{print $1}')"
  for seen in ${INODES:-}; do [[ "$seen" == "$inode" ]] && continue 2; done
  INODES="${INODES:-} $inode"

  BIN_COUNT=$((BIN_COUNT + 1))
  NAME="${bin#*/o/}"; NAME="${NAME%%/*}"
  BLOG="$(mktemp -t zm-guard-bin.XXXXXX)"
  echo "zm-test-guard: standalone ${NAME} ..." >>"$LOG"
  BSTART=$SECONDS
  # `exec` keeps the subshell pid == binary pid so the 600s timeout kill
  # below reaches the test binary itself, not an orphaned wrapper.
  ( cd "$REPO_ROOT" && exec "$bin" --cache-dir="$CACHE_DIR" --seed=0x1 >"$BLOG" 2>&1 ) &
 BPID=$!
  BKILLED=0
  while kill -0 "$BPID" 2>/dev/null; do
    if (( SECONDS - BSTART > 600 )); then BKILLED=1; break; fi
    sleep 5
  done
  if (( BKILLED == 1 )); then
    kill "$BPID" 2>/dev/null
    echo "zm-test-guard: standalone ${NAME}: HUNG past 600s — real product hang, counting as failure" >>"$LOG"
    FAIL_TOTAL=$((FAIL_TOTAL + 1))
    FALLBACK_OK=0
    continue
  fi
  wait "$BPID"; BSTATUS=$?
  # Verdict comes from the exit code; the summary line only feeds the counts.
  # Two runner formats exist in this repo's artifacts: the custom
  # scripts/test-runner.zig ("N passed; M skipped; K failed.") and zig's
  # default runner ("All N tests passed."). An exit-0 binary whose summary
  # matches neither still counts as a pass — with its counts left out.
  summary="$(grep -E '[0-9]+ passed; [0-9]+ skipped; [0-9]+ failed|All [0-9]+ tests passed' "$BLOG" | tail -1 || true)"
  if [[ "$BSTATUS" -ne 0 ]]; then
    echo "zm-test-guard: standalone ${NAME}: FAILED (exit $BSTATUS)" >>"$LOG"
    tail -5 "$BLOG" >>"$LOG" 2>/dev/null || true
    FAIL_TOTAL=$((FAIL_TOTAL + 1))
    FALLBACK_OK=0
    rm -f "$BLOG"
    continue
  fi
  if [[ -z "$summary" ]]; then
    echo "zm-test-guard: standalone ${NAME}: OK (exit 0; summary not parseable — counts excluded)" >>"$LOG"
    rm -f "$BLOG"
    continue
  fi
  if [[ "$summary" == All\ * ]]; then
    p="$(printf '%s' "$summary" | sed -n 's/All \([0-9][0-9]*\) tests passed.*/\1 0 0/p')"
  else
    # Custom runner rows look like
    #   zm-test-runner: selected 5 of 5 tests (no filter) — 5 passed; ...
    # Taking the first digits after stripping leading non-digits bound `of`
    # to `skipped`, and sed's greedy `.*` ate digits from a bare
    # `2254 passed; ...` summary. Match the complete count group instead.
    if [[ "$summary" =~ ([0-9]+)\ passed\;\ ([0-9]+)\ skipped\;\ ([0-9]+)\ failed ]]; then
      p="${BASH_REMATCH[1]} ${BASH_REMATCH[2]} ${BASH_REMATCH[3]}"
    else
      p=""
    fi
  fi
  read -r passed skipped failed <<<"${p:-0 0 0}"
  PASS_TOTAL=$((PASS_TOTAL + ${passed:-0}))
  SKIP_TOTAL=$((SKIP_TOTAL + ${skipped:-0}))
  FAIL_TOTAL=$((FAIL_TOTAL + ${failed:-0}))
  # Synthetic per-binary row in the zm-test-runner summary shape so downstream
  # parsers (scripts/test-fast.sh) can aggregate fallback runs unchanged.
  echo "zm-test-runner: selected $(( ${passed:-0} + ${skipped:-0} + ${failed:-0} )) of $(( ${passed:-0} + ${skipped:-0} + ${failed:-0} )) tests (${NAME}): ${passed:-0} passed; ${skipped:-0} skipped; ${failed:-0} failed; 0 leaked." >>"$LOG"
  echo "zm-test-guard: standalone ${NAME}: ${passed:-0} passed; ${skipped:-0} skipped; ${failed:-0} failed (${BSTATUS})" >>"$LOG"
  rm -f "$BLOG"
done < <(native_candidates | sort -r)

if (( BIN_COUNT == 0 )); then
  echo "zm-test-guard: FALLBACK COULD NOT RUN — no test binaries newer than all sources under ${CACHE_DIR}/o" >>"$LOG"
  echo "zig-build-test-guarded: fallback found no fresh test binaries — cannot verify" >&2
  kill "$TAIL_PID" 2>/dev/null
    exit 1
fi

{
  echo "zm-test-guard: fallback complete — $BIN_COUNT binaries, $PASS_TOTAL passed; $SKIP_TOTAL skipped; $FAIL_TOTAL failed."
} >>"$LOG"
kill "$TAIL_PID" 2>/dev/null

if (( FALLBACK_OK == 1 && FAIL_TOTAL == 0 )); then
  echo "zig-build-test-guarded: fallback PASS ($PASS_TOTAL passed; $SKIP_TOTAL skipped across $BIN_COUNT binaries)" >&2
  if (( PASS_ON_FALLBACK == 1 )); then exit 0; fi
  exit 75
fi
echo "zig-build-test-guarded: fallback FAIL ($FAIL_TOTAL failures across $BIN_COUNT binaries)" >&2
exit 1
