#!/usr/bin/env bash
export GIT_OPTIONAL_LOCKS=0
# Codex SessionStart (compact) context recovery.
set -u

# Sibling first; only the pinned in-place layout may use the canonical core.
dir=$(unset CDPATH; cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
rt=$(unset CDPATH; [ -n "${TRELLIS_ROOT:-}" ] && cd -P -- "$TRELLIS_ROOT" 2>/dev/null && pwd -P)
deps="$dir/lib/deps.sh"
core="$dir/lib/post-compact-context-core.sh"
if [ ! -f "$core" ] && [ -n "$rt" ] && [ "$dir" = "$rt/core-rules/codex/hooks" ]; then
  core="$dir/../../hooks/lib/post-compact-context-core.sh"
fi
[ -f "$core" ] || { echo "post-compact-context: missing core at $core — re-run sync-hooks" >&2; exit 1; }
# shellcheck disable=SC1090,SC1091
. "$core" "$deps"
