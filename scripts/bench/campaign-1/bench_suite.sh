#!/usr/bin/env bash
# Reserve stdout for the measurement. Inventory checks are outside the timed run.
set -euo pipefail

usage() {
  echo 'Usage: bench_suite.sh [--verify-inventory] [--keep-scratch] (--workload mirror-preseal | --suite <bats-path> | --cmd -- <cmd...>)' >&2
  exit 64
}

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
verify=0
keep=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --verify-inventory) verify=1 ;;
    --keep-scratch) keep=1 ;;
    *) break ;;
  esac
  shift
done
case "${1:-}" in
  --workload)
    [ "$#" -eq 2 ] && [ "$2" = mirror-preseal ] || usage
    workload="$2"
    set -- bash "$here/../../check-mirror-preseal.sh"
    ;;
  --suite)
    [ "$#" -eq 2 ] && [[ "$2" == *.bats ]] || usage
    workload="$2"
    case "$2" in
      -*) set -- bats "./$2" ;;
      *) set -- bats "$2" ;;
    esac
    ;;
  --cmd)
    [ "$#" -ge 3 ] && [ "$2" = -- ] || usage
    workload=cmd
    shift 2
    ;;
  *) usage ;;
esac

scratch="$(mktemp -d "${TMPDIR:-/tmp}/hc0.XXXXXXXX")"
cleanup() {
  if [ "$keep" -eq 1 ]; then
    printf 'bench_suite: kept scratch %s\n' "$scratch" >&2
  else
    rm -rf -- "$scratch"
  fi
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
export TMPDIR="$scratch" PYTHONDONTWRITEBYTECODE=1

inventory=null
if [ "$verify" -eq 1 ]; then
  if python3 -B "$here/battery_inventory.py" verify >&2; then
    inventory=true
  else
    inventory=false
  fi
fi

# Keep the caller's stdin on fd 3 for commands that read from a pipe.
python3 -B - "$workload" "$inventory" "$@" 3<&0 <<'PY'
from concurrent.futures import ThreadPoolExecutor
import json
import os
import stat
import subprocess
import sys
import threading
import time

workload, inventory, *command = sys.argv[1:]
scratch = os.environ["TMPDIR"]
done = threading.Event()


def free_bytes():
    volume = os.statvfs(scratch)
    return volume.f_bavail * volume.f_frsize


def allocated_bytes(directory):
    # Like du, measure allocated blocks without following symlinks. Files can
    # disappear or become chmod 000 mid-sample as a suite exercises permissions.
    total = 0
    try:
        entries = os.scandir(directory)
    except (FileNotFoundError, PermissionError, OSError):
        return 0
    with entries:
        for entry in entries:
            try:
                info = entry.stat(follow_symlinks=False)
                total += info.st_blocks * 512
                if stat.S_ISDIR(info.st_mode):
                    total += allocated_bytes(entry.path)
            except (FileNotFoundError, PermissionError, OSError):
                continue
    return total


def monitor(initial):
    peak_scratch = peak_volume = 0
    while True:
        tick = time.monotonic()
        final = done.is_set()
        peak_volume = max(peak_volume, initial - free_bytes())
        peak_scratch = max(peak_scratch, allocated_bytes(scratch))
        if final:
            return peak_scratch, peak_volume
        done.wait(max(0, tick + 0.25 - time.monotonic()))


inventory_ok = json.loads(inventory)
code = 1
elapsed = peak_scratch = peak_volume = 0
if inventory_ok is not False:
    with ThreadPoolExecutor(max_workers=1) as pool:
        samples = pool.submit(monitor, free_bytes())
        start = time.monotonic()
        try:
            code = subprocess.run(command, stdin=3, stdout=sys.stderr).returncode
            if code < 0:
                code = 128 - code
        except OSError as exc:
            print(exc, file=sys.stderr)
            code = 127 if isinstance(exc, FileNotFoundError) else 126
        finally:
            elapsed = time.monotonic() - start
            done.set()
        peak_scratch, peak_volume = samples.result()

print(json.dumps({
    "workload": workload,
    "exit_code": code,
    "elapsed_seconds": round(elapsed, 3),
    "peak_scratch_mib": round(peak_scratch / 2**20, 3),
    "peak_vol_delta_mib": round(peak_volume / 2**20, 3),
    "inventory_ok": inventory_ok,
}, separators=(",", ":")))
sys.exit(code)
PY
