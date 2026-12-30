#!/usr/bin/env bats
# Spec 054: `trellis heavy`, the machine-wide slot gate for heavy test runs.
# One @test (or small group) per gate criterion H1-H9 and HA1-HA5 (Amendment
# A1, the light pool); H8 lives with the process gate in
# core-rules/skills/process-gate/tests/check-tests.bats.
#
# Hermetic: HOME and TRELLIS_HOME are sandbox paths, and every slot lives in a
# sandbox TRELLIS_HEAVY_DIR (honoured only with TRELLIS_HEAVY_TEST=1). Nothing
# here touches a real slot directory. Background jobs close fd 3 so bats never
# waits on them, and teardown kills every pid a test recorded.

REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
LAUNCHER_TEMPLATE="$REPO_ROOT/scripts/trellis-launcher.sh"
load helpers/native-launcher
load helpers/heavy-supervisor-legacy

setup() {
  SANDBOX="$(mktemp -d "$BATS_TEST_TMPDIR/heavy.XXXXXX")"
  SANDBOX="$(cd "$SANDBOX" && pwd -P)"
  export HOME="$SANDBOX/home"
  export TRELLIS_HOME="$SANDBOX/trellis-home"
  export TMPDIR="$SANDBOX/tmp"
  export TRELLIS_HEAVY_TEST=1
  export TRELLIS_HEAVY_DIR="$SANDBOX/slots"
  export TRELLIS_HEAVY_TEST_POLL=0.1
  unset TRELLIS_HEAVY_FD TRELLIS_HEAVY_SLOT TRELLIS_HEAVY_DIR_ID TRELLIS_HEAVY_POOL TRELLIS_HEAVY_CALLER_ENV
  unset TRELLIS_HEAVY_LIGHT_WARN TRELLIS_HEAVY_KILL_AFTER TRELLIS_HEAVY_TEST_PAUSE TRELLIS_HEAVY_TEST_TRACE
  unset TRELLIS_HEAVY_TEST_HEARTBEAT TRELLIS_HEAVY_TEST_FAIL TRELLIS_VERIFIED_PAYLOAD
  unset TRELLIS_HEAVY_TEST_PRESSURE TRELLIS_HEAVY_TEST_STAGGER TRELLIS_HEAVY_GATE_SCRATCH_DIRS DOCKER_HOST
  unset TRELLIS_HEAVY_OWNER_PID
  unset TRELLIS_HEAVY_GATE_MAX_HOLD_SECONDS TRELLIS_HEAVY_GATE_OVERFLOW_LOAD_PER_CPU TRELLIS_HEAVY_TEST_HOLD_SKEW
  unset TRELLIS_HEAVY_GATE_OVERFLOW_DISK_FLOOR_GIB TRELLIS_HEAVY_GATE_OVERFLOW_DISK_FLOOR_PCT
  unset TRELLIS_HEAVY_TEST_GIT TRELLIS_HEAVY_TEST_IDENTITY_FAIL_CAP
  mkdir -p "$HOME" "$TRELLIS_HOME" "$TMPDIR" "$SANDBOX/bin"
  chmod 700 "$TRELLIS_HOME"
  # `trellis` on the workload's PATH, for nested calls.
  printf '#!/bin/bash\nexec %q "$@"\n' "$REPO_ROOT/scripts/trellis" > "$SANDBOX/bin/trellis"
  chmod 755 "$SANDBOX/bin/trellis"
  export PATH="$SANDBOX/bin:$PATH"
  HEAVY=("$REPO_ROOT/scripts/trellis" heavy)
  PIDS=()
  write_config 2
}

teardown() {
  local pid
  for pid in ${PIDS[@]+"${PIDS[@]}"}; do
    kill -KILL "$pid" 2>/dev/null || true
  done
  [ -n "${SANDBOX:-}" ] && [ -d "$SANDBOX" ] || return 0
  find "$SANDBOX" -depth -type d -exec chmod u+w {} + 2>/dev/null || true
  rm -rf "$SANDBOX"
}

# write_config N [L] [G] — raw JSON; empty values omit the key.
write_config() {
  local slots="$1" light="${2:-}" gates="${3:-}"
  jq -n --arg source "$SANDBOX/source" --arg projects "$SANDBOX/projects" --arg slots "$slots" --arg light "$light" --arg gates "$gates" '
    {
      schema_version: 1,
      source_root: $source,
      release_remote: "fixture://release",
      active_cli_release: "1.2.3",
      default_fleet: "personal",
      fleets: {personal: {discovery_roots: [$projects]}}
    } + (if $slots == "" then {} else {heavy_slots: ($slots | fromjson)} end)
      + (if $light == "" then {} else {heavy_light_slots: ($light | fromjson)} end)
      + (if $gates == "" then {} else {process_gate_slots: ($gates | fromjson)} end)
  ' > "$TRELLIS_HOME/config.tmp"
  chmod 600 "$TRELLIS_HOME/config.tmp"
  mv "$TRELLIS_HOME/config.tmp" "$TRELLIS_HOME/config.json"
}

now() { perl -MTime::HiRes=time -e 'printf "%.3f\n", time'; }

wait_for_file() {
  local path="$1" tries="${2:-100}"
  while [ ! -e "$path" ] && [ "$tries" -gt 0 ]; do
    sleep 0.05
    tries=$((tries - 1))
  done
  [ -e "$path" ] || { echo "timed out waiting for $path"; false; }
}

wait_for_grep() {
  local pattern="$1" path="$2" tries="${3:-100}"
  while ! grep -q -- "$pattern" "$path" 2>/dev/null && [ "$tries" -gt 0 ]; do
    sleep 0.05
    tries=$((tries - 1))
  done
  grep -q -- "$pattern" "$path" || { echo "timed out waiting for '$pattern' in $path"; cat "$path" 2>/dev/null; false; }
}

wait_for_grep_while_live() {
  local pattern="$1" path="$2" producer_pid="$3" event="$4" started="$SECONDS" state
  while ! grep -q -- "$pattern" "$path" 2>/dev/null; do
    if ! kill -0 "$producer_pid" 2>/dev/null; then
      grep -q -- "$pattern" "$path" 2>/dev/null && return 0
      echo "producer $producer_pid exited before $event" >&2
      return 1
    fi
    state="$(/bin/ps -p "$producer_pid" -o stat= 2>/dev/null | tr -d '[:space:]')"
    case "$state" in
      ""|*Z*)
        grep -q -- "$pattern" "$path" 2>/dev/null && return 0
        echo "producer $producer_pid exited before $event" >&2
        return 1
        ;;
    esac
    if (( SECONDS - started >= 120 )); then
      echo "producer $producer_pid did not reach $event within 120 seconds" >&2
      return 1
    fi
    sleep 0.05
  done
}

pid_gone() {
  local pid="$1" tries="${2:-60}"
  while kill -0 "$pid" 2>/dev/null && [ "$tries" -gt 0 ]; do
    sleep 0.05
    tries=$((tries - 1))
  done
  ! kill -0 "$pid" 2>/dev/null
}

# heavy_bg NAME ARGS...  — run `trellis heavy ARGS...` in the background with
# output in $SANDBOX/NAME.out; its pid (the supervisor, after the execs) is
# left in BG_PID.
heavy_bg() {
  local name="$1"
  shift
  "${HEAVY[@]}" "$@" > "$SANDBOX/$name.out" 2>&1 3>&- &
  BG_PID=$!
  PIDS+=("$BG_PID")
}

# hold_slot I SECONDS [PREFIX]  — hold PREFIX-I.lock (default slot, the heavy
# pool; light for the light pool) with a raw flock and no info file.
hold_slot() {
  local i="$1" secs="$2" prefix="${3:-slot}"
  [ -d "$TRELLIS_HEAVY_DIR" ] || mkdir -m 700 "$TRELLIS_HEAVY_DIR"
  perl -MFcntl=:DEFAULT,:flock -e '
    sysopen(my $h, $ARGV[0], O_RDWR | O_CREAT, 0600) or die "open: $!";
    flock($h, LOCK_EX) or die "flock: $!";
    open(my $r, ">", $ARGV[1]) or die; close $r;
    sleep $ARGV[2];
  ' "$TRELLIS_HEAVY_DIR/$prefix-$i.lock" "$SANDBOX/raw-$prefix-$i.ready" "$secs" 3>&- &
  PIDS+=("$!")
  HOLD_PID=$!
  wait_for_file "$SANDBOX/raw-$prefix-$i.ready"
}

# hold_token_slot I TOKEN  — hold slot-I.lock with its own description and
# publish TOKEN as the holder's ownership token, the way a supervisor does. On
# TERM it removes the token and only then exits (releasing the lock), exactly
# as a supervisor releases. HOLD_PID is its pid.
hold_token_slot() {
  local i="$1" token="$2"
  [ -d "$TRELLIS_HEAVY_DIR" ] || mkdir -m 700 "$TRELLIS_HEAVY_DIR"
  perl -MFcntl=:DEFAULT,:flock -e '
    my ($lock, $tokfile, $token, $ready) = @ARGV;
    sysopen(my $h, $lock, O_RDWR | O_CREAT, 0600) or die "open: $!";
    flock($h, LOCK_EX) or die "flock: $!";
    sysopen(my $t, $tokfile, O_WRONLY | O_CREAT | O_TRUNC, 0600) or die; print $t "$token\n"; close $t or die;
    chmod 0600, $tokfile or die;
    $SIG{TERM} = sub { unlink $tokfile; exit 0 };
    open(my $r, ">", $ready) or die; close $r;
    sleep 1 while 1;
  ' "$TRELLIS_HEAVY_DIR/slot-$i.lock" "$TRELLIS_HEAVY_DIR/slot-$i.token" "$token" "$SANDBOX/tok-$i.ready" 3>&- &
  PIDS+=("$!")
  HOLD_PID=$!
  wait_for_file "$SANDBOX/tok-$i.ready"
}

slot_dir_id() { perl -e '@s = stat($ARGV[0]); print "$s[0]:$s[1]"' "$TRELLIS_HEAVY_DIR"; }

# Maximum number of overlapping [start, end] intervals in $SANDBOX/events.
max_overlap() {
  sort -k3,3n -k2,2 "$SANDBOX/events" | awk '
    $2 == "start" { n++; if (n > max) max = n }
    $2 == "end" { n-- }
    END { print max + 0 }'
}

write_job() {
  cat > "$SANDBOX/job.sh" <<EOF
#!/bin/bash
printf '%s start %s\n' "\$1" "\$(perl -MTime::HiRes=time -e 'printf "%.3f", time')" >> "$SANDBOX/events"
sleep "\$2"
printf '%s end %s\n' "\$1" "\$(perl -MTime::HiRes=time -e 'printf "%.3f", time')" >> "$SANDBOX/events"
EOF
  chmod 755 "$SANDBOX/job.sh"
}

# ---------------------------------------------------------------- H1

@test "H1: N=1 runs jobs one at a time" {
  write_config 1
  write_job
  local job pids=()
  for job in a b c; do
    heavy_bg "$job" --lane "h1-$job" -- "$SANDBOX/job.sh" "$job" 0.4
    pids+=("$BG_PID")
  done
  for job in "${pids[@]}"; do wait "$job"; done
  [ "$(grep -c ' end ' "$SANDBOX/events")" -eq 3 ] || { cat "$SANDBOX/events"; false; }
  [ "$(max_overlap)" -eq 1 ] || { cat "$SANDBOX/events"; false; }
}

@test "H1: N=2 runs at most two jobs at once, and does run two" {
  write_config 2
  write_job
  local job pids=()
  for job in a b c d; do
    heavy_bg "$job" -- "$SANDBOX/job.sh" "$job" 0.8
    pids+=("$BG_PID")
  done
  for job in "${pids[@]}"; do wait "$job"; done
  [ "$(grep -c ' end ' "$SANDBOX/events")" -eq 4 ] || { cat "$SANDBOX/events"; false; }
  [ "$(max_overlap)" -eq 2 ] || { cat "$SANDBOX/events"; false; }
}

# ---------------------------------------------------------------- Spec 072 T18

@test "T18: process-gate with --light is refused before creating a slot or launching" {
  local order args=()
  for order in light-first lane-first; do
    case "$order" in
      light-first) args=(--light --lane process-gate) ;;
      lane-first) args=(--lane=process-gate --light) ;;
    esac
    run "${HEAVY[@]}" "${args[@]}" -- touch "$SANDBOX/launched"
    [ "$status" -eq 2 ] || { echo "$order: status=$status $output"; false; }
    [[ "$output" == *"--lane process-gate requires the heavy pool (drop --light)"* ]] || { echo "$output"; false; }
    [ ! -e "$TRELLIS_HEAVY_DIR" ]
    [ ! -e "$SANDBOX/launched" ]
  done
}

@test "T18: a gate has its reserved slot while ordinary lanes queue and resume as before" {
  write_config 1
  hold_slot 1 30
  local holder=$HOLD_PID
  TRELLIS_HEAVY_TEST_HEARTBEAT=0.1 heavy_bg lane --lane worker -- sh -c "echo \$TRELLIS_HEAVY_SLOT > '$SANDBOX/lane-slot'"
  local lane=$BG_PID
  wait_for_grep 'waiting.*heavy slot' "$SANDBOX/lane.out"
  [ ! -e "$SANDBOX/lane-slot" ]

  heavy_bg gate --lane process-gate -- sh -c "echo \$\$ > '$SANDBOX/gate-child'; echo \$TRELLIS_HEAVY_SLOT > '$SANDBOX/gate-slot'; exec sleep 30"
  local gate=$BG_PID
  wait_for_file "$SANDBOX/gate-slot"
  PIDS+=("$(<"$SANDBOX/gate-child")")
  [ "$(<"$SANDBOX/gate-slot")" = 0 ]
  [ ! -e "$SANDBOX/lane-slot" ]
  run "${HEAVY[@]}" --status
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"slot 0: held lane=process-gate pid=$gate"* ]] || { echo "$output"; false; }

  kill -KILL "$holder"
  wait "$holder" 2>/dev/null || true
  wait_for_file "$SANDBOX/lane-slot"
  wait "$lane"
  [ "$(<"$SANDBOX/lane-slot")" = 1 ]
  kill -0 "$gate"
  kill -TERM "$gate"
  local rc=0
  wait "$gate" || rc=$?
  [ "$rc" -eq 143 ]
  run "${HEAVY[@]}" --status
  [ "$status" -eq 0 ] && [[ "$output" == *"slot 0: free"* ]] || { echo "$output"; false; }
}

@test "T18: gates serialize even with free ordinary slots and a killed holder frees the reservation" {
  write_config 2
  heavy_bg first-gate --lane process-gate -- sh -c "echo \$\$ > '$SANDBOX/gate-child'; exec sleep 30"
  local first=$BG_PID
  wait_for_file "$SANDBOX/gate-child"
  local child
  child="$(<"$SANDBOX/gate-child")"
  PIDS+=("$child")
  TRELLIS_HEAVY_TEST_HEARTBEAT=0.1 heavy_bg second-gate --lane process-gate -- sh -c "echo \$TRELLIS_HEAVY_SLOT > '$SANDBOX/second-slot'"
  local second=$BG_PID
  wait_for_grep 'waiting.*process-gate slot.*held: 0=process-gate/' "$SANDBOX/second-gate.out"
  [ ! -e "$SANDBOX/second-slot" ]
  kill -KILL "$first"
  wait "$first" 2>/dev/null || true
  kill -0 "$child"
  run "${HEAVY[@]}" --status
  [ "$status" -eq 0 ] && [[ "$output" == *"slot 0: held"* ]] || { echo "$output"; false; }
  [ ! -e "$SANDBOX/second-slot" ]
  kill -KILL "$child"
  wait_for_file "$SANDBOX/second-slot"
  wait "$second"
  [ "$(<"$SANDBOX/second-slot")" = 0 ]
  assert_no_holder_files killed-gate
}

@test "T18: nested calls in a gate keep its verified reservation and process group" {
  local probe
  probe="$(report_marker)"
  run "${HEAVY[@]}" --lane process-gate --timeout 3 -- trellis heavy --lane process-gate -- sh -c "$probe"
  [ "$status" -eq 0 ] || { echo "status=$status $output"; false; }
  [[ "$output" == *"$(printf '\n%s\n%s' caller-group 'pool=heavy slot=0')" ]] || { echo "$output"; false; }
  assert_no_holder_files nested-gate
}

gate_fixture() {
  local repo
  for repo in first second third; do
    git init -q "$SANDBOX/$repo"
    git -C "$SANDBOX/$repo" -c user.name=Fixture -c user.email=fixture@example.invalid \
      commit -qm initial --allow-empty
  done
  write_config 1 '' 2
  export TRELLIS_HEAVY_TEST_PRESSURE="$SANDBOX/pressure"
  export TRELLIS_HEAVY_TEST_STAGGER=0
  export TRELLIS_HEAVY_TEST_HEARTBEAT=0.1
  printf 'healthy 0\n' > "$TRELLIS_HEAVY_TEST_PRESSURE"
}

gate_bg() {
  local here="$PWD" repo="$1" name="$2"
  shift 2
  cd "$SANDBOX/$repo"
  heavy_bg "$name" --require-gate-protocol=2 --lane process-gate "$@"
  cd "$here"
}

@test "gate overflow borrows an ordinary slot and remains counted when primary exits" {
  gate_fixture
  gate_bg first primary -- sh -c 'touch "$1"; exec sleep 60' _ "$SANDBOX/a"
  local primary="$BG_PID"
  wait_for_file "$SANDBOX/a"
  gate_bg second overflow -- sh -c '
    trellis heavy --lane process-gate -- touch "$1" || exit $?
    (cd "$2" && trellis heavy --lane process-gate -- exit 0) && exit 99
    touch "$3"; exec sleep 60
  ' _ "$SANDBOX/nested" "$SANDBOX/third" "$SANDBOX/b"
  local overflow="$BG_PID"
  wait_for_file "$SANDBOX/b"
  [ -e "$SANDBOX/nested" ]
  wait_for_grep 'nested process-gate requires' "$SANDBOX/overflow.out"
  run "${HEAVY[@]}" --status
  [[ "$output" == *'effective_process_gate_slots=2'* ]] || false
  [[ "$output" == *'process-gate overflow: held borrowed=slot-1'* ]] || false
  heavy_bg ordinary -- touch "$SANDBOX/ordinary"
  local ordinary="$BG_PID"
  wait_for_grep 'waiting .* heavy slot' "$SANDBOX/ordinary.out"
  gate_bg third third -- touch "$SANDBOX/c"
  local third="$BG_PID"
  wait_for_grep 'reason=gate-full' "$SANDBOX/third.out"
  [ ! -e "$SANDBOX/ordinary" ] && [ ! -e "$SANDBOX/c" ] || false
  printf 'memory\n' > "$TRELLIS_HEAVY_TEST_PRESSURE"
  kill -TERM "$primary"
  wait "$primary" || [ "$?" -eq 143 ]
  wait_for_grep 'reason=memory' "$SANDBOX/third.out"
  write_config 1 '' 1
  wait_for_grep 'reason=config' "$SANDBOX/third.out"
  run "${HEAVY[@]}" --status
  [[ "$output" == *'effective_process_gate_slots=1'* && "$output" == *'overflow: held (draining) borrowed=slot-1'* ]] || false
  [ ! -e "$SANDBOX/c" ]
  kill -TERM "$overflow"
  wait "$overflow" || [ "$?" -eq 143 ]
  wait "$third"
  wait "$ordinary"
  [ -e "$SANDBOX/c" ] && [ -e "$SANDBOX/ordinary" ]
}

@test "cap 2 serializes linked/aliased checkouts and cannot borrow a full pool" {
  gate_fixture
  git -C "$SANDBOX/first" worktree add -q -b sibling "$SANDBOX/linked"
  ln -s "$SANDBOX/linked" "$SANDBOX/alias"
  gate_bg first primary -- sh -c 'touch "$1"; exec sleep 60' _ "$SANDBOX/a"
  local primary="$BG_PID"
  wait_for_file "$SANDBOX/a"
  GIT_DIR="$SANDBOX/second/.git" gate_bg alias sibling -- touch "$SANDBOX/sibling"
  local sibling="$BG_PID"
  wait_for_grep 'reason=same-repo' "$SANDBOX/sibling.out"
  heavy_bg ordinary -- sh -c 'touch "$1"; exec sleep 60' _ "$SANDBOX/ordinary"
  local ordinary="$BG_PID"
  wait_for_file "$SANDBOX/ordinary"
  gate_bg second overflow -- touch "$SANDBOX/second-ran"
  local overflow="$BG_PID"
  wait_for_grep 'reason=ordinary-full' "$SANDBOX/overflow.out"
  [ ! -e "$SANDBOX/sibling" ] && [ ! -e "$SANDBOX/second-ran" ] || false
  kill -TERM "$ordinary"
  wait "$ordinary" || [ "$?" -eq 143 ]
  wait "$overflow"
  [ -e "$SANDBOX/second-ran" ] && [ ! -e "$SANDBOX/sibling" ] || false
  kill -TERM "$primary"
  wait "$primary" || [ "$?" -eq 143 ]
  wait "$sibling"
}

@test "second gate denies every low or unknown resource, then needs two healthy polls" {
  gate_fixture
  export TRELLIS_HEAVY_TEST_STAGGER=1
  gate_bg first primary -- sh -c 'touch "$1"; exec sleep 60' _ "$SANDBOX/a"
  local primary="$BG_PID"
  wait_for_file "$SANDBOX/a"
  printf 'load\n' > "$TRELLIS_HEAVY_TEST_PRESSURE"
  gate_bg second overflow -- touch "$SANDBOX/second-ran"
  local overflow="$BG_PID" reason
  for reason in load memory swap disk probe-unknown; do
    printf '%s\n' "$reason" > "$TRELLIS_HEAVY_TEST_PRESSURE"
    wait_for_grep "reason=$reason" "$SANDBOX/overflow.out"
    [ ! -e "$SANDBOX/second-ran" ]
  done
  printf 'healthy 0\n' > "$TRELLIS_HEAVY_TEST_PRESSURE"
  wait "$overflow"
  [ -e "$SANDBOX/second-ran" ]
  kill -TERM "$primary"
  wait "$primary" || [ "$?" -eq 143 ]
}

# ---------------------------------------------------------------- A3
# Amendment A3: a hold cap on the sole gate holder, and a configurable
# overflow load threshold. The pressure fixture's "healthy SWAP load L cpus C"
# form feeds a fake load, and TRELLIS_HEAVY_TEST_HOLD_SKEW fakes the clock by
# adding seconds to the holder's hold.

# config_set KEY JSON — set one machine config member.
config_set() {
  jq --arg k "$1" --argjson v "$2" '.[$k] = $v' "$TRELLIS_HOME/config.json" > "$TRELLIS_HOME/config.tmp"
  chmod 600 "$TRELLIS_HOME/config.tmp"
  mv "$TRELLIS_HOME/config.tmp" "$TRELLIS_HOME/config.json"
}

# expect_overflow NAME REPO EXPECT [VAR=VALUE...] — one gate from REPO while
# the primary is held, with extra caller variables. EXPECT is "admitted" (it
# must run, on the overflow) or a denial reason (it must report that reason
# without running; it is then cancelled).
expect_overflow() {
  local name="$1" repo="$2" expect="$3" here="$PWD" pid
  shift 3
  # Callers reuse NAME; a previous call's files must not answer for this one.
  rm -f "$SANDBOX/$name.out" "$SANDBOX/$name.ran"
  cd "$SANDBOX/$repo"
  env "$@" "${HEAVY[@]}" --require-gate-protocol=2 --lane process-gate -- touch "$SANDBOX/$name.ran" \
    > "$SANDBOX/$name.out" 2>&1 3>&- &
  pid=$!
  PIDS+=("$pid")
  cd "$here"
  if [ "$expect" = admitted ]; then
    wait_for_file "$SANDBOX/$name.ran" 200 || return 1
    wait "$pid" || { cat "$SANDBOX/$name.out"; return 1; }
    grep -q 'admitted process-gate overflow' "$SANDBOX/$name.out" || { cat "$SANDBOX/$name.out"; return 1; }
  else
    wait_for_grep "reason=$expect" "$SANDBOX/$name.out" 200 || return 1
    [ ! -e "$SANDBOX/$name.ran" ] || { echo "$name ran despite reason=$expect"; return 1; }
    kill -TERM "$pid"
    wait "$pid" || true
  fi
}

@test "A3: past the hold cap a different repo gets the overflow while load is high" {
  gate_fixture
  git -C "$SANDBOX/first" worktree add -q -b sibling "$SANDBOX/linked"
  printf 'healthy 0 load 140.00 cpus 14\n' > "$TRELLIS_HEAVY_TEST_PRESSURE"
  gate_bg first primary -- sh -c 'touch "$1"; exec sleep 60' _ "$SANDBOX/a"
  local primary="$BG_PID"
  wait_for_file "$SANDBOX/a"
  # Default cap 1800 s: a 1700 s hold still refuses load 10 x CPUs.
  expect_overflow early second load TRELLIS_HEAVY_TEST_HOLD_SKEW=1700
  # Past the cap, the memory floor still refuses...
  printf 'memory\n' > "$TRELLIS_HEAVY_TEST_PRESSURE"
  expect_overflow floor second memory TRELLIS_HEAVY_TEST_HOLD_SKEW=1800
  # ...the same repository still waits for its own gate...
  printf 'healthy 0 load 140.00 cpus 14\n' > "$TRELLIS_HEAVY_TEST_PRESSURE"
  expect_overflow same linked same-repo TRELLIS_HEAVY_TEST_HOLD_SKEW=1800
  # ...but a different repository no longer waits behind the load, nor behind
  # swap activity (the swap counter changes on every read) or the stagger.
  (
    i=0
    while :; do
      printf 'healthy %d load 140.00 cpus 14\n' "$i" > "$TRELLIS_HEAVY_TEST_PRESSURE.tmp"
      mv "$TRELLIS_HEAVY_TEST_PRESSURE.tmp" "$TRELLIS_HEAVY_TEST_PRESSURE"
      i=$((i + 1))
      sleep 0.02
    done
  ) 3>&- &
  PIDS+=("$!")
  local churn="$!"
  expect_overflow capped second admitted TRELLIS_HEAVY_TEST_HOLD_SKEW=1800 TRELLIS_HEAVY_TEST_STAGGER=3600
  kill "$churn"
  grep -q 'admitted process-gate overflow on slot-1 .*held past the hold cap' "$SANDBOX/capped.out" || { cat "$SANDBOX/capped.out"; false; }
  kill -TERM "$primary"
  wait "$primary" || [ "$?" -eq 143 ]
}

@test "A3: the hold cap comes from config, the caller variable overrides it, and a bad value refuses the overflow" {
  gate_fixture
  printf 'healthy 0 load 140.00 cpus 14\n' > "$TRELLIS_HEAVY_TEST_PRESSURE"
  gate_bg first primary -- sh -c 'touch "$1"; exec sleep 60' _ "$SANDBOX/a"
  local primary="$BG_PID"
  wait_for_file "$SANDBOX/a"
  config_set process_gate_max_hold_seconds 600
  expect_overflow config second admitted TRELLIS_HEAVY_TEST_HOLD_SKEW=600
  expect_overflow env second load TRELLIS_HEAVY_TEST_HOLD_SKEW=600 TRELLIS_HEAVY_GATE_MAX_HOLD_SECONDS=900
  # Bad values fail closed: neither the cap nor a healthy sample admits.
  local bad
  for bad in '"600"' 0 1800.0 1.8e3 null; do
    config_set process_gate_max_hold_seconds "$bad"
    expect_overflow bad second config TRELLIS_HEAVY_TEST_HOLD_SKEW=1800 || { echo "config value $bad"; false; }
    grep -q 'process_gate_max_hold_seconds must be an integer number of seconds >= 1; refusing the overflow' "$SANDBOX/bad.out" || { cat "$SANDBOX/bad.out"; false; }
  done
  # A bad or empty variable cannot loosen a stricter valid config: 7200 is not
  # replaced by the 1800 default.
  config_set process_gate_max_hold_seconds 7200
  expect_overflow strict second load TRELLIS_HEAVY_TEST_HOLD_SKEW=1800
  for bad in 0 '' 1800.0; do
    expect_overflow badenv second config TRELLIS_HEAVY_TEST_HOLD_SKEW=1800 TRELLIS_HEAVY_GATE_MAX_HOLD_SECONDS="$bad" || { echo "variable value '$bad'"; false; }
    grep -q 'TRELLIS_HEAVY_GATE_MAX_HOLD_SECONDS must be an integer number of seconds >= 1; refusing the overflow' "$SANDBOX/badenv.out" || { cat "$SANDBOX/badenv.out"; false; }
  done
  # The primary itself stays usable: a different repo takes it once it is free.
  kill -TERM "$primary"
  wait "$primary" || [ "$?" -eq 143 ]
  config_set process_gate_max_hold_seconds 0
  cd "$SANDBOX/second"
  run "${HEAVY[@]}" --require-gate-protocol=2 --lane process-gate -- true
  cd - >/dev/null
  [ "$status" -eq 0 ]
  [[ "$output" == *'admitted process-gate primary on slot-0'* ]] || { echo "$output"; false; }
}

@test "A3: the default load threshold admits a baseline above the CPU count and still refuses extreme load" {
  gate_fixture
  gate_bg first primary -- sh -c 'touch "$1"; exec sleep 60' _ "$SANDBOX/a"
  local primary="$BG_PID"
  wait_for_file "$SANDBOX/a"
  # The 2026-12-07 Mac: baseline load 70 on 14 CPUs; 0.65 x 14 = 9.1 never admitted it.
  printf 'healthy 0 load 70.00 cpus 14\n' > "$TRELLIS_HEAVY_TEST_PRESSURE"
  expect_overflow baseline second admitted
  printf 'healthy 0 load 84.00 cpus 14\n' > "$TRELLIS_HEAVY_TEST_PRESSURE"
  expect_overflow edge second admitted
  printf 'healthy 0 load 84.01 cpus 14\n' > "$TRELLIS_HEAVY_TEST_PRESSURE"
  expect_overflow over second load
  printf 'healthy 0 load 200.00 cpus 14\n' > "$TRELLIS_HEAVY_TEST_PRESSURE"
  expect_overflow extreme second load
  kill -TERM "$primary"
  wait "$primary" || [ "$?" -eq 143 ]
}

@test "A3: the load threshold comes from config, the caller variable overrides it, and a bad value refuses the overflow" {
  gate_fixture
  gate_bg first primary -- sh -c 'touch "$1"; exec sleep 60' _ "$SANDBOX/a"
  local primary="$BG_PID"
  wait_for_file "$SANDBOX/a"
  printf 'healthy 0 load 70.00 cpus 14\n' > "$TRELLIS_HEAVY_TEST_PRESSURE"
  config_set process_gate_overflow_load_per_cpu 4.5
  expect_overflow config second load
  expect_overflow env second admitted TRELLIS_HEAVY_GATE_OVERFLOW_LOAD_PER_CPU=5
  config_set process_gate_overflow_load_per_cpu 10
  expect_overflow envlow second load TRELLIS_HEAVY_GATE_OVERFLOW_LOAD_PER_CPU=4.999
  # JSON numbers are judged by their canonical value: 6.5000 is 6.5.
  config_set process_gate_overflow_load_per_cpu 5.0000
  expect_overflow canonical second admitted
  # Bad values fail closed, even where the default 6 would admit load 70.
  local bad
  for bad in 0 -1 '"6"' 0.0005 10000 null; do
    config_set process_gate_overflow_load_per_cpu "$bad"
    expect_overflow bad second config || { echo "config value $bad"; false; }
    grep -q 'process_gate_overflow_load_per_cpu must be a number > 0; refusing the overflow' "$SANDBOX/bad.out" || { cat "$SANDBOX/bad.out"; false; }
  done
  # A bad or empty variable cannot loosen a stricter valid config (0.65 x 14 =
  # 9.1 refuses load 70; the default 6 would admit it).
  config_set process_gate_overflow_load_per_cpu 0.65
  expect_overflow strict second load
  for bad in lots '' 0 6.0000; do
    expect_overflow badenv second config TRELLIS_HEAVY_GATE_OVERFLOW_LOAD_PER_CPU="$bad" || { echo "variable value '$bad'"; false; }
    grep -q 'TRELLIS_HEAVY_GATE_OVERFLOW_LOAD_PER_CPU must be a number > 0; refusing the overflow' "$SANDBOX/badenv.out" || { cat "$SANDBOX/badenv.out"; false; }
  done
  kill -TERM "$primary"
  wait "$primary" || [ "$?" -eq 143 ]
}

@test "A3: bad tuning reports reason=config even when a repository identity is unknown" {
  gate_fixture
  mkdir "$SANDBOX/plain" "$SANDBOX/plain-holder"
  printf 'healthy 0\n' > "$TRELLIS_HEAVY_TEST_PRESSURE"
  gate_bg first primary -- sh -c 'touch "$1"; exec sleep 60' _ "$SANDBOX/a"
  local primary="$BG_PID"
  wait_for_file "$SANDBOX/a"
  # Leftovers from an earlier call with the same name never stand in for this one.
  printf 'reason=config\n' > "$SANDBOX/plain.out"
  : > "$SANDBOX/plain.ran"
  # The caller is outside any repository: valid tuning still cannot vouch for it...
  expect_overflow plain plain probe-unknown
  # ...and bad tuning refuses with config, as a bad process_gate_slots would.
  expect_overflow plain plain config TRELLIS_HEAVY_GATE_MAX_HOLD_SECONDS=0
  grep -q 'TRELLIS_HEAVY_GATE_MAX_HOLD_SECONDS must be an integer number of seconds >= 1; refusing the overflow' "$SANDBOX/plain.out" || { cat "$SANDBOX/plain.out"; false; }
  expect_overflow plainload plain config TRELLIS_HEAVY_GATE_OVERFLOW_LOAD_PER_CPU=''
  config_set process_gate_max_hold_seconds 1800.0
  expect_overflow plaincfg plain config
  config_set process_gate_max_hold_seconds 1800
  kill -TERM "$primary"
  wait "$primary" || [ "$?" -eq 143 ]
  # The holder is outside any repository; a caller with a known repository and
  # bad tuning is refused with config too.
  gate_bg plain-holder holder -- sh -c 'touch "$1"; exec sleep 60' _ "$SANDBOX/h"
  local holder="$BG_PID"
  wait_for_file "$SANDBOX/h"
  expect_overflow known second probe-unknown
  expect_overflow knownbad second config TRELLIS_HEAVY_GATE_OVERFLOW_LOAD_PER_CPU=0
  kill -TERM "$holder"
  wait "$holder" || [ "$?" -eq 143 ]
}

@test "A3: the hold cap also applies when the overflow is the sole holder" {
  gate_fixture
  gate_bg first primary -- sh -c 'touch "$1"; exec sleep 60' _ "$SANDBOX/a"
  local primary="$BG_PID"
  wait_for_file "$SANDBOX/a"
  gate_bg second overflow -- sh -c 'touch "$1"; exec sleep 60' _ "$SANDBOX/b"
  local overflow="$BG_PID"
  wait_for_file "$SANDBOX/b"
  kill -TERM "$primary"
  wait "$primary" || [ "$?" -eq 143 ]
  # The overflow now holds alone; the vacant primary still needs a sample.
  printf 'healthy 0 load 140.00 cpus 14\n' > "$TRELLIS_HEAVY_TEST_PRESSURE"
  local here="$PWD" pid
  cd "$SANDBOX/third"
  env TRELLIS_HEAVY_TEST_HOLD_SKEW=1700 "${HEAVY[@]}" --require-gate-protocol=2 --lane process-gate -- touch "$SANDBOX/early.ran" \
    > "$SANDBOX/early.out" 2>&1 3>&- &
  pid=$!
  PIDS+=("$pid")
  wait_for_grep 'reason=load' "$SANDBOX/early.out"
  [ ! -e "$SANDBOX/early.ran" ]
  kill -TERM "$pid"
  wait "$pid" || true
  run env TRELLIS_HEAVY_TEST_HOLD_SKEW=1800 "${HEAVY[@]}" --require-gate-protocol=2 --lane process-gate -- true
  cd "$here"
  [ "$status" -eq 0 ]
  [[ "$output" == *'admitted process-gate primary on slot-0 '*'(overflow held past the hold cap)'* ]] || { echo "$output"; false; }
  kill -TERM "$overflow"
  wait "$overflow" || [ "$?" -eq 143 ]
}

@test "overflow permit and repo ownership survive a killed supervisor" {
  gate_fixture
  write_config 2 '' 2
  gate_bg first primary -- sh -c 'touch "$1"; exec sleep 60' _ "$SANDBOX/a"
  local primary="$BG_PID"
  wait_for_file "$SANDBOX/a"
  heavy_bg ordinary -- sh -c 'touch "$1"; exec sleep 60' _ "$SANDBOX/ordinary"
  local ordinary="$BG_PID"
  wait_for_file "$SANDBOX/ordinary"
  gate_bg second overflow -- sh -c 'echo "$$" > "$1"; exec sleep 60' _ "$SANDBOX/overflow-pid"
  local overflow="$BG_PID" child
  wait_for_file "$SANDBOX/overflow-pid"
  child="$(<"$SANDBOX/overflow-pid")"
  PIDS+=("$child")
  kill -KILL "$overflow"
  wait "$overflow" || [ "$?" -eq 137 ]
  write_config 1 '' 2
  kill -TERM "$primary" "$ordinary"
  wait "$primary" || [ "$?" -eq 143 ]
  wait "$ordinary" || [ "$?" -eq 143 ]
  gate_bg third third -- touch "$SANDBOX/c"
  local third="$BG_PID"
  wait_for_grep 'reason=config' "$SANDBOX/third.out"
  run "${HEAVY[@]}" --status
  [[ "$output" == *'slot 2: held (retired)'* && "$output" == *'overflow: held (draining) borrowed=slot-2'* ]] || false
  [ ! -e "$SANDBOX/c" ]
  kill -TERM "$child"
  wait "$third"
  [ -e "$SANDBOX/c" ]
  run "${HEAVY[@]}" --status
  [[ "$output" == *'overflow: free'* ]] || false
}

@test "malformed cap reports the diagnostic and keeps the primary usable" {
  write_config 2 '' '"2"'
  run "${HEAVY[@]}" --check
  [ "$status" -eq 0 ]
  [[ "$output" == *'process_gate_slots must be an integer 1 or 2; using 1'* ]] || false
  [[ "$output" == *'process_gate_slots=1, process_gate_protocol=2'* ]] || false
  run "${HEAVY[@]}" --lane process-gate -- sh -c 'echo "slot=$TRELLIS_HEAVY_SLOT"'
  [ "$status" -eq 0 ]
  [[ "$output" == *'slot=0'* ]] || false
}

@test "T18: a gate inside an ordinary heavy or light wrapper is refused before admission" {
  local pool flag
  for pool in heavy light; do
    flag=""
    [ "$pool" = heavy ] || flag=--light
    run "${HEAVY[@]}" ${flag:+"$flag"} --timeout 3 -- sh -c '
      trellis heavy --lane process-gate -- touch "$1"
      rc=$?
      [ "$rc" -eq 2 ] || exit 11
      trellis heavy -- sh -c '\''echo "$TRELLIS_HEAVY_POOL/$TRELLIS_HEAVY_SLOT"'\''
    ' _ "$SANDBOX/launched"
    [ "$status" -eq 0 ] || { echo "$pool: status=$status $output"; false; }
    [[ "$output" == *"run process-gate outside the enclosing ordinary heavy/light wrapper"* ]] || { echo "$output"; false; }
    [[ "$output" == *"$pool/1" ]] || { echo "$output"; false; }
    [ ! -e "$SANDBOX/launched" ]
    [ ! -e "$TRELLIS_HEAVY_DIR/slot-0.lock" ]
    assert_no_holder_files "$pool-to-gate"
  done
}

@test "T18: a close-fds descendant keeps the gate reservation after its leader exits" {
  TRELLIS_HEAVY_TEST_TRACE="$SANDBOX/gate-trace" heavy_bg descendants --lane process-gate -- python3 -I -c '
import os, subprocess, sys
code = """
import os, sys, time
root = sys.argv[1]
with open(root + "/descendant", "w") as ready:
    ready.write(str(os.getpid()))
while not os.path.exists(root + "/release"):
    time.sleep(0.05)
"""
subprocess.Popen([sys.executable, "-I", "-c", code, sys.argv[1]], close_fds=True)
' "$SANDBOX"
  local first=$BG_PID
  wait_for_file "$SANDBOX/descendant"
  PIDS+=("$(<"$SANDBOX/descendant")")
  wait_for_grep 'leader-zombie' "$SANDBOX/gate-trace"
  TRELLIS_HEAVY_TEST_HEARTBEAT=0.1 heavy_bg successor --lane process-gate -- touch "$SANDBOX/successor"
  local second=$BG_PID
  wait_for_grep 'waiting.*process-gate slot' "$SANDBOX/successor.out"
  [ ! -e "$SANDBOX/successor" ]
  run "${HEAVY[@]}" --status
  [ "$status" -eq 0 ] && [[ "$output" == *"slot 0: held lane=process-gate pid=$first"* ]] || { echo "$output"; false; }
  touch "$SANDBOX/release"
  wait "$first"
  wait_for_file "$SANDBOX/successor"
  wait "$second"
  assert_no_holder_files descendants
}

# ---------------------------------------------------------------- H2

@test "H2: a SIGKILLed supervisor leaves the slot held until its child exits" {
  write_config 1
  heavy_bg sup -- sh -c "echo \$\$ > '$SANDBOX/child'; sleep 1.5"
  wait_for_file "$SANDBOX/child"
  kill -KILL "$BG_PID"
  wait "$BG_PID" 2>/dev/null || true
  local child
  child="$(cat "$SANDBOX/child")"
  kill -0 "$child"
  run "${HEAVY[@]}" --status
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"slot 1: held"* ]] || { echo "$output"; false; }
  pid_gone "$child"
  run "${HEAVY[@]}" --status
  [[ "$output" == *"slot 1: free"* ]] || { echo "$output"; false; }
  # The one documented exception to token cleanup (A2 §3): a SIGKILLed holder
  # leaves its token behind, stale, until the next holder overwrites it.
  [ -f "$TRELLIS_HEAVY_DIR/slot-1.token" ]
}

@test "H2: a background grandchild keeps the slot after the direct child exits" {
  write_config 1
  heavy_bg gc -- sh -c "(sleep 1.2; touch '$SANDBOX/gc-done') 3>&- & echo \$\$ > '$SANDBOX/leader'; exit 0"
  wait_for_file "$SANDBOX/leader"
  sleep 0.3
  [ ! -e "$SANDBOX/gc-done" ]
  run "${HEAVY[@]}" --status
  [[ "$output" == *"slot 1: held"* ]] || { echo "$output"; false; }
  wait "$BG_PID"
  [ -e "$SANDBOX/gc-done" ]
  run "${HEAVY[@]}" --status
  [[ "$output" == *"slot 1: free"* ]] || { echo "$output"; false; }
}

@test "H2: a Python close_fds=True grandchild without the descriptor still holds the slot" {
  write_config 1
  heavy_bg py -- python3 -c '
import os, subprocess, sys
d = sys.argv[1]
subprocess.Popen(["sh", "-c", "if [ -e /dev/fd/$TRELLIS_HEAVY_FD ]; then echo has-fd; else echo no-fd; fi > %s/gc-fd; sleep 1.2; touch %s/gc-done" % (d, d)], close_fds=True)
open(d + "/leader", "w").close()
' "$SANDBOX"
  wait_for_file "$SANDBOX/leader"
  wait_for_file "$SANDBOX/gc-fd"
  [ "$(cat "$SANDBOX/gc-fd")" = no-fd ]
  run "${HEAVY[@]}" --status
  [[ "$output" == *"slot 1: held"* ]] || { echo "$output"; false; }
  wait "$BG_PID"
  [ -e "$SANDBOX/gc-done" ]
}

@test "H2: the lock descriptor survives exec with FD_CLOEXEC cleared" {
  run "${HEAVY[@]}" -- sh -c '
    [ "$TRELLIS_HEAVY_FD" -ge 64 ] || exit 11
    [ -e "/dev/fd/$TRELLIS_HEAVY_FD" ] || exit 12
    exec perl -e "
      open(my \$h, q(+<&=), \$ENV{TRELLIS_HEAVY_FD}) or exit 13;
      my @a = stat(\$h);
      my @b = stat(qq(\$ENV{TRELLIS_HEAVY_DIR}/slot-\$ENV{TRELLIS_HEAVY_SLOT}.lock));
      exit((\$a[0] == \$b[0] && \$a[1] == \$b[1]) ? 0 : 14);
    "'
  [ "$status" -eq 0 ] || { echo "status=$status $output"; false; }
}

# ---------------------------------------------------------------- H3

@test "H3: SIGTERM tears the whole group down, exits 143, and spares the caller" {
  sleep 30 3>&- &
  local sentinel=$!
  PIDS+=("$sentinel")
  heavy_bg term -- sh -c "echo \$\$ > '$SANDBOX/leader'; sleep 30 3>&- & echo \$! > '$SANDBOX/gc'; wait"
  wait_for_file "$SANDBOX/gc"
  local start end rc=0
  start="$(now)"
  kill -TERM "$BG_PID"
  wait "$BG_PID" || rc=$?
  end="$(now)"
  [ "$rc" -eq 143 ] || { echo "rc=$rc"; cat "$SANDBOX/term.out"; false; }
  # Torn down now, not when the 30 s workload would have ended.
  perl -e 'exit(($ARGV[1] - $ARGV[0]) < 5 ? 0 : 1)' "$start" "$end"
  pid_gone "$(cat "$SANDBOX/leader")"
  pid_gone "$(cat "$SANDBOX/gc")"
  kill -0 "$sentinel"
}

@test "H3: a group member that ignores TERM is KILLed after TRELLIS_HEAVY_KILL_AFTER" {
  local start end
  start="$(now)"
  TRELLIS_HEAVY_KILL_AFTER=1 run "${HEAVY[@]}" --timeout 1 -- \
    sh -c "trap '' TERM; echo \$\$ > '$SANDBOX/leader'; sleep 30 3>&- & echo \$! > '$SANDBOX/gc'; wait"
  end="$(now)"
  [ "$status" -eq 124 ] || { echo "status=$status $output"; false; }
  pid_gone "$(cat "$SANDBOX/leader")" 1
  pid_gone "$(cat "$SANDBOX/gc")" 1
  perl -e 'exit(($ARGV[1] - $ARGV[0]) < 6 ? 0 : 1)' "$start" "$end"
}

@test "H3: KILL waits out the grace period, and a TERM-surviving member runs through it" {
  local end
  # One member that survives TERM (it handles it) and ticks every 0.1 s.
  TRELLIS_HEAVY_KILL_AFTER=1.5 run "${HEAVY[@]}" --timeout 1 -- perl -MTime::HiRes=time,sleep -e '
    open(my $log, ">>", $ARGV[0]) or die; select((select($log), $| = 1)[0]);
    $SIG{TERM} = sub { printf {$log} "term %.3f\n", time };
    while (1) { printf {$log} "tick %.3f\n", time; sleep 0.1 }
  ' "$SANDBOX/member.log"
  end="$(now)"
  [ "$status" -eq 124 ] || { echo "status=$status $output"; false; }
  local term last
  term="$(awk '$1 == "term" { print $2; exit }' "$SANDBOX/member.log")"
  last="$(awk '$1 == "tick" { t = $2 } END { print t }' "$SANDBOX/member.log")"
  [ -n "$term" ] && [ -n "$last" ] || { cat "$SANDBOX/member.log"; false; }
  # Still alive most of the way through the 1.5 s grace period...
  perl -e 'exit(($ARGV[1] - $ARGV[0]) >= 1.0 ? 0 : 1)' "$term" "$last" || { echo "last tick $last, TERM $term"; false; }
  # ...and KILLed no sooner than the grace period, and not much later.
  perl -e 'my $d = $ARGV[1] - $ARGV[0]; exit(($d >= 1.4 && $d < 4) ? 0 : 1)' "$term" "$end" || { echo "TERM $term, end $end"; false; }
}

@test "H3: SIGINT while waiting exits 130 and never launches" {
  write_config 1
  hold_slot 1 5
  TRELLIS_HEAVY_TEST_TRACE="$SANDBOX/trace" heavy_bg waiter -- touch "$SANDBOX/launched"
  sleep 0.4
  local start end rc=0
  start="$(now)"
  kill -INT "$BG_PID"
  wait "$BG_PID" || rc=$?
  end="$(now)"
  [ "$rc" -eq 130 ] || { echo "rc=$rc"; cat "$SANDBOX/waiter.out"; false; }
  # It stopped waiting at once, not when the 5 s holder let go.
  perl -e 'exit(($ARGV[1] - $ARGV[0]) < 2 ? 0 : 1)' "$start" "$end"
  [ ! -e "$SANDBOX/launched" ]
  ! grep -qx fork "$SANDBOX/trace" 2>/dev/null
}

@test "H3: a signal between acquire and fork exits 143 without launching" {
  TRELLIS_HEAVY_TEST_PAUSE=after-acquire TRELLIS_HEAVY_TEST_TRACE="$SANDBOX/trace" heavy_bg paused -- touch "$SANDBOX/launched"
  wait_for_grep 'test pause after-acquire' "$SANDBOX/paused.out"
  kill -TERM "$BG_PID"
  local rc=0
  wait "$BG_PID" || rc=$?
  [ "$rc" -eq 143 ] || { echo "rc=$rc"; cat "$SANDBOX/paused.out"; false; }
  [ ! -e "$SANDBOX/launched" ]
  # Cancelled before fork, not merely killed before the command could run.
  ! grep -qx fork "$SANDBOX/trace" 2>/dev/null || { cat "$SANDBOX/trace"; false; }
  run "${HEAVY[@]}" --status
  [[ "$output" == *"slot 1: free"* ]] || { echo "$output"; false; }
}

@test "T60 F4: QUIT between acquire and fork exits 131 without launching, like INT TERM HUP" {
  TRELLIS_HEAVY_TEST_PAUSE=after-acquire TRELLIS_HEAVY_TEST_TRACE="$SANDBOX/trace" heavy_bg paused -- touch "$SANDBOX/launched"
  wait_for_grep 'test pause after-acquire' "$SANDBOX/paused.out"
  kill -QUIT "$BG_PID"
  local rc=0
  wait "$BG_PID" || rc=$?
  [ "$rc" -eq 131 ] || { echo "rc=$rc"; cat "$SANDBOX/paused.out"; false; }
  [ ! -e "$SANDBOX/launched" ]
  ! grep -qx fork "$SANDBOX/trace" 2>/dev/null || { cat "$SANDBOX/trace"; false; }
  run "${HEAVY[@]}" --status
  [[ "$output" == *"slot 1: free"* ]] || { echo "$output"; false; }
}

@test "H3: a signal between fork and group isolation still exits 130, without exec" {
  TRELLIS_HEAVY_TEST_PAUSE=after-fork TRELLIS_HEAVY_TEST_TRACE="$SANDBOX/trace" heavy_bg forked -- touch "$SANDBOX/launched"
  wait_for_grep 'test pause after-fork' "$SANDBOX/forked.out"
  local child
  child="$(sed -n 's/.*after-fork child=\([0-9]*\).*/\1/p' "$SANDBOX/forked.out")"
  # What a terminal ^C does while the child still shares the supervisor's group.
  kill -INT "$child" "$BG_PID"
  local rc=0
  wait "$BG_PID" || rc=$?
  [ "$rc" -eq 130 ] || { echo "rc=$rc"; cat "$SANDBOX/forked.out"; false; }
  [ ! -e "$SANDBOX/launched" ]
  grep -qx fork "$SANDBOX/trace"
  ! grep -qx exec "$SANDBOX/trace" || { cat "$SANDBOX/trace"; false; }
}

@test "H3: a failed or incomplete ps never reads as an empty group" {
  mkdir -p "$SANDBOX/stub-bin"
  : > "$SANDBOX/ps-observed"
  cat > "$SANDBOX/stub-bin/ps" <<EOF
#!/bin/sh
mode="\$(cat '$SANDBOX/ps-mode')"
printf '%s\\n' "\$mode" >> '$SANDBOX/ps-observed'
case "\$mode" in
  fail) exit 1 ;;
  empty)
    if [ "\$(grep -c '^empty$' '$SANDBOX/ps-observed')" -ge 2 ]; then
      printf '%s\\n' empty-rechecked >> '$SANDBOX/ps-observed'
    fi
    exit 0
    ;;
esac
exec /bin/ps "\$@"
EOF
  chmod 755 "$SANDBOX/stub-bin/ps"
  echo fail > "$SANDBOX/ps-mode"
  PATH="$SANDBOX/stub-bin:$PATH" heavy_bg probe -- sh -c 'exit 7'
  wait_for_grep_while_live '^fail$' "$SANDBOX/ps-observed" "$BG_PID" "the failed ps probe"
  wait_for_grep_while_live 'cannot read the workload' "$SANDBOX/probe.out" "$BG_PID" "the failed-ps warning"
  run "${HEAVY[@]}" --status
  [[ "$output" == *"slot 1: held"* ]] || { echo "$output"; false; }
  echo empty > "$SANDBOX/ps-mode"
  wait_for_grep_while_live '^empty-rechecked$' "$SANDBOX/ps-observed" "$BG_PID" "repeated incomplete ps probes"
  run "${HEAVY[@]}" --status
  [[ "$output" == *"slot 1: held"* ]] || { echo "$output"; false; }
  echo ok > "$SANDBOX/ps-mode"
  local rc=0
  wait "$BG_PID" || rc=$?
  [ "$rc" -eq 7 ] || { echo "rc=$rc"; cat "$SANDBOX/probe.out"; false; }
  [ "$(grep -c 'cannot read the workload' "$SANDBOX/probe.out")" -eq 1 ] || { cat "$SANDBOX/probe.out"; false; }
}

@test "H3: a zombie-only ps snapshot requires a fresh scan before group-empty or reap" {
  write_config 1
  mkdir -p "$SANDBOX/stub-bin"
  cat > "$SANDBOX/stub-bin/ps" <<'EOF'
#!/bin/bash
# Intercept only the supervisor's group scan, never the test's live probes.
if [ "$#" -ne 3 ] || [ "$1" != -A ] || [ "$2" != -o ] || [ "$3" != pid=,pgid=,stat= ]; then
  exec /bin/ps "$@"
fi
root="${0%/*}/.."
deadline=$((SECONDS + 120))
if [ ! -e "$root/stale-scan-returned" ]; then
  while (( SECONDS < deadline )); do
    if [ -s "$root/leader" ] && [ -s "$root/descendant" ] && [ -e "$root/descendant-ready" ]; then
      leader="$(<"$root/leader")"
      descendant="$(<"$root/descendant")"
      leader_state="$(/bin/ps -p "$leader" -o stat=)"
      descendant_row="$(/bin/ps -p "$descendant" -o pgid=,stat=)"
      read -r descendant_group descendant_state <<< "$descendant_row"
      if [[ "$leader_state" == *Z* && "$descendant_group" = "$leader" && -n "$descendant_state" && "$descendant_state" != *Z* ]]; then
        # A successful, non-atomic scan can miss a final fork even though it
        # observes the leader's later zombie state. Hide the live descendant.
        : > "$root/stale-scan-returned"
        printf '%s %s Z\n' "$leader" "$leader"
        exit 0
      fi
    fi
    sleep 0.05
  done
  echo 'timed out waiting for the zombie leader and its live descendant' >&2
  exit 1
fi
if [ ! -e "$root/fresh-scan-entered" ]; then
  printf '%s\n' fresh-scan-entered > "$root/fresh-scan-entered"
  while [ ! -e "$root/release-fresh-scan" ]; do
    if (( SECONDS >= deadline )); then
      echo 'timed out waiting for the fresh-scan release' >&2
      exit 1
    fi
    sleep 0.05
  done
  printf '%s\n' fresh-scan-released > "$root/fresh-scan-released"
fi
exec /bin/ps "$@"
EOF
  chmod 755 "$SANDBOX/stub-bin/ps"
  PATH="$SANDBOX/stub-bin:$PATH" TRELLIS_HEAVY_KILL_AFTER=1 TRELLIS_HEAVY_TEST_TRACE="$SANDBOX/trace" \
    heavy_bg fresh-scan --lane fresh-scan -- sh -c '
      echo "$$" > "$1/leader"
      (trap "" TERM; : > "$1/descendant-ready"; exec sleep 30) 3>&- &
      echo "$!" > "$1/descendant"
      exit 0
    ' _ "$SANDBOX"
  local supervisor=$BG_PID descendant leader state rc=0
  wait_for_grep_while_live '^[0-9][0-9]*$' "$SANDBOX/descendant" "$supervisor" "the descendant PID"
  descendant="$(<"$SANDBOX/descendant")"
  PIDS+=("$descendant")
  # Old code reaps/exits 0 after the first successful scan; it never enters
  # this barrier. Observe liveness as well as the marker, not a fixed delay.
  wait_for_grep_while_live '^fresh-scan-entered$' "$SANDBOX/fresh-scan-entered" "$supervisor" "the post-zombie scan"
  leader="$(<"$SANDBOX/leader")"
  kill -0 "$supervisor" "$descendant"
  state="$(/bin/ps -p "$supervisor" -o stat=)"
  [[ -n "$state" && "$state" != *Z* ]] || false
  state="$(/bin/ps -p "$descendant" -o stat=)"
  [[ -n "$state" && "$state" != *Z* ]] || false
  [[ "$(/bin/ps -p "$leader" -o stat=)" == *Z* ]] || false
  run "${HEAVY[@]}" --status
  [ "$status" -eq 0 ] && [[ "$output" == *"slot 1: held lane=fresh-scan pid=$supervisor"* ]] || { echo "$output"; false; }
  [ "$(cat "$SANDBOX/trace")" = "$(printf '%s\n' fork exec leader-zombie)" ] || { cat "$SANDBOX/trace"; false; }

  touch "$SANDBOX/release-fresh-scan"
  # Do not queue TERM while the fresh scan is still behind its barrier.
  wait_for_grep_while_live '^fresh-scan-released$' "$SANDBOX/fresh-scan-released" "$supervisor" "the fresh-scan release"
  kill -TERM "$supervisor"
  wait "$supervisor" || rc=$?
  [ "$rc" -eq 143 ] || { echo "rc=$rc"; cat "$SANDBOX/fresh-scan.out" "$SANDBOX/trace"; false; }
  pid_gone "$descendant"
  [ "$(cat "$SANDBOX/trace")" = "$(printf '%s\n' fork exec leader-zombie 'signal TERM group' 'signal KILL group' group-empty reap)" ] ||
    { cat "$SANDBOX/trace"; false; }
}

@test "H3: --timeout 1 on sleep 5 exits 124" {
  local start end
  start="$(now)"
  run "${HEAVY[@]}" --timeout 1 -- sleep 5
  end="$(now)"
  [ "$status" -eq 124 ] || { echo "status=$status $output"; false; }
  perl -e 'exit(($ARGV[1] - $ARGV[0]) < 4 ? 0 : 1)' "$start" "$end"
}

@test "H3: the leader stays an unreaped zombie until the group is empty" {
  TRELLIS_HEAVY_TEST_TRACE="$SANDBOX/trace" heavy_bg zombie -- \
    sh -c "(sleep 1.2; touch '$SANDBOX/gc-done') 3>&- & echo \$\$ > '$SANDBOX/leader'; exit 0"
  wait_for_file "$SANDBOX/leader"
  wait_for_file "$SANDBOX/trace"
  [ ! -e "$SANDBOX/gc-done" ]
  [[ "$(ps -o stat= -p "$(cat "$SANDBOX/leader")")" == *Z* ]] || false
  wait "$BG_PID"
  [ -e "$SANDBOX/gc-done" ]
  [ "$(cat "$SANDBOX/trace")" = "$(printf '%s\n' fork exec leader-zombie group-empty reap)" ] || { cat "$SANDBOX/trace"; false; }
}

@test "H3: no group signal is sent after the leader is reaped" {
  TRELLIS_HEAVY_KILL_AFTER=1 TRELLIS_HEAVY_TEST_TRACE="$SANDBOX/trace" run "${HEAVY[@]}" --timeout 1 -- \
    sh -c "(trap '' TERM; exec sleep 30) 3>&- & exit 0"
  [ "$status" -eq 124 ] || {
    echo "status=$status $output"
    [ ! -f "$SANDBOX/trace" ] || cat "$SANDBOX/trace"
    false
  }
  [ "$(cat "$SANDBOX/trace")" = "$(printf '%s\n' fork exec leader-zombie 'signal TERM group' 'signal KILL group' group-empty reap)" ] ||
    { cat "$SANDBOX/trace"; false; }
  [ "$(tail -n 1 "$SANDBOX/trace")" = reap ]
}

@test "H3: exit codes 0, 1 and 3 pass through" {
  local code
  for code in 0 1 3; do
    run "${HEAVY[@]}" -- sh -c "exit $code"
    [ "$status" -eq "$code" ] || { echo "want $code got $status: $output"; false; }
  done
}

# ---------------------------------------------------------------- H4

@test "H4: the info file has four tab-delimited fields and argv round-trips" {
  cat > "$SANDBOX/copy-info.sh" <<'EOF'
#!/bin/bash
cp "$TRELLIS_HEAVY_DIR/slot-$TRELLIS_HEAVY_SLOT.info" "$1"
EOF
  chmod 755 "$SANDBOX/copy-info.sh"
  run "${HEAVY[@]}" --lane lane-h4 -- "$SANDBOX/copy-info.sh" "$SANDBOX/info" "arg with spaces" "it's" $'tab\there' ''
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(wc -l < "$SANDBOX/info")" -eq 1 ]
  [ "$(awk -F'\t' '{ print NF }' "$SANDBOX/info")" -eq 4 ]
  local pid lane started argv
  IFS=$'\t' read -r pid lane started argv < "$SANDBOX/info"
  [[ "$pid" =~ ^[0-9]+$ ]] || false
  [ "$lane" = lane-h4 ]
  [[ "$started" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || false
  eval "set -- $argv"
  [ "$#" -eq 6 ]
  [ "$1" = "$SANDBOX/copy-info.sh" ]
  [ "$3" = "arg with spaces" ]
  [ "$4" = "it's" ]
  [ "$5" = $'tab\there' ]
  [ -z "$6" ]
}

@test "H4: the heartbeat lists only held slots, and unknown without an info file" {
  write_config 2
  heavy_bg holder --lane hb-lane -- sh -c "touch '$SANDBOX/holder-ready'; sleep 3"
  local holder=$BG_PID
  wait_for_file "$SANDBOX/holder-ready"
  hold_slot 2 3
  # A free, retired slot with a stale info file must not be listed.
  : > "$TRELLIS_HEAVY_DIR/slot-3.lock"
  printf '1\tstale\t2026-01-01T00:00:00Z\ttrue\n' > "$TRELLIS_HEAVY_DIR/slot-3.info"
  TRELLIS_HEAVY_TEST_HEARTBEAT=0.3 heavy_bg waiter -- true
  wait_for_grep 'held:' "$SANDBOX/waiter.out"
  local line
  line="$(grep -m1 'held:' "$SANDBOX/waiter.out")"
  [[ "$line" == *"held: 1=hb-lane/$holder 2=unknown" ]] || { echo "$line"; false; }
  [[ "$line" != *"3="* ]] || false
}

# ---------------------------------------------------------------- H5

@test "H5: heavy_slots absent means 2; 1 and 2 validate; 0, -1 and x exit 78" {
  write_config ""
  run "${HEAVY[@]}" --check
  [ "$status" -eq 0 ] && [[ "$output" == *"heavy_slots=2"* ]] || { echo "$output"; false; }
  hold_slot 1 3
  run "${HEAVY[@]}" -- sh -c 'echo "$TRELLIS_HEAVY_SLOT"'
  [ "$status" -eq 0 ] && [ "$output" = 2 ] || { echo "$output"; false; }

  local value
  for value in 1 2; do
    write_config "$value"
    run "${HEAVY[@]}" --check
    [ "$status" -eq 0 ] && [[ "$output" == *"heavy_slots=$value"* ]] || { echo "$value: $output"; false; }
  done
  for value in 0 -1 '"x"'; do
    write_config "$value"
    run "${HEAVY[@]}" --check
    [ "$status" -eq 78 ] || { echo "$value: status=$status $output"; false; }
    [ "${#lines[@]}" -eq 1 ] || { echo "$value: $output"; false; }
    [[ "$output" == *heavy_slots* ]] || { echo "$value: $output"; false; }
  done
}

@test "H5/HA2: the three closed-object validators accept heavy_slots and heavy_light_slots, even bad values" {
  mkdir -p "$SANDBOX/source" "$SANDBOX/projects"
  local value
  for value in 2 0 '"x"'; do
    write_config "$value" "$value"
    run bash -c '. "$1/scripts/lib/trellis-home.sh"; trellis_home_validate_config "$2"' _ "$REPO_ROOT" "$TRELLIS_HOME/config.json"
    [ "$status" -eq 0 ] || { echo "trellis-home $value: $output"; false; }
    run bash -c 'f=$(sed -n "/^launcher_validate_machine_config() {\$/,/^}\$/p" "$1/scripts/trellis-launcher.sh"); eval "$f"
      launcher_validate_machine_config "$2"' _ "$REPO_ROOT" "$TRELLIS_HOME/config.json"
    [ "$status" -eq 0 ] || { echo "launcher $value: $output"; false; }
    run bash -c 'for l in semver trellis-home local-registry attachment health-checks; do . "$1/scripts/lib/$l.sh"; done
      hc_portable_machine_config "$2"' _ "$REPO_ROOT" "$TRELLIS_HOME"
    [ "$status" -eq 0 ] || { echo "health-checks $value: $output"; false; }
  done
  # So do the process-gate overflow tuning keys, whose typing is the supervisor's.
  write_config 2
  for value in 1800 0 '"x"' '{}'; do
    config_set process_gate_max_hold_seconds "$value"
    config_set process_gate_overflow_load_per_cpu "$value"
    config_set process_gate_overflow_disk_floor_gib "$value"
    config_set process_gate_overflow_disk_floor_pct "$value"
    run bash -c '. "$1/scripts/lib/trellis-home.sh"; trellis_home_validate_config "$2"' _ "$REPO_ROOT" "$TRELLIS_HOME/config.json"
    [ "$status" -eq 0 ] || { echo "trellis-home tuning $value: $output"; false; }
    run bash -c 'f=$(sed -n "/^launcher_validate_machine_config() {\$/,/^}\$/p" "$1/scripts/trellis-launcher.sh"); eval "$f"
      launcher_validate_machine_config "$2"' _ "$REPO_ROOT" "$TRELLIS_HOME/config.json"
    [ "$status" -eq 0 ] || { echo "launcher tuning $value: $output"; false; }
    run bash -c 'for l in semver trellis-home local-registry attachment health-checks; do . "$1/scripts/lib/$l.sh"; done
      hc_portable_machine_config "$2"' _ "$REPO_ROOT" "$TRELLIS_HOME"
    [ "$status" -eq 0 ] || { echo "health-checks tuning $value: $output"; false; }
    run "${HEAVY[@]}" --check
    [ "$status" -eq 0 ] || { echo "metadata tuning $value: $output"; false; }
  done
  # The key set is still closed.
  jq '. + {not_a_key: 1}' "$TRELLIS_HOME/config.json" > "$SANDBOX/c" && cat "$SANDBOX/c" > "$TRELLIS_HOME/config.json"
  run bash -c '. "$1/scripts/lib/trellis-home.sh"; trellis_home_validate_config "$2"' _ "$REPO_ROOT" "$TRELLIS_HOME/config.json"
  [ "$status" -ne 0 ]
}

@test "H5: reducing N never evicts, never hands out a retired slot, and --status shows both" {
  write_config 2
  hold_slot 2 30
  local slot2_holder=$HOLD_PID
  write_config 1
  heavy_bg first -- sh -c "echo \"\$TRELLIS_HEAVY_SLOT\" > '$SANDBOX/first-slot'; sleep 1.5"
  local first=$BG_PID
  wait_for_file "$SANDBOX/first-slot"
  [ "$(cat "$SANDBOX/first-slot")" = 1 ]
  run "${HEAVY[@]}" --status
  [[ "$output" == *"slot 1: held lane="* ]] || { echo "$output"; false; }
  [[ "$output" == *"slot 2: held (retired) unknown"* ]] || { echo "$output"; false; }
  # Slot 2 frees while slot 1 is busy: a new run still waits for slot 1.
  kill -KILL "$slot2_holder"
  pid_gone "$slot2_holder"
  heavy_bg second -- sh -c "echo \"\$TRELLIS_HEAVY_SLOT\" > '$SANDBOX/second-slot'"
  local second=$BG_PID
  sleep 0.5
  [ ! -e "$SANDBOX/second-slot" ]
  wait "$first"
  wait "$second"
  [ "$(cat "$SANDBOX/second-slot")" = 1 ]
}

# ---------------------------------------------------------------- H6

# A sealed fixture release carrying the real dispatcher and heavy files, run
# through a copy of the stable launcher, whose env -i allowlist is the thing
# under test.
make_heavy_release() {
  local version=1.2.3 manifest="$SANDBOX/manifest.jsonl"
  RELEASE_DIR="$TRELLIS_HOME/releases/$version"
  PAYLOAD="$RELEASE_DIR/payload"
  mkdir -p "$PAYLOAD/scripts/lib" "$SANDBOX/source" "$SANDBOX/projects" "$SANDBOX/launcher"
  cp "$REPO_ROOT/scripts/trellis" "$REPO_ROOT/scripts/heavy.sh" "$PAYLOAD/scripts/"
  cp "$REPO_ROOT/scripts/lib/heavy-supervisor.pl" "$PAYLOAD/scripts/lib/"
  case "${1:-}" in
    native*) printf '# trellis-payload-capability: exec-snapshot\n' > "$PAYLOAD/scripts/lib/trellis-home.sh" ;;
  esac
  case "${1:-}" in
    native-custom-cli) printf '\n# custom dispatcher bytes\n' >> "$PAYLOAD/scripts/trellis" ;;
    native-custom-heavy) printf '\n# custom argument wrapper bytes\n' >> "$PAYLOAD/scripts/heavy.sh" ;;
    native-custom-supervisor) printf '\n# custom supervisor bytes\n' >> "$PAYLOAD/scripts/lib/heavy-supervisor.pl" ;;
    native-same-length-heavy)
      # Same length, different bytes: the gate must compare content (F3).
      perl -0pi -e 's/a machine-wide slot gate/a MACHINE-wide slot gate/ or die' "$PAYLOAD/scripts/heavy.sh" ;;
    native-fd-probe-cli)
      # A non-heavy CLI route whose workload reports its descriptors.
      python3 -I - "$PAYLOAD/scripts/trellis" "$FD_PROBE" <<'PY'
import pathlib,sys
p=pathlib.Path(sys.argv[1]);s=p.read_text();head,rest=s.split("\n",1)
p.write_text(head+"\n"+'[ "${1:-}" = fd-probe ] && exec /usr/bin/perl -MPOSIX -e \''+sys.argv[2]+'\'\n'+rest)
PY
      ;;
    native-old-supervisor)
      make_legacy_heavy_supervisor "$PAYLOAD/scripts/lib/heavy-supervisor.pl"
      ;;
  esac
  chmod 755 "$PAYLOAD/scripts/trellis" "$PAYLOAD/scripts/heavy.sh"
  [ "${1:-}" != native-heavy-not-executable ] || chmod 644 "$PAYLOAD/scripts/heavy.sh"
  python3 "$REPO_ROOT/scripts/tests/helpers/fixture-tree-manifest.py" "$PAYLOAD" > "$manifest"
  jq -n --arg version "$version" --slurpfile tree "$manifest" '
    {schema_version: 1, version: $version, tag: ("v" + $version),
     commit: "0000000000000000000000000000000000000000", remote: "fixture://release", tree: $tree}
  ' > "$RELEASE_DIR/release.json"
  find "$PAYLOAD" -type f -exec chmod a-w {} +
  find "$PAYLOAD" -type d -exec chmod a-w {} +
  chmod a-w "$RELEASE_DIR/release.json" "$RELEASE_DIR"
  LAUNCHER="$SANDBOX/launcher/trellis"
  cp "$REPO_ROOT/scripts/trellis-launcher.sh" "$LAUNCHER"
  chmod 755 "$LAUNCHER"
}

native_heavy_release() {
  make_heavy_release native
  pin_native_launcher
  # A cold stamp miss deliberately keeps full canonical verification/startup.
  run native_bounded "$LAUNCHER" heavy -- /bin/sh -c 'ps -p "$PPID" -o command='
  [ "$status" -eq 0 ] || { echo "$status: $output"; false; }
  [[ "$output" == *'heavy-supervisor.pl run heavy - 0'* ]] || { echo "cold path was not canonical: $output"; false; }
}

@test "T60 warm launcher starts captured Perl directly without CLI or heavy.sh hops" {
  native_heavy_release
  run native_bounded "$LAUNCHER" heavy --lane native-probe -- /bin/sh -c 'ps -p "$PPID" -o command='
  [ "$status" -eq 0 ] || { echo "$status: $output"; false; }
  [[ "$output" == *'/usr/bin/perl -- /dev/fd/'*' run heavy native-probe 0'* ]] || { echo "not direct captured supervisor: $output"; false; }
  [[ "$output" != *'heavy-supervisor.pl'* ]] || { echo "$output"; false; }
}

@test "T60 warm launcher preserves stdin caller env child statuses and timeout" {
  native_heavy_release
  run native_bounded /bin/bash -c 'printf "original heavy input\n" | "$1" heavy -- cat' _ "$LAUNCHER"
  [ "$status" -eq 0 ] && [ "$output" = 'original heavy input' ] || { echo "$status: $output"; false; }
  run native_bounded env HEAVY_CALLER_ONLY='kept value' DOCKER_HOST=unix:///tmp/fixture.sock "$LAUNCHER" heavy -- /bin/sh -c 'printf "%s:%s:%s" "$HEAVY_CALLER_ONLY" "$DOCKER_HOST" "${TRELLIS_VERIFIED_PAYLOAD-unset}"'
  [ "$status" -eq 0 ] && [ "$output" = 'kept value:unix:///tmp/fixture.sock:unset' ] || { echo "$status: $output"; false; }
  run native_bounded "$LAUNCHER" heavy -- /bin/sh -c 'exit 3'
  [ "$status" -eq 3 ] || { echo "$status: $output"; false; }
  run native_bounded "$LAUNCHER" heavy -- no-such-t60-command
  [ "$status" -eq 127 ] || { echo "$status: $output"; false; }
  run native_bounded env TRELLIS_HEAVY_KILL_AFTER=0.1 "$LAUNCHER" heavy --timeout 1 -- sleep 5
  [ "$status" -eq 124 ] || { echo "$status: $output"; false; }
  [ -z "$(find "$TRELLIS_HOME/state/scratch" -mindepth 1 -print)" ]
  [ -z "$(find "$TRELLIS_HEAVY_DIR" \( -name '*.token' -o -name '*.info' \) -print)" ]
}

@test "T60 launcher queues INT TERM HUP QUIT before native spawn without running workload" {
  native_heavy_release
  local sig want rc launcher
  for sig in INT TERM HUP QUIT; do
    case "$sig" in INT) want=130 ;; TERM) want=143 ;; HUP) want=129 ;; QUIT) want=131 ;; esac
    env TRELLIS_HEAVY_TEST_PAUSE=launcher-startup /usr/bin/perl -e '$SIG{INT}=$SIG{QUIT}="DEFAULT"; exec { $ARGV[0] } @ARGV' \
      "$LAUNCHER" heavy -- /bin/sh -c 'echo ran > "$HOME/t60-ran"' > "$SANDBOX/pre-$sig.log" 2>&1 3>&- &
    launcher=$!; PIDS+=("$launcher")
    wait_for_grep 'test pause launcher-startup' "$SANDBOX/pre-$sig.log"
    kill -s "$sig" "$launcher"
    rc=0; wait "$launcher" || rc=$?
    [ "$rc" -eq "$want" ] || { echo "$sig: $rc"; cat "$SANDBOX/pre-$sig.log"; false; }
    [ ! -e "$HOME/t60-ran" ]
    [ -z "$(find "$TRELLIS_HOME/state/scratch" -mindepth 1 -print)" ]
  done
}

@test "T60 queued INT TERM HUP QUIT keep their status when scratch admission fails" {
  native_heavy_release
  local sig want rc launcher
  for sig in INT TERM HUP QUIT; do
    case "$sig" in INT) want=130 ;; TERM) want=143 ;; HUP) want=129 ;; QUIT) want=131 ;; esac
    env TRELLIS_HEAVY_TEST_PAUSE=launcher-startup /usr/bin/perl -e '$SIG{INT}=$SIG{QUIT}="DEFAULT"; exec { $ARGV[0] } @ARGV' \
      "$LAUNCHER" heavy -- /bin/sh -c 'echo ran > "$HOME/t60-ran"' > "$SANDBOX/fail-$sig.log" 2>&1 3>&- &
    launcher=$!; PIDS+=("$launcher")
    wait_for_grep 'test pause launcher-startup' "$SANDBOX/fail-$sig.log"
    chmod 777 "$TRELLIS_HOME/state/scratch"
    kill -s "$sig" "$launcher"
    rc=0; wait "$launcher" || rc=$?
    chmod 700 "$TRELLIS_HOME/state/scratch"
    grep -q 'not private' "$SANDBOX/fail-$sig.log" || { cat "$SANDBOX/fail-$sig.log"; false; }
    [ "$rc" -eq "$want" ] || { echo "$sig: $rc (want $want)"; cat "$SANDBOX/fail-$sig.log"; false; }
    [ ! -e "$HOME/t60-ran" ]
  done
}

@test "T60 launcher forwards ready signals and leaves no managed process or token" {
  native_heavy_release
  local sig want rc launcher pgid started ended
  for sig in INT TERM HUP QUIT; do
    case "$sig" in INT) want=130 ;; TERM) want=143 ;; HUP) want=129 ;; QUIT) want=131 ;; esac
    "$LAUNCHER" heavy -- /bin/sh -c 'echo $$ > "$HOME/t60-pgid"; sleep 30 & wait' > "$SANDBOX/post-$sig.log" 2>&1 3>&- &
    launcher=$!; PIDS+=("$launcher")
    wait_for_file "$HOME/t60-pgid"; pgid="$(cat "$HOME/t60-pgid")"; PIDS+=("$pgid")
    started="$(now)"
    kill -s "$sig" "$launcher"
    rc=0; wait "$launcher" || rc=$?
    ended="$(now)"
    awk -v start="$started" -v end="$ended" 'BEGIN { exit ((end-start) < 5 ? 0 : 1) }' || {
      echo "$sig managed teardown exceeded five seconds: $started -> $ended"
      false
    }
    [ "$rc" -eq "$want" ] || { echo "$sig: $rc"; cat "$SANDBOX/post-$sig.log"; false; }
    run pgrep -g "$pgid"
    [ "$status" -eq 1 ] || {
      echo "managed group remains: $output"
      kill -KILL -- "-$pgid" 2>/dev/null || true
      false
    }
    [ -z "$(find "$TRELLIS_HEAVY_DIR" \( -name '*.token' -o -name '*.info' \) -print)" ]
    [ -z "$(find "$TRELLIS_HOME/state/scratch" -mindepth 1 -print)" ]
    rm -f "${HOME:?}/t60-pgid"
  done
}

@test "T60 missing optional companion retains the complete canonical heavy route" {
  make_heavy_release native
  run native_bounded "$LAUNCHER" heavy -- /bin/sh -c 'ps -p "$PPID" -o command='
  [ "$status" -eq 0 ] || { echo "$status: $output"; false; }
  [[ "$output" == *'heavy-supervisor.pl run heavy - 0'* ]] || { echo "$output"; false; }
  [[ "$output" != *'/usr/bin/perl -- /dev/fd/'* ]] || { echo "$output"; false; }
}

assert_custom_heavy_stays_canonical() {
  make_heavy_release "$1"
  pin_native_launcher
  local attempt
  for attempt in cold warm; do
    run native_bounded "$LAUNCHER" heavy -- /bin/sh -c 'ps -p "$PPID" -o command='
    [ "$status" -eq 0 ] || { echo "$attempt: $status: $output"; false; }
    [[ "$output" == *'heavy-supervisor.pl run heavy - 0'* ]] || { echo "$output"; false; }
    [[ "$output" != *'/usr/bin/perl -- /dev/fd/'* ]] || { echo "$output"; false; }
  done
}

@test "T60 custom dispatcher retains complete canonical enforcement" {
  assert_custom_heavy_stays_canonical native-custom-cli
}

@test "T60 custom heavy wrapper retains complete canonical enforcement" {
  assert_custom_heavy_stays_canonical native-custom-heavy
}

@test "T60 custom supervisor retains complete canonical enforcement" {
  assert_custom_heavy_stays_canonical native-custom-supervisor
}

@test "T60 old supervisor without QUIT handling stays canonical and its holder survives" {
  assert_custom_heavy_stays_canonical native-old-supervisor
  local launcher holder pgid rc route expected='' reference="$SANDBOX/pre-t60-canonical"
  cp "$LAUNCHER" "$reference"
  # Restore the pre-T60 heavy decision (return10) without duplicating the
  # unchanged canonical implementation or relying on Git inside archive tests.
  python3 -I - "$reference" <<'PY'
import pathlib,sys
p=pathlib.Path(sys.argv[1]);s=p.read_text();old='launcher_native_run_if_available() {\n';assert s.count(old)==1
p.write_text(s.replace(old,old+'  return 10 # pre-T60 canonical heavy selection\n',1))
PY
  for route in "$reference" "$LAUNCHER"; do
    "$route" heavy -- /bin/sh -c 'echo "$PPID" > "$HOME/old-holder"; echo $$ > "$HOME/old-pgid"; while [ ! -e "$HOME/old-release" ]; do sleep 0.05; done' > "$SANDBOX/old-quit.log" 2>&1 3>&- &
    launcher=$!; PIDS+=("$launcher")
    wait_for_file "$HOME/old-holder"; wait_for_file "$HOME/old-pgid"
    holder="$(cat "$HOME/old-holder")"; pgid="$(cat "$HOME/old-pgid")"; PIDS+=("$holder" "$pgid")
    kill -QUIT "$launcher"
    sleep 0.2
    if ! kill -0 "$holder" 2>/dev/null || ! kill -0 "$launcher" 2>/dev/null; then
      kill -KILL -- "-$pgid" 2>/dev/null || true
      echo 'old holder was killed/abandoned by native QUIT forwarding'
      false
    fi
    touch "$HOME/old-release"
    rc=0; wait "$launcher" || rc=$?
    if [ -z "$expected" ]; then expected="$rc"; fi
    [ "$rc" -eq "$expected" ] || { echo "QUIT canonical=$expected native=$rc: $(cat "$SANDBOX/old-quit.log")"; false; }
    run pgrep -g "$pgid"
    [ "$status" -eq 1 ] || { echo "old managed group remains: $output"; false; }
    [ -z "$(find "$TRELLIS_HEAVY_DIR" \( -name '*.token' -o -name '*.info' \) -print)" ]
    [ -z "$(find "$TRELLIS_HOME/state/scratch" -mindepth 1 -print)" ]
    rm -f "${HOME:?}/old-holder" "${HOME:?}/old-pgid" "${HOME:?}/old-release"
  done
}

@test "T60 warm and canonical heavy agree on stdin environment options and child status" {
  native_heavy_release
  local canonical="$SANDBOX/canonical-launcher" code expected expected_output
  cp "$LAUNCHER" "$canonical"
  python3 -I - "$canonical" <<'PY'
import pathlib,sys
p=pathlib.Path(sys.argv[1]);s=p.read_text();old='launcher_native_run_if_available() {\n';assert s.count(old)==1
p.write_text(s.replace(old,old+'  return 10 # test-only canonical reference, never production\n',1))
PY
  for code in 0 3 7 124 125 126 127 255; do
    run native_bounded "$canonical" heavy --light --lane=paired --timeout=0 -- /bin/sh -c 'printf "%s:%s:%s" "$1" "$TRELLIS_HEAVY_POOL" "${TRELLIS_VERIFIED_PAYLOAD-unset}"; exit "$1"' _ "$code"
    expected="$status"; expected_output="$output"
    [ "$expected" -eq "$code" ] || { echo "canonical: $expected: $expected_output"; false; }
    run native_bounded "$LAUNCHER" heavy --light --lane=paired --timeout=0 -- /bin/sh -c 'printf "%s:%s:%s" "$1" "$TRELLIS_HEAVY_POOL" "${TRELLIS_VERIFIED_PAYLOAD-unset}"; exit "$1"' _ "$code"
    [ "$status" -eq "$expected" ] && [ "$output" = "$expected_output" ] || { echo "$code: $status: $output versus $expected: $expected_output"; false; }
  done
  for canonical in "$canonical" "$LAUNCHER"; do
    # Preserve the existing Perl truthiness of a zero-padded timeout too:
    # "000" is truthy but numerically zero, so it is an immediate timeout.
    run native_bounded "$canonical" heavy --timeout=000 -- sleep 5
    [ "$status" -eq 124 ] || { echo "$status: $output"; false; }
    run native_bounded /bin/bash -c 'printf "paired stdin\n" | "$1" heavy -- cat' _ "$canonical"
    [ "$status" -eq 0 ] && [ "$output" = 'paired stdin' ] || { echo "$status: $output"; false; }
  done
}

@test "T60 native readiness failure exits 5 before any workload" {
  native_heavy_release
  run native_bounded env TRELLIS_HEAVY_TEST_FAIL=launcher-ready "$LAUNCHER" heavy -- /bin/sh -c 'echo ran > "$HOME/t60-ready-ran"'
  [ "$status" -eq 5 ] || { echo "$status: $output"; false; }
  [ ! -e "$HOME/t60-ready-ran" ]
  [ -z "$(find "$TRELLIS_HOME/state/scratch" -mindepth 1 -print)" ]
}

@test "T60 installed postflight failure preserves higher child status and removes scratch" {
  native_heavy_release
  local child expected
  for child in 0 7; do
    chmod a-w "$PAYLOAD/scripts/heavy.sh"
    run native_bounded "$LAUNCHER" heavy -- true
    [ "$status" -eq 0 ] || { echo "$status: $output"; false; }
    run native_bounded "$LAUNCHER" heavy -- /bin/sh -c 'chmod u+w "$TRELLIS_HOME/releases/1.2.3/payload/scripts/heavy.sh"; exit "$1"' _ "$child"
    expected=4; [ "$child" -le 4 ] || expected="$child"
    [ "$status" -eq "$expected" ] || { echo "$status: $output"; false; }
    [ -z "$(find "$TRELLIS_HOME/state/scratch" -mindepth 1 -print)" ]
    [ -z "$(find "$TRELLIS_HEAVY_DIR" \( -name '*.token' -o -name '*.info' \) -print)" ]
  done
}

# T60 F1: nested calls in production resolve `trellis` to the installed
# launcher, so the native routes must keep the caller's descriptors (the outer
# slot lock is usually fd 64) exactly as the shell route does.
nested_through_launcher() {
  printf '#!/bin/bash\nexec %q "$@"\n' "$LAUNCHER" > "$SANDBOX/bin/trellis"
  chmod 755 "$SANDBOX/bin/trellis"
}

assert_native_nested_parity() {
  local probe start end
  probe="$(report_marker)"
  write_config 2
  run native_bounded "$LAUNCHER" heavy --timeout 10 -- trellis heavy -- sh -c "$probe"
  [ "$status" -eq 0 ] || { echo "$1 heavy-in-heavy: $status $output"; false; }
  [ "$output" = "$(printf '%s\n' caller-group 'pool=heavy slot=1')" ] || { echo "$1 heavy-in-heavy: $output"; false; }
  # H7: N=1 nested call must not wait for its own outer slot.
  write_config 1
  start="$(now)"
  run native_bounded "$LAUNCHER" heavy --timeout 8 -- trellis heavy -- sh -c "$probe"
  end="$(now)"
  [ "$status" -eq 0 ] || { echo "$1 H7 N=1: $status $output"; false; }
  [ "$output" = "$(printf '%s\n' caller-group 'pool=heavy slot=1')" ] || { echo "$1 H7 N=1: $output"; false; }
  perl -e 'exit(($ARGV[1] - $ARGV[0]) < 6 ? 0 : 1)' "$start" "$end" || { echo "$1 H7 waited for its own slot"; false; }
  # T18: gate inside gate keeps the reserved slot 0.
  run native_bounded "$LAUNCHER" heavy --lane process-gate --timeout 8 -- trellis heavy --lane process-gate -- sh -c "$probe"
  [ "$status" -eq 0 ] || { echo "$1 gate-in-gate: $status $output"; false; }
  [[ "$output" == *"$(printf '\n%s\n%s' caller-group 'pool=heavy slot=0')" ]] || { echo "$1 gate-in-gate: $output"; false; }
  # T18: gate inside an ordinary lane is refused, never admitted to slot 0.
  run native_bounded "$LAUNCHER" heavy --timeout 8 -- trellis heavy --lane process-gate -- touch "$SANDBOX/gate-launched"
  [ "$status" -eq 2 ] || { echo "$1 gate-in-lane: $status $output"; false; }
  [[ "$output" == *"run process-gate outside the enclosing ordinary heavy/light wrapper"* ]] || { echo "$output"; false; }
  [ ! -e "$SANDBOX/gate-launched" ]
  # HA4: heavy -> light -> heavy with the only light slot held elsewhere.
  write_config 1 1
  hold_slot 1 30 light
  run native_bounded "$LAUNCHER" heavy --timeout 8 -- trellis heavy --light -- trellis heavy -- sh -c "$probe"
  [ "$status" -eq 0 ] || { echo "$1 HA4 chain: $status $output"; false; }
  [ "$output" = "$(printf '%s\n' caller-group 'pool=heavy slot=1')" ] || { echo "$1 HA4 chain: $output"; false; }
  kill -KILL "$HOLD_PID"
  [ -z "$(find "$TRELLIS_HEAVY_DIR" \( -name '*.token' -o -name '*.info' \) -print)" ]
  [ -z "$(find "$TRELLIS_HOME/state/scratch" -mindepth 1 -print)" ]
}

@test "T60 nested heavy through the native fast-path launcher keeps verified nesting (T18 H7 HA4)" {
  native_heavy_release
  nested_through_launcher
  run native_bounded "$LAUNCHER" heavy -- /bin/sh -c 'ps -p "$PPID" -o command='
  [[ "$output" == *'run heavy - 0'* && "$output" != *'heavy-supervisor.pl'* ]] || { echo "not the fast path: $output"; false; }
  assert_native_nested_parity fast-path
}

@test "T60 nested heavy through the native canonical fallback keeps verified nesting (T18 H7 HA4)" {
  assert_custom_heavy_stays_canonical native-custom-supervisor
  nested_through_launcher
  assert_native_nested_parity native-canonical
}

# Lists every open descriptor above 2 except the supervisor's own slot lock
# (TRELLIS_HEAVY_FD, which the workload inherits by design). The workload is
# Perl itself, so no helper process adds descriptors of its own.
FD_PROBE='for (3..1023) { next if $_ eq ($ENV{TRELLIS_HEAVY_FD} // ""); my $d = POSIX::dup($_); next unless defined $d; POSIX::close($d); print "$_\n" }'

fd_probe_with_caller_descriptors() {
  [ "$1" = native_bounded ] || return 2
  shift
  # Descriptor parity is independent of the runner's unrelated environment.
  # In particular, a large environment can make the test-only grep -q hook
  # close its pipe early and put a Broken pipe diagnostic in Bats' output.
  local name
  local -a probe_env=("HOME=$HOME" "TRELLIS_HOME=$TRELLIS_HOME" "TMPDIR=$TMPDIR" "PATH=$PATH"
    "TRELLIS_HEAVY_TEST=$TRELLIS_HEAVY_TEST" "TRELLIS_HEAVY_DIR=$TRELLIS_HEAVY_DIR"
    "TRELLIS_HEAVY_TEST_POLL=$TRELLIS_HEAVY_TEST_POLL")
  for name in LANG LC_ALL GIT_CONFIG_GLOBAL GIT_CONFIG_NOSYSTEM GIT_OPTIONAL_LOCKS \
    TRELLIS_TEST_GIT_FENCE_ROOT TRELLIS_TEST_REAL_GIT TRELLIS_TEST_REAL_MKTEMP TRELLIS_TEST_REAL_PYTHON; do
    [ -z "${!name:-}" ] || probe_env+=("$name=${!name}")
  done
  native_bounded /usr/bin/env -i "${probe_env[@]}" "$@" \
    3>&- 5<"$SANDBOX/fd-five" 64<"$SANDBOX/fd-sixty-four" 71<"$SANDBOX/fd-seventy-one"
}

assert_fd_parity() {
  local family="$1" reference="$2" expected
  shift 2
  printf five > "$SANDBOX/fd-five"; printf lock > "$SANDBOX/fd-sixty-four"; printf seventy > "$SANDBOX/fd-seventy-one"
  local fd route
  # The caller's own set (bats may hold more than the three opened here).
  run fd_probe_with_caller_descriptors native_bounded /usr/bin/perl -MPOSIX -e "$FD_PROBE"
  expected="$output"
  for route in caller "$reference"; do
    [ "$route" = caller ] || run fd_probe_with_caller_descriptors native_bounded "$reference" "$@"
    [ "$status" -eq 0 ] || { echo "$family $route: $status $output"; false; }
    for fd in 5 64 71; do
      grep -qx "$fd" <<<"$output" || { echo "$family $route lacks caller fd $fd: $output"; false; }
    done
  done
  run fd_probe_with_caller_descriptors native_bounded "$LAUNCHER" "$@"
  [ "$status" -eq 0 ] || { echo "$family native: $status $output"; false; }
  [ "$output" = "$expected" ] || { echo "$family native descriptors differ from the caller's: $output"; false; }
}

shell_reference_launcher() {
  cp "$LAUNCHER" "$SANDBOX/shell-reference"
  python3 -I - "$SANDBOX/shell-reference" <<'PY'
import pathlib,sys
p=pathlib.Path(sys.argv[1]);s=p.read_text();old='launcher_native_run_if_available() {\n';assert s.count(old)==1
p.write_text(s.replace(old,old+'  return 10 # test-only shell route reference\n',1))
PY
}

@test "T60 fd parity caller excludes unrelated runner environment" {
  local T152_FD_PROBE_NOISE
  T152_FD_PROBE_NOISE="$(printf '%065536d' 0)"
  export T152_FD_PROBE_NOISE
  : > "$SANDBOX/fd-five"; : > "$SANDBOX/fd-sixty-four"; : > "$SANDBOX/fd-seventy-one"
  run fd_probe_with_caller_descriptors native_bounded /usr/bin/env
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" != *T152_FD_PROBE_NOISE=* ]] || { echo 'fd probe inherited unrelated runner environment'; false; }
  [[ "$output" == *TRELLIS_HEAVY_TEST=1* ]] || { echo 'fd probe lost its test switch'; false; }
  [[ "$output" == *"TRELLIS_HEAVY_DIR=$TRELLIS_HEAVY_DIR"* ]] || { echo 'fd probe lost its private slot directory'; false; }
}

@test "T60 fd parity: native heavy fast path passes exactly the caller descriptors" {
  native_heavy_release
  shell_reference_launcher
  assert_fd_parity heavy-fast "$SANDBOX/shell-reference" heavy -- /usr/bin/perl -MPOSIX -e "$FD_PROBE"
  run native_bounded "$LAUNCHER" heavy -- /bin/sh -c 'ps -p "$PPID" -o command=' 64<"$SANDBOX/fd-sixty-four"
  [[ "$output" == *'/usr/bin/perl -- /dev/fd/'*' run heavy'* && "$output" != *'/dev/fd/64 '* ]] || { echo "carrier must avoid a caller fd 64: $output"; false; }
}

@test "T60 fd parity: native embedded canonical body passes exactly the caller descriptors" {
  assert_custom_heavy_stays_canonical native-custom-supervisor
  shell_reference_launcher
  assert_fd_parity canonical-body "$SANDBOX/shell-reference" heavy -- /usr/bin/perl -MPOSIX -e "$FD_PROBE"
}

@test "T60 fd parity: native canonical pipe transport passes exactly the caller descriptors" {
  native_heavy_release
  shell_reference_launcher
  # A floating schema literal needs canonical numeric admission (run_canonical).
  chmod u+w "$TRELLIS_HOME/config.json"
  perl -0pi -e 's/"schema_version": 1,/"schema_version": 1.0,/ or die' "$TRELLIS_HOME/config.json"
  chmod 600 "$TRELLIS_HOME/config.json"
  assert_fd_parity canonical-pipe "$SANDBOX/shell-reference" heavy -- /usr/bin/perl -MPOSIX -e "$FD_PROBE"
}

@test "T60 fd parity: native warm CLI route passes exactly the caller descriptors" {
  make_heavy_release native-fd-probe-cli
  pin_native_launcher
  shell_reference_launcher
  run native_bounded "$LAUNCHER" fd-probe
  [ "$status" -eq 0 ] || { echo "cold: $status $output"; false; }
  assert_fd_parity warm-cli "$SANDBOX/shell-reference" fd-probe
}

@test "T60 non-executable heavy wrapper keeps the canonical outcome on warm calls" {
  make_heavy_release native-heavy-not-executable
  pin_native_launcher
  local attempt
  for attempt in cold warm; do
    run native_bounded "$LAUNCHER" heavy -- true
    [ "$status" -ne 0 ] && [[ "$output" == *'heavy.sh'* ]] || { echo "$attempt: $status: $output"; false; }
  done
}

@test "T60 same-length heavy wrapper edit retains complete canonical enforcement" {
  assert_custom_heavy_stays_canonical native-same-length-heavy
}

@test "H6: the caller's variables, PATH entry and DOCKER_HOST reach the child through the launcher" {
  make_heavy_release
  mkdir -p "$SANDBOX/caller-bin"
  cat > "$SANDBOX/caller-bin/caller-only-tool" <<'EOF'
#!/bin/sh
printf 'custom=%s\ndocker=%s\npayload=%s\nslot=%s\n' "${HEAVY_CALLER_ONLY-unset}" "${DOCKER_HOST-unset}" \
  "${TRELLIS_VERIFIED_PAYLOAD-unset}" "${TRELLIS_HEAVY_SLOT-unset}"
EOF
  chmod 755 "$SANDBOX/caller-bin/caller-only-tool"
  run env PATH="$SANDBOX/caller-bin:$PATH" HEAVY_CALLER_ONLY='kept value' DOCKER_HOST=unix:///tmp/heavy-docker.sock \
    "$LAUNCHER" heavy --lane h6 -- caller-only-tool
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"custom=kept value"* ]] || { echo "$output"; false; }
  [[ "$output" == *"docker=unix:///tmp/heavy-docker.sock"* ]] || { echo "$output"; false; }
  [[ "$output" == *"payload=unset"* ]] || { echo "$output"; false; }
  [[ "$output" == *"slot=1"* ]] || { echo "$output"; false; }
}

@test "H6: the launcher forwards TERM to a heavy run instead of waiting it out" {
  make_heavy_release
  "$LAUNCHER" heavy -- sh -c "echo \$\$ > '$SANDBOX/leader'; exec sleep 30" > "$SANDBOX/launcher.out" 2>&1 3>&- &
  local launcher=$!
  PIDS+=("$launcher")
  wait_for_file "$SANDBOX/leader"
  local start end rc=0
  start="$(now)"
  kill -TERM "$launcher"
  wait "$launcher" || rc=$?
  end="$(now)"
  [ "$rc" -eq 143 ] || { echo "rc=$rc"; cat "$SANDBOX/launcher.out"; false; }
  perl -e 'exit(($ARGV[1] - $ARGV[0]) < 5 ? 0 : 1)' "$start" "$end"
  pid_gone "$(cat "$SANDBOX/leader")" 1
}

@test "H6: a signal before the launcher's child resets INT is queued and forwarded as itself (INT 130, HUP 129)" {
  make_heavy_release
  local sig want rc
  for sig in INT HUP; do
    case "$sig" in INT) want=130 ;; HUP) want=129 ;; esac
    : > "$SANDBOX/launcher-$sig.out"
    # Bats background jobs ignore INT; a detached test runner may ignore HUP.
    # Restore both defaults before Bash, which cannot trap ignored-on-entry signals.
    TRELLIS_HEAVY_TEST_PAUSE=launcher-startup perl -e '$SIG{INT} = $SIG{HUP} = "DEFAULT"; exec { $ARGV[0] } @ARGV' \
      "$LAUNCHER" heavy -- sleep 5 > "$SANDBOX/launcher-$sig.out" 2>&1 3>&- &
    local launcher=$!
    PIDS+=("$launcher")
    wait_for_grep 'test pause launcher-startup' "$SANDBOX/launcher-$sig.out"
    kill -s "$sig" "$launcher"
    rc=0
    wait "$launcher" || rc=$?
    [ "$rc" -eq "$want" ] || { echo "$sig: rc=$rc want=$want"; cat "$SANDBOX/launcher-$sig.out"; false; }
  done
}

@test "H6: a launcher that predates heavy is refused rather than stripping the caller env" {
  run env TRELLIS_VERIFIED_PAYLOAD="$SANDBOX/payload" "${HEAVY[@]}" --check
  [ "$status" -eq 78 ] || { echo "$output"; false; }
  [[ "$output" == *"predates trellis heavy"* ]] || { echo "$output"; false; }
}

# ---------------------------------------------------------------- H7

@test "H7: a nested call with N=1 times out with 124, no deadlock, no new group" {
  write_config 1
  local start end
  cat > "$SANDBOX/inner.sh" <<EOF
#!/bin/sh
ps -o pgid= -p \$\$ | tr -d ' ' > '$SANDBOX/inner-pgid'
exec sleep 5
EOF
  chmod 755 "$SANDBOX/inner.sh"
  start="$(now)"
  run "${HEAVY[@]}" -- sh -c "ps -o pgid= -p \$\$ | tr -d ' ' > '$SANDBOX/outer-pgid'; trellis heavy --timeout 1 -- '$SANDBOX/inner.sh'"
  end="$(now)"
  [ "$status" -eq 124 ] || { echo "status=$status $output"; false; }
  perl -e 'exit(($ARGV[1] - $ARGV[0]) < 4 ? 0 : 1)' "$start" "$end"
  [ -s "$SANDBOX/inner-pgid" ]
  [ "$(cat "$SANDBOX/inner-pgid")" = "$(cat "$SANDBOX/outer-pgid")" ]
}

@test "H7: an outer timeout around a nested TERM-ignoring leaf removes every pid and frees the slot" {
  write_config 1
  TRELLIS_HEAVY_KILL_AFTER=1 run "${HEAVY[@]}" --timeout 1 -- \
    trellis heavy -- sh -c "trap '' TERM; echo \$PPID > '$SANDBOX/inner'; echo \$\$ > '$SANDBOX/leaf'; sleep 30"
  [ "$status" -eq 124 ] || { echo "status=$status $output"; false; }
  pid_gone "$(cat "$SANDBOX/inner")" 1
  pid_gone "$(cat "$SANDBOX/leaf")" 1
  run "${HEAVY[@]}" --status
  [[ "$output" == *"slot 1: free"* ]] || { echo "$output"; false; }
}

@test "H7: a timeout also stops task groups the workload started, TERM-ignoring ones included" {
  local kind
  write_config 1
  cat > "$SANDBOX/runner.pl" <<'PL'
use strict; use warnings; use POSIX ();
my $dir = shift;
for my $kind (qw(plain stubborn)) {
  my $pid = fork();
  next if $pid;
  setpgrp(0, 0);
  # Never hold the test's output open: a survivor must fail the test, not hang it.
  open(STDOUT, '>', '/dev/null'); open(STDERR, '>', '/dev/null');
  POSIX::close($_) for 3 .. 9;
  $SIG{TERM} = 'IGNORE' if $kind eq 'stubborn';
  open(my $fh, '>', "$dir/$kind.tmp") or die; print $fh "$$\n"; close $fh;
  rename "$dir/$kind.tmp", "$dir/$kind.pid";
  sleep 1 for 1 .. 60;
  exit;
}
sleep 60;
PL
  TRELLIS_HEAVY_KILL_AFTER=1 run "${HEAVY[@]}" --timeout 2 -- perl "$SANDBOX/runner.pl" "$SANDBOX"
  for kind in plain stubborn; do PIDS+=("$(cat "$SANDBOX/$kind.pid")"); done
  [ "$status" -eq 124 ] || { echo "status=$status $output"; false; }
  for kind in plain stubborn; do
    pid_gone "$(cat "$SANDBOX/$kind.pid")" 1 || { echo "$kind task group survived the timeout"; false; }
  done
}

@test "H7: a workload that ends by itself keeps the separate groups it started" {
  write_config 1
  run "${HEAVY[@]}" --timeout 20 -- perl -e '
    if (!(my $pid = fork())) { setpgrp(0, 0); open(STDOUT, ">", "/dev/null"); open(STDERR, ">", "/dev/null"); open(my $f, ">", $ARGV[0]); print $f $$; close $f; sleep 30; exit }
    select(undef, undef, undef, 0.05) until -s $ARGV[0]; exit 0' "$SANDBOX/daemon.pid"
  PIDS+=("$(cat "$SANDBOX/daemon.pid")")
  [ "$status" -eq 0 ] || { echo "status=$status $output"; false; }
  kill -0 "$(cat "$SANDBOX/daemon.pid")"
}

# The child reports whether it runs in a group of its own (an acquired call)
# or in its caller's group (a verified nested call).
report_group() {
  printf '%s\n' "sp=\$(ps -o pgid= -p \$\$ | tr -d ' '); if [ \"\$sp\" = \$\$ ]; then echo own-group; else echo caller-group; fi"
}

# spoof_suite POOL PREFIX [--light]  — the H7 spoofs against one pool's files.
spoof_suite() {
  local pool="$1" prefix="$2" id probe
  shift 2
  probe="$(report_group)"
  [ -d "$TRELLIS_HEAVY_DIR" ] || mkdir -m 700 "$TRELLIS_HEAVY_DIR"
  : > "$TRELLIS_HEAVY_DIR/$prefix-1.lock"
  id="$(perl -e '@s = stat($ARGV[0]); print "$s[0]:$s[1]"' "$TRELLIS_HEAVY_DIR")"

  # Positive control: a genuine nested call runs in the caller's group.
  run "${HEAVY[@]}" "$@" -- trellis heavy "$@" -- sh -c "$probe"
  [ "$output" = caller-group ] || { echo "$pool control: $output"; false; }

  # No descriptor.
  run env TRELLIS_HEAVY_POOL="$pool" TRELLIS_HEAVY_SLOT=1 TRELLIS_HEAVY_DIR_ID="$id" "${HEAVY[@]}" "$@" -- sh -c "$probe"
  [ "$output" = own-group ] || { echo "$pool no fd: $output"; false; }
  # A descriptor on another file.
  : > "$SANDBOX/other-file"
  run bash -c 'exec 77<>"$1"; shift; exec env TRELLIS_HEAVY_FD=77 TRELLIS_HEAVY_SLOT=1 "$@"' _ \
    "$SANDBOX/other-file" TRELLIS_HEAVY_POOL="$pool" TRELLIS_HEAVY_DIR_ID="$id" "${HEAVY[@]}" "$@" -- sh -c "$probe"
  [ "$output" = own-group ] || { echo "$pool other file: $output"; false; }
  # The right slot file, the wrong directory identity.
  run bash -c 'exec 77<>"$1"; shift; exec env TRELLIS_HEAVY_FD=77 TRELLIS_HEAVY_SLOT=1 "$@"' _ \
    "$TRELLIS_HEAVY_DIR/$prefix-1.lock" TRELLIS_HEAVY_POOL="$pool" TRELLIS_HEAVY_DIR_ID=1:1 "${HEAVY[@]}" "$@" -- sh -c "$probe"
  [ "$output" = own-group ] || { echo "$pool wrong id: $output"; false; }
  # A closed descriptor.
  run env TRELLIS_HEAVY_POOL="$pool" TRELLIS_HEAVY_FD=77 TRELLIS_HEAVY_SLOT=1 TRELLIS_HEAVY_DIR_ID="$id" "${HEAVY[@]}" "$@" -- sh -c "$probe"
  [ "$output" = own-group ] || { echo "$pool closed fd: $output"; false; }
}

@test "H7: spoofed nesting markers fail verification and acquire normally" {
  write_config 1
  spoof_suite heavy slot
}

@test "H7: a marker on an unlocked retired slot is rejected and never takes that slot" {
  write_config 1
  local id probe
  probe="$(report_marker)"
  mkdir -m 700 "$TRELLIS_HEAVY_DIR"
  : > "$TRELLIS_HEAVY_DIR/slot-2.lock"
  id="$(perl -e '@s = stat($ARGV[0]); print "$s[0]:$s[1]"' "$TRELLIS_HEAVY_DIR")"
  run bash -c 'exec 77<>"$1"; shift; exec "$@"' _ "$TRELLIS_HEAVY_DIR/slot-2.lock" \
    env TRELLIS_HEAVY_FD=77 TRELLIS_HEAVY_SLOT=2 TRELLIS_HEAVY_POOL=heavy TRELLIS_HEAVY_DIR_ID="$id" \
    "${HEAVY[@]}" -- sh -c "$probe"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$output" = "$(printf '%s\n' own-group 'pool=heavy slot=1')" ] || { echo "$output"; false; }
  run "${HEAVY[@]}" --status
  [[ "$output" == *"slot 2: free (retired)"* ]] || { echo "$output"; false; }
}

@test "H7: a separately opened descriptor on a held slot is rejected by flock" {
  write_config 2
  local probe
  probe="$(report_marker)"
  hold_token_slot 1 0123456789abcdef0123456789abcdef
  # Same inode, directory, pool and even the holder's token, but its own
  # description: only the flock on the inherited description can refuse it.
  run bash -c 'exec 77<>"$1"; shift; exec "$@"' _ "$TRELLIS_HEAVY_DIR/slot-1.lock" \
    env TRELLIS_HEAVY_FD=77 TRELLIS_HEAVY_SLOT=1 TRELLIS_HEAVY_POOL=heavy TRELLIS_HEAVY_DIR_ID="$(slot_dir_id)" \
    TRELLIS_HEAVY_TOKEN=0123456789abcdef0123456789abcdef "${HEAVY[@]}" -- sh -c "$probe"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$output" = "$(printf '%s\n' own-group 'pool=heavy slot=2')" ] || { echo "$output"; false; }
}

@test "H7: a holder that releases mid-verification never lends its slot to another description" {
  write_config 1
  local probe
  printf '#!/bin/sh\n%s\n' "$(report_marker)" > "$SANDBOX/probe.sh"
  chmod 755 "$SANDBOX/probe.sh"
  hold_token_slot 1 0123456789abcdef0123456789abcdef
  local holder=$HOLD_PID
  # A separate description with the right token. Verification reads the token,
  # pauses, and in that pause the holder removes its token and releases, so
  # the flock that follows would newly take the slot.
  TRELLIS_HEAVY_TEST_PAUSE=verify-before-flock \
    bash -c 'exec 77<>"$1"; shift; exec "$@"' _ "$TRELLIS_HEAVY_DIR/slot-1.lock" \
    env TRELLIS_HEAVY_FD=77 TRELLIS_HEAVY_SLOT=1 TRELLIS_HEAVY_POOL=heavy TRELLIS_HEAVY_DIR_ID="$(slot_dir_id)" \
    TRELLIS_HEAVY_TOKEN=0123456789abcdef0123456789abcdef "${HEAVY[@]}" -- "$SANDBOX/probe.sh" > "$SANDBOX/race.out" 2>&1 3>&- &
  local racer=$!
  PIDS+=("$racer")
  wait_for_grep 'test pause verify-before-flock' "$SANDBOX/race.out"
  kill -TERM "$holder"
  pid_gone "$holder"
  # Rejected, and the lock it briefly took is given back, so a normal
  # acquisition of the only slot succeeds instead of waiting on itself.
  pid_gone "$racer" 160 || { echo "racer still waiting"; cat "$SANDBOX/race.out"; false; }
  wait "$racer"
  [ "$(grep -v 'test pause' "$SANDBOX/race.out")" = "$(printf '%s\n' own-group 'pool=heavy slot=1')" ] ||
    { cat "$SANDBOX/race.out"; false; }
}

# held_mismatch POOL PREFIX [--light]  — inside a genuine holder of slot 1, a
# nested call whose marker names slot 2 (held elsewhere, so the flock proof
# passes) or the wrong directory identity must be rejected, and then acquires
# slot 2 once its holder lets go.
held_mismatch() {
  local pool="$1" prefix="$2" flag="${3:-}"
  printf '#!/bin/sh\n%s\n' "$(report_marker)" > "$SANDBOX/probe.sh"
  chmod 755 "$SANDBOX/probe.sh"
  hold_slot 2 1.5 "$prefix"
  # Copy the outer token to slot 2, so only the inode check can tell the
  # descriptor (slot 1) from the slot the marker names.
  run "${HEAVY[@]}" ${flag:+"$flag"} -- sh -c '
    cp "$TRELLIS_HEAVY_DIR/$1-1.token" "$TRELLIS_HEAVY_DIR/$1-2.token" || exit 9
    TRELLIS_HEAVY_SLOT=2 exec trellis heavy ${2:+"$2"} -- "$3"' _ "$prefix" "$flag" "$SANDBOX/probe.sh"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$output" = "$(printf '%s\n' own-group "pool=$pool slot=2")" ] || { echo "$pool other slot: $output"; false; }
  run "${HEAVY[@]}" ${flag:+"$flag"} -- env TRELLIS_HEAVY_DIR_ID=1:1 trellis heavy ${flag:+"$flag"} -- "$SANDBOX/probe.sh"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$output" = "$(printf '%s\n' own-group "pool=$pool slot=2")" ] || { echo "$pool wrong dir id: $output"; false; }
}
@test "H7: a genuinely held descriptor under a mismatched slot or directory marker is rejected" {
  write_config 2 2
  held_mismatch heavy slot
}

@test "HA4: a genuinely held light descriptor under a mismatched marker is rejected" {
  write_config 2 2
  held_mismatch light light --light
}

@test "H7: a rejected marker leaves the caller's descriptor open for the workload" {
  write_config 2
  hold_token_slot 1 0123456789abcdef0123456789abcdef
  # Slot 1 is held by another description; fd 78 is a second description of the
  # same inode with a marker that passes every identity and token check, so the
  # rejection comes last, at the flock, after the descriptor has been examined.
  run bash -c 'exec 78<>"$1"; shift; exec "$@"' _ "$TRELLIS_HEAVY_DIR/slot-1.lock" \
    env TRELLIS_HEAVY_FD=78 TRELLIS_HEAVY_SLOT=1 TRELLIS_HEAVY_POOL=heavy TRELLIS_HEAVY_DIR_ID="$(slot_dir_id)" \
    TRELLIS_HEAVY_TOKEN=0123456789abcdef0123456789abcdef "${HEAVY[@]}" -- sh -c '
      echo "slot=$TRELLIS_HEAVY_SLOT"
      if [ -e /dev/fd/78 ]; then echo fd-kept; else echo fd-closed; fi'
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$output" = "$(printf '%s\n' slot=2 fd-kept)" ] || { echo "$output"; false; }
}
@test "H7: two concurrent outer jobs with nested calls still run one after the other" {
  write_config 1
  write_job
  heavy_bg a -- trellis heavy -- "$SANDBOX/job.sh" a 0.5
  local a=$BG_PID
  heavy_bg b -- trellis heavy -- "$SANDBOX/job.sh" b 0.5
  wait "$a"
  wait "$BG_PID"
  [ "$(grep -c ' end ' "$SANDBOX/events")" -eq 2 ] || { cat "$SANDBOX/events"; false; }
  [ "$(max_overlap)" -eq 1 ] || { cat "$SANDBOX/events"; false; }
}

# ---------------------------------------------------------------- H9

@test "H9: TRELLIS_HEAVY_DIR is ignored without TRELLIS_HEAVY_TEST=1" {
  local ignored="$SANDBOX/ignored" expected
  run env -u TRELLIS_HEAVY_TEST TRELLIS_HEAVY_DIR="$ignored" "${HEAVY[@]}" -- sh -c 'echo "$TRELLIS_HEAVY_DIR_ID"'
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -f "$TRELLIS_HOME/locks/heavy/slot-1.lock" ]
  [ ! -e "$ignored" ]
  expected="$(perl -e '@s = stat($ARGV[0]); print "$s[0]:$s[1]"' "$TRELLIS_HOME/locks/heavy")"
  [ "$output" = "$expected" ] || { echo "$output != $expected"; false; }
  [ "$(stat -c %a "$TRELLIS_HOME/locks/heavy" 2>/dev/null || stat -f %Lp "$TRELLIS_HOME/locks/heavy")" = 700 ]
  [ "$(stat -c %a "$TRELLIS_HOME/locks/heavy/slot-1.lock" 2>/dev/null || stat -f %Lp "$TRELLIS_HOME/locks/heavy/slot-1.lock")" = 600 ]
}

# ---------------------------------------------------------------- usage

@test "usage errors exit 2 and name the problem" {
  run "${HEAVY[@]}" sleep 1
  [ "$status" -eq 2 ] && [[ "$output" == *"put the command after --"* ]] || { echo "$output"; false; }
  run "${HEAVY[@]}" --
  [ "$status" -eq 2 ] || { echo "$output"; false; }
  run "${HEAVY[@]}" --timeout soon -- true
  [ "$status" -eq 2 ] || { echo "$output"; false; }
  run "${HEAVY[@]}" --lane 'bad lane' -- true
  [ "$status" -eq 2 ] || { echo "$output"; false; }
  run "${HEAVY[@]}" --check -- true
  [ "$status" -eq 2 ] || { echo "$output"; false; }
}

# ---------------------------------------------------------------- A1: HA1-HA5

@test "HA1: the pools are independent: a heavy and a light run overlap, two light runs do not" {
  write_config 1 1
  write_job
  heavy_bg h -- "$SANDBOX/job.sh" heavy 0.8
  local h=$BG_PID
  heavy_bg l --light -- "$SANDBOX/job.sh" light 0.8
  wait "$h"
  wait "$BG_PID"
  [ "$(max_overlap)" -eq 2 ] || { cat "$SANDBOX/events"; false; }

  : > "$SANDBOX/events"
  heavy_bg l1 --light -- "$SANDBOX/job.sh" l1 0.5
  local l1=$BG_PID
  heavy_bg l2 --light -- "$SANDBOX/job.sh" l2 0.5
  wait "$l1"
  wait "$BG_PID"
  [ "$(grep -c ' end ' "$SANDBOX/events")" -eq 2 ] || { cat "$SANDBOX/events"; false; }
  [ "$(max_overlap)" -eq 1 ] || { cat "$SANDBOX/events"; false; }
}

@test "HA2: heavy_light_slots absent means 4; 0, -1 and x exit 78" {
  write_config 1
  run "${HEAVY[@]}" --check
  [ "$status" -eq 0 ] && [[ "$output" == *"heavy_light_slots=4"* ]] || { echo "$output"; false; }
  hold_slot 1 3 light
  hold_slot 2 3 light
  hold_slot 3 3 light
  run "${HEAVY[@]}" --light -- sh -c 'echo "$TRELLIS_HEAVY_POOL/$TRELLIS_HEAVY_SLOT"'
  [ "$status" -eq 0 ] && [ "$output" = light/4 ] || { echo "$output"; false; }
  local value
  for value in 0 -1 '"x"'; do
    write_config 1 "$value"
    run "${HEAVY[@]}" --check
    [ "$status" -eq 78 ] || { echo "$value: status=$status $output"; false; }
    [ "${#lines[@]}" -eq 1 ] || { echo "$value: $output"; false; }
    [[ "$output" == *heavy_light_slots* ]] || { echo "$value: $output"; false; }
  done
}

@test "HA3: a long light run warns exactly once with the effective threshold and keeps its exit code" {
  TRELLIS_HEAVY_LIGHT_WARN=1 run "${HEAVY[@]}" --light -- sh -c 'sleep 2.4; exit 3'
  [ "$status" -eq 3 ] || { echo "status=$status $output"; false; }
  [ "$(grep -c 'light run exceeded' <<<"$output")" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"trellis heavy: light run exceeded 1s; use the heavy pool for long runs"* ]] || { echo "$output"; false; }
  # The heavy pool never warns.
  TRELLIS_HEAVY_LIGHT_WARN=1 run "${HEAVY[@]}" -- sleep 1.6
  [ "$status" -eq 0 ] && [[ "$output" != *"light run exceeded"* ]] || { echo "$output"; false; }
}

# A probe that prints its group relation and the marker it inherited.
report_marker() {
  printf '%s\n' "$(report_group); echo \"pool=\${TRELLIS_HEAVY_POOL-unset} slot=\${TRELLIS_HEAVY_SLOT-unset}\""
}

@test "HA4: nested calls across pools take no slot and keep the outer marker" {
  write_config 1 1
  local probe
  probe="$(report_marker)"
  # light-in-heavy, with the only light slot held elsewhere.
  hold_slot 1 30 light
  local light_holder=$HOLD_PID
  run "${HEAVY[@]}" --timeout 5 -- trellis heavy --light -- sh -c "$probe"
  [ "$status" -eq 0 ] || { echo "status=$status $output"; false; }
  [ "$output" = "$(printf '%s\n' caller-group 'pool=heavy slot=1')" ] || { echo "light-in-heavy: $output"; false; }
  kill -KILL "$light_holder"
  pid_gone "$light_holder"
  # heavy-in-light, with the only heavy slot held elsewhere.
  hold_slot 1 30
  local heavy_holder=$HOLD_PID
  run "${HEAVY[@]}" --light --timeout 5 -- trellis heavy -- sh -c "$probe"
  [ "$status" -eq 0 ] || { echo "status=$status $output"; false; }
  [ "$output" = "$(printf '%s\n' caller-group 'pool=light slot=1')" ] || { echo "heavy-in-light: $output"; false; }
  kill -KILL "$heavy_holder"
  pid_gone "$heavy_holder"
  # light-in-light with one light slot: acquiring would deadlock.
  run "${HEAVY[@]}" --light --timeout 5 -- trellis heavy --light -- sh -c "$probe"
  [ "$status" -eq 0 ] || { echo "status=$status $output"; false; }
  [ "$output" = "$(printf '%s\n' caller-group 'pool=light slot=1')" ] || { echo "light-in-light: $output"; false; }
}

@test "HA4: a depth-2 heavy -> light -> heavy chain verifies at every level" {
  write_config 1 1
  local probe
  probe="$(report_marker)"
  # Hold the only light slot: the middle call must not try to take one.
  hold_slot 1 30 light
  run "${HEAVY[@]}" --timeout 5 -- trellis heavy --light -- trellis heavy -- sh -c "$probe"
  [ "$status" -eq 0 ] || { echo "status=$status $output"; false; }
  [ "$output" = "$(printf '%s\n' caller-group 'pool=heavy slot=1')" ] || { echo "$output"; false; }
}

@test "HA4: a missing, unknown or mismatched pool in the marker acquires normally" {
  write_config 1 1
  printf '#!/bin/sh\n%s\n' "$(report_group)" > "$SANDBOX/probe.sh"
  chmod 755 "$SANDBOX/probe.sh"
  # Each runs inside a genuine heavy holder, so only the pool field is wrong.
  run "${HEAVY[@]}" -- env -u TRELLIS_HEAVY_POOL trellis heavy --light -- "$SANDBOX/probe.sh"
  [ "$output" = own-group ] || { echo "missing: $output"; false; }
  run "${HEAVY[@]}" -- env TRELLIS_HEAVY_POOL=bogus trellis heavy --light -- "$SANDBOX/probe.sh"
  [ "$output" = own-group ] || { echo "unknown: $output"; false; }
  # A heavy descriptor presented as a light marker.
  run "${HEAVY[@]}" -- env TRELLIS_HEAVY_POOL=light trellis heavy --light -- "$SANDBOX/probe.sh"
  [ "$output" = own-group ] || { echo "wrong pool: $output"; false; }
  # Control: the same chain with the marker intact is nested.
  run "${HEAVY[@]}" -- env trellis heavy --light -- "$SANDBOX/probe.sh"
  [ "$output" = caller-group ] || { echo "control: $output"; false; }
}

@test "HA4: the H7 spoofs hold for the light pool too" {
  write_config 1 1
  spoof_suite light light --light
}

@test "HA4: a nested --light call inside a heavy holder never warns" {
  TRELLIS_HEAVY_LIGHT_WARN=1 run "${HEAVY[@]}" -- trellis heavy --light -- sleep 1.6
  [ "$status" -eq 0 ] || { echo "status=$status $output"; false; }
  [[ "$output" != *"light run exceeded"* ]] || { echo "$output"; false; }
}

@test "HA5: --status lists both pools, including slots still held after a reduction" {
  write_config 2 2
  hold_slot 2 30
  hold_slot 2 30 light
  write_config 1 1
  run "${HEAVY[@]}" --status
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"heavy_slots=1 heavy_light_slots=1"* ]] || { echo "$output"; false; }
  [[ "$output" == *"slot 1: free"* && "$output" == *"slot 2: held (retired) unknown"* ]] || { echo "$output"; false; }
  [[ "$output" == *"light 1: free"* && "$output" == *"light 2: held (retired) unknown"* ]] || { echo "$output"; false; }
  run "${HEAVY[@]}" --status --light
  [ "$status" -eq 2 ] || { echo "$output"; false; }
}

# ------------------------------------------------- audit 2026-12-02 T4
# Killing a publish script left its pre-push gate running. The orphaned gate
# later took the only process-gate slot and ran the full suite for a commit
# that was never pushed. The pre-push carrier names the push as the run's
# owner (TRELLIS_HEAVY_OWNER_PID); once that process is gone the run is
# cancelled like a hangup, waiting or running.

owner_bg() {
  sleep 60 3>&- &
  OWNER_PID=$!
  PIDS+=("$OWNER_PID")
}

@test "audit-1202: a waiting gate whose owner exits gives up and never takes the slot" {
  hold_slot 0 60
  local holder=$HOLD_PID
  owner_bg
  TRELLIS_HEAVY_OWNER_PID=$OWNER_PID TRELLIS_HEAVY_TEST_HEARTBEAT=0.1 \
    heavy_bg orphan --lane process-gate -- touch "$SANDBOX/orphan-ran"
  local gate=$BG_PID
  wait_for_grep 'waiting.*process-gate slot' "$SANDBOX/orphan.out"
  kill -KILL "$OWNER_PID"
  wait "$OWNER_PID" 2>/dev/null || true
  pid_gone "$gate" 100 || { echo "gate still waiting after its owner exited"; cat "$SANDBOX/orphan.out"; false; }
  local rc=0
  wait "$gate" || rc=$?
  [ "$rc" -eq 129 ] || { echo "rc=$rc"; cat "$SANDBOX/orphan.out"; false; }
  grep -q "owner pid $OWNER_PID exited" "$SANDBOX/orphan.out" || { cat "$SANDBOX/orphan.out"; false; }
  kill -KILL "$holder"
  wait "$holder" 2>/dev/null || true
  sleep 0.3
  [ ! -e "$SANDBOX/orphan-ran" ]
}

@test "audit-1202: a running gate whose owner exits tears its group down and frees the slot" {
  owner_bg
  TRELLIS_HEAVY_OWNER_PID=$OWNER_PID heavy_bg orphan --lane process-gate -- \
    sh -c "echo \$\$ > '$SANDBOX/gate-child'; exec sleep 60"
  local gate=$BG_PID
  wait_for_file "$SANDBOX/gate-child"
  local child
  child="$(<"$SANDBOX/gate-child")"
  PIDS+=("$child")
  kill -KILL "$OWNER_PID"
  wait "$OWNER_PID" 2>/dev/null || true
  pid_gone "$gate" 100 || { echo "gate kept the slot after its owner exited"; false; }
  local rc=0
  wait "$gate" || rc=$?
  [ "$rc" -eq 129 ] || { echo "rc=$rc"; cat "$SANDBOX/orphan.out"; false; }
  pid_gone "$child"
  run "${HEAVY[@]}" --status
  [ "$status" -eq 0 ] && [[ "$output" == *"slot 0: free"* ]] || { echo "$output"; false; }
  assert_no_holder_files owner-gone
}

@test "audit-1202: a live owner keeps the gate running and the owner is not passed to the workload" {
  owner_bg
  run env TRELLIS_HEAVY_OWNER_PID="$OWNER_PID" "${HEAVY[@]}" --lane process-gate -- \
    sh -c 'printf "owner=%s\n" "${TRELLIS_HEAVY_OWNER_PID-unset}"'
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"owner=unset"* ]] || { echo "$output"; false; }
  run env TRELLIS_HEAVY_OWNER_PID=0x12 "${HEAVY[@]}" --lane process-gate -- touch "$SANDBOX/bad-owner-ran"
  [ "$status" -eq 2 ] || { echo "$output"; false; }
  [ ! -e "$SANDBOX/bad-owner-ran" ]
}

@test "audit-1202: a live owner keeps the gate through several supervise cycles until the workload ends" {
  owner_bg
  # The supervise loop polls about every 0.5 s, so a 2.5 s workload spans
  # several owner checks; none may cancel it while the owner lives.
  run env TRELLIS_HEAVY_OWNER_PID="$OWNER_PID" "${HEAVY[@]}" --lane process-gate -- \
    sh -c "sleep 2.5; touch '$SANDBOX/finished'"
  [ "$status" -eq 0 ] || { echo "status=$status $output"; false; }
  [ -e "$SANDBOX/finished" ]
  [[ "$output" != *"owner pid"* ]] || { echo "$output"; false; }
  kill -0 "$OWNER_PID"
}

@test "audit-1202: an owner the caller may not signal (EPERM) counts as alive" {
  # PID 1 belongs to root, so kill(0, 1) fails with EPERM for an ordinary user.
  # As root the signal succeeds and EPERM cannot be produced without a second
  # unprivileged account, so the case is skipped there.
  [ "$(id -u)" -ne 0 ] || skip "running as root: kill(0, 1) cannot fail with EPERM"
  perl -e 'exit(!(!kill(0, 1) && $!{EPERM}))' || skip "kill(0, 1) did not report EPERM here"
  run env TRELLIS_HEAVY_OWNER_PID=1 "${HEAVY[@]}" --lane process-gate -- \
    sh -c "sleep 1.2; touch '$SANDBOX/finished'"
  [ "$status" -eq 0 ] || { echo "status=$status $output"; false; }
  [ -e "$SANDBOX/finished" ]
  [[ "$output" != *"owner pid"* ]] || { echo "$output"; false; }
}

@test "audit-1202: --status shows the commit a process-gate holder is testing" {
  local head=0123456789abcdef0123456789abcdef01234567
  heavy_bg gate --lane process-gate -- env PG_TESTS_HEAD=$head \
    sh -c "touch '$SANDBOX/gate-ready'; exec sleep 60"
  wait_for_file "$SANDBOX/gate-ready"
  run "${HEAVY[@]}" --status
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"process-gate primary: held pid=$BG_PID"*"commit=$head"* ]] || { echo "$output"; false; }
  [[ "$output" == *"slot 0: held lane=process-gate pid=$BG_PID"*"commit=$head"* ]] || { echo "$output"; false; }
}

# ---------------------------------------------------------------- A2

# No token, token temp file or info file may remain in the slot directory.
assert_no_holder_files() {
  local left
  left="$(find "$TRELLIS_HEAVY_DIR" -name '*.token*' -o -name '*.info*' 2>&1)"
  [ -z "$left" ] || { echo "left behind ($1): $left"; false; }
}

@test "A2-8: no token or info file survives a normal exit, a timeout, INT or TERM" {
  run "${HEAVY[@]}" -- sh -c 'exit 3'
  [ "$status" -eq 3 ] || { echo "$output"; false; }
  assert_no_holder_files normal
  run "${HEAVY[@]}" --timeout 1 -- sleep 5
  [ "$status" -eq 124 ] || { echo "$output"; false; }
  assert_no_holder_files timeout
  local sig want rc
  for sig in INT TERM; do
    case "$sig" in INT) want=130 ;; TERM) want=143 ;; esac
    rm -f "$SANDBOX/ready"
    heavy_bg "sig-$sig" -- sh -c "touch '$SANDBOX/ready'; exec sleep 5"
    wait_for_file "$SANDBOX/ready"
    [ -f "$TRELLIS_HEAVY_DIR/slot-1.token" ]
    kill -s "$sig" "$BG_PID"
    rc=0
    wait "$BG_PID" || rc=$?
    [ "$rc" -eq "$want" ] || { echo "$sig rc=$rc"; false; }
    assert_no_holder_files "$sig"
  done
}

@test "A2-9: a token that cannot be written fails with 5 before launch and leaves nothing" {
  TRELLIS_HEAVY_TEST_FAIL=token-write run "${HEAVY[@]}" -- touch "$SANDBOX/launched"
  [ "$status" -eq 5 ] || { echo "status=$status $output"; false; }
  [[ "$output" == *"could not write the slot token"* ]] || { echo "$output"; false; }
  [ ! -e "$SANDBOX/launched" ]
  assert_no_holder_files token-write
}

@test "A2-10: a token that cannot be published fails with 5 and removes its temp file" {
  mkdir -m 700 "$TRELLIS_HEAVY_DIR"
  # A directory where the token belongs makes the rename fail for real.
  mkdir "$TRELLIS_HEAVY_DIR/slot-1.token"
  run "${HEAVY[@]}" -- touch "$SANDBOX/launched"
  [ "$status" -eq 5 ] || { echo "status=$status $output"; false; }
  [[ "$output" == *"could not publish the slot token"* ]] || { echo "$output"; false; }
  [ ! -e "$SANDBOX/launched" ]
  [ -z "$(find "$TRELLIS_HEAVY_DIR" -name '*.tmp.*')" ] || { ls -la "$TRELLIS_HEAVY_DIR"; false; }
}

@test "A2-11: a failure after the token is published removes it while the slot is still held" {
  TRELLIS_HEAVY_TEST_FAIL=after-publish run "${HEAVY[@]}" -- touch "$SANDBOX/launched"
  [ "$status" -eq 5 ] || { echo "status=$status $output"; false; }
  [ ! -e "$SANDBOX/launched" ]
  assert_no_holder_files after-publish
}

@test "A2-12: a symlinked or non-600 token file is no token" {
  write_config 2
  printf '#!/bin/sh\n%s\n' "$(report_marker)" > "$SANDBOX/probe.sh"
  chmod 755 "$SANDBOX/probe.sh"
  # The genuine holder's own token, same content, reached through a symlink.
  run "${HEAVY[@]}" -- sh -c '
    t="$TRELLIS_HEAVY_DIR/slot-1.token"
    cp -p "$t" "$t.real" && rm "$t" && ln -s "$t.real" "$t" || exit 9
    exec trellis heavy -- "$1"' _ "$SANDBOX/probe.sh"
  [ "$output" = "$(printf '%s\n' own-group 'pool=heavy slot=2')" ] || { echo "symlink: $output"; false; }
  run "${HEAVY[@]}" -- sh -c '
    chmod 644 "$TRELLIS_HEAVY_DIR/slot-1.token" || exit 9
    exec trellis heavy -- "$1"' _ "$SANDBOX/probe.sh"
  [ "$output" = "$(printf '%s\n' own-group 'pool=heavy slot=2')" ] || { echo "mode 644: $output"; false; }
  # Control: untouched, the same chain is nested.
  run "${HEAVY[@]}" -- trellis heavy -- "$SANDBOX/probe.sh"
  [ "$output" = "$(printf '%s\n' caller-group 'pool=heavy slot=1')" ] || { echo "control: $output"; false; }
}

@test "A2-13: a child that cannot acknowledge readiness ends the launcher run with 5, never launching" {
  make_heavy_release
  local start end
  start="$(now)"
  TRELLIS_HEAVY_TEST_FAIL=launcher-ready run "$LAUNCHER" heavy -- touch "$SANDBOX/launched"
  end="$(now)"
  [ "$status" -eq 5 ] || { echo "status=$status $output"; false; }
  [[ "$output" == *"could not acknowledge heavy child readiness"* ]] || { echo "$output"; false; }
  [ ! -e "$SANDBOX/launched" ]
  perl -e 'exit(($ARGV[1] - $ARGV[0]) < 5 ? 0 : 1)' "$start" "$end"
}

@test "local unix DOCKER_HOST resolves backing directory and admits process-gate overflow" {
  gate_fixture
  mkdir -p "$SANDBOX/colima"
  local sock="$SANDBOX/colima/docker.sock"
  DOCKER_HOST="unix://$sock" gate_bg first primary -- sh -c 'touch "$1"; exec sleep 60' _ "$SANDBOX/a"
  local primary="$BG_PID"
  wait_for_file "$SANDBOX/a"
  # Primary recorded the resolved local socket parent dir in gate-primary.json.
  jq -e --arg p "$SANDBOX/colima" '.paths | type == "array" and index($p) != null' \
    "$TRELLIS_HEAVY_DIR/gate-primary.json" || { cat "$TRELLIS_HEAVY_DIR/gate-primary.json"; false; }
  # A second distinct repo (both with local unix DOCKER_HOST and without) borrows slot 1.
  DOCKER_HOST="unix://$sock" gate_bg second overflow -- touch "$SANDBOX/b"
  local overflow="$BG_PID"
  wait "$overflow"
  [ -e "$SANDBOX/b" ]
  kill -TERM "$primary"
  wait "$primary" || [ "$?" -eq 143 ]
}

@test "remote DOCKER_HOST fails closed with probe-unknown unless TRELLIS_HEAVY_GATE_SCRATCH_DIRS is set" {
  gate_fixture
  DOCKER_HOST="tcp://127.0.0.1:2375" gate_bg first primary -- sh -c 'touch "$1"; exec sleep 60' _ "$SANDBOX/a"
  local primary="$BG_PID"
  wait_for_file "$SANDBOX/a"
  jq -e '.paths == null' "$TRELLIS_HEAVY_DIR/gate-primary.json" || { cat "$TRELLIS_HEAVY_DIR/gate-primary.json"; false; }
  gate_bg second overflow -- touch "$SANDBOX/b"
  local overflow="$BG_PID"
  wait_for_grep 'reason=probe-unknown' "$SANDBOX/overflow.out"
  [ ! -e "$SANDBOX/b" ]
  kill -TERM "$overflow" "$primary"
  wait "$overflow" || [ "$?" -eq 143 ]
  wait "$primary" || [ "$?" -eq 143 ]

  # Inversion: declaring scratch storage admits overflow even with remote DOCKER_HOST.
  mkdir -p "$SANDBOX/scratch"
  DOCKER_HOST="tcp://127.0.0.1:2375" TRELLIS_HEAVY_GATE_SCRATCH_DIRS="[\"$SANDBOX/scratch\"]" \
    gate_bg first primary2 -- sh -c 'touch "$1"; exec sleep 60' _ "$SANDBOX/a2"
  primary="$BG_PID"
  wait_for_file "$SANDBOX/a2"
  gate_bg second overflow2 -- touch "$SANDBOX/b2"
  overflow="$BG_PID"
  wait "$overflow"
  [ -e "$SANDBOX/b2" ]
  kill -TERM "$primary"
  wait "$primary" || [ "$?" -eq 143 ]
}

@test "headroom denial lines print measured values and thresholds in status and heartbeat" {
  gate_fixture
  export TRELLIS_HEAVY_TEST_STAGGER=0
  gate_bg first primary -- sh -c 'touch "$1"; exec sleep 60' _ "$SANDBOX/a"
  local primary="$BG_PID"
  wait_for_file "$SANDBOX/a"

  # Load denial: measured 1m load and configured limit (load_per_cpu x cpus).
  printf 'healthy 0 load 140.00 cpus 14\n' > "$TRELLIS_HEAVY_TEST_PRESSURE"
  expect_overflow loadwait second load
  grep -qF 'reason=load (1m load 140.00 > max 84.00, 6x14 CPUs)' "$SANDBOX/loadwait.out" || { cat "$SANDBOX/loadwait.out"; false; }
  run "${HEAVY[@]}" --status
  [ "$status" -eq 0 ]
  [[ "$output" == *'last-denial=load (1m load 140.00 > max 84.00, 6x14 CPUs)'* ]] || { echo "$output"; false; }

  # Disk denial with measured free space and governing floor.
  printf 'disk free 31.5 GiB < floor 46.0 GiB, 10%% of 460.4 GiB\n' > "$TRELLIS_HEAVY_TEST_PRESSURE"
  expect_overflow diskwait second disk
  grep -qF 'reason=disk (free 31.5 GiB < floor 46.0 GiB, 10% of 460.4 GiB)' "$SANDBOX/diskwait.out" || { cat "$SANDBOX/diskwait.out"; false; }
  run "${HEAVY[@]}" --status
  [ "$status" -eq 0 ]
  [[ "$output" == *'last-denial=disk (free 31.5 GiB < floor 46.0 GiB, 10% of 460.4 GiB)'* ]] || { echo "$output"; false; }

  # Stagger denial: elapsed hold time and stagger threshold.
  printf 'healthy 0 load 1.00 cpus 14\n' > "$TRELLIS_HEAVY_TEST_PRESSURE"
  expect_overflow stagwait second stagger TRELLIS_HEAVY_TEST_STAGGER=600
  grep -qE 'reason=stagger \(held [0-9]+s < stagger 600s\)' "$SANDBOX/stagwait.out" || { cat "$SANDBOX/stagwait.out"; false; }
  run "${HEAVY[@]}" --status
  [ "$status" -eq 0 ]
  [[ "$output" =~ last-denial=stagger\ \(held\ [0-9]+s\ \<\ stagger\ 600s\) ]] || { echo "$output"; false; }

  # Swap activity between polls: counter change and max 0 threshold.
  (
    i=10
    while :; do
      printf 'healthy %d load 1.00 cpus 14\n' "$i" > "$TRELLIS_HEAVY_TEST_PRESSURE.tmp"
      mv "$TRELLIS_HEAVY_TEST_PRESSURE.tmp" "$TRELLIS_HEAVY_TEST_PRESSURE"
      i=$((i + 1))
      sleep 0.02
    done
  ) 3>&- &
  PIDS+=("$!")
  local churn="$!"
  # A 2 s poll: at 0.1 s a busy host can starve the writer between two reads, and
  # the unchanged counter then admits this job.
  expect_overflow swapwait second swap TRELLIS_HEAVY_TEST_POLL=2
  kill "$churn"
  grep -qE 'reason=swap \(swap counter changed [0-9]+ -> [0-9]+, max 0\)' "$SANDBOX/swapwait.out" || { cat "$SANDBOX/swapwait.out"; false; }
  run "${HEAVY[@]}" --status
  [ "$status" -eq 0 ]
  [[ "$output" =~ last-denial=swap\ \(swap\ counter\ changed\ [0-9]+\ -\>\ [0-9]+,\ max\ 0\) ]] || { echo "$output"; false; }

  # Ordinary pool full: 0/1 ordinary slots free.
  printf 'healthy 0 load 1.00 cpus 14\n' > "$TRELLIS_HEAVY_TEST_PRESSURE"
  heavy_bg ordinary -- sh -c 'touch "$1"; exec sleep 60' _ "$SANDBOX/ord"
  local ordinary="$BG_PID"
  wait_for_file "$SANDBOX/ord"
  expect_overflow fullwait second ordinary-full
  grep -qF 'reason=ordinary-full (0/1 ordinary slots free)' "$SANDBOX/fullwait.out" || { cat "$SANDBOX/fullwait.out"; false; }
  run "${HEAVY[@]}" --status
  [ "$status" -eq 0 ]
  [[ "$output" == *'last-denial=ordinary-full (0/1 ordinary slots free)'* ]] || { echo "$output"; false; }
  kill -TERM "$ordinary"
  wait "$ordinary" || [ "$?" -eq 143 ]

  # Config denial: process_gate_slots=1.
  write_config 1 '' 1
  expect_overflow cfgwait second config
  grep -qF 'reason=config (process_gate_slots=1)' "$SANDBOX/cfgwait.out" || { cat "$SANDBOX/cfgwait.out"; false; }
  run "${HEAVY[@]}" --status
  [ "$status" -eq 0 ]
  [[ "$output" == *'last-denial=config (process_gate_slots=1)'* ]] || { echo "$output"; false; }

  # Unsafe control chars in gate-last.json detail are ignored on --status.
  printf '{"reason":"disk","detail":"bad\\nline","at":1}\n' > "$TRELLIS_HEAVY_DIR/gate-last.json"
  chmod 600 "$TRELLIS_HEAVY_DIR/gate-last.json"
  run "${HEAVY[@]}" --status
  [ "$status" -eq 0 ]
  [[ "$output" == *$'last-denial=disk\n'* ]] || { echo "$output"; false; }
  [[ "$output" != *'bad'* ]] || { echo "$output"; false; }

  kill -TERM "$primary"
  wait "$primary" || [ "$?" -eq 143 ]
}

@test "headroom probe verdicts format measured values and floors for disk, memory, and swap" {
  run perl -e '
    my $src = do { local $/; open my $fh, "<", $ARGV[0] or die $!; <$fh> };
    my @want = qw(_pp_gib _pp_kib_gib _pp_mem_verdict _pp_swap_verdict _pp_disk_verdict);
    for my $fn (@want) {
      $src =~ /(^sub \Q$fn\E\s*\{.*?^\})/ms or die "missing sub $fn\n";
      eval $1;
      die "eval $fn: $@" if $@;
    }
    my @cases = (
      ["disk-5pct-ok",    _pp_disk_verdict(25 * 1024**2, 482766932, 20, 5),     undef],
      ["disk-5pct-deny",  _pp_disk_verdict(22 * 1024**2, 482766932, 20, 5),     "disk\tfree 22.0 GiB < floor 23.0 GiB, 5% of 460.4 GiB"],
      ["disk-20gib",      _pp_disk_verdict(19 * 1024**2, 200 * 1024**2, 20, 5), "disk\tfree 19.0 GiB < floor 20.0 GiB"],
      ["disk-10pct-ovr",  _pp_disk_verdict(33023356, 482766932, 30, 10),        "disk\tfree 31.5 GiB < floor 46.0 GiB, 10% of 460.4 GiB"],
      ["disk-0pct-ok",    _pp_disk_verdict(21 * 1024**2, 482766932, 20, 0),     undef],
      ["disk-0pct-deny",  _pp_disk_verdict(14 * 1024**2, 482766932, 15, 0),     "disk\tfree 14.0 GiB < floor 15.0 GiB"],
      ["mem-25pct",   _pp_mem_verdict(int(7.2 * 1024**3), 36 * 1024**3), "memory\tavail 7.2 GiB < floor 9.0 GiB, 25% of 36.0 GiB"],
      ["mem-8gib",    _pp_mem_verdict(int(6.5 * 1024**3), 16 * 1024**3), "memory\tavail 6.5 GiB < floor 8.0 GiB"],
      ["mem-cgroup",  _pp_mem_verdict(int(6.5 * 1024**3), 16 * 1024**3, "cgroup "), "memory\tcgroup avail 6.5 GiB < floor 8.0 GiB"],
      ["mem-ok",      _pp_mem_verdict(23 * 1024**3, 36 * 1024**3),     undef],
      ["swap-80pct",  _pp_swap_verdict(int(3.4 * 1024**3), 4 * 1024**3), "swap\tused 85.0%, 3.4 GiB / 4.0 GiB >= max 80%"],
      ["swap-zero",   _pp_swap_verdict(16 * 1024**2, 0),               "swap\tused 16.0 MiB > max 0 MiB"],
      ["swap-ok",     _pp_swap_verdict(int(2.9 * 1024**3), 4 * 1024**3), undef],
    );
    for my $c (@cases) {
      my ($name, $got, $exp) = @$c;
      my $ok = (!defined $got && !defined $exp) || (defined $got && defined $exp && $got eq $exp);
      die sprintf("%s: got=%s exp=%s\n", $name, $got // "<undef>", $exp // "<undef>") unless $ok;
    }
    print "ok\n";
  ' "$REPO_ROOT/scripts/lib/heavy-supervisor.pl"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$output" = "ok" ]
}

@test "headroom real probe receives the configured overflow disk floor" {
  run perl -e '
    use strict;
    use warnings;
    use POSIX ();
    use Time::HiRes ();
    our $pressure_reap_pid;
    my $src = do { local $/; open my $fh, "<", $ARGV[0] or die $!; <$fh> };
    my @want = qw(monotime _pp_bounded _pp_kib_gib _pp_disk_verdict _pp_abspath _pp_uint _pp_disk pressure_probe observe_pressure);
    for my $fn (@want) {
      $src =~ /(^sub \Q$fn\E\s*\{(?:[^\n]*\}\n|.*?^\}))/ms or die "missing sub $fn\n";
      eval $1;
      die "eval $fn: $@" if $@;
    }

    # No pressure fixture: exercise observe_pressure -> pressure_probe ->
    # _pp_disk. Stub only the host sample and the absolute /bin/df exec.
    sub test_knob { return undef; }
    sub _pp_linux { return "1.00/14 linux:off:0:0"; }
    sub _pp_darwin { return "1.00/14 darwin:off:0:0"; }
    sub _pp_exec {
      my ($cap, $exe, @args) = @_;
      my $expected = $^O eq "linux" ? "-k --output=size,avail -- /fixture" : "-Pk /fixture";
      die "unexpected exec: $exe @args\n" unless $exe eq "/bin/df" && join(" ", @args) eq $expected;
      return $^O eq "linux"
        ? "1K-blocks Avail\n482766932 26214400\n"
        : "Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/fixture 482766932 456552532 26214400 95% /fixture\n";
    }

    # 25 GiB free clears the 20 GiB / 5% defaults but not this configured
    # 30 GiB / 10% floor. Dropping or replacing the tuning on the real probe
    # route therefore turns this expected disk denial into a healthy sample.
    my $tuning = {max_hold => 1800, load_per_cpu => 6, disk_floor_gib => 30, disk_floor_pct => 10};
    my $holder = {repo => "first", paths => ["/fixture", "/fixture", "/fixture"], token => "holder", since => 0};
    my @got = observe_pressure($holder, "second", ["/fixture"], undef, 0.1, $tuning);
    my $got = join("|", map { $_ // "<undef>" } @got);
    my $expected = "<undef>|disk|free 25.0 GiB < floor 46.0 GiB, 10% of 460.4 GiB";
    die "real probe: got=$got expected=$expected\n" unless $got eq $expected;

    # Tuning without the floor keys must refuse, never skip the disk check.
    my @bare = pressure_probe({max_hold => 1800, load_per_cpu => 6}, "/fixture");
    my $bare = join("|", map { $_ // "<undef>" } @bare);
    die "missing floor: got=$bare\n" unless $bare eq "<undef>|probe-unknown|<undef>|<undef>|disk floor not configured";
    print "ok\n";
  ' "$REPO_ROOT/scripts/lib/heavy-supervisor.pl"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$output" = "ok" ]
}

@test "headroom overflow disk floor default, config/env overrides, invalid rejection, and ordinary slot isolation" {
  gate_fixture
  gate_bg first primary -- sh -c 'touch "$1"; exec sleep 60' _ "$SANDBOX/a"
  local primary="$BG_PID"
  wait_for_file "$SANDBOX/a"

  # Default max(20 GiB, 5% of volume) on a 460.4 GiB (482766932 KiB) volume:
  # 5% is 23.0 GiB, so 25 GiB free admits and 22 GiB free denies (even past hold cap).
  printf 'healthy 0 disk 26214400/482766932\n' > "$TRELLIS_HEAVY_TEST_PRESSURE"
  expect_overflow d25 second admitted
  printf 'healthy 0 disk 23068672/482766932\n' > "$TRELLIS_HEAVY_TEST_PRESSURE"
  expect_overflow d22 second disk
  grep -qF 'reason=disk (free 22.0 GiB < floor 23.0 GiB, 5% of 460.4 GiB)' "$SANDBOX/d22.out" || { cat "$SANDBOX/d22.out"; false; }
  run "${HEAVY[@]}" --status
  [ "$status" -eq 0 ]
  [[ "$output" == *'last-denial=disk (free 22.0 GiB < floor 23.0 GiB, 5% of 460.4 GiB)'* ]] || { echo "$output"; false; }
  expect_overflow d22cap second disk TRELLIS_HEAVY_TEST_HOLD_SKEW=1800

  # Machine-local config and caller env overrides work in both directions and print the effective floor.
  config_set process_gate_overflow_disk_floor_gib 30
  config_set process_gate_overflow_disk_floor_pct 10
  printf 'healthy 0 disk 26214400/482766932\n' > "$TRELLIS_HEAVY_TEST_PRESSURE"
  expect_overflow cfgstrict second disk
  grep -qF 'reason=disk (free 25.0 GiB < floor 46.0 GiB, 10% of 460.4 GiB)' "$SANDBOX/cfgstrict.out" || { cat "$SANDBOX/cfgstrict.out"; false; }
  printf 'healthy 0 disk 23068672/482766932\n' > "$TRELLIS_HEAVY_TEST_PRESSURE"
  expect_overflow envloose second admitted TRELLIS_HEAVY_GATE_OVERFLOW_DISK_FLOOR_GIB=15 TRELLIS_HEAVY_GATE_OVERFLOW_DISK_FLOOR_PCT=0
  config_set process_gate_overflow_disk_floor_gib 15
  config_set process_gate_overflow_disk_floor_pct 0
  expect_overflow cfgloose second admitted
  printf 'healthy 0 disk 14680064/482766932\n' > "$TRELLIS_HEAVY_TEST_PRESSURE"
  expect_overflow cfggib second disk
  grep -qF 'reason=disk (free 14.0 GiB < floor 15.0 GiB)' "$SANDBOX/cfggib.out" || { cat "$SANDBOX/cfggib.out"; false; }
  printf 'healthy 0 disk 26214400/482766932\n' > "$TRELLIS_HEAVY_TEST_PRESSURE"
  expect_overflow envstrict second disk TRELLIS_HEAVY_GATE_OVERFLOW_DISK_FLOOR_PCT=6
  grep -qF 'reason=disk (free 25.0 GiB < floor 27.6 GiB, 6% of 460.4 GiB)' "$SANDBOX/envstrict.out" || { cat "$SANDBOX/envstrict.out"; false; }

  # Invalid config or env values fail closed (reason=config) and cannot loosen a stricter config.
  local bad
  for bad in 0 -1 '"20"' 0.0005 10000 null; do
    config_set process_gate_overflow_disk_floor_gib "$bad"
    expect_overflow badgib second config || { echo "gib config value $bad"; false; }
    grep -q 'process_gate_overflow_disk_floor_gib must be a number > 0 and <= 9999.999; refusing the overflow' "$SANDBOX/badgib.out" || { cat "$SANDBOX/badgib.out"; false; }
  done
  config_set process_gate_overflow_disk_floor_gib 40
  expect_overflow strictgib second disk
  for bad in lots '' 0 20.0000; do
    expect_overflow badgibenv second config TRELLIS_HEAVY_GATE_OVERFLOW_DISK_FLOOR_GIB="$bad" || { echo "gib env value '$bad'"; false; }
    grep -q 'TRELLIS_HEAVY_GATE_OVERFLOW_DISK_FLOOR_GIB must be a number > 0 and <= 9999.999; refusing the overflow' "$SANDBOX/badgibenv.out" || { cat "$SANDBOX/badgibenv.out"; false; }
  done
  config_set process_gate_overflow_disk_floor_gib 20
  for bad in -1 100 '"5"' 0.0005 null; do
    config_set process_gate_overflow_disk_floor_pct "$bad"
    expect_overflow badpct second config || { echo "pct config value $bad"; false; }
    grep -q 'process_gate_overflow_disk_floor_pct must be a number >= 0 and < 100; refusing the overflow' "$SANDBOX/badpct.out" || { cat "$SANDBOX/badpct.out"; false; }
  done
  config_set process_gate_overflow_disk_floor_pct 10
  expect_overflow strictpct second disk
  for bad in lots '' 100 5.0000; do
    expect_overflow badpctenv second config TRELLIS_HEAVY_GATE_OVERFLOW_DISK_FLOOR_PCT="$bad" || { echo "pct env value '$bad'"; false; }
    grep -q 'TRELLIS_HEAVY_GATE_OVERFLOW_DISK_FLOOR_PCT must be a number >= 0 and < 100; refusing the overflow' "$SANDBOX/badpctenv.out" || { cat "$SANDBOX/badpctenv.out"; false; }
  done

  # Ordinary heavy and light slots are completely unaffected by low disk or bad overflow disk config.
  config_set process_gate_overflow_disk_floor_gib 0
  printf 'healthy 0 disk 1048576/482766932\n' > "$TRELLIS_HEAVY_TEST_PRESSURE"
  run env TRELLIS_HEAVY_GATE_OVERFLOW_DISK_FLOOR_GIB=bad TRELLIS_HEAVY_GATE_OVERFLOW_DISK_FLOOR_PCT=200 \
    "${HEAVY[@]}" --lane ordinary-check -- true
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run env TRELLIS_HEAVY_GATE_OVERFLOW_DISK_FLOOR_GIB=bad TRELLIS_HEAVY_GATE_OVERFLOW_DISK_FLOOR_PCT=200 \
    "${HEAVY[@]}" --light --lane light-check -- true
  [ "$status" -eq 0 ] || { echo "$output"; false; }

  # Primary gate also stays usable once free even when overflow disk config is invalid.
  kill -TERM "$primary"
  wait "$primary" || [ "$?" -eq 143 ]
  cd "$SANDBOX/second"
  run "${HEAVY[@]}" --require-gate-protocol=2 --lane process-gate -- true
  cd - >/dev/null
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *'admitted process-gate primary on slot-0'* ]] || { echo "$output"; false; }
}

@test "in-process physical git identity resolves checkouts and linked worktrees without spawning git" {
  git init -q "$SANDBOX/main"
  git -C "$SANDBOX/main" -c user.name=Fixture -c user.email=fixture@example.invalid \
    commit -qm initial --allow-empty
  mkdir -p "$SANDBOX/main/sub/deep" "$SANDBOX/plain"
  git -C "$SANDBOX/main" config extensions.worktreeConfig true
  git -C "$SANDBOX/main" worktree add -q -b linked "$SANDBOX/linked"
  ln -s "$SANDBOX/linked" "$SANDBOX/alias"
  git init -q --bare "$SANDBOX/main/nested-bare.git"
  git init -q "$SANDBOX/custom"
  mkdir -p "$SANDBOX/custom-tree"
  git -C "$SANDBOX/custom" config core.worktree "$SANDBOX/custom-tree"
  git init -q "$SANDBOX/barecfg"
  git -C "$SANDBOX/barecfg" config core.bare true
  git init -q "$SANDBOX/badext"
  git -C "$SANDBOX/badext" config core.repositoryformatversion 1
  git -C "$SANDBOX/badext" config extensions.unknownext true
  git init -q "$SANDBOX/badver"
  git -C "$SANDBOX/badver" config core.repositoryformatversion 2
  printf '[core]\n\tfilemode = true\n' > "$SANDBOX/inc-noop.cfg"
  git init -q "$SANDBOX/inccfg"
  git -C "$SANDBOX/inccfg" config include.path "$SANDBOX/inc-noop.cfg"
  git -C "$SANDBOX/main" worktree add -q -b linked-inc "$SANDBOX/linked-inc"
  local inc_gd
  inc_gd="$(git -C "$SANDBOX/linked-inc" rev-parse --git-dir)"
  printf '[includeIf "gitdir:**"]\n\tpath = %s\n' "$SANDBOX/inc-noop.cfg" >> "$inc_gd/config.worktree"
  git init -q "$SANDBOX/contcfg"
  printf '[core]\n\tfilemode = \\\n\t\ttrue\n' >> "$SANDBOX/contcfg/.git/config"
  mkdir -p "$SANDBOX/main/invalid-head/.git/objects" "$SANDBOX/main/invalid-head/.git/refs"
  printf 'not-a-valid-head\n' > "$SANDBOX/main/invalid-head/.git/HEAD"
  cp "$SANDBOX/main/.git/config" "$SANDBOX/main/invalid-head/.git/config"
  mkdir -p "$SANDBOX/main/invalid-gitfile"
  printf '%s\n' "$SANDBOX/main/.git" > "$SANDBOX/main/invalid-gitfile/.git"
  git init -q "$SANDBOX/badsection"
  printf '[user]\n\tname = x\n[core] bare = true\n' >> "$SANDBOX/badsection/.git/config"
  mkdir -p "$SANDBOX/commondir-dotgit/.git/objects" "$SANDBOX/commondir-dotgit/.git/refs"
  printf 'ref: refs/heads/main\n' > "$SANDBOX/commondir-dotgit/.git/HEAD"
  cp "$SANDBOX/main/.git/config" "$SANDBOX/commondir-dotgit/.git/config"
  printf '%s\n' "$SANDBOX/main/.git" > "$SANDBOX/commondir-dotgit/.git/commondir"
  mkdir -p "$SANDBOX/no-objects/.git"
  printf 'ref: refs/heads/main\n' > "$SANDBOX/no-objects/.git/HEAD"
  cp "$SANDBOX/main/.git/config" "$SANDBOX/no-objects/.git/config"
  mkdir -p "$SANDBOX/sym-dotgit"
  ln -s "$SANDBOX/main/.git" "$SANDBOX/sym-dotgit/.git"
  git -C "$SANDBOX/main" worktree add -q -b inwt "$SANDBOX/inwt"
  local inwt_gd
  inwt_gd="$(git -C "$SANDBOX/inwt" rev-parse --git-dir)"
  mkdir -p "$SANDBOX/inwt/wt-gitdir"
  mv "$inwt_gd"/* "$SANDBOX/inwt/wt-gitdir/"
  printf '%s\n' "$SANDBOX/main/.git" > "$SANDBOX/inwt/wt-gitdir/commondir"
  printf 'gitdir: %s\n' "$SANDBOX/inwt/wt-gitdir" > "$SANDBOX/inwt/.git"

  run perl -e '
    use strict;
    use warnings;
    use Cwd ();
    use Fcntl ();
    use POSIX ();
    use Time::HiRes ();
    our $pressure_reap_pid;
    our (%fake_dev, %fake_uid);
    BEGIN {
      *CORE::GLOBAL::stat = sub {
        my ($arg) = @_;
        my @st = CORE::stat($arg);
        return @st unless @st;
        $st[0] = $fake_dev{$arg} if defined $arg && exists $fake_dev{$arg};
        $st[4] = $fake_uid{$arg} if defined $arg && exists $fake_uid{$arg};
        return @st;
      };
      *CORE::GLOBAL::lstat = sub {
        my ($arg) = @_;
        my @st = CORE::lstat($arg);
        return @st unless @st;
        $st[0] = $fake_dev{$arg} if defined $arg && exists $fake_dev{$arg};
        $st[4] = $fake_uid{$arg} if defined $arg && exists $fake_uid{$arg};
        return @st;
      };
    }
    my $src = do { local $/; open my $fh, "<", $ARGV[0] or die $!; <$fh> };
    for my $fn (qw(monotime _pp_bounded _pp_slurp _pp_exec _pp_file _git_config_standard _git_identity_fast gate_identity)) {
      $src =~ /(^sub \Q$fn\E\s*\{(?:[^\n]*\}\n|.*?^\}))/ms or die "missing sub $fn\n";
      eval $1;
      die "eval $fn: $@" if $@;
    }
    my $override;
    sub test_knob { return $_[0] eq "TRELLIS_HEAVY_TEST_GIT" ? $override : undef; }

    sub git_rev_parse_pair {
      my ($dir) = @_;
      chdir($dir) or die "$dir: $!";
      my $out = _pp_bounded(8192, sub {
        $ENV{GIT_CONFIG_NOSYSTEM} = 1;
        $ENV{GIT_CONFIG_GLOBAL} = "/dev/null";
        my $git = -x "/usr/bin/git" ? "/usr/bin/git" : "/bin/git";
        return _pp_exec(16384, $git, "rev-parse", "--path-format=absolute",
          "--is-inside-work-tree", "--show-toplevel", "--git-common-dir");
      });
      return "<undef>|<undef>" unless defined $out && $out =~ m{\Atrue\n(/[\x20-\x7e]+)\n(/[\x20-\x7e]+)\n\z};
      my ($wt, $cm) = (Cwd::abs_path($1), Cwd::abs_path($2));
      return "<undef>|<undef>" unless defined $wt && defined $cm && -d $wt && -d $cm;
      my @st = stat($cm) or return "<undef>|<undef>";
      return "$st[0]:$st[1]|$wt";
    }

    my $sb = $ARGV[1];
    my @main_st = stat("$sb/main/.git") or die $!;
    my $want_id = "$main_st[0]:$main_st[1]";

    # Fast-path layouts must never invoke _pp_bounded / git rev-parse, and must equal git rev-parse.
    for my $case (
      ["$sb/main", "$sb/main"],
      ["$sb/main/sub/deep", "$sb/main"],
      ["$sb/linked", "$sb/linked"],
      ["$sb/alias", "$sb/linked"],
      ["$sb/inwt", "$sb/inwt"],
    ) {
      my $git_pair = git_rev_parse_pair($case->[0]);
      die "$case->[0]: git mismatch $git_pair\n" unless $git_pair eq "$want_id|$case->[1]";
      no warnings "redefine";
      local *_pp_bounded = sub { die "unexpected _pp_bounded fallback in " . Cwd::getcwd() . "\n" };
      chdir($case->[0]) or die $!;
      my ($repo, $wt, $settled, $cerr) = gate_identity();
      die "$case->[0]: got=" . ($repo // "<undef>") . "," . ($wt // "<undef>") . "," . ($settled // "<undef>") . "," . ($cerr // "<undef>") . "\n"
        unless defined $repo && $repo eq $want_id && defined $wt && $wt eq $case->[1] && $settled == 1 && $cerr == 0;
    }

    # Parity table for fail-closed fast-path guards: _git_identity_fast() must return
    # undef and gate_identity() must equal git rev-parse across every non-standard layout.
    # Cross-device filesystem boundaries ($cur_st[0] != $dev) and foreign-UID ownership
    # ($st[4] == $>) require elevated mount/chown privileges and cannot be built in unprivileged Bats;
    # their guards are exercises of stat-field equality in _git_identity_fast().
    for my $case (
      ["$sb/plain", 0],
      ["$sb/main/.git", 0],
      ["$sb/main/.git/refs", 0],
      ["$sb/main/nested-bare.git", 0],
      ["$sb/custom", 0],
      ["$sb/custom-tree", 0],
      ["$sb/barecfg", 0],
      ["$sb/badext", 0],
      ["$sb/badver", 0],
      ["$sb/inccfg", 1],
      ["$sb/linked-inc", 1],
      ["$sb/contcfg", 1],
      ["$sb/main/invalid-head", 1],
      ["$sb/main/invalid-gitfile", 0],
      ["$sb/badsection", 0],
      ["$sb/commondir-dotgit", 1],
      ["$sb/no-objects", 0],
      ["$sb/sym-dotgit", 1],
      ["$sb/inwt/wt-gitdir", 0],
      ["$sb/inwt/wt-gitdir/logs", 0],
    ) {
      my ($dir, $expect_repo) = @$case;
      my $want_pair = git_rev_parse_pair($dir);
      if ($expect_repo) {
        die "expected git repo in $dir, got $want_pair\n" if $want_pair eq "<undef>|<undef>";
      } else {
        die "expected git non-repo in $dir, got $want_pair\n" unless $want_pair eq "<undef>|<undef>";
      }
      chdir($dir) or die $!;
      my $fast = _git_identity_fast();
      die "fast path claimed $dir ($fast)\n" if defined $fast;
      my ($repo, $wt, $settled, $cerr) = gate_identity();
      my $got_pair = (defined $repo ? $repo : "<undef>") . "|" . (defined $wt ? $wt : "<undef>");
      die "parity mismatch in $dir: got=$got_pair want=$want_pair\n" unless $got_pair eq $want_pair;
      my $is_fatal_cfg = ($dir =~ m{/(?:badext|badver|invalid-gitfile)\z}) ? 1 : 0;
      my ($want_s, $want_c) = $is_fatal_cfg ? (0, 1) : (1, 0);
      die "tuple mismatch in $dir: settled=$settled cerr=$cerr want=$want_s,$want_c\n"
        unless defined $settled && defined $cerr && $settled == $want_s && $cerr == $want_c;
    }

    # Cross-device filesystem boundaries ($cur_st[0] != $dev) and foreign-UID ownership
    # ($cur_st[4]/$dot_st[4]/$gd_st[4]/$cm_st[4] == $>) cannot be constructed on disk
    # without mount/chown privileges; verify each stat guard directly via synthetic stat fields.
    my ($real_main, $real_linked) = (Cwd::abs_path("$sb/main"), Cwd::abs_path("$sb/linked"));
    my $real_linked_gd = Cwd::abs_path("$sb/main/.git/worktrees/linked");
    {
      chdir("$real_main/sub/deep") or die $!;
      local %fake_dev = ($real_main => ((CORE::stat($real_main))[0] ^ 1));
      die "fast path crossed device boundary\n" if defined _git_identity_fast();
    }
    for my $foreign (
      [$real_linked, $real_linked],
      [$real_linked, "$real_linked/.git"],
      [$real_linked, $real_linked_gd],
      [$real_linked, "$real_main/.git"],
    ) {
      chdir($foreign->[0]) or die $!;
      local %fake_uid = ($foreign->[1] => ($> + 1));
      die "fast path accepted foreign owner on $foreign->[1]\n" if defined _git_identity_fast();
    }

    # TRELLIS_HEAVY_TEST_GIT bypasses the fast path so git fault-injection hooks stay authoritative.
    chdir("$sb/linked") or die $!;
    $override = "/nonexistent-git-override";
    my ($over_repo, $over_wt, $over_settled, $over_cerr) = gate_identity();
    die "expected override completed-error, got=" . ($over_repo // "<undef>") . "," . ($over_wt // "<undef>") . "," . ($over_settled // "<undef>") . "," . ($over_cerr // "<undef>") . "\n"
      if defined $over_repo || defined $over_wt || ($over_settled // 1) != 0 || ($over_cerr // 0) != 1;
    print "ok\n";
  ' "$REPO_ROOT/scripts/lib/heavy-supervisor.pl" "$SANDBOX"
  [ "$status" -eq 0 ] && [ "$output" = "ok" ] || { echo "status=$status $output"; false; }
}

@test "a transient git timeout during startup repo identity probe recovers on poll without failing open" {
  gate_fixture
  cat > "$SANDBOX/bin/slow-git" <<EOF
#!/bin/sh
mode="\$(cat '$SANDBOX/git-mode' 2>/dev/null || echo ok)"
printf '%s\n' "\$mode" >> '$SANDBOX/git-calls'
case "\$mode" in
  stall-once)
    printf 'ok\n' > '$SANDBOX/git-mode'
    sleep 3
    ;;
  stall)
    sleep 3
    ;;
  not-repo)
    printf 'fatal: not a git repository (or any of the parent directories): .git\n' >&2
    exit 128
    ;;
  oom-128)
    printf 'fatal: Out of memory, malloc failed (tried to allocate 4096 bytes)\n' >&2
    exit 128
    ;;
  exit-1)
    exit 1
    ;;
esac
[ -x /usr/bin/git ] && exec /usr/bin/git "\$@" || exec /bin/git "\$@"
EOF
  chmod 755 "$SANDBOX/bin/slow-git"

  # 0. A stub git exiting 128 with an unrelated fatal error (e.g. OOM) is NOT
  #    settled as a non-repo and is NOT admitted as an unattributed primary at cap 2.
  rm -f "$SANDBOX/git-calls" "$SANDBOX/oom-primary.ran"
  printf 'oom-128\n' > "$SANDBOX/git-mode"
  cd "$SANDBOX/first"
  env TRELLIS_HEAVY_TEST_GIT="$SANDBOX/bin/slow-git" "${HEAVY[@]}" --require-gate-protocol=2 --lane process-gate \
    -- touch "$SANDBOX/oom-primary.ran" > "$SANDBOX/oom-primary.out" 2>&1 3>&- &
  local oom_primary=$!
  PIDS+=("$oom_primary")
  cd - >/dev/null
  wait_for_grep 'reason=probe-unknown (repo identity unavailable)' "$SANDBOX/oom-primary.out" 150
  local tries=100
  while [ "$(wc -l < "$SANDBOX/git-calls" 2>/dev/null | tr -d '[:space:]')" -lt 2 ] && [ "$tries" -gt 0 ]; do
    sleep 0.05
    tries=$((tries - 1))
  done
  [ "$(wc -l < "$SANDBOX/git-calls" 2>/dev/null | tr -d '[:space:]')" -ge 2 ] || { cat "$SANDBOX/git-calls"; false; }
  [ ! -e "$SANDBOX/oom-primary.ran" ]
  kill -TERM "$oom_primary"
  wait "$oom_primary" || [ "$?" -eq 143 ]
  [ ! -e "$SANDBOX/oom-primary.ran" ]

  # 0b. Completed probe errors (e.g. exit 1 / safe.directory) at cap 2 with
  #     nothing held wait for the bounded failure count, then fall back to an
  #     unattributed primary (while overflow still fails closed).
  rm -f "$SANDBOX/git-calls" "$SANDBOX/err-primary.ran"
  printf 'exit-1\n' > "$SANDBOX/git-mode"
  cd "$SANDBOX/first"
  env TRELLIS_HEAVY_TEST_GIT="$SANDBOX/bin/slow-git" TRELLIS_HEAVY_TEST_IDENTITY_FAIL_CAP=3 \
    "${HEAVY[@]}" --require-gate-protocol=2 --lane process-gate \
    -- touch "$SANDBOX/err-primary.ran" > "$SANDBOX/err-primary.out" 2>&1 3>&- &
  local err_primary=$!
  PIDS+=("$err_primary")
  cd - >/dev/null
  wait_for_file "$SANDBOX/err-primary.ran" 40
  wait "$err_primary"
  grep -qF 'reason=probe-unknown (repo identity unavailable)' "$SANDBOX/err-primary.out" || { cat "$SANDBOX/err-primary.out"; false; }
  grep -qF 'admitted process-gate primary on slot-0' "$SANDBOX/err-primary.out" || { cat "$SANDBOX/err-primary.out"; false; }
  [ "$(wc -l < "$SANDBOX/git-calls" | tr -d '[:space:]')" -eq 3 ] || { cat "$SANDBOX/git-calls"; false; }

  # 1. Primary admission at cap=2 waits out a transient startup git timeout so
  #    it publishes its verified repo identity and permits a second repo's gate.
  printf 'stall-once\n' > "$SANDBOX/git-mode"
  cd "$SANDBOX/first"
  env TRELLIS_HEAVY_TEST_GIT="$SANDBOX/bin/slow-git" "${HEAVY[@]}" --require-gate-protocol=2 --lane process-gate \
    -- sh -c 'touch "$1"; exec sleep 60' _ "$SANDBOX/a" > "$SANDBOX/primary.out" 2>&1 3>&- &
  local primary=$!
  PIDS+=("$primary")
  cd - >/dev/null
  wait_for_file "$SANDBOX/a" 150

  # 2. Fail-closed while git stalls past the 2 s probe bound: must deny with
  #    probe-unknown (repo identity unavailable), never admit.
  printf 'stall\n' > "$SANDBOX/git-mode"
  expect_overflow stalled second probe-unknown TRELLIS_HEAVY_TEST_GIT="$SANDBOX/bin/slow-git"
  grep -qF 'reason=probe-unknown (repo identity unavailable)' "$SANDBOX/stalled.out" || { cat "$SANDBOX/stalled.out"; false; }

  # 3. Startup timeout followed by healthy git on poll: recovers and reaches the
  #    real disk denial (the exact d22cap flake under load ~38) and admission.
  printf 'healthy 0 disk 23068672/482766932\n' > "$TRELLIS_HEAVY_TEST_PRESSURE"
  printf 'stall-once\n' > "$SANDBOX/git-mode"
  expect_overflow d22recover second disk TRELLIS_HEAVY_TEST_HOLD_SKEW=1800 TRELLIS_HEAVY_TEST_GIT="$SANDBOX/bin/slow-git"
  grep -qF 'reason=disk (free 22.0 GiB < floor 23.0 GiB, 5% of 460.4 GiB)' "$SANDBOX/d22recover.out" || { cat "$SANDBOX/d22recover.out"; false; }

  printf 'healthy 0\n' > "$TRELLIS_HEAVY_TEST_PRESSURE"
  printf 'stall-once\n' > "$SANDBOX/git-mode"
  expect_overflow admitted second admitted TRELLIS_HEAVY_TEST_GIT="$SANDBOX/bin/slow-git"

  # 4. Same-repo waiter whose startup identity timed out still resolves to
  #    same-repo rather than borrowing the overflow.
  git -C "$SANDBOX/first" worktree add -q -b sibling "$SANDBOX/linked"
  printf 'stall-once\n' > "$SANDBOX/git-mode"
  expect_overflow samerecover linked same-repo TRELLIS_HEAVY_TEST_HOLD_SKEW=1800 TRELLIS_HEAVY_TEST_GIT="$SANDBOX/bin/slow-git"

  # 5. Definitive non-repository LC_ALL=C stderr with exit 128 settles once and remains fail-closed.
  rm -f "$SANDBOX/git-calls"
  printf 'not-repo\n' > "$SANDBOX/git-mode"
  expect_overflow broken second probe-unknown TRELLIS_HEAVY_TEST_HOLD_SKEW=1800 TRELLIS_HEAVY_TEST_GIT="$SANDBOX/bin/slow-git"
  grep -qF 'reason=probe-unknown (repo identity unavailable)' "$SANDBOX/broken.out" || { cat "$SANDBOX/broken.out"; false; }
  [ "$(wc -l < "$SANDBOX/git-calls" | tr -d '[:space:]')" -eq 1 ] || { cat "$SANDBOX/git-calls"; false; }

  kill -TERM "$primary"
  wait "$primary" || [ "$?" -eq 143 ]
}
