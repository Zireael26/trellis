#!/usr/bin/env bash
# load-gate — admit a heavy command only while the machine's load allows it.
#
#   load-gate.sh [--project NAME] [--label NAME] [--max-load N] [--timeout SECONDS] -- <cmd...>
#   load-gate.sh --hold PROJECT [--reason TEXT]
#   load-gate.sh --release PROJECT
#   load-gate.sh --priority LABEL | --no-priority
#   load-gate.sh --status
#
# A front gate for "trellis heavy" (spec 054), composed as
#
#   load-gate.sh -- trellis heavy [--light] [--lane NAME] -- <cmd...>
#
# "trellis heavy" caps how many heavy runs hold a slot at once; it does not look
# at the load other work puts on the machine, and it has no way to make one
# project yield to another (spec 054 lists both as non-goals). This gate adds
# the three controls one project's own heavy.sh wrapper carried, machine-wide
# and for every project:
#
#   load     waits while the 1-minute load average is at or above the limit.
#            The limit is the machine file DIR/load-max (default: the CPU
#            count); --max-load or TRELLIS_LOAD_MAX can only lower it.
#   hold     waits while DIR/hold/<project> exists (--hold / --release), so an
#            owner can make one project yield the machine to the others.
#   priority waits while DIR/priority names another label that is waiting, so
#            one urgent job goes first. A priority job whose own project is on
#            hold does not count: it cannot go first, so nobody yields to it.
#            Priority is an owner override with no aging: while the label is
#            set, a steady stream of its jobs, or one that waits for a lower
#            --max-load of its own, keeps the others waiting. --no-priority
#            ends it.
#
# It goes in front of the slot gate because a held or load-blocked job must not
# sit inside a slot that another project could use. It only admits: nothing is
# held while the command runs. Admissions are spaced by DIR/settle seconds
# (default 15) so the load average can show one admitted job before the next
# is let in; without it, every waiter would start the moment the load dips.
#
# DIR is $TRELLIS_LOAD_GATE_DIR, else $TRELLIS_HOME/locks/load-gate (TRELLIS_HOME
# defaults to ~/.trellis). The project defaults to the directory name of the
# Git common directory, so all worktrees of one repository count as one; the
# label defaults to the project.
#
# Failure handling: an owner-set file that is malformed (load-max, settle,
# priority) stops the job with 78, because guessing a limit could overload the
# machine or hold it idle. An unreadable load average keeps the job waiting
# (until --timeout, if given), because the gate cannot judge the load without
# it. A corrupt or future DIR/last-admit, which is the gate's own bookkeeping,
# counts as an admission made now: it costs one settle gap, never an unspaced
# admission or a wait until the clock catches up.
#
# Exit: the command's status; 2 on a usage error; 75 when --timeout passes
# before admission; 78 when DIR/load-max, DIR/settle or DIR/priority is
# malformed.

set -euo pipefail

usage() {
  cat <<'EOF'
Usage: load-gate.sh [--project NAME] [--label NAME] [--max-load N] [--timeout SECONDS] -- <cmd...>
       load-gate.sh --hold PROJECT [--reason TEXT]
       load-gate.sh --release PROJECT
       load-gate.sh --priority LABEL | --no-priority
       load-gate.sh --status

Runs <cmd> once the 1-minute load is below the limit, the project is not on
hold, and no other priority job is waiting. Put it in front of trellis heavy:
  load-gate.sh -- trellis heavy --lane NAME -- <cmd...>
EOF
}

usage_error() {
  printf 'load-gate: %s\n' "$1" >&2
  printf '%s\n' 'load-gate: run: load-gate.sh --help' >&2
  exit 2
}

say() { printf 'load-gate: %s\n' "$*" >&2; }

NAME_RE='^[A-Za-z0-9._-]+$'
NUM_RE='^([0-9]+(\.[0-9]+)?|\.[0-9]+)$'
TEST_MODE=0
[ "${TRELLIS_LOAD_GATE_TEST:-0}" = 1 ] && TEST_MODE=1
DIR="${TRELLIS_LOAD_GATE_DIR:-${TRELLIS_HOME:-${HOME:?HOME is unset}/.trellis}/locks/load-gate}"
POLL=15
[ "$TEST_MODE" = 1 ] && POLL="${TRELLIS_LOAD_GATE_TEST_POLL:-$POLL}"

# Directory name of the Git common directory, else of $PWD; unsafe bytes become _.
default_project() {
  local common name
  if common="$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" && [ -n "$common" ]; then
    name="$(basename -- "$common")"
    if [ "$name" = .git ]; then name="$(basename -- "$(dirname -- "$common")")"; else name="${name%.git}"; fi
  else
    name="$(basename -- "$PWD")"
  fi
  printf '%s\n' "$name" | LC_ALL=C tr -c 'A-Za-z0-9._\n-' '_'
}

cpu_count() {
  getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 1
}

# 1-minute load average.
load_now() {
  local raw
  if [ "$TEST_MODE" = 1 ] && [ -n "${TRELLIS_LOAD_GATE_TEST_LOADAVG:-}" ]; then
    raw="$(cat -- "$TRELLIS_LOAD_GATE_TEST_LOADAVG")"
  elif [ -r /proc/loadavg ]; then
    raw="$(cut -d' ' -f1 /proc/loadavg)"
  else
    raw="$(sysctl -n vm.loadavg | tr -d '{}' | LC_ALL=C awk '{print $1}')"
  fi
  [[ "$raw" =~ $NUM_RE ]] || { say "cannot read the load average (got '$raw')"; return 1; }
  printf '%s\n' "$raw"
}

# read_number FILE DEFAULT: the number in FILE, DEFAULT when FILE is absent; status 78 when malformed.
# Callers check the status themselves: errexit does not reach into $(...).
read_number() {
  local value
  [ -f "$1" ] || { printf '%s\n' "$2"; return 0; }
  value="$(tr -d '[:space:]' < "$1")"
  [[ "$value" =~ $NUM_RE ]] || { say "$1 must hold a number, got '$value'"; return 78; }
  printf '%s\n' "$value"
}

less_than() { LC_ALL=C awk -v a="$1" -v b="$2" 'BEGIN { exit !(a + 0 < b + 0) }'; }

machine_max() { read_number "$DIR/load-max" "$(cpu_count)"; }

# The limit for this job: the machine's, or a lower requested one.
job_max() {
  local machine requested
  machine="$(machine_max)" || return 78
  requested="${max_load:-${TRELLIS_LOAD_MAX:-}}"
  if [ -n "$requested" ]; then
    if less_than "$requested" "$machine"; then printf '%s\n' "$requested"; return 0; fi
  fi
  printf '%s\n' "$machine"
}

# Status 0 when a live job of the priority label waits, 1 when none does, 78
# when DIR/priority is malformed. Waiter markers are DIR/waiting/<label>.<pid>
# holding the waiter's project. Labels may contain dots, so a marker counts only
# when what follows "<priority>." is all digits; a priority waiter whose project
# is on hold is skipped; a dead pid's marker is removed.
priority_waiting() {
  local priority marker pid owner
  [ -f "$DIR/priority" ] || return 1
  priority="$(tr -d '[:space:]' < "$DIR/priority")"
  [ -n "$priority" ] || return 1
  [[ "$priority" =~ $NAME_RE ]] || { say "$DIR/priority must hold one label, got '$priority'"; return 78; }
  [ "$priority" != "$label" ] || return 1
  for marker in "$DIR/waiting/$priority".*; do
    [ -e "$marker" ] || continue
    pid="${marker#"$DIR/waiting/$priority."}"
    [[ "$pid" =~ ^[0-9]+$ ]] || continue
    if kill -0 "$pid" 2>/dev/null; then
      owner="$(head -n 1 -- "$marker" 2>/dev/null)" || owner=
      [[ "$owner" =~ $NAME_RE ]] && [ -e "$DIR/hold/$owner" ] && continue
      return 0
    fi
    rm -f -- "$marker"
  done
  return 1
}

# Why this job must keep waiting, or nothing when it may go.
blocker() {
  local load limit waiting=0
  if [ -e "$DIR/hold/$project" ]; then
    printf 'project %s is on hold: %s\n' "$project" "$(head -n 1 "$DIR/hold/$project" 2>/dev/null)"
    return 0
  fi
  priority_waiting || waiting=$?
  case "$waiting" in
    0) printf 'priority job %s is waiting\n' "$(tr -d '[:space:]' < "$DIR/priority")"; return 0 ;;
    78) return 78 ;;
  esac
  limit="$(job_max)" || return 78
  load="$(load_now)" || { printf 'the load average is unreadable\n'; return 0; }
  less_than "$load" "$limit" || printf 'load %s is at or above %s\n' "$load" "$limit"
}

# One admission at a time: an flock(2) on DIR/admit.flock, taken through perl
# on this shell's fd 19 (macOS ships no flock(1)). The lock belongs to the open
# file, so it lasts until fd 19 is closed and the kernel drops it when this
# process dies: there is no owner pid to check and no stale lock to reclaim.
# Status 1 when another job still holds it after 5 s.
take_admit_lock() {
  exec 19>>"$DIR/admit.flock"
  # shellcheck disable=SC2016 # perl source
  perl -MFcntl=:flock -e 'open(my $fh, ">>&=", 19) or exit 2;
    for (1 .. 100) { exit 0 if flock($fh, LOCK_EX | LOCK_NB); select(undef, undef, undef, 0.05) }
    exit 1'
}

# Under the admit lock: re-check, enforce the settle gap, record the admission.
try_admit() {
  local reason last now settle
  if ! take_admit_lock; then
    exec 19>&-
    wait_reason='another job is being admitted'
    return 1
  fi
  reason="$(blocker)" || exit 78
  if [ -z "$reason" ]; then
    settle="$(read_number "$DIR/settle" 15)" || exit 78
    now="$(date +%s)"
    last=0
    if [ -e "$DIR/last-admit" ]; then
      last="$(cat "$DIR/last-admit" 2>/dev/null)" || last=
      if ! [[ "$last" =~ ^[0-9]+$ ]] || [ "$last" -gt "$now" ]; then
        say "$DIR/last-admit held '$last', not a past time; counting it as an admission now"
        printf '%s\n' "$now" > "$DIR/last-admit"
        last="$now"
      fi
    fi
    if less_than "$(( now - last ))" "$settle"; then
      reason="another job was admitted less than $settle s ago (settle)"
    else
      printf '%s\n' "$now" > "$DIR/last-admit"
    fi
  fi
  exec 19>&-
  [ -z "$reason" ] && return 0
  wait_reason="$reason"
  return 1
}

mode=run
project=
label=
max_load=
timeout=0
target=
reason=
need_value() { [ "$#" -ge 2 ] && [ -n "$2" ] || usage_error "$1 requires a value"; }
set_mode() { [ "$mode" = run ] || usage_error "choose one of --hold, --release, --priority, --no-priority or --status"; mode="$1"; }
while [ "$#" -gt 0 ]; do
  case "$1" in
    --project) need_value "$@"; project="$2"; shift 2 ;;
    --label) need_value "$@"; label="$2"; shift 2 ;;
    --max-load) need_value "$@"; max_load="$2"; shift 2 ;;
    --timeout) need_value "$@"; timeout="$2"; shift 2 ;;
    --hold) need_value "$@"; set_mode hold; target="$2"; shift 2 ;;
    --reason) need_value "$@"; reason="$2"; shift 2 ;;
    --release) need_value "$@"; set_mode release; target="$2"; shift 2 ;;
    --priority) need_value "$@"; set_mode priority; target="$2"; shift 2 ;;
    --no-priority) set_mode no-priority; shift ;;
    --status) set_mode status; shift ;;
    -h|--help) usage; exit 0 ;;
    --) shift; break ;;
    *) usage_error "unexpected argument: $1 (put the command after --)" ;;
  esac
done
[ -z "$target" ] || [[ "$target" =~ $NAME_RE ]] || usage_error "names use letters, digits, . _ -, got: $target"
[ -z "$reason" ] || [ "$mode" = hold ] || usage_error '--reason goes with --hold'
[[ "$timeout" =~ ^[0-9]+$ ]] || usage_error "--timeout must be whole seconds, got: $timeout"
requested="${max_load:-${TRELLIS_LOAD_MAX:-}}"
[ -z "$requested" ] || [[ "$requested" =~ $NUM_RE ]] || usage_error "--max-load / TRELLIS_LOAD_MAX must be a number, got: $requested"
if [ "$mode" = run ]; then
  [ "$#" -gt 0 ] || usage_error 'a command is required after --'
else
  [ "$#" -eq 0 ] || usage_error "--$mode takes no command"
fi
mkdir -p -- "$DIR/hold" "$DIR/waiting"

case "$mode" in
  hold)
    printf '%s (by %s at %s)\n' "${reason:-no reason given}" "${USER:-unknown}" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$DIR/hold/$target"
    say "project $target is on hold; release it with: load-gate.sh --release $target"
    exit 0 ;;
  release)
    rm -f -- "$DIR/hold/$target"
    say "project $target is released"
    exit 0 ;;
  priority) printf '%s\n' "$target" > "$DIR/priority"; say "priority: $target"; exit 0 ;;
  no-priority) rm -f -- "$DIR/priority"; say 'priority cleared'; exit 0 ;;
  status)
    printf 'dir %s\n' "$DIR"
    printf 'load %s, limit %s (file load-max: %s)\n' "$(load_now || echo unreadable)" "$(machine_max || echo malformed)" \
      "$([ -f "$DIR/load-max" ] && echo set || echo "unset, CPU count")"
    printf 'settle %s s\n' "$(read_number "$DIR/settle" 15 || echo malformed)"
    printf 'priority %s\n' "$(cat "$DIR/priority" 2>/dev/null || echo none)"
    for f in "$DIR"/hold/*; do [ -e "$f" ] && printf 'hold %s: %s\n' "${f##*/}" "$(head -n 1 "$f")"; done
    for f in "$DIR"/waiting/*; do [ -e "$f" ] && printf 'waiting %s\n' "${f##*/}"; done
    exit 0 ;;
esac

[ -n "$project" ] || project="$(default_project)"
[[ "$project" =~ $NAME_RE ]] || usage_error "--project must use letters, digits, . _ -, got: $project"
[ -n "$label" ] || label="$project"
[[ "$label" =~ $NAME_RE ]] || usage_error "--label must use letters, digits, . _ -, got: $label"
limit="$(job_max)" || exit 78
read_number "$DIR/settle" 15 > /dev/null || exit 78
[ -z "$requested" ] || ! less_than "$limit" "$requested" ||
  say "requested load limit $requested is above the machine limit $limit; using $limit"

marker="$DIR/waiting/$label.$$"
printf '%s\n' "$project" > "$marker"
trap 'rm -f -- "$marker"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
start="$(date +%s)"
wait_reason=
said=
until try_admit; do
  elapsed=$(( $(date +%s) - start ))
  if [ "$timeout" -gt 0 ] && [ "$elapsed" -ge "$timeout" ]; then
    say "gave up after $timeout s: $wait_reason"
    exit 75
  fi
  if [ "$wait_reason" != "$said" ]; then
    say "waiting: $wait_reason"
    said="$wait_reason"
  fi
  # Never sleep past the deadline: the last check happens at it, not a poll later.
  nap="$POLL"
  if [ "$timeout" -gt 0 ] && less_than "$(( timeout - elapsed ))" "$POLL"; then nap=$(( timeout - elapsed )); fi
  sleep "$nap"
done
rm -f -- "$marker"
trap - EXIT INT TERM
say "admitted $label (project $project, load $(load_now || echo unreadable))"
exec "$@"
