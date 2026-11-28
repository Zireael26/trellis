#!/usr/bin/env bash
export GIT_OPTIONAL_LOCKS=0
# Codex PreToolUse (Bash) PR base recorder.
set -u

# Sibling first; only the pinned in-place layout may use the canonical core.
dir=$(unset CDPATH; cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
rt=$(unset CDPATH; [ -n "${TRELLIS_ROOT:-}" ] && cd -P -- "$TRELLIS_ROOT" 2>/dev/null && pwd -P)
deps="$dir/lib/deps.sh"
core="$dir/lib/pr-gate-shiftleft-core.sh"
if [ ! -f "$core" ] && [ -n "$rt" ] && [ "$dir" = "$rt/core-rules/codex/hooks" ]; then
  core="$dir/../../hooks/lib/pr-gate-shiftleft-core.sh"
fi
[ -f "$core" ] || exit 0
# shellcheck disable=SC1090,SC1091
. "$core" "$deps"
