#!/usr/bin/env bash
# Resource signals for long runs and loops (spec 087 W11/T38, SC-12).
#
# One line carrying four values: elapsed time since run start, budget used
# against budget_ceiling_usd, model quota remaining, and free disk on the
# project volume. A value that cannot be read is printed as "unknown" —
# never as a default number (quota especially: an invented quota is a lie
# a loop could act on).
#
# Inputs (environment, all optional; an explicit environment value always
# wins over the run-state file below):
#   TRELLIS_RUN_START_EPOCH       epoch seconds when the run/loop started
#   TRELLIS_SPENT_USD             spend so far in USD (budget % needs this)
#   TRELLIS_BUDGET_CEILING_USD    ceiling override; else the project
#                                 .trellis.json loop_safety.budget_ceiling_usd;
#                                 else the loop-safety fallback constant 1000
#                                 (labelled "default" in the line)
#   TRELLIS_QUOTA_REMAINING_PCT   quota remaining percent override (0-100)
#   TRELLIS_LANE_AVAILABILITY_FILE  snapshot override (tests); default
#                                 <TRELLIS_HOME|~/.trellis>/state/lane-availability.json
#   TRELLIS_RESOURCE_SIGNALS_NOW  epoch override for "now" (tests)
#
# Run state survives the launcher: attached projects reach session-start
# under the launcher's env -i re-exec (only HOME, TRELLIS_HOME, SSH_AUTH_SOCK
# and PATH survive), so the environment above cannot carry a long run's
# inputs there. The run starter instead writes
# <TRELLIS_HOME|~/.trellis>/state/run/<project-key>.json via
# trellis_resource_signals_begin_run — exposed to starters as the small
# writer scripts/run-state.sh (begin|end <project-root>), which the loop /
# orchestrate starter calls BEFORE launching the session it belongs to —
# session-start fires before the agent reads its prompt, so a run's first
# session gets the start line only when begin preceded its launch.
# trellis_resource_signals_load_state (called by session-start before the
# signal is computed) reads it back. TRELLIS_HOME does survive env -i, so
# the file channel does too. A run-state whose last activity (updated_epoch,
# else start_epoch) is older than 12 hours is expired and removed at load,
# so a run that died without end_run cannot pin its project in long-run
# mode forever.
#
# Quota comes from the lane-availability snapshot (the usage-federation
# lane poll's published snapshot): the minimum "remaining" fraction across
# its lanes, rendered as a percent. Retired/cancelled lanes (antigravity,
# codex, openai) never count. A snapshot that is missing, malformed, marked
# stale, or whose fetchedAt is missing/unparsable/more than 90 minutes old
# is "unknown" — a months-old snapshot is never presented as measured.
#
# Thresholds that make a signal worth printing mid-run (OQ-11): elapsed
# over 2 h, budget over 80% of ceiling, quota under 20%, free disk under
# 20 GB. Unknown values never trip a threshold.
#
# API:
#   trellis_resource_signals_line <project-dir>
#     Always prints exactly one line. Use at session start (long runs) and
#     in loop halt reports, which carry all four values.
#   trellis_resource_signals_maybe <project-dir>
#     Prints the line only when a threshold trips; prints nothing (and
#     costs no turn text) otherwise. Returns 0 when it printed, 1 when not.
#   trellis_resource_signals_begin_run <project-dir> [spent] [ceiling]
#     Run starter: writes the run-state file session-start reads back.
#   trellis_resource_signals_load_state <project-dir>
#     Fills unset inputs from the run-state file (session-start calls this).
#   trellis_resource_signals_update_run <project-dir> <spent>
#   trellis_resource_signals_end_run <project-dir>
#
# Sourced, never executed. Bash 3.2 compatible.

_rs_now() {
  case "${TRELLIS_RESOURCE_SIGNALS_NOW:-}" in
    ''|*[!0-9]*) date +%s 2>/dev/null || printf '0' ;;
    *) printf '%s' "$TRELLIS_RESOURCE_SIGNALS_NOW" ;;
  esac
}

_rs_elapsed() {
  local start="${TRELLIS_RUN_START_EPOCH:-}" now elapsed
  case "$start" in ''|*[!0-9-]*) return 1 ;; esac
  now="$(_rs_now)"
  case "$now" in ''|*[!0-9]*) return 1 ;; esac
  elapsed=$((now - start))
  [ "$elapsed" -ge 0 ] || return 1
  printf '%s' "$elapsed"
}

_rs_fmt_elapsed() {
  local secs="$1"
  if [ "$secs" -ge 3600 ]; then
    printf '%dh%02dm' $((secs / 3600)) $(((secs % 3600) / 60))
  elif [ "$secs" -ge 60 ]; then
    printf '%dm%02ds' $((secs / 60)) $((secs % 60))
  else
    printf '%ds' "$secs"
  fi
}

_rs_is_number() {
  case "${1:-}" in
    ''|*[!0-9.]*|*.*.*) return 1 ;;
    *) return 0 ;;
  esac
}

# Prints "<value>\t<source>" where source is env|project|default, so the
# fallback ceiling is labelled as a default, never as declared.
_rs_budget_ceiling() {
  local dir="$1" value=""
  if _rs_is_number "${TRELLIS_BUDGET_CEILING_USD:-}"; then
    printf '%s\tenv' "$TRELLIS_BUDGET_CEILING_USD"
    return 0
  fi
  if command -v jq >/dev/null 2>&1; then
    value=$(jq -r '.loop_safety.budget_ceiling_usd // empty' "$dir/.trellis.json" 2>/dev/null || true)
    if _rs_is_number "$value"; then
      printf '%s\tproject' "$value"
      return 0
    fi
  fi
  printf '1000\tdefault'
}

_rs_quota_pct() {
  local state="" pct=""
  if _rs_is_number "${TRELLIS_QUOTA_REMAINING_PCT:-}"; then
    printf '%s' "$TRELLIS_QUOTA_REMAINING_PCT"
    return 0
  fi
  state="${TRELLIS_LANE_AVAILABILITY_FILE:-}"
  if [ -z "$state" ]; then
    if [ -n "${TRELLIS_HOME:-}" ]; then
      state="$TRELLIS_HOME/state/lane-availability.json"
    elif [ -n "${HOME:-}" ]; then
      state="$HOME/.trellis/state/lane-availability.json"
    else
      return 1
    fi
  fi
  [ -f "$state" ] && [ ! -L "$state" ] || return 1
  command -v jq >/dev/null 2>&1 || return 1
  local now
  now="$(_rs_now)"
  case "$now" in ''|*[!0-9]*) return 1 ;; esac
  pct=$(jq -r --argjson now "$now" '
    def retired:
      ((ascii_downcase | split("@")[0]) as $k
       | ["antigravity", ("google-" + "antigravity"), "codex", "openai", "openai-codex"] | index($k));
    def fresh:
      if .stale == true then false
      elif (.fetchedAt | type) != "string" then false
      else
        # The producer writes fractional seconds (datetime.isoformat());
        # jq fromdateiso8601 rejects them, so strip the fraction first.
        # The native (T40) port must parse fetchedAt the same way.
        (try (.fetchedAt | sub("\\.[0-9]+Z$"; "Z") | sub("\\.[0-9]+([+-][0-9]{2}:[0-9]{2})$"; "\\1") | fromdateiso8601) catch null) as $f
        | if $f == null then false
          else (($now - $f) >= 0 and ($now - $f) <= 5400) end
      end;
    if fresh then
      [ (.lanes // {}) | to_entries[] | select(.key | retired | not)
        | .value.remaining | numbers ]
      | if length == 0 then empty else (min * 100 | floor) end
    else empty end
  ' "$state" 2>/dev/null) || return 1
  case "$pct" in ''|*[!0-9-]*) return 1 ;; esac
  printf '%s' "$pct"
}

_rs_disk_free_gb() {
  local dir="$1" kb
  kb=$(df -Pk "$dir" 2>/dev/null | awk 'NR == 2 { print $4 }')
  case "$kb" in ''|*[!0-9]*) return 1 ;; esac
  awk -v kb="$kb" 'BEGIN { printf "%.1f", kb / 1048576 }'
}

# --- Run-state file (survives the launcher's env -i; see header) ---
_rs_state_home() {
  if [ -n "${TRELLIS_HOME:-}" ]; then
    printf '%s' "$TRELLIS_HOME"
  elif [ -n "${HOME:-}" ]; then
    printf '%s/.trellis' "$HOME"
  else
    return 1
  fi
}

# _rs_project_key <project-dir> — first 16 hex of SHA-256 of the canonical
# project path, so writer and reader agree even through symlinks (/tmp).
_rs_project_key() {
  local dir="$1" canon sum=""
  canon=$(CDPATH='' cd "$dir" 2>/dev/null && pwd -P) || canon="$dir"
  if command -v sha256sum >/dev/null 2>&1; then
    sum=$(printf '%s' "$canon" | sha256sum 2>/dev/null) || sum=""
    sum=${sum%%[[:space:]]*}
  fi
  if [ -z "$sum" ] && command -v shasum >/dev/null 2>&1; then
    sum=$(printf '%s' "$canon" | shasum -a 256 2>/dev/null) || sum=""
    sum=${sum#"${sum%%[![:space:]]*}"}
    sum=${sum%%[[:space:]]*}
  fi
  case "$sum" in *[!0-9a-f]*|'') return 1 ;; esac
  [ "${#sum}" -ge 16 ] || return 1
  printf '%s' "${sum:0:16}"
}

# trellis_resource_signals_state_path <project-dir> — prints the run-state
# file path (creates nothing).
trellis_resource_signals_state_path() {
  local home key
  home=$(_rs_state_home) || return 1
  key=$(_rs_project_key "$1") || return 1
  printf '%s/state/run/%s.json' "$home" "$key"
}

# trellis_resource_signals_load_state <project-dir>
# Fills any unset TRELLIS_RUN_START_EPOCH / TRELLIS_SPENT_USD /
# TRELLIS_BUDGET_CEILING_USD / TRELLIS_LONG_RUN from the run-state file.
# Explicit environment values always win. Returns 1 when no usable file.
# A file whose last activity is older than 12 hours (or in the future) is
# expired: removed and ignored, so an unfinished run cannot pin the
# project in long-run mode.
trellis_resource_signals_load_state() {
  local file="$1" value="" now ref_epoch age start_epoch updated_epoch
  file=$(trellis_resource_signals_state_path "$1") || return 1
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  command -v jq >/dev/null 2>&1 || return 1
  now="$(_rs_now)"
  case "$now" in ''|*[!0-9]*) return 1 ;; esac
  if [ "$now" != 0 ]; then
    start_epoch=$(jq -r '.start_epoch // empty' "$file" 2>/dev/null || true)
    updated_epoch=$(jq -r '.updated_epoch // empty' "$file" 2>/dev/null || true)
    case "$updated_epoch" in ''|*[!0-9-]*) ref_epoch="$start_epoch" ;; *) ref_epoch="$updated_epoch" ;; esac
    case "$ref_epoch" in ''|*[!0-9-]*) return 1 ;; esac
    age=$((now - ref_epoch))
    if [ "$age" -lt 0 ] || [ "$age" -gt 43200 ]; then
      rm -f "$file"
      return 1
    fi
  fi
  if [ -z "${TRELLIS_RUN_START_EPOCH:-}" ]; then
    value=$(jq -r '.start_epoch // empty' "$file" 2>/dev/null || true)
    case "$value" in ''|*[!0-9-]*) ;; *) export TRELLIS_RUN_START_EPOCH="$value" ;; esac
  fi
  if [ -z "${TRELLIS_SPENT_USD:-}" ]; then
    value=$(jq -r '.spent_usd // empty' "$file" 2>/dev/null || true)
    if _rs_is_number "$value"; then export TRELLIS_SPENT_USD="$value"; fi
  fi
  if [ -z "${TRELLIS_BUDGET_CEILING_USD:-}" ]; then
    value=$(jq -r '.budget_ceiling_usd // empty' "$file" 2>/dev/null || true)
    if _rs_is_number "$value"; then export TRELLIS_BUDGET_CEILING_USD="$value"; fi
  fi
  if [ -z "${TRELLIS_LONG_RUN:-}" ]; then
    value=$(jq -r 'if .long_run == true then "1" elif .long_run == false then "0" else empty end' "$file" 2>/dev/null || true)
    case "$value" in 0|1) export TRELLIS_LONG_RUN="$value" ;; esac
  fi
  return 0
}

# trellis_resource_signals_write_state <project-dir> <start> <spent-or-empty> <ceiling-or-empty> [updated]
# Rewrites the run-state file atomically (tmp + mv beside the target).
# updated_epoch defaults to start; update_run refreshes it so a live long
# run is not expired by the 12-hour load-time bound.
trellis_resource_signals_write_state() {
  local dir="$1" start="$2" spent="${3:-}" ceiling="${4:-}" updated="${5:-$2}" file tmp spent_arg ceiling_arg
  command -v jq >/dev/null 2>&1 || return 1
  file=$(trellis_resource_signals_state_path "$dir") || return 1
  if _rs_is_number "$spent"; then spent_arg="$spent"; else spent_arg="null"; fi
  if _rs_is_number "$ceiling"; then ceiling_arg="$ceiling"; else ceiling_arg="null"; fi
  (umask 077 && mkdir -p "${file%/*}") 2>/dev/null || return 1
  tmp="${file}.tmp.$$"
  if ! jq -n --argjson start "$start" --argjson updated "$updated" --argjson spent "$spent_arg" \
      --argjson ceiling "$ceiling_arg" --arg project "$dir" \
      '{project: $project, start_epoch: $start, updated_epoch: $updated, spent_usd: $spent,
        budget_ceiling_usd: $ceiling, long_run: true}' > "$tmp" 2>/dev/null; then
    rm -f "$tmp"
    return 1
  fi
  mv "$tmp" "$file"
}

# trellis_resource_signals_begin_run <project-dir> [spent_usd] [ceiling_usd]
# The run starter (loop runner / scheduled task / unattended session):
# records start time, spend-so-far and ceiling under TRELLIS_HOME/state/run
# so session-start inside the scrubbed launcher env can still read them.
# Also exports the values for the current shell. Returns 1 on failure.
trellis_resource_signals_begin_run() {
  local dir="$1" spent="${2:-${TRELLIS_SPENT_USD:-}}" ceiling="${3:-${TRELLIS_BUDGET_CEILING_USD:-}}" start
  start="$(_rs_now)"
  case "$start" in ''|*[!0-9]*) return 1 ;; esac
  trellis_resource_signals_write_state "$dir" "$start" "$spent" "$ceiling" || return 1
  export TRELLIS_RUN_START_EPOCH="$start" TRELLIS_LONG_RUN=1
  if _rs_is_number "$spent"; then export TRELLIS_SPENT_USD="$spent"; fi
  if _rs_is_number "$ceiling"; then export TRELLIS_BUDGET_CEILING_USD="$ceiling"; fi
  return 0
}

# trellis_resource_signals_update_run <project-dir> <spent_usd>
# Refresh spend in the run-state file, preserving start/ceiling/long_run.
trellis_resource_signals_update_run() {
  local dir="$1" file start ceiling spent="${2:-}"
  _rs_is_number "$spent" || return 1
  file=$(trellis_resource_signals_state_path "$dir") || return 1
  start="${TRELLIS_RUN_START_EPOCH:-}"
  ceiling="${TRELLIS_BUDGET_CEILING_USD:-}"
  if [ -f "$file" ] && [ ! -L "$file" ] && command -v jq >/dev/null 2>&1; then
    [ -n "$start" ] || start=$(jq -r '.start_epoch // empty' "$file" 2>/dev/null || true)
    [ -n "$ceiling" ] || ceiling=$(jq -r '.budget_ceiling_usd // empty' "$file" 2>/dev/null || true)
  fi
  case "$start" in ''|*[!0-9-]*) start=$(_rs_now) ;; esac
  trellis_resource_signals_write_state "$dir" "$start" "$spent" "$ceiling" "$(_rs_now)" || return 1
  export TRELLIS_SPENT_USD="$spent"
  return 0
}

# trellis_resource_signals_end_run <project-dir> — removes the run-state file.
trellis_resource_signals_end_run() {
  local file
  file=$(trellis_resource_signals_state_path "$1") || return 1
  rm -f "$file"
}

# trellis_resource_signals_collect <project-dir>
# Sets _RS_ELAPSED_SEC _RS_BUDGET_PCT _RS_QUOTA_PCT _RS_DISK_GB
# _RS_SPENT _RS_CEILING _RS_CEILING_SOURCE (each empty when unknown).
trellis_resource_signals_collect() {
  local dir="$1" ceiling=""
  _RS_ELAPSED_SEC=""; _RS_BUDGET_PCT=""; _RS_QUOTA_PCT=""; _RS_DISK_GB=""
  _RS_SPENT="${TRELLIS_SPENT_USD:-}"
  _rs_is_number "$_RS_SPENT" || _RS_SPENT=""
  _RS_ELAPSED_SEC=$(_rs_elapsed || true)
  ceiling=$(_rs_budget_ceiling "$dir")
  _RS_CEILING="${ceiling%%$'\t'*}"
  _RS_CEILING_SOURCE="${ceiling#*$'\t'}"
  [ "$_RS_CEILING_SOURCE" != "$ceiling" ] || _RS_CEILING_SOURCE="default"
  if [ -n "$_RS_SPENT" ] && _rs_is_number "$_RS_CEILING"; then
    _RS_BUDGET_PCT=$(awk -v s="$_RS_SPENT" -v c="$_RS_CEILING" \
      'BEGIN { if (c > 0) printf "%d", (s / c * 100) }')
    case "$_RS_BUDGET_PCT" in ''|*[!0-9-]*) _RS_BUDGET_PCT="" ;; esac
  fi
  _RS_QUOTA_PCT=$(_rs_quota_pct || true)
  _RS_DISK_GB=$(_rs_disk_free_gb "$dir" || true)
}

trellis_resource_signals_line() {
  local dir="$1" elapsed budget quota disk
  trellis_resource_signals_collect "$dir"
  if [ -n "$_RS_ELAPSED_SEC" ]; then
    elapsed="elapsed=$(_rs_fmt_elapsed "$_RS_ELAPSED_SEC")"
  else
    elapsed="elapsed=unknown"
  fi
  if [ -n "$_RS_BUDGET_PCT" ]; then
    if [ "${_RS_CEILING_SOURCE:-}" = "default" ]; then
      budget="budget=${_RS_BUDGET_PCT}% (${_RS_SPENT}/${_RS_CEILING} USD default)"
    else
      budget="budget=${_RS_BUDGET_PCT}% (${_RS_SPENT}/${_RS_CEILING} USD)"
    fi
  elif [ -n "$_RS_CEILING" ]; then
    if [ "${_RS_CEILING_SOURCE:-}" = "default" ]; then
      budget="budget=unknown (ceiling ${_RS_CEILING} USD default)"
    else
      budget="budget=unknown (ceiling ${_RS_CEILING} USD)"
    fi
  else
    budget="budget=unknown"
  fi
  if [ -n "$_RS_QUOTA_PCT" ]; then
    quota="quota=${_RS_QUOTA_PCT}%"
  else
    quota="quota=unknown"
  fi
  if [ -n "$_RS_DISK_GB" ]; then
    disk="disk_free=${_RS_DISK_GB}GB"
  else
    disk="disk_free=unknown"
  fi
  printf 'Resource signals: %s %s %s %s\n' "$elapsed" "$budget" "$quota" "$disk"
}

trellis_resource_signals_tripped() {
  local dir="$1"
  trellis_resource_signals_collect "$dir"
  if [ -n "$_RS_ELAPSED_SEC" ] && [ "$_RS_ELAPSED_SEC" -gt 7200 ]; then return 0; fi
  if [ -n "$_RS_BUDGET_PCT" ] && [ "$_RS_BUDGET_PCT" -gt 80 ]; then return 0; fi
  if [ -n "$_RS_QUOTA_PCT" ] && [ "$_RS_QUOTA_PCT" -lt 20 ]; then return 0; fi
  if [ -n "$_RS_DISK_GB" ]; then
    awk -v d="$_RS_DISK_GB" 'BEGIN { exit !(d < 20) }' && return 0
  fi
  return 1
}

trellis_resource_signals_maybe() {
  local dir="$1"
  if trellis_resource_signals_tripped "$dir"; then
    trellis_resource_signals_line "$dir"
    return 0
  fi
  return 1
}
