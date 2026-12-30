#!/usr/bin/env bats
# The shared stage queue: run-tests.sh --queue workers and the runner's order.
# Tiny suites only; never the battery.

REPO_ROOT="$(CDPATH='' cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"

setup() {
  FIX="$BATS_TEST_TMPDIR/fix"
  mkdir -p "$FIX/scripts/lib" "$FIX/scripts/tests/helpers" "$FIX/native/trellis-hooks/tests" \
    "$FIX/core-rules/hooks/tests" "$FIX/core-rules/codex/hooks/tests" "$FIX/core-rules/skills/x/tests"
  local file
  for file in receipt_provenance.py test-suites.sh bats-jobs.sh trellis-python.sh gate_receipts.py gate_verdict.py; do
    cp "$REPO_ROOT/scripts/lib/$file" "$FIX/scripts/lib/$file"
  done
  cp -R "$REPO_ROOT/scripts/tests/helpers/git-fence" "$FIX/scripts/tests/helpers/git-fence"
  cp "$REPO_ROOT/scripts/run-tests-local.py" "$FIX/scripts/"
  # The two stages that need the real tree are stubbed; every other line is the shipped runner.
  sed -e 's/entrypoint" aeo_static_and_python/entrypoint" true/' \
    -e 's/usage-store)" python_core_units/usage-store)" true/' \
    "$REPO_ROOT/scripts/run-tests.sh" > "$FIX/scripts/run-tests.sh"
  for file in lint-shell-tree check-prose-line-citations conformance-check lint-recipe-routing; do
    printf 'exit 0\n' > "$FIX/scripts/$file.sh"
  done
  printf 'native_cargo_run() { printf "%%s\\n" "$SHARD_INDEX" >> "$ROOT/cargo-workers"; sleep 0.2; }\n' \
    > "$FIX/scripts/tests/helpers/native-cargo.bash"
  for file in a b c d e; do : > "$FIX/native/trellis-hooks/tests/$file.rs"; done
  printf 'stage\tseconds\nbats scripts/tests/s3.bats\t99\n' > "$FIX/scripts/tests/stage-weights.tsv"
  for file in posix-bootstrap-prologue s1 s2 s3 s4 s5 s6; do
    printf '@test "t" { sleep 0.1; }\n' > "$FIX/scripts/tests/$file.bats"
  done
  cat > "$FIX/drive.py" <<'PY'
import importlib.util, sys
from pathlib import Path
root = Path(sys.argv[1])
spec = importlib.util.spec_from_file_location("gate", root / "scripts/run-tests-local.py")
gate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)
rows = [line.split("\t") for line in (root / "plan").read_text().splitlines() if line[0].isdigit()]
stages = [(row[1], float(row[2])) for row in rows]
if sys.argv[2] == "publish":
    gate._publish_queue(root, stages)
else:
    records = [{"receipt": path} for path in sorted(root.glob("w*.tsv"))]
    gate._write_aggregate(root / "aggregate.tsv", records, [name for name, _ in stages])
PY
}

runner() { bash "$FIX/scripts/run-tests.sh" --scope=local --native-stages=always "$@"; }

run_workers() {
  local i total="$1" pids=()
  runner --plan > "$FIX/plan"
  python3 -I -B "$FIX/drive.py" "$FIX" publish
  for ((i = 1; i <= total; i++)); do
    TRELLIS_TEST_TSV="$FIX/w$i.tsv" runner "--shard=$i/$total" "--queue=$FIX/queue" > "$FIX/w$i.out" 2>&1 3>&- &
    pids+=("$!")
  done
  for i in "${pids[@]}"; do wait "$i" || true; done
}

@test "four workers run every planned stage exactly once, cargo stages on workers one and two only" {
  run_workers 4
  run python3 -I -B "$FIX/drive.py" "$FIX" aggregate
  [ "$status" -eq 0 ] || { cat "$FIX"/w*.out; echo "$output"; false; }
  [ "$(cut -f2 "$FIX/aggregate.tsv" | tail -n +2)" = "$(runner --list)" ]
  [ "$(wc -l < "$FIX/cargo-workers" | tr -d ' ')" -eq 6 ]
  [ -z "$(grep -vx '[12]' "$FIX/cargo-workers")" ]
  # The order leads with cargo, then the heaviest known stage.
  [ "$(cut -f2 "$FIX/queue/order" | grep -vm1 '^cargo ')" = 'bats scripts/tests/s3.bats' ]
}

@test "a worker killed inside a stage leaves a missing row that the aggregate refuses" {
  # Inversion: another worker silently reruns the claimed stage, or its absence passes.
  cat > "$FIX/scripts/tests/s1.bats" <<'EOF'
@test "t" {
  p=$PPID
  while [ "$p" -gt 1 ]; do
    case "$(ps -o command= -p "$p")" in *"run-tests.sh --scope"*) kill -KILL "$p"; sleep 1; break ;; esac
    p="$(ps -o ppid= -p "$p" | tr -d ' ')"
  done
}
EOF
  run_workers 3
  [ -d "$FIX/queue/claim-$(awk -F '\t' '$2 == "bats scripts/tests/s1.bats" {print $1}' "$FIX/queue/order")" ]
  run python3 -I -B "$FIX/drive.py" "$FIX" aggregate
  [ "$status" -ne 0 ]
  [[ "$output" == *"incomplete receipt"* ]] || { echo "$output"; false; }
}

@test "a worker refuses an order that is short, repeated or renamed, and inventory modes refuse a queue" {
  runner --plan > "$FIX/plan"
  python3 -I -B "$FIX/drive.py" "$FIX" publish
  local edit
  for edit in '1d' '1p' '1s/$/x/'; do
    mkdir "$FIX/bad"
    sed "$edit" "$FIX/queue/order" > "$FIX/bad/order"
    [ "$edit" != 1p ] || sed -n 'p;1p' "$FIX/queue/order" > "$FIX/bad/order"
    run runner --shard=1/2 "--queue=$FIX/bad"
    [ "$status" -eq 1 ] || { echo "$edit: $output"; false; }
    [[ "$output" == *"queue order"* ]] || { echo "$edit: $output"; false; }
    [ -z "$(find "$FIX/bad" -name 'claim-*')" ]
    rm -r "$FIX/bad"
  done
  for edit in --list --plan; do
    run runner "$edit" "--queue=$FIX/queue"
    [ "$status" -eq 64 ] || { echo "$edit: $output"; false; }
  done
}

@test "historical fixture time counts in fixed and queued stages, including failures" {
  local helpers="$FIX/scripts/tests/helpers" stage=release-store-part1 file mode rc
  local -a args
  : > "$helpers/payload-fixture.bash"
  : > "$helpers/group-plan.bash"
  # Advance the runner's own clock instead of sleeping on the shared host.
  cat > "$helpers/historical-releases.bash" <<'SH'
historical_releases_prepare() {
  SECONDS=$((SECONDS + 30))
  export TRELLIS_TEST_HISTORICAL_RELEASES=prepared
  return "$FIXTURE_EXIT"
}
SH
  printf '%s\n' '@test "prepared" { [ "$TRELLIS_TEST_HISTORICAL_RELEASES" = prepared ]; }' > "$FIX/scripts/tests/$stage.bats"
  for mode in fixed queue; do
    for rc in 0 1; do
      export FIXTURE_EXIT="$rc"
      file="$FIX/$mode-$rc.tsv"
      args=("--test-file=scripts/tests/$stage.bats")
      if [ "$mode" = queue ]; then
        runner "${args[@]}" --plan > "$FIX/plan"
        python3 -I -B "$FIX/drive.py" "$FIX" publish
        args+=("--queue=$FIX/queue")
      fi
      run env TRELLIS_TEST_TSV="$file" bash "$FIX/scripts/run-tests.sh" "${args[@]}"
      if [ "$mode" = queue ]; then mv "$FIX/queue" "$FIX/used-$rc"; fi
      [ "$status" -eq "$rc" ] || { echo "$output"; false; }
      cat "$file"
      awk -F '\t' -v stage="bats scripts/tests/$stage.bats" -v rc="$rc" \
        '$2==stage {n++; if ($3 < 30 || $4 != rc) bad=1} END {exit !(n==1 && !bad)}' "$file"
    done
  done
}
