#!/usr/bin/env bash
export GIT_OPTIONAL_LOCKS=0
# Claude PreToolUse adapter (Edit|MultiEdit|Write). Claude runs no reread-guard
# (N-RG), but its two state-store denials stay: override records under
# $TRELLIS_HOME/state/reread-overrides are written only by
# `trellis reread override`, and gate verdicts under state/gate-verdicts only by
# the process gate. Same rules and reasons as reread-guard (lib/guard-rules.sh;
# native read_state::state_guard_stage), and no read credit or autonomy.
set -u

input=$(cat)
lib_dir="$(dirname -- "${BASH_SOURCE[0]}")/lib"
for __sg_lib in deps.sh guard-rules.sh; do
  [ -f "$lib_dir/$__sg_lib" ] && [ -r "$lib_dir/$__sg_lib" ] || {
    echo "state-guard: missing sibling lib at $lib_dir/$__sg_lib — re-run sync-hooks" >&2
    exit 2
  }
done
# shellcheck source=core-rules/hooks/lib/deps.sh
. "$lib_dir/deps.sh" || exit 2
_se_require_jq "state-guard" block
# shellcheck source=core-rules/hooks/lib/guard-rules.sh
. "$lib_dir/guard-rules.sh" || exit 2

deny() {
  _gr_json_str "state-guard: BLOCKED edit of $1"
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":%s}}\n' "$GR_JSON"
  exit 0
}

# Anything this guard cannot read or resolve is refused: an unparsable event,
# a control character in the path (a TAB or NEWLINE segment can hide a "..";
# Pi refuses them too), a path that does not normalise, or one whose symlinks
# cannot be followed to the place a write would reach.
# The second field classifies the raw value before any trimming: one event,
# with a string path free of control characters, or none at all.
_gr_jq_fields "$input" '.tool_input.file_path // empty' \
  '.tool_input.file_path | if . == null then "none" elif type != "string" then "type" elif (explode | any(. < 32 or . == 127)) then "ctrl" else "ok" end'
[ "${GR_FE[0]:-1}" = 0 ] && [ "${GR_FE[1]:-1}" = 0 ] || deny "an unreadable tool event — state-guard cannot tell what it writes."
case "${GR_FV[1]}" in
  none) exit 0 ;;
  ok) ;;
  ctrl) deny "a path with a control character — state-guard cannot match it safely." ;;
  *) deny "a tool event whose path is not one string — state-guard cannot tell what it writes." ;;
esac
target=${GR_FV[0]}
[ -n "$target" ] || exit 0
case "$target" in
  /*) ;;
  *) target="$(_se_project_dir)/$target" ;;
esac
# Resolve the path as given, not its lexical normal form: a ".." after a
# symlink climbs from the link's target, not from the link.
real=$(_gr_resolve_for_write "$target") ||
  deny "$target — its symlinks cannot be resolved, so it cannot be shown to stay outside the Trellis state stores."
target=$(_se_normpath "$target") && [ -n "$target" ] || deny "${GR_FV[0]} — the path cannot be normalised."

if _gr_reread_override_path "$target" || _gr_reread_override_path "$real"; then
  deny "$target — reread override records are written only by trellis reread override --session <id> --reason <why>."
elif _gr_gate_verdict_path "$target" || _gr_gate_verdict_path "$real"; then
  deny "$target — gate verdicts and their execution logs are written only by the process gate."
fi
exit 0
