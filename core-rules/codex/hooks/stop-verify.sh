#!/usr/bin/env bash
export GIT_OPTIONAL_LOCKS=0
export DOCKER_HOST=unix:///nonexistent/docker.sock
unset DOCKER_CONTEXT CONTAINER_HOST
# Stop transport and library resolution. Verification policy lives in the shared core.
set -u
[ "${TRELLIS_REVIEW_IN_PROGRESS:-0}" != 1 ] || exit 0
INPUT=$(cat)
_sv_protocol=codex
_sv_sync=sync-codex-hooks
__se_harness=codex
case "${TRELLIS_HARNESS:-codex}" in
  pi|antigravity) __se_harness="$TRELLIS_HARNESS" ;;
esac
_VR_HARNESS="${TRELLIS_HARNESS:-codex}"

# The loop guard must work even when jq or a sibling library is unavailable.
# Parse the whole envelope, not a regex that could match a nested key or text.
# This self-contained fallback is repeated in the Stop wrappers deliberately:
# it cannot depend on the library whose absence it has to handle.
# Never run a project-supplied python shim while deciding whether to suppress a
# block. Resolve a native interpreter owned by root or this user, not writable
# by others, and outside the configured project and current working directory.
_stop_trusted_python() {
  local candidate="$1" resolve resolved info uid mode magic root physical me
  [ -n "$candidate" ] && [ -f "$candidate" ] && [ -x "$candidate" ] || return 1
  if [ -x /bin/realpath ]; then resolve=/bin/realpath
  elif [ -x /usr/bin/realpath ]; then resolve=/usr/bin/realpath
  else return 1; fi
  resolved=$("$resolve" "$candidate" 2>/dev/null) || return 1
  for root in "${CLAUDE_PROJECT_DIR:-}" "${CODEX_PROJECT_DIR:-}" "$PWD"; do
    [ -n "$root" ] || continue
    physical=$("$resolve" "$root" 2>/dev/null) || continue
    if [ "$physical" = / ]; then
      if [ "$root" = "$PWD" ] && [ -n "${CLAUDE_PROJECT_DIR:-}${CODEX_PROJECT_DIR:-}" ] \
         && [ "${CLAUDE_PROJECT_DIR:-}" != "$root" ] && [ "${CODEX_PROJECT_DIR:-}" != "$root" ]; then continue; fi
      return 1
    fi
    case "$resolved/" in "$physical/"*) return 1 ;; esac
  done
  info=$(/usr/bin/stat -c '%u %a' "$resolved" 2>/dev/null) \
    || info=$(/usr/bin/stat -f '%u %Lp' "$resolved" 2>/dev/null) || return 1
  [[ "$info" =~ ^([0-9]+)[[:space:]]+([0-7]+)$ ]] || return 1
  uid=${BASH_REMATCH[1]}; mode=${BASH_REMATCH[2]}
  me=$(/usr/bin/id -u 2>/dev/null) || return 1
  [ "$uid" = 0 ] || [ "$uid" = "$me" ] || return 1
  [ "$((8#$mode & 022))" -eq 0 ] || return 1
  magic=$(/usr/bin/od -An -tx1 -N4 "$resolved" 2>/dev/null | /usr/bin/tr -d ' \n') || return 1
  case "$magic" in 7f454c46|cffaedfe|cefaedfe|feedfacf|feedface|cafebabe|bebafeca|cafebabf|bfbafeca) ;; *) return 1 ;; esac
  printf '%s' "$resolved"
}

_stop_active_raw() {
  local rc candidate python selected=""
  if [ -x /usr/bin/perl ]; then
    ( unset PERL5OPT PERL5LIB PERLLIB PERL5DB
      printf '%s' "$1" | /usr/bin/perl -MJSON::PP -0777 -e '
        my $data = eval { decode_json(<STDIN>) };
        exit 1 if $@ || ref($data) ne "HASH";
        my $active = $data->{stop_hook_active};
        $active = $data->{continuationActive} if $ARGV[0] eq "codex" && !defined($active);
        exit !(defined($active) && JSON::PP::is_bool($active) && $active);
      ' "$_sv_protocol" 2>/dev/null
    )
    rc=$?
    case "$rc" in 0) return 0 ;; 1) return 1 ;; esac
  fi
  selected=$(type -P python3 2>/dev/null) || selected=""
  for candidate in "$selected" /opt/homebrew/bin/python3 /usr/local/bin/python3 /usr/bin/python3; do
    python=$(_stop_trusted_python "$candidate") || continue
    printf '%s' "$1" | "$python" -I -c '
import json, sys
def reject_constant(_):
    raise ValueError("invalid JSON constant")
try:
    data = json.loads(sys.stdin.buffer.read().decode("utf-8"), parse_constant=reject_constant)
except (ValueError, UnicodeError, RecursionError):
    sys.exit(1)
if not isinstance(data, dict):
    sys.exit(1)
active = data.get("stop_hook_active")
if active is None and sys.argv[1] == "codex":
    active = data.get("continuationActive")
sys.exit(0 if active is True else 1)
' "$_sv_protocol" 2>/dev/null
    rc=$?
    case "$rc" in 0) return 0 ;; 1) return 1 ;; esac
  done
  # No usable parser: only this exact, unambiguous envelope is recognized.
  [ "$1" = '{"stop_hook_active":true}' ] ||
    { [ "$_sv_protocol" = codex ] && [ "$1" = '{"continuationActive":true}' ]; }
}

# Outside a native Stop bundle the caller may be an agent running this file by
# hand, so say how the check really runs. Same text in both wrappers.
_sv_by_hand="This check is a hook: it runs by itself when your turn ends. If you ran this script by hand, stop here and do not look for another way to run it: it checked nothing and says nothing about your change. If hooks are not loaded, run the project's own lint, typecheck and tests, and report that the turn-end check did not run."

# Codex Stop needs stdout JSON and exit 0, including when jq is unavailable.
# Without jq nothing here can quote $1 as JSON, so the reason is fixed text and
# the exact cause stays on stderr.
_sv_infrastructure_block() {
  local reason
  _stop_active_raw "$INPUT" && exit 0
  printf 'stop-verify: %s\n' "$1" >&2
  case "${2:-}" in
    deps-heavy.sh|stop-verify-core.sh)
      printf '{"decision":"block","reason":"stop-verify: this session predates the project\\u0027s Trellis release; restart the session to load the current native entry and Stop bundle (missing lib/%s)"}\n' "$2"
      ;;
    *)
      reason="the check could not start, so nothing was checked."
      case "$1" in 'jq required'*) reason="jq is not installed, so nothing was checked." ;; esac
      case "$__sv_dir" in
        */state/native-stop-bundles/*) ;;
        *) reason="$reason $_sv_by_hand" ;;
      esac
      printf '{"decision":"block","reason":"stop-verify: %s If a hook sent this at turn end, tell the user to run trellis doctor."}\n' "$reason"
      ;;
  esac
  exit 0
}

_sv_block() {
  jq -nc --arg reason "$1" '{decision:"block",reason:$reason}'
  exit 0
}

_sv_advisory() { _se_emit_system_message "$1"; }

__sv_dir=$(unset CDPATH; cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
__sv_root=$(unset CDPATH; [ -n "${TRELLIS_ROOT:-}" ] && cd -P -- "$TRELLIS_ROOT" 2>/dev/null && pwd -P)
__se_wrapper="$__sv_dir/${BASH_SOURCE[0]##*/}"
__se_vr_lib="$__sv_dir/lib/verification-receipt.sh"
if [ ! -f "$__se_vr_lib" ] && [ -n "$__sv_root" ] && [ "$__sv_dir" = "$__sv_root/core-rules/codex/hooks" ]; then
  __se_vr_lib="$__sv_dir/../../hooks/lib/verification-receipt.sh"
fi
__sv_core="$__sv_dir/lib/stop-verify-core.sh"
if [ ! -f "$__sv_core" ] && [ -n "$__sv_root" ] && [ "$__sv_dir" = "$__sv_root/core-rules/codex/hooks" ]; then
  __sv_core="$__sv_dir/../../hooks/lib/stop-verify-core.sh"
fi
case "$__sv_dir" in
  */state/native-stop-bundles/*/core-rules/codex/hooks)
    for __sv_missing in deps-heavy.sh stop-verify-core.sh; do
      case "$__sv_missing" in
        deps-heavy.sh) __sv_needed="$__sv_dir/lib/deps-heavy.sh" ;;
        *) __sv_needed="$__sv_core" ;;
      esac
      [ -e "$__sv_needed" ] || [ -L "$__sv_needed" ] ||
        _sv_infrastructure_block "this session predates the project's Trellis release; restart the session to load the current native entry and Stop bundle (missing lib/$__sv_missing)" "$__sv_missing"
    done
    ;;
esac
[ -r "$__sv_core" ] || _sv_infrastructure_block "missing sibling lib at $__sv_core — re-run $_sv_sync"
# shellcheck source=../../hooks/lib/stop-verify-core.sh
. "$__sv_core" || _sv_infrastructure_block "unable to load sibling lib at $__sv_core — re-run $_sv_sync"
