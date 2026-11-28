#!/usr/bin/env bash
export GIT_OPTIONAL_LOCKS=0
# Codex Stop transport; pi and antigravity also use this adapter.

_dr_infrastructure_block() {
  # Even a missing policy core must not re-block a confirmed continuation.
  # shellcheck source=../../hooks/lib/decision-receipt-envelope.sh disable=SC1091
  if [ -r "${ENVELOPE:-}" ] && . "$ENVELOPE"; then
    _dr_stop_active_raw "$INPUT" && exit 0
  else
    case "$INPUT" in '{"stop_hook_active":true}'|'{"continuationActive":true}') exit 0 ;; esac
  fi
  printf 'decision-receipt: %s\n' "$1" >&2
  printf '%s\n' '{"decision":"block","reason":"decision-receipt: infrastructure unavailable; check stderr and re-run sync-codex-hooks"}'
  exit 0
}

_dr_block() {
  _dr_emit_block "$1"
  exit 0
}

INPUT=$(cat 2>/dev/null || true)
ENVELOPE=
DIR=$(unset CDPATH; cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
[ -n "$DIR" ] || _dr_infrastructure_block "hook directory unavailable"
# Spec 055 R1.1: only an in-place payload may fall back to the canonical lib.
__h_rt=$(unset CDPATH; [ -n "${TRELLIS_ROOT:-}" ] && cd -P -- "$TRELLIS_ROOT" 2>/dev/null && pwd -P)
ENVELOPE="$DIR/lib/decision-receipt-envelope.sh"
if [ ! -f "$ENVELOPE" ] && [ -n "$__h_rt" ] && [ "$DIR" = "$__h_rt/core-rules/codex/hooks" ]; then
  ENVELOPE="$DIR/../../hooks/lib/decision-receipt-envelope.sh"
fi
CORE="$DIR/lib/decision-receipt-core.sh"
if [ ! -f "$CORE" ] && [ -n "$__h_rt" ] && [ "$DIR" = "$__h_rt/core-rules/codex/hooks" ]; then
  CORE="$DIR/../../hooks/lib/decision-receipt-core.sh"
fi
[ -r "$CORE" ] || _dr_infrastructure_block "missing shared core — re-run sync-codex-hooks"
# shellcheck source=../../hooks/lib/decision-receipt-core.sh disable=SC1091
. "$CORE" || _dr_infrastructure_block "unable to load shared core — re-run sync-codex-hooks"

HARNESS=codex
case "${TRELLIS_HARNESS:-codex}" in
  pi|antigravity) HARNESS="$TRELLIS_HARNESS" ;;
esac
decision_receipt_run "$HARNESS" "$INPUT"
