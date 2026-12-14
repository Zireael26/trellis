#!/usr/bin/env bats
# Spec 087 W11/T38 (SC-12): resource-signals.sh — one line with elapsed,
# budget vs ceiling, quota remaining, free disk; "unknown" when unreadable;
# prints mid-run only when a threshold trips.

bats_require_minimum_version 1.5.0

REPO_ROOT="$(git -C "$BATS_TEST_DIRNAME/../.." rev-parse --show-toplevel)"
LIB="$REPO_ROOT/core-rules/hooks/lib/resource-signals.sh"
SESSION_START="$REPO_ROOT/core-rules/hooks/session-start.sh"

setup() {
  PROJ="$BATS_TEST_TMPDIR/project"
  mkdir -p "$PROJ"
  git -C "$PROJ" init -q -b main
  git -C "$PROJ" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init
  export TRELLIS_HOME="$BATS_TEST_TMPDIR/trellis-home"
  mkdir -p "$TRELLIS_HOME"
  unset TRELLIS_RUN_START_EPOCH TRELLIS_SPENT_USD TRELLIS_BUDGET_CEILING_USD \
    TRELLIS_QUOTA_REMAINING_PCT TRELLIS_LANE_AVAILABILITY_FILE TRELLIS_LONG_RUN
  export TRELLIS_RESOURCE_SIGNALS_NOW=1000000
}

run_lib() {
  run bash -c '. "$1"; shift; "$@"' _ "$LIB" "$@" "$PROJ"
}

@test "line carries all four values when every input is known" {
  export TRELLIS_RUN_START_EPOCH=995500 TRELLIS_SPENT_USD=340 \
    TRELLIS_BUDGET_CEILING_USD=1000 TRELLIS_QUOTA_REMAINING_PCT=63
  run_lib trellis_resource_signals_line
  [ "$status" -eq 0 ]
  [[ "$output" == *"elapsed=1h15m"* ]] || { echo "$output"; false; }
  [[ "$output" == *"budget=34% (340/1000 USD)"* ]] || { echo "$output"; false; }
  [[ "$output" == *"quota=63%"* ]] || { echo "$output"; false; }
  [[ "$output" =~ disk_free=[0-9]+\.[0-9]GB ]] || { echo "$output"; false; }
}

@test "unreadable quota is unknown, never a default number" {
  export TRELLIS_LANE_AVAILABILITY_FILE="$BATS_TEST_TMPDIR/no-such-snapshot.json"
  run_lib trellis_resource_signals_line
  [ "$status" -eq 0 ]
  [[ "$output" == *"quota=unknown"* ]] || { echo "$output"; false; }
  [[ "$output" == *"elapsed=unknown"* ]] || { echo "$output"; false; }
  [[ "$output" == *"budget=unknown"* ]] || { echo "$output"; false; }
}

# NOW is pinned at 1000000 = 1970-01-12T13:46:40Z in setup.
FRESH_AT="1970-01-12T13:46:40Z"

@test "quota comes from the lane snapshot minimum, retired lanes excluded" {
  cat > "$BATS_TEST_TMPDIR/lanes.json" <<JSON
{"fetchedAt":"$FRESH_AT","lanes":{"antigravity":{"remaining":0.01},"codex":{"remaining":0.02},"openai":{"remaining":0.03},"claude":{"remaining":0.5},"other":{"remaining":0.8}}}
JSON
  export TRELLIS_LANE_AVAILABILITY_FILE="$BATS_TEST_TMPDIR/lanes.json"
  run_lib trellis_resource_signals_line
  [[ "$output" == *"quota=50%"* ]] || { echo "$output"; false; }
}

@test "quota snapshot with fractional fetchedAt (producer format) parses as fresh" {
  # lane-freshness.py writes datetime.isoformat() microseconds; jq's
  # fromdateiso8601 rejects fractional seconds unless they are stripped.
  cat > "$BATS_TEST_TMPDIR/lanes.json" <<JSON
{"fetchedAt":"1970-01-12T13:46:40.657725Z","lanes":{"claude":{"remaining":0.5}}}
JSON
  export TRELLIS_LANE_AVAILABILITY_FILE="$BATS_TEST_TMPDIR/lanes.json"
  run_lib trellis_resource_signals_line
  [[ "$output" == *"quota=50%"* ]] || { echo "$output"; false; }
}

@test "stale, old or undated quota snapshots are unknown, never a number" {
  # Stale flag set (even with a fresh fetchedAt).
  cat > "$BATS_TEST_TMPDIR/lanes.json" <<JSON
{"fetchedAt":"$FRESH_AT","stale":true,"lanes":{"claude":{"remaining":0.5}}}
JSON
  export TRELLIS_LANE_AVAILABILITY_FILE="$BATS_TEST_TMPDIR/lanes.json"
  run_lib trellis_resource_signals_line
  [[ "$output" == *"quota=unknown"* ]] || { echo "stale flag: $output"; false; }
  # Fetched more than 90 minutes before NOW (=1000000): 994000 is 6000s old.
  cat > "$BATS_TEST_TMPDIR/lanes.json" <<'JSON'
{"fetchedAt":"1970-01-12T12:06:40Z","lanes":{"claude":{"remaining":0.5}}}
JSON
  run_lib trellis_resource_signals_line
  [[ "$output" == *"quota=unknown"* ]] || { echo "old snapshot: $output"; false; }
  # No fetchedAt at all: age cannot be proven, so unknown.
  cat > "$BATS_TEST_TMPDIR/lanes.json" <<'JSON'
{"lanes":{"claude":{"remaining":0.5}}}
JSON
  run_lib trellis_resource_signals_line
  [[ "$output" == *"quota=unknown"* ]] || { echo "undated: $output"; false; }
  # Unparsable fetchedAt.
  cat > "$BATS_TEST_TMPDIR/lanes.json" <<'JSON'
{"fetchedAt":"not-a-date","lanes":{"claude":{"remaining":0.5}}}
JSON
  run_lib trellis_resource_signals_line
  [[ "$output" == *"quota=unknown"* ]] || { echo "unparsable: $output"; false; }
}

@test "fallback ceiling is labelled default, declared ceilings are not" {
  run_lib trellis_resource_signals_line
  [[ "$output" == *"budget=unknown (ceiling 1000 USD default)"* ]] || { echo "$output"; false; }
  export TRELLIS_BUDGET_CEILING_USD=2500
  run_lib trellis_resource_signals_line
  [[ "$output" == *"budget=unknown (ceiling 2500 USD)"* ]] || { echo "$output"; false; }
  [[ "$output" != *"2500 USD default"* ]] || { echo "$output"; false; }
}

@test "run-state file written by begin_run feeds elapsed and budget after env is gone" {
  # Starter records the run (NOW pinned at 1000000 in setup).
  run bash -c '. "$1"; trellis_resource_signals_begin_run "$2" 900 1000' _ "$LIB" "$PROJ"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  local state_file
  state_file="$(bash -c '. "$1"; trellis_resource_signals_state_path "$2"' _ "$LIB" "$PROJ")"
  [ -f "$state_file" ] || { echo "no state file at $state_file"; false; }
  grep -q '"long_run": true' "$state_file" || { cat "$state_file"; false; }
  # A later process with no run env at all (the launcher's env -i shape)
  # loads the file and still reports elapsed/budget.
  run env -u TRELLIS_RUN_START_EPOCH -u TRELLIS_SPENT_USD -u TRELLIS_BUDGET_CEILING_USD -u TRELLIS_LONG_RUN \
    TRELLIS_HOME="$TRELLIS_HOME" TRELLIS_RESOURCE_SIGNALS_NOW=1003600 \
    bash -c '. "$1"; trellis_resource_signals_load_state "$2"; trellis_resource_signals_line "$2"' _ "$LIB" "$PROJ"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"elapsed=1h00m"* ]] || { echo "$output"; false; }
  [[ "$output" == *"budget=90% (900/1000 USD)"* ]] || { echo "$output"; false; }
  run env TRELLIS_HOME="$TRELLIS_HOME" bash -c '. "$1"; trellis_resource_signals_load_state "$2"; printf "%s" "${TRELLIS_LONG_RUN:-}"' _ "$LIB" "$PROJ"
  [ "$output" = "1" ] || { echo "long_run from state: $output"; false; }
  # end_run clears it: a fresh load then finds no start epoch.
  run bash -c '. "$1"; trellis_resource_signals_end_run "$2"' _ "$LIB" "$PROJ"
  [ ! -e "$state_file" ] || { echo "state file survived end_run"; false; }
}

@test "run-state older than 12 hours expires at load and is removed" {
  run bash -c '. "$1"; trellis_resource_signals_begin_run "$2" 900 1000' _ "$LIB" "$PROJ"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  local state_file
  state_file="$(bash -c '. "$1"; trellis_resource_signals_state_path "$2"' _ "$LIB" "$PROJ")"
  # Boundary: exactly 12h old still loads ("older than" is strict).
  run env -u TRELLIS_LONG_RUN -u TRELLIS_RUN_START_EPOCH TRELLIS_HOME="$TRELLIS_HOME" \
    TRELLIS_RESOURCE_SIGNALS_NOW=1043200 \
    bash -c '. "$1"; trellis_resource_signals_load_state "$2"; printf "%s" "${TRELLIS_LONG_RUN:-}"' _ "$LIB" "$PROJ"
  [ "$output" = "1" ] || { echo "12h boundary should load: $output"; false; }
  [ -f "$state_file" ] || { echo "boundary load removed the state file"; false; }
  # One second past 12h: expired — no long-run, file removed, and
  # session-start stays silent instead of pinning the project forever.
  run env -u TRELLIS_LONG_RUN -u TRELLIS_RUN_START_EPOCH TRELLIS_HOME="$TRELLIS_HOME" \
    TRELLIS_RESOURCE_SIGNALS_NOW=1043201 \
    bash -c '. "$1"; trellis_resource_signals_load_state "$2"; printf "long=%s start=%s" "${TRELLIS_LONG_RUN:-}" "${TRELLIS_RUN_START_EPOCH:-}"' _ "$LIB" "$PROJ"
  [ "$output" = "long= start=" ] || { echo "expired state loaded: $output"; false; }
  [ ! -e "$state_file" ] || { echo "expired state file not removed"; false; }
}

@test "a recent update_run keeps a long run alive past 12h from its start" {
  run bash -c '. "$1"; trellis_resource_signals_begin_run "$2" 100 1000' _ "$LIB" "$PROJ"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  # Refresh spend at +40000s (within 12h of start): updated_epoch moves.
  run env TRELLIS_HOME="$TRELLIS_HOME" TRELLIS_RESOURCE_SIGNALS_NOW=1040000 \
    bash -c '. "$1"; trellis_resource_signals_update_run "$2" 200' _ "$LIB" "$PROJ"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  # At +80000s the start is >12h old but the last activity is not.
  run env -u TRELLIS_LONG_RUN -u TRELLIS_RUN_START_EPOCH -u TRELLIS_SPENT_USD TRELLIS_HOME="$TRELLIS_HOME" \
    TRELLIS_RESOURCE_SIGNALS_NOW=1080000 \
    bash -c '. "$1"; trellis_resource_signals_load_state "$2"; trellis_resource_signals_line "$2"' _ "$LIB" "$PROJ"
  [[ "$output" == *"elapsed=22h13m"* ]] || { echo "$output"; false; }
  [[ "$output" == *"budget=20% (200/1000 USD)"* ]] || { echo "$output"; false; }
}

@test "maybe prints nothing when no threshold trips" {
  export TRELLIS_RUN_START_EPOCH=999940 TRELLIS_SPENT_USD=100 \
    TRELLIS_BUDGET_CEILING_USD=1000 TRELLIS_QUOTA_REMAINING_PCT=90
  # Disk is the only input not forced here; skip if this volume is near-full.
  local free_gb
  free_gb="$(df -Pk "$PROJ" | awk 'NR==2 {print $4 / 1048576}')"
  if awk -v f="$free_gb" 'BEGIN { exit !(f < 25) }'; then skip "volume too full for a no-trip fixture"; fi
  run bash -c '. "$1"; trellis_resource_signals_maybe "$2"; echo "rc=$?"' _ "$LIB" "$PROJ"
  [ "$output" = "rc=1" ] || { echo "$output"; false; }
}

@test "maybe prints on elapsed, budget, quota and disk threshold trips" {
  export TRELLIS_RUN_START_EPOCH=992799 TRELLIS_QUOTA_REMAINING_PCT=90
  run_lib trellis_resource_signals_maybe
  [[ "$output" == *"Resource signals:"* ]] || { echo "elapsed trip: $output"; false; }

  export TRELLIS_RUN_START_EPOCH=999940 TRELLIS_SPENT_USD=900 TRELLIS_BUDGET_CEILING_USD=1000
  run_lib trellis_resource_signals_maybe
  [[ "$output" == *"budget=90%"* ]] || { echo "budget trip: $output"; false; }

  export TRELLIS_SPENT_USD=10 TRELLIS_QUOTA_REMAINING_PCT=10
  run_lib trellis_resource_signals_maybe
  [[ "$output" == *"quota=10%"* ]] || { echo "quota trip: $output"; false; }

  mkdir -p "$BATS_TEST_TMPDIR/bin"
  cat > "$BATS_TEST_TMPDIR/bin/df" <<'SH'
#!/bin/sh
printf 'Filesystem 1K-blocks Used Available Use%% Mounted on\n/dev/fake 100000000 1 1048576 1%% /\n'
SH
  chmod +x "$BATS_TEST_TMPDIR/bin/df"
  export TRELLIS_QUOTA_REMAINING_PCT=90 PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  run_lib trellis_resource_signals_maybe
  [[ "$output" == *"disk_free=1.0GB"* ]] || { echo "disk trip: $output"; false; }
}

@test "session-start prints signals for a long run and stays silent otherwise" {
  export TRELLIS_RUN_START_EPOCH=999940 TRELLIS_QUOTA_REMAINING_PCT=90 TRELLIS_SPENT_USD=10
  # A full host volume (under 20 GB free) is itself a trip; pin free disk at
  # 100 GB so "silent otherwise" depends only on the run mode.
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  cat > "$BATS_TEST_TMPDIR/bin/df" <<'SH'
#!/bin/sh
printf 'Filesystem 1K-blocks Used Available Use%% Mounted on\n/dev/fake 209715200 1 104857600 1%% /\n'
SH
  chmod +x "$BATS_TEST_TMPDIR/bin/df"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  local out
  out="$(printf '%s' '{"source":"startup"}' | CLAUDE_PROJECT_DIR="$PROJ" bash "$SESSION_START" | jq -r '.hookSpecificOutput.additionalContext // ""')"
  [[ "$out" != *"Resource signals:"* ]] || { echo "$out"; false; }

  out="$(printf '%s' '{"source":"startup"}' | CLAUDE_PROJECT_DIR="$PROJ" TRELLIS_LONG_RUN=1 bash "$SESSION_START" | jq -r '.hookSpecificOutput.additionalContext // ""')"
  [[ "$out" == *"Resource signals: elapsed=1m00s"* ]] || { echo "$out"; false; }
  [[ "$out" == *"quota=90%"* ]] || { echo "$out"; false; }
}
