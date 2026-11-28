#!/usr/bin/env bash
# Legacy prompt boundary. Append the turn-entry fingerprint through the v2
# publisher: a mid-turn prompt cannot replace evidence of an earlier edit.
# Missing/invalid session IDs invalidate this harness's state only. A return
# of 1 means the adapter must warn that no durable failure was recorded.

# A prompt cannot block. Record the inherited-worktree refusal for a later
# Stop even if its envelope will omit cwd. Only touch the main baseline and
# generation while locked; a per-failure poison invalidates a deferred Stop.
_tb_record_mismatch() {
  local state="$1" id="$2" file="$1/$2" marker="$1/mismatch.$2"
  local mismatch=0 boundary=0
  if _se_turn_lock "$state"; then
    ( umask 077 && printf 'mismatch\n' > "$marker" ) 2>/dev/null && mismatch=1
    _se_turn_generation_bump "$state" "$id" >/dev/null && boundary=1
    ( umask 077 && printf 'trellis-turn-baseline v2 unknown\n' >> "$file" ) 2>/dev/null \
      && mismatch=1 || { rm -f "${file:?}" 2>/dev/null && mismatch=1; }
    if [ "$mismatch" = 0 ] || [ "$boundary" = 0 ]; then
      _se_turn_poison "$state" "$id" && mismatch=1 && boundary=1
    fi
    if ! _se_turn_unlock "$state"; then
      _se_turn_poison "$state" "$id" && mismatch=1 && boundary=1
    fi
  else
    _se_turn_poison "$state" "$id" && mismatch=1 && boundary=1
    ( umask 077 && printf 'mismatch\n' > "$marker" ) 2>/dev/null && mismatch=1
  fi
  _se_ui_baseline_append "$state/ui.$id" "" "" || true
  [ "$mismatch" = 1 ] && [ "$boundary" = 1 ]
}

# turn_baseline_run <harness> <adapter-dir> [inherited-project-check]
turn_baseline_run() {
  local harness="$1" dir="$2" mismatch_check="${3:-}"
  local input project sid state key rc
  input=$(cat)
  # Use the adapter's dependency twin even when this core is found in place.
  [ -f "$dir/lib/deps.sh" ] || return 1
  # shellcheck source=lib/deps.sh disable=SC1091
  . "$dir/lib/deps.sh" || return 1
  _se_load_heavy || return 1
  command -v jq >/dev/null 2>&1 || return 1
  _se_require_jq "turn-baseline"

  project=$(_se_project_dir)
  sid=$(printf '%s' "$input" | jq -er 'if type == "object" and (.session_id | type == "string") then .session_id else empty end' 2>/dev/null) || sid=""
  if [ -n "$mismatch_check" ] && [ -n "$sid" ]; then
    key=$(_se_state_key "" "$sid") || key=""
    if [ -n "$key" ]; then
      state=$(_se_turn_state_dir "$project") || { _se_turn_confirm_non_git "$project"; return $?; }
      if "$mismatch_check" "$input" "$project"; then
        ( umask 077 && mkdir -p "$state" ) 2>/dev/null || return 1
        rc=0
        _tb_record_mismatch "$state" "$harness.$key" || rc=1
        echo 'turn-baseline: inherited Claude project differs from the Codex worktree; Stop will refuse' >&2
        return "$rc"
      fi
      rm -f "${state:?}/mismatch.$harness.$key" 2>/dev/null || true
    fi
  fi
  _se_turn_baseline_publish "$project" "$harness" "$sid"
}
