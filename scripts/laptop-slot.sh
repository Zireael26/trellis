#!/usr/bin/env bash
# laptop-slot — take one of N machine slots, at most one per project, then run a command.
#
#   laptop-slot.sh [--dir DIR] [--slots N] [--prefix P] [--project NAME]
#                  [--poll SECONDS] [--timeout SECONDS] -- <cmd...>
#   laptop-slot.sh --status [--dir DIR] [--slots N] [--prefix P]
#
# Generalises the inline wrapper used to share the laptop between lanes:
#
#   ( until flock -n 8 || flock -n 9; do sleep 10; done; <cmd> ) 8>DIR/.laptop.slot1 9>DIR/.laptop.slot2
#
# That wrapper caps the machine at two jobs but lets one project take both. This
# helper first takes DIR/project-<NAME>.lock, so a second job of the same project
# waits for the first instead of taking the second slot, and then takes the
# first free DIR/<P><i> for i in 1..N. The locks are flock(2) locks taken through
# perl (macOS ships no flock(1)), so on Linux they exclude the inline wrapper
# above too: --prefix .laptop.slot shares its slot files.
#
# The project defaults to the directory name of the Git common directory, so
# every worktree of one repository counts as one project; outside Git it is the
# name of the working directory. A nested call from a command that already holds
# this project's slot in the same DIR runs directly instead of waiting on itself;
# DIR is compared after resolving symlinks, so /tmp/x/ and /private/tmp/x match.
# The locks are inherited by the command and released when its last process
# exits, so a background child that outlives the command keeps the slot.
#
# Exit: the command's status; 2 on a usage error; 75 when --timeout passes
# before a slot is free; 127 when the command cannot be run.

set -euo pipefail

usage() {
  cat <<'EOF'
Usage: laptop-slot.sh [--dir DIR] [--slots N] [--prefix P] [--project NAME]
                      [--poll SECONDS] [--timeout SECONDS] -- <cmd...>
       laptop-slot.sh --status [--dir DIR] [--slots N] [--prefix P]

Runs <cmd> once this project holds no other slot and one of N slot files is
free. Defaults: DIR $TRELLIS_SLOT_LOCK_DIR, else ~/scratch/trellis/locks; N 2,
P slot, poll 10 s, no timeout.
EOF
}

usage_error() {
  printf 'laptop-slot: %s\n' "$1" >&2
  printf '%s\n' 'laptop-slot: run: laptop-slot.sh --help' >&2
  exit 2
}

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

# keep_scratch_entry DIR: when DIR is inside ~/scratch, give its top-level
# ~/scratch entry a .keep, so ~/scratch/reap.sh never trashes lock files a
# holder may still have open (flock never touches their mtime).
keep_scratch_entry() {
  local rel entry
  case "$1" in "$HOME/scratch/"?*) ;; *) return 0 ;; esac
  rel="${1#"$HOME/scratch/"}"
  entry="$HOME/scratch/${rel%%/*}"
  [ -e "$entry/.keep" ] || [ -L "$entry/.keep" ] ||
    printf '%s\n' 'laptop-slot.sh lock files; holders keep their flock on these inodes, never reap' > "$entry/.keep"
}

mode=run
dir="${TRELLIS_SLOT_LOCK_DIR:-${HOME:?HOME is unset}/scratch/trellis/locks}"
slots=2
prefix=slot
project=
poll=10
timeout=0
need_value() { [ "$#" -ge 2 ] && [ -n "$2" ] || usage_error "$1 requires a value"; }
while [ "$#" -gt 0 ]; do
  case "$1" in
    --status) mode=status; shift ;;
    --dir) need_value "$@"; dir="$2"; shift 2 ;;
    --slots) need_value "$@"; slots="$2"; shift 2 ;;
    --prefix) need_value "$@"; prefix="$2"; shift 2 ;;
    --project) need_value "$@"; project="$2"; shift 2 ;;
    --poll) need_value "$@"; poll="$2"; shift 2 ;;
    --timeout) need_value "$@"; timeout="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    --) shift; break ;;
    *) usage_error "unexpected argument: $1 (put the command after --)" ;;
  esac
done
[[ "$slots" =~ ^[1-9][0-9]?$ ]] || usage_error "--slots must be 1-99, got: $slots"
[[ "$prefix" =~ ^[A-Za-z0-9._-]+$ ]] || usage_error "--prefix must use letters, digits, . _ -, got: $prefix"
[[ "$poll" =~ ^([0-9]+(\.[0-9]+)?|\.[0-9]+)$ ]] && [[ "$poll" =~ [1-9] ]] || usage_error "--poll must be a positive number, got: $poll"
[[ "$timeout" =~ ^[0-9]+$ ]] || usage_error "--timeout must be whole seconds, got: $timeout"
case "$dir" in /*) ;; *) dir="$PWD/$dir" ;; esac
if [ "$mode" = run ]; then
  [ "$#" -gt 0 ] || usage_error 'a command is required after --'
  [ -n "$project" ] || project="$(default_project)"
  [[ "$project" =~ ^[A-Za-z0-9._-]+$ ]] || usage_error "--project must use letters, digits, . _ -, got: $project"
else
  [ "$#" -eq 0 ] || usage_error '--status takes no command'
fi
mkdir -p -- "$dir"
keep_scratch_entry "$dir"
dir="$(CDPATH='' cd -P -- "$dir" && pwd -P)"

if [ "$mode" = run ] && [ "${TRELLIS_LAPTOP_SLOT_PROJECT-}" = "$project" ] &&
   [ "${TRELLIS_LAPTOP_SLOT_DIR-}" = "$dir" ] && [[ "${TRELLIS_LAPTOP_SLOT_FD-}" =~ ^[0-9]+$ ]] &&
   [ -e "/dev/fd/$TRELLIS_LAPTOP_SLOT_FD" ]; then
  printf 'laptop-slot: project %s already holds %s; running directly\n' "$project" "${TRELLIS_LAPTOP_SLOT_FILE-}" >&2
  exec "$@"
fi

# shellcheck disable=SC2016 # perl source, expanded by perl
exec perl -e '
use strict;
use warnings;
use Fcntl qw(:flock F_GETFD F_SETFD FD_CLOEXEC);
my ($mode, $dir, $slots, $prefix, $project, $poll, $timeout, @cmd) = @ARGV;
my @slot_paths = map { "$dir/$prefix$_" } 1 .. $slots;

sub open_lock {
  my ($path) = @_;
  open(my $fh, ">>", $path) or do { print STDERR "laptop-slot: cannot open $path: $!\n"; exit 1 };
  return $fh;
}

if ($mode eq "status") {
  opendir(my $dh, $dir) or die "laptop-slot: cannot read $dir: $!\n";
  my @projects = sort grep { /^project-.+\.lock$/ } readdir($dh);
  for my $path (@slot_paths, map { "$dir/$_" } @projects) {
    my $fh = open_lock($path);
    my $free = flock($fh, LOCK_EX | LOCK_NB);
    flock($fh, LOCK_UN) if $free;
    printf "%s %s\n", ($free ? "free" : "held"), $path;
  }
  exit 0;
}

my $start = time;
my %said;
# wait_for(WHAT, PATH...): the first PATH whose lock this process gets, as [fh, path].
sub wait_for {
  my ($what, @paths) = @_;
  my @locks = map { [open_lock($_), $_] } @paths;
  while (1) {
    for my $lock (@locks) {
      return $lock if flock($lock->[0], LOCK_EX | LOCK_NB);
    }
    if ($timeout > 0 && time - $start >= $timeout) {
      print STDERR "laptop-slot: gave up after $timeout s waiting for $what\n";
      exit 75;
    }
    print STDERR "laptop-slot: waiting for $what\n" unless $said{$what}++;
    select(undef, undef, undef, $poll);
  }
}

my $own = wait_for("project $project to finish its other job", "$dir/project-$project.lock");
my $slot = wait_for("one of $slots slots in $dir", @slot_paths);
for my $lock ($own, $slot) {
  my $flags = fcntl($lock->[0], F_GETFD, 0) or die "laptop-slot: fcntl: $!\n";
  fcntl($lock->[0], F_SETFD, $flags & ~FD_CLOEXEC) or die "laptop-slot: fcntl: $!\n";
}
$ENV{TRELLIS_LAPTOP_SLOT_PROJECT} = $project;
$ENV{TRELLIS_LAPTOP_SLOT_DIR} = $dir;
$ENV{TRELLIS_LAPTOP_SLOT_FILE} = $slot->[1];
$ENV{TRELLIS_LAPTOP_SLOT_FD} = fileno($slot->[0]);
print STDERR "laptop-slot: project $project holds $slot->[1]\n";
exec { $cmd[0] } @cmd or do { print STDERR "laptop-slot: cannot run $cmd[0]: $!\n"; exit 127 };
' "$mode" "$dir" "$slots" "$prefix" "$project" "$poll" "$timeout" "$@"
