#!/usr/bin/env bats
# scripts/load-gate.sh: a job is admitted only while the 1-minute load is under
# the limit, its project is not on hold, and no other priority job waits.
# Hermetic: the state dir is a sandbox path and the load average is read from a
# sandbox file (honoured only with TRELLIS_LOAD_GATE_TEST=1).

REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"

setup() {
  SANDBOX="$(mktemp -d "$BATS_TEST_TMPDIR/load-gate.XXXXXX")"
  SANDBOX="$(cd "$SANDBOX" && pwd -P)"
  export HOME="$SANDBOX/home" TRELLIS_HOME="$SANDBOX/trellis-home"
  export TRELLIS_LOAD_GATE_TEST=1 TRELLIS_LOAD_GATE_TEST_POLL=0.1
  export TRELLIS_LOAD_GATE_TEST_LOADAVG="$SANDBOX/loadavg"
  unset TRELLIS_LOAD_GATE_DIR TRELLIS_LOAD_MAX
  DIR="$TRELLIS_HOME/locks/load-gate"
  mkdir -p "$HOME" "$DIR"
  GATE="$REPO_ROOT/scripts/load-gate.sh"
  printf '4\n' > "$DIR/load-max"
  printf '0\n' > "$DIR/settle"
  printf '1.00\n' > "$SANDBOX/loadavg"
  PIDS=()
}

teardown() {
  local pid
  for pid in ${PIDS[@]+"${PIDS[@]}"}; do
    kill -TERM "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  rm -rf "$SANDBOX"
}

@test "under the limit the command runs and its status is returned" {
  run "$GATE" --project alpha -- sh -c 'exit 7'
  [ "$status" -eq 7 ] || false
  [[ "$output" == *"admitted alpha"* ]] || false
}

@test "at or above the limit the command waits and does not run" {
  printf '4.00\n' > "$SANDBOX/loadavg"
  run "$GATE" --project alpha --timeout 1 -- touch "$SANDBOX/ran"
  [ "$status" -eq 75 ] || false
  [ ! -e "$SANDBOX/ran" ] || false
  [[ "$output" == *"load 4.00 is at or above 4"* ]] || false
}

@test "a waiting job starts once the load drops" {
  printf '9.00\n' > "$SANDBOX/loadavg"
  "$GATE" --project alpha -- touch "$SANDBOX/ran" 3>&- 2>/dev/null &
  PIDS+=("$!")
  sleep 0.5
  [ ! -e "$SANDBOX/ran" ] || false
  printf '0.50\n' > "$SANDBOX/loadavg"
  local i
  for i in $(seq 1 100); do [ -e "$SANDBOX/ran" ] && break; sleep 0.05; done
  [ -e "$SANDBOX/ran" ] || false
}

@test "--max-load and TRELLIS_LOAD_MAX can lower the limit but never raise it" {
  printf '2.00\n' > "$SANDBOX/loadavg"
  run "$GATE" --project alpha --max-load 1.5 --timeout 1 -- touch "$SANDBOX/ran"
  [ "$status" -eq 75 ] || false
  printf '6.00\n' > "$SANDBOX/loadavg"
  run "$GATE" --project alpha --max-load 10 --timeout 1 -- touch "$SANDBOX/ran"
  [ "$status" -eq 75 ] || false
  [[ "$output" == *"above the machine limit 4; using 4"* ]] || false
  TRELLIS_LOAD_MAX=100 run "$GATE" --project alpha --timeout 1 -- touch "$SANDBOX/ran"
  [ "$status" -eq 75 ] || false
  [ ! -e "$SANDBOX/ran" ] || false
}

@test "without a load-max file the limit is the CPU count" {
  rm -f "$DIR/load-max"
  local cpus
  cpus="$(getconf _NPROCESSORS_ONLN)"
  printf '%s\n' "$cpus" > "$SANDBOX/loadavg"
  run "$GATE" --project alpha --timeout 1 -- touch "$SANDBOX/ran"
  [ "$status" -eq 75 ] || false
  printf '%s\n' "$(( cpus - 1 )).5" > "$SANDBOX/loadavg"
  run "$GATE" --project alpha --timeout 1 -- touch "$SANDBOX/ran"
  [ "$status" -eq 0 ] || false
}

@test "a held project waits while other projects run, until it is released" {
  run "$GATE" --hold alpha --reason 'demo week'
  [ "$status" -eq 0 ] || false
  run "$GATE" --project alpha --timeout 1 -- touch "$SANDBOX/alpha-ran"
  [ "$status" -eq 75 ] || false
  [[ "$output" == *"project alpha is on hold: demo week"* ]] || false
  [ ! -e "$SANDBOX/alpha-ran" ] || false
  run "$GATE" --project beta --timeout 1 -- touch "$SANDBOX/beta-ran"
  [ "$status" -eq 0 ] || false
  run "$GATE" --release alpha
  run "$GATE" --project alpha --timeout 1 -- touch "$SANDBOX/alpha-ran"
  [ "$status" -eq 0 ] || false
  [ -e "$SANDBOX/alpha-ran" ] || false
}

@test "others yield while the priority label is waiting, not after it has gone" {
  "$GATE" --priority urgent
  # A live waiter for the priority label.
  sleep 30 3>&- &
  PIDS+=("$!")
  : > "$DIR/waiting/urgent.$!"
  run "$GATE" --project alpha --timeout 1 -- touch "$SANDBOX/ran"
  [ "$status" -eq 75 ] || false
  [[ "$output" == *"priority job urgent is waiting"* ]] || false
  run "$GATE" --project alpha --label urgent --timeout 1 -- touch "$SANDBOX/urgent-ran"
  [ "$status" -eq 0 ] || false
  # The waiter dies: its marker no longer blocks anyone and is removed.
  kill -TERM "${PIDS[0]}"
  wait "${PIDS[0]}" 2>/dev/null || true
  run "$GATE" --project alpha --timeout 1 -- touch "$SANDBOX/ran"
  [ "$status" -eq 0 ] || false
  [ -z "$(ls "$DIR/waiting")" ] || false
}

@test "admissions are spaced by the settle gap" {
  printf '30\n' > "$DIR/settle"
  date +%s > "$DIR/last-admit"
  run "$GATE" --project alpha --timeout 1 -- touch "$SANDBOX/ran"
  [ "$status" -eq 75 ] || false
  [[ "$output" == *"admitted less than 30 s ago"* ]] || false
  printf '%s\n' "$(( $(date +%s) - 31 ))" > "$DIR/last-admit"
  run "$GATE" --project alpha --timeout 1 -- touch "$SANDBOX/ran"
  [ "$status" -eq 0 ] || false
}

# hold_admit_lock: a process that holds the admission flock until $SANDBOX/release exists.
hold_admit_lock() {
  perl -e 'use Fcntl qw(:flock); open(my $f, ">>", $ARGV[0]) or die; flock($f, LOCK_EX) or die;
           open(my $r, ">", $ARGV[1]) or die; close $r; select(undef, undef, undef, 0.05) until -e $ARGV[2];' \
    "$DIR/admit.flock" "$SANDBOX/locked" "$SANDBOX/release" 3>&- &
  PIDS+=("$!")
  local i
  for i in $(seq 1 200); do [ -e "$SANDBOX/locked" ] && return 0; sleep 0.05; done
  return 1
}

@test "an ownerless admit.lock from an interrupted admission stalls nobody" {
  # The old mkdir lock: a kill between mkdir and the pid write left this behind.
  mkdir "$DIR/admit.lock"
  run "$GATE" --project alpha --timeout 2 -- touch "$SANDBOX/ran"
  [ "$status" -eq 0 ] || false
}

@test "a busy admission lock is a named wait reason, and it dies with its holder" {
  hold_admit_lock
  run "$GATE" --project alpha --timeout 1 -- touch "$SANDBOX/ran"
  [ "$status" -eq 75 ] || false
  [[ "$output" == *"gave up after 1 s: another job is being admitted"* ]] || false
  [ ! -e "$SANDBOX/ran" ] || false
  "$GATE" --project alpha -- touch "$SANDBOX/ran" 3>&- 2>/dev/null &
  PIDS+=("$!")
  sleep 0.5
  [ ! -e "$SANDBOX/ran" ] || false
  kill -KILL "${PIDS[0]}"
  local i
  for i in $(seq 1 200); do [ -e "$SANDBOX/ran" ] && break; sleep 0.05; done
  [ -e "$SANDBOX/ran" ] || false
}

@test "a label that only starts with the priority label is not the priority job" {
  "$GATE" --priority foo 2>/dev/null
  run "$GATE" --project alpha --label foo.bar --timeout 1 -- touch "$SANDBOX/ran"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  # A live foo.bar waiter does not make other jobs yield either.
  sleep 30 3>&- &
  PIDS+=("$!")
  printf 'alpha\n' > "$DIR/waiting/foo.bar.$!"
  run "$GATE" --project beta --timeout 1 -- touch "$SANDBOX/beta-ran"
  [ "$status" -eq 0 ] || false
  [ -e "$DIR/waiting/foo.bar.${PIDS[0]}" ] || false
}

@test "a priority job whose project is on hold does not make others wait" {
  "$GATE" --priority urgent 2>/dev/null
  "$GATE" --hold alpha 2>/dev/null
  "$GATE" --project alpha --label urgent -- touch "$SANDBOX/urgent-ran" 3>&- 2>/dev/null &
  PIDS+=("$!")
  local i
  for i in $(seq 1 100); do [ -n "$(ls "$DIR/waiting")" ] && break; sleep 0.05; done
  run "$GATE" --project beta --timeout 1 -- touch "$SANDBOX/beta-ran"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ ! -e "$SANDBOX/urgent-ran" ] || false
  # Released, the priority job goes again first.
  "$GATE" --release alpha 2>/dev/null
  for i in $(seq 1 100); do [ -e "$SANDBOX/urgent-ran" ] && break; sleep 0.05; done
  [ -e "$SANDBOX/urgent-ran" ] || false
}

@test "a malformed priority file exits 78" {
  printf '*\n' > "$DIR/priority"
  run "$GATE" --project alpha --timeout 1 -- touch "$SANDBOX/ran"
  [ "$status" -eq 78 ] || false
  [[ "$output" == *"must hold one label"* ]] || false
  [ ! -e "$SANDBOX/ran" ] || false
}

@test "--timeout is not overshot by a long poll" {
  export TRELLIS_LOAD_GATE_TEST_POLL=10
  printf '9.00\n' > "$SANDBOX/loadavg"
  SECONDS=0
  run "$GATE" --project alpha --timeout 1 -- touch "$SANDBOX/ran"
  [ "$status" -eq 75 ] || false
  [ "$SECONDS" -lt 5 ] || { echo "took $SECONDS s"; false; }
  # A load that drops during the wait is not admitted a poll after the deadline.
  ( sleep 1; printf '0.50\n' > "$SANDBOX/loadavg" ) 3>&- &
  SECONDS=0
  run "$GATE" --project alpha --timeout 2 -- touch "$SANDBOX/ran"
  [ "$SECONDS" -lt 5 ] || { echo "took $SECONDS s"; false; }
}

@test "a corrupt last-admit costs one settle gap, a future one does not block until the clock catches up" {
  printf '30\n' > "$DIR/settle"
  printf 'garbage\n' > "$DIR/last-admit"
  run "$GATE" --project alpha --timeout 1 -- touch "$SANDBOX/ran"
  [ "$status" -eq 75 ] || false
  [[ "$output" == *"admitted less than 30 s ago"* ]] || false
  [[ "$(cat "$DIR/last-admit")" =~ ^[0-9]+$ ]] || false
  printf '2\n' > "$DIR/settle"
  printf '%s\n' "$(( $(date +%s) + 3600 ))" > "$DIR/last-admit"
  run "$GATE" --project alpha --timeout 8 -- touch "$SANDBOX/ran"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "an unreadable load average keeps the job waiting, with the reason" {
  printf 'n/a\n' > "$SANDBOX/loadavg"
  run "$GATE" --project alpha --timeout 1 -- touch "$SANDBOX/ran"
  [ "$status" -eq 75 ] || false
  [[ "$output" == *"the load average is unreadable"* ]] || false
  [ ! -e "$SANDBOX/ran" ] || false
}

@test "test knobs are ignored outside test mode" {
  unset TRELLIS_LOAD_GATE_TEST
  printf '100000\n' > "$DIR/load-max"
  printf '999999\n' > "$SANDBOX/loadavg"
  run "$GATE" --project alpha --timeout 2 -- touch "$SANDBOX/ran"
  [ "$status" -eq 0 ] || false
}

@test "a malformed load-max exits 78; usage errors exit 2" {
  printf 'lots\n' > "$DIR/load-max"
  run "$GATE" --project alpha -- touch "$SANDBOX/ran"
  [ "$status" -eq 78 ] || false
  [ ! -e "$SANDBOX/ran" ] || false
  printf '4\n' > "$DIR/load-max"
  # A limit file that turns malformed while a job waits ends the wait with 78.
  printf '9.00\n' > "$SANDBOX/loadavg"
  ( sleep 0.5; printf 'lots\n' > "$DIR/load-max" ) 3>&- &
  run "$GATE" --project alpha --timeout 5 -- touch "$SANDBOX/ran"
  [ "$status" -eq 78 ] || false
  printf '4\n' > "$DIR/load-max"
  printf '1.00\n' > "$SANDBOX/loadavg"
  printf 'soon\n' > "$DIR/settle"
  run "$GATE" --project alpha --timeout 5 -- touch "$SANDBOX/ran"
  [ "$status" -eq 78 ] || false
  [ ! -e "$SANDBOX/ran" ] || false
  run "$GATE" --project alpha
  [ "$status" -eq 2 ] || false
  run "$GATE" --hold 'bad name'
  [ "$status" -eq 2 ] || false
  run "$GATE" --max-load many -- true
  [ "$status" -eq 2 ] || false
}

@test "--status reports limit, holds and priority without admitting anything" {
  "$GATE" --hold alpha --reason maintenance 2>/dev/null
  "$GATE" --priority urgent 2>/dev/null
  run "$GATE" --status
  [ "$status" -eq 0 ] || false
  [[ "$output" == *"load 1.00, limit 4"* ]] || false
  [[ "$output" == *"hold alpha: maintenance"* ]] || false
  [[ "$output" == *"priority urgent"* ]] || false
  [ ! -e "$DIR/last-admit" ] || false
}
