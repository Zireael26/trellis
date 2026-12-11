#!/usr/bin/env bats
# scripts/migrate-slot-locks.sh: moving the laptop slot locks must never open a
# gap. A lock held across the migration still excludes a second taker through
# both the new path and the old one, and both paths free up together once the
# holder exits. Background holders close fd 3 so bats never waits on them.

REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"

setup() {
  SANDBOX="$(mktemp -d "$BATS_TEST_TMPDIR/migrate.XXXXXX")"
  SANDBOX="$(cd "$SANDBOX" && pwd -P)"
  export HOME="$SANDBOX/home"
  unset TRELLIS_SLOT_LOCK_DIR TRELLIS_LAPTOP_SLOT_PROJECT TRELLIS_LAPTOP_SLOT_DIR TRELLIS_LAPTOP_SLOT_FD TRELLIS_LAPTOP_SLOT_FILE
  OLD="$HOME/audit-1202-verify"
  NEW="$HOME/scratch/trellis/locks"
  mkdir -p "$OLD"
  : > "$OLD/.laptop.lock"; : > "$OLD/.laptop.slot1"; : > "$OLD/.laptop.slot2"
  MIGRATE="$REPO_ROOT/scripts/migrate-slot-locks.sh"
  SLOT="$REPO_ROOT/scripts/laptop-slot.sh"
  PIDS=()
}

teardown() {
  local pid i
  : > "$SANDBOX/release" 2>/dev/null || true
  for pid in ${PIDS[@]+"${PIDS[@]}"}; do
    for i in $(seq 1 40); do kill -0 "$pid" 2>/dev/null || break; sleep 0.05; done
    kill -KILL "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  rm -rf "$SANDBOX"
}

wait_file() {
  local i
  for i in $(seq 1 200); do [ -e "$1" ] && return 0; sleep 0.05; done
  echo "timed out waiting for $1" >&2
  return 1
}

# free PATH: exit 0 when a non-blocking flock(2) on PATH succeeds (then drops it).
free() {
  perl -e 'use Fcntl qw(:flock); open(my $f, ">>", $ARGV[0]) or exit 2; exit(flock($f, LOCK_EX | LOCK_NB) ? 0 : 1)' "$1"
}

held_both_ways() {
  local name="$1"
  ! free "$NEW/$name" || { echo "$NEW/$name is free while held"; return 1; }
  ! free "$OLD/$name" || { echo "$OLD/$name is free while held"; return 1; }
}

@test "a lock held across the migration still excludes a second taker through both paths" {
  # The inline wrapper's lock, held by a raw flock(2) user on the old path.
  perl -e 'use Fcntl qw(:flock); open(my $f, ">>", $ARGV[0]) or die; flock($f, LOCK_EX) or die;
           open(my $s, ">", $ARGV[1]); close $s; select(undef, undef, undef, 0.05) until -e $ARGV[2];' \
    "$OLD/.laptop.lock" "$SANDBOX/raw.started" "$SANDBOX/release" 3>&- &
  PIDS+=("$!")
  # A laptop-slot job holding a slot and its project lock in the old directory.
  "$SLOT" --dir "$OLD" --prefix .laptop.slot --project alpha --poll 0.1 -- \
    sh -c ': > "$1"; while [ ! -e "$2" ]; do sleep 0.05; done' sh "$SANDBOX/slot.started" "$SANDBOX/release" 3>&- 2>/dev/null &
  PIDS+=("$!")
  wait_file "$SANDBOX/raw.started"
  wait_file "$SANDBOX/slot.started"

  run "$MIGRATE"
  [ "$status" -eq 0 ] || { echo "$output"; false; }

  for name in .laptop.lock .laptop.slot1 project-alpha.lock; do
    [ -L "$OLD/$name" ] && [ "$(readlink "$OLD/$name")" = "$NEW/$name" ] || { ls -la "$OLD"; false; }
    [ -f "$NEW/$name" ] && [ ! -L "$NEW/$name" ] || false
    held_both_ways "$name"
  done
  free "$NEW/.laptop.slot2" || false
  # A second job, through the new directory and through an unchanged wrapper on the old one.
  run "$SLOT" --dir "$NEW" --prefix .laptop.slot --slots 1 --project gamma --poll 0.1 --timeout 1 -- true
  [ "$status" -eq 75 ] || { echo "new path: $output"; false; }
  run "$SLOT" --dir "$OLD" --prefix .laptop.slot --slots 1 --project gamma --poll 0.1 --timeout 1 -- true
  [ "$status" -eq 75 ] || { echo "old path: $output"; false; }

  : > "$SANDBOX/release"
  for pid in "${PIDS[@]}"; do wait "$pid" 2>/dev/null || true; done
  for name in .laptop.lock .laptop.slot1 project-alpha.lock; do
    free "$NEW/$name" || { echo "$NEW/$name still held"; false; }
    free "$OLD/$name" || { echo "$OLD/$name still held"; false; }
  done
  grep -q 'never reap' "$HOME/scratch/trellis/.keep" || false
}

@test "re-running is a no-op and a dry run changes nothing" {
  run "$MIGRATE" --dry-run
  [ "$status" -eq 0 ] || false
  [[ "$output" == *"would migrate: $OLD/.laptop.slot1 -> $NEW/.laptop.slot1"* ]] || false
  [ ! -L "$OLD/.laptop.slot1" ] && [ ! -e "$NEW" ] || false
  run "$MIGRATE"
  [ "$status" -eq 0 ] || false
  run "$MIGRATE"
  [ "$status" -eq 0 ] || false
  [[ "$output" == *"already migrated: $OLD/.laptop.slot1"* ]] || false
  [ -L "$OLD/.laptop.slot1" ] || false
}

@test "a different file already at the new path stops the run and leaves the old lock alone" {
  mkdir -p "$NEW"
  printf 'other\n' > "$NEW/.laptop.slot1"
  run "$MIGRATE"
  [ "$status" -eq 3 ] || { echo "$output"; false; }
  [[ "$output" == *"refusing to split the lock"* ]] || false
  for name in .laptop.lock .laptop.slot1 .laptop.slot2; do
    [ -f "$OLD/$name" ] && [ ! -L "$OLD/$name" ] || { ls -la "$OLD"; false; }
  done
}

@test "--to and TRELLIS_SLOT_LOCK_DIR pick the destination" {
  TRELLIS_SLOT_LOCK_DIR="$SANDBOX/env-locks" run "$MIGRATE"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(readlink "$OLD/.laptop.slot2")" = "$SANDBOX/env-locks/.laptop.slot2" ] || false
  [ ! -e "$HOME/scratch" ] || false
}

# all_regular: every old lock is still a regular file (no symlink, no loop).
all_regular() {
  local name
  for name in .laptop.lock .laptop.slot1 .laptop.slot2; do
    [ -f "$OLD/$name" ] && [ ! -L "$OLD/$name" ] || { ls -la "$OLD"; return 1; }
  done
}

@test "--from and --to naming one directory are refused before any lock changes" {
  ln -s "$OLD" "$SANDBOX/alias"
  for to in "$OLD" "$OLD/" "$OLD//" "$SANDBOX/alias" "$SANDBOX/alias/"; do
    run "$MIGRATE" --to "$to"
    [ "$status" -eq 2 ] || { echo "--to $to: $status $output"; false; }
    [[ "$output" == *"--from and --to are the same directory"* ]] || false
    all_regular
  done
  run "$MIGRATE" --from "$SANDBOX/alias/" --to "$OLD"
  [ "$status" -eq 2 ] || { echo "$output"; false; }
  all_regular
}

@test "a symlink at the new path back to the old lock is refused, not turned into a loop" {
  mkdir -p "$NEW"
  ln -s "$OLD/.laptop.slot1" "$NEW/.laptop.slot1"
  run "$MIGRATE"
  [ "$status" -eq 3 ] || { echo "$output"; false; }
  [[ "$output" == *"refusing to create a symlink loop"* ]] || false
  all_regular
  [ "$(readlink "$NEW/.laptop.slot1")" = "$OLD/.laptop.slot1" ] || false
  [ ! -e "$NEW/.laptop.lock" ] || false
}

@test "trailing and doubled slashes on --to keep re-runs idempotent and the .keep in place" {
  run "$MIGRATE" --to "$HOME/scratch//trellis/locks/"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(readlink "$OLD/.laptop.slot1")" = "$NEW/.laptop.slot1" ] || false
  grep -q 'never reap' "$HOME/scratch/trellis/.keep" || false
  [ ! -e "$HOME/scratch/.keep" ] || false
  for to in "$NEW" "$NEW/" "$HOME/scratch//trellis/locks"; do
    run "$MIGRATE" --to "$to"
    [ "$status" -eq 0 ] || { echo "--to $to: $status $output"; false; }
    [[ "$output" == *"already migrated: $OLD/.laptop.slot1"* ]] || false
  done
}

@test "an old name linked to a doubled-slash spelling of the new path counts as migrated" {
  mkdir -p "$NEW"
  for name in .laptop.lock .laptop.slot1 .laptop.slot2; do
    ln "$OLD/$name" "$NEW/$name"
    ln -sf "$NEW//$name" "$OLD/$name"
  done
  run "$MIGRATE"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"already migrated: $OLD/.laptop.slot1"* ]] || false
  printf 'other\n' > "$SANDBOX/other"
  ln -sf "$SANDBOX/other" "$OLD/.laptop.slot2"
  run "$MIGRATE"
  [ "$status" -eq 3 ] || { echo "$output"; false; }
  [[ "$output" == *"is a symlink somewhere else"* ]] || false
}

@test "--to with . or .. after its last existing directory is refused" {
  run "$MIGRATE" --to "$HOME/scratch/nonexistent/../trellis/locks"
  [ "$status" -eq 2 ] || { echo "$output"; false; }
  all_regular
  [ ! -e "$HOME/scratch" ] || false
}
