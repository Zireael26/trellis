#!/usr/bin/env bash
export GIT_OPTIONAL_LOCKS=0
# Claude PostToolUse adapter for the shared read-credit tracker.
set -u

input=$(cat)
lib_dir="$(dirname -- "${BASH_SOURCE[0]}")/lib"
require_sibling() {
  [ -f "$lib_dir/$1" ] || {
    echo "track-read: missing sibling lib at $lib_dir/$1 — re-run sync-hooks" >&2
    exit 1
  }
}
require_sibling deps.sh
# shellcheck source=core-rules/hooks/lib/deps.sh
. "$lib_dir/deps.sh" || exit 1
_se_require_jq track-read

require_sibling guard-rules.sh
# shellcheck source=core-rules/hooks/lib/guard-rules.sh
. "$lib_dir/guard-rules.sh" || exit 1
require_sibling track-read-core.sh
# shellcheck source=core-rules/hooks/lib/track-read-core.sh
. "$lib_dir/track-read-core.sh" || exit 1

# Preserve the Claude jq field stream and its per-field error bits.
_gr_jq_fields "$input" \
  '.tool_input.file_path // empty' \
  '.tool_name // empty' \
  '.tool_response | type' \
  'if (.tool_response | type) == "object" then
     ((.tool_response.error // "") != "")
     or ((.tool_response.is_error // false) == true)
     or ((.tool_response.tool_use_error // "") != "")
   else empty end' \
  'if (.tool_response | type) == "string" then .tool_response else empty end' \
  '.transcript_path // empty' \
  '.session_id // empty'

project_dir=$(_se_project_dir)
target=$(_tr_normalize_target "$project_dir" "${GR_FV[0]}") || exit 0
case "${GR_FV[1]}" in
  Edit|Write|MultiEdit)
    # Test error keys on an object, not the text of the echoed source.
    # For string responses alone, the generated edit markers signal failure.
    case "${GR_FE[2]}:${GR_FV[2]}" in
      0:object)
        if [ "${GR_FE[3]}" = 0 ] && [ "${GR_FV[3]##*$'\n'}" = true ]; then exit 0; fi ;;
      0:string)
        response=${GR_FV[4]}
        [ "${GR_FE[4]}" = 0 ] || response=""
        if _gr_edit_failed "$response"; then exit 0; fi ;;
    esac ;;
  Read|'') ;;   # Claude Read bodies are not status; allow legacy unnamed events.
  *) exit 0 ;;  # Shell/unknown tools get no credit, even with file_path.
esac
[ "${GR_FE[5]}" = 0 ] && [ "${GR_FE[6]}" = 0 ] || exit 0
_tr_record_target "$target" "$project_dir" /.claude "${GR_FV[5]}" "${GR_FV[6]}"
