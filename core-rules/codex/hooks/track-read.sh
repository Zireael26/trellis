#!/usr/bin/env bash
export GIT_OPTIONAL_LOCKS=0
# Codex PostToolUse adapter for the shared read-credit tracker.
set -u

input=$(cat)
__h_dir=$(unset CDPATH; cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
__h_rt=$(unset CDPATH; [ -n "${TRELLIS_ROOT:-}" ] && cd -P -- "$TRELLIS_ROOT" 2>/dev/null && pwd -P)

__se_lib="$__h_dir/lib/deps.sh"
[ -f "$__se_lib" ] || { echo "track-read: missing sibling lib at $__se_lib — re-run sync-codex-hooks" >&2; exit 1; }
# shellcheck source=core-rules/codex/hooks/lib/deps.sh
. "$__se_lib" || exit 1
_se_require_jq track-read

__gr_lib="$__h_dir/lib/guard-rules.sh"
[ -f "$__gr_lib" ] || { echo "track-read: missing sibling lib at $__gr_lib — re-run sync-codex-hooks" >&2; exit 1; }
# shellcheck source=core-rules/codex/hooks/lib/guard-rules.sh
. "$__gr_lib" || exit 1

# Sibling first; only the declared runtime may use the in-place fallbacks
# (spec 055 R1.1). Never source a project-controlled hooks/lib/.
__ta_lib="$__h_dir/lib/action-normalize.sh"
if [ ! -f "$__ta_lib" ] && [ -n "$__h_rt" ] && [ "$__h_dir" = "$__h_rt/core-rules/codex/hooks" ]; then
  __ta_lib="$__h_dir/../../hooks/lib/action-normalize.sh"
fi
[ -f "$__ta_lib" ] || exit 0
# shellcheck source=core-rules/hooks/lib/action-normalize.sh
. "$__ta_lib" || exit 0

__tr_lib="$__h_dir/lib/track-read-core.sh"
if [ ! -f "$__tr_lib" ] && [ -n "$__h_rt" ] && [ "$__h_dir" = "$__h_rt/core-rules/codex/hooks" ]; then
  __tr_lib="$__h_dir/../../hooks/lib/track-read-core.sh"
fi
[ -f "$__tr_lib" ] || { echo "track-read: missing sibling lib at $__tr_lib — re-run sync-codex-hooks" >&2; exit 1; }
# shellcheck source=core-rules/hooks/lib/track-read-core.sh
. "$__tr_lib" || exit 1

_ta_guard_fields post_action "$input" "$GR_EDIT_FAILURE_RE" "$GR_EDIT_FAILURE_FLAGS" || exit 0
case "$TA_FAMILY" in
  file_read|file_mutation) [ "$TA_STATUS" != failed ] || exit 0 ;;
  *) exit 0 ;;  # No credit for shell commands or unstructured tools.
esac

project_dir=$(_se_project_dir)
action_cwd=$TA_CWD
[ -d "$action_cwd" ] || action_cwd=$project_dir
namespace=$(_se_harness_home "")  # Fixed suffix for the common repo root.
for i in "${!TA_OPS[@]}"; do
  case "${TA_OPS[i]}" in
    read|create|update) path=${TA_PATHS[i]} ;;
    rename) path=${TA_DESTS[i]} ;;
    *) continue ;;  # Delete earns no credit.
  esac
  target=$(_tr_normalize_target "$action_cwd" "$path") || continue
  _tr_record_target "$target" "$project_dir" "$namespace" "$TA_TP" "$TA_SID"
done
exit 0
