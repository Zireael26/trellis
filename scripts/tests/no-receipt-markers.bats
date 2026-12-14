#!/usr/bin/env bats
# The grep guard that replaced the deleted inert-marker tests: once no
# code reads the retired receipt grammar, this sweep over the payload
# trees is the test. It runs the same 1.6.2 RZ pattern (case-insensitive)
# over core-rules, the native hook sources and scripts, with only the
# anchored historical-record exclusion the payload acceptance allows
# (core-rules/evals), plus the recorded qualification fixtures, whose
# hash-bound runtime input lists name the old Follow-ups reference file and
# never ship (scripts/tests is outside the payload). Marker words are built
# by concatenation so this guard file itself carries no marker text and
# needs no allowlist entry.

REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"

PATTERN='dod''-receipt|dod'' receipt|follow''-ups:|<!-- follow''-ups|follow''-ups -->|follow''-ups.{0,3} (prose )?block|references/follow''-ups'

@test "no receipt markers in core-rules, native sources or scripts" {
  # git grep exits 1 when nothing matches; any hit (exit 0) or usage
  # error fails here, and the hit lines print as the failure output.
  run git -C "$REPO_ROOT" grep -n -I -i -E "$PATTERN" -- \
    core-rules native/trellis-hooks/src scripts ':!core-rules/evals' ':!scripts/tests/fixtures/qualification'
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}
