#!/usr/bin/env bash
# Shared helpers for the CODEX bats hook test suite.
# Loaded via `load helpers` from individual .bats files.
#
# Deploy the actual Stop adapter and its real core and dependencies in the
# manifest's sibling layout, not a stub and not the source-tree fallback.
#
# PORTABLE: no absolute machine paths. Sources are located relative to
# $BATS_TEST_DIRNAME. The canonical Codex hook lives at
# $BATS_TEST_DIRNAME/../stop-verify.sh; its libs at $BATS_TEST_DIRNAME/../lib/;
# the canonical Claude core libs at $BATS_TEST_DIRNAME/../../../hooks/lib/.
#
# POLLUTION INVARIANT (load-bearing): the deployed .codex/hooks/ tree must NOT
# live inside CODEX_PROJECT_DIR, or git ls-files --others would surface the
# deployed .sh files into _se_changed_files (breaking the doc-only skip and
# polluting the fileset hash). We therefore DECOUPLE: the deployment lives under
# $BATS_TEST_TMPDIR/deploy, while CODEX_PROJECT_DIR is a SEPARATE fresh git repo.
# BASH_SOURCE resolves the libs to the deploy copy; the project dir never
# contains the deployment. Transcript fixtures likewise live directly under
# $BATS_TEST_TMPDIR (outside the project dir) so they never enter the set.

# Resolve canonical sources from $BATS_TEST_DIRNAME (= .../codex/hooks/tests).

# Test isolation: these suites exercise the OUTSIDE-Herdr reviewer ladder (rung 2b,
# `claude` on PATH). When the gate is launched from a Herdr (hc) terminal the shards inherit
# HC_SCOPE/HC_TERMINAL_ID through os.environ, code-reviewer.sh
# takes the rung-2a (`pi`) branch instead, and every rung-2b assertion fails against
# the operator's live roles-resolved.json. Scrub them here so the suite is
# environment-independent. Tests that need hc set them explicitly per-invocation.
unset HC_SCOPE HC_TERMINAL_ID HC_TERMINAL_SOCKET

_codex_hook_src() { printf '%s' "$BATS_TEST_DIRNAME/../stop-verify.sh"; }
_codex_lib_dir()  { printf '%s' "$BATS_TEST_DIRNAME/../lib"; }
# Canonical shared libs come from the common tree, just as the manifest does.
_claude_core_lib_dir() { printf '%s' "$BATS_TEST_DIRNAME/../../../hooks/lib"; }

# setup_deployed_hook — build a real deployed layout and a separate project dir.
# Exports:
#   HOOK            absolute path to the deployed stop-verify.sh (run THIS)
#   PROJECT_DIR     a fresh git repo (= CODEX_PROJECT_DIR), the "project root"
#   CODEX_PROJECT_DIR  exported, equals PROJECT_DIR
setup_deployed_hook() {
  local deploy="$BATS_TEST_TMPDIR/deploy/.codex/hooks"
  mkdir -p "$deploy/lib"
  cp "$(_codex_hook_src)" "$deploy/stop-verify.sh"
  cp "$(_claude_core_lib_dir)/stop-verify-core.sh" "$(_claude_core_lib_dir)/verification-receipt.sh" "$deploy/lib/"
  cp "$(_codex_lib_dir)/deps.sh" "$deploy/lib/deps.sh"
  cp "$(_codex_lib_dir)/deps-heavy.sh" "$deploy/lib/deps-heavy.sh"
  cp "$(_codex_lib_dir)/pm.sh"   "$deploy/lib/pm.sh"
  # Spec 074 T14 (amended): Stop step 0 sources the attachment-verdict lib.
  cp "$(_codex_lib_dir)/attach-verdict.sh" "$deploy/lib/attach-verdict.sh"
  chmod +x "$deploy/stop-verify.sh"
  # HOOK is consumed by the .bats files that `load` this helper, not here.
  # shellcheck disable=SC2034
  HOOK="$deploy/stop-verify.sh"

  # Separate project root: a fresh git repo, NOT containing the deployment.
  PROJECT_DIR="$BATS_TEST_TMPDIR/project"
  mkdir -p "$PROJECT_DIR"
  # The init commit carries its own identity: a host without a global Git
  # identity (or with user.useConfigOnly) must not fail every test at setup.
  ( cd "$PROJECT_DIR" && git init -q \
      && git -c user.name='Trellis CI' -c user.email=ci-bats@trellis.test \
        commit --allow-empty -q -m init )
  export CODEX_PROJECT_DIR="$PROJECT_DIR"
  # Defensive: ensure no stray Claude precedence leaks in from the env.
  unset CLAUDE_PROJECT_DIR
}

# Same as hooks/tests/helpers.bash.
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
