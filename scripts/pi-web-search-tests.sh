#!/usr/bin/env bash
# pi-web-search-tests.sh — reproducible offline runner for the Pi web-search
# extension's deterministic tests (core-rules/pi/extensions/tests/trellis-web-search.test.ts).
#
# Copy the extension and tests into a private fence, verify the hashes and run
# without the caller's provider environment. The default suite denies network
# access in Node and lets the tests inject their own transport.
#
# Usage: scripts/pi-web-search-tests.sh [--source DIR] [--receipt FILE]
#   --source DIR    alternate test directory containing tests/*.test.ts
#   --receipt FILE  write a JSON receipt (command, exit, counts, hashes, node)
# Exit: 0 all tests passed; 1 tests failed or summary unparseable;
#       2 bad arguments; 5 node or the source directory is unavailable.
set -euo pipefail

ROOT="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
DEFAULT_SOURCE="$ROOT/core-rules/pi/extensions"
SOURCE="$DEFAULT_SOURCE"
RECEIPT=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --source) [ "$#" -ge 2 ] || { echo 'pi-web-search-tests: --source requires DIR' >&2; exit 2; }; SOURCE="$2"; shift 2 ;;
    --source=*) SOURCE="${1#--source=}"; shift ;;
    --receipt) [ "$#" -ge 2 ] || { echo 'pi-web-search-tests: --receipt requires FILE' >&2; exit 2; }; RECEIPT="$2"; shift 2 ;;
    --receipt=*) RECEIPT="${1#--receipt=}"; shift ;;
    *) echo "pi-web-search-tests: unknown argument: $1" >&2; exit 2 ;;
  esac
done

NODE_BIN="${TRELLIS_NODE_BIN:-node}"
if ! command -v "$NODE_BIN" >/dev/null 2>&1; then
  echo "pi-web-search-tests: node is not available (${NODE_BIN}); the extension tests need Node with type stripping and permissions" >&2
  exit 5
fi
[ -d "$SOURCE" ] || { echo "pi-web-search-tests: source directory not found: $SOURCE" >&2; exit 5; }
SOURCE="$(CDPATH='' cd "$SOURCE" && pwd -P)"

# Hash from stdin, never by argument: shasum/sha256sum escape a file name that
# contains a backslash or newline and prefix the whole line with `\`, which
# shifted the recorded digest by one character. Reading stdin prints `<hash>  -`.
sha256_file() {
  if command -v shasum >/dev/null 2>&1; then shasum -a 256 < "$1" | cut -c1-64
  else sha256sum < "$1" | cut -c1-64; fi
}

# Fresh private fence; cleaned up on every exit path. The rm target is a
# validated basename inside the parent mktemp chose, never a caller path.
FENCE_PARENT="${TMPDIR:-/tmp}"
FENCE="$(mktemp -d "$FENCE_PARENT/trellis-pi-web-search.XXXXXX")"
FENCE="$(CDPATH='' cd "$FENCE" && pwd -P)"
FENCE_NAME="${FENCE##*/}"
trap '
  case "$FENCE_NAME" in
    trellis-pi-web-search.*) (CDPATH="" cd "$(dirname "$FENCE")" && rm -rf -- "$FENCE_NAME") ;;
  esac
' EXIT

WORK="$FENCE/web-search"
mkdir -p "$WORK"
# The default run fences just the shipped tool and its test, not the other Pi
# extensions. --source keeps the directory contract used by synthetic tests.
NODE_FLAGS=(--experimental-strip-types --test-reporter=spec)
TEST_FILES=()
if [ "$SOURCE" = "$DEFAULT_SOURCE" ]; then
  TEST_FILES=(tests/trellis-web-search.test.ts)
  mkdir -p "$WORK/tests" "$FENCE/scratch"
  for rel in NOTICE trellis-web-search.ts tests/deny-net.mjs "${TEST_FILES[@]}"; do
    cp "$SOURCE/$rel" "$WORK/$rel"
  done
  NODE_FLAGS+=(--permission --allow-fs-read="$WORK" --allow-fs-read="$FENCE/scratch" --allow-fs-write="$FENCE/scratch"
    --import ./tests/deny-net.mjs --test-isolation=none)
else
  cp -R "$SOURCE/." "$WORK/"
  [ ! -d "$WORK/node_modules" ] || rm -rf "$WORK/node_modules"
  while IFS= read -r t; do [ -n "$t" ] && TEST_FILES+=("$t"); done < <(
    CDPATH='' cd "$WORK" && find tests -maxdepth 1 -type f -name '*.test.ts' | LC_ALL=C sort
  )
fi
[ "${#TEST_FILES[@]}" -gt 0 ] || { echo 'pi-web-search-tests: no tests/*.test.ts files found' >&2; exit 5; }

# Prove the fence is the source, file by file, before anything runs.
HASH_LINES=""
COPIED=0
while IFS= read -r rel; do
  rel="${rel#./}"
  s="$(sha256_file "$SOURCE/$rel")"; f="$(sha256_file "$WORK/$rel")"
  if [ "$s" != "$f" ]; then echo "pi-web-search-tests: fence copy differs from source: $rel" >&2; exit 1; fi
  HASH_LINES="${HASH_LINES}${rel}"$'\t'"${s}"$'\n'
  COPIED=$((COPIED + 1))
done < <( CDPATH='' cd "$WORK" && find . -type f \( -name '*.ts' -o -name '*.mjs' -o -name 'NOTICE' \) | LC_ALL=C sort )
[ "$COPIED" -gt 0 ] || { echo 'pi-web-search-tests: no extension files found' >&2; exit 5; }

# The summary parser below reads the `spec` reporter's "\u2139 <key> <n>" lines. Node's
# default reporter is not stable across versions and stdout here is a file, not a
# TTY, so the format is pinned. env -i also prevents NODE_OPTIONS from adding a
# second reporter and exposing the caller's environment.

LOG="$FENCE/node-test.log"
START="$(date +%s)"
set +e
( CDPATH='' cd "$WORK" && env -i PATH="$PATH" HOME="$FENCE" TWS_SCRATCH="$FENCE/scratch" \
    "$NODE_BIN" "${NODE_FLAGS[@]}" --test "${TEST_FILES[@]}" ) > "$LOG" 2>&1
NODE_EXIT=$?
set -e
END="$(date +%s)"
cat "$LOG"

# Last matching summary value for KEY, empty if the summary is absent or
# unparseable. Must not fail: an unparseable summary is a reported result
# (exit 1 with a receipt), not an abort under `set -e` + `pipefail`.
count() { awk -v key="$1" '$1 == "ℹ" && $2 == key && $3 ~ /^[0-9]+$/ { v = $3 } END { if (v != "") print v }' "$LOG"; }
TESTS="$(count tests)"; PASS="$(count pass)"; FAIL="$(count fail)"
RESULT=1
if [ "$NODE_EXIT" -eq 0 ] && [ -n "$TESTS" ] && [ -n "$PASS" ] && [ "$FAIL" = "0" ] && [ "$PASS" -gt 0 ] && [ "$PASS" = "$TESTS" ]; then
  RESULT=0
fi
NODE_VERSION="$("$NODE_BIN" --version 2>/dev/null || echo unknown)"
printf 'pi-web-search-tests: node_exit=%s tests=%s pass=%s fail=%s elapsed=%ss files=%s fence=%s result=%s\n' \
  "$NODE_EXIT" "${TESTS:-?}" "${PASS:-?}" "${FAIL:-?}" "$((END - START))" "$COPIED" "$FENCE" "$RESULT"

# Minimal JSON string escaping for the receipt (quote and backslash). Tabs and
# newlines in adapter file names are out of scope: a tab would already have
# broken the tab-delimited hash list above.
json_escape() { printf '%s' "${1-}" | /usr/bin/env LC_ALL=C sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }

if [ -n "$RECEIPT" ]; then
  {
    printf '{\n  "schema": "trellis-pi-web-search-tests/v1",\n'
    printf '  "source": "%s",\n  "fence": "%s",\n  "node_version": "%s",\n' \
      "$(json_escape "$SOURCE")" "$(json_escape "$FENCE")" "$(json_escape "$NODE_VERSION")"
    printf '  "command": ["%s"' "$(json_escape "$NODE_BIN")"
    for a in "${NODE_FLAGS[@]}" --test "${TEST_FILES[@]}"; do
      printf ', "%s"' "$(json_escape "$a")"
    done
    printf '],\n  "node_exit": %s,\n  "result_exit": %s,\n  "tests": %s,\n  "pass": %s,\n  "fail": %s,\n  "elapsed_seconds": %s,\n  "live_calls": 0,\n' \
      "$NODE_EXIT" "$RESULT" "${TESTS:-null}" "${PASS:-null}" "${FAIL:-null}" "$((END - START))"
    printf '  "fence_sha256": {\n'
    first=1
    while IFS=$'\t' read -r rel h; do
      [ -n "$rel" ] || continue
      if [ "$first" -eq 1 ]; then first=0; else printf ',\n'; fi
      printf '    "%s": "%s"' "$(json_escape "$rel")" "$h"
    done <<< "$HASH_LINES"
    printf '\n  }\n}\n'
  } > "$RECEIPT"
fi
exit "$RESULT"
