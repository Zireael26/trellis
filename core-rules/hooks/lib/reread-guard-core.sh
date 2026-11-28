#!/usr/bin/env bash
# Canonical shell policy for reread-guard. Adapters own event decoding and
# denial framing; this file never emits decision JSON. Source the harness's
# deps.sh and require jq before loading the policy dependencies below.
# shellcheck source-path=SCRIPTDIR

_rg_load_policy_deps() {
  local lib_dir="$1" sync_cmd="$2"
  [ -f "$lib_dir/autonomy.sh" ] && [ -r "$lib_dir/autonomy.sh" ] || {
    echo "reread-guard: missing sibling autonomy lib at $lib_dir/autonomy.sh — re-run $sync_cmd" >&2
    exit 2
  }
  # shellcheck source=autonomy.sh
  . "$lib_dir/autonomy.sh" || exit 2
  [ -f "$lib_dir/guard-rules.sh" ] && [ -r "$lib_dir/guard-rules.sh" ] || {
    echo "reread-guard: missing sibling lib at $lib_dir/guard-rules.sh — re-run $sync_cmd" >&2
    exit 2
  }
  # shellcheck source=guard-rules.sh
  . "$lib_dir/guard-rules.sh" || exit 2
}

_rg_normalize_target() {
  local target="$1"
  [ -n "$target" ] || return 1
  case "$target" in
    /*) ;;
    *) target="$RG_ACTION_CWD/$target" ;;
  esac
  # Check before normpath: its line-oriented awk pass can lose a newline.
  case "$target" in
    *$'\t'*|*$'\n'*)
      echo "reread-guard: target contains a TAB/NEWLINE — cannot match safely, permitting (fail-open)" >&2
      return 1 ;;
  esac
  _se_normpath "$target"
}

# _rg_check_target <path> [<rename-destination>]
# Inputs from the adapter: RG_ACTION_CWD (base for relative targets),
# RG_PROJECT_DIR (base for canonical state root), RG_STATE_SUFFIX (fixed
# harness-relative state directory, with leading /), RG_TP and RG_SID
# (transcript and session), and RG_ID_VALID (0 if identity parsing failed).
# Status: 0 permit (including advice on stderr); 1 deny with RG_BLOCK_REASON.
_rg_check_target() {
  local target dest
  target=$(_rg_normalize_target "$1") || target=""
  _rg_check_normalized "$target" || return 1
  if [ "$#" -eq 2 ]; then
    dest=$(_rg_normalize_target "$2") || return 0
    # A rename can overwrite an existing destination. When the two spellings
    # denote one lexical path, do not charge the same target twice.
    if [ "$dest" != "$target" ]; then
      _rg_check_normalized "$dest" || return 1
    fi
  fi
  return 0
}

_rg_check_normalized() {
  local target="$1" override="${TRELLIS_REREAD_OVERRIDE:-0}"
  local root key state_dir epoch_file reads_file warns_file
  local turn_epoch=0 epoch="" warn_count=0 budget
  [ -n "$target" ] || return 0

  # An override cannot permit writing an override record or a gate verdict.
  if _gr_reread_override_path "$target"; then
    RG_BLOCK_REASON="reread-guard: BLOCKED edit of $target — reread override records are written only by trellis reread override --session <id> --reason <why>."
    return 1
  elif _gr_gate_verdict_path "$target"; then
    RG_BLOCK_REASON="reread-guard: BLOCKED edit of $target — gate verdicts and their execution logs are written only by the process gate."
    return 1
  fi

  # The legacy escape logs with the available identity, even if parsing failed
  # for one field. Ordinary policy must not use that potentially wrong key.
  [ "$RG_ID_VALID" = 1 ] || [ "$override" = 1 ] || return 0
  key=$(_se_state_key "$RG_TP" "$RG_SID") || key=""
  root=$(_se_repo_root "$RG_PROJECT_DIR" 2>/dev/null) || root=""
  state_dir="$root$RG_STATE_SUFFIX"
  warns_file="$state_dir/$key.warns.tsv"
  if [ "$override" = 1 ]; then
    if [ -z "$root" ] || [ -z "$key" ]; then
      echo "reread-guard: TRELLIS_REREAD_OVERRIDE=1 logged-escape for $target" >&2
    elif [ -d "$state_dir" ] || mkdir -p "$state_dir" 2>/dev/null; then
      _gr_now || true
      printf '%s\t%s\n' "${GR_NOW:-0}" "OVERRIDE:$target" >> "$warns_file" 2>/dev/null \
        || echo "reread-guard: TRELLIS_REREAD_OVERRIDE=1 logged-escape for $target (warns.tsv unwritable)" >&2
    else
      echo "reread-guard: TRELLIS_REREAD_OVERRIDE=1 logged-escape for $target (state dir unwritable)" >&2
    fi
    return 0
  fi

  [ -n "$key" ] && [ -n "$root" ] && [ -e "$target" ] || return 0

  # Only stamp-turn writes .epoch. Missing/non-numeric values mean turn 0.
  epoch_file="$state_dir/$key.epoch"
  if [ -f "$epoch_file" ]; then
    IFS= read -r epoch 2>/dev/null < "$epoch_file" || true
    epoch=${epoch//[[:space:]]/}
    case "$epoch" in ''|*[!0-9]*) ;; *) turn_epoch="$epoch" ;; esac
  fi

  # Only track-read writes read credit. A current Read or successful Write
  # takes precedence over the warning budget. ENVIRON preserves backslashes.
  reads_file="$state_dir/$key.reads.tsv"
  if [ -f "$reads_file" ]; then
    env T="$target" TURN_EPOCH="$turn_epoch" awk -F '\t' '
      BEGIN { found=1 }
      $2 == ENVIRON["T"] && ($1+0) >= (ENVIRON["TURN_EPOCH"]+0) { found=0; exit }
      END { exit found }
    ' "$reads_file" 2>/dev/null && return 0
  fi

  # The CLI override record is consulted only where we would warn or block.
  if _gr_reread_override_active "$key"; then
    if { [ -d "$state_dir" ] || mkdir -p "$state_dir" 2>/dev/null; } && _gr_now &&
       printf '%s\t%s\n' "${GR_NOW:-0}" "OVERRIDE:$target" >> "$warns_file" 2>/dev/null; then
      :
    else
      echo "reread-guard: reread override record logged-escape for $target (state dir unwritable)" >&2
    fi
    return 0
  fi

  # Unavailable autonomy policy fails closed, unlike reread-state I/O.
  if ! _se_resolve_autonomy "$root"; then
    RG_BLOCK_REASON="reread-guard: autonomy policy unavailable; restore read access and retry"
    return 1
  fi
  _gr_reread_budget "$AUTONOMY_LEVEL"
  budget=$GR_BUDGET

  # Count warnings for this exact path and turn only (override rows do not
  # count). Missing or unreadable state cannot exhaust the budget.
  if [ -f "$warns_file" ]; then
    warn_count=$(env T="$target" TURN_EPOCH="$turn_epoch" awk -F '\t' '
      $2 == ENVIRON["T"] && $1 == ENVIRON["TURN_EPOCH"] { n++ }
      END { print n+0 }
    ' "$warns_file" 2>/dev/null) || warn_count=0
    case "$warn_count" in ''|*[!0-9]*) warn_count=0 ;; esac
  fi
  if [ "$warn_count" -lt "$budget" ]; then
    if [ -d "$state_dir" ] || mkdir -p "$state_dir" 2>/dev/null; then
      printf '%s\t%s\n' "$turn_epoch" "$target" >> "$warns_file" 2>/dev/null || true
    fi
    _gr_reread_warn_msg "$target" "$((warn_count + 1))" "$budget"
    printf '%s\n' "$GR_MSG" >&2
    return 0
  fi

  _gr_reread_block_msg "$target"
  # shellcheck disable=SC2034 # RG_BLOCK_REASON is read by the adapters
  RG_BLOCK_REASON=$GR_MSG
  return 1
}
