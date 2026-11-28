#!/usr/bin/env bash
export GIT_OPTIONAL_LOCKS=0
# Claude PreToolUse (Bash) PR base recorder.
set -u

hook_dir="${BASH_SOURCE[0]%/*}"
[ "$hook_dir" != "${BASH_SOURCE[0]}" ] || hook_dir=.
deps="$hook_dir/lib/deps.sh"
core="$hook_dir/lib/pr-gate-shiftleft-core.sh"
[ -f "$core" ] || exit 0
# shellcheck disable=SC1090,SC1091
. "$core" "$deps"
