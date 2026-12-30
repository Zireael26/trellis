#!/usr/bin/env python3
"""Forced orders for the attachment locks, on the real functions.

usage: attachment-lock-races.py LIB_DIR BASH GROUP [OLD_LIB_DIR...]

Every actor is its own process in a throw-away home. A process is stopped where
the order needs it: the text of _attachment_lock_drop gets named pauses in a
copy in memory, and a missing seam is an error, so no case can pass without
having been forced. The product has no switch for this. A library from before
_attachment_lock_drop removed the link with rm, so there the pause is an rm
that waits and then runs the real one.

Prints one line per case. Exit 0 only if every case had the holders it wants.
"""
import hashlib
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time

import fcntl

ATTACHMENT = "11111111-2222-3333-4444-555555555555"
WAIT_SECONDS = 120
PRELUDE = r'''
lib=$1; kind=$2; d=$3; home=$d/home; common=$d/common
. "$lib/trellis-home.sh"; . "$lib/attachment.sh"
co=$(_attachment_hash_text "$common"); wt=$(_attachment_hash_text "$d/wt")
att=11111111-2222-3333-4444-555555555555
say() { printf '%s\n' "$2" > "$d/$1.tmp"; mv "$d/$1.tmp" "$d/$1"; }
await() { while [ ! -e "$d/$1" ]; do /bin/sleep 0.03; done; }
case "$kind" in
  checkout)
    link=$(_attachment_checkout_lock_path "$home" "$co"); holder_var=_ATTACHMENT_CHECKOUT_LOCK_HOLDER
    reclaim() { _attachment_checkout_lock_reclaim "$home" "$co" "$common"; }
    acquire() { _attachment_checkout_lock_acquire "$home" "$co" "$common"; }
    release() { _attachment_checkout_lock_release; }
    traps() { _attachment_install_checkout_lock_traps; } ;;
  worktree)
    link=$(_attachment_lock_path "$home" "$co" "$wt"); holder_var=_ATTACHMENT_LOCK_HOLDER
    reclaim() { _attachment_lock_reclaim "$home" "$co" "$wt" "$att"; }
    acquire() { _attachment_lock_acquire "$home" "$co" "$wt" "$att"; }
    release() { _attachment_lock_release; }
    traps() { _attachment_install_lock_traps; } ;;
  user)
    link=$(_attachment_user_lock_path "$home"); holder_var=_ATTACHMENT_USER_LOCK_HOLDER
    reclaim() { _attachment_user_lock_reclaim "$home"; }
    acquire() { _attachment_user_lock_acquire "$home" "$att"; }
    release() { _attachment_user_lock_release; }
    traps() { _attachment_install_user_lock_traps; } ;;
  job)
    . "$lib/attach-postjob.sh"
    link=$home/state/locks/worktree.job; holder_var=_APJ_JOB_LOCK
    reclaim() { :; }   # taking the job lock replaces a dead holder itself
    acquire() { _attach_postjob_job_lock "$link"; }
    release() { _attach_postjob_job_lock_release; } ;;
esac
helper=0
if declare -F _attachment_lock_drop >/dev/null; then
  helper=1
  src=$(declare -f _attachment_lock_drop)
  seam() {
    case "$src" in *"$1"*) src=${src/"$1"/"$2"} ;; *) say seam-missing "$1"; exit 99 ;; esac
  }
  seam 'my ($mode, $locks, $link, $holder) = @ARGV;' 'my ($mode, $locks, $link, $holder) = @ARGV;
    sub at { return if ($ENV{HOLD} // "") ne $_[0]; open(my $m, ">", "$ENV{D}/w"); print $m $$; close $m;
      rename("$ENV{D}/w", "$ENV{D}/paused"); select(undef, undef, undef, 0.03) until -e "$ENV{D}/go"; }
    END { if (($ENV{HOLD} // "") ne "") { my $s = $?; open(my $m, ">", "$ENV{D}/ended"); close $m; $? = $s } }
    at("before-lock");'
  seam 'chdir($folder) or exit 1;' 'at("after-lock"); chdir($folder) or exit 1;'
  seam 'unlink($link) or exit 1;' 'at("before-removal"); unlink($link) or exit 1; at("after-link");'
  seam 'unlink("$holder/$name") or $! == 2 or exit 1;' 'unlink("$holder/$name") or $! == 2 or exit 1; at("after-$name");'
  seam 'rmdir($holder) or exit 1;' 'rmdir($holder) or exit 1; at("after-rmdir");'
  case "$CUT" in
    comparison) seam 'exit($mode eq "release" ? 1 : 3) if $target ne $holder;' '' ;;
    lock) seam 'flock($folder, 2 | 4)' '1' ;;
    refused) seam 'flock($folder, 2 | 4)' 'do { $! = 9; 0 }' ;;   # EBADF, as from a network file system
  esac
  eval "$src"
  export D=$d
fi
slow() { if [ "$helper" = 1 ]; then export HOLD=$1; else PATH="$d/bin:$PATH"; hash -r; fi; }
fast() { unset HOLD; }
publisher() { [ "$kind" != worktree ] || : > "${!holder_var}/publisher.lock"; }
try() {
  local rc take=-
  reclaim; rc=$?
  if [ "$rc" -eq 0 ]; then acquire; take=$?; fi
  say "$1" "reclaim $rc take $take"
  await done
}
'''
SLOW_RM = '''#!/bin/bash
case "$1" in
  *.lock)
    echo $$ > "%D%/w"; mv "%D%/w" "%D%/paused"
    while [ ! -e "%D%/go" ]; do /bin/sleep 0.03; done
    /bin/rm "$@"; r=$?; : > "%D%/ended"; exit $r ;;
esac
exec /bin/rm "$@"
'''


def default_signals():
    # A background job of a shell ignores SIGINT, and its children inherit that.
    signal.signal(signal.SIGINT, signal.SIG_DFL)
    signal.pthread_sigmask(signal.SIG_UNBLOCK, [signal.SIGTERM])


class Stage(object):
    prelude, slow_rm = PRELUDE, SLOW_RM
    setup = '_attachment_prepare_state "$home" && _attachment_user_prepare_state "$home"'

    def __init__(self, lib, bash, kind, cut=""):
        self.lib, self.bash, self.kind, self.cut = lib, bash, kind, cut
        self.dir = os.path.realpath(tempfile.mkdtemp(prefix="lock-races."))
        self.children = []
        for name in ("home", "common", "wt", "bin"):
            os.mkdir(self.dir + "/" + name, 0o700)
        with open(self.dir + "/bin/rm", "w") as handle:
            handle.write(self.slow_rm.replace("%D%", self.dir))
        os.chmod(self.dir + "/bin/rm", 0o500)
        self.locks = os.path.join(self.dir, "home", "state", "locks")

    def spawn(self, argv, env=None):
        environment = {k: v for k, v in os.environ.items()
                       if not k.startswith(("TRELLIS_", "PERL", "BATS_"))}
        environment.update(HOME=self.dir + "/home", TRELLIS_HOME=self.dir + "/home",
                           TMPDIR=self.dir, CUT=self.cut)
        environment.update(env or {})
        path = "%s/log.%d" % (self.dir, len(self.children))
        # TERM waits until the child is on the list that close() ends.
        signal.pthread_sigmask(signal.SIG_BLOCK, [signal.SIGTERM])
        try:
            with open(path, "w") as log:
                child = subprocess.Popen(argv, env=environment, stdout=log, stderr=log,
                                         stdin=subprocess.DEVNULL, start_new_session=True,
                                         preexec_fn=default_signals)
            child.log_path = path
            self.children.append(child)
        finally:
            signal.pthread_sigmask(signal.SIG_UNBLOCK, [signal.SIGTERM])
        return child

    def shell(self, body, env=None, lib=None):
        return self.spawn([self.bash, "-c", self.prelude + body, "_", lib or self.lib, self.kind, self.dir], env)

    def output(self, child):
        with open(child.log_path) as handle:
            return handle.read().strip()

    def run(self, body, env=None):
        child = self.shell(body, env)
        child.wait(WAIT_SECONDS)
        return self.output(child)

    def see(self, name, child=None):
        path, end = self.dir + "/" + name, time.time() + WAIT_SECONDS
        while not os.path.exists(path):
            gone = child is not None and child.poll() is not None and not os.path.exists(path)
            if gone or os.path.exists(self.dir + "/seam-missing") or time.time() > end:
                raise RuntimeError("%s not reached: %s" % (name, [self.output(c)[-300:] for c in self.children]))
            time.sleep(0.02)
        with open(path) as handle:
            return handle.read().strip()

    def go(self, name="go"):
        open(self.dir + "/" + name, "w").close()

    def dead_owner(self):
        said = self.run('acquire; echo "took $?"; publisher; kill -KILL $$')
        if "took 0" not in said:
            raise RuntimeError("no dead owner: " + said)

    def holders(self, takers):
        """How many of the living takers were told that they hold the lock."""
        count, said = 0, []
        for name, child in takers:
            answer = self.see(name, child)
            count += answer.endswith("take 0") and child.poll() is None
            said.append("%s: %s" % (name, answer))
        self.said = "; ".join(said)
        return count

    def close(self):
        for child in self.children:
            try:
                os.killpg(child.pid, signal.SIGKILL)
            except OSError:
                pass
            child.wait()
        shutil.rmtree(self.dir, ignore_errors=True)


def kill(child, both=False):
    (os.killpg if both else os.kill)(child.pid, signal.SIGKILL)
    child.wait(WAIT_SECONDS)


# --- the orders that gave two holders before the change ---

def two_cleaners(s):
    s.dead_owner()
    b = s.shell('''slow before-lock; reclaim; rc=$?; fast; take=-
        if [ "$rc" = 0 ]; then acquire; take=$?; fi; say B "reclaim $rc take $take"; await done''')
    s.see("paused", b)
    a = s.shell("try A")
    s.see("A", a)
    s.go()
    s.see("B", b)
    return s.holders([("A", a), ("B", b), ("C", s.shell("try C"))])


def release_killed_after_link(s):
    second = s.shell('reclaim; say second-ready $?; await second-go; acquire; say second "take $?"; await done')
    s.see("second-ready", second)
    owner = s.shell('''acquire; say owner $?; await owner-go
        if [ "$helper" = 1 ]; then slow after-link
        else rm() { command rm "$@"; [ "$1" != "$link" ] || kill -KILL $$; }; fi
        release''')
    s.see("owner", owner)
    cleaner = s.shell('''kill() { if [ "$1" = -0 ]; then say cleaner-paused 1; await cleaner-go; fi; builtin kill "$@"; }
        try cleaner''')
    s.see("cleaner-paused", cleaner)
    s.go("owner-go")
    if s.has_helper:
        s.see("paused", owner)
        kill(owner, both=True)
    owner.wait(WAIT_SECONDS)
    s.go("second-go")
    s.see("second", second)
    s.go("cleaner-go")
    return s.holders([("second", second), ("cleaner", cleaner)])


def leftover(where, point="before-lock", both=False):
    """The shell dies while its removal waits; the removal runs after the next owner took the lock."""
    def order(s):
        if where == "clean-up":
            s.dead_owner()
            first = s.shell("slow %s; reclaim" % point)
        elif where == "release":
            first = s.shell("acquire; publisher; slow %s; release" % point)
        else:
            first = s.shell("traps; acquire; slow %s; say up 1; while :; do /bin/sleep 0.05; done" % point)
            s.see("up", first)
            os.kill(first.pid, signal.SIGTERM)
        s.see("paused", first)
        if where == "exit handler":
            os.kill(first.pid, signal.SIGTERM)
            first.wait(WAIT_SECONDS)
        else:
            kill(first, both)
        second = s.shell("try second")
        s.see("second", second)
        if not both:
            s.go()
            s.see("ended")
        third = s.shell("try third")
        takers = [("second", second), ("third", third)]
        # Both may have been refused while the helper still had the folder.
        return s.holders(takers) or s.holders(takers + [("later", s.shell("try later"))])
    return order


FIVE = [
    ("two cleaners", two_cleaners),
    ("release killed after the link is gone", release_killed_after_link),
    ("shell killed in release, its removal waits", leftover("release")),
    ("shell killed in clean-up, its removal waits", leftover("clean-up")),
    ("second TERM in the exit handler", leftover("exit handler")),
]
POINTS = ["before-lock", "after-lock", "before-removal", "after-link", "after-owner.json",
          "after-publisher.lock", "after-rmdir"]


def helper_killed(where, point):
    """Only the helper dies; its shell goes on and tries again."""
    def order(s):
        if where == "release":
            first = s.shell('''acquire; publisher; slow %s; release; say first $?; fast; await again
                release; say again-said $?; await done''' % point)
        else:
            s.dead_owner()
            first = s.shell('''slow %s; reclaim; say first $?; fast; await again
                reclaim; rc=$?; take=-; [ "$rc" != 0 ] || { acquire; take=$?; }
                say again-said "reclaim $rc take $take"; await done''' % point)
        os.kill(int(s.see("paused", first)), signal.SIGKILL)
        if s.see("first", first) != "1":
            raise RuntimeError("a killed helper must be status 1")
        second = s.shell("try second")
        s.see("second", second)
        s.go("again")
        s.see("again-said", first)
        takers = [("second", second), ("third", s.shell("try third"))]
        return s.holders(takers + ([("again-said", first)] if where == "clean-up" else []))
    return order


def signalled(point, number, group):
    """TERM or Ctrl-C while the release helper is at POINT: it ends, the exit handler finishes, the shell exits."""
    def order(s):
        first = s.shell('traps; acquire; publisher; slow %s; release; say went-on $?; await done' % point)
        s.see("paused", first)
        second = s.shell("try second")
        s.see("second", second)
        (os.killpg if group else os.kill)(first.pid, number)
        time.sleep(0.2)
        s.go()
        first.wait(WAIT_SECONDS)
        if os.path.exists(s.dir + "/went-on"):
            raise RuntimeError("the shell went on after the signal")
        return s.holders([("second", second), ("third", s.shell("try third"))])
    return order


# --- the native detach program ---

NATIVE = r'''
import fcntl, importlib.util, os, stat, sys, time
lib, d, kind, point, how, co, wt = sys.argv[1:]
spec = importlib.util.spec_from_file_location("detach_native", lib + "/detach_native.py")
m = importlib.util.module_from_spec(spec); m.ATTACHMENT_FS = lib + "/attachment_fs.py"; spec.loader.exec_module(m)
home, common, att = d + "/home", d + "/common", "11111111-2222-3333-4444-555555555555"
def tell(name, text):
    with open(d + "/" + name + ".tmp", "w") as handle: handle.write(text)
    os.rename(d + "/" + name + ".tmp", d + "/" + name)
real = {"flock": fcntl.flock, "readlink": os.readlink, "unlink": os.unlink, "rmdir": os.rmdir}
def stop():
    if how == "killed": os.kill(os.getpid(), 9)
    tell("paused", str(os.getpid()))
    while not os.path.exists(d + "/go"): time.sleep(0.03)
def restore(): fcntl.flock, os.readlink, os.unlink, os.rmdir = (real[k] for k in ("flock", "readlink", "unlink", "rmdir"))
if point == "before":
    if hasattr(m, "drop_lock"):
        drop = m.drop_lock
        def late(*a): stop(); return drop(*a)
        m.drop_lock = late
    else:
        def late(path, **k): restore(); stop(); return real["unlink"](path, **k)
        os.unlink = late
elif point == "refused":
    def refuse(fd, how):
        if stat.S_ISDIR(os.fstat(fd).st_mode): raise OSError(9, "Bad file descriptor")
        return real["flock"](fd, how)
    fcntl.flock = refuse
elif point != "none":
    drop = m.drop_lock
    def armed(*a):
        calls = []
        def after(name):
            def call(*x, **k):
                done = real[name](*x, **k); calls.append(name)
                if point == name + (str(calls.count(name)) if name == "unlink" else ""): stop()
                return done
            return call
        fcntl.flock, os.readlink, os.unlink, os.rmdir = (after(k) for k in ("flock", "readlink", "unlink", "rmdir"))
        try: return drop(*a)
        finally: restore()
    m.drop_lock = armed
take = "-"
try: rc = m.checkout_lock_reclaim(home, co, common) if kind == "checkout" else m.worktree_lock_reclaim(home, co, wt, att)
except OSError as error: rc = "raised " + type(error).__name__
if rc == 0:
    take, held = m.checkout_lock_acquire(home, co, common) if kind == "checkout" else m.worktree_lock_acquire(home, co, wt, att)
tell("native", "reclaim %s take %s" % (rc, take))
while not os.path.exists(d + "/done"): time.sleep(0.05)
'''


def native_program(s, point, how, env=None):
    digest = lambda text: hashlib.sha256(text.encode()).hexdigest()
    return s.spawn([sys.executable, "-I", "-B", "-c", NATIVE, s.lib, s.dir, s.kind, point, how,
                    digest(s.dir + "/common"), digest(s.dir + "/wt")], env)


def native_cleaner(point, how):
    def order(s):
        s.dead_owner()
        native = native_program(s, point, how)
        if how == "killed":
            if native.wait(WAIT_SECONDS) != -signal.SIGKILL:
                raise RuntimeError("the native cleaner did not reach %s: %s" % (point, s.output(native)))
        else:
            s.see("paused", native)
        first = s.shell("try first")
        s.see("first", first)
        takers = [("first", first)]
        if how == "late":
            s.go()
            s.see("native", native)
            takers.append(("native", native))
        return s.holders(takers + [("third", s.shell("try third"))])
    return order


# --- refusals ---

def expect(s, title, got, wanted):
    if got != wanted:
        raise RuntimeError("%s: got %r, wanted %r" % (title, got, wanted))


def ln_killed(s):
    """ln dies just after it made the link: the link names the taker's own folder, so the lock is taken."""
    os.mkdir(s.dir + "/killed-ln")
    with open(s.dir + "/killed-ln/ln", "w") as handle:
        handle.write('#!/bin/bash\n/bin/ln "$@"\n: > "%s/ln-killed"\nkill -KILL $$\n' % s.dir)
    os.chmod(s.dir + "/killed-ln/ln", 0o500)
    first = s.shell('PATH="$d/killed-ln:$PATH"; hash -r; acquire; say first "take $?"; await free; release; say freed $?; await done')
    s.see("first", first)
    s.see("ln-killed")
    count = s.holders([("first", first), ("second", s.shell("try second"))])
    s.go("free")
    expect(s, "release", s.see("freed", first), "0")
    expect(s, "what is left", os.listdir(s.locks), [])
    # Another owner was quicker: its link is still a refusal, and stays.
    expect(s, "the link of another owner",
           s.run('ln() { /bin/ln -s .other "$link"; /bin/ln "$@"; }; acquire; echo "$? $(readlink "$link")"'), "3 .other")
    expect(s, "its folder", [name for name in os.listdir(s.locks) if ".holder-" in name], [])
    return count


def folder_refused(s):
    """The system will not lock the folder: nothing is taken, the folder is named, and nobody is locked out."""
    expect(s, "taking, and what it leaves", s.run('acquire; echo "take $?"; ls -A "$home/state/locks"').splitlines()[-1:], ["take 1"])
    named = "cannot lock the folder " + s.locks
    expect(s, "taking names the folder", named in s.output(s.children[-1]), True)
    # A lock that 1.10.0 left there: clean-up fails too, and says why.
    s.run('_attachment_lock_drop_ready() { :; }; acquire; kill -KILL $$')
    said = s.run('reclaim; echo "clean-up $?"')
    expect(s, "clean-up", (said.splitlines()[-1:], named in said), (["clean-up 1"], True))
    s.cut = ""
    return s.holders([("first", s.shell("try first"))])


def native_folder_refused(s):
    native = native_program(s, "refused", "")
    expect(s, "native", s.see("native", native), "reclaim 0 take 1")
    expect(s, "nothing is left", os.listdir(s.locks), [])
    expect(s, "the folder is named", "cannot lock the folder " + s.locks in s.output(native), True)
    return s.holders([("first", s.shell("try first"))])


def folder_busy(s):
    folder = os.open(s.locks, os.O_RDONLY)
    fcntl.flock(folder, fcntl.LOCK_EX)
    owner = s.shell('''acquire; say owner $?; await free; release; rc=$?
        [ "$(dirname "$link")/$(readlink "$link")" = "${!holder_var}" ] && mine=yes || mine=no
        say released "$rc mine $mine"; await done''')
    expect(s, "taking while the folder is busy", s.see("owner", owner), "0")
    s.go("free")
    expect(s, "release while the folder is busy", s.see("released", owner), "1 mine yes")
    kill(owner)
    expect(s, "clean-up while the folder is busy", s.run("reclaim; echo $?"), "3")
    waiter = s.shell('attachment_checkout_lock_wait "$home" "$co" "$common"; say waiter "take $?"; await done')
    time.sleep(1.5)
    if os.path.exists(s.dir + "/waiter"):
        raise RuntimeError("the waiter did not wait: " + s.see("waiter"))
    os.close(folder)
    return s.holders([("waiter", waiter)])


def release_without_own_link(s):
    left = lambda: sorted(name for name in os.listdir(s.locks) if ".holder-" in name)
    expect(s, "release after the link went away",
           s.run('acquire; publisher; /bin/rm "$link"; release; echo "$? [${!holder_var:-}]"'), "0 []")
    expect(s, "its folder", left(), [])
    expect(s, "release when the link names another owner",
           s.run('acquire; /bin/rm "$link"; ln -s .other "$link"; release; echo "$? $(readlink "$link")"'), "1 .other")
    expect(s, "its folder stays", len(left()), 1)
    os.unlink(s.locks + "/" + [n for n in os.listdir(s.locks) if n.endswith(".lock")][0])
    return s.holders([("first", s.shell("try first"))])


def publisher_alive(s):
    s.dead_owner()
    holder = [name for name in os.listdir(s.locks) if ".holder-" in name][0]
    handle = os.open(s.locks + "/" + holder + "/publisher.lock", os.O_RDONLY)
    fcntl.flock(handle, fcntl.LOCK_EX)
    expect(s, "clean-up while a publisher lives", s.run("reclaim; echo $?"), "3")
    os.close(handle)
    return s.holders([("first", s.shell("try first"))])


def helper_status(s):
    """A killed helper is 'unavailable' (5) to callers, not 'broken state' (4); an unknown locale stays quiet."""
    s.dead_owner()
    child = s.shell('slow before-removal; attachment_checkout_lock_reclaim "$home" "$co" "$common"; say public $?; await done')
    os.kill(int(s.see("paused", child)), signal.SIGKILL)
    expect(s, "public status", s.see("public", child), "5")
    said = s.run('reclaim; acquire; LC_ALL=xx_YY.UTF-8; export LC_ALL; release > "$d/quiet" 2>&1; echo $?; cat "$d/quiet"')
    expect(s, "release under an unknown locale", said.splitlines()[-1:], ["0"])
    return s.holders([("first", s.shell("try first"))])


def no_perl(s):
    said = s.run('''_attachment_lock_drop_ready() { return 1; }; acquire; echo "take $?"; [ -L "$link" ] || echo none''')
    expect(s, "taking without the helper", said.splitlines(), ["take 1", "none"])
    return s.holders([("first", s.shell("try first"))])


def old_leftovers(s):
    """What a killed 1.10.0 owner leaves: the record without publisher.lock, and a folder no link names."""
    body = '''acquire; h=${!holder_var}; [ ! -e "$h/publisher.lock" ] || exit 9
        mkdir -m 700 "$h.unlinked"; echo "took $?"; kill -KILL $$'''
    expect(s, "fixture", s.run(body), "took 0")
    count = s.holders([("first", s.shell("try first"))])
    expect(s, "the unlinked folder stays", sum(n.endswith(".unlinked") for n in os.listdir(s.locks)), 1)
    return count


# --- the same process under another clock ---

ZONES = [("Asia/Kolkata", "UTC"), ("UTC", "Asia/Kathmandu"), ("Etc/GMT+12", "Pacific/Kiritimati")]
SECONDS_ZONES = [("UTC", "XXX-04:20:30"), ("XXX-04:20:30", "UTC")]   # POSIX allows seconds in an offset
SUMMER_ZONES = ("XXX24:59:59", "XXX-24:59:59YYY,J1/0,J365/25")   # daylight saving all year: 51 hours less 2 seconds
FAR_ZONES = ("XXX48", "XXX-48")                                  # more than POSIX allows; macOS takes them


def owner_first(s, owner, start_caller):
    """The holders, once OWNER surely has the lock and lives: then one holder means the caller was refused."""
    expect(s, "the owner", s.see(*owner), "reclaim 0 take 0")
    count = s.holders([owner, start_caller()])
    expect(s, "the owner's exit", owner[1].poll(), None)
    return count


def other_zone(owner_zone, caller_zone):
    return lambda s: owner_first(s, ("first", s.shell("try first", {"TZ": owner_zone})),
                                 lambda: ("second", s.shell("try second", {"TZ": caller_zone})))


def native_other_zone(owner_zone, caller_zone):
    return lambda s: owner_first(s, ("first", s.shell("try first", {"TZ": owner_zone})),
                                 lambda: ("native", native_program(s, "none", "", {"TZ": caller_zone})))


def native_owner(s):
    return owner_first(s, ("native", native_program(s, "none", "", {"TZ": "UTC"})),
                       lambda: ("second", s.shell("try second", {"TZ": "XXX-04:20"})))


# A child accepts the lock of its own parent, and only with a birth it can read.
PARENT_CHECK = r'''lib=$1; home=$2
    . "$lib/trellis-home.sh"; . "$lib/attachment.sh"
    eval "$(sed -n '/^attach_user_configure_lock_valid()/,/^}/p' "$lib/../attach-project.sh")"
    TRELLIS_CONFIGURE_USER_LOCK=1
    attach_user_configure_lock_valid "$home"'''


def parent_owner(owner=None, child=None, births=("same", "drift", "far", "unknown"), wanted="0 0 4 4"):
    """'configure' holds the user lock and starts the target release's attach-project.sh."""
    def order(s):
        first = s.shell(r'''acquire || exit 1
            owner=${!holder_var}/owner.json; own=$(jq -r .process_birth "$owner"); said=
            for birth in $births; do
              case "$birth" in
                same) text=$own ;;
                drift) text=$(/usr/bin/perl -e '$_ = shift; s/(\d\d)( \d{4} *)$/sprintf("%02d", $1 < 58 ? $1 + 2 : $1 - 2) . $2/e; print' "$own") ;;
                far) text=$(/usr/bin/perl -e '$_ = shift; s/(\d{4})( *)$/($1 - 1) . $2/e; print' "$own") ;;
                *) text=$birth ;;
              esac
              changed=$(jq --arg text "$text" '.process_birth = $text' "$owner") && echo "$changed" > "$owner" || exit 1
              "$BASH" -c "$check" _ "$child" "$home"; said="$said $?"
            done
            say verdict "${said# }"
            say first "parent take 0"; await done''',
                        {"TZ": "XXX-04:20", "check": PARENT_CHECK, "child": child or s.lib, "births": " ".join(births)}, owner)
        expect(s, "parent births " + " ".join(births), s.see("verdict", first), wanted)
        return s.holders([("first", first)])
    return order


def mixed(owner, caller, owner_zone, caller_zone):
    """The owner and the caller come from two releases."""
    return lambda s: owner_first(s, ("first", s.shell("try first", {"TZ": owner_zone}, owner)),
                                 lambda: ("second", s.shell("try second", {"TZ": caller_zone}, caller)))


# recorded, current, and whether the two texts prove two processes
BIRTHS = [
    ("Fri Dec 25 10:10:07 2026    ", "Fri Dec 25 10:10:07 2026    ", False),
    ("Fri Dec 25 10:10:07 2026    ", "Fri Dec 25 04:40:07 2026    ", False),   # +05:30
    ("Fri Jan  1 03:00:07 2027    ", "Thu Dec 31 21:15:07 2026    ", False),   # +05:45, over New Year
    ("Wed Mar  1 01:00:00 2028    ", "Tue Feb 29 23:00:00 2028    ", False),   # over a leap day
    ("Fri Dec 25 10:10:07 2026    ", "Fri Dec 25 10:10:08 2026", False),       # one second, as on Linux
    ("Fri Dec 25 10:10:07 2026    ", "Fri Dec 25 04:40:05 2026    ", False),   # both
    ("Fri Dec 25 10:10:07 2026    ", "Fri Dec 25 05:50:07 2026    ", False),   # +04:20
    ("Fri Dec 25 10:10:07 2026    ", "Fri Dec 11 09:10:07 2026    ", False),   # 337 hours
    ("Fri Dec 25 10:10:07 2026    ", "Fri Dec 25 10:10:10 2026    ", False),      # 3 seconds
    ("Fri Dec 25 10:10:07 2026    ", "Fri Dec 25 04:40:37 2026    ", False),
    ("Fri Dec 25 10:10:07 2026    ", "Fri Dec 25 05:49:37 2026    ", False),   # +04:20:30
    ("Fri Dec 25 10:10:07 2026    ", "Fri Dec 11 09:10:05 2026    ", False),   # 337 hours and 2 seconds
    ("Fri Dec 25 10:10:07 2026    ", "Fri Dec 11 09:10:04 2026    ", True),
    ("Fri Dec 25 10:10:07 2026    ", "Fri Dec 25 10:10:07 2025    ", True),
    ("Fri Dec 99 10:10:07 2026    ", "Fri Dec 25 10:10:07 2026    ", False),
    ("Sat Feb 31 12:00:00 2026    ", "Fri Dec 25 10:10:07 2026    ", False),   # no such day proves nothing
    ("Thu Apr 31 12:00:00 2026    ", "Fri Dec 25 10:10:07 2026    ", False),
    ("Mon Feb 29 12:00:00 2027    ", "Fri Dec 25 10:10:07 2026    ", False),
    ("Mon Feb 29 12:00:00 2100    ", "Fri Dec 25 10:10:07 2026    ", False),
    ("Tue Feb 29 12:00:00 2000    ", "Fri Dec 25 10:10:07 2026    ", True),
    ("Thu Apr 30 12:00:00 2026    ", "Fri Dec 25 10:10:07 2026    ", True),
    ("test-dead-process", "Fri Dec 25 10:10:07 2026    ", False),
    ("UTC Fri Dec 25 10:10:07 2026", "Fri Dec 25 10:10:27 2026    ", False),
]


def births(s):
    """The shell and the native program give the same, expected answer for every pair."""
    wanted = [str(int(differs)) for _, _, differs in BIRTHS]
    calls = "; ".join('trellis_birth_differs "%s" "%s" && echo 1 || echo 0' % pair[:2] for pair in BIRTHS)
    expect(s, "shell", s.run(calls).split(), wanted)
    for text in ("", "unknown"):
        expect(s, "a birth that cannot be read", s.run('trellis_birth_differs "Fri Dec 25 10:10:07 2026" "%s"; echo $?' % text), "2")
    program = "import runpy, sys; lib = sys.argv[1]\n" \
              "f = runpy.run_path(lib + '/detach_native.py', {'ATTACHMENT_FS': lib + '/attachment_fs.py'})['birth_differs']\n" \
              "for i in range(2, len(sys.argv), 2): print(int(f(*sys.argv[i:i + 2])))"
    native = s.spawn([sys.executable, "-I", "-B", "-c", program, s.lib] + [text for pair in BIRTHS for text in pair[:2]])
    native.wait(WAIT_SECONDS)
    expect(s, "native", s.output(native).split(), wanted)
    return s.holders([("first", s.shell("try first"))])


def reused_number(s):
    """A live process that started at another time is not the owner: its number was used again."""
    s.run('_attachment_test_stage_checkout_lock "$home" "$co" "$common" %d "Sat Jan  1 03:07:00 2000    "' % os.getpid())
    return s.holders([("first", s.shell("try first"))])


def cases(group, olds=()):
    kinds = ("checkout", "worktree", "user")
    if group in kinds:
        return [(group, name, order, "", 1) for name, order in FIVE]
    if group == "parts":
        # Without either half of the helper the old fault is back.
        return [("checkout", "no comparison: " + FIVE[0][0], FIVE[0][1], "comparison", 2),
                ("checkout", "no comparison: " + FIVE[2][0], FIVE[2][1], "comparison", 2),
                ("checkout", "no kernel lock: shell killed after the comparison",
                 leftover("release", "before-removal"), "lock", 2)]
    if group == "stops":
        return [("worktree", "%s, %s, %s killed" % (where, point, "both" if both else "shell"),
                 leftover(where, point, both), "", 1)
                for where in ("clean-up", "release") for point in POINTS for both in (False, True)]
    if group == "helper":
        return [("worktree", "%s, %s, helper killed" % (where, point), helper_killed(where, point), "", 1)
                for where in ("clean-up", "release") for point in POINTS]
    if group == "signals":
        return [("worktree", "%s at %s" % (name, point), signalled(point, number, group_wide), "", 1)
                for point in POINTS
                for name, number, group_wide in (("TERM", signal.SIGTERM, False), ("Ctrl-C", signal.SIGINT, True))]
    if group == "native":
        return [(kind, "native cleaner late", native_cleaner("before", "late"), "", 1) for kind in kinds[:2]]
    if group == "native-stops":
        steps = {"checkout": ["flock", "readlink", "unlink1", "unlink2", "rmdir"],
                 "worktree": ["flock", "readlink", "unlink1", "unlink2", "unlink3", "rmdir"]}
        return [(kind, "native cleaner %s after %s" % (how, step), native_cleaner(step, how), "", 1)
                for kind in kinds[:2] for step in steps[kind] for how in ("killed", "late")]
    if group == "clock":
        return [(kind, "owner in %s, caller in %s" % zones, other_zone(*zones), "", 1)
                for kind, zones in zip(kinds, ZONES)] + \
               [(kind, "native caller in another zone", native_other_zone("XXX-04:20", "UTC"), "", 1) for kind in kinds[:2]] + \
               [("checkout", "owner in %s, caller in %s" % zones, other_zone(*zones), "", 1) for zones in SECONDS_ZONES] + \
               [("checkout", "owner in %s, native caller in %s" % zones, native_other_zone(*zones), "", 1)
                for zones in SECONDS_ZONES] + \
               [(kind, "owner in %s, caller in %s" % SUMMER_ZONES, other_zone(*SUMMER_ZONES), "", 1) for kind in kinds + ("job",)] + \
               [("checkout", "owner in %s, native caller in %s" % SUMMER_ZONES, native_other_zone(*SUMMER_ZONES), "", 1),
                ("checkout", "owner in %s, caller in %s" % FAR_ZONES, other_zone(*FAR_ZONES), "", 1),
                ("checkout", "UTC to custom", other_zone("UTC", "XXX-04:20"), "", 1),
                ("checkout", "custom to UTC", other_zone("XXX-04:20", "UTC"), "", 1),
                ("checkout", "native owner in UTC", native_owner, "", 1),
                ("job", "UTC to custom", other_zone("UTC", "XXX-04:20"), "", 1),
                ("user", "parent birth required", parent_owner(), "", 1),
                ("checkout", "two start times", births, "", 1), ("checkout", "a number used again", reused_number, "", 1)]
    if group == "releases":
        chosen = []
        for old in olds:
            for kind in kinds + ("job",):
                chosen += [(kind, "%s owner, this caller, %s to %s" % ((old,) + zones), mixed(old, None, *zones), "", 1)
                           for zones in (("UTC", "UTC"), ("UTC", "XXX-04:20"))]
                chosen.append((kind, "this owner, %s caller" % old, mixed(None, old, "XXX-04:20", "XXX-04:20"), "", 1))
            chosen += [("user", "%s parent, this child" % old, parent_owner(old, None), "", 1),
                       ("user", "this parent, %s child" % old, parent_owner(None, old, ("same",), "0"), "", 1)]
        return chosen
    if group == "refusals":
        return [(kind, "release without its own link", release_without_own_link, "", 1) for kind in kinds] + \
               [(kind, "ln killed after it made the link", ln_killed, "", 1) for kind in kinds] + \
               [(kind, "folder lock refused", folder_refused, "refused", 1) for kind in kinds] + \
               [(kind, "folder lock refused, native", native_folder_refused, "", 1) for kind in kinds[:2]] + \
               [("checkout", "folder busy", folder_busy, "", 1),
                ("worktree", "publisher alive", publisher_alive, "", 1),
                ("checkout", "helper killed, unknown locale", helper_status, "", 1),
                ("checkout", "no perl", no_perl, "", 1),
                ("checkout", "left by a dead 1.10.0 owner", old_leftovers, "", 1)]
    raise SystemExit("unknown group: " + group)


def run_cases(stage_class, lib, bash, chosen):
    # TERM ends this program through the clean-up below, not past it.
    signal.signal(signal.SIGTERM, lambda number, frame: sys.exit(128 + number))
    bad = total = 0
    for kind, name, order, cut, wanted in chosen:
        total += 1
        stage = None
        try:
            stage = stage_class(lib, bash, kind, cut)
            stage.run(stage.setup)
            got = order(stage)
            detail = stage.said
        except (RuntimeError, OSError, ValueError, IndexError, subprocess.SubprocessError) as error:
            got, detail = None, "%s: %s" % (type(error).__name__, str(error)[-300:])
        finally:
            if stage is not None:
                stage.close()
        bad += got != wanted
        print("%s %s: %s: holders %s, wanted %d (%s)"
              % ("ok" if got == wanted else "FAIL", kind, name, got, wanted, detail), flush=True)
    print("cases %d, failed %d" % (total, bad))
    return 1 if bad or not total else 0


def main():
    lib, bash, group = sys.argv[1:4]
    with open(lib + "/attachment.sh") as handle:
        Stage.has_helper = "_attachment_lock_drop()" in handle.read()
    return run_cases(Stage, lib, bash, cases(group, sys.argv[4:]))


if __name__ == "__main__":
    sys.exit(main())
