#!/usr/bin/env bash
export GIT_OPTIONAL_LOCKS=0
# Codex UserPromptSubmit adapter (Codex >= 0.116.0; Trellis floor 0.159.0).
set -u
[ "${TRELLIS_REVIEW_IN_PROGRESS:-0}" != 1 ] || exit 0

_tb_notice() {
  printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"UserPromptSubmit","additionalContext":"turn-baseline degraded: the next Stop may not detect this turn; verify changes and receipts manually."}}'
}

DIR=$(unset CDPATH; cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
[ -n "$DIR" ] || { _tb_notice; exit 0; }
__h_rt=$(unset CDPATH; [ -n "${TRELLIS_ROOT:-}" ] && cd -P -- "$TRELLIS_ROOT" 2>/dev/null && pwd -P)
CORE="$DIR/lib/turn-baseline-core.sh"
if [ ! -f "$CORE" ] && [ -n "$__h_rt" ] && [ "$DIR" = "$__h_rt/core-rules/codex/hooks" ]; then
  CORE="$DIR/../../hooks/lib/turn-baseline-core.sh"
fi

HARNESS=codex
[ "${TRELLIS_HARNESS:-codex}" = pi ] && HARNESS=pi
# shellcheck source=../../hooks/lib/turn-baseline-core.sh disable=SC1091
if [ -r "$CORE" ] && . "$CORE"; then
  turn_baseline_run "$HARNESS" "$DIR" _se_inherited_project_mismatch || _tb_notice
else
  _tb_notice
fi
exit 0
