#!/usr/bin/env bash
# HC-3 harness: run the seven heavy pre-push Bats suites through run-tests.sh,
# exactly as the pre-push battery registers them, and report their stage
# seconds from the run's timing receipt. Stdout is reserved for one JSON line.
set -euo pipefail

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
root="$(cd -- "$here/../../.." && pwd -P)"
suites=(release-store-part1 release-store-part2 release-store-part3 release-store-part4
  release-store-part5 detach-native attach-fastpath)

scratch="$(mktemp -d "${TMPDIR:-/tmp}/hc3.XXXXXXXX")"
trap 'rm -rf -- "$scratch"' EXIT
tsv="$scratch/stages.tsv"
args=()
for suite in "${suites[@]}"; do
  args+=("--test-file=scripts/tests/$suite.bats")
done

code=0
TRELLIS_TEST_TSV="$tsv" bash "$here/bench_suite.sh" --verify-inventory \
  --cmd -- bash "$root/scripts/run-tests.sh" "${args[@]}" > "$scratch/bench.json" || code=$?

python3 -B - "$tsv" "$scratch/bench.json" "$code" "${suites[@]}" <<'PY'
import csv
import json
import sys

tsv, bench, code, *suites = sys.argv[1:]
stages = {}
try:
    with open(tsv, newline="") as handle:
        for row in csv.DictReader(handle, delimiter="\t"):
            stages[row["stage"]] = (int(row["elapsed_seconds"]), int(row["exit"]))
except FileNotFoundError:
    pass
try:
    with open(bench) as handle:
        harness = json.loads(handle.read().strip().splitlines()[-1])
except (OSError, ValueError, IndexError):
    harness = None
per_suite, failed = {}, []
for suite in suites:
    seconds, exit_code = stages.get(f"bats scripts/tests/{suite}.bats", (None, None))
    per_suite[suite] = seconds
    if exit_code != 0:
        failed.append(suite)
complete = all(v is not None for v in per_suite.values())
print(json.dumps({
    "workload": "prepush.heavy_suites",
    "exit_code": int(code),
    "stage_seconds": sum(per_suite.values()) if complete else None,
    "suite_stage_seconds": per_suite,
    "failed_suites": failed,
    "bench_suite": harness,
}, separators=(",", ":")))
PY
exit "$code"
