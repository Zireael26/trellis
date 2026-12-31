#!/usr/bin/env bash
# Canonical Stop verification policy. Source from a Stop adapter, not directly.
# The adapter supplies INPUT, _sv_protocol, __se_harness,
# paths under __sv_dir, and callbacks for blocks and advisories. It owns
# exit codes/wire format; this core owns gate ordering and what can pass.
# Based on github.com/iamfakeguru/claude-md (MIT).
# Adapter globals are supplied when this file is sourced.
# shellcheck disable=SC2154

__se_lib="$__sv_dir/lib/deps.sh"
[ -r "$__se_lib" ] || _sv_infrastructure_block "missing sibling lib at $__se_lib — re-run $_sv_sync"
# shellcheck source=deps.sh
. "$__se_lib" || _sv_infrastructure_block "unable to load sibling lib at $__se_lib — re-run $_sv_sync"
_se_load_heavy || _sv_infrastructure_block "unable to load sibling lib deps-heavy.sh beside $__se_lib — re-run $_sv_sync"
if ! command -v jq >/dev/null 2>&1 && [ "${TRELLIS_NO_JQ_DEGRADE:-0}" != 1 ]; then
  _sv_infrastructure_block "jq required but not found — install jq (brew install jq | apt-get install -y jq)"
fi
_se_require_jq "stop-verify"

# Optional: durable executed-verification receipts (spec 045 T6). This records
# what actually ran; it NEVER skips, shortens, or reuses a check (the Stop pass
# receipts below are a separate store and record no execution). If the shared
# library is absent the fallback below runs the SAME command with the SAME
# capture and the SAME exit status and says so on stderr — visible degradation,
# never a bypass and never a false green.
if [ -f "$__se_vr_lib" ]; then
  # shellcheck source=verification-receipt.sh disable=SC1090,SC1091
  . "$__se_vr_lib"
else
  _VR_OUTPUT=""
  _VR_STATUS=0
  __se_vr_warned=0
  _vr_run() {
    local form="$2"
    shift 2
    if [ "$form" = "shell" ]; then
      _VR_OUTPUT="$(eval "$1" 2>&1)"
    else
      _VR_OUTPUT="$("$@" 2>&1)"
    fi
    _VR_STATUS=$?
    if [ "$__se_vr_warned" = "0" ]; then
      __se_vr_warned=1
      printf 'stop-verify: missing sibling lib at %s — checks ran unchanged, no durable evidence recorded (re-run %s)\n' "$__se_vr_lib" "$_sv_sync" >&2
    fi
    return "$_VR_STATUS"
  }
fi

# An enclosing Git command may export a different repository's local state.
# Keep this list in step with process-gate/scripts/check-tests.sh.
unset GIT_DIR GIT_COMMON_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY \
  GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX GIT_NAMESPACE GIT_IMPLICIT_WORK_TREE \
  GIT_GRAFT_FILE GIT_REPLACE_REF_BASE GIT_SHALLOW_FILE GIT_CEILING_DIRECTORIES \
  GIT_DISCOVERY_ACROSS_FILESYSTEM GIT_CONFIG GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM \
  GIT_CONFIG_NOSYSTEM GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT
for __se_git_var in $(compgen -A variable GIT_CONFIG_KEY_) $(compgen -A variable GIT_CONFIG_VALUE_); do
  unset "$__se_git_var"
done

# A path below its checkout's top binds there only when no registered worktree
# lies between that top and the path. A worktree that lost its .git marker,
# or was deleted, is refused, never read as the checkout that encloses it.
# _sv_physical <path> <output-variable> — resolve through the nearest existing directory.
_sv_physical() {
  local base="$1" suffix
  while [ ! -d "$base" ]; do
    base=${base%/*}
    [ -n "$base" ] || base=/
  done
  suffix=${1#"$base"}
  # The suffix byte prevents command substitution from trimming path newlines.
  base=$(CDPATH='' cd -P -- "$base" && printf '%s.' "$PWD") || return 1
  base=${base%.}
  [ -z "$suffix" ] || base="${base%/}/${suffix#/}"
  printf -v "$2" '%s' "$base"
}

# _sv_inventory_holds <checkout> <path> [<within>] — status 0 when a worktree
# registered for <checkout> (below <within>, when given) holds <path>, or when
# Git cannot list every registered worktree; status 1 when none does. Git's
# NUL-delimited inventory is read as is, with its exit status as a final
# record, so no path name can split a record. When looking outside a known
# checkout, skip the primary (Git lists it first) and the registered checkout
# itself. Either may legitimately contain an unrelated repository.
_sv_inventory_holds() {
  local record path rc="" first=1
  while IFS= read -r -d '' record; do
    case "$record" in
      'worktree '*)
        if [ "$first" = 1 ]; then
          first=0
          [ -n "${3:-}" ] || continue
        fi
        _sv_physical "${record#worktree }" path || return 0
        if [ -n "${3:-}" ]; then
          case "$path/" in "$3"/?*) ;; *) continue ;; esac
        elif [ "$path" = "$1" ]; then
          continue
        fi
        case "$2/" in "$path"/*) return 0 ;; esac ;;
      'trellis-status '*) rc=${record#trellis-status } ;;
    esac
  done < <(git -C "$1" worktree list --porcelain -z 2>/dev/null; printf 'trellis-status %s\0' "$?")
  [ "$rc" != 0 ]
}

# _sv_checkout_root <path> <output-variable> — resolve the physical top of the
# checkout that owns <path>. Status 2: no checkout owns it. Status 1: refused, because a
# registered worktree lies between that top and <path>, or Git cannot list
# every registered worktree.
_sv_checkout_root() {
  local checkout_cwd checkout_top base="$1"
  while [ ! -d "$base" ]; do
    base=${base%/*}
    [ -n "$base" ] || base=/
  done
  _sv_physical "$1" checkout_cwd || return 1
  checkout_top=$(git -C "$base" rev-parse --show-toplevel 2>/dev/null && printf '.') || return 2
  _sv_physical "${checkout_top%$'\n.'}" checkout_top || return 1
  if [ "$checkout_cwd" != "$checkout_top" ]; then
    ! _sv_inventory_holds "$checkout_top" "$checkout_cwd" "$checkout_top" || return 1
  fi
  printf -v "$2" '%s' "$checkout_top"
}

# Project directories can outlive a checkout switch. Resolve the actual linked
# worktree before reading state or running a check. A native call has already
# proved its root and must be rebound by the native entry, not by this member.
_sv_project_dir() {
  local configured cwd root root_checkout=0 actual="" common actual_common physical_cwd
  if [ "$_sv_protocol" = codex ]; then
    configured="${CODEX_PROJECT_DIR:-${CLAUDE_PROJECT_DIR:-}}"
  else
    configured="${CLAUDE_PROJECT_DIR:-${CODEX_PROJECT_DIR:-}}"
  fi
  cwd=$(jq -r '.cwd | strings' 2>/dev/null <<< "$1" && printf '.') || cwd=""
  cwd=${cwd%$'\n.'}
  case "$cwd" in /*) ;; *) cwd="$PWD" ;; esac
  configured="${configured:-$cwd}"
  [ -d "$configured" ] || return 1
  _sv_checkout_root "$configured" root
  case $? in
    0) root_checkout=1 ;;
    2) _sv_physical "$configured" root || return 1 ;;
    *) return 1 ;;
  esac
  if [ "$cwd" != "$configured" ] && [ "$cwd" != "$root" ]; then
    _sv_checkout_root "$cwd" actual
    case $? in
      0) ;;
      2) [ -d "$cwd" ] || return 1 ;;
      *) return 1 ;;
    esac
    if [ "$root_checkout" = 1 ] && [ "$root" != "$actual" ]; then
      if [ -n "$actual" ] &&
        common=$(git -C "$root" rev-parse --path-format=absolute --git-common-dir 2>/dev/null && printf '.') &&
        actual_common=$(git -C "$actual" rev-parse --path-format=absolute --git-common-dir 2>/dev/null && printf '.') &&
        [ "$common" != $'\n.' ] && [ "$common" = "$actual_common" ]; then
        [ -z "${TRELLIS_NATIVE_STOP_TMP_ROOT:-}" ] || return 1
        root="$actual"
      else
        # With no checkout or an unrelated enclosure, the registered
        # inventory can still identify the cwd as a lane missing its marker.
        _sv_physical "$cwd" physical_cwd || return 1
        ! _sv_inventory_holds "$root" "$physical_cwd" || return 1
      fi
    fi
  fi
  # Shell fingerprint helpers still capture line-oriented paths.
  case "$root" in *$'\n') return 3 ;; esac
  printf '%s' "$root"
}

# --- Guard 1: stop_hook_active ---
if printf '%s' "$INPUT" | jq -se --arg protocol "$_sv_protocol" '
  if length != 1 or (.[0] | type) != "object" then false
  else .[0] | if $protocol == "codex" and .stop_hook_active == null then .continuationActive == true
    else .stop_hook_active == true end
  end
' >/dev/null; then
  exit 0
fi

PROJECT_DIR=$(_sv_project_dir "$INPUT")
case $? in
  0) ;;
  3) _sv_block 'project directory: Stop cannot safely verify a checkout whose path ends in a newline.' ;;
  *) _sv_block 'project directory: could not resolve the active worktree. Restart the session from the worktree and retry.' ;;
esac
if [ "$_sv_protocol" = codex ] && _se_inherited_project_mismatch "$INPUT" "$PROJECT_DIR"; then
  _sv_block 'project directory: inherited Claude project differs from the Codex worktree; set CODEX_PROJECT_DIR correctly and retry'
fi
cd "$PROJECT_DIR" 2>/dev/null || _sv_block "project directory: could not enter configured project directory: $PROJECT_DIR"
# Project tools and nested hooks inherit the same resolved root.
export CODEX_PROJECT_DIR="$PROJECT_DIR" CLAUDE_PROJECT_DIR="$PROJECT_DIR"
# Stop defers test suites and Cargo builds. The static checks that remain
# can load executable configuration, so keep the inherited container endpoint
# unreachable. The legacy and native launchers pin it before dispatch.
export DOCKER_HOST=unix:///nonexistent/docker.sock
unset DOCKER_CONTEXT CONTAINER_HOST
# The bridge may give this wrapper an owned scratch root; project checks must
# still inherit the adapter's unset TMPDIR and never see the bridge-only path.
__se_tmp_root="${TRELLIS_NATIVE_STOP_TMP_ROOT:-${TMPDIR:-/tmp}}"
unset TRELLIS_NATIVE_STOP_TMP_ROOT
# T30's non-routed native bridge alone supplies a random per-call token and
# an owned scratch root. In this mode success state is staged, never published
# by this wrapper; the aggregate coordinator decides whether to commit it.
# An inherited hint can only suppress publication, not authorize a pass.
__se_defer_token="${TRELLIS_NATIVE_STOP_DEFER:-}"
unset TRELLIS_NATIVE_STOP_DEFER
__se_defer_dir=""
if [ -n "$__se_defer_token" ]; then
  case "$__se_defer_token" in *[!0-9a-f]*) _sv_infrastructure_block "invalid deferred Stop token" ;; esac
  [ "${#__se_defer_token}" -eq 32 ] || _sv_infrastructure_block "invalid deferred Stop token"
  __se_defer_dir="$__se_tmp_root/t30-deferred.$__se_defer_token"
  ( umask 077 && mkdir "$__se_defer_dir" ) || _sv_infrastructure_block "cannot stage deferred Stop"
fi

# Fail-counter state: absolute under the canonical project root (NOT a subtree —
# emit_block fires both before and after the subtree cd). A clean pass removes it.
case "$__se_harness" in
  claude) STATE_DIR="${PROJECT_DIR}/.claude" ;;
  pi) STATE_DIR="${PROJECT_DIR}/.pi" ;;
  antigravity) STATE_DIR="${PROJECT_DIR}/.agents" ;;
  *) STATE_DIR="${PROJECT_DIR}/.codex" ;;
esac
STATE_FILE="${STATE_DIR}/.fail-counter"

__se_sid=$(printf '%s' "$INPUT" | jq -r '(.session_id // .conversationId) | strings' 2>/dev/null) || __se_sid=""
__se_tp=$(printf '%s' "$INPUT" | jq -r '(.transcript_path // .session_file // .transcriptPath) | strings' 2>/dev/null) || __se_tp=""
__se_session_key=$(_se_state_key "$__se_tp" "$__se_sid") || __se_session_key="default"

# --- Change since the last recorded Stop decision (N-TB). last-verified.json
# is the only state. When its tree fingerprint equals the tree now, nothing
# changed since that decision: a verified record is reused through the pass
# receipt below, and a record that stamped the tree unverified (no checks,
# deferred, escaped) passes again with its advisory at Guard 2
# (TURN_STATE=same). Otherwise TURN_RANGE_FILES holds the paths committed
# since the record's HEAD. With no record, or a HEAD that
# is not an ancestor of HEAD now, that range is a non-doc sentinel, so checks
# run even on a clean tree after a commit. Only a repository with no commit and
# no record (__se_lv_missing, settled at Guard 2) has an empty range.
TURN_STATE=changed
TURN_RANGE_FILES=""
__se_lv_missing=0
__se_now=""
__se_lv_unverified=""
__se_lv_block=""
__se_lv_clean=""
__se_lv_deferred=""
__se_lv_committed=""
# Reuse only index visibility candidates within this Stop. A private cache is
# optional; an unavailable temp directory falls back to uncached scans.
__se_flag_cache=$(umask 077; mktemp -d "$__se_tmp_root/trellis-stop-flags.XXXXXX") || __se_flag_cache=""
__se_cache_epoch=$(date +%s 2>/dev/null) || __se_cache_epoch=""
case "$(/usr/bin/uname -s 2>/dev/null)" in Darwin) __se_stat_style=bsd ;; Linux) __se_stat_style=gnu ;; *) __se_stat_style=auto ;; esac
# shellcheck disable=SC2329 # invoked by the EXIT trap
_se_stop_exit() {
  [ -z "$__se_flag_cache" ] || rm -rf "${__se_flag_cache:?}" 2>/dev/null
}
trap _se_stop_exit EXIT
# The fingerprint content cache lives outside the worktree it measures; without
# it every fingerprint rereads the changed content.
__se_sdir=""
if __se_sdir=$(_se_stop_state_dir "$PROJECT_DIR") && ( umask 077 && mkdir -p "$__se_sdir" ) 2>/dev/null; then
  :
else
  __se_sdir=""
fi
if command -v git >/dev/null 2>&1 && git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  TURN_RANGE_FILES=".trellis-turn-range-unknown"
  if ! __se_now=$(_se_tree_fingerprint "$PROJECT_DIR" "${__se_sdir:+$__se_sdir/fp-cache}"); then
    __se_now=""
  elif __se_lv=$(_se_last_verified_read "$PROJECT_DIR"); __se_lv_rc=$?; [ "$__se_lv_rc" != 0 ]; then
    # Only a record that does not exist is missing; a corrupt, symlinked or
    # otherwise untrusted one leaves the committed range unknown.
    [ "$__se_lv_rc" != 2 ] || __se_lv_missing=1
  else
    __se_lv_fp=${__se_lv%%$'\n'*}
    __se_lv=${__se_lv#*$'\n'}
    __se_lv_why=${__se_lv%%$'\n'*}
    __se_lv=${__se_lv#*$'\n'}
    if [ "$__se_lv_fp" = "$__se_now" ]; then
      # Nothing committed since. A verified record goes on to today's reuse
      # path (a pass receipt bound to the same tree, tools and environment);
      # an unverified one is the decision already taken for this tree.
      TURN_RANGE_FILES=""
      if [ -n "$__se_lv_why" ]; then
        __se_lv_block=${__se_lv%%$'\n'*}
        __se_lv=${__se_lv#*$'\n'}
        __se_lv_clean=${__se_lv%%$'\n'*}
        __se_lv=${__se_lv#*$'\n'}
        __se_lv_deferred=${__se_lv%%$'\n'*}
        __se_lv=${__se_lv#*$'\n'}
        __se_lv_committed=${__se_lv%%$'\n'*}
        [ "$__se_lv_clean" != "." ] || __se_lv_clean=""
        [ "$__se_lv_deferred" != "." ] || __se_lv_deferred=""
        [ "$__se_lv_committed" != "." ] || __se_lv_committed=""
        if [ "$__se_lv_why" = "deferred to the push gate" ] && { { [ "$__se_lv_clean" != "true" ] && [ "$__se_lv_clean" != "false" ]; } || [ -z "$__se_lv_deferred" ]; }; then
          TURN_RANGE_FILES=".trellis-turn-range-unknown"
          __se_lv_block="" __se_lv_clean="" __se_lv_deferred="" __se_lv_committed=""
        else
          TURN_STATE=same
          __se_lv_unverified="$__se_lv_why"
        fi
      fi
    elif TURN_RANGE_FILES=$(_se_lv_range_files "$PROJECT_DIR" "${__se_now%% *}" "${__se_lv_fp%% *}"); then
      :
    else
      # Not an ancestor, or unreadable: count it as a code change, never docs.
      TURN_RANGE_FILES=".trellis-turn-range-unknown"
    fi
  fi
fi

# _se_changed_files — staged, unstaged and untracked paths, including both
# sides of renames. --cached works even before the first commit. Preserve every
# Git error: an unreadable set is not an empty or documentation-only set.
_se_changed_files() {
  local tracked untracked flagged
  tracked=$(set -o pipefail
    { _se_hook_state_git -C "$PROJECT_DIR" diff --ignore-submodules=none --cached --no-renames --name-only -z 2>/dev/null && \
      _se_hook_state_git -C "$PROJECT_DIR" diff --ignore-submodules=none --no-renames --name-only -z 2>/dev/null; } | _se_nul_lines) || return 1
  untracked=$(set -o pipefail
    _se_hook_state_git -C "$PROJECT_DIR" ls-files --others --exclude-standard -z 2>/dev/null | _se_nul_lines) || return 1
  flagged=$(_se_flagged_changed_lines "$PROJECT_DIR") || return 1
  printf '%s\n%s\n%s\n' "$tracked" "$untracked" "$flagged" \
    | awk 'NF && $0 != ".claude/.fail-counter" && $0 != ".codex/.fail-counter" && $0 != ".pi/.fail-counter" && $0 != ".agents/.fail-counter"' | sort -u
}

# _se_doc_path <path> — documentation, not a build or test input. A text
# manifest such as requirements.txt is functional configuration.
_se_doc_path() {
  case "$1" in
    requirements*/*.txt|*/requirements*/*.txt|constraints*/*.txt|*/constraints*/*.txt) return 1 ;;
  esac
  case "${1##*/}" in
    requirements*.txt|*-requirements.txt|*_requirements.txt|constraints*.txt|CMakeLists.txt) return 1 ;;
    ?*.md|?*.mdx|?*.rst|?*.txt) return 0 ;;
  esac
  return 1
}

emit_block() {
  local step="$1"
  local output="$2"

  # --- Fail-counter: count consecutive blocks against the SAME changed file-set.
  # File-set hash is cwd-independent (git -C PROJECT_DIR) so it's stable whether
  # emit_block fires before or after the subtree cd. cksum is POSIX-portable
  # (macOS has no sha256sum); we key off the set of changed paths, not contents.
  # GIT-DERIVED ONLY — never the (NullableString) payload/transcript.
  # The third field counts only the blocks that may escape (B-ESC below), so
  # a TodoWrite or attachment block never brings a first verification failure
  # to the escape. The fourth counts the failed checks in a row: a "receipts"
  # block says that no check failed and yet nothing verified the change (a
  # missing tool, say), so it sets that count back to 0.
  local fileset fileset_hash prevhash prevcount count prevvcount vcount prevfcount fcount escapable=1 failed=1
  case "$step" in attachment-checks|TodoWrite) escapable=0 failed=0 ;; receipts) failed=0 ;; esac
  if fileset=$(_se_changed_files); then
    fileset_hash=$(printf '%s' "$fileset" | cksum | awk '{print $1}')
  else
    # The original failure still blocks; this stable sentinel prevents the
    # counter's own bookkeeping from reinterpreting unreadable as an empty set.
    fileset_hash="git-unreadable"
  fi
  prevhash=""
  prevcount=0
  prevvcount=0
  prevfcount=0
  if [ -f "$STATE_FILE" ]; then
    read -r prevhash prevcount prevvcount prevfcount < "$STATE_FILE"
  fi
  case "${prevcount:-}" in ''|*[!0-9]*) prevcount=0 ;; esac
  case "${prevvcount:-}" in ''|*[!0-9]*) prevvcount=0 ;; esac
  case "${prevfcount:-}" in ''|*[!0-9]*) prevfcount=0 ;; esac
  if [ "$prevhash" = "$fileset_hash" ]; then
    count=$((prevcount + 1))
    vcount=$((prevvcount + escapable))
    fcount=$((prevfcount + failed))
    [ "$step" != receipts ] || fcount=0
  else
    count=1
    vcount=$escapable
    fcount=$failed
  fi
  mkdir -p "$STATE_DIR" 2>/dev/null || true
  printf '%s %s %s %s\n' "$fileset_hash" "$count" "$vcount" "$fcount" > "$STATE_FILE" 2>/dev/null || true
  [ "$failed" = 0 ] || vcount=$fcount

  local reason="${step}: ${output}"
  if [ -n "${VERIFICATION_UNAVAILABLE:-}" ]; then
    reason="${reason}
${VERIFICATION_UNAVAILABLE}"
  fi
  if [ -n "${VERIFICATION_DEFERRED:-}" ]; then
    reason="${reason}
${VERIFICATION_DEFERRED}"
  fi
  # B-ESC: the second verification block on the same file set (for a failed
  # check, the second one in a row) lets the Stop through, stamped unverified.
  # last-verified.json records the escape and the block reason; it never
  # matches as a pass, and the pre-push Tests gate refuses a head it speaks
  # for. Attachment and TodoWrite refusals never escape, and neither does a
  # Stop that cannot record it (unreadable change set, no fingerprint, write
  # failure). The counter stays, so a later Stop
  # on the same set escapes again.
  if [ "$escapable" = 1 ] && [ "$vcount" -ge 2 ] && [ "$fileset_hash" != git-unreadable ]; then
    local esc_fp esc_clean=false esc_committed=false esc_path
    [ -n "$fileset" ] || esc_clean=true
    if esc_fp=$(_se_tree_fingerprint "$PROJECT_DIR" "${__se_sdir:+$__se_sdir/fp-cache}" 2>/dev/null) && [ -n "$esc_fp" ]; then
      if [ "$esc_clean" = false ] && [ "${esc_fp%% *}" != "unborn" ] && [ -n "${TURN_RANGE_FILES:-}" ]; then
        while IFS= read -r esc_path; do
          [ -n "$esc_path" ] || continue
          if ! _se_doc_path "$esc_path"; then
            esc_committed=true
            break
          fi
        done <<< "$TURN_RANGE_FILES"
      fi
      if SE_ESCAPED_COMMITTED="$esc_committed" _se_last_verified_write_escaped "$PROJECT_DIR" "$esc_fp" "$__se_harness" "$__se_defer_dir" "$esc_clean" "$reason"; then
        _sv_stop_notice "${reason}
stop-verify: escaped after ${vcount} blocks on the same files. This Stop is allowed, but the change is unverified and last-verified.json records it so; the push gate refuses this head until a Stop verifies it. Tell the user the work is unverified and why."
        exit 0
      fi
    fi
  fi
  if [ "$count" -ge 2 ]; then
    reason="${reason}
STOP: re-read top-down, state the wrong assumption before retrying (same files failed ${count} times)."
  fi
  _sv_block "$reason"
}

# _se_find_subtree — echo the deepest subtree (relative to PROJECT_DIR) that
# contains every changed code path and carries its own manifest. A slash is
# an out-of-band result for changes spanning independent manifests.
# Each distinct directory is resolved once, with no per-path process.
_se_find_subtree() {
  local file dir found common="" dirs
  dirs=$(IFS=''; while read -r file; do
      case "$file" in (''|.trellis-turn-range-*) continue ;; esac
      _se_doc_path "$file" && continue
      case "$file" in (*/*) printf '%s\n' "${file%/*}" ;; (*) printf '.\n' ;; esac
    done <<< "$STOP_CHANGED_FILES" | sort -u)
  while IFS= read -r dir; do
    [ -n "$dir" ] || continue
    found=.
    while [ "$dir" != . ]; do
      if [ -f "./$dir/package.json" ] || [ -f "./$dir/go.mod" ] \
         || [ -f "./$dir/pyproject.toml" ] || [ -f "./$dir/pytest.ini" ] \
         || [ -f "./$dir/Cargo.toml" ]; then
        found="$dir"
        break
      fi
      case "$dir" in */*) dir=${dir%/*} ;; *) dir=. ;; esac
    done
    if [ -z "$common" ]; then
      common="$found"
    elif [ "$common" != "$found" ]; then
      printf /
      return 0
    fi
  done <<< "$dirs"
  if [ "$common" != . ]; then printf '%s' "$common"; fi
}

# Keep unavailable checks, reused checks and ignored policy visible on every
# receipt/advisory exit, without emitting multiple Stop objects or
# manufacturing executed verification evidence.
VERIFICATION_UNAVAILABLE=""
# By-design deferrals (option A, 2026-12-08): test suites, checks that run
# project build code, and checks Stop cannot bound to the lane's changes are
# left to the push gate on purpose. They are named in every advisory and
# block, and, like an unavailable check, they keep this Stop from writing,
# reusing or matching a pass receipt or a verified last-verified.json. Unlike
# one, they never block by themselves: the receipts gate passes with a
# deferred, unverified receipt that the push gate's guard reads.
VERIFICATION_DEFERRED=""
STOP_DEFERRED_NAMES=()
VERIFICATION_NOTE=""
ESLINT_PROBE_NOTE=""
__se_verified_by_hook=0
# R1 PATH ruling: a check whose project tool cannot be found is named in one
# labelled advisory line, never skipped silently.
TOOL_MISSING_NOTE=""
_se_tool_missing() {
  TOOL_MISSING_NOTE="${TOOL_MISSING_NOTE}${TOOL_MISSING_NOTE:+$'\n'}stop-verify: $2 not found on PATH; $1 skipped."
}
# Native Stop accepts one advisory document. Keep the reminder alongside
# other advice, including on paths that skip the normal checks.
__se_husky_note=""
_sv_stop_notice() {
  local message="$1"
  if [ -n "$__se_husky_note" ]; then
    message="${__se_husky_note}${message:+$'\n'}${message}"
    __se_husky_note=""
  fi
  [ -z "$message" ] || _sv_advisory "$message"
}
_se_verification_advisory() {
  local message="$1"
  if [ -n "$ESLINT_PROBE_NOTE" ]; then
    message="${ESLINT_PROBE_NOTE}${message:+$'\n'}${message}"
  fi
  if [ -n "$TOOL_MISSING_NOTE" ]; then
    message="${TOOL_MISSING_NOTE}${message:+$'\n'}${message}"
  fi
  if [ -n "$VERIFICATION_NOTE" ]; then
    message="${VERIFICATION_NOTE}${message:+$'\n'}${message}"
  fi
  if [ -n "$VERIFICATION_DEFERRED" ]; then
    message="${VERIFICATION_DEFERRED}${message:+$'\n'}${message}"
  fi
  if [ -n "$VERIFICATION_UNAVAILABLE" ]; then
    message="${VERIFICATION_UNAVAILABLE}${message:+$'\n'}${message}"
  fi
  _sv_stop_notice "$message"
}

_se_defer_check() {
  STOP_DEFERRED_NAMES+=("$1")
  VERIFICATION_DEFERRED="${VERIFICATION_DEFERRED:+$VERIFICATION_DEFERRED$'\n'}stop-verify: $1 deferred to the gate ($2)."
}

# _se_no_git_remote <project_dir> — succeed ONLY when local Git metadata
# confirms zero configured remotes (never network; unknown or git error is not
# proof of no remote).
_se_no_git_remote() {
  local dir="$1" remotes
  [ "${__se_git_tree:-0}" = 1 ] || return 1
  remotes="$(git -C "$dir" remote 2>/dev/null)" || return 1
  [ -z "$remotes" ]
}

# _se_deferral_substantive — succeed when the deferral names something the
# push gate must run: a check ran and passed here, or a deferral other than
# the committed-paths placeholder. With nothing else, an uninspected
# committed range is the no-checks case: those commits may have removed a check.
_se_deferral_substantive() {
  local name
  case "${CHECKS_RUN-unplanned}" in ''|unplanned|*[!0-9]*) ;; *) [ "$CHECKS_RUN" -eq 0 ] || return 0 ;; esac
  for name in ${STOP_DEFERRED_NAMES[@]+"${STOP_DEFERRED_NAMES[@]}"}; do
    [ "$name" = 'checks for committed paths' ] || return 0
  done
  return 1
}

# _se_checks_config_touched — succeed when a file that configures
# stop-verify's checks changed: a tracked one in the working tree (a new
# manifest cannot have removed a check), or any one committed since the last
# recorded Stop.
_se_checks_config_touched() {
  local re='(^|/)(package\.json|uv\.lock|go\.mod|pyproject\.toml|Cargo\.toml|\.?mypy\.ini|tsconfig[^/]*\.json|oxlint\.config\.[^/]+|\.oxlintrc\.json|biome\.jsonc?|\.eslintrc[^/]*|eslint\.config\.[^/]+|\.?ruff\.toml|pytest\.ini|setup\.cfg|\.trellis\.json)$' p
  printf '%s\n' "$TURN_RANGE_FILES" | grep -qE "$re" && return 0
  while IFS= read -r p; do
    [ -n "$p" ] && printf '%s\n' "$p" | grep -qE "$re" || continue
    git -C "$PROJECT_DIR" cat-file -e "HEAD:$p" 2>/dev/null && return 0
  done <<< "${CHANGED_FILES:-}"
  return 1
}

# _se_turn_range_uninspected — succeed when the paths committed since the last
# recorded Stop are a sentinel (no trusted record), not a real list.
_se_turn_range_uninspected() {
  case "$TURN_RANGE_FILES" in
    *.trellis-turn-range-unknown*) return 0 ;;
  esac
  return 1
}

# _se_receipt_gate — Step 5, the receipts gate (structural done-detection).
# Called at Step 5 on a dirty tree, and from Guard 2 for commits since the last
# recorded Stop that left the tree clean. Returns only when no receipt is owed;
# every other path exits (pass, advisory or emit_block).
# P37, every harness: the receipt is what this hook recorded, never chat text.
# Checks it ran and passed on this Stop, or <git-dir>/trellis-local/
# last-verified.json matching this tree, satisfy it. A code change with
# no checks configured passes with an unverified receipt; checks that
# could not run still block. A change
# whose only gap is a by-design deferral (every check that ran passed) passes
# with an unverified receipt naming what was deferred to the push gate.
_se_receipt_gate() {
  if [ "${PROCESS_GATE_NO_RECEIPTS:-0}" != "1" ]; then
    if [ "${__se_verified_by_hook:-0}" = "1" ]; then
      # Passing checks are the receipt only while the changed files can still
      # be inspected: a check that broke that view (say, erased the flagged
      # cache) fails closed, as on the path below.
      _se_changed_files >/dev/null || emit_block "git changed files" "could not inspect staged, unstaged and untracked changes"
      rm -f "$STATE_FILE"
      _se_verification_advisory ''
      if [ -n "${__se_reuse_advised_fp:-}" ] && [ -n "${__se_reuse_advised_key:-}" ]; then
        _se_advised_write "$PROJECT_DIR" reuse "$__se_harness" "$__se_session_key" "$__se_reuse_advised_fp" "$__se_reuse_advised_key" "$__se_defer_dir"
      fi
      exit 0
    fi
    local __se_lv_check_fp="${__se_now:-}"
    if [ -z "$__se_lv_check_fp" ] && command -v git >/dev/null 2>&1; then
      __se_lv_check_fp=$(_se_tree_fingerprint "$PROJECT_DIR" "${__se_sdir:+$__se_sdir/fp-cache}" 2>/dev/null) || __se_lv_check_fp=""
    fi
    if [ -n "$__se_lv_check_fp" ] && [ -z "${TOOL_MISSING_NOTE:-}" ] && [ -z "${VERIFICATION_UNAVAILABLE:-}" ] \
       && [ -z "${VERIFICATION_DEFERRED:-}" ] \
       && _se_last_verified_match "$PROJECT_DIR" "$__se_lv_check_fp" "${STOP_KEY:-}"; then
      rm -f "$STATE_FILE"
      _se_verification_advisory ''
      if [ -n "${__se_reuse_advised_fp:-}" ] && [ -n "${__se_reuse_advised_key:-}" ]; then
        _se_advised_write "$PROJECT_DIR" reuse "$__se_harness" "$__se_session_key" "$__se_reuse_advised_fp" "$__se_reuse_advised_key" "$__se_defer_dir"
      fi
      exit 0
    fi
    # Doc-only skip: every changed file has a doc extension (.md/.mdx/.rst/.txt).
    # Reuse code-review-subagent's final-path-segment anchor + NONDOC_COUNT==0
    # logic, but over the diff-UNION-untracked set (a turn that only Writes new
    # code files has an empty `git diff HEAD` — those must NOT read as doc-only).
    if ! CHANGED_FILES=$(_se_changed_files); then
      emit_block "git changed files" "could not inspect staged, unstaged and untracked changes"
    fi
    # Distinguish committed scope (TURN_RANGE_FILES) from pending dirty work
    # (CHANGED_FILES) so an unrelated dirty doc never hides a committed code
    # deferral for HEAD.
    COMMITTED_NONDOC_COUNT=0
    while IFS= read -r __se_path; do
      [ -n "$__se_path" ] || continue
      _se_doc_path "$__se_path" || COMMITTED_NONDOC_COUNT=$((COMMITTED_NONDOC_COUNT + 1))
    done <<< "$TURN_RANGE_FILES"
    DIRTY_NONDOC_COUNT=0
    while IFS= read -r __se_path; do
      [ -n "$__se_path" ] || continue
      _se_doc_path "$__se_path" || DIRTY_NONDOC_COUNT=$((DIRTY_NONDOC_COUNT + 1))
    done <<< "$CHANGED_FILES"
    NONDOC_COUNT=$((COMMITTED_NONDOC_COUNT + DIRTY_NONDOC_COUNT))
    if [ "$NONDOC_COUNT" != "0" ]; then
      # Option A (2026-12-08): deferral is not failure. When every check that
      # ran at Stop passed (a failure or a moved tree already blocked) and the
      # only gap is checks deferred to the push gate by design, pass with the
      # advisory naming them and record an unverified receipt that says so.
      # The push gate refuses this head until it has run them itself. A tool
      # or dependency that is missing, or a check that cannot run, still
      # blocks below.
      if [ -n "${VERIFICATION_DEFERRED:-}" ] && [ -z "${TOOL_MISSING_NOTE:-}" ] && [ -z "${VERIFICATION_UNAVAILABLE:-}" ] \
         && _se_deferral_substantive; then
        local __se_def_fp="$__se_lv_check_fp" __se_def_clean=false __se_def_committed=false
        # Bind the record to the tree the checks ran on, as the verified path.
        case "${CHECKS_RUN-unplanned}" in
          ''|unplanned|*[!0-9]*) ;;
          *) [ "$CHECKS_RUN" -eq 0 ] || [ -z "${STOP_FP2:-}" ] || __se_def_fp="$STOP_FP2" ;;
        esac
        if [ -z "${CHANGED_FILES:-}" ]; then
          __se_def_clean=true
        elif [ "$COMMITTED_NONDOC_COUNT" -gt 0 ]; then
          __se_def_committed=true
        fi
        # G1 / H2 / H3: a deferral passes Stop only when its push-gate obligation
        # (including durable per-head persistence when clean or committed code
        # contributed) is actually recorded or staged for native publication.
        # Required receipt persistence failure is non-escapable and must never
        # enter B-ESC.
        if [ -z "$__se_def_fp" ] || ! SE_DEFERRED_COMMITTED="$__se_def_committed" _se_last_verified_write_deferred "$PROJECT_DIR" "$__se_def_fp" "$__se_harness" "$__se_defer_dir" "$__se_def_clean" \
            "${STOP_DEFERRED_NAMES[@]}"; then
          local __se_def_block="receipts: could not record the deferred push-gate receipt in last-verified.json; refusing to pass Stop without persisting the push-gate requirement."
          if [ -n "${VERIFICATION_DEFERRED:-}" ]; then
            __se_def_block="${__se_def_block}
${VERIFICATION_DEFERRED}"
          fi
          _sv_block "$__se_def_block"
        fi
        rm -f "$STATE_FILE"
        if _se_no_git_remote "$PROJECT_DIR"; then
          _se_verification_advisory "stop-verify: every check that ran at Stop passed; the checks named above are not run at Stop (no Git remote is configured for this checkout, so run the relevant project checks locally now and report the command, result, and nonzero test count for test suites; if you add a remote later, the push gate must pass before pushing); receipt recorded as unverified (deferred to the push gate). Task completion is unverified — state this to the user."
        else
          _se_verification_advisory "stop-verify: every check that ran at Stop passed; the checks named above are deferred to the push gate, which must run them before this work is pushed; receipt recorded as unverified (deferred to the push gate). Task completion is unverified until the push gate passes — state this to the user."
        fi
        exit 0
      fi
      # Owner ruling 2026-12-07: a repo with no checks configured must not
      # slow the agent. Record an unverified receipt and pass with the
      # advisory; checks that exist but could not run still block.
      # Not when the change could be what removed the checks: a subtree run
      # (root checks skipped), a tracked check configuration edited, or
      # commits since a recorded Stop that could not be inspected (one of them
      # may have deleted a check configuration). With no record at all there
      # is no earlier configuration to have lost.
      if [ "${CHECKS_RUN-unplanned}" = 0 ] && [ -z "${TOOL_MISSING_NOTE:-}" ] && [ -z "${VERIFICATION_UNAVAILABLE:-}" ] \
         && { [ -z "${VERIFICATION_DEFERRED:-}" ] || { [ "$__se_lv_missing" = 1 ] && ! _se_deferral_substantive; }; } \
         && [ -z "${SUBTREE:-}" ] && { [ "$__se_lv_missing" = 1 ] || ! _se_turn_range_uninspected; } \
         && ! _se_checks_config_touched; then
        if [ -n "$__se_lv_check_fp" ] && ! _se_reconcile_lv_head_obligation "$PROJECT_DIR" "$__se_defer_dir" ""; then
          _sv_block "receipts: could not reconcile the prior per-head push-gate obligation before updating last-verified.json; refusing to pass Stop."
        fi
        local __se_recorded="no receipt recorded"
        if [ -n "$__se_lv_check_fp" ] && _se_last_verified_write "$PROJECT_DIR" "$__se_lv_check_fp" "$__se_harness" 0 "$__se_defer_dir" ""; then
          __se_recorded="receipt recorded as unverified"
        fi
        rm -f "$STATE_FILE"
        _se_verification_advisory "stop-verify: no typecheck/lint/test configured for this repo; $__se_recorded. Task completion is unverified — state this to the user."
        exit 0
      fi
      local why="$TOOL_MISSING_NOTE"
      [ -z "${VERIFICATION_UNAVAILABLE:-}" ] || why="$VERIFICATION_UNAVAILABLE"
      if [ -z "$why" ]; then
        why="no checks ran for this change"
        [ -z "${SUBTREE:-}" ] || why="$why: the subtree ${SUBTREE} has no checks configured and the repository's checks were not run"
        if _se_turn_range_uninspected; then
          why="$why: the commits since the last recorded Stop could not be inspected, so they may have removed a check configuration"
        elif _se_checks_config_touched; then
          why="$why: this turn changed a check configuration file"
        fi
      fi
      emit_block "receipts" "no verification receipt was recorded for this code change: ${why//stop-verify: /}
stop-verify records one when the project's checks run and pass on a Stop; a receipt typed into chat does not count. Make the checks runnable, or tell the user the change is unverified, with the command you ran, its exit code and the diff."
    fi
  fi
}

# --- Step 0: attachment checks (spec 074 T14, amended 2026-11-10). Attach no
# longer waits for its checks job; that verdict gates this Stop, before the
# pure-chat skip, because it binds the worktree, not this turn's edits. ---
__se_av_lib="$__sv_dir/lib/attach-verdict.sh"
[ -r "$__se_av_lib" ] || emit_block "attachment-checks" "missing sibling lib at $__se_av_lib — re-run $_sv_sync"
# shellcheck source=attach-verdict.sh disable=SC1090,SC1091
. "$__se_av_lib" || emit_block "attachment-checks" "unable to load sibling lib at $__se_av_lib — re-run $_sv_sync"

# Serialize expiry and claims on the existing Stop directory. Otherwise a
# second reaper could remove a fresh claim after both saw the expired one.
# Only a new claim returns success. A busy or unavailable store means advice.
_sv_husky_markers() {
  local dir="${__se_sdir%/*}" restored="$1" claim="$2"
  [ -n "$dir" ] && [ ! -L "$dir" ] || return 1
  # shellcheck disable=SC2016 # Perl source
  /usr/bin/env -u PERL5OPT -u PERL5LIB -u PERLLIB -u PERL5DB /usr/bin/perl -MFcntl=:DEFAULT,:flock -e '
    my ($dir, $project, $restored, $claim) = @ARGV;
    sysopen(my $folder, $dir, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) or exit 1;
    $SIG{ALRM} = sub { exit 1 };
    alarm 2;
    -d $folder && -O $folder && flock($folder, LOCK_EX) && chdir($folder) or exit 1;
    alarm 0;
    my $marker = qr/\Ahusky-advised\.(?:claude|codex|pi|antigravity)\.(?:default|[a-f0-9]{16})\.([a-f0-9]{64})\z/;
    my $cutoff = time - 30 * 86400;
    opendir(my $entries, ".") or exit 1;
    my @names = grep { /$marker/ } readdir $entries;
    closedir $entries;
    # A reset may have happened while this healthy Stop waited for the lock.
    my $clear = "";
    my ($id) = $restored =~ m{/([a-f0-9]{64})\z};
    if (defined $id && grep { /\.$id\z/ } @names) {
      if (open(my $git, "-|", "git", "-C", $project, "config", "--local", "--get", "core.hooksPath")) {
        my $path = <$git> // "";
        $clear = $id if close($git) && $path eq "$restored\n";
      }
    }
    for my $name (@names) {
      my ($id) = $name =~ $marker;
      my @s = lstat $name;
      next unless @s && -d _ && $s[4] == $<;
      rmdir $name if $id eq $clear || $s[9] < $cutoff;
    }
    exit 1 unless $claim =~ $marker;
    exit(mkdir($claim, 0700) ? 0 : 1);
  ' "$dir" "$PROJECT_DIR" "$restored" "$claim" 2>/dev/null
}

# Husky prepare can change the shared Git config without changing the tree or
# invalidating the attachment verdict. Check before reuse and again after
# project checks. Only the owner can tell a reset from an intentional switch.
_sv_check_husky_reset() {
  local home="${TRELLIS_HOME:-${HOME:+$HOME/.trellis}}" common checkout worktree owners owner managed=false current restored=""
  [ -n "$home" ] || return 0
  while [[ "$home" == */ ]]; do home="${home%/}"; done
  current="$(command git -C "$PROJECT_DIR" config --local --get core.hooksPath 2>/dev/null)" || return 0
  while [[ "$current" == */ ]]; do current="${current%/}"; done
  case "$current" in
    .husky/_|*/.husky/_|.husky|*/.husky) ;;
    "$home/state/git-hooks/"*)
      __se_husky_note=""
      # Healthy checkouts with no markers need no additional processes.
      [ -n "$__se_sdir" ] && [ ! -L "${__se_sdir%/*}" ] || return 0
      set -- "${__se_sdir%/*}"/husky-advised.*
      [ -e "${1:-}" ] || [ -L "${1:-}" ] || return 0
      restored="$current" ;;
    *) return 0 ;;
  esac
  common="$(command git -C "$PROJECT_DIR" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || return 0
  common="$(unset CDPATH; cd -P "$common" 2>/dev/null && pwd -P)" || return 0
  checkout="$(_se_stop_sha256_text "$common")" || return 0
  if [ -n "$restored" ]; then
    # A configured path alone cannot authorize clearing a different checkout.
    [ "$restored" = "$home/state/git-hooks/$checkout" ] || restored=""
    _sv_husky_markers "$restored" "" || true
    return 0
  fi
  worktree="$(_se_stop_sha256_text "$PROJECT_DIR")" || return 0
  owners="$home/state/attachments/$checkout"
  [ -f "$owners/$worktree.json" ] && [ ! -L "$owners/$worktree.json" ] || return 0
  # A linked worktree has hooks disabled in its own record. As in
  # hookspath-check.sh, the shared directory or a sibling can establish ownership.
  if [ -L "$home/state/git-hooks/$checkout" ] || [ ! -d "$home/state/git-hooks/$checkout" ]; then
    for owner in "$owners/"*.json; do
      [ -f "$owner" ] && [ ! -L "$owner" ] || continue
      jq -e '.git_hooks.enabled == true and (.git_hooks.managed_hooks_path // "") != ""' "$owner" >/dev/null 2>&1 || continue
      managed=true
      break
    done
    [ "$managed" = true ] || return 0
  fi
  # Claim immediately, even when native Stop discards staged success receipts
  # on denial. If we cannot remember a block, advise instead of looping.
  if _sv_husky_markers "" "husky-advised.$__se_harness.$__se_session_key.$checkout"; then
    _sv_block "attachment-checks: local core.hooksPath selects Husky (.husky or .husky/_). Trellis push checks and automatic worktree attachment are inactive. Report this to the owner and do not repair it or push. Only the owner should consider trellis doctor --fix. Use HUSKY=0 only for package installs.${1:+$'\n'$1}"
  fi
  __se_husky_note="Trellis push checks remain inactive (Husky). Report to the owner and do not repair or push."
}
_sv_check_husky_reset
if ! __se_av_reason="$(trellis_attach_verdict_stop "$PROJECT_DIR")"; then
  emit_block "attachment-checks" "$__se_av_reason"
fi

# --- Step 1: TodoWrite check (runs before the dirty-tree skip — pure-chat turns
# can close todos via TodoWrite without touching files; receipts-required must
# still hold). ---
if [ -z "${TODOS_FILE:-}" ]; then
  case "$__se_harness" in
    claude) TODOS_FILE="${PROJECT_DIR}/.claude/todos.json" ;;
    codex)
      if [ -f "${PROJECT_DIR}/.codex/todos.json" ]; then
        TODOS_FILE="${PROJECT_DIR}/.codex/todos.json"
      else
        TODOS_FILE="${PROJECT_DIR}/.claude/todos.json"
      fi
      ;;
    pi)
      if [ -f "${PROJECT_DIR}/.pi/todos.json" ]; then
        TODOS_FILE="${PROJECT_DIR}/.pi/todos.json"
      else
        TODOS_FILE="${PROJECT_DIR}/.claude/todos.json"
      fi
      ;;
    antigravity)
      if [ -f "${PROJECT_DIR}/.agents/todos.json" ]; then
        TODOS_FILE="${PROJECT_DIR}/.agents/todos.json"
      else
        TODOS_FILE="${PROJECT_DIR}/.claude/todos.json"
      fi
      ;;
    *)
      if [ "$_sv_protocol" = codex ] && [ -f "${PROJECT_DIR}/.codex/todos.json" ]; then
        TODOS_FILE="${PROJECT_DIR}/.codex/todos.json"
      else
        TODOS_FILE="${PROJECT_DIR}/.claude/todos.json"
      fi
      ;;
  esac
fi
if [ -f "$TODOS_FILE" ]; then
  # Parse before slicing so jq's status cannot be hidden by the head pipeline.
  if ! OPEN_TODOS=$(jq -r '
    [.. | objects | select(.status? == "in_progress" or .status? == "pending")]
    | map("- [\(.status)] \(.content // .task // "?")")
    | .[]
  ' "$TODOS_FILE" 2>&1); then
    emit_block "TodoWrite" "could not parse todos file ${TODOS_FILE}:
${OPEN_TODOS}"
  fi
  OPEN_TODOS=$(printf '%s\n' "$OPEN_TODOS" | head -20)

  if [ -n "$OPEN_TODOS" ]; then
    emit_block "TodoWrite" "open tasks remain — complete, defer with reason, or abandon with reason:
${OPEN_TODOS}"
  fi
fi

# _se_all_doc_paths: stdin is one path per line. Succeeds iff every non-empty
# path is a doc file (.md/.mdx/.rst/.txt). A rename ("old -> new"), a quoted
# path and a directory entry are never a plain doc, so they read as code.
# It reads its input to the end, so a producer never writes to a closed pipe.
_se_all_doc_paths() {
  local p docs=0
  while IFS= read -r p; do
    [ -n "$p" ] && [ "$docs" = 0 ] || continue
    case "$p" in
      *' -> '* | '"'* | */) docs=1; continue ;;
    esac
    _se_doc_path "$p" || docs=1
  done
  return "$docs"
}

# --- Guard 2: no file edits this turn → pure chat; skip typecheck/lint/test.
# The shortcut applies only to an inspectable Git worktree. Otherwise the
# downstream receipt gate blocks when it cannot inspect changes (unless receipt
# checks were explicitly disabled), even when no project checks are configured.
__se_git_tree=0
if command -v git >/dev/null 2>&1 && git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  __se_git_tree=1
  # Porcelain output is empty iff worktree matches HEAD (no staged, unstaged, or untracked changes).
  # NOTE: earlier versions used `grep -c '^' || echo 0` here — that doubles output to "0\n0"
  # when empty (grep -c prints 0 AND exits non-zero), breaking the numeric test.
  # Hook state is left out, as in the fingerprint and the changed-file set.
  if ! WORKTREE_STATUS=$(_se_hook_state_git status --porcelain --untracked-files=all 2>&1); then
    emit_block "git status" "could not inspect worktree changes:
${WORKTREE_STATUS}"
  fi
  if [ "$TURN_STATE" = "same" ]; then
    # Nothing changed since the last recorded Stop decision: no receipt is
    # owed. Before reusing an unverified head-bound decision (including legacy
    # clean deferrals/escapes without per-head entries), reconcile its durable
    # per-head record and refuse on repair failure.
    if [ -n "$__se_lv_unverified" ]; then
      if ! _se_reconcile_lv_head_obligation "$PROJECT_DIR" "$__se_defer_dir" ""; then
        _sv_block "receipts: could not reconcile the per-head push-gate obligation for this tree; refusing to reuse the unverified Stop decision without persisting it."
      fi
      # The record says that no check failed on this tree: only a tool was
      # missing, or every check was deferred to the push gate or none is
      # configured (no block reason). End the row of failed checks here too, as
      # emit_block and a passing Stop do.
      if [[ -z "$__se_lv_block" || "$__se_lv_block" = receipts:* ]] && [ -f "$STATE_FILE" ]; then
        read -r __se_fc_hash __se_fc_count __se_fc_vcount _ < "$STATE_FILE"
        printf '%s %s %s 0\n' "$__se_fc_hash" "$__se_fc_count" "$__se_fc_vcount" > "$STATE_FILE" 2>/dev/null || true
      fi
      __se_no_remote=""
      if [ "$__se_lv_unverified" = 'deferred to the push gate' ] && _se_no_git_remote "$PROJECT_DIR"; then
        __se_no_remote=1
      fi
      __se_ua_result="${__se_lv_unverified}|${__se_lv_clean}|${__se_lv_deferred}|${__se_lv_block}${__se_no_remote:+|no-remote}"
      if ! _se_advised_match "$PROJECT_DIR" unverified "$__se_harness" "$__se_session_key" "$__se_now" "$__se_ua_result"; then
        __se_lv_gate=""
        case "$__se_lv_unverified" in
          'escaped after 2 blocks')
            __se_lv_gate=" The push gate refuses this head until a Stop verifies it."
            ;;
          'deferred to the push gate')
            __se_def_label="the deferred checks"
            [ -z "$__se_lv_deferred" ] || __se_def_label="the deferred checks (${__se_lv_deferred})"
            if [ -n "$__se_no_remote" ]; then
              if [ "$__se_lv_clean" = "true" ]; then
                __se_lv_gate=" No Git remote is configured for this checkout; run the relevant project checks locally for ${__se_def_label} and report the command, result, and nonzero test count for test suites (if you add a remote later, the push gate must pass before pushing)."
              elif [ "$__se_lv_committed" = "true" ]; then
                __se_lv_gate=" Committed code on this head and uncommitted changes remain, and no Git remote is configured for this checkout; run the relevant project checks locally for ${__se_def_label} and report the command, result, and nonzero test count for test suites (if you add a remote later, the push gate must pass before pushing)."
              else
                __se_lv_gate=" Uncommitted changes remain and no Git remote is configured for this checkout; run the relevant project checks locally for ${__se_def_label} and report the command, result, and nonzero test count for test suites (if you add a remote later, the push gate must pass before pushing)."
              fi
            elif [ "$__se_lv_clean" = "true" ]; then
              __se_lv_gate=" The push gate must run and pass ${__se_def_label} for this head before pushing."
            elif [ "$__se_lv_committed" = "true" ]; then
              __se_lv_gate=" Committed code on this head and uncommitted changes remain; the push gate must run and pass ${__se_def_label} before pushing."
            else
              __se_lv_gate=" Uncommitted changes remain; once committed, the push gate must run and pass ${__se_def_label} before pushing."
            fi
            ;;
        esac
        _sv_stop_notice "stop-verify: nothing changed since the last Stop, which recorded this tree as unverified (${__se_lv_unverified}${__se_lv_block:+: $__se_lv_block}).${__se_lv_gate} Tell the user the work is unverified and why."
        _se_advised_write "$PROJECT_DIR" unverified "$__se_harness" "$__se_session_key" "$__se_now" "$__se_ua_result" "$__se_defer_dir"
      elif [ -n "$__se_defer_dir" ] && [ -d "$__se_defer_dir" ] && [ ! -L "$__se_defer_dir" ]; then
        # HI1: tell the native coordinator that an unresolved unverified
        # warning was suppressed so it is never mistaken for positive resolution.
        ( umask 077 && printf '1\n' > "$__se_defer_dir/suppressed-unverified" && chmod 600 "$__se_defer_dir/suppressed-unverified" ) 2>/dev/null || true
      fi
    fi
    _sv_stop_notice ''
    exit 0
  fi
  _se_advised_clear "$PROJECT_DIR" unverified "$__se_harness" "$__se_session_key"
  # Git's ordinary status intentionally hides flagged tracked files. Include
  # their actual content changes before applying the clean/doc-only shortcuts.
  if ! FLAGGED_CHANGED=$(_se_flagged_changed_lines "$PROJECT_DIR"); then
    emit_block "git changed files" "could not inspect flagged tracked files"
  fi
  if [ -n "$FLAGGED_CHANGED" ]; then
    WORKTREE_STATUS="${WORKTREE_STATUS}${WORKTREE_STATUS:+$'\n'}$(printf '%s\n' "$FLAGGED_CHANGED" | awk '{print " M " $0}')"
  fi
  # No record and no commit yet: nothing was committed, so only the
  # uncommitted changes count. With any commit and no record the committed
  # range stays unknown: checks run on the changes and the committed paths
  # are deferred to the push gate.
  if [ "$__se_lv_missing" = 1 ] && [ "${__se_now%% *}" = unborn ]; then
    TURN_RANGE_FILES=""
  fi
  if [ -z "$WORKTREE_STATUS" ] && [ -z "$TURN_RANGE_FILES" ]; then
    # Preserve the clean-tree fallback only when no committed range is known.
    if [ "$TURN_STATE" = "changed" ]; then
      _se_receipt_gate
    fi
    _sv_stop_notice ''
    exit 0
  fi

  # bug #6: a dirty tree whose every path is a doc, with commits since the last
  # recorded Stop that are docs too, changed no code. Skip the heavy
  # typecheck/lint/test; only the receipt gate runs (it owes no receipt for
  # docs). A code path, a rename, a quoted or directory entry, a committed code
  # path (TURN_RANGE_FILES) or an unknown committed range keeps the full run.
  if { printf '%s\n' "$WORKTREE_STATUS" | cut -c4-; printf '%s\n' "$TURN_RANGE_FILES"; } \
        | _se_all_doc_paths; then
    _se_receipt_gate
    _sv_stop_notice ''
    exit 0
  fi
fi

# Defer every check visibly when Stop cannot bind them to the lane's changes.
# The receipt gate still decides the turn; no pass is recorded or reused.
_se_defer_all() {
  _se_defer_check 'checks' "$1"
  _se_receipt_gate
  rm -f "$STATE_FILE"
  _se_verification_advisory ''
  exit 0
}

# Only a directory with no .git entry at or above it is confirmed non-Git;
# a repository Git cannot read is a failed inspection and still blocks.
_se_confirmed_non_git() {
  local dir="$PROJECT_DIR"
  while [ -n "$dir" ]; do
    if [ -e "$dir/.git" ] || [ -L "$dir/.git" ]; then return 1; fi
    dir=${dir%/*}
  done
  [ ! -e /.git ] && [ ! -L /.git ]
}

if [ "$__se_git_tree" = 0 ]; then
  if _se_confirmed_non_git; then
    _se_defer_all 'the project is not a Git worktree, so Stop cannot scope them to changed files'
  fi
  command -v git >/dev/null 2>&1 || emit_block 'git changed files' 'Git is unavailable on PATH'
fi

# --- Subtree scoping. If every changed file shares one subtree with its own
# manifest, run scoped checks there instead of repo-root. Opt-out:
# PROCESS_GATE_FORCE_ROOT=1.
if ! STOP_CHANGED_FILES=$(_se_changed_files); then
  emit_block "git changed files" "could not inspect staged, unstaged and untracked changes"
fi
case "$TURN_RANGE_FILES" in
  .trellis-turn-range-unknown) _se_defer_check 'checks for committed paths' 'the commits since the last recorded Stop are unknown' ;;
esac
STOP_CHANGED_FILES=$(printf '%s\n%s\n' "$STOP_CHANGED_FILES" "$TURN_RANGE_FILES" | sort -u)
case "$STOP_CHANGED_FILES" in
  .trellis-encoded-path-*|*$'\n'.trellis-encoded-path-*) _se_defer_all 'a changed path name cannot be passed to a check' ;;
esac
# A deleted nested manifest moves its files into an enclosing package, so the
# scope Stop would select is not the lane's package. A deleted root manifest
# has no enclosing package and falls through to the check-config rule.
while IFS= read -r __se_path; do
  case "$__se_path" in
    */*)
      case "${__se_path##*/}" in
        package.json|go.mod|pyproject.toml|pytest.ini|Cargo.toml)
          [ -e "./$__se_path" ] || [ -L "./$__se_path" ] || _se_defer_all 'a project manifest was deleted' ;;
      esac
      ;;
  esac
done <<< "$STOP_CHANGED_FILES"
_se_prepare_toolchain_shims "$PROJECT_DIR"
SUBTREE=""
if [ "${PROCESS_GATE_FORCE_ROOT:-0}" != "1" ]; then
  if ! SUBTREE="$(_se_find_subtree)"; then
    emit_block "git changed files" "could not inspect staged, unstaged and untracked changes"
  fi
  [ "$SUBTREE" != / ] || _se_defer_all 'changes span multiple project subtrees'
  if [ -n "$SUBTREE" ]; then
    if ! CDPATH='' cd -P -- "./$SUBTREE" 2>/dev/null || [[ "$PWD/" != "$PROJECT_DIR/"* ]]; then
      emit_block "subtree" "could not enter selected verification subtree: ${SUBTREE}"
    fi
  fi
fi

CHECKS_RUN=0

# Steps 2–3 plan their checks instead of running them one by one; step 4
# only names the test suites it leaves to the push gate. The plan is the
# input of the reuse key (spec 072 U8): a pass receipt for the same key
# skips the run. Otherwise every check runs, groups concurrently and the
# members of a group in order; the first planned check that failed blocks
# with the same reason the sequential run gave.
__se_ck_id=(); __se_ck_form=(); __se_ck_label=()
__se_ck_group=(); __se_ck_dir=(); __se_ck_cmd=()
# _se_plan_check <id> <argv|shell> <block step> <group> <dir> <command...>
_se_plan_check() {
  local n=${#__se_ck_id[@]}
  __se_ck_id[n]=$1; __se_ck_form[n]=$2; __se_ck_label[n]=$3
  __se_ck_group[n]=$4; __se_ck_dir[n]=$5
  shift 5
  # An argv check keeps each word's boundary: plain words are unchanged, and
  # any other word is quoted, which also keeps it out of pass reuse.
  if [ "${__se_ck_form[n]}" = argv ]; then
    __se_ck_cmd[n]=$(printf '%q ' "$@")
    __se_ck_cmd[n]=${__se_ck_cmd[n]% }
  else
    __se_ck_cmd[n]="$*"
  fi
  CHECKS_RUN=$((CHECKS_RUN + 1))
}

# Parse before ANY JS runner/version probe: absent installs cannot mask a bad
# manifest.
HAS_TEST=""
if [ -f package.json ]; then
  if ! PACKAGE_INFO=$(jq -c '{test: (.scripts.test // "")}' package.json 2>&1) || [ -z "$PACKAGE_INFO" ]; then
    emit_block "package.json" "could not parse package.json while detecting verification dependencies:
${PACKAGE_INFO}"
  fi
  HAS_TEST=$(printf '%s' "$PACKAGE_INFO" | jq -r '.test')
fi

# Search only this checkout: workspaces may hoist dependencies, including via
# directory symlinks. Yarn PnP installs need no node_modules directory.
_se_js_install_present() {
  local dir="$PWD" root
  root=$(git rev-parse --show-toplevel 2>/dev/null) || root="$PROJECT_DIR"
  root=$(unset CDPATH; cd "$root" 2>/dev/null && pwd -P) || root="$PWD"
  case "$dir/" in "$root/"*) ;; *) root="$dir" ;; esac
  while :; do
    [ -d "$dir/node_modules" ] || [ -f "$dir/.pnp.cjs" ] || [ -f "$dir/.pnp.js" ] && return 0
    [ "$dir" != "$root" ] && [ "$dir" != / ] || return 1
    dir=$(dirname "$dir")
  done
}
JS_AVAILABLE=0
_se_js_install_present && JS_AVAILABLE=1
_se_js_unavailable() {
  local note="stop-verify: verification unavailable: dependencies not installed ($PWD; no node_modules directory or installed Yarn PnP artifact in checkout ancestors)."
  case "$VERIFICATION_UNAVAILABLE" in *"$note"*) return ;; esac
  VERIFICATION_UNAVAILABLE="${VERIFICATION_UNAVAILABLE:+$VERIFICATION_UNAVAILABLE$'\n'}$note"
}

# Resolve only an installed tool. A direct .venv path preserves project
# precedence without letting a launcher synchronize or build the project.
_se_resolve_python_tool() {
  local tool="$1"

  if [ -x ".venv/bin/$tool" ]; then
    printf '%s' ".venv/bin/$tool"
  elif command -v "$tool" >/dev/null 2>&1; then
    printf '%q' "$(command -v "$tool")"
  fi
}

# _se_mypy_config_files — look for a files declaration in mypy's config
# section. A nearer INI config takes precedence over pyproject.toml.
_se_mypy_config_files() {
  local config section
  for config in mypy.ini .mypy.ini pyproject.toml setup.cfg; do
    [ -f "$config" ] || continue
    case "$config" in pyproject.toml) section='tool[.]mypy' ;; *) section=mypy ;; esac
    awk -v section="$section" '
    /^[[:space:]]*\[/ { in_mypy = ($0 ~ ("^[[:space:]]*\\[[[:space:]]*" section "[[:space:]]*\\]")); next }
    in_mypy && /^[[:space:]]*files[[:space:]]*=/ { found = 1 }
    END { exit (found ? 0 : 1) }
    ' "$config"
    return
  done
  return 1
}

# _se_python_sources — the changed Python files in the selected checkout.
# Sets SRC_TARGETS (shell-quoted, ./-prefixed), SRC_DELETED (a changed path no
# longer exists) and SRC_UNUSABLE (a changed path is a symlink or escapes the
# checkout). Each distinct directory is resolved once.
_se_python_sources() {
  local file dir phys quoted ok=$'\n' bad=$'\n'
  SRC_TARGETS=""; SRC_DELETED=0; SRC_UNUSABLE=0
  while IFS= read -r file; do
    if [ -n "$SUBTREE" ]; then
      case "$file" in "$SUBTREE"/*) file="${file#"$SUBTREE"/}" ;; *) continue ;; esac
    fi
    case "$file" in *.py|*.pyi) ;; *) continue ;; esac
    if [ ! -e "./$file" ] && [ ! -L "./$file" ]; then SRC_DELETED=1; continue; fi
    if [ ! -f "./$file" ] || [ -L "./$file" ]; then SRC_UNUSABLE=1; continue; fi
    case "$file" in */*) dir=${file%/*} ;; *) dir=. ;; esac
    case "$bad" in *$'\n'"$dir"$'\n'*) SRC_UNUSABLE=1; continue ;; esac
    case "$ok" in
      *$'\n'"$dir"$'\n'*) ;;
      *)
        if phys=$(unset CDPATH; cd -P -- "./$dir" 2>/dev/null && pwd -P) && [[ "$phys/" == "$PWD/"* ]]; then
          ok="$ok$dir"$'\n'
        else
          bad="$bad$dir"$'\n'; SRC_UNUSABLE=1; continue
        fi ;;
    esac
    printf -v quoted '%q' "./$file"
    SRC_TARGETS="$SRC_TARGETS $quoted"
  done <<< "$STOP_CHANGED_FILES"
}

_se_python_sources

# _se_go_target — set GO_TARGET (one shell-quoted package directory),
# GO_MANIFEST when the module manifest changed (every package is then in
# scope, which no single-package check covers), and GO_INCOMPLETE when a changed
# package was removed or resolves outside the selected checkout: its
# importers are then unchecked, which is named. GO_MULTIPLE means changed Go
# paths name more than one directory.
_se_go_target() {
  local file dir root="" seen="" phys present go
  [ -z "$SUBTREE" ] || root="$SUBTREE/"
  while IFS= read -r file; do
    case "$file" in "${root}go.mod"|"${root}go.sum"|"${root}go.work"|"${root}go.work.sum") GO_MANIFEST=1; return ;; esac
  done <<< "$STOP_CHANGED_FILES"
  while IFS= read -r file; do
    case "$file" in "$root"*.go) file="${file#"$root"}" ;; *) continue ;; esac
    case "$file" in */*) dir=${file%/*} ;; *) dir=. ;; esac
    [ "$seen" != "$dir" ] || continue
    if [ -n "$seen" ]; then GO_MULTIPLE=1; return; fi
    seen="$dir"
    present=0
    for go in "./$dir"/*.go; do [ -f "$go" ] && present=1 && break; done
    if [ "$present" = 0 ] || ! phys=$(unset CDPATH; cd -P -- "./$dir" 2>/dev/null && pwd -P); then
      GO_INCOMPLETE=1
    elif [ "$phys" = "$PWD" ]; then
      GO_TARGET=.
    elif [[ "$phys/" == "$PWD/"* ]]; then
      printf -v GO_TARGET '%q' "./${phys#"$PWD/"}"
    else
      GO_INCOMPLETE=1
    fi
  done <<< "$STOP_CHANGED_FILES"
}

# A workspace root plans its checks across every member. Only a selected
# member package or crate bounds them to the lane.
JS_WORKSPACE=0
if [ -f pnpm-workspace.yaml ] || [ -f lerna.json ] || [ -f nx.json ] || [ -f turbo.json ] || [ -f rush.json ] \
   || { [ -f package.json ] && jq -e '.workspaces | if type == "array" then length > 0
        elif type == "object" then (.packages // []) | length > 0 else false end' package.json >/dev/null 2>&1; }; then
  JS_WORKSPACE=1
fi

# Ask the selected compiler for its resolved inputs without typechecking.
# This includes imports and inherited includes. Installed dependency
# declarations are expected; other files must physically belong to this
# package. A compiler that cannot produce the inventory is deferred.
_se_ts_scope_is_local() {
  /usr/bin/env -u PERL5OPT -u PERL5LIB -u PERLLIB -u PERL5DB \
    perl -MCwd=abs_path -MFile::Basename=dirname -MPOSIX -e '
      my $root = shift @ARGV;
      my $pid = open(my $files, "-|");
      exit 1 unless defined $pid;
      if ($pid == 0) {
        defined POSIX::setsid() or POSIX::_exit(1);
        exec @ARGV or POSIX::_exit(1);
      }
      my $defer = sub {
        kill "KILL", -$pid, $pid;
        waitpid $pid, 0;
        exit 1;
      };
      local @SIG{qw(ALRM TERM INT HUP)} = ($defer) x 4;
      alarm 30;
      my %contained = ($root => 1);
      my $have_files;
      while (my $path = <$files>) {
        chomp $path;
        $defer->() unless $path =~ m{^/} && -f $path;
        my $physical = abs_path($path) // $defer->();
        $have_files = 1;
        next if $path =~ m{/node_modules/} && $physical =~ m{/node_modules/.*\.d\.(?:ts|mts|cts)$};
        $defer->() unless index($physical, "$root/") == 0;
        for (my $dir = dirname($physical); !$contained{$dir}; $dir = dirname($dir)) {
          $defer->() if -e "$dir/package.json" || -e "$dir/.git";
          $contained{$dir} = 1;
        }
      }
      exit(close($files) && $have_files ? 0 : 1);
    ' "$PWD" "$@" --noEmit --listFilesOnly --pretty false </dev/null 2>/dev/null
}

# --- Step 2: Typecheck ---
# TypeScript (P45: tsrs -> tsgo -> tsc)
if [ -f "tsconfig.json" ]; then
  if [ "$JS_WORKSPACE" -eq 1 ]; then
    _se_defer_check 'typecheck (tsc)' 'no single package selected in the workspace'
  elif grep -qE '\.\./|"\.\."|"references"' tsconfig.json; then
    # A parent path or project reference can pull sibling sources in.
    _se_defer_check 'typecheck (tsc)' 'tsconfig.json reaches outside the selected package'
  elif [ "$JS_AVAILABLE" -eq 0 ]; then
    _se_js_unavailable
  else
    __se_tsc=()
    for __se_ts_tool in tsrs tsgo tsc; do
      if __se_bin=$(_se_node_bin "$__se_ts_tool" "$PWD"); then
        __se_tsc=("$__se_bin")
        break
      fi
    done
    if [ "${#__se_tsc[@]}" -eq 0 ] && command -v npx >/dev/null 2>&1; then
      __se_tsc=(npx --no-install tsc)
    fi
    if [ "${#__se_tsc[@]}" -eq 0 ]; then
      _se_tool_missing 'typecheck (tsc)' npx
    elif _se_ts_scope_is_local "${__se_tsc[@]}"; then
      _se_plan_check "typecheck.$__se_ts_tool" argv "typecheck ($__se_ts_tool)" tsc "$PWD" "${__se_tsc[@]}" --noEmit
    else
      _se_defer_check "typecheck ($__se_ts_tool)" 'the effective TypeScript project could not be bounded to one package'
    fi
  fi
fi

# Python (mypy)
MYPY_CMD="$(_se_resolve_python_tool mypy)"
if [ -z "$MYPY_CMD" ] && { [ -f "mypy.ini" ] || grep -q '\[tool.mypy\]' pyproject.toml 2>/dev/null; }; then
  if [ -f "uv.lock" ] || [ -f "pdm.lock" ]; then
    _se_defer_check 'typecheck (mypy)' 'mypy is not installed; Stop does not synchronize the project environment'
  else
    _se_tool_missing 'typecheck (mypy)' mypy
  fi
fi
if [ -n "$MYPY_CMD" ]; then
  HAS_MYPY_CFG=0
  [ -f "mypy.ini" ] && HAS_MYPY_CFG=1
  if [ -f "pyproject.toml" ] && grep -q '\[tool.mypy\]' pyproject.toml 2>/dev/null; then
    HAS_MYPY_CFG=1
  fi
  if [ "$HAS_MYPY_CFG" = "1" ]; then
    # Respect the project's explicit file set without running it outside the
    # changed-file scope or overriding its exclusions with positionals.
    # A deleted or unusable path still runs the rest, and its gap is named.
    if _se_mypy_config_files; then
      _se_defer_check 'typecheck (mypy)' 'project configuration defines its own files'
    else
      if [ "$SRC_DELETED" = 1 ] || [ "$SRC_UNUSABLE" = 1 ]; then
        _se_defer_check 'typecheck (mypy)' 'a changed Python file was deleted or cannot be passed to mypy'
      fi
      if [ -n "$SRC_TARGETS" ]; then
        _se_plan_check typecheck.mypy shell "typecheck (mypy)" mypy "$PWD" "$MYPY_CMD$SRC_TARGETS"
      elif [ "$SRC_DELETED$SRC_UNUSABLE" = 00 ]; then
        _se_defer_check 'typecheck (mypy)' 'no changed Python files in the verification scope'
      fi
    fi
  fi
fi

# Rust: cargo check and Clippy compile the crate, which runs its build
# scripts and procedural macros: project code that can start anything, a test
# or a container included. Both go to the push gate with cargo test, for a
# crate and a workspace alike.
STOP_DEFERRED_CHECKS=()
[ ! -f Cargo.toml ] || STOP_DEFERRED_CHECKS+=('cargo check' 'cargo clippy')

# Go
if [ -f "go.mod" ] && ! command -v go >/dev/null 2>&1; then
  _se_tool_missing "Go vet and tests" go
fi
GO_TARGET=""; GO_INCOMPLETE=0; GO_MANIFEST=0; GO_MULTIPLE=0
if [ -f "go.mod" ] && command -v go >/dev/null 2>&1; then
  _se_go_target
  [ "$GO_INCOMPLETE" = 0 ] || _se_defer_check 'Go vet and tests' 'a changed Go package was removed or resolves outside the checkout'
  if command -v golangci-lint >/dev/null 2>&1; then
    GO_DEFER_NAME='Go vet and golangci-lint'
    GO_MANIFEST_REASON='the module manifest changed, so they cannot be bounded to one package'
  else
    GO_DEFER_NAME='typecheck (go vet)'
    GO_MANIFEST_REASON='the module manifest changed, so it cannot be bounded to one package'
  fi
  if [ "$GO_MANIFEST" = 1 ]; then
    _se_defer_check "$GO_DEFER_NAME" "$GO_MANIFEST_REASON"
  elif [ "$GO_MULTIPLE" = 1 ]; then
    GO_TARGET=""
    _se_defer_check "$GO_DEFER_NAME" 'changed Go files span more than one package'
  elif [ -n "$GO_TARGET" ]; then
    _se_plan_check typecheck.go-vet shell "typecheck (go vet)" go-vet "$PWD" "go vet $GO_TARGET"
  elif [ "$GO_INCOMPLETE" = 0 ]; then
    _se_defer_check 'Go vet and tests' 'no changed Go packages in the verification scope'
  fi
fi

# --- Step 3: Lint (selected package or crate; P45: oxlint -> biome -> eslint) ---
ESLINT_VERSION=""
JS_LINT=""
if [ -f "oxlint.config.ts" ] || [ -f "oxlint.config.mts" ] || [ -f "oxlint.config.cts" ] \
   || [ -f "oxlint.config.js" ] || [ -f "oxlint.config.mjs" ] || [ -f "oxlint.config.cjs" ] \
   || [ -f "oxlint.config.json" ] || [ -f ".oxlintrc.json" ]; then
  JS_LINT=oxlint
elif [ -f "biome.json" ] || [ -f "biome.jsonc" ]; then
  JS_LINT=biome
elif [ -f ".eslintrc" ] || [ -f ".eslintrc.js" ] || [ -f ".eslintrc.cjs" ] \
   || [ -f ".eslintrc.json" ] || [ -f ".eslintrc.yml" ] || [ -f ".eslintrc.yaml" ] \
   || [ -f "eslint.config.js" ] || [ -f "eslint.config.mjs" ] || [ -f "eslint.config.cjs" ] \
   || [ -f "eslint.config.ts" ] || [ -f "eslint.config.mts" ] || [ -f "eslint.config.cts" ]; then
  JS_LINT=eslint
fi
if [ -n "$JS_LINT" ] && [ "$JS_WORKSPACE" -eq 1 ]; then
  _se_defer_check "lint ($JS_LINT)" 'no single package selected in the workspace'
elif [ "$JS_LINT" = oxlint ]; then
  if __se_bin=$(_se_node_bin oxlint "$PWD"); then
    _se_plan_check lint.oxlint argv "lint (oxlint)" eslint "$PWD" "$__se_bin" . --quiet
  elif command -v oxlint >/dev/null 2>&1; then
    _se_plan_check lint.oxlint argv "lint (oxlint)" eslint "$PWD" oxlint . --quiet
  elif [ "$JS_AVAILABLE" -eq 0 ]; then
    _se_js_unavailable
  else
    _se_tool_missing "lint (oxlint)" oxlint
  fi
elif [ "$JS_LINT" = biome ]; then
  if __se_bin=$(_se_node_bin biome "$PWD"); then
    _se_plan_check lint.biome argv "lint (biome)" eslint "$PWD" "$__se_bin" check .
  elif command -v biome >/dev/null 2>&1; then
    _se_plan_check lint.biome argv "lint (biome)" eslint "$PWD" biome check .
  elif [ "$JS_AVAILABLE" -eq 0 ]; then
    _se_js_unavailable
  else
    _se_tool_missing "lint (biome)" biome
  fi
elif [ "$JS_LINT" = eslint ]; then
  if [ "$JS_AVAILABLE" -eq 0 ]; then
    _se_js_unavailable
  elif __se_bin=$(_se_node_bin eslint "$PWD"); then
    if ! ESLINT_VERSION=$("$__se_bin" --version 2>/dev/null); then
      ESLINT_VERSION=""
      ESLINT_PROBE_NOTE="stop-verify: eslint version probe failed; lint ran without pass reuse."
    fi
    _se_plan_check lint.eslint argv "lint (eslint)" eslint "$PWD" "$__se_bin" . --quiet
  elif ! command -v npx >/dev/null 2>&1; then
    _se_tool_missing "lint (eslint)" npx
  elif ESLINT_VERSION=$(npx --no-install eslint --version 2>/dev/null); then
    _se_plan_check lint.eslint argv "lint (eslint)" eslint "$PWD" npx --no-install eslint . --quiet
  else
    # Configured, dependencies installed, and no eslint: name it, as oxlint
    # and biome do. Silence here read as "no lint configured".
    ESLINT_VERSION=""
    _se_tool_missing "lint (eslint)" eslint
  fi
fi

# ruff, from the project's own .venv first, as mypy above
RUFF_CMD="$(_se_resolve_python_tool ruff)"
case "$RUFF_CMD" in ''|.venv/bin/ruff) ;; *) RUFF_CMD=ruff ;; esac # on PATH: keep the recorded command stable
if [ -z "$RUFF_CMD" ] && { [ -f "ruff.toml" ] || [ -f ".ruff.toml" ] || grep -q '\[tool.ruff' pyproject.toml 2>/dev/null; }; then
  _se_tool_missing "lint (ruff)" ruff
fi
if [ -n "$RUFF_CMD" ] && { [ -f "pyproject.toml" ] || [ -f "ruff.toml" ] || [ -f ".ruff.toml" ]; }; then
  [ "$SRC_UNUSABLE" = 0 ] || _se_defer_check 'lint (ruff)' 'a changed Python file cannot be passed to ruff'
  if [ -n "$SRC_TARGETS" ]; then
    _se_plan_check lint.ruff shell "lint (ruff)" ruff "$PWD" "$RUFF_CMD check --${SRC_TARGETS}"
  elif [ "$SRC_UNUSABLE" = 0 ]; then
    _se_defer_check 'lint (ruff)' 'no changed Python files in the verification scope'
  fi
fi

# golangci-lint
if [ -n "$GO_TARGET" ] && command -v golangci-lint >/dev/null 2>&1; then
  _se_plan_check lint.golangci-lint shell "lint (golangci-lint)" golangci-lint "$PWD" "golangci-lint run $GO_TARGET"
fi

# _se_pytest_applies — classify Python test presence for the selected package:
# status 0 when explicit pytest config or a conftest.py makes it a pytest suite;
# 3 when only test_*.py / *_test.py files exist (runner unspecified);
# 1 when nothing does (a packaging-only pyproject.toml is not a suite);
# 2 when Git cannot list the test files.
_se_pytest_applies() {
  local listed
  { [ -f pytest.ini ] || [ -f .pytest.ini ] || [ -f conftest.py ]; } && return 0
  grep -Eqs '^[[:space:]]*\[[[:space:]]*tool\.pytest(\.ini_options)?[[:space:]]*\]' pyproject.toml && return 0
  grep -qs '^[[:space:]]*\[tool:pytest\]' setup.cfg && return 0
  grep -qs '^[[:space:]]*\[pytest\]' tox.ini && return 0
  listed=$(git ls-files -co --exclude-standard -- ':(glob)**/conftest.py' 2>/dev/null) || return 2
  [ -n "$listed" ] && return 0
  listed=$(git ls-files -co --exclude-standard -- ':(glob)**/test_*.py' ':(glob)**/*_test.py' 2>/dev/null) || return 2
  [ -n "$listed" ] && return 3
  return 1
}

# --- Step 4: Tests never run at Stop. Each detected suite is named and left
# to the push gate, so Stop stays inside its lane, never reaches a
# container-backed suite and stays fast. The host stop_checks.fast override is
# retired: Stop names it as never run, and since the push gate reads only
# tracked commands, its coverage has to come from one. The suites and builds
# are deferrals (VERIFICATION_DEFERRED): they keep this Stop from writing or
# reusing a pass receipt but never block it. The retired override is not a
# deferral, since nothing runs it, so it stays unavailable and blocks.
STOP_DEFERRED_TESTS=()
if [ -n "$HAS_TEST" ] && [ "$HAS_TEST" != "echo \"Error: no test specified\" && exit 1" ]; then
  STOP_DEFERRED_TESTS+=('package test script')
fi
_se_pytest_applies
case $? in
  0) STOP_DEFERRED_TESTS+=(pytest) ;;
  3) STOP_DEFERRED_TESTS+=('Python tests (runner unspecified)') ;;
  1) ;;
  *) VERIFICATION_UNAVAILABLE="${VERIFICATION_UNAVAILABLE:+$VERIFICATION_UNAVAILABLE$'\n'}stop-verify: pytest (test files could not be listed) is unavailable." ;;
esac
[ ! -f Cargo.toml ] || STOP_DEFERRED_TESTS+=('cargo test')
[ ! -f go.mod ] || STOP_DEFERRED_TESTS+=('go test')
STOP_FAST_CMD=$(_se_stop_fast_config "$PROJECT_DIR")
case $? in
  0) [ -z "$STOP_FAST_CMD" ] \
       || VERIFICATION_UNAVAILABLE="${VERIFICATION_UNAVAILABLE:+$VERIFICATION_UNAVAILABLE$'\n'}stop-verify: stop_checks.fast (${STOP_FAST_CMD}) is retired and never runs: the push gate runs only tracked commands, so cover it with PROCESS_GATE_TEST_CMD." ;;
  1) STOP_FAST_CMD=""
     VERIFICATION_NOTE="stop-verify: stop_checks.fast in TRELLIS_HOME config.json is unreadable or malformed (want a one-line string under projects.<root>.stop_checks)." ;;
  *) STOP_FAST_CMD=""
     VERIFICATION_NOTE="stop-verify: stop_checks.fast ignored: TRELLIS_HOME config.json must be a regular file you own with mode 0600 or stricter, in a directory with no group or other write bit." ;;
esac
if [ "${#STOP_DEFERRED_CHECKS[@]}" -gt 0 ]; then
  __se_list=$(printf '%s, ' "${STOP_DEFERRED_CHECKS[@]}")
  STOP_DEFERRED_NAMES+=("${STOP_DEFERRED_CHECKS[@]}")
  VERIFICATION_DEFERRED="${VERIFICATION_DEFERRED:+$VERIFICATION_DEFERRED$'\n'}stop-verify: checks that run project build code deferred to the push gate, not run at Stop: ${__se_list%, }."
fi
if [ "${#STOP_DEFERRED_TESTS[@]}" -gt 0 ]; then
  __se_list=$(printf '%s, ' "${STOP_DEFERRED_TESTS[@]}")
  STOP_DEFERRED_NAMES+=("${STOP_DEFERRED_TESTS[@]}")
  VERIFICATION_DEFERRED="${VERIFICATION_DEFERRED:+$VERIFICATION_DEFERRED$'\n'}stop-verify: tests deferred to the push gate, not run at Stop: ${__se_list%, }."
fi

# _se_stop_key <fingerprint> — print the sha256 reuse key for the planned
# checks, or fail when any input cannot be bound; the caller then runs the
# checks and writes no receipt. It over-includes on purpose: anything that
# might change a result changes the key, and then the checks run.
#   - no perl setting (PERL5OPT, PERL5LIB, PERLLIB, PERL5DB, PERL_*) and no
#     BASH_ENV may be exported at all, and every perl here runs with the
#     first four unset: perl does the policing below.
#   - every PATH entry must be absolute with no . or .. segment, and every
#     word of every check and each resolved program plain bytes
#     ([A-Za-z0-9_@%+=:,./-]): what is resolved here is what runs.
#   - each planned program must be a script inside the worktree (covered by
#     the fingerprint and the ignored digest: node_modules/.bin, .venv) run
#     by a listed interpreter, or a listed interpreter itself (node, nodejs,
#     python*, perl*: _se_tool_closure). Any other native program (ruff, a
#     compiled tool) or script outside the worktree, npx included, gets a
#     full run: the key cannot see the code or configuration it reads. Package
#     managers and the Rust and Go toolchains are refused by name too.
#   - the whole exported environment, harness and agent variables included,
#     since any check may read any variable. Only PWD, OLDPWD and _ are left
#     out: each check's cd and exec overwrite them before it runs, from the
#     directories and command already in the key. Read raw, so a name bash
#     would not list is bound too; an exported function refuses reuse. A
#     variable that selects code by path or option (NODE_OPTIONS=--require=,
#     NODE_PATH, PYTHONPATH, LD_PRELOAD, GO*, CARGO_*, GIT_*, ...) refuses
#     reuse too (_se_env_moves_code): its text is not the code it selects.
#   - every git-ignored input, recursively (_se_ignored_digest).
_se_stop_key() {
  local i prog n sum key_input top checks="" progs=() words=() closure kind envsum ignored stats
  [ -z "$ESLINT_PROBE_NOTE" ] || return 1
  # perl polices the rest, so nothing may reach into perl itself: any perl
  # setting, or BASH_ENV, refuses before the first perl runs.
  for n in $(compgen -e); do
    case "$n" in (PERL5OPT|PERL5LIB|PERLLIB|PERL5DB|PERL_*|BASH_ENV) return 1 ;; esac
  done
  top=$(git -C "$PROJECT_DIR" rev-parse --show-toplevel 2>/dev/null) \
    && top=$(unset CDPATH; cd -P "$top" 2>/dev/null && pwd -P) || return 1
  # An empty or relative PATH entry is the working directory to execvp and
  # env: the programs resolved here would not be the ones that run.
  case ":$PATH:" in (*::*) return 1 ;; esac
  IFS=: read -r -a words <<< "$PATH"
  for n in "${words[@]}"; do
    case "$n" in (/*) ;; (*) return 1 ;; esac
    case "$n/" in (*/./*|*/../*) return 1 ;; esac
  done
  for (( i = 0; i < CHECKS_RUN; i++ )); do
    checks="${checks}check ${__se_ck_id[$i]} ${__se_ck_form[$i]} ${__se_ck_dir[$i]} ${__se_ck_cmd[$i]}"$'\n'
    # A check must be plain words of plain bytes: no operator, expansion,
    # quote, escape or glob that eval would read differently from this split.
    read -r -a words <<< "${__se_ck_cmd[$i]}"
    for n in "${words[@]}"; do
      case "$n" in (*[!A-Za-z0-9_@%+=:,./-]*) return 1 ;; esac
    done
    # Launchers that fetch or pick code at run time are never reused, as
    # any word of the command: package managers run scripts and whichever
    # copy they find. Nor are the Rust and Go toolchains, whose configuration
    # and caches the key cannot see.
    for n in "${words[@]}"; do
      case "${n##*/}" in
        (npm|pnpm|npx|pnpx|bunx|dlx|yarn|yarnpkg|corepack|bun|deno|cargo|go|rustc|rustup|gofmt|golangci-lint) return 1 ;;
      esac
    done
    prog=${words[0]}
    case "$prog" in
      /*) ;;
      */*) prog="${__se_ck_dir[$i]}/$prog" ;;
      *) prog=$(command -v "$prog" 2>/dev/null) || return 1 ;;
    esac
    case "$prog" in (/*) ;; (*) return 1 ;; esac
    case "$prog" in (*[!A-Za-z0-9_@%+=:,./-]*) return 1 ;; esac
    progs[${#progs[@]}]=$prog
  done
  closure=$(_se_tool_closure "$top" "${progs[@]}") || return 1
  while IFS=$'\t' read -r kind _; do
    case "$kind" in tree|native) ;; *) return 1 ;; esac
  done <<< "$closure"
  ! _se_env_moves_code "$top" || return 1
  # The raw environment the checks inherit, names bash would not list
  # (a.b=1) included. An exported function (BASH_FUNC_*) refuses reuse: its
  # body would run in place of the program it names.
  envsum=$(/usr/bin/env -u PERL5OPT -u PERL5LIB -u PERLLIB -u PERL5DB perl -MDigest::SHA -e '
      my $d = Digest::SHA->new(256);
      for my $n (sort keys %ENV) {
        exit 3 if $n =~ /^BASH_FUNC_/;
        $d->add("$n=$ENV{$n}\0") unless $n eq "PWD" || $n eq "OLDPWD" || $n eq "_";
      }
      print $d->hexdigest') || return 1
  ignored=$(_se_ignored_digest "$PROJECT_DIR") || return 1
  stats=$(_se_stat_lines "s:$__se_wrapper" "s:${BASH_SOURCE[0]}" "s:$__se_lib" "s:${__se_lib%/*}/deps-heavy.sh" \
    "s:$__se_vr_lib" "s:$__se_av_lib" \
    "s:$PROJECT_DIR/.trellis.json" "s:${HOME:-/nonexistent}/.pyenv/version" \
    "s:${RUSTUP_HOME:-${HOME:-/nonexistent}/.rustup}/settings.toml") || return 1
  # Retain every trailing newline that the legacy printf hashed. Command
  # substitution strips newlines, so remove a non-newline sentinel instead.
  key_input=$(printf '%s\n' 'trellis-stop-key v4' "fp $1" "cwd $(pwd -P) $PWD" "$checks" "$closure" \
    "eslint $ESLINT_VERSION" "env ${envsum%% *}" "ignored $ignored" "$stats" && printf '\001') || return 1
  key_input=${key_input%?}
  sum=$(_se_stop_sha256_text "$key_input") || return 1
  [ "${#sum}" -eq 64 ] || return 1
  printf '%s' "$sum"
}

# _se_check_job <lead> <outdir> — run, in order, every planned check whose
# group <lead> leads, writing <n>.out and <n>.rc for each. Stops at the first
# failure: the collector blocks on it before reaching a later member.
_se_check_job() {
  local k argv=()
  for (( k = $1; k < CHECKS_RUN; k++ )); do
    [ "${__se_ck_lead[$k]}" -eq "$1" ] || continue
    if ! cd "${__se_ck_dir[$k]}" 2>/dev/null; then
      printf 'could not enter %s' "${__se_ck_dir[$k]}" > "$2/$k.out"
      printf '1\n' > "$2/$k.rc"
      return 0
    fi
    if [ "${__se_ck_form[$k]}" = argv ]; then
      eval "argv=(${__se_ck_cmd[$k]})"
      _vr_run "${__se_ck_id[$k]}" argv "${argv[@]}"
    else
      _vr_run "${__se_ck_id[$k]}" shell "${__se_ck_cmd[$k]}"
    fi
    printf '%s' "$_VR_OUTPUT" > "$2/$k.out"
    printf '%s\n' "$_VR_STATUS" > "$2/$k.rc"
    [ "$_VR_STATUS" -eq 0 ] || return 0
  done
}

# _se_run_checks — run the plan and block on the first planned check that
# failed (or never recorded an exit status). Jobs still running at that point
# are signalled with their descendants and reaped, so no check outlives the
# hook. Returns only when every check passed.
__se_ck_lead=(); __se_ck_pid=(); __se_ck_reaped=()
_se_check_abort() {
  local i live=""
  for (( i = 0; i < CHECKS_RUN; i++ )); do
    [ -n "${__se_ck_pid[$i]:-}" ] && [ -z "${__se_ck_reaped[$i]:-}" ] && live="$live ${__se_ck_pid[$i]}"
  done
  if [ -n "$live" ]; then
    # shellcheck disable=SC2086  # one pid per word
    _se_kill_tree $live
    # shellcheck disable=SC2086
    wait $live 2>/dev/null
    # wait reaps only the job shells; their signalled checks may still be
    # shutting down (npm forwards TERM and waits for its child).
    _se_kill_wait 5
  fi
  rm -rf "$__se_ck_out"
}
_se_run_checks() {
  local i j rc out
  __se_ck_out=$(mktemp -d "$__se_tmp_root/trellis-stop.XXXXXX") \
    || emit_block "checks" "could not create a private directory for check output under $__se_tmp_root"
  for (( i = 0; i < CHECKS_RUN; i++ )); do
    __se_ck_lead[i]=$i
    for (( j = 0; j < i; j++ )); do
      if [ "${__se_ck_group[$j]}" = "${__se_ck_group[$i]}" ]; then
        __se_ck_lead[i]=$j
        break
      fi
    done
  done
  trap '_se_check_abort; exit 143' TERM INT HUP
  for (( i = 0; i < CHECKS_RUN; i++ )); do
    [ "${__se_ck_lead[$i]}" -eq "$i" ] || continue
    _se_check_job "$i" "$__se_ck_out" < /dev/null &
    __se_ck_pid[i]=$!
  done
  for (( i = 0; i < CHECKS_RUN; i++ )); do
    j=${__se_ck_lead[$i]}
    if [ -z "${__se_ck_reaped[$j]:-}" ]; then
      wait "${__se_ck_pid[$j]}"
      __se_ck_reaped[j]=1
    fi
    rc=$(cat "$__se_ck_out/$i.rc" 2>/dev/null) || rc=""
    [ "$rc" = 0 ] && continue
    out=$(cat "$__se_ck_out/$i.out" 2>/dev/null)
    [ -n "$rc" ] || out="check did not finish: no exit status was recorded"
    _se_check_abort
    trap - TERM INT HUP
    # Typecheck and lint report their first errors first.
    out=$(printf '%s' "$out" | head -30)
    _sv_check_husky_reset "${__se_ck_label[$i]}: $out"
    emit_block "${__se_ck_label[$i]}" "$out"
  done
  trap - TERM INT HUP
  rm -rf "$__se_ck_out"
  _sv_check_husky_reset
}

if [ "$CHECKS_RUN" -gt 0 ]; then
  STOP_RECEIPT="" STOP_KEY="" STOP_FP="" __se_lv_ok=0 __se_lv_fp="" __se_lv_key="" __se_tree_moved=0 __se_reuse_advised_fp="" __se_reuse_advised_key=""
  if [ -z "$VERIFICATION_UNAVAILABLE" ] && [ -z "$VERIFICATION_DEFERRED" ] && [ -z "$STOP_FAST_CMD" ] \
     && STOP_RECEIPT=$(_se_stop_receipt_file "$PROJECT_DIR" "$__se_harness") \
     && { [ -n "$__se_now" ] && STOP_FP="$__se_now" \
          || STOP_FP=$(_se_tree_fingerprint "$PROJECT_DIR" "${__se_sdir:+$__se_sdir/fp-cache}"); } \
     && STOP_KEY=$(_se_stop_key "$STOP_FP"); then
    if _se_stop_receipt_match "$STOP_RECEIPT" "$STOP_KEY"; then
      if ! _se_advised_match "$PROJECT_DIR" reuse "$__se_harness" "$__se_session_key" "$STOP_FP" "$STOP_KEY"; then
        VERIFICATION_NOTE="${VERIFICATION_NOTE:+$VERIFICATION_NOTE$'\n'}stop-verify: checks reused, not re-run: pass receipt ${STOP_KEY:0:12} matches this tree, commands, tools and policy (${STOP_RECEIPT})."
        __se_reuse_advised_fp="$STOP_FP" __se_reuse_advised_key="$STOP_KEY"
      fi
      __se_lv_ok=1 __se_lv_fp="$STOP_FP" __se_lv_key="$STOP_KEY"
    else
      _se_advised_clear "$PROJECT_DIR" reuse "$__se_harness" "$__se_session_key"
      __se_pre_fp=$(_se_tree_fingerprint "$PROJECT_DIR" "${__se_sdir:+$__se_sdir/fp-cache}") || __se_pre_fp=""
      _se_run_checks
      # A receipt certifies exactly what the checks consumed: every input in
      # the key, ignored files and tools included, must read the same after
      # the run as before it. Anything that moved, whether a check wrote it
      # or another process did, means no receipt (the next Stop runs again).
      STOP_FP2=$(_se_tree_fingerprint "$PROJECT_DIR" "${__se_sdir:+$__se_sdir/fp-cache}") || STOP_FP2=""
      [ -n "$__se_pre_fp" ] && [ "$STOP_FP2" = "$__se_pre_fp" ] || __se_tree_moved=1
      if [ "$__se_tree_moved" = 0 ] && [ "$(_se_stop_key "$STOP_FP2")" = "$STOP_KEY" ]; then
        __se_receipt_target="$STOP_RECEIPT"
        [ -z "$__se_defer_dir" ] || __se_receipt_target="$__se_defer_dir/receipt"
        _se_stop_receipt_write "$__se_receipt_target" "$STOP_KEY" "$(
          printf 'harness %s\nwritten %s\n' "$__se_harness" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
          for (( __se_i = 0; __se_i < CHECKS_RUN; __se_i++ )); do
            printf 'check %s %s\n' "${__se_ck_id[$__se_i]}" "${__se_ck_cmd[$__se_i]}"
          done)"
        __se_lv_ok=1 __se_lv_fp="$STOP_FP2" __se_lv_key="$STOP_KEY"
      fi
    fi
  else
    # Measured on stop_checks.fast runs too: whether the Git tree
    # held still decides whether these checks certified it at all. Taken
    # right before the run, not at the start of the Stop.
    __se_pre_fp="" __se_git=0
    if [ -z "$VERIFICATION_UNAVAILABLE" ] && command -v git >/dev/null 2>&1; then
      __se_git=1
      __se_pre_fp=$(_se_tree_fingerprint "$PROJECT_DIR" "${__se_sdir:+$__se_sdir/fp-cache}" 2>/dev/null) || __se_pre_fp=""
    fi
    _se_run_checks
    if [ "$__se_git" = 1 ]; then
      STOP_FP2=$(_se_tree_fingerprint "$PROJECT_DIR" "${__se_sdir:+$__se_sdir/fp-cache}" 2>/dev/null) || STOP_FP2=""
      [ -n "$__se_pre_fp" ] && [ "$STOP_FP2" = "$__se_pre_fp" ] || __se_tree_moved=1
    fi
    if [ "$__se_tree_moved" = 0 ] && [ -n "$__se_pre_fp" ] && [ -z "$STOP_FAST_CMD" ] && [ -z "$VERIFICATION_DEFERRED" ]; then
      __se_lv_key=$(_se_stop_key "$STOP_FP2" 2>/dev/null) || __se_lv_key=""
      STOP_KEY="$__se_lv_key"
      __se_lv_ok=1 __se_lv_fp="$STOP_FP2"
    fi
  fi
  # Every planned check ran and passed on this Stop: the receipt, on every
  # harness. last-verified.json keeps it for later Stops on the same tree when
  # the tree held still through a full run (a stop_checks.fast run is not one).
  # A Git tree that moved while the checks ran (a check rewrote a file, or
  # another process edited) was not what they passed on: no receipt, so the
  # next Stop runs them again on the tree as it is.
  if [ "$__se_tree_moved" = 1 ]; then
    # Only where a receipt is owed, as in _se_receipt_gate.
    if [ "${PROCESS_GATE_NO_RECEIPTS:-0}" != 1 ]; then
      # A check that broke the changed-file view says so, as on the paths below.
      _se_changed_files >/dev/null || emit_block "git changed files" "could not inspect staged, unstaged and untracked changes"
      emit_block "receipts" "the working tree changed while the checks ran (or could not be fingerprinted around them), so they did not verify it as it is now. The next Stop runs them again on the tree as it is."
    fi
  elif [ -z "$VERIFICATION_UNAVAILABLE" ] && [ -z "$VERIFICATION_DEFERRED" ] && [ -z "$TOOL_MISSING_NOTE" ]; then
    __se_verified_by_hook=1
    if [ "$__se_lv_ok" = 1 ] && [ -z "$STOP_FAST_CMD" ]; then
      __se_exempt_head=""
      [ -n "${WORKTREE_STATUS:-}" ] || __se_exempt_head="${__se_lv_fp%% *}"
      if ! _se_reconcile_lv_head_obligation "$PROJECT_DIR" "$__se_defer_dir" "$__se_exempt_head"; then
        _sv_block "receipts: could not reconcile the prior per-head push-gate obligation before updating last-verified.json; refusing to pass Stop."
      fi
      if SE_EXEMPT_CLEAN_HEAD="$__se_exempt_head" _se_last_verified_write "$PROJECT_DIR" "$__se_lv_fp" "$__se_harness" "$CHECKS_RUN" "$__se_defer_dir" "$__se_lv_key" "${__se_ck_cmd[@]}"; then
        [ -n "${WORKTREE_STATUS:-}" ] || _se_deferred_head_clear "$PROJECT_DIR" "${__se_lv_fp%% *}" "$__se_defer_dir"
      fi
    fi
  fi
fi

# --- Step 5: Receipts gate — structural done-detection. -----------------------
# Reached on a dirty tree (the clean-tree skip already exited, except for a
# commit since the last recorded Stop, which Guard 2 sends straight to the gate) with no open todos
# (TodoWrite check already blocked) and all configured checks passed.
# Runs even when CHECKS_RUN==0: a code change with no toolchain STILL needs a
# receipt. Placed BEFORE the CHECKS_RUN==0 advisory so it gates that path too.
_se_receipt_gate

# --- Pass / no-check advisory ---
rm -f "$STATE_FILE"
if [ "$CHECKS_RUN" -eq 0 ] && [ -z "$VERIFICATION_UNAVAILABLE" ] && [ -z "$VERIFICATION_DEFERRED" ]; then
  _se_verification_advisory "stop-verify: no typecheck/lint/test configured for this repo. Task completion is unverified — state this to the user."
  exit 0
fi
_se_verification_advisory ''
if [ -n "${__se_reuse_advised_fp:-}" ] && [ -n "${__se_reuse_advised_key:-}" ]; then
  _se_advised_write "$PROJECT_DIR" reuse "$__se_harness" "$__se_session_key" "$__se_reuse_advised_fp" "$__se_reuse_advised_key"
fi
exit 0
