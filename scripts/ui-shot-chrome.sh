#!/usr/bin/env bash
# Opt-in pilot UI_SHOT_CMD adapter using installed headless Chrome/Chromium
# with a fresh disposable profile for loopback HTTP dev servers only.
#
# Contract: ui-shot-chrome.sh <url> <out_path>
#   - Accepts ONLY http://localhost, http://127.0.0.1, or http://[::1] URLs
#     with at most one optional decimal port (1..65535, no userinfo/extra delimiters).
#   - Rejects file://, https://, non-loopback hosts, backslashes, whitespace, and control chars.
#   - Never reuses a user browser profile, never opens a CDP/debugging port,
#     never auto-installs a browser, and cleans up its disposable profile even on forced timeout.
set -euo pipefail

if [ "$#" -ne 2 ]; then
  printf 'ui-shot-chrome: usage: ui-shot-chrome.sh <loopback-http-url> <out-png>\n' >&2
  exit 2
fi

url="$1"
out="$2"

if [ -z "$url" ] || [ -z "$out" ]; then
  printf 'ui-shot-chrome: url and output path must be non-empty\n' >&2
  exit 2
fi

# Reject control characters, whitespace, backslashes, or leading dash.
case "$url" in
  -*|*[[:space:]]*|*[[:cntrl:]]*|*\\*)
    printf 'ui-shot-chrome: invalid url\n' >&2
    exit 2
    ;;
esac
case "$out" in
  -*|*[[:cntrl:]]*)
    printf 'ui-shot-chrome: invalid output path\n' >&2
    exit 2
    ;;
esac
if [ -L "$out" ]; then
  printf 'ui-shot-chrome: refusing symlink output path\n' >&2
  exit 2
fi

# Strictly validate loopback HTTP authority:
# exactly localhost, 127.0.0.1, or [::1], with at most one optional port (1..65535).
rest="${url#http://}"
if [ "$rest" = "$url" ]; then
  printf 'ui-shot-chrome: only loopback http:// URLs are allowed (refused: %s)\n' "$url" >&2
  exit 2
fi
authority="${rest%%[/?#]*}"
authority_re='^(localhost|127\.0\.0\.1|\[::1\])(:([1-9][0-9]{0,4}))?$'
if ! [[ "$authority" =~ $authority_re ]]; then
  printf 'ui-shot-chrome: invalid loopback authority (refused: %s)\n' "$url" >&2
  exit 2
fi
port="${BASH_REMATCH[3]:-}"
if [ -n "$port" ] && [ "$port" -gt 65535 ]; then
  printf 'ui-shot-chrome: port out of range\n' >&2
  exit 2
fi

resolve_chrome() {
  local cand
  if [ -n "${UI_CHROME_BIN:-}" ]; then
    if [ -x "$UI_CHROME_BIN" ] && [ -f "$UI_CHROME_BIN" ]; then
      printf '%s\n' "$UI_CHROME_BIN"
      return 0
    fi
    return 1
  fi
  for cand in \
    '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome' \
    '/Applications/Chromium.app/Contents/MacOS/Chromium' \
    '/Applications/Google Chrome Canary.app/Contents/MacOS/Google Chrome Canary'; do
    if [ -x "$cand" ] && [ -f "$cand" ]; then
      printf '%s\n' "$cand"
      return 0
    fi
  done
  for cand in google-chrome google-chrome-stable chromium chromium-browser; do
    if command -v "$cand" >/dev/null 2>&1; then
      command -v "$cand"
      return 0
    fi
  done
  return 1
}

if ! chrome_bin="$(resolve_chrome)"; then
  printf 'ui-shot-chrome: no installed Chrome/Chromium binary found\n' >&2
  exit 127
fi

window_size="${UI_SHOT_WINDOW_SIZE:-1440,900}"
case "$window_size" in
  *[!0-9,]*|*,|,*|'')
    printf 'ui-shot-chrome: invalid UI_SHOT_WINDOW_SIZE\n' >&2
    exit 2
    ;;
esac

umask 077
profile_dir="$(mktemp -d "${TMPDIR:-/tmp}/ui-shot-chrome.XXXXXX")"
chrome_pid=""
cleanup() {
  if [ -n "$chrome_pid" ]; then
    kill -TERM "$chrome_pid" 2>/dev/null || true
    if kill -0 "$chrome_pid" 2>/dev/null; then
      /usr/bin/perl -e 'select(undef, undef, undef, 0.1)' 2>/dev/null || true
      kill -KILL "$chrome_pid" 2>/dev/null || true
    fi
    wait "$chrome_pid" 2>/dev/null || true
    chrome_pid=""
  fi
  rm -rf "$profile_dir"
}
trap cleanup EXIT
trap 'cleanup; exit 143' HUP INT TERM

"$chrome_bin" \
  --headless=new \
  --disable-gpu \
  --no-first-run \
  --no-default-browser-check \
  --disable-extensions \
  --disable-background-networking \
  --disable-sync \
  --hide-scrollbars \
  --window-size="$window_size" \
  --user-data-dir="$profile_dir" \
  --screenshot="$out" \
  "$url" &
chrome_pid=$!
rc=0
wait "$chrome_pid" || rc=$?
chrome_pid=""
if [ "$rc" -ne 0 ]; then
  exit "$rc"
fi

if [ ! -f "$out" ] || [ -L "$out" ] || [ ! -s "$out" ]; then
  printf 'ui-shot-chrome: screenshot output missing or empty\n' >&2
  exit 1
fi
