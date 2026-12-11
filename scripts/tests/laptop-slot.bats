#!/usr/bin/env bats
# scripts/laptop-slot.sh: at most N jobs on the machine and at most one per
# project. Background jobs close fd 3 so bats never waits on them; teardown
# releases and kills every job a test started.

REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"

setup() {
  SANDBOX="$(mktemp -d "$BATS_TEST_TMPDIR/laptop-slot.XXXXXX")"
  SANDBOX="$(cd "$SANDBOX" && pwd -P)"
  export HOME="$SANDBOX/home"
  unset XDG_STATE_HOME TRELLIS_SLOT_LOCK_DIR TRELLIS_LAPTOP_SLOT_PROJECT TRELLIS_LAPTOP_SLOT_DIR TRELLIS_LAPTOP_SLOT_FD TRELLIS_LAPTOP_SLOT_FILE
  mkdir -p "$HOME"
  SLOT="$REPO_ROOT/scripts/laptop-slot.sh"
  DIR="$SANDBOX/slots"
  PIDS=()
}

teardown() {
  local pid i
  # Released jobs exit on their own; only a stuck one is killed.
  : > "$SANDBOX/release" 2>/dev/null || true
  for pid in ${PIDS[@]+"${PIDS[@]}"}; do
    for i in $(seq 1 40); do kill -0 "$pid" 2>/dev/null || break; sleep 0.05; done
    kill -KILL "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  rm -rf "$SANDBOX"
}

# hold NAME PROJECT: start a job that holds a slot until $SANDBOX/release exists.
hold() {
  "$SLOT" --dir "$DIR" --project "$2" --poll 0.1 -- \
    sh -c 'printf "%s\n" "$TRELLIS_LAPTOP_SLOT_FILE" > "$1"; while [ ! -e "$2" ]; do sleep 0.05; done' \
    sh "$SANDBOX/$1.started" "$SANDBOX/release" 3>&- 2>"$SANDBOX/$1.err" &
  PIDS+=("$!")
}

# wait_file_exists PATH: up to 10 s for PATH to exist (it may be empty).
wait_file_exists() {
  local i
  for i in $(seq 1 200); do [ -e "$1" ] && return 0; sleep 0.05; done
  echo "timed out waiting for $1" >&2
  return 1
}

# wait_file PATH: up to 10 s for PATH to appear.
wait_file() {
  local i
  for i in $(seq 1 200); do [ -s "$1" ] && return 0; sleep 0.05; done
  echo "timed out waiting for $1" >&2
  return 1
}

@test "two projects each take a slot at the same time" {
  hold a alpha
  wait_file "$SANDBOX/a.started"
  hold b beta
  wait_file "$SANDBOX/b.started"
  [ "$(cat "$SANDBOX/a.started")" != "$(cat "$SANDBOX/b.started")" ] || false
}

@test "a second job of the same project waits although a slot is free" {
  hold a alpha
  wait_file "$SANDBOX/a.started"
  run "$SLOT" --dir "$DIR" --project alpha --poll 0.1 --timeout 1 -- touch "$SANDBOX/second-ran"
  [ "$status" -eq 75 ] || false
  [ ! -e "$SANDBOX/second-ran" ] || false
  [[ "$output" == *"waiting for project alpha to finish its other job"* ]] || false
  run "$SLOT" --status --dir "$DIR"
  [[ "$output" == *"free $DIR/slot2"* ]] || false
}

@test "a third project waits while every slot is taken" {
  hold a alpha
  wait_file "$SANDBOX/a.started"
  hold b beta
  wait_file "$SANDBOX/b.started"
  run "$SLOT" --dir "$DIR" --project gamma --poll 0.1 --timeout 1 -- touch "$SANDBOX/third-ran"
  [ "$status" -eq 75 ] || false
  [ ! -e "$SANDBOX/third-ran" ] || false
  [[ "$output" == *"waiting for one of 2 slots"* ]] || false
}

@test "the waiting job starts once the holder exits" {
  hold a alpha
  wait_file "$SANDBOX/a.started"
  "$SLOT" --dir "$DIR" --project alpha --poll 0.1 -- touch "$SANDBOX/second-ran" 3>&- 2>/dev/null &
  PIDS+=("$!")
  sleep 0.5
  [ ! -e "$SANDBOX/second-ran" ] || false
  : > "$SANDBOX/release"
  local i
  for i in $(seq 1 100); do [ -e "$SANDBOX/second-ran" ] && break; sleep 0.05; done
  [ -e "$SANDBOX/second-ran" ] || false
}

@test "slots held by another flock(2) user (the inline wrapper) are respected" {
  mkdir -p "$DIR"
  perl -e 'use Fcntl qw(:flock); open(my $a, ">>", $ARGV[0]) or die; open(my $b, ">>", $ARGV[1]) or die;
           flock($a, LOCK_EX) or die; flock($b, LOCK_EX) or die; open(my $r, ">", $ARGV[2]); close $r;
           select(undef, undef, undef, 0.05) until -e $ARGV[3];' \
    "$DIR/.laptop.slot1" "$DIR/.laptop.slot2" "$SANDBOX/inline.started" "$SANDBOX/release" 3>&- &
  local holder="$!"
  PIDS+=("$holder")
  for i in $(seq 1 200); do [ -e "$SANDBOX/inline.started" ] && break; sleep 0.05; done
  run "$SLOT" --dir "$DIR" --prefix .laptop.slot --project alpha --poll 0.1 --timeout 1 -- touch "$SANDBOX/ran"
  [ "$status" -eq 75 ] || false
  [ ! -e "$SANDBOX/ran" ] || false
  # Once the outside holder lets go, the same slot files are taken.
  : > "$SANDBOX/release"
  wait "$holder" 2>/dev/null || true
  run "$SLOT" --dir "$DIR" --prefix .laptop.slot --project alpha --poll 0.1 --timeout 2 -- sh -c 'echo "got=$TRELLIS_LAPTOP_SLOT_FILE"'
  [ "$status" -eq 0 ] || false
  [[ "$output" == *"got=$DIR/.laptop.slot1"* ]] || false
}

@test "an outside flock(2) user waits while laptop-slot holds every slot file" {
  "$SLOT" --dir "$DIR" --slots 1 --prefix .laptop.slot --project alpha --poll 0.1 -- \
    sh -c ': > "$1"; while [ ! -e "$2" ]; do sleep 0.05; done' sh "$SANDBOX/held" "$SANDBOX/release" 3>&- 2>/dev/null &
  PIDS+=("$!")
  wait_file_exists "$SANDBOX/held"
  run perl -e 'use Fcntl qw(:flock); open(my $f, ">>", $ARGV[0]) or die; exit(flock($f, LOCK_EX | LOCK_NB) ? 0 : 1)' "$DIR/.laptop.slot1"
  [ "$status" -eq 1 ] || false
}

@test "a nested call matches the holder's DIR through trailing slashes and symlinks" {
  mkdir -p "$DIR"
  ln -s "$DIR" "$SANDBOX/slots-link"
  run "$SLOT" --dir "$DIR/" --project alpha --poll 0.1 --timeout 2 -- \
    "$SLOT" --dir "$SANDBOX/slots-link" --project alpha --poll 0.1 --timeout 1 -- sh -c 'echo nested-ran'
  [ "$status" -eq 0 ] || false
  [[ "$output" == *"already holds"* ]] || false
  [[ "$output" == *nested-ran* ]] || false
}

@test "a nested call from the holding project runs directly" {
  run "$SLOT" --dir "$DIR" --project alpha --poll 0.1 --timeout 2 -- \
    "$SLOT" --dir "$DIR" --project alpha --poll 0.1 --timeout 2 -- sh -c 'echo nested-ran'
  [ "$status" -eq 0 ] || false
  [[ "$output" == *"already holds"* ]] || false
  [[ "$output" == *nested-ran* ]] || false
}

@test "the project defaults to the repository, shared by its worktrees" {
  git init -q "$SANDBOX/myrepo"
  git -C "$SANDBOX/myrepo" -c user.email=t@example.invalid -c user.name=t commit -q --allow-empty -m init
  git -C "$SANDBOX/myrepo" worktree add -q "$SANDBOX/wt" -b other
  cd "$SANDBOX/wt"
  run "$SLOT" --dir "$DIR" -- sh -c 'echo "project=$TRELLIS_LAPTOP_SLOT_PROJECT"'
  [ "$status" -eq 0 ] || false
  [[ "$output" == *"project=myrepo"* ]] || false
}

@test "the command's status is returned and usage errors exit 2" {
  run "$SLOT" --dir "$DIR" --project alpha -- sh -c 'exit 7'
  [ "$status" -eq 7 ] || false
  run "$SLOT" --dir "$DIR" --project alpha
  [ "$status" -eq 2 ] || false
  run "$SLOT" --dir "$DIR" --project 'bad name' -- true
  [ "$status" -eq 2 ] || false
  run "$SLOT" --dir "$DIR" --slots 0 -- true
  [ "$status" -eq 2 ] || false
}

@test "the default lock dir is ~/scratch/trellis/locks, kept from the reaper, with no other new home dir" {
  run "$SLOT" --project alpha -- true
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -f "$HOME/scratch/trellis/locks/slot1" ] || false
  [ -f "$HOME/scratch/trellis/locks/project-alpha.lock" ] || false
  grep -q 'never reap' "$HOME/scratch/trellis/.keep" || false
  [ "$(ls -A "$HOME")" = scratch ] || { ls -A "$HOME"; false; }
}

@test "TRELLIS_SLOT_LOCK_DIR moves the locks and an existing .keep is left alone" {
  TRELLIS_SLOT_LOCK_DIR="$SANDBOX/custom" run "$SLOT" --project alpha -- true
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -f "$SANDBOX/custom/slot1" ] || false
  [ ! -e "$HOME/scratch" ] || false
  mkdir -p "$HOME/scratch/trellis"
  printf 'mine\n' > "$HOME/scratch/trellis/.keep"
  run "$SLOT" --project alpha -- true
  [ "$(cat "$HOME/scratch/trellis/.keep")" = mine ] || false
}
