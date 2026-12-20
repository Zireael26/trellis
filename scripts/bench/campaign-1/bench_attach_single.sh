#!/usr/bin/env bash
# Campaign 1 [M] micro-benchmark: one attach + doctor + detach cycle.
#
# Same fenced machine as bench_fleet_adopt.sh (scratch HOME, TRELLIS_HOME and
# GIT_CONFIG_GLOBAL; sealed fixture release 1.9.0 cut from this checkout). Each
# repetition makes a fresh synthetic git project, then times, in order:
#   attach   attach-project.sh attach --release 1.9.0 (claude, codex, antigravity)
#   postjob  drain of the detached attachment-checks job attach spawned
#   doctor   doctor.sh --project <id>
#   detach   attach-project.sh detach
# and counts PATH-resolved jq/shasum/git/python3/perl invocations per phase
# (lower bounds; see bench_fleet_adopt.sh). Prints one compact JSON summary
# with per-phase medians. Fork wrappers are always installed here, so timings
# include one /bin/sh exec per counted call.
#
# Usage: bench_attach_single.sh [--repetitions N] [--postjob on|off]

set -euo pipefail

# shellcheck source=scripts/bench/campaign-1/bench_fleet_adopt.sh
. "$(dirname "${BASH_SOURCE[0]}")/bench_fleet_adopt.sh"

bench_single_usage() {
  sed -n '16p' "${BASH_SOURCE[0]}" | sed 's/^# //'
}

# median of the numbers on stdin
bench_median() {
  sort -n | awk '{ v[NR] = $1 } END {
    if (NR == 0) { print "null"; exit }
    if (NR % 2) printf "%.3f\n", v[(NR + 1) / 2]
    else printf "%.3f\n", (v[NR / 2] + v[NR / 2 + 1]) / 2
  }'
}

bench_single_main() {
  local reps=3 rep phase root project t0 t1 rc doctor_rc
  local samples="" phases=(attach postjob doctor detach)
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --repetitions) reps="${2:?}"; shift 2 ;;
      --postjob) BENCH_SCRIPT_POSTJOB="${2:?}"; shift 2 ;;
      -h|--help) bench_single_usage; return 0 ;;
      *) bench_single_usage >&2; return 2 ;;
    esac
  done
  case "$reps" in ''|*[!0-9]*|0) bench_die '--repetitions must be a positive integer' ;; esac
  case "${BENCH_SCRIPT_POSTJOB:-on}" in on|off) ;; *) bench_die '--postjob must be on or off' ;; esac

  BENCH_COUNT_FORKS=true
  bench_setup_machine
  samples="$BENCH_SCRATCH/samples.jsonl"
  : > "$samples"

  for ((rep = 1; rep <= reps; rep++)); do
    project="bench-single-$rep"
    root="$BENCH_SCRATCH/fleet/$project"
    bench_make_project "$root" "$project"

    bench_fork_reset
    t0="$(bench_now)"
    bench_attach "$root" "$BENCH_NEW_VERSION" >/dev/null 2>"$BENCH_SCRATCH/op.err" || {
      cat "$BENCH_SCRATCH/op.err" >&2
      bench_die "attach failed: $root"
    }
    t1="$(bench_now)"
    jq -cn --argjson rep "$rep" --arg phase attach --argjson s "$(bench_elapsed "$t0" "$t1")" \
      --argjson forks "$(bench_fork_snapshot)" '{rep: $rep, phase: $phase, seconds: $s, forks: $forks}' >> "$samples"

    bench_fork_reset
    t0="$(bench_now)"
    bench_drain_postjobs
    t1="$(bench_now)"
    jq -cn --argjson rep "$rep" --arg phase postjob --argjson s "$(bench_elapsed "$t0" "$t1")" \
      --argjson forks "$(bench_fork_snapshot)" '{rep: $rep, phase: $phase, seconds: $s, forks: $forks}' >> "$samples"
    rc="$(bench_verify_root "$root" "$BENCH_NEW_VERSION")" || bench_die "attach end state wrong for $root: $rc"

    bench_fork_reset
    doctor_rc=0
    t0="$(bench_now)"
    bench_payload_script doctor.sh --home "$TRELLIS_HOME" --project "$project" \
      > "$BENCH_SCRATCH/doctor.log" 2>&1 || doctor_rc=$?
    t1="$(bench_now)"
    jq -cn --argjson rep "$rep" --arg phase doctor --argjson s "$(bench_elapsed "$t0" "$t1")" \
      --argjson rc "$doctor_rc" --argjson forks "$(bench_fork_snapshot)" \
      '{rep: $rep, phase: $phase, seconds: $s, exit: $rc, forks: $forks}' >> "$samples"

    bench_fork_reset
    t0="$(bench_now)"
    bench_payload_script attach-project.sh detach --home "$TRELLIS_HOME" "$root" \
      >/dev/null 2>"$BENCH_SCRATCH/op.err" || {
      cat "$BENCH_SCRATCH/op.err" >&2
      bench_die "detach failed: $root"
    }
    t1="$(bench_now)"
    jq -cn --argjson rep "$rep" --arg phase detach --argjson s "$(bench_elapsed "$t0" "$t1")" \
      --argjson forks "$(bench_fork_snapshot)" '{rep: $rep, phase: $phase, seconds: $s, forks: $forks}' >> "$samples"
    [ ! -e "$root/.trellis/runtime" ] && ! bench_owner_for_root "$root" >/dev/null ||
      bench_die "detach left attachment state for $root"
  done

  local medians='{}' forks='{}' median phase_forks
  for phase in "${phases[@]}"; do
    median="$(jq -r --arg p "$phase" 'select(.phase == $p) | .seconds' "$samples" | bench_median)"
    medians="$(jq -c --arg p "$phase" --argjson m "$median" '. + {($p): $m}' <<<"$medians")"
    # Fork counts are deterministic per phase up to lock-retry noise; report
    # the per-tool median across repetitions.
    phase_forks="$(jq -sc --arg p "$phase" '
      [.[] | select(.phase == $p) | .forks] as $rows
      | ($rows[0] | keys_unsorted) as $tools
      | reduce $tools[] as $t ({}; . + {($t): ([$rows[][$t]] | sort | .[(length - 1) / 2 | floor])})
    ' "$samples")"
    forks="$(jq -c --arg p "$phase" --argjson f "$phase_forks" '. + {($p): $f}' <<<"$forks")"
  done

  jq -cn --argjson reps "$reps" --arg postjob "${BENCH_SCRIPT_POSTJOB:-on}" \
    --arg release "$BENCH_NEW_VERSION" --argjson medians "$medians" --argjson forks "$forks" \
    --argjson doctor_exits "$(jq -sc '[.[] | select(.phase == "doctor") | .exit]' "$samples")" \
    --argjson samples "$(jq -sc '[.[] | {rep, phase, seconds}]' "$samples")" \
    --argjson load "$(bench_loadavg)" \
    --arg bash "${BASH_VERSION}" --arg os "$(uname -sr)" '{
      bench: "attach_single", release: $release, postjob: $postjob, repetitions: $reps,
      median_seconds: $medians,
      cycle_median_seconds: ([$medians[]] | add * 1000 | round / 1000),
      forks_median: $forks, doctor_exits: $doctor_exits,
      samples: $samples,
      host: {os: $os, bash: $bash, loadavg_1m_end: $load}
    }'
}

bench_single_main "$@"
