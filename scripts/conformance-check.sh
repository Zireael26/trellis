#!/usr/bin/env bash
# conformance-check.sh — verify that file paths cited by Trellis spec docs
# actually exist in the repo. Plan task P3.6 (audit §3.10 / doc-drift table).
#
# Scope (intentionally narrow for the first cut):
#   - inline-code refs of the form `path/to/file` where path/to looks like
#     a Trellis directory we control (core-rules/, scripts/, optional private
#     prompt trees,
#     docs/, audits/, .claude/, .github/, recon.md, engineering-process.md).
#   - emits one finding per missing reference: source doc, line, broken ref.
#   - exits non-zero if any miss is found.
#
# Out of scope (deferred to follow-up):
#   - env-var existence (would need bash AST or shellcheck-style parsing)
#   - function-name existence (same)
#   - cross-doc URL refs
#
# Usage:
#   trellis conformance [--quiet]
# Designed to be cheap (~1s) so it can run on every PR.

set -euo pipefail

SCRIPT_DIR="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT="$(CDPATH='' cd "$SCRIPT_DIR/.." && pwd -P)"

QUIET=false
[ "${1:-}" = "--quiet" ] && QUIET=true

# Spec docs to scan (prioritized to the audit's named set).
# DELIBERATE BOUNDARY: specs/*/ is NOT scanned, and that is not an oversight.
# Measured 2026-07-30: specs/ carries 1,181 path-shaped references, 374 of which do not
# resolve — almost entirely legitimate documentation idioms rather than rot (placeholders
# like `specs/NNN/tasks.md`, subdir-relative paths like `lib/deps.sh`, elisions like
# `codex/.../reread-guard.bats`). Including them would mean rewriting 374 references
# across 42 historical spec documents to buy very little: spec docs are records, while the
# live doctrine surfaces below are the ones an agent actually loads and acts on.
# If you widen this list, add a path-shape and placeholder heuristic first.
SPEC_DOCS=(
  "$ROOT/core-rules/AGENTS.md"
  "$ROOT/core-rules/hooks.md"
  "$ROOT/core-rules/inheritance.md"
  "$ROOT/core-rules/skills/process-gate/SKILL.md"
  "$ROOT/engineering-process.md"
  "$ROOT/recon.md"
  "$ROOT/docs/UPGRADING.md"
  "$ROOT/core-rules/commands/trellis-doctor.md"
  "$ROOT/AGENT_SETUP.md"
  "$ROOT/AGENT_ONBOARD_PROJECT.md"
  "$ROOT/README.md"
)
if [ -f "$ROOT/docs/MIGRATING-LOCAL-FLEETS.md" ]; then
  SPEC_DOCS+=("$ROOT/docs/MIGRATING-LOCAL-FLEETS.md")
fi

# The compatibility boundary that kept `registry.md`/`blacklist.md` in this
# scan closed at v1.0.0-rc.25: the tracked inventory was removed, so neither is
# a live path contract and neither is a repo-root file this linter can resolve.
# Both are gone from SPEC_DOCS and from SINGLE_FILES below. A doc that still
# cites them as repository paths is therefore a MISS, which is the point.
# CHANGELOG entries are historical records, not live path contracts.
# Operator clones may carry a private prompt tree. Public-template clones do
# not, so only include these documents when the subtree is actually present.
if [ -d "$ROOT/scheduled-tasks" ]; then
  SPEC_DOCS+=(
    "$ROOT/scheduled-tasks/README.md"
    "$ROOT/scheduled-tasks/fleet-process-audit/prompt.md"
  )
fi

# Add references/*.md under process-gate
while IFS= read -r f; do SPEC_DOCS+=("$f"); done < <(find "$ROOT/core-rules/skills/process-gate/references" -name '*.md' -type f 2>/dev/null)

# Roots we consider "ours" — refs starting with these are repo-rooted and
# should resolve to a real file at the repo root. Project-relative paths
# (.claude/, .codex/, .husky/, .agents/, AGENTS.md, gotchas.md,
# context-log.md, project-side CLAUDE.md) are NOT in this set — they live
# inside registered projects, not at the Trellis canonical root.
PREFIXES=(
  "core-rules/"
  "scheduled-tasks/"
  "scripts/"
  "docs/"
  "audits/"
  ".github/"
)

# Single-file refs (not directory-prefixed) — repo-root files only.
SINGLE_FILES=(
  "recon.md"
  "engineering-process.md"
  "CHANGELOG.md"
  "trellis.config.json"
  "security-gate-plan.md"
)

is_ours() {
  local path="$1"
  for p in "${PREFIXES[@]}"; do
    case "$path" in "$p"*) return 0 ;; esac
  done
  for f in "${SINGLE_FILES[@]}"; do
    [ "$path" = "$f" ] && return 0
  done
  return 1
}

# Strip a path of trailing markdown punctuation, line-numbers, anchors,
# fragments. Returns the bare path.
clean_path() {
  local p="$1"
  # Drop trailing :NN line refs (most common)
  p="${p%%:[0-9]*}"
  # Drop trailing anchors
  p="${p%%#*}"
  # Drop wildcards (we don't try to glob-resolve)
  case "$p" in
    *\**) return 1 ;;
  esac
  # Drop trailing punctuation
  p="${p%%[],.;:]}"
  printf '%s' "$p"
}

miss_count=0
ref_count=0
checked_files=0
scan_errors=0

for doc in "${SPEC_DOCS[@]}"; do
  [ -f "$doc" ] || continue
  checked_files=$((checked_files + 1))
  rel_doc="${doc#"$ROOT"/}"
  doc_dir="$(dirname "$doc")"

  # A failed read or NUL-bearing/UTF-16 document cannot certify an empty scan.
  if [ ! -r "$doc" ] || ! (LC_ALL=C tr -d '\000' < "$doc" | cmp -s "$doc" -); then
    printf 'conformance-check: could not read or non-text document: %s\n' "$rel_doc" >&2
    scan_errors=$((scan_errors + 1))
    continue
  fi
  lines_tmp="$(mktemp)"
  grep_rc=0
  LC_ALL=C grep -an '`' "$doc" > "$lines_tmp" || grep_rc=$?
  if [ "$grep_rc" -gt 1 ]; then
    printf 'conformance-check: could not read document: %s\n' "$rel_doc" >&2
    scan_errors=$((scan_errors + 1))
    rm -f "${lines_tmp:?}"
    continue
  fi

  # Extract `inline-code` spans, one per line. Match content between
  # backticks. Then for each, decide if it's a path we want to check.
  while IFS= read -r line; do
    line_num="${line%%:*}"
    line_body="${line#*:}"
    # Find all `...` spans on this line. Use a portable awk loop.
    spans_tmp=$(mktemp)
    printf '%s' "$line_body" | awk '
      {
        n = length($0); i = 1
        while (i <= n) {
          a = index(substr($0, i), "`")
          if (a == 0) break
          a += i - 1
          rest = substr($0, a+1)
          b = index(rest, "`")
          if (b == 0) break
          span = substr($0, a+1, b-1)
          print span
          i = a + b + 1
        }
      }
    ' > "$spans_tmp"
    while IFS= read -r span; do
      # Absolute operator checkout paths are not portable repo references.
      # Only inspect paths containing one of our root prefixes; generic home
      # examples and unrelated absolute system paths remain out of scope.
      case "$span" in
        /Users/*|/home/*)
          home_tail="${span#/Users/}"
          home_tail="${home_tail#/home/}"
          case "${home_tail%%/*}" in me|example|user|you) continue ;; esac
          absolute_path="${span%%[[:space:]]*}"
          for prefix in "${PREFIXES[@]}"; do
            case "$absolute_path" in
              *"/$prefix"*)
                echo "MISS: $rel_doc:$line_num — \`$absolute_path\` (absolute checkout path)"
                ref_count=$((ref_count + 1))
                miss_count=$((miss_count + 1))
                continue 2 ;;
            esac
          done
          continue ;;
      esac
      span="${span#./}"
      # Preserve real filenames with spaces; otherwise inspect the command's
      # first token rather than dropping path-bearing commands wholesale.
      if [ ! -e "$ROOT/$span" ] && [ ! -e "$doc_dir/$span" ]; then
        span="${span%%[[:space:]]*}"
      fi
      is_ours "$span" || continue
      # Clean path
      cleaned=$(clean_path "$span") || continue
      [ -z "$cleaned" ] && continue
      # Skip directory-only patterns.
      case "$cleaned" in
        */) continue ;;  # trailing slash patterns are often globs
      esac
      # Skip template patterns (NNNN, YYYY-MM-DD, <name>, etc.)
      case "$cleaned" in
        *\<*|*\>*|*NNNN*|*YYYY*|*XXXX*) continue ;;
      esac
      # Allowlisted: refs that genuinely describe project-local paths
      # (not Trellis canonical repo-root paths). Add here when a spec doc legitimately
      # cites a path that exists only inside a registered project.
      case "$rel_doc:$cleaned" in
        "core-rules/skills/process-gate/references/docs.md:docs/EPM.md") continue ;;
        # spec 023: onboarding seeds this wrapper INTO each registered project.
        # Trellis owns only the template it is generated from,
        # core-rules/templates/shared-infra-preflight.sh, so the seeded path
        # exists in every consumer and deliberately not here.
        "engineering-process.md:scripts/local-infra-preflight.sh") continue ;;
        "docs/local-development-infrastructure.md:scripts/local-infra-preflight.sh") continue ;;
        "AGENT_ONBOARD_PROJECT.md:scripts/local-infra-preflight.sh") continue ;;
        "engineering-process.md:tools/local-infra-preflight.sh") continue ;;
        "docs/local-development-infrastructure.md:tools/local-infra-preflight.sh") continue ;;
        "AGENT_ONBOARD_PROJECT.md:tools/local-infra-preflight.sh") continue ;;
        "docs/UPGRADING.md:core-rules/hooks/spec-gate.sh") continue ;;
        "docs/UPGRADING.md:core-rules/codex/hooks/spec-gate.sh") continue ;;
      esac
      ref_count=$((ref_count + 1))
      # Try repo-root resolution first; fall back to doc-relative for
      # skill-internal refs like `scripts/check-pr.sh` inside SKILL.md.
      if [ -e "$ROOT/$cleaned" ]; then
        continue
      fi
      if [ -e "$doc_dir/$cleaned" ]; then
        continue
      fi
      echo "MISS: $rel_doc:$line_num — \`$cleaned\`"
      miss_count=$((miss_count + 1))
    done < "$spans_tmp"
    rm -f "${spans_tmp:?}"
  done < "$lines_tmp"
  rm -f "${lines_tmp:?}"
done

if [ "$miss_count" -gt 0 ] || [ "$scan_errors" -gt 0 ]; then
  echo
  echo "conformance-check: $miss_count missing references, $scan_errors unreadable/non-text docs across $checked_files spec docs ($ref_count refs scanned)" >&2
  exit 1
fi

if ! $QUIET; then
  echo "conformance-check: clean ($checked_files spec docs, $ref_count refs scanned)"
fi
