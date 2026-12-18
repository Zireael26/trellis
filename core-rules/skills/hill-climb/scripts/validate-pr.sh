#!/usr/bin/env bash
# validate-pr.sh — opt-in process-gate stack validator for hill-climb records.
#
# Add it to PROCESS_GATE_STACK_VALIDATORS to block a PR whose range touches
# docs/hill-climb/ with a campaign history that fails
# `trellis hill-climb validate` (append-only events, frozen protocols, pairing,
# baseline order, repeat justifications, single-touch holdout, ceilings).
#
# A range that does not touch docs/hill-climb/ exits 0 at once. Otherwise the
# runner is resolved in order:
#   1. TRELLIS_HILL_CLIMB_BIN (explicit override; must be executable)
#   2. $TRELLIS_ROOT/scripts/hill-climb.sh (when executable)
#   3. `trellis hill-climb` on PATH
# No runner, a bad range, or any non-zero runner exit fails closed (exit 1).
# Exit 2 is never returned: process-gate reads it as a warning.
#
# Inputs: --range=<range> (passed by process-gate) wins over PROCESS_GATE_RANGE,
# then PG_GATE_RANGE, then origin/main..HEAD. A three-dot A...B range is
# normalized to $(git merge-base A B)..B, so the runner's two-dot diff checks
# exactly the branch's changes; a failed merge-base fails closed. The project
# is PROCESS_GATE_PROJECT_DIR, falling back to the current directory. The
# project directory and any runner path are made absolute BEFORE any cd, and
# every git call (including the runner's) runs with GIT_NO_LAZY_FETCH=1.
set -euo pipefail
unset CDPATH

fail() {
  printf 'fail: hill-climb: %s\n' "$1" >&2
  exit 1
}

range="${PROCESS_GATE_RANGE:-${PG_GATE_RANGE:-origin/main..HEAD}}"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --range=*) range="${1#--range=}" ;;
    --range)
      [ "$#" -ge 2 ] || fail "--range needs a value"
      range="$2"
      shift
      ;;
    *) fail "unknown argument: $1" ;;
  esac
  shift
done
[ -n "$range" ] || fail "empty range"

# Canonical absolute path, resolved before any cd (a relative path would be
# re-applied inside the project directory otherwise).
absolute_dir() {
  (cd -- "$1" 2>/dev/null && pwd -P)
}
absolute_file() {
  local parent=. dir
  case "$1" in */*) parent="${1%/*}" ;; esac
  [ -n "$parent" ] || parent=/
  dir="$(absolute_dir "$parent")" || return 1
  printf '%s/%s\n' "${dir%/}" "${1##*/}"
}

project_input="${PROCESS_GATE_PROJECT_DIR:-$PWD}"
[ -d "$project_input" ] || fail "project directory does not exist: $project_input"
project_dir="$(absolute_dir "$project_input")" || fail "cannot resolve project directory: $project_input"

case "$range" in
  *...*)
    left="${range%%...*}"
    right="${range#*...}"
    [ -n "$left" ] && [ -n "$right" ] && [[ "$right" != *...* ]] || fail "malformed three-dot range: $range"
    base="$(env GIT_NO_LAZY_FETCH=1 git -C "$project_dir" merge-base -- "$left" "$right")" ||
      fail "cannot resolve merge-base for $range"
    [ -n "$base" ] || fail "empty merge-base for $range"
    range="$base..$right"
    ;;
esac

if ! changed="$(env GIT_NO_LAZY_FETCH=1 git -C "$project_dir" diff --name-only "$range" -- docs/hill-climb/)"; then
  fail "cannot diff range $range"
fi
if [ -z "$changed" ]; then
  printf 'hill-climb: skip — range %s does not touch docs/hill-climb/\n' "$range"
  exit 0
fi

store="$project_dir/docs/hill-climb"
runner=()
if [ -n "${TRELLIS_HILL_CLIMB_BIN:-}" ]; then
  [ -f "$TRELLIS_HILL_CLIMB_BIN" ] && [ -x "$TRELLIS_HILL_CLIMB_BIN" ] ||
    fail "TRELLIS_HILL_CLIMB_BIN is not an executable file: $TRELLIS_HILL_CLIMB_BIN"
  runner_bin="$(absolute_file "$TRELLIS_HILL_CLIMB_BIN")" ||
    fail "cannot resolve TRELLIS_HILL_CLIMB_BIN: $TRELLIS_HILL_CLIMB_BIN"
  runner=("$runner_bin")
elif [ -n "${TRELLIS_ROOT:-}" ] && [ -f "$TRELLIS_ROOT/scripts/hill-climb.sh" ] &&
     [ -x "$TRELLIS_ROOT/scripts/hill-climb.sh" ]; then
  root_dir="$(absolute_dir "$TRELLIS_ROOT")" || fail "cannot resolve TRELLIS_ROOT: $TRELLIS_ROOT"
  runner=("$root_dir/scripts/hill-climb.sh")
elif command -v trellis >/dev/null 2>&1; then
  runner=(trellis hill-climb)
else
  fail "docs/hill-climb/ changed in $range but no hill-climb runner was found (set TRELLIS_HILL_CLIMB_BIN or TRELLIS_ROOT, or install trellis)"
fi

rc=0
(cd "$project_dir" && env GIT_NO_LAZY_FETCH=1 "${runner[@]}" validate --store "$store" --range "$range") || rc=$?
if [ "$rc" -ne 0 ]; then
  fail "validate failed for $range (runner exit $rc)"
fi
printf 'hill-climb: docs/hill-climb/ validated for %s\n' "$range"
