#!/usr/bin/env bats
# One holder of a lock that is a directory with its owner in LOCK/pid, whatever
# is killed when. trellis_pid_dir_lock takes, replaces and gives back such a
# lock in one process, under a kernel lock on the parent directory. Each case
# forces one order on the real functions; helpers/pid-dir-lock-races.py.

REPO_ROOT="$(CDPATH= cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"

# races KIND GROUP COUNT: every case ran and had the holders it wants.
races() {
  run python3 -I -B "$BATS_TEST_DIRNAME/helpers/pid-dir-lock-races.py" "$REPO_ROOT/scripts/lib" /bin/bash "$1" "$2"
  printf '%s\n' "$output"
  [ "$status" -eq 0 ] && [ "${lines[${#lines[@]}-1]}" = "cases $3, failed 0" ]
}

@test "post-attach job lock: late, killed and unrecorded takers leave one holder" {
  races postjob orders 6
}

@test "worktree migrate lock: late, killed and unrecorded takers leave one holder" {
  races migrate orders 6
}

@test "a live post-attach job under another time zone keeps its lock" {
  races postjob clock 1
}

@test "the comparison and the kernel lock are both needed" {
  races postjob parts 2
}

@test "one holder with the shell, or shell and helper, killed at every step" {
  races postjob stops 34
}
