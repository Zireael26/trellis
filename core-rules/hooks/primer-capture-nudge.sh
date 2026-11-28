#!/usr/bin/env bash
export GIT_OPTIONAL_LOCKS=0
# Claude Stop primer-capture advisory.
set -u

hook_dir="${BASH_SOURCE[0]%/*}"
[ "$hook_dir" != "${BASH_SOURCE[0]}" ] || hook_dir=.
deps="$hook_dir/lib/deps.sh"
core="$hook_dir/lib/primer-capture-nudge-core.sh"
[ -f "$core" ] || exit 0
# shellcheck disable=SC1090,SC1091
. "$core" "$deps" claude "$@"
