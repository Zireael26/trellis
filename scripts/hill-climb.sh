#!/bin/bash
set -euo pipefail

root="$(cd -- "$(dirname -- "$0")" && pwd -P)"
if [ "${1-}" = measure ] && [ -n "${TRELLIS_VERIFIED_PAYLOAD-}" ] && [ -z "${TRELLIS_HILL_CLIMB_CALLER_ENV-}" ]; then
  echo 'trellis hill-climb measure requires an updated launcher. Run trellis configure.' >&2
  exit 5
fi
for python in python3 /usr/bin/python3; do
  if "$python" -B -E -S -c 'import sys; sys.exit(sys.version_info < (3, 9))' 2>/dev/null; then
    exec "$python" -B -S -E "$root/lib/hill_climb/cli.py" "$@"
  fi
done
echo 'trellis hill-climb requires Python 3.9 or newer' >&2
exit 5
