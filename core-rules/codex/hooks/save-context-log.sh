#!/usr/bin/env bash
export GIT_OPTIONAL_LOCKS=0
export DOCKER_HOST=unix:///nonexistent/docker.sock
unset DOCKER_CONTEXT CONTAINER_HOST
# Codex Stop context-log writer.
set -u

# Sibling first; only the pinned in-place layout may use the canonical core.
dir=$(unset CDPATH; cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
rt=$(unset CDPATH; [ -n "${TRELLIS_ROOT:-}" ] && cd -P -- "$TRELLIS_ROOT" 2>/dev/null && pwd -P)
deps="$dir/lib/deps.sh"
core="$dir/lib/save-context-log-core.sh"
if [ ! -f "$core" ] && [ -n "$rt" ] && [ "$dir" = "$rt/core-rules/codex/hooks" ]; then
  core="$dir/../../hooks/lib/save-context-log-core.sh"
fi
[ -f "$core" ] || { echo "save-context-log: missing core at $core — re-run sync-hooks" >&2; exit 1; }
# shellcheck disable=SC1090,SC1091
. "$core" "$deps" codex
