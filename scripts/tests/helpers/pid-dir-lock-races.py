#!/usr/bin/env python3
"""Forced orders for the directory locks that hold their owner in LOCK/pid.

usage: pid-dir-lock-races.py LIB_DIR BASH KIND GROUP

KIND is postjob (one post-attach job per worktree) or migrate (one worktree
migrate per home). The stage, the pauses and
the counting come from attachment-lock-races.py; the seams here go into a copy
of trellis_pid_dir_lock in memory.
"""
import importlib.util
import os
import signal
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("attachment_lock_races", HERE + "/attachment-lock-races.py")
races = importlib.util.module_from_spec(spec)
spec.loader.exec_module(races)

PRELUDE = r'''
lib=$1; kind=$2; d=$3; home=$d/home
say() { printf '%s\n' "$2" > "$d/$1.tmp"; mv "$d/$1.tmp" "$d/$1"; }
await() { while [ ! -e "$d/$1" ]; do /bin/sleep 0.03; done; }
case "$kind" in
  postjob)
    . "$lib/trellis-home.sh"; . "$lib/attachment.sh"; . "$lib/attach-postjob.sh"
    lock=$home/x.job
    take() { _attach_postjob_job_lock "$lock"; }
    drop() { _attach_postjob_job_lock_release; } ;;
  migrate)
    . "$lib/hygiene-common.sh"; . "$lib/disk-janitor-lib.sh"; . "$lib/worktree-migrate.sh"
    lock=$(wm_state_dir)/.lock
    take() { wm_lock; }
    drop() { wm_unlock; } ;;
esac
helper=0
if declare -F trellis_pid_dir_lock >/dev/null; then
  helper=1
  src=$(declare -f trellis_pid_dir_lock)
  seam() {
    case "$src" in *"$1"*) src=$DOLLAR{src/"$1"/"$2"} ;; *) say seam-missing "$1"; exit 99 ;; esac
  }
  seam 'my ($mode, $parent, $lock, $record, $stale) = @ARGV;' 'my ($mode, $parent, $lock, $record, $stale) = @ARGV;
    sub at { return if ($ENV{HOLD} // "") ne $_[0]; open(my $m, ">", "$ENV{D}/w"); print $m $$; close $m;
      rename("$ENV{D}/w", "$ENV{D}/paused"); select(undef, undef, undef, 0.03) until -e "$ENV{D}/go"; }
    END { if (($ENV{HOLD} // "") ne "") { my $s = $?; open(my $m, ">", "$ENV{D}/ended"); close $m; $? = $s } }
    at("before-lock");'
  seam 'umask(077);' 'umask(077); at("after-lock");'
  seam 'for my $name ("pid.new", "pid") { unlink("$lock/$name") or $! == 2 or exit 1; }' \
    'at("before-removal"); for my $name ("pid.new", "pid") { unlink("$lock/$name") or $! == 2 or exit 1; } at("after-record");'
  seam 'rmdir($lock) or exit 1;' 'rmdir($lock) or exit 1; at("after-rmdir");'
  seam '$there or mkdir($lock, 0700) or exit 1;' 'at("before-take"); $there or mkdir($lock, 0700) or exit 1; at("after-mkdir");'
  seam 'close($out) or exit 1;' 'close($out) or exit 1; at("before-rename");'
  seam 'rename("$lock/pid.new", "$lock/pid") or exit 1;' 'rename("$lock/pid.new", "$lock/pid") or exit 1; at("after-take");'
  case "$CUT" in
    comparison) seam 'exit 3 if $now ne $record;' ''; seam 'exit 3 if $now ne "" && $now ne $stale;' '' ;;
    lock) seam 'flock($folder, 2 | 4)' '1' ;;
    refused) seam 'flock($folder, 2 | 4)' 'do { $! = 9; 0 }' ;;   # EBADF, as from a network file system
  esac
  eval "$src"
  export D=$d
fi
slow() { if [ "$helper" = 1 ]; then export HOLD=$1; else PATH="$d/bin:$PATH"; hash -r; fi; }
fast() { unset HOLD; }
try() { take; say "$1" "take $?"; await done; }
'''.replace("$DOLLAR", "$")
SLOW_RM = races.SLOW_RM.replace('case "$1" in\n  *.lock)', 'case "$*" in\n  *.job/pid|*/.lock/pid)')


class Stage(races.Stage):
    prelude, slow_rm, setup = PRELUDE, SLOW_RM, ":"

    def dead_owner(self):
        said = self.run('take; echo "took $?"; kill -KILL $$')
        if "took 0" not in said:
            raise RuntimeError("no dead owner: " + said)

    @property
    def lock(self):
        return self.dir + "/home/" + ("x.job" if self.kind == "postjob" else "state/worktree-migrate/.lock")


def late_cleaner(s):
    """Two callers find the same dead owner; one acts on that after the other took the lock."""
    s.dead_owner()
    # Before the helper, migrate took over with no decision at all: stop it after its look at the pid.
    late = s.shell('''[ "$helper$kind" != 0migrate ] || kill() { builtin kill "$@"; r=$?; echo x > "$d/paused"; await go; return "$r"; }
        slow before-lock; take; rc=$?; fast; say late "take $rc"; await done''')
    s.see("paused", late)
    first = s.shell("try first")
    s.see("first", first)
    s.go()
    s.see("late", late)
    return s.holders([("first", first), ("late", late), ("third", s.shell("try third"))])


def killed(where, point, both=False):
    """The shell, or shell and helper, die at POINT; the helper goes on after the next caller tried."""
    def order(s):
        if where == "take over":
            s.dead_owner()
        body = "take; slow %s; drop" if where == "release" else "slow %s; take"
        first = s.shell(body % point)
        s.see("paused", first)
        races.kill(first, both)
        second = s.shell("try second")
        s.see("second", second)
        if not both:
            s.go()
            s.see("ended")
        third = s.shell("try third")
        takers = [("second", second), ("third", third)]
        return s.holders(takers) or s.holders(takers + [("later", s.shell("try later"))])
    return order


def lost_record(s):
    """A leftover removal must not take the record of the next owner away."""
    count = killed("release", "before-lock")(s)
    if not os.path.exists(s.lock + "/pid"):
        raise RuntimeError("the holder's record is gone")
    return count


def no_record(s):
    """A taker killed before it wrote its record does not block the lock for ever."""
    os.makedirs(s.lock, 0o700)
    return s.holders([("first", s.shell("try first")), ("second", s.shell("try second"))])


def give_back(s):
    said = s.run('take; echo $?; drop; echo $?; [ -e "$lock" ] || echo gone; take; echo $?; drop; [ -e "$lock" ] || echo gone')
    if said.split() != ["0", "0", "gone", "0", "gone"]:
        raise RuntimeError("take and give back: " + said)
    first = s.shell("try first")
    s.see("first", first)
    return s.holders([("first", first), ("second", s.shell("try second"))])


def folder_refused(s):
    """The system will not lock the parent folder: nothing is taken, and the message names the folder."""
    said = s.run('take; echo "take $?"; [ -e "$lock" ] || echo none')
    if said.splitlines()[-2:] != ["take 1", "none"] or "cannot lock the folder " + os.path.dirname(s.lock) not in said:
        raise RuntimeError("take: " + said)
    s.cut = ""
    return s.holders([("first", s.shell("try first"))])


def other_zone(s):
    first = s.shell("try first", {"TZ": "Asia/Kolkata"})
    s.see("first", first)
    return s.holders([("first", first), ("second", s.shell("try second", {"TZ": "UTC"}))])


TAKE = ["before-lock", "after-lock", "before-take", "after-mkdir", "before-rename", "after-take"]
DROP = ["before-lock", "after-lock", "before-removal", "after-record", "after-rmdir"]


def cases(kind, group):
    if group == "orders":
        rows = [("two callers find a dead owner", late_cleaner),
                ("shell killed in release, its removal waits", lost_record),
                ("shell killed in clean-up, its removal waits", killed("take over", "before-lock")),
                ("no record", no_record), ("take, give back", give_back)]
        return [(kind, name, order, "", 1) for name, order in rows] + \
               [(kind, "folder lock refused", folder_refused, "refused", 1)]
    if group == "clock":
        return [(kind, "caller in another zone", other_zone, "", 1)]
    if group == "stops":
        return [(kind, "%s, %s, %s killed" % (where, point, "both" if both else "shell"),
                 killed(where, point, both), "", 1)
                for where, points in (("first take", TAKE), ("take over", TAKE), ("release", DROP))
                for point in points for both in (False, True)]
    if group == "parts":
        return [(kind, "no comparison: two callers find a dead owner", late_cleaner, "comparison", 2),
                (kind, "no kernel lock: shell killed after the comparison", killed("take over", "before-take"), "lock", 2)]
    raise SystemExit("unknown group: " + group)


def main():
    lib, bash, kind, group = sys.argv[1:]
    return races.run_cases(Stage, lib, bash, cases(kind, group))


if __name__ == "__main__":
    sys.exit(main())
