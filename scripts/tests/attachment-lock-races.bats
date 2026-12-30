#!/usr/bin/env bats
# One holder, whatever is killed when. The attachment locks (checkout, worktree,
# user) and the native detach program remove a lock in one process, under a
# kernel lock on the locks folder. Each case forces one order on the real
# functions; helpers/attachment-lock-races.py explains how.

REPO_ROOT="$(CDPATH= cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"

# races GROUP COUNT [OLD_LIB_DIR...]: every case of GROUP ran and had the holders it wants.
races() {
  local group="$1" count="$2"
  shift 2
  run python3 -I -B "$BATS_TEST_DIRNAME/helpers/attachment-lock-races.py" "$REPO_ROOT/scripts/lib" /bin/bash "$group" "$@"
  printf '%s\n' "$output"
  [ "$status" -eq 0 ] && [ "${lines[${#lines[@]}-1]}" = "cases $count, failed 0" ]
}

@test "checkout lock: late cleaners, killed owners and leftover removals leave one holder" {
  races checkout 5
}

@test "worktree lock: late cleaners, killed owners and leftover removals leave one holder" {
  races worktree 5
}

@test "user lock: late cleaners, killed owners and leftover removals leave one holder" {
  races user 5
}

@test "a late native detach cleaner leaves one holder" {
  races native 2
}

@test "the comparison and the kernel lock are both needed" {
  races parts 3
}

@test "one holder with the shell, or shell and helper, killed at every step of the helper" {
  races stops 28
}

@test "one holder with only the helper killed at every step" {
  races helper 14
}

@test "one holder after TERM or Ctrl-C at every step of a release" {
  races signals 14
}

@test "one holder with the native cleaner killed or late after every step" {
  races native-stops 22
}

@test "a live owner under another time zone keeps its lock; a reused process number does not" {
  races clock 22
}

# 1.10.0 and 1.11.0. An upgrade or a rollback runs one of them beside this one.
OLD_RELEASES=(705b982b2e0fc838e901dde6b3abf929fcf10d7f 4b7a471e2fc3a7f61d3c4638247ea609b21bc7fb)

@test "locks held across this release and 1.10.0 or 1.11.0 keep one holder, either way round" {
  local commit olds=()
  for commit in "${OLD_RELEASES[@]}"; do
    git -C "$REPO_ROOT" cat-file -e "$commit^{commit}" 2>/dev/null ||
      skip "release commit $commit is not in this clone's history"
    mkdir "$BATS_TEST_TMPDIR/$commit"
    git -C "$REPO_ROOT" archive "$commit" scripts/lib scripts/attach-project.sh | tar -x -C "$BATS_TEST_TMPDIR/$commit"
    chmod -R a-w "$BATS_TEST_TMPDIR/$commit/scripts/lib"
    olds+=("$BATS_TEST_TMPDIR/$commit/scripts/lib")
  done
  races releases 28 "${olds[@]}"
  chmod -R u+w "$BATS_TEST_TMPDIR"
}

@test "a folder that is busy or cannot be locked, a lost link, a live publisher or a missing perl is refused, not guessed" {
  races refusals 16
}
