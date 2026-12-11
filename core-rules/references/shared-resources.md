# Shared resources: machine slots, load, and containers

Several lanes, and several projects, share one machine and often one Docker
daemon. Four payload scripts turn the sharing rules into code. Each is a
wrapper: it takes a command after `--`, decides when and against what it
runs, and returns the command's status. None changes a project's own test
commands, and no project is switched over by shipping them.

| Script | Rule it enforces |
|---|---|
| `scripts/load-gate.sh` | Start heavy work only while the 1-minute load is under the machine limit, the project is not on hold, and no priority job is waiting. |
| `trellis heavy` (spec 054) | At most N heavy runs hold a slot at once (unchanged; listed for the composition). |
| `scripts/laptop-slot.sh` | At most N jobs on a shared box, and at most one per project. |
| `scripts/docker-endpoint.sh` | Every container run names its Docker endpoint; nothing falls back to a default socket. |
| `scripts/tc-session.sh` | Testcontainers cleanup removes only the sessions the run itself logged. |

## Load gate in front of the slot gate

    load-gate.sh -- trellis heavy --lane NAME -- <cmd...>

`trellis heavy` caps ordinary-slot concurrency without gating on host load and
cannot make one project yield to another; spec 054 lists both as non-goals for
ordinary slots, so they live in a separate front gate rather than in the
supervisor. (The opt-in second `process-gate` slot, `process_gate_slots: 2`,
does check host headroom before borrowing an ordinary slot: 1-minute load
`<= process_gate_overflow_load_per_cpu × effective CPUs` [default `6`, env
`TRELLIS_HEAVY_GATE_OVERFLOW_LOAD_PER_CPU`], available RAM `>= max(8 GiB, 25%)`
and normal macOS VM pressure, swap `< 80%` with zero swap in/out between two
polls, free disk `>= max(20 GiB, 5% of volume)` by default on checked paths
(`process_gate_overflow_disk_floor_gib` [default `20`, env
`TRELLIS_HEAVY_GATE_OVERFLOW_DISK_FLOOR_GIB`] and
`process_gate_overflow_disk_floor_pct` [default `5`, `0` disables percentage,
env `TRELLIS_HEAVY_GATE_OVERFLOW_DISK_FLOOR_PCT`]), and 30 s
stagger; after `process_gate_max_hold_seconds` [default `1800`, env
`TRELLIS_HEAVY_GATE_MAX_HOLD_SECONDS`], load, swap activity and stagger are
waived while memory, swap use and disk still apply. `trellis heavy --status`
and waiting heartbeats print the measured value and threshold on every denial;
see `core-rules/skills/process-gate/references/tests.md`.) The order matters: a
job that is held or load-blocked waits outside the slot gate, so it never sits
on a slot another project could use. The load gate only admits; it holds
nothing while the command runs.

State lives in `$TRELLIS_LOAD_GATE_DIR`, else `$TRELLIS_HOME/locks/load-gate`:

- `load-max`: the machine limit (default: the CPU count). `--max-load` or
  `TRELLIS_LOAD_MAX` may lower it for one job, never raise it.
- `settle`: seconds between admissions (default 15), so the load average can
  show one admitted job before the next one starts.
- `hold/<project>`: written by `--hold PROJECT [--reason TEXT]`, removed by
  `--release PROJECT`. The project defaults to the repository's directory name,
  shared by all of its worktrees.
- `priority`: a label set by `--priority LABEL`. While a job with that label is
  waiting, other jobs yield; once it is admitted or gone, they proceed. A
  priority job whose project is on hold does not count. Priority has no aging:
  a steady stream of priority jobs keeps the others waiting until
  `--no-priority`.

Admissions are serialised by an flock(2) on `admit.flock`, which the kernel
releases when its holder dies. `load-gate.sh --status` prints the limit, the
current load, holds, the priority, and the waiters. A wait ends with exit 75
when `--timeout` passes (the last check happens at the deadline) and with 78
when `load-max`, `settle` or `priority` is malformed. An unreadable load
average keeps the job waiting; a corrupt `last-admit` costs one settle gap.

## One slot per project on a shared box

    laptop-slot.sh [--dir DIR] [--slots N] [--prefix P] [--project NAME] -- <cmd...>

The helper takes `DIR/project-<NAME>.lock` and then the first free `DIR/<P><i>`.
The locks are flock(2) locks, so on Linux they also exclude the inline form
`( until flock -n 8 || flock -n 9; do sleep 10; done; <cmd> ) 8>slot1 9>slot2`;
pass `--prefix` to share that form's slot files during a migration. A nested
call from the project that already holds the slot runs directly; the lock
directory is compared after resolving symlinks and trailing slashes. The locks
follow the command's processes, so a background child that outlives the
command still holds the slot until it exits.

The lock directory is `--dir`, else `$TRELLIS_SLOT_LOCK_DIR`, else
`~/scratch/trellis/locks` (owner rule 2026-12-07: no new top-level directories
in `~`). Under `~/scratch` the helper writes a `.keep` with a reason line in
the top-level entry, because `~/scratch/reap.sh` judges idleness by mtime and
flock never touches it. `scripts/migrate-slot-locks.sh [--from DIR] [--to DIR]
[--dry-run]` moves existing lock files (default from `~/audit-1202-verify`)
with no gap: it hard-links each inode into the new directory, then atomically
renames a symlink to the new path over the old name, so current holders keep
their lock and jobs opening either path lock the same inode. It refuses a
conflicting file at the destination and fails before any change across file
systems.

## Explicit Docker endpoint

    docker-endpoint.sh --context NAME | --host URL | --none -- <cmd...>

With `DOCKER_HOST` unset, the Docker CLI uses the current context and
Testcontainers probes default sockets, so a test run can land on a machine no
one chose. The wrapper always sets `DOCKER_HOST`, clears `DOCKER_CONTEXT`, and
refuses to run with no endpoint option. A `tc.host` line in
`~/.testcontainers.properties`, or a `TC_HOST` / `TESTCONTAINERS_TC_HOST`
variable, overrides `DOCKER_HOST` for Testcontainers, so the wrapper refuses it
(exit 78).

Testcontainers falls through to the default sockets (`/var/run/docker.sock`,
`$XDG_RUNTIME_DIR/docker.sock`, `~/.docker/run/docker.sock`,
`~/.docker/desktop/docker.sock`, `/run/user/<uid>/docker.sock`) when the
`DOCKER_HOST` it tried does not answer. So `--none`, for hosts that must not
run containers, refuses to run (exit 78) while any of those exists; a bare
`DOCKER_HOST=unix:///nonexistent/docker.sock` is not enough on such a host.
With `--context` or `--host`, an endpoint that is down also lets
Testcontainers fall through to a local default socket.

## Own-session Testcontainers cleanup

    tc-session.sh run --log FILE -- <cmd...>

Testcontainers labels every container, network and volume with a per-process session
id. `run` exports `TRELLIS_TC_SESSION_LOG`; the test setup records each container it
starts (`tc-session.sh record --log "$TRELLIS_TC_SESSION_LOG" <id>`). After the
command, only the logged sessions are removed. Each candidate's label is
re-read before removal, a removal Ryuk wins (or finishes within 5 s) is not a
failure, nothing is pruned, and sessions that appeared during
the run without being recorded are reported and left alone. Cleanup refuses to
run without an explicit `DOCKER_HOST`.
