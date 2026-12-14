#!/usr/bin/env bats
# Spec 087 W11/T38 (fix round 2): scripts/run-state.sh is the writer the
# loop/orchestrate starter calls before launching a run's session. begin
# must feed session-start (first session included) through the run-state
# file; end must clear it. Inverting either (begin writes nothing / end
# keeps the file) fails these cases.

bats_require_minimum_version 1.5.0

REPO_ROOT="$(git -C "$BATS_TEST_DIRNAME/../.." rev-parse --show-toplevel)"
RUN_STATE="$REPO_ROOT/scripts/run-state.sh"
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

@test "run-state begin before launch gives the first session-start the signal line" {
  run bash "$RUN_STATE" begin "$PROJ" 900 1000
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  local state_file="$output"
  [ -f "$state_file" ] || { echo "begin printed no state file: $output"; false; }
  grep -q '"long_run": true' "$state_file" || { cat "$state_file"; false; }
  # The first session of the run, launched after begin with no run env at
  # all (the launcher's env -i shape), already carries the start line.
  local out
  out="$(printf '%s' '{"source":"startup"}' | env -u TRELLIS_LONG_RUN -u TRELLIS_RUN_START_EPOCH \
    -u TRELLIS_SPENT_USD -u TRELLIS_BUDGET_CEILING_USD \
    TRELLIS_HOME="$TRELLIS_HOME" TRELLIS_RESOURCE_SIGNALS_NOW=1003600 \
    CLAUDE_PROJECT_DIR="$PROJ" bash "$SESSION_START" | jq -r '.hookSpecificOutput.additionalContext // ""')"
  [[ "$out" == *"Resource signals: elapsed=1h00m"* ]] || { echo "$out"; false; }
  [[ "$out" == *"budget=90% (900/1000 USD)"* ]] || { echo "$out"; false; }
}

@test "run-state end clears the file so later sessions are not pinned in long-run mode" {
  run bash "$RUN_STATE" begin "$PROJ" 900 1000
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  local state_file="$output"
  run bash "$RUN_STATE" end "$PROJ"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ ! -e "$state_file" ] || { echo "state file survived end: $state_file"; false; }
  # A full host volume (under 20 GB free) is itself a trip; pin free disk at
  # 100 GB so the silence below depends only on the cleared run state.
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  cat > "$BATS_TEST_TMPDIR/bin/df" <<'SH'
#!/bin/sh
printf 'Filesystem 1K-blocks Used Available Use%% Mounted on\n/dev/fake 209715200 1 104857600 1%% /\n'
SH
  chmod +x "$BATS_TEST_TMPDIR/bin/df"
  local out
  out="$(printf '%s' '{"source":"startup"}' | env -u TRELLIS_LONG_RUN -u TRELLIS_RUN_START_EPOCH \
    TRELLIS_HOME="$TRELLIS_HOME" TRELLIS_RESOURCE_SIGNALS_NOW=1003600 PATH="$BATS_TEST_TMPDIR/bin:$PATH" \
    CLAUDE_PROJECT_DIR="$PROJ" bash "$SESSION_START" | jq -r '.hookSpecificOutput.additionalContext // ""')"
  [[ "$out" != *"Resource signals:"* ]] || { echo "$out"; false; }
  # end is idempotent, and begin works again afterwards.
  run bash "$RUN_STATE" end "$PROJ"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run bash "$RUN_STATE" begin "$PROJ"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -f "$output" ]
}

@test "run-state rejects a missing command and a non-directory project" {
  run bash "$RUN_STATE"
  [ "$status" -ne 0 ]
  run bash "$RUN_STATE" frobnicate "$PROJ"
  [ "$status" -ne 0 ]
  run bash "$RUN_STATE" begin "$BATS_TEST_TMPDIR/no-such-dir"
  [ "$status" -ne 0 ]
  run bash "$RUN_STATE" begin
  [ "$status" -ne 0 ]
}
