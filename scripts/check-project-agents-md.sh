#!/usr/bin/env bash
# The root rule "project AGENTS.md (CLAUDE.md accepted as legacy fallback):
# project-specific rules only, no duplication of the parent layer, target
# <5 KB" as a warn-class check; trellis doctor reports it per project
# (hc_project_rules).
#
# The measured file is the first regular (non-symlink) AGENTS.md or CLAUDE.md
# at the project root; attached projects often link one to the other.
# A duplicate is a line of 40 or more characters (after trimming list markers
# and whitespace) that also appears in the parent rules file.
#
# Usage: check-project-agents-md.sh <project-root> [parent-rules-file]
# Exit 0 clean or no project rules file, 1 findings.
set -euo pipefail

project=${1:?usage: check-project-agents-md.sh <project-root> [parent-rules-file]}
parent=${2:-$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/core-rules/AGENTS.md}
budget=${TRELLIS_PROJECT_RULES_BUDGET:-5120}

target=""
for name in AGENTS.md CLAUDE.md; do
  if [ -f "$project/$name" ] && [ ! -L "$project/$name" ]; then
    target="$project/$name"
    break
  fi
done
[ -n "$target" ] || exit 0

status=0
bytes=$(wc -c < "$target" | tr -d '[:space:]')
if [ "$bytes" -gt "$budget" ]; then
  echo "project-rules: ${target##*/} is $bytes bytes (target: under $budget)"
  status=1
fi

if [ -f "$parent" ]; then
  dups=$(awk '
    function norm(s) {
      sub(/^[[:space:]]*([-*][[:space:]]+)?/, "", s)
      gsub(/[[:space:]]+/, " ", s)
      sub(/ $/, "", s)
      return s
    }
    NR == FNR { k = norm($0); if (length(k) >= 40) seen[k] = 1; next }
    { k = norm($0); if (length(k) >= 40 && (k in seen)) printf "  %d: %s\n", FNR, substr(k, 1, 100) }
  ' "$parent" "$target")
  if [ -n "$dups" ]; then
    echo "project-rules: ${target##*/} repeats the parent layer verbatim:"
    printf '%s\n' "$dups"
    status=1
  fi
fi
exit "$status"
