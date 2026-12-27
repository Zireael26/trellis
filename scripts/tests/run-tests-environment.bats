#!/usr/bin/env bats
# A stage must not see Trellis variables of whoever started the runner. The
# pre-push hook exports TRELLIS_ROOT, and two config-load.bats cases passed from
# a shell and failed from the hook because of it (2026-12-24).

REPO_ROOT="$(CDPATH='' cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"

setup() {
  export HOME="$BATS_TEST_TMPDIR/home" TRELLIS_HOME="$BATS_TEST_TMPDIR/trellis-home"
  mkdir -p "$HOME" "$TRELLIS_HOME" "$BATS_TEST_TMPDIR/checkout"
  HARNESS="$BATS_TEST_TMPDIR/runner-tail.sh"
  # No `set -u`: a runner variable this stub does not know must not hide the scrub.
  cat > "$HARNESS" <<'SH'
set -o pipefail
ROOT="$1"
STAGE_ORDINAL=1 STAGE_ASSIGNMENTS=(0 1) STAGE_NAMES=(none fixture)
LIST=0 PLAN=0 QUICK=1 NATIVE_CARGO_ONLY=0 FAILED=0 FAILED_STAGES=()
SCOPE=local SHARD_INDEX=1 SHARD_TOTAL=1 RAN=1 SKIPPED=0
run_registered_stage() { /usr/bin/env > "$STAGE_ENV"; }
SH
  # The real scrub, its real call site and everything the runner does after it.
  awk '/^scrub_stage_environment\(\) \{/ { found = 1 }
       found { print }
       END { exit !found }' "$REPO_ROOT/scripts/run-tests.sh" >> "$HARNESS"
}

stage_env() {
  STAGE_ENV="$BATS_TEST_TMPDIR/stage-env"
  # env -i: the caller's own environment holds credentials, and a failing case
  # prints what the stage saw.
  run env -i PATH="$PATH" HOME="$HOME" TMPDIR="$BATS_TEST_TMPDIR" TRELLIS_HOME="$TRELLIS_HOME" STAGE_ENV="$STAGE_ENV" "$@" \
    TRELLIS_TEST_TSV="$BATS_TEST_TMPDIR/receipt.tsv" bash "$HARNESS" "$BATS_TEST_TMPDIR/checkout"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ -s "$STAGE_ENV" ] || { echo "the stage never ran"; return 1; }
}

@test "a stage sees no TRELLIS_ or loader variable the runner did not hand it" {
  stage_env TRELLIS_ROOT=/leak TRELLIS_SOURCE_ROOT=/leak TRELLIS_CONFIG=/leak TRELLIS_FLEET=leak \
    TRELLIS_ALLOW_MAIN_PUSH=1 TRELLIS_HEAVY_FD=9 TRELLIS_LOCAL_GATE_DEADLINE=1 TRELLIS_INVENTED_LATER=1 \
    PROJECTS_ROOT=/leak SHARED_INFRA_ROOT=/leak SHARED_INFRA_ROOT_AVAILABLE=1 USER_HOME=/leak SYMLINK_STYLE=leak \
    TRELLIS_PYTHON=/kept TRELLIS_GATE_RUN_ID=kept TRELLIS_GATE_STATE_DIR=/kept TRELLIS_SLOW_TESTS=1 \
    TRELLIS_REQUIRE_AJV=1 TRELLIS_TEST_GIT_FENCE_ROOT=/kept
  run bash -c 'cut -d= -f1 "$1" | grep -E "^(TRELLIS_|PROJECTS_ROOT|SHARED_INFRA|USER_HOME|SYMLINK_STYLE)" | grep -vxE "$2" | sort' _ "$STAGE_ENV" \
    'TRELLIS_(HOME|PYTHON|ATTACH_POSTJOB|GATE_RUN_ID|GATE_STATE_DIR|SLOW_TESTS|REQUIRE_AJV|CONFORMANCE_TEST_ROOT|T9_TEST_ROOT|TEST_GIT_FENCE_ROOT|TEST_REAL_(GIT|MKTEMP|PYTHON))'
  [ -z "$output" ] || { printf 'leaked into the stage:\n%s\n' "$output"; false; }
}

@test "a stage keeps the runner's own values and the documented switches" {
  stage_env TRELLIS_PYTHON=/kept/python3 TRELLIS_GATE_RUN_ID=token TRELLIS_GATE_STATE_DIR=/kept/state \
    TRELLIS_SLOW_TESTS=1 TRELLIS_REQUIRE_AJV=1 TRELLIS_ATTACH_POSTJOB=off TRELLIS_TEST_GIT_FENCE_ROOT=/kept/fence
  local want
  for want in "TRELLIS_HOME=$TRELLIS_HOME" TRELLIS_PYTHON=/kept/python3 TRELLIS_GATE_RUN_ID=token \
    TRELLIS_GATE_STATE_DIR=/kept/state TRELLIS_SLOW_TESTS=1 TRELLIS_REQUIRE_AJV=1 TRELLIS_ATTACH_POSTJOB=off \
    TRELLIS_TEST_GIT_FENCE_ROOT=/kept/fence; do
    grep -qxF "$want" "$STAGE_ENV" || { echo "missing: $want"; cat "$STAGE_ENV"; false; }
  done
}
