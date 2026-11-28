#!/usr/bin/env bash
export GIT_OPTIONAL_LOCKS=0
# Claude PreToolUse adapter (Edit|MultiEdit|Write).
set -u

input=$(cat)
lib_dir="$(dirname -- "${BASH_SOURCE[0]}")/lib"
[ -f "$lib_dir/deps.sh" ] && [ -r "$lib_dir/deps.sh" ] || {
  echo "reread-guard: missing sibling lib at $lib_dir/deps.sh — re-run sync-hooks" >&2
  exit 2
}
# shellcheck source=core-rules/hooks/lib/deps.sh
. "$lib_dir/deps.sh" || exit 2
_se_require_jq "reread-guard" block

[ -f "$lib_dir/reread-guard-core.sh" ] && [ -r "$lib_dir/reread-guard-core.sh" ] || {
  echo "reread-guard: missing sibling lib at $lib_dir/reread-guard-core.sh — re-run sync-hooks" >&2
  exit 2
}
# shellcheck source=core-rules/hooks/lib/reread-guard-core.sh
. "$lib_dir/reread-guard-core.sh" || exit 2
_rg_load_policy_deps "$lib_dir" sync-hooks

# Retain Claude's jq field/stream semantics, including the per-field error bits.
_gr_jq_fields "$input" '.tool_input.file_path // empty' '.transcript_path // empty' '.session_id // empty'
[ -n "${GR_FV[0]}" ] || exit 0
RG_PROJECT_DIR=$(_se_project_dir)
RG_ACTION_CWD=$RG_PROJECT_DIR
RG_STATE_SUFFIX=/.claude/.reread-state
RG_TP=${GR_FV[1]} RG_SID=${GR_FV[2]} RG_ID_VALID=1
# shellcheck disable=SC2153 # GR_FE is populated by _gr_jq_fields in guard-rules.sh.
[ "${GR_FE[1]}" = 0 ] || { RG_TP=""; RG_ID_VALID=0; }
[ "${GR_FE[2]}" = 0 ] || { RG_SID=""; RG_ID_VALID=0; }

if ! _rg_check_target "${GR_FV[0]}"; then
  _gr_json_str "$RG_BLOCK_REASON"
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":%s}}\n' "$GR_JSON"
fi
