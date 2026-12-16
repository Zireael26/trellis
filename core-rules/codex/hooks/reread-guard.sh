#!/usr/bin/env bash
export GIT_OPTIONAL_LOCKS=0
# Codex PreToolUse adapter (legacy Edit|MultiEdit|Write and native apply_patch).
set -u

input=$(cat)
__h_dir=$(unset CDPATH; cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
lib_dir="$__h_dir/lib"
[ -f "$lib_dir/deps.sh" ] && [ -r "$lib_dir/deps.sh" ] || {
  echo "reread-guard: missing sibling lib at $lib_dir/deps.sh — re-run sync-codex-hooks" >&2
  exit 2
}
# shellcheck source=core-rules/codex/hooks/lib/deps.sh
. "$lib_dir/deps.sh" || exit 2
_se_require_jq "reread-guard" block

# Shared libs are sibling-first, with fallback only from the exact runtime's
# Codex tree (spec 055 R1.1). Never traverse from a deployed .codex/hooks.
runtime_dir=$(unset CDPATH; [ -n "${TRELLIS_ROOT:-}" ] && cd -P -- "$TRELLIS_ROOT" 2>/dev/null && pwd -P)
core="$__h_dir/lib/reread-guard-core.sh"
if [ ! -f "$core" ] && [ -n "$runtime_dir" ] && [ "$__h_dir" = "$runtime_dir/core-rules/codex/hooks" ]; then
  core="$__h_dir/../../hooks/lib/reread-guard-core.sh"
fi
[ -f "$core" ] && [ -r "$core" ] || {
  echo "reread-guard: missing sibling lib at $core — re-run sync-codex-hooks" >&2
  exit 2
}
# shellcheck source=core-rules/hooks/lib/reread-guard-core.sh
. "$core" || exit 2
_rg_load_policy_deps "$lib_dir" sync-codex-hooks

__ta_lib="$__h_dir/lib/action-normalize.sh"
if [ ! -f "$__ta_lib" ] && [ -n "$runtime_dir" ] && [ "$__h_dir" = "$runtime_dir/core-rules/codex/hooks" ]; then
  __ta_lib="$__h_dir/../../hooks/lib/action-normalize.sh"
fi
_rg_normalizer_unavailable() {
  printf '{"decision":"block","reason":"reread-guard: missing action normalizer; refusing"}\n'
  echo "reread-guard: missing action normalizer; refusing — re-run sync-codex-hooks" >&2
  exit 2
}
[ -r "$__ta_lib" ] || _rg_normalizer_unavailable
# shellcheck source=core-rules/hooks/lib/action-normalize.sh
. "$__ta_lib" || _rg_normalizer_unavailable

_ta_guard_fields pre_action "$input" "$GR_EDIT_FAILURE_RE" "$GR_EDIT_FAILURE_FLAGS" || exit 0
[ "$TA_FAMILY" = file_mutation ] || exit 0
RG_PROJECT_DIR=$(_se_project_dir)
RG_ACTION_CWD=$TA_CWD
[ -d "$RG_ACTION_CWD" ] || RG_ACTION_CWD=$RG_PROJECT_DIR
RG_STATE_SUFFIX="$(_se_harness_home "")/.reread-state"
RG_TP=$TA_TP RG_SID=$TA_SID RG_ID_VALID=1
if [ "$TA_COVERAGE" != complete ]; then
  echo "reread-guard: incomplete native mutation envelope — $TA_DIAGNOSTIC; checking declared targets only" >&2
fi

_rg_emit_block() {
  _gr_json_str "$RG_BLOCK_REASON"
  printf '{"decision":"block","reason":%s}\n' "$GR_JSON"
  printf '%s\n' "$RG_BLOCK_REASON" >&2
  exit 2
}

for ((i = 0; i < ${#TA_OPS[@]}; i++)); do
  case "${TA_OPS[i]}" in
    create|update|delete) _rg_check_target "${TA_PATHS[i]}" || _rg_emit_block ;;
    rename) _rg_check_target "${TA_PATHS[i]}" "${TA_DESTS[i]}" || _rg_emit_block ;;
  esac
done
if [ "$TA_COVERAGE" != complete ] && [ "$TA_DIAGNOSTIC" = "MultiEdit contains a malformed edit entry or invalid path type" ]; then
  RG_BLOCK_REASON="reread-guard: BLOCKED malformed MultiEdit — one or more edit entries or paths could not be normalized safely."
  _rg_emit_block
fi
