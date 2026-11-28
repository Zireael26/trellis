#!/usr/bin/env bash
# Shared shell read-credit policy. Source this after the harness's deps.sh and
# guard-rules.sh. Adapters decode eligible tool events and select the namespace.

# _tr_normalize_target <action-cwd> <path>
# Store the same lexical path the guard compares (no file existence required).
_tr_normalize_target() {
  local base="$1" target="$2"
  [ -n "$target" ] || return 1
  case "$target" in
    /*) ;;
    *) target="$base/$target" ;;
  esac
  # A TAB or LF can corrupt the TSV. Check the joined spelling before the
  # line-oriented normpath can lose the LF, including one from action-cwd.
  case "$target" in
    *$'\t'*|*$'\n'*)
      echo "track-read: target contains a TAB/NEWLINE — skipping record (would corrupt reads.tsv)" >&2
      return 1 ;;
  esac
  _se_normpath "$target"
}

# _tr_record_target <normalized-path> <project-dir> <namespace> <transcript> <session>
# Namespace is harness-selected (with leading /). State is shared at the Git
# common root of the project, independently of the action's path base.
_tr_record_target() {
  local target="$1" project_dir="$2" namespace="$3" key root state_dir
  [ -n "$target" ] || return 0
  key=$(_se_state_key "$4" "$5") || return 0
  [ -n "$key" ] || return 0
  root=$(_se_repo_root "$project_dir" 2>/dev/null) || return 0
  [ -n "$root" ] || return 0
  state_dir="$root$namespace/.reread-state"
  [ -d "$state_dir" ] || mkdir -p "$state_dir" 2>/dev/null || return 0

  _gr_now
  [ -n "$GR_NOW" ] || return 0
  printf '%s\t%s\n' "$GR_NOW" "$target" >> "$state_dir/$key.reads.tsv" 2>/dev/null || return 0
}
