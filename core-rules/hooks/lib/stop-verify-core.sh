#!/usr/bin/env bash
# Canonical Stop verification policy. Source from a Stop adapter, not directly.
# The adapter supplies INPUT, _sv_protocol/_sv_arming_target, __se_harness,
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
        [ -z "${TRELLIS_NATIVE_STOP_ARMING:-}" ] || return 1
        root="$actual"
      else
        # With no checkout or an unrelated enclosure, the registered
        # inventory can still identify the cwd as a lane missing its marker.
        _sv_physical "$cwd" physical_cwd || return 1
        ! _sv_inventory_holds "$root" "$physical_cwd" || return 1
      fi
    fi
  fi
  # Shell arming and fingerprint helpers still capture line-oriented paths.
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
  if PROJECT_DIR=$(_sv_project_dir "$INPUT"); then
    _se_turn_discard_reentrant "$PROJECT_DIR" "$__se_harness" "$INPUT" || true
  fi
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
# Inspect once: unknown native wiring is an error, not legacy unarmed.
__se_arming=$(_se_turn_baseline_arming "$PROJECT_DIR" "$_sv_arming_target") || __se_arming=unknown
case "$__se_arming" in unarmed|legacy|native|unknown) ;; *) __se_arming=unknown ;; esac
# The native proof-bound bridge supplies its independent arming result. This
# comparison can only turn a disagreement into unknown; an inherited value
# can never make an unsafe or unknown shell inspection look armed or unarmed.
if [ -n "${TRELLIS_NATIVE_STOP_ARMING:-}" ] && [ "$TRELLIS_NATIVE_STOP_ARMING" != "$__se_arming" ]; then
  __se_arming=unknown
fi
# This per-call hint is not part of the environment of project checks or any
# nested hook/session they launch.
unset TRELLIS_NATIVE_STOP_ARMING
# The bridge may give this wrapper an owned scratch root; project checks must
# still inherit the adapter's unset TMPDIR and never see the bridge-only path.
__se_tmp_root="${TRELLIS_NATIVE_STOP_TMP_ROOT:-${TMPDIR:-/tmp}}"
unset TRELLIS_NATIVE_STOP_TMP_ROOT
# T30's non-routed native bridge alone supplies a random per-call token and
# an owned scratch root. In this mode success state is staged, never published
# by this wrapper; the aggregate coordinator decides whether to commit it.
# An inherited hint can only suppress publication, not authorize a pass.
__se_defer_token="${TRELLIS_NATIVE_STOP_DEFER:-}"
__se_force_reverify="${TRELLIS_NATIVE_STOP_FORCE_REVERIFY:-0}"
# This Pi-only hint can only invalidate a baseline, never authorize a skip.
# It covers a prompt whose publication failed before an older carry could be
# invalidated. Do not leak bridge-only state into project checks.
__se_pi_baseline_untrusted=0
if [ "$_sv_protocol" = codex ]; then
  __se_pi_baseline_untrusted="${TRELLIS_PI_BASELINE_UNTRUSTED:-0}"
  unset TRELLIS_PI_BASELINE_UNTRUSTED
fi
unset TRELLIS_NATIVE_STOP_DEFER TRELLIS_NATIVE_STOP_FORCE_REVERIFY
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
  antigravity) STATE_DIR="${PROJECT_DIR}/.agents" ;;
  *) STATE_DIR="${PROJECT_DIR}/.codex" ;;
esac
STATE_FILE="${STATE_DIR}/.fail-counter"

# --- Turn-entry baseline (C01). Consumed here, before anything else runs, and
# replaced on exit by a carry of the end state (see below).
# TURN_STATE: same | changed | unknown. Only "same" waives the receipt (inside
# _se_receipt_gate). In an armed project (turn-baseline.sh registered) unknown
# counts as changed on every path, including a clean tree after a commit.
# TURN_RANGE_FILES carries the paths a committing turn changed, or a non-doc
# sentinel when that range is unknown.
# Baselines are named <harness>.<KEY>, as turn-baseline.sh writes them.
TURN_STATE=unknown
TURN_RANGE_FILES=""
__se_blocked=0
# The old 1.5.0 native companion forwards this closed-envelope field to the
# proven wrapper. The prefix can only force re-verification; it never grants a
# pass or weakens the normal nonce/arming checks.
if [ "$__se_harness" = pi ] && printf '%s' "$INPUT" | jq -e '
  if (.turn_id | type) == "string" then (.turn_id | startswith("trellis-baseline-untrusted:")) else false end
' >/dev/null 2>&1; then
  __se_pi_baseline_untrusted=1
fi
__se_sdir=""
__se_now=""
__se_skip_fp=""
__se_key=""
__se_carry=0
__se_consumed=0
__se_baseline=""
__se_nonces=""
__se_generation=none
__se_degraded=0
# Reuse only index visibility candidates within this Stop. A private cache is
# optional; an unavailable temp directory falls back to uncached scans.
__se_flag_cache=$(umask 077; mktemp -d "$__se_tmp_root/trellis-stop-flags.XXXXXX") || __se_flag_cache=""
__se_cache_epoch=$(date +%s 2>/dev/null) || __se_cache_epoch=""
case "$(/usr/bin/uname -s 2>/dev/null)" in Darwin) __se_stat_style=bsd ;; Linux) __se_stat_style=gnu ;; *) __se_stat_style=auto ;; esac
# shellcheck disable=SC2329 # invoked by the EXIT trap
_se_stop_exit() {
  local rc="$1"
  if [ "$rc" -eq 0 ] && [ "$__se_blocked" = 0 ] && [ "$__se_carry" = 1 ]; then
    if [ -n "$__se_defer_dir" ]; then
      _se_turn_carry_write "$__se_defer_dir" "$__se_harness.$__se_key" "$PROJECT_DIR" stage "$__se_skip_fp"
    else
      _se_turn_carry_write "$__se_sdir" "$__se_harness.$__se_key" "$PROJECT_DIR" "" "$__se_skip_fp"
    fi
  fi
  [ -z "$__se_defer_dir" ] || rm -f "$__se_defer_dir/fp-cache" 2>/dev/null
  [ -z "$__se_flag_cache" ] || rm -rf "${__se_flag_cache:?}" 2>/dev/null
}
trap '_se_stop_exit "$?"' EXIT
if [ "$__se_arming" != unknown ] && command -v git >/dev/null 2>&1; then
  if [ "$__se_harness" = pi ]; then
    # Validate before command substitution strips trailing newlines or NULs.
    # An ambiguous identity must never consume another session's baseline.
    if ! __se_sid=$(printf '%s' "$INPUT" | jq -ser '
      if length != 1 then empty
      else .[0] | if type != "object" then empty
        elif (.session_id | type) != "string" then empty
        elif (.session_id | length) == 0 then empty
        elif (.session_id | explode | any(. == 0 or . == 10 or . == 13)) then empty
        else .session_id end
      end' 2>/dev/null); then
      __se_sid=""
      __se_pi_baseline_untrusted=1
    fi
  else
    __se_sid=$(printf '%s' "$INPUT" | jq -r --arg protocol "$_sv_protocol" '
      .session_id // (if $protocol == "codex" then .conversationId else null end) // empty
    ' 2>/dev/null) || __se_sid=""
  fi
  __se_key=""
  [ -z "$__se_sid" ] || __se_key=$(_se_state_key "" "$__se_sid") || __se_key=""
  __se_consumed=0
  if [ -n "$__se_key" ] && __se_sdir=$(_se_turn_state_dir "$PROJECT_DIR"); then
    __se_mismatch="$__se_sdir/mismatch.$__se_harness.$__se_key"
    if [ "$_sv_protocol" = codex ] && { [ -e "$__se_mismatch" ] || [ -L "$__se_mismatch" ]; }; then
      _sv_block 'project directory: a prompt used a different Codex worktree; correct the project environment and retry'
    fi
    if [ "$__se_arming" != unarmed ] || [ -f "$__se_sdir/$__se_harness.$__se_key" ]; then
      if ! _se_turn_consume "$__se_sdir" "$__se_harness.$__se_key"; then
        __se_degraded=1; __se_generation=degraded
        printf 'stop-verify: nonce state degraded; re-verification required; armed unknown turn requires a receipt; lock %s/.nonces.lock\n' "$__se_sdir" >&2
      fi
    elif [ -d "$__se_sdir" ] && ! _se_turn_observe_unarmed "$__se_sdir" "$__se_harness.$__se_key"; then
      __se_degraded=1; __se_generation=degraded
      printf 'stop-verify: nonce state degraded; re-verification required; armed unknown turn requires a receipt; lock %s/.nonces.lock\n' "$__se_sdir" >&2
    fi
    if [ "$__se_consumed" = 1 ] && [ "$__se_degraded" = 0 ]; then
      if __se_now=$(_se_tree_fingerprint "$PROJECT_DIR" "$__se_sdir/fp-cache"); then
        TURN_STATE=$(_se_turn_baseline_state "$__se_baseline" "$__se_now" "$__se_nonces")
      fi
      if [ "$TURN_STATE" = "changed" ]; then
        if ! TURN_RANGE_FILES=$(_se_turn_range_files "$PROJECT_DIR" "${__se_now%% *}" "$__se_baseline"); then
          # Unreadable committed range: count it as a code change, never as docs.
          TURN_RANGE_FILES=".trellis-turn-range-unreadable"
        fi
      fi
    fi
    # Carry: when this evaluation passes (exit 0 with no block, advisory
    # included), the end state becomes the next turn's baseline, so a turn
    # that starts with no prompt compares against it. Never after a block: the
    # next Stop then finds no baseline and reads unknown, so a re-Stop with no
    # change still owes the receipt. Only where the mechanism is live, so an
    # unattached project gets no state written.
    if [ "$__se_degraded" = 0 ] && { [ "$__se_consumed" = "1" ] || [ "$__se_arming" != unarmed ]; }; then
      __se_carry=1
    fi
  fi
  if [ "$__se_harness" = pi ] && [ "$__se_pi_baseline_untrusted" = 1 ]; then
    # Consume any old nonce as usual, but it cannot stand in for the current
    # prompt. In particular a failed prompt must not revive a previous carry.
    # Pi-only attachments can be unarmed for Codex. Unknown still requires
    # checks and a receipt there, including after a clean commit.
    TURN_STATE=changed
    TURN_RANGE_FILES=".trellis-turn-range-unknown"
    __se_carry=0
  fi
  if [ "$TURN_STATE" = "unknown" ] && [ "$__se_arming" != unarmed ]; then
    # Missing, unreadable or uncomputable baseline: whatever the turn did,
    # including commits that left the tree clean, is unknown, never docs.
    TURN_STATE=changed
    TURN_RANGE_FILES=".trellis-turn-range-unknown"
  fi
fi

# Preserve the exact nonce list the wrapper consumed, including the empty
# armed/missing-baseline case. These files stay inside the private workspace.
if [ -n "$__se_defer_dir" ]; then
  if ! ( umask 077 && printf '%s\n%s\n%s\n%s\n%s\n' "$__se_defer_token" "$__se_harness" "$__se_key" "$__se_consumed" "$__se_generation" > "$__se_defer_dir/binding" \
         && printf '%s' "$__se_nonces" > "$__se_defer_dir/consumed" ); then
    __se_blocked=1
    _sv_infrastructure_block "cannot record deferred Stop binding"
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
    | awk 'NF && $0 != ".claude/.fail-counter" && $0 != ".codex/.fail-counter" && $0 != ".agents/.fail-counter"' | sort -u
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
  local fileset fileset_hash prevhash prevcount count
  if fileset=$(_se_changed_files); then
    fileset_hash=$(printf '%s' "$fileset" | cksum | awk '{print $1}')
  else
    # The original failure still blocks; this stable sentinel prevents the
    # counter's own bookkeeping from reinterpreting unreadable as an empty set.
    fileset_hash="git-unreadable"
  fi
  prevhash=""
  prevcount=0
  if [ -f "$STATE_FILE" ]; then
    read -r prevhash prevcount < "$STATE_FILE"
  fi
  prevcount=${prevcount:-0}
  if [ "$prevhash" = "$fileset_hash" ]; then
    count=$((prevcount + 1))
  else
    count=1
  fi
  mkdir -p "$STATE_DIR" 2>/dev/null || true
  printf '%s %s\n' "$fileset_hash" "$count" > "$STATE_FILE" 2>/dev/null || true

  # A blocked Stop never carries its end state forward (C01).
  __se_blocked=1

  local reason="${step}: ${output}"
  if [ -n "${VERIFICATION_UNAVAILABLE:-}" ]; then
    reason="${reason}
${VERIFICATION_UNAVAILABLE}"
  fi
  if [ -n "${VERIFICATION_DEFERRED:-}" ]; then
    reason="${reason}
${VERIFICATION_DEFERRED}"
  fi
  if [ "$count" -ge 2 ]; then
    reason="${reason}
STOP: re-read top-down, state the wrong assumption before retrying (same files failed ${count} times)."
  fi
  _sv_block "$reason"
}

# Never reuse a receipt or publish carry when native wiring could not be
# established, even when a prior baseline happened to match.
if [ "$__se_arming" = unknown ]; then
  emit_block "turn-baseline" "native registration could not be verified"
fi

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
  [ -n "$message" ] || return 0
  _sv_advisory "$message"
}

_se_defer_check() {
  STOP_DEFERRED_NAMES+=("$1")
  VERIFICATION_DEFERRED="${VERIFICATION_DEFERRED:+$VERIFICATION_DEFERRED$'\n'}stop-verify: $1 deferred to the gate ($2)."
}

# _se_deferral_substantive — succeed when the deferral names something the
# push gate must run: a check ran and passed here, or a deferral other than
# the committed-paths placeholder. With nothing else, an uninspected turn
# range is the no-checks case: those commits may have removed a check.
_se_deferral_substantive() {
  local name
  case "${CHECKS_RUN-unplanned}" in ''|unplanned|*[!0-9]*) ;; *) [ "$CHECKS_RUN" -eq 0 ] || return 0 ;; esac
  for name in ${STOP_DEFERRED_NAMES[@]+"${STOP_DEFERRED_NAMES[@]}"}; do
    [ "$name" = 'checks for committed paths' ] || return 0
  done
  return 1
}

# _se_checks_config_touched — succeed when this turn changed a file that
# configures stop-verify's checks: a tracked one in the working tree (a new
# manifest cannot have removed a check), or any one committed this turn.
_se_checks_config_touched() {
  local re='(^|/)(package\.json|uv\.lock|go\.mod|pyproject\.toml|Cargo\.toml|\.?mypy\.ini|tsconfig[^/]*\.json|oxlint\.config\.[^/]+|\.oxlintrc\.json|biome\.jsonc?|\.eslintrc[^/]*|eslint\.config\.[^/]+|\.?ruff\.toml|pytest\.ini|setup\.cfg|\.trellis\.json)$' p
  printf '%s\n' "$TURN_RANGE_FILES" | grep -qE "$re" && return 0
  while IFS= read -r p; do
    [ -n "$p" ] && printf '%s\n' "$p" | grep -qE "$re" || continue
    git -C "$PROJECT_DIR" cat-file -e "HEAD:$p" 2>/dev/null && return 0
  done <<< "${CHANGED_FILES:-}"
  return 1
}

# _se_turn_range_uninspected — succeed when this turn's committed paths are a
# sentinel (no trusted baseline, or an unreadable range), not a real list.
_se_turn_range_uninspected() {
  case "$TURN_RANGE_FILES" in
    *.trellis-turn-range-unknown*|*.trellis-turn-range-unreadable*) return 0 ;;
  esac
  return 1
}

# _se_receipt_gate — Step 5, the receipts gate (structural done-detection).
# Called at Step 5 on a dirty tree, and from Guard 2 for a turn that committed
# and left the tree clean (C01). Returns only when no receipt is owed; every
# other path exits (pass, advisory or emit_block).
# P37, every harness: the receipt is what this hook recorded, never chat text.
# Checks it ran and passed on this Stop, or <git-dir>/trellis-local/
# last-verified.json matching this tree, satisfy it. dod-receipt and
# follow-ups markers are inert. A code change with no checks configured passes
# with an unverified receipt; checks that could not run still block. A change
# whose only gap is a by-design deferral (every check that ran passed) passes
# with an unverified receipt naming what was deferred to the push gate.
_se_receipt_gate() {
  # C01: a turn that matched its entry baseline mutated nothing → no receipt.
  # "unknown" (no, unreadable or uncomputable baseline) keeps the demand.
  [ "$TURN_STATE" = "same" ] && return 0
  if [ "${PROCESS_GATE_NO_RECEIPTS:-0}" != "1" ]; then
    if [ "${__se_verified_by_hook:-0}" = "1" ]; then
      # Passing checks are the receipt only while the changed files can still
      # be inspected: a check that broke that view (say, erased the flagged
      # cache) fails closed, as on the path below.
      _se_changed_files >/dev/null || emit_block "git changed files" "could not inspect staged, unstaged and untracked changes"
      rm -f "$STATE_FILE"
      _se_verification_advisory ''
      exit 0
    fi
    local __se_lv_check_fp="${__se_now:-}"
    if [ -z "$__se_lv_check_fp" ] && command -v git >/dev/null 2>&1; then
      __se_lv_check_fp=$(_se_tree_fingerprint "$PROJECT_DIR" "${__se_sdir:+$__se_sdir/fp-cache}" 2>/dev/null) || __se_lv_check_fp=""
    fi
    if [ -n "$__se_lv_check_fp" ] && [ -z "${TOOL_MISSING_NOTE:-}" ] && [ -z "${VERIFICATION_UNAVAILABLE:-}" ] \
       && [ -z "${VERIFICATION_DEFERRED:-}" ] \
       && _se_last_verified_match "$PROJECT_DIR" "$__se_lv_check_fp" "${STOP_KEY:-}"; then
      # Carry only the tree the record matched: an edit after the match leaves
      # no carry at exit, as on the verified path.
      __se_skip_fp="${__se_skip_fp:-$__se_lv_check_fp}"
      rm -f "$STATE_FILE"
      _se_verification_advisory ''
      exit 0
    fi
    # Doc-only skip: every changed file has a doc extension (.md/.mdx/.rst/.txt).
    # Reuse code-review-subagent's final-path-segment anchor + NONDOC_COUNT==0
    # logic, but over the diff-UNION-untracked set (a turn that only Writes new
    # code files has an empty `git diff HEAD` — those must NOT read as doc-only).
    if ! CHANGED_FILES=$(_se_changed_files); then
      emit_block "git changed files" "could not inspect staged, unstaged and untracked changes"
    fi
    # The set includes paths this turn committed (TURN_RANGE_FILES, C01).
    NONDOC_COUNT=0
    while IFS= read -r __se_path; do
      [ -n "$__se_path" ] || continue
      _se_doc_path "$__se_path" || NONDOC_COUNT=$((NONDOC_COUNT + 1))
    done <<< "$CHANGED_FILES
$TURN_RANGE_FILES"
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
        local __se_deferred_recorded="no receipt recorded" __se_def_fp="$__se_lv_check_fp" __se_def_clean=false
        # Bind the record to the tree the checks ran on, as the verified path.
        case "${CHECKS_RUN-unplanned}" in
          ''|unplanned|*[!0-9]*) ;;
          *) [ "$CHECKS_RUN" -eq 0 ] || [ -z "${STOP_FP2:-}" ] || __se_def_fp="$STOP_FP2" ;;
        esac
        [ -n "${CHANGED_FILES:-}" ] || __se_def_clean=true
        if [ "$__se_degraded" = 0 ] && [ -n "$__se_def_fp" ]; then
          _se_last_verified_write_deferred "$PROJECT_DIR" "$__se_def_fp" "$__se_harness" "$__se_defer_dir" "$__se_def_clean" \
            "${STOP_DEFERRED_NAMES[@]}"
          __se_skip_fp="${__se_skip_fp:-$__se_def_fp}"
          __se_deferred_recorded="receipt recorded as unverified (deferred to the push gate)"
        fi
        rm -f "$STATE_FILE"
        _se_verification_advisory "stop-verify: every check that ran at Stop passed; the checks named above are deferred to the push gate, which must run them before this work is pushed; $__se_deferred_recorded. Task completion is unverified until the push gate passes — state this to the user."
        exit 0
      fi
      # Owner ruling 2026-12-07: a repo with no checks configured must not
      # slow the agent. Record an unverified receipt and pass with the
      # advisory; checks that exist but could not run still block.
      # Not when the change could be what removed the checks: a subtree run
      # (root checks skipped), a tracked check configuration edited, or
      # commits this turn that could not be inspected (unknown or unreadable
      # range: one of them may have deleted a check configuration).
      if [ "${CHECKS_RUN-unplanned}" = 0 ] && [ -z "${TOOL_MISSING_NOTE:-}" ] && [ -z "${VERIFICATION_UNAVAILABLE:-}" ] \
         && [ -z "${VERIFICATION_DEFERRED:-}" ] \
         && [ -z "${SUBTREE:-}" ] && ! _se_turn_range_uninspected && ! _se_checks_config_touched; then
        # A degraded Stop records no success state, unverified included, as on
        # the verified path (native PendingStop refuses a staged one).
        local __se_recorded="no receipt recorded"
        if [ "$__se_degraded" = 0 ] && [ -n "$__se_lv_check_fp" ]; then
          _se_last_verified_write "$PROJECT_DIR" "$__se_lv_check_fp" "$__se_harness" 0 "$__se_defer_dir" ""
          __se_skip_fp="${__se_skip_fp:-$__se_lv_check_fp}"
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
          why="$why: this turn's commits could not be inspected, so they may have removed a check configuration"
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
if ! __se_av_reason="$(trellis_attach_verdict_stop "$PROJECT_DIR")"; then
  emit_block "attachment-checks" "$__se_av_reason"
fi

# --- Step 1: TodoWrite check (runs before the dirty-tree skip — pure-chat turns
# can close todos via TodoWrite without touching files; receipts-required must
# still hold). ---
if [ -z "${TODOS_FILE:-}" ]; then
  if [ "$_sv_protocol" = codex ] && [ -f "${PROJECT_DIR}/.codex/todos.json" ]; then
    TODOS_FILE="${PROJECT_DIR}/.codex/todos.json"
  else
    TODOS_FILE="${PROJECT_DIR}/.claude/todos.json"
  fi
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
  if ! WORKTREE_STATUS=$(git status --porcelain --untracked-files=all 2>&1); then
    emit_block "git status" "could not inspect worktree changes:
${WORKTREE_STATUS}"
  fi
  if [ "$TURN_STATE" = "same" ]; then
    # A shared checkout can change after the first fingerprint. Pi confirms
    # the snapshot after status, and binds the carry to that exact snapshot;
    # an edit racing the later carry write must not be silently certified.
    if [ "$__se_harness" = pi ]; then
      if __se_confirm=$(_se_tree_fingerprint "$PROJECT_DIR" "$__se_sdir/fp-cache") && [ "$__se_confirm" = "$__se_now" ]; then
        __se_skip_fp="$__se_confirm"
      else
        # The tree moved since __se_now was taken: never reuse it below.
        TURN_STATE=changed __se_now=""
        TURN_RANGE_FILES=".trellis-turn-range-unknown"
      fi
    fi
    if [ "$TURN_STATE" = "same" ]; then
      _se_receipt_gate
      if [ "$__se_harness" != pi ]; then exit 0; fi
      # The receipt gate itself is another scheduling window. Recheck once
      # more before returning; a mismatch or failure must run full checks.
      if __se_after_receipt=$(_se_tree_fingerprint "$PROJECT_DIR" "$__se_sdir/fp-cache") && [ "$__se_after_receipt" = "$__se_skip_fp" ]; then
        exit 0
      fi
      __se_skip_fp=""
      TURN_STATE=changed __se_now=""
      TURN_RANGE_FILES=".trellis-turn-range-unknown"
    fi
  fi
  # Git's ordinary status intentionally hides flagged tracked files. Include
  # their actual content changes before applying the clean/doc-only shortcuts.
  if ! FLAGGED_CHANGED=$(_se_flagged_changed_lines "$PROJECT_DIR"); then
    emit_block "git changed files" "could not inspect flagged tracked files"
  fi
  if [ -n "$FLAGGED_CHANGED" ]; then
    WORKTREE_STATUS="${WORKTREE_STATUS}${WORKTREE_STATUS:+$'\n'}$(printf '%s\n' "$FLAGGED_CHANGED" | awk '{print " M " $0}')"
  fi
  if [ -z "$WORKTREE_STATUS" ] && [ -z "$TURN_RANGE_FILES" ]; then
    # Preserve the clean-tree fallback only when no committed range is known.
    if [ "$TURN_STATE" = "changed" ]; then
      _se_receipt_gate
    fi
    exit 0
  fi

  # bug #6: a dirty tree whose every path is a doc, on a turn whose baseline is
  # known, changed no code. Skip the heavy typecheck/lint/test; only the receipt
  # gate runs (it owes no receipt for docs). A code path, a rename, a quoted or
  # directory entry, a committed code path (TURN_RANGE_FILES) or an unknown
  # baseline keeps the full run.
  if [ "$TURN_STATE" != "unknown" ] \
     && { printf '%s\n' "$WORKTREE_STATUS" | cut -c4-; printf '%s\n' "$TURN_RANGE_FILES"; } \
        | _se_all_doc_paths; then
    _se_receipt_gate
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
  .trellis-turn-range-*) _se_defer_check 'checks for committed paths' 'the turn range is unavailable' ;;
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
  elif ! command -v npx >/dev/null 2>&1; then
    _se_tool_missing "lint (eslint)" npx
  elif __se_bin=$(_se_node_bin eslint "$PWD"); then
    if ! ESLINT_VERSION=$("$__se_bin" --version 2>/dev/null); then
      ESLINT_VERSION=""
      ESLINT_PROBE_NOTE="stop-verify: eslint version probe failed; lint ran without pass reuse."
    fi
    _se_plan_check lint.eslint argv "lint (eslint)" eslint "$PWD" "$__se_bin" . --quiet
  elif ESLINT_VERSION=$(npx --no-install eslint --version 2>/dev/null); then
    _se_plan_check lint.eslint argv "lint (eslint)" eslint "$PWD" npx --no-install eslint . --quiet
  fi
fi

# ruff
if ! command -v ruff >/dev/null 2>&1 && { [ -f "ruff.toml" ] || [ -f ".ruff.toml" ] || grep -q '\[tool.ruff' pyproject.toml 2>/dev/null; }; then
  _se_tool_missing "lint (ruff)" ruff
fi
if command -v ruff >/dev/null 2>&1 && { [ -f "pyproject.toml" ] || [ -f "ruff.toml" ] || [ -f ".ruff.toml" ]; }; then
  [ "$SRC_UNUSABLE" = 0 ] || _se_defer_check 'lint (ruff)' 'a changed Python file cannot be passed to ruff'
  if [ -n "$SRC_TARGETS" ]; then
    _se_plan_check lint.ruff shell "lint (ruff)" ruff "$PWD" "ruff check --${SRC_TARGETS}"
  elif [ "$SRC_UNUSABLE" = 0 ]; then
    _se_defer_check 'lint (ruff)' 'no changed Python files in the verification scope'
  fi
fi

# golangci-lint
if [ -n "$GO_TARGET" ] && command -v golangci-lint >/dev/null 2>&1; then
  _se_plan_check lint.golangci-lint shell "lint (golangci-lint)" golangci-lint "$PWD" "golangci-lint run $GO_TARGET"
fi

# _se_pytest_applies — the one pytest decision for the selected package:
# status 0 when pytest config in any file pytest reads it from, or a conftest
# or test-named file, makes it a suite; 1 when nothing does (a packaging-only
# pyproject.toml is not a suite); 2 when Git cannot list the test files.
_se_pytest_applies() {
  local listed
  { [ -f pytest.ini ] || [ -f .pytest.ini ] || [ -f conftest.py ]; } && return 0
  grep -Eqs '^[[:space:]]*\[[[:space:]]*tool\.pytest(\.ini_options)?[[:space:]]*\]' pyproject.toml && return 0
  grep -qs '^[[:space:]]*\[tool:pytest\]' setup.cfg && return 0
  grep -qs '^[[:space:]]*\[pytest\]' tox.ini && return 0
  listed=$(git ls-files -co --exclude-standard -- ':(glob)**/test_*.py' ':(glob)**/*_test.py' ':(glob)**/conftest.py' 2>/dev/null) || return 2
  [ -n "$listed" ]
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
    emit_block "${__se_ck_label[$i]}" "$out"
  done
  trap - TERM INT HUP
  rm -rf "$__se_ck_out"
}

if [ "$CHECKS_RUN" -gt 0 ]; then
  STOP_RECEIPT="" STOP_KEY="" STOP_FP="" __se_lv_ok=0 __se_lv_fp="" __se_lv_key="" __se_tree_moved=0
  if [ "$__se_degraded" = 0 ] && [ "$__se_force_reverify" != 1 ] && [ -z "$VERIFICATION_UNAVAILABLE" ] && [ -z "$VERIFICATION_DEFERRED" ] && [ -z "$STOP_FAST_CMD" ] \
     && STOP_RECEIPT=$(_se_stop_receipt_file "$PROJECT_DIR" "$__se_harness") \
     && { [ -n "$__se_now" ] && STOP_FP="$__se_now" \
          || STOP_FP=$(_se_tree_fingerprint "$PROJECT_DIR" "${__se_sdir:+$__se_sdir/fp-cache}"); } \
     && STOP_KEY=$(_se_stop_key "$STOP_FP"); then
    if _se_stop_receipt_match "$STOP_RECEIPT" "$STOP_KEY"; then
      VERIFICATION_NOTE="${VERIFICATION_NOTE:+$VERIFICATION_NOTE$'\n'}stop-verify: checks reused, not re-run: pass receipt ${STOP_KEY:0:12} matches this tree, commands, tools and policy (${STOP_RECEIPT})."
      __se_lv_ok=1 __se_lv_fp="$STOP_FP" __se_lv_key="$STOP_KEY"
    else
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
    # Measured on degraded and stop_checks.fast runs too: whether the Git tree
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
    if [ "$__se_tree_moved" = 0 ] && [ -n "$__se_pre_fp" ] && [ "$__se_degraded" = 0 ] && [ -z "$STOP_FAST_CMD" ] && [ -z "$VERIFICATION_DEFERRED" ]; then
      __se_lv_key=$(_se_stop_key "$STOP_FP2" 2>/dev/null) || __se_lv_key=""
      STOP_KEY="$__se_lv_key"
      __se_lv_ok=1 __se_lv_fp="$STOP_FP2"
    fi
  fi
  # Every planned check ran and passed on this Stop: the receipt, on every
  # harness. last-verified.json keeps it for later Stops on the same tree when
  # the tree held still through a full run (a stop_checks.fast run is not one).
  # A Git tree that moved while the checks ran (a check rewrote a file, or
  # another process edited) was not what they passed on: no receipt, and no
  # carry, so the next Stop runs them again on the tree as it is.
  if [ "$__se_tree_moved" = 1 ]; then
    __se_carry=0
    # Only where a receipt is owed, as in _se_receipt_gate: TURN_STATE=same and
    # PROCESS_GATE_NO_RECEIPTS=1 pass, with no carry.
    if [ "$TURN_STATE" != same ] && [ "${PROCESS_GATE_NO_RECEIPTS:-0}" != 1 ]; then
      # A check that broke the changed-file view says so, as on the paths below.
      _se_changed_files >/dev/null || emit_block "git changed files" "could not inspect staged, unstaged and untracked changes"
      emit_block "receipts" "the working tree changed while the checks ran (or could not be fingerprinted around them), so they did not verify it as it is now. The next Stop runs them again on the tree as it is."
    fi
  elif [ -z "$VERIFICATION_UNAVAILABLE" ] && [ -z "$VERIFICATION_DEFERRED" ] && [ -z "$TOOL_MISSING_NOTE" ]; then
    __se_verified_by_hook=1
    # Carry exactly the tree the checks passed on: a change after the run (a
    # check's detached child, another process) leaves no carry at exit.
    __se_skip_fp="${__se_lv_fp:-${STOP_FP2:-}}"
    if [ "$__se_lv_ok" = 1 ] && [ "$__se_degraded" = 0 ] && [ -z "$STOP_FAST_CMD" ]; then
      _se_last_verified_write "$PROJECT_DIR" "$__se_lv_fp" "$__se_harness" "$CHECKS_RUN" "$__se_defer_dir" "$__se_lv_key" "${__se_ck_cmd[@]}"
    fi
  fi
fi

# --- Step 5: Receipts gate — structural done-detection. -----------------------
# Reached on a dirty tree (the clean-tree skip already exited, except for a
# committing turn, which Guard 2 sends straight to the gate) with no open todos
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
exit 0
