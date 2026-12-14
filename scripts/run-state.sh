#!/usr/bin/env bash
# run-state.sh — the run-state writer for resource signals (spec 087 T38).
#
#   scripts/run-state.sh begin <project-root> [spent_usd] [ceiling_usd]
#   scripts/run-state.sh end   <project-root>
#
# begin records the run under <TRELLIS_HOME>/state/run/<project-key>.json
# (via core-rules/hooks/lib/resource-signals.sh) so session-start inside the
# launcher's scrubbed env -i re-exec can still read elapsed/budget/long-run.
# The loop / orchestrate / scheduled-task starter calls begin BEFORE
# launching the session that belongs to the run: session-start fires before
# the agent reads its prompt, so the run's first session gets the start
# line only when begin preceded its launch. Callers refresh spend mid-run
# with the library's trellis_resource_signals_update_run, and call end when
# the run finishes or halts; a state left behind by a dead run expires
# automatically at session start once its last activity is over 12h old.

set -u

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" 2>/dev/null && pwd -P)" || {
  printf 'run-state: cannot resolve script directory\n' >&2
  exit 1
}
lib="$script_dir/../core-rules/hooks/lib/resource-signals.sh"
[ -f "$lib" ] || {
  printf 'run-state: missing library: %s\n' "$lib" >&2
  exit 1
}
# shellcheck source=../core-rules/hooks/lib/resource-signals.sh disable=SC1090,SC1091
. "$lib"

cmd="${1:-}"
project="${2:-}"
case "$cmd" in
  begin|end) ;;
  *)
    printf 'usage: run-state.sh begin|end <project-root> [spent_usd] [ceiling_usd]\n' >&2
    exit 64
    ;;
esac
[ -n "$project" ] && [ -d "$project" ] || {
  printf 'run-state: project root is not a directory: %s\n' "${project:-<missing>}" >&2
  exit 64
}

case "$cmd" in
  begin)
    trellis_resource_signals_begin_run "$project" "${3:-}" "${4:-}" || {
      printf 'run-state: begin failed for %s\n' "$project" >&2
      exit 1
    }
    trellis_resource_signals_state_path "$project"
    ;;
  end)
    trellis_resource_signals_end_run "$project" || {
      printf 'run-state: end failed for %s\n' "$project" >&2
      exit 1
    }
    ;;
esac
