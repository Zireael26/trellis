#!/usr/bin/env bash
# Agent-facing runtime text must not cite the root rules by line number
# (CLAUDE.md:43). Runs in CI (run-tests.sh quick slice and conformance.yml), not
# in process-gate: it scans Trellis's own core-rules and native sources, which
# attached projects do not carry. The root is budget-edited and
# renumbers often, so a line citation silently points at an unrelated rule;
# cite the section name instead. Tests and historical docs are out of scope.
#
# Usage: check-prose-line-citations.sh [root]   (default: this checkout)
# Exit 0 clean, 1 citations found.
set -euo pipefail

root=${1:-$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)}
dirs=()
for d in core-rules native/trellis-hooks/src; do
  [ -d "$root/$d" ] && dirs+=("$root/$d")
done
[ "${#dirs[@]}" -gt 0 ] || exit 0

hits=$(grep -rnE --exclude-dir=tests '(CLAUDE|AGENTS)\.md:[0-9]+' "${dirs[@]}" || true)
[ -n "$hits" ] || exit 0
printf 'line-citation: root rules cited by line number; cite the section name instead:\n%s\n' "${hits//$root\//}" >&2
exit 1
