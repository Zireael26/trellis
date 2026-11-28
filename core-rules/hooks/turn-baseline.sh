#!/usr/bin/env bash
export GIT_OPTIONAL_LOCKS=0
# Claude UserPromptSubmit adapter (Claude Code >= 2.1.294).
set -u
[ "${TRELLIS_REVIEW_IN_PROGRESS:-0}" != 1 ] || exit 0

_tb_notice() {
  printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"UserPromptSubmit","additionalContext":"turn-baseline degraded: the next Stop may not detect this turn; verify changes and receipts manually."}}'
}

DIR=$(unset CDPATH; cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
[ -n "$DIR" ] || { _tb_notice; exit 0; }
CORE="$DIR/lib/turn-baseline-core.sh"
# shellcheck source=lib/turn-baseline-core.sh disable=SC1091
if [ -r "$CORE" ] && . "$CORE"; then
  turn_baseline_run claude "$DIR" || _tb_notice
else
  _tb_notice
fi
exit 0
