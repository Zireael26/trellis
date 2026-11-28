#!/usr/bin/env bash
export GIT_OPTIONAL_LOCKS=0
# Claude Stop adapter for the canonical code-review policy.
set -u

INPUT=$(cat)
HOOK_DIR=$(unset CDPATH; cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P) || exit 1
__se_lib="$HOOK_DIR/lib/deps.sh"
[ -f "$__se_lib" ] || { echo "code-review-subagent: missing sibling lib at $__se_lib — re-run sync-hooks" >&2; exit 1; }
# shellcheck source=lib/deps.sh disable=SC1091
. "$__se_lib"
_se_require_jq "code-review-subagent"
__se_autonomy_lib="$HOOK_DIR/lib/autonomy.sh"
[ -f "$__se_autonomy_lib" ] || { echo "code-review-subagent: missing sibling lib at $__se_autonomy_lib — re-run sync-hooks" >&2; exit 1; }
# shellcheck source=lib/autonomy.sh disable=SC1091
. "$__se_autonomy_lib"

STOP_ACTIVE=$(printf '%s' "$INPUT" | jq -r '.stop_hook_active == true')
[ "$STOP_ACTIVE" != true ] || exit 0
# The ladder's child has a fresh session, not a re-entrant Stop payload.
[ "${TRELLIS_REVIEW_IN_PROGRESS:-}" != 1 ] || exit 0

CR_HARNESS=claude
CR_MARKER_LEAF=.claude
CR_BLOCK_EXIT=2
_cr_emit_advisory() { jq -nc --arg ctx "$1" '{additionalContext: $ctx}'; }

REVIEWER_LIB="$HOOK_DIR/lib/code-reviewer.sh"
CORE="$HOOK_DIR/lib/code-review-subagent-core.sh"
if [ ! -f "$CORE" ]; then
  printf 'code-review-subagent: review degraded: core library missing at %s — re-run sync-hooks\n' "$CORE" >&2
  exit 0
fi
# shellcheck source=core-rules/hooks/lib/code-review-subagent-core.sh disable=SC1091
. "$CORE"
