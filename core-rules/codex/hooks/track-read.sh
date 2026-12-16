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
  file_read|file_mutation)
    # Apply explicit top-level envelope failure checks before any status shortcut.
    printf '%s' "$input" | jq -e '
      def env_failed:
        (.is_error? == true) or (.isError? == true)
        or (.success? == false) or (.ok? == false) or (.succeeded? == false)
        or ((.error? // "") != "") or ((.tool_use_error? // "") != "")
        or ((.status? | type) == "string" and (.status | test("^(error|failed|failure|denied|rejected|cancelled|canceled|aborted|timeout)$"; "i")))
        or ((.type? | type) == "string" and (.type | test("^(error|failed|failure)$"; "i")))
        or ((.exit_code? | type) == "number" and .exit_code != 0)
        or ((.exitCode? | type) == "number" and .exitCode != 0)
        or (has("success") and .success != true)
        or (has("ok") and .ok != true)
        or (has("succeeded") and .succeeded != true)
        or (has("is_error") and .is_error != false)
        or (has("isError") and .isError != false)
        or (has("status") and ((.status | type) != "string" or (.status | test("^(ok|success|succeeded|completed)$"; "i") | not)))
        or (has("exit_code") and .exit_code != 0)
        or (has("exitCode") and .exitCode != 0);
      env_failed | not
    ' >/dev/null 2>&1 || exit 0
    case "$TA_STATUS" in
      succeeded) ;;
      failed) exit 0 ;;
      *)
        printf '%s' "$input" | jq -e '
          def non_aff_status:
            ((has("success") and .success != true)
             or (has("ok") and .ok != true)
             or (has("succeeded") and .succeeded != true)
             or (has("is_error") and .is_error != false)
             or (has("isError") and .isError != false)
             or (has("status") and ((.status | type) != "string" or (.status | test("^(ok|success|succeeded|completed)$"; "i") | not)))
             or (has("exit_code") and .exit_code != 0)
             or (has("exitCode") and .exitCode != 0));
          def aff_payload:
            (.error? == false)
            or ([.filePath?, .file_path?, .originalFile?, .structuredPatch?, .newString?, .oldString?, .file?, .content?, .contents?, .text?, .lines?, .output?, .stdout?, .data?] | any(. != null and . != false))
            or ((.type? | type) == "string" and (.type | length) > 0 and (.type | test("^(error|failed|failure)$"; "i") | not));
          (if (.tool_response // null) != null and .tool_response != false then .tool_response
           elif (.result // null) != null and .result != false then .result
           elif .tool_response == false or .result == false then false
           else null end) as $r
          | if $r == null then true
            elif ($r | type) == "string" then true
            elif ($r | type) == "boolean" then $r
            elif ($r | type) == "object" then ((($r | non_aff_status) | not) and ($r | aff_payload))
            else false end
        ' >/dev/null 2>&1 || exit 0 ;;
    esac ;;
  *) exit 0 ;;  # No credit for shell commands or unstructured tools.
esac

# Never grant partial read credit for a MultiEdit with a malformed edits container
# or non-null non-object edit entry (parity with native codex_post_targets).
if printf '%s' "$input" | jq -e '
  ((.tool_name // .toolName // .toolCall.name // "") | . == "MultiEdit" or . == "multi_edit")
  and ((.tool_input // .input // .toolCall.args // {}) | .edits as $e
       | if ($e == null) or ($e == false) then false
         elif (($e | type) == "array") or (($e | type) == "object") then
           ([$e[]] | any((. != null) and (type != "object")))
         else true end)
' >/dev/null 2>&1; then
  exit 0
fi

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
