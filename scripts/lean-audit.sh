#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# A broken or slow version-manager shim first on PATH must not decide the run.
# shellcheck source=scripts/lib/trellis-python.sh
. "$SCRIPT_DIR/lib/trellis-python.sh"
trellis_python || {
  printf 'lean-audit: could not resolve a working python3\n' >&2
  exit 127
}
exec "$TRELLIS_PYTHON" -I "$SCRIPT_DIR/lean-audit.py" "$@"
