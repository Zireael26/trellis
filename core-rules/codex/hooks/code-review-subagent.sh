#!/usr/bin/env bash
export GIT_OPTIONAL_LOCKS=0
# Codex Stop adapter, also used by the pi and antigravity native Stop routes.
set -u

INPUT=$(cat)
HOOK_DIR=$(unset CDPATH; cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
[ -n "$HOOK_DIR" ] || exit 1
__se_lib="$HOOK_DIR/lib/deps.sh"
[ -f "$__se_lib" ] || { echo "code-review-subagent: missing sibling lib at $__se_lib — re-run sync-hooks" >&2; exit 1; }
# shellcheck source=lib/deps.sh disable=SC1091
. "$__se_lib"
_se_require_jq "code-review-subagent"
__se_autonomy_lib="$HOOK_DIR/lib/autonomy.sh"
[ -f "$__se_autonomy_lib" ] || { echo "code-review-subagent: missing sibling lib at $__se_autonomy_lib — re-run sync-codex-hooks" >&2; exit 1; }
# shellcheck source=lib/autonomy.sh disable=SC1091
. "$__se_autonomy_lib"

STOP_ACTIVE=$(printf '%s' "$INPUT" | jq -r '(.stop_hook_active == true) or (.continuationActive == true)')
[ "$STOP_ACTIVE" != true ] || exit 0
# The ladder's child has a fresh session, not a re-entrant Stop payload.
[ "${TRELLIS_REVIEW_IN_PROGRESS:-}" != 1 ] || exit 0

CR_HARNESS=codex
CR_MARKER_LEAF=.codex
case "${TRELLIS_HARNESS:-codex}" in
  pi) CR_HARNESS=pi ;;
  antigravity) CR_HARNESS=antigravity; CR_MARKER_LEAF=.agents ;;
esac
# Codex consumes the stdout block JSON on exit 0, not exit 2.
CR_BLOCK_EXIT=0
_cr_emit_advisory() { _se_emit_system_message "$1"; }

# Siblings when deployed; spec 055 R1.1 fallback only in the declared runtime.
__h_rt=$(unset CDPATH; [ -n "${TRELLIS_ROOT:-}" ] && cd -P -- "$TRELLIS_ROOT" 2>/dev/null && pwd -P)
REVIEWER_LIB="$HOOK_DIR/lib/code-reviewer.sh"
if [ ! -f "$REVIEWER_LIB" ] && [ -n "$__h_rt" ] && [ "$HOOK_DIR" = "$__h_rt/core-rules/codex/hooks" ]; then
  REVIEWER_LIB="$HOOK_DIR/../../hooks/lib/code-reviewer.sh"
fi
CORE="$HOOK_DIR/lib/code-review-subagent-core.sh"
if [ ! -f "$CORE" ] && [ -n "$__h_rt" ] && [ "$HOOK_DIR" = "$__h_rt/core-rules/codex/hooks" ]; then
  CORE="$HOOK_DIR/../../hooks/lib/code-review-subagent-core.sh"
fi
if [ ! -f "$CORE" ]; then
  printf 'code-review-subagent: review degraded: core library missing at %s — re-run sync-codex-hooks\n' "$CORE" >&2
  exit 0
fi
# shellcheck source=core-rules/hooks/lib/code-review-subagent-core.sh disable=SC1091
. "$CORE"
