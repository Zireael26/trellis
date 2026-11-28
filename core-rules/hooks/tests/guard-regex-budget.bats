#!/usr/bin/env bats
# Generated ERE, dense-quote full-guard, and Bash 3.2 chunked-escape budgets;
# all command-shaped inputs are inert data. The timed test is distinct from
# the non-timed harness self-test.
load helpers

setup() {
  local tmp
  tmp="$(cd "$BATS_TEST_TMPDIR" && pwd -P)"
  umask 077
  export HOME="$tmp/home" TRELLIS_HOME="$tmp/trellis" TMPDIR="$tmp/tmp" BATS_TMPDIR="$tmp/bats"
  mkdir -p "$HOME" "$TRELLIS_HOME" "$TMPDIR" "$BATS_TMPDIR"
}

@test "regex budget: non-timed inventory, dense fixtures, and watchdog self-tests" {
  run python3 -I -B "$HOOKS_DIR/tests/guard-regex-budget.py" --self-test
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "regex budget: every ERE, dense-quote full-guard p95, and chunked escape stay under budget on Bash 3.2" {
  run python3 -I -B "$HOOKS_DIR/tests/guard-regex-budget.py" --timed
  echo "$output"
  if [ "$status" -eq 77 ]; then
    skip "non-macOS without explicit GUARD_REGEX_BASH3"
  fi
  if [ "$status" -eq 75 ]; then
    echo "INCONCLUSIVE: load did not permit the next timed attempt"
    return 1
  fi
  [ "$status" -eq 0 ]
}
