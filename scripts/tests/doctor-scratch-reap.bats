#!/usr/bin/env bats
# Owner rule 2026-12-07: doctor runs ~/scratch/reap.sh in its dry-run mode and
# reports the list as a WARN. It never passes --apply, and a missing reap.sh is
# a quiet skip. The fake reap.sh records its arguments so a test can prove no
# --apply was ever passed.

REPO_ROOT="$(CDPATH= cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
HEALTH_CHECKS="$REPO_ROOT/scripts/lib/health-checks.sh"
DOCTOR="$REPO_ROOT/scripts/doctor.sh"
load helpers/release-fixture
load helpers/t25-portable

setup() {
  FAKE_HOME="$BATS_TEST_TMPDIR/home"
  mkdir -p "$FAKE_HOME/scratch"
  chmod 755 "$FAKE_HOME/scratch"
}

teardown() {
  [ -z "${T25_SANDBOX:-}" ] || t25_teardown_sandbox
}

# fake_reap HOME BODY: a reap.sh that logs its arguments, then runs BODY.
fake_reap() {
  mkdir -p "$1/scratch"
  chmod 755 "$1/scratch"
  cat > "$1/scratch/reap.sh" <<EOF
#!/bin/bash
printf 'args=[%s]\n' "\$*" >> "$1/reap-calls.log"
$2
EOF
  chmod 755 "$1/scratch/reap.sh"
}

scratch_reap() {
  run env -i HOME="$FAKE_HOME" PATH=/usr/bin:/bin /bin/bash --noprofile --norc -c \
    '. "$1"; hc_scratch_reap "$2"' _ "$HEALTH_CHECKS" "$FAKE_HOME"
}

no_row() {
  [ "$status" -eq 0 ] || { echo "expected no row (0), got $status: $output"; false; }
  [ -z "$output" ] || { echo "expected no row: $output"; false; }
}

@test "the dry-run list is a WARN naming every entry, and --apply is never passed" {
  fake_reap "$FAKE_HOME" 'echo "would reap old-a (1.2M)"; echo "would reap old-b (4K)"'
  scratch_reap
  [ "$status" -eq 2 ] || { echo "expected WARN (2), got $status: $output"; false; }
  [[ "$output" == 'scratch reap: 2 idle ~/scratch entries without .keep — would reap old-a (1.2M); would reap old-b (4K) — '* ]] || { echo "$output"; false; }
  [[ "$output" == *'doctor never applies it'* ]] || false
  [ "$(cat "$FAKE_HOME/reap-calls.log")" = 'args=[]' ] || { cat "$FAKE_HOME/reap-calls.log"; false; }
}

@test "an empty list prints no row" {
  fake_reap "$FAKE_HOME" ':'
  scratch_reap
  no_row
  [ -s "$FAKE_HOME/reap-calls.log" ] || { echo "reap.sh was not run"; false; }
}

@test "no reap.sh is a quiet skip" {
  scratch_reap
  no_row
}

@test "a symlinked reap.sh is never run" {
  fake_reap "$BATS_TEST_TMPDIR/elsewhere" 'echo "would reap x (1K)"'
  ln -s "$BATS_TEST_TMPDIR/elsewhere/scratch/reap.sh" "$FAKE_HOME/scratch/reap.sh"
  scratch_reap
  no_row
  [ ! -e "$BATS_TEST_TMPDIR/elsewhere/reap-calls.log" ] || false
}

@test "a group- or world-writable reap.sh is never run and warns" {
  fake_reap "$FAKE_HOME" 'echo "would reap x (1K)"'
  chmod 777 "$FAKE_HOME/scratch/reap.sh"
  scratch_reap
  [ "$status" -eq 2 ] || { echo "expected WARN (2), got $status: $output"; false; }
  [[ "$output" == *'reap.sh not run'* ]] || { echo "$output"; false; }
  [ ! -e "$FAKE_HOME/reap-calls.log" ] || false
  chmod 755 "$FAKE_HOME/scratch/reap.sh"
  chmod 777 "$FAKE_HOME/scratch"
  scratch_reap
  [[ "$output" == *'reap.sh not run'* ]] || { echo "$output"; false; }
  [ ! -e "$FAKE_HOME/reap-calls.log" ] || false
}

@test "a failing reap.sh is a WARN with its exit status" {
  fake_reap "$FAKE_HOME" 'exit 3'
  scratch_reap
  [ "$status" -eq 2 ] || { echo "expected WARN (2), got $status: $output"; false; }
  [[ "$output" == *'reap.sh (dry run) exited 3'* ]] || { echo "$output"; false; }
}

@test "the portable doctor reports the reap list under local machine state" {
  t25_setup_attachment_fixture
  fake_reap "$T25_USER_HOME" 'echo "would reap stale-topic (8K)"'
  run t25_attachment_env bash "$DOCTOR" --home "$T25_TRELLIS_HOME"
  t25_contains "$output" 'scratch reap: 1 idle ~/scratch entry without .keep — would reap stale-topic (8K)'
  [ "$(cat "$T25_USER_HOME/reap-calls.log")" = 'args=[]' ] || { cat "$T25_USER_HOME/reap-calls.log"; false; }
}

@test "a reap.sh whose children outlive the time limit is stopped with its whole process group" {
  # The child sleep keeps stdout open after bash itself is gone; a plain alarm
  # on bash would leave doctor blocked on the pipe until the child exits.
  fake_reap "$FAKE_HOME" "sleep 30 & echo \$! > '$FAKE_HOME/child.pid'; wait"
  local start=$SECONDS
  run env -i HOME="$FAKE_HOME" PATH=/usr/bin:/bin /bin/bash --noprofile --norc -c \
    '. "$1"; hc_scratch_reap "$2" 1' _ "$HEALTH_CHECKS" "$FAKE_HOME"
  local took=$((SECONDS - start))
  [ "$status" -eq 2 ] || { echo "expected WARN (2), got $status: $output"; false; }
  [[ "$output" == *'did not finish in 1 s and was stopped'* ]] || { echo "$output"; false; }
  [ "$took" -lt 10 ] || { echo "hung for $took s"; false; }
  ! kill -0 "$(cat "$FAKE_HOME/child.pid")" 2>/dev/null || { echo "reap.sh child survived"; false; }
}

@test "a background child left by a finished reap.sh cannot hold the row open" {
  fake_reap "$FAKE_HOME" "sleep 30 & echo \$! > '$FAKE_HOME/child.pid'; echo 'would reap old-c (2K)'"
  local start=$SECONDS
  scratch_reap
  local took=$((SECONDS - start))
  [ "$status" -eq 2 ] || { echo "expected WARN (2), got $status: $output"; false; }
  [[ "$output" == *'would reap old-c (2K)'* ]] || { echo "$output"; false; }
  [ "$took" -lt 10 ] || { echo "hung for $took s"; false; }
  ! kill -0 "$(cat "$FAKE_HOME/child.pid")" 2>/dev/null || { echo "reap.sh child survived"; false; }
}
