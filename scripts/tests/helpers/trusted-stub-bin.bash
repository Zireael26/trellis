# Trusted stub-bin dirs for harness version-probe tests.
#
# The doctor/attach harness probes (attachment_claude_code_version and the
# hc_*_version checks) execute a harness binary only from a trusted
# directory: absolute, canonical, owned by the user or root, not
# group-/world-writable, and outside TMPDIR, the enclosing Git worktree
# and every registered checkout. A stub CLI under the usual mktemp
# sandbox therefore reads as "not found", which is exactly the production
# contract — suites that need a *found* stub cannot put it in
# BATS_TEST_TMPDIR or a scratch TRELLIS_HOME either: both live under
# $TMPDIR on a normal runner, and a found-stub there would need a
# production test bypass. They instead create it under the existing
# per-user cache directory (~/Library/Caches on macOS, ${XDG_CACHE_HOME}
# or ~/.cache elsewhere), which already exists, is user-owned and not
# writable by others, and is outside every refused zone when tests run
# from the checkout, $HOME or /. Nothing is created directly in $HOME
# (no new top-level entry), the directory is removed in teardown, and
# leftovers from a killed run are swept once they are a day old.
#
# Capture the real HOME before setup overrides it with a fixture HOME:
#   TRELLIS_TEST_REAL_HOME="${HOME:-}"
trusted_stub_bin_parent() {
  local real_home="${TRELLIS_TEST_REAL_HOME:-${HOME:-}}" cache=""
  [ -n "$real_home" ] || return 1
  if [ "$(uname -s)" = Darwin ]; then
    cache="$real_home/Library/Caches"
    [ -d "$cache" ] || cache="$real_home/.cache"
  else
    cache="${XDG_CACHE_HOME:-}"
    case "$cache" in /*) ;; *) cache="$real_home/.cache" ;; esac
  fi
  [ -n "$cache" ] || return 1
  mkdir -p "$cache" 2>/dev/null || return 1
  [ -d "$cache" ] || return 1
  printf '%s\n' "$cache"
}

trusted_stub_bin_sweep_stale() {
  local parent="$1"
  [ -n "$parent" ] && [ -d "$parent" ] || return 0
  find "$parent" -maxdepth 1 -name 'trellis-bats-stubs.*' -type d -mmin +1440 \
    -exec rm -rf {} + 2>/dev/null || true
}

trusted_stub_bin_create() {
  local parent="" dir=""
  parent="$(trusted_stub_bin_parent)" || return 1
  trusted_stub_bin_sweep_stale "$parent"
  dir="$(mktemp -d "$parent/trellis-bats-stubs.XXXXXX")" || return 1
  printf '%s\n' "$dir"
}

trusted_stub_bin_remove() {
  if [ -n "${1:-}" ] && [ -d "$1" ]; then
    rm -rf "$1"
  fi
}
