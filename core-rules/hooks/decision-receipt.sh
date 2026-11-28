#!/usr/bin/env bash
export GIT_OPTIONAL_LOCKS=0
# Claude Stop transport for forward-only L4/L5 decision receipts.

_dr_infrastructure_block() {
  # Even a missing policy core must not re-block a confirmed continuation.
  # shellcheck source=lib/decision-receipt-envelope.sh disable=SC1091
  if [ -r "${ENVELOPE:-}" ] && . "$ENVELOPE"; then
    _dr_stop_active_raw "$INPUT" && exit 0
  else
    case "$INPUT" in '{"stop_hook_active":true}'|'{"continuationActive":true}') exit 0 ;; esac
  fi
  printf 'decision-receipt: %s\n' "$1" >&2
  exit 2
}

_dr_block() {
  _dr_emit_block "$1"
  exit 2
}

INPUT=$(cat 2>/dev/null || true)
ENVELOPE=
DIR=$(unset CDPATH; cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
[ -n "$DIR" ] || _dr_infrastructure_block "hook directory unavailable"
ENVELOPE="$DIR/lib/decision-receipt-envelope.sh"
CORE="$DIR/lib/decision-receipt-core.sh"
[ -r "$CORE" ] || _dr_infrastructure_block "missing shared core — re-run sync-hooks"
# shellcheck source=lib/decision-receipt-core.sh disable=SC1091
. "$CORE" || _dr_infrastructure_block "unable to load shared core — re-run sync-hooks"
decision_receipt_run claude "$INPUT"
