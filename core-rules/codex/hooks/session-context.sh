#!/usr/bin/env bash
export GIT_OPTIONAL_LOCKS=0
# Codex SessionStart adapter; also used by the pi/antigravity native bundle.
set -u

dir=$(unset CDPATH; cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
[ -n "$dir" ] || exit 0
rt=$(unset CDPATH; [ -n "${TRELLIS_ROOT:-}" ] && cd -P -- "$TRELLIS_ROOT" 2>/dev/null && pwd -P)

deps="$dir/lib/deps.sh"
# Mapped copies use siblings. Only the declared runtime may fall back (R1.1).
core="$dir/lib/session-context-core.sh"
if [ ! -f "$core" ] && [ -n "$rt" ] && [ "$dir" = "$rt/core-rules/codex/hooks" ]; then
  core="$dir/../../hooks/lib/session-context-core.sh"
fi
for lib in "$deps" "$core"; do
  [ -f "$lib" ] || { echo "session-context: missing sibling lib at $lib — re-run sync-codex-hooks" >&2; exit 1; }
done
# shellcheck source=lib/deps.sh disable=SC1091
. "$deps"
_se_require_jq "session-context"
# shellcheck source=../../hooks/lib/session-context-core.sh disable=SC1091
. "$core" || exit 1

input=$(cat 2>/dev/null || true)
source=$(printf '%s' "$input" | jq -r '.source // "startup"')
case "$source" in
  startup|resume|fork) ;;
  *) exit 0 ;; # compact belongs to post-compact-context.sh
esac

scripts_lib=""
if [ -n "$rt" ] && [ "$dir" = "$rt/core-rules/codex/hooks" ]; then
  scripts_lib="$rt/scripts/lib"
fi
task_lib="$dir/lib/task-context.sh"
if [ ! -f "$task_lib" ] && [ -n "$rt" ] && [ "$dir" = "$rt/core-rules/codex/hooks" ]; then
  task_lib="$dir/../../hooks/lib/task-context.sh"
fi
receipt_lib="$dir/lib/verification-receipt.sh"
if [ ! -f "$receipt_lib" ] && [ -n "$rt" ] && [ "$dir" = "$rt/core-rules/codex/hooks" ]; then
  receipt_lib="$dir/../../hooks/lib/verification-receipt.sh"
fi
hookspath_lib="$dir/lib/hookspath-check.sh"
if [ ! -f "$hookspath_lib" ] && [ -n "$rt" ] && [ "$dir" = "$rt/core-rules/codex/hooks" ]; then
  hookspath_lib="$dir/../../hooks/lib/hookspath-check.sh"
fi

project_dir="${CODEX_PROJECT_DIR:-${CLAUDE_PROJECT_DIR:-$PWD}}"
# The sentinel preserves trailing newlines through command substitution.
ctx="$(trellis_session_context "$project_dir" "$scripts_lib" "$task_lib" "$receipt_lib" "$hookspath_lib" && printf '.')" || exit 0
[ -n "${ctx%.}" ] || exit 0
jq -nc --arg ctx "${ctx%.}" --arg notice "$(_se_session_notice "${ctx%.}")" '
  {hookSpecificOutput: {hookEventName: "SessionStart", additionalContext: $ctx}}
  + (if $notice == "" then {} else {systemMessage: $notice} end)'
exit 0
