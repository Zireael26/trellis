#!/usr/bin/env bash
# Shared helpers for the bats hook test suite.
# Loaded via `load helpers` from individual .bats files.

# Resolve the canonical hooks directory regardless of where bats is invoked.

# Test isolation: these suites exercise the OUTSIDE-Herdr reviewer ladder (rung 2b,
# `claude` on PATH). When the gate is launched from a Herdr (hc) terminal the shards inherit
# HC_SCOPE/HC_TERMINAL_ID through os.environ, code-reviewer.sh
# takes the rung-2a (`pi`) branch instead, and every rung-2b assertion fails against
# the operator's live roles-resolved.json. Scrub them here so the suite is
# environment-independent. Tests that need hc set them explicitly per-invocation.
unset HC_SCOPE HC_TERMINAL_ID HC_TERMINAL_SOCKET

HOOKS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck disable=SC2034  # Read by the .bats files that `load helpers`.
CODEX_HOOKS_DIR="$(cd "$HOOKS_DIR/../codex/hooks" && pwd)"

# Build a temp dir that simulates a project root (with a git init so
# stop-verify's working-tree check works), and export CLAUDE_PROJECT_DIR.
setup_project_dir() {
  if [ -n "${1:-}" ]; then PROJECT_DIR="$(mktemp -d "$1/project.XXXXXX")"
  else PROJECT_DIR="$(mktemp -d)"; fi
  ( cd "$PROJECT_DIR" && git init -q && git config user.email "ci-bats@trellis.test" && git config user.name "Trellis CI" && git commit --allow-empty -q -m init )
  export CLAUDE_PROJECT_DIR="$PROJECT_DIR"
}

# ctx_log_path <canonical-root> [checkout]
#   - the per-branch context log (spec 087 W10/T35):
#     <root>/.claude/context-log/<branch>-<hash8>.md, hash8 the first 8 hex of
#     SHA-256 of the branch name. Derived here, not from deps.sh, so a naming
#     change in the hooks fails the tests. Fixture branch names need no
#     sanitising.
ctx_log_path() {
  local root="$1" checkout="${2:-$1}" branch
  branch="$(git -C "$checkout" rev-parse --abbrev-ref HEAD)" || return 1
  printf '%s/.claude/context-log/%s-%s.md' "$root" "$branch" \
    "$(printf '%s' "$branch" | shasum -a 256 | cut -c1-8)"
}

teardown_project_dir() {
  if [ -n "${PROJECT_DIR:-}" ] && [ -d "$PROJECT_DIR" ]; then
    rm -rf "$PROJECT_DIR"
  fi
}

# Build a PATH that excludes jq (and any directory containing jq), keeping
# bash + standard coreutils available. Used to verify fail-closed behavior.
make_jq_free_path() {
  local out
  out="$(mktemp -d)"
  for cmd in bash sh test [ echo printf grep sed awk cat head tail mktemp date git basename dirname readlink id stat rm mv cp mkdir tr cut sort uniq wc env; do
    local src
    src="$(command -v "$cmd" 2>/dev/null)"
    [ -n "$src" ] && ln -sf "$src" "$out/$cmd"
  done
  printf '%s' "$out"
}

# Run a hook with given stdin, returning rc + stdout + stderr in three vars.
# Usage: run_with_stderr <hook-script> <stdin>
# Sets: status (rc), output (stdout), stderr (stderr).
# Note: must temporarily disable `set -e` so bats does not abort the test when
# the hook (legitimately) exits non-zero — that exit code is the assertion.
run_with_stderr() {
  local script="$1" input="$2"
  local stderr_file
  stderr_file="$(mktemp)"
  set +e
  # shellcheck disable=SC2034  # `output`, `status` and `stderr` are the bats
  # result convention: the calling test reads them after this helper returns.
  output="$(printf '%s' "$input" | bash "$script" 2>"$stderr_file")"
  # shellcheck disable=SC2034
  status=$?
  set -e
  # shellcheck disable=SC2034  # same bats result convention as `output`/`status`
  stderr="$(cat "$stderr_file")"
  rm -f "$stderr_file"
}

# seed_last_verified [project] — when the project has no last-verified.json,
# write one that stands for an earlier verified Stop at HEAD. Its tree
# fingerprint (HEAD and 64 zeros) matches no tree, so nothing is reused, and no
# commit follows it, so the next Stop is an ordinary one that checks the
# uncommitted changes. With no record at all, a Stop in a repository with a
# commit defers the committed paths to the push gate; tests about that stay
# unseeded.
seed_last_verified() {
  local project="${1:-$PROJECT_DIR}" dir head
  dir="$(git -C "$project" rev-parse --absolute-git-dir)/trellis-local" || return 1
  [ ! -e "$dir/last-verified.json" ] || return 0
  head="$(git -C "$project" rev-parse HEAD)" || return 1
  ( umask 077 && mkdir -p "$dir" ) && chmod 700 "$dir" || return 1
  jq -nc --arg head "$head" --arg zeros "$(printf '%064d' 0)" '{schema_version: 1, head: $head,
    tree_fingerprint: ($head + " " + $zeros), stop_key: "", checks_run: 1, commands: [],
    harness: "claude", verified_at: "2026-01-01T00:00:00Z"}' > "$dir/last-verified.json" \
    && chmod 600 "$dir/last-verified.json"
}

# seed_record_intact [project] — the record is still the seed: no Stop wrote one.
seed_record_intact() {
  local project="${1:-$PROJECT_DIR}" lv
  lv="$(git -C "$project" rev-parse --absolute-git-dir)/trellis-local/last-verified.json"
  jq -e --arg zeros "$(printf '%064d' 0)" '.checks_run == 1 and .commands == [] and (.tree_fingerprint | endswith(" " + $zeros))' "$lv" >/dev/null \
    || { echo "a Stop replaced the seeded record: $(cat "$lv" 2>/dev/null)"; return 1; }
}
