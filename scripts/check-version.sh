#!/usr/bin/env bash
# Fail when the version in build.zig.zon has drifted from derived docs/badges.
# Run in CI so a manual version bump can never leave the repo inconsistent.
#
# What this gate looks for is a version *reference*: a package manifest, a
# generated project's metadata, docs, or a user-facing string. An arbitrary
# `0.x.y` string inside a `test { … }` block is none of those — it is a fixture
# value, and comparing it against the release version is a false positive.
# Section 2 skips those (so it removes a *class* of false positives, not just the
# instance that prompted the fix: tag `v0.27.0` / `1c705e5` went red on two such
# fixtures in tools/zmodu/src/incremental.zig). The skip asks the shared scanner
# for exactly one fact — "is this line inside a test block?" — via
# scripts/lib/zig-scan.awk, mode=at-test, which is the same state machine
# scripts/check-production.sh uses. It deliberately does NOT reuse that gate's
# wider "skip comments/prose" filter: a `0.x.y` in a comment or in a `\\…`
# template line outside a test block is still a version literal and still gets
# checked (the allow-list, not a blanket skip, is what clears the known ones).
# Nothing else moves: the pins in section 1, the manifest/version checks in
# section 3, and the WARN in section 4 are unchanged, and a `0.x.y` literal in
# real code is still a failure.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

VERSION="$(sed -n 's/^    \.version = "\([0-9.]*\)",$/\1/p' build.zig.zon | head -1)"
if [[ -z "$VERSION" ]]; then
  echo "check-version: cannot read version from build.zig.zon" >&2
  exit 1
fi

fail=0
for f in README.md README.zh.md AGENTS.md CLAUDE.md docs/dev/AI_METHODOLOGY.md llms.txt site/layouts/index.shtml site/layouts/templates/base.shtml; do
  if ! grep -q "$VERSION" "$f"; then
    echo "check-version: $f does not reference version $VERSION" >&2
    fail=1
  fi
done

# No static Version-x.y.z badge may remain (README uses a dynamic release badge).
for f in README.md README.zh.md; do
  if grep -Eq 'Version-[0-9]+\.[0-9]+\.[0-9]+' "$f"; then
    echo "check-version: $f still has a hard-coded Version badge" >&2
    fail=1
  fi
done

# ── docs/: self-declared version footers ─────────────────────────────────────
# A document footer that states which version it describes ("最后更新 …
# zmodu v0.26.0") is a claim about the present, so a stale one is a defect:
# BEST_PRACTICES.md sat at v0.26.0 for nine releases, reading as current
# guidance while describing a framework four major versions behind.
#
# The scan is deliberately narrow, because a *mention* of an old version is
# usually correct history and checking those would make the gate useless:
#
#   - Only docs/, never README/AGENTS (already covered above).
#   - Only a "zmodu vX.Y.Z" self-description, not every 0.x.y on the page.
#     RUNTIME.md §2 and UPGRADING.md are full of accurate historical versions.
#   - Only in a trailing footer — the last 10 lines. A version quoted in the
#     body is describing something, not claiming currency.
#   - docs/archive/ and docs/dev/ are excluded. A stale version there is the
#     point of the file: it is a snapshot of the tree at that release.
footer_re='zmodu \*?\*?v[0-9]+\.[0-9]+\.[0-9]+'
while IFS= read -r doc; do
  [[ -n "$doc" ]] || continue
  while IFS= read -r hit; do
    [[ -n "$hit" ]] || continue
    for dv in $(printf '%s\n' "$hit" | grep -oE "$footer_re" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+'); do
      if [[ "$dv" != "$VERSION" ]]; then
        echo "check-version: $doc declares itself as v$dv, expected v$VERSION -> $hit" >&2
        echo "check-version: update the footer, or delete it — a version that cannot be kept current is worse than none" >&2
        fail=1
      fi
    done
  done <<<"$(tail -10 "$doc" | grep -nE "$footer_re" | sed 's/^/  /')"
done <<EOF
$(find docs -name '*.md' -not -path 'docs/archive/*' -not -path 'docs/dev/*' 2>/dev/null | sort)
EOF

# ── tools/ (the released `zmodu` CLI) ────────────────────────────────────────
# Versions there are *shipped*, not documentation: the CLI writes them into the
# projects it generates. `zmodu scaffold` once embedded "v0.13.9" plus a
# placeholder dependency hash, so every generated project failed to fetch the
# framework. Every framework version must be derived from build.zig.zon
# (build_options.ZMODU_VERSION). Versions that legitimately belong to something
# else are allow-listed in `allowed_version` below.
TOOLS=tools
tools_grep() {
  grep -rnE "$1" -I --exclude-dir=.zig-cache --exclude-dir=zig-out --exclude-dir=.zig-local-cache --exclude-dir=.zig-global-cache "$TOOLS" 2>/dev/null || true
}

# 1. Framework-shaped pins must be the current release.
pin_re='(zmodu v|zmodu v|tags/v|zmodu-)[0-9]+\.[0-9]+\.[0-9]+'
while IFS= read -r hit; do
  [[ -n "$hit" ]] || continue
  for pv in $(printf '%s\n' "$hit" | grep -oE "$pin_re" | sed -E 's/^.*[v-]([0-9]+\.[0-9]+\.[0-9]+)$/\1/'); do
    if [[ "$pv" != "$VERSION" ]]; then
      echo "check-version: tools/ pins framework $pv, expected $VERSION -> $hit" >&2
      fail=1
    fi
  done
done <<<"$(tools_grep "$pin_re" | grep -v 'zmodu_zon_hash')"

# 2. Any other 0.x.y literal must be deliberate (see allowed_version) — and must
#    be a real version reference. A fixture inside a `test { … }` block is not;
#    everything else (comments and `\\…` template lines included) still is.
LEX="$ROOT/scripts/lib/zig-scan.awk"
[[ -f "$LEX" ]] || { echo "check-version: scanner not found: $LEX" >&2; exit 1; }
in_test_block() {
  local hit="$1" file lineno
  file="${hit%%:*}"; lineno="${hit#*:}"; lineno="${lineno%%:*}"
  [[ "$file" == *.zig ]] || return 1     # test blocks exist only in Zig sources
  [[ -f "$file" ]] || return 1
  # Only an exact "test" suppresses a hit; a `missing` answer (shortened file)
  # keeps it, so the filter can never lose a real reference by accident.
  [[ "$(awk -v mode=at-test -v want="$lineno" -f "$LEX" "$file" || true)" == "test" ]]
}
allowed_version() {
  case "$1" in
    "$VERSION") return 0 ;;
    0.17.0 | 0.17.1) return 0 ;;             # Zig toolchain (0.17.1 = current CI pin)
    0.1.0) return 0 ;;                       # version of the generated project itself
    0.2.0) return 0 ;;                       # .life evolve sample versions
    0.13.1) return 0 ;;                      # historical note ("wildcard ... after v0.13.1")
    0.14.0 | 0.15.0 | 0.15.2 | 0.15.4) return 0 ;; # marketplace min_version floors
    *) return 1 ;;
  esac
}
while IFS= read -r hit; do
  [[ -n "$hit" ]] || continue
  # The scaffold's dependency hash is version-tagged by construction
  # ('zmodu-<version>-<payload>'); its lag behind a fresh bump is reported as a
  # WARN in section 4, not a "hard-coded version" to derive from ZMODU_VERSION.
  [[ "$hit" == *zmodu_zon_hash* ]] && continue
  in_test_block "$hit" && continue
  for lv in $(printf '%s\n' "$hit" | grep -oE 'v?0\.[0-9]+\.[0-9]+' | sed 's/^v//'); do
    if ! allowed_version "$lv"; then
      echo "check-version: tools/ hard-codes version $lv -> $hit" >&2
      echo "check-version: derive it from ZMODU_VERSION, or allow it in scripts/check-version.sh" >&2
      fail=1
    fi
  done
done <<<"$(tools_grep '(^|[^0-9A-Za-z_.])v?0\.[0-9]+\.[0-9]+')"

# 3. The CLI package version must track the framework version it generates for.
tools_version="$(sed -n 's/^    \.version = "\([0-9.]*\)",$/\1/p' "$TOOLS/zmodu/build.zig.zon" | head -1)"
if [[ "$tools_version" != "$VERSION" ]]; then
  echo "check-version: $TOOLS/zmodu/build.zig.zon is $tools_version, expected $VERSION" >&2
  fail=1
fi

# 4. The scaffold dependency hash is release-specific, so it can only be
#    verified by shape: it must be addressed to $VERSION (check 1) and must not
#    be a repeated-character placeholder.
hash_payload="$(sed -n 's/^const zmodu_zon_hash = "zmodu-[0-9.]*-\(.*\)";$/\1/p' "$TOOLS/zmodu/src/main.zig" | head -1)"
if [[ -z "$hash_payload" ]]; then
  echo "check-version: $TOOLS/zmodu/src/main.zig: no parseable zmodu_zon_hash" >&2
  fail=1
else
  payload_body="${hash_payload%%=*}"
  if [[ -z "$(printf '%s' "$payload_body" | tr -d "${payload_body%"${payload_body#?}"}")" ]]; then
    echo "check-version: $TOOLS/zmodu/src/main.zig: zmodu_zon_hash is a placeholder" >&2
    fail=1
  fi
  # The hash can only be regenerated once the tag exists, so a lagging version is
  # a WARN, not a failure (see the comment above the comptime check in main.zig).
  hash_ver="$(sed -n 's/^const zmodu_zon_hash = "zmodu-\([0-9][0-9.]*\)-.*";$/\1/p' "$TOOLS/zmodu/src/main.zig" | head -1)"
  if [[ -n "$hash_ver" && "$hash_ver" != "$VERSION" ]]; then
    echo "check-version: WARN: scaffold pins zmodu-$hash_ver; after tag v$VERSION is pushed, regenerate it:" >&2
    echo "check-version: WARN:   cd tools/zmodu && zig build --fetch   (paste the 'expected .hash' value)" >&2
  fi
fi

if [[ "$fail" -ne 0 ]]; then
  echo "check-version: run scripts/bump-version.sh to sync all files" >&2
  exit 1
fi
echo "check-version: OK ($VERSION consistent across docs and tools/)"
