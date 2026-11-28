#!/usr/bin/env bash
export GIT_OPTIONAL_LOCKS=0
# Claude SessionStart (compact) context recovery.
set -u

hook_dir="${BASH_SOURCE[0]%/*}"
[ "$hook_dir" != "${BASH_SOURCE[0]}" ] || hook_dir=.
deps="$hook_dir/lib/deps.sh"
core="$hook_dir/lib/post-compact-context-core.sh"
[ -f "$core" ] || { echo "post-compact-context: missing core at $core — re-run sync-hooks" >&2; exit 1; }
# shellcheck disable=SC1090,SC1091
. "$core" "$deps"
