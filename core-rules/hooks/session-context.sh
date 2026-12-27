#!/usr/bin/env bash
export GIT_OPTIONAL_LOCKS=0
# Claude SessionStart adapter. The sibling core assembles the context.
set -u

dir=$(unset CDPATH; cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P) || exit 0

deps="$dir/lib/deps.sh"
core="$dir/lib/session-context-core.sh"
for lib in "$deps" "$core"; do
  [ -f "$lib" ] || { echo "session-context: missing sibling lib at $lib — re-run sync-hooks" >&2; exit 1; }
done
# shellcheck source=lib/deps.sh disable=SC1091
. "$deps"
_se_require_jq "session-context"
# shellcheck source=lib/session-context-core.sh disable=SC1091
. "$core" || exit 1

input=$(cat 2>/dev/null || true)
source=$(printf '%s' "$input" | jq -r '.source // "startup"')
case "$source" in
  startup|resume|fork) ;;
  *) exit 0 ;; # compact belongs to post-compact-context.sh
esac

# Only the executing payload can supply scripts/lib; never a mapped project.
scripts_lib=""
case "$dir" in
  */core-rules/hooks) scripts_lib="${dir%/core-rules/hooks}/scripts/lib" ;;
esac
project_dir="${CODEX_PROJECT_DIR:-${CLAUDE_PROJECT_DIR:-$PWD}}"
# The sentinel preserves trailing newlines through command substitution.
ctx="$(trellis_session_context "$project_dir" "$scripts_lib" "$dir/lib/task-context.sh" \
  "$dir/lib/verification-receipt.sh" "$dir/lib/hookspath-check.sh" && printf '.')" || exit 0
[ -n "${ctx%.}" ] || exit 0
jq -nc --arg ctx "${ctx%.}" --arg notice "$(_se_session_notice "${ctx%.}")" '
  {hookSpecificOutput: {hookEventName: "SessionStart", additionalContext: $ctx}}
  + (if $notice == "" then {} else {systemMessage: $notice} end)'
exit 0
