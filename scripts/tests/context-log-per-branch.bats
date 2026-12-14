#!/usr/bin/env bats
# Spec 087 W10/T35 (SC-11, shell side): per-branch context log.
# Two worktrees of one repo keep their own log, branches that sanitise
# alike never share a file, a detached HEAD uses the worktree directory
# name, and the legacy root log is read only on the main checkout.

bats_require_minimum_version 1.5.0

REPO_ROOT="$(git -C "$BATS_TEST_DIRNAME/../.." rev-parse --show-toplevel)"
SAVE_HOOK="$REPO_ROOT/core-rules/hooks/save-context-log.sh"
SESSION_HOOK="$REPO_ROOT/core-rules/hooks/session-context.sh"
CODEX_SESSION_HOOK="$REPO_ROOT/core-rules/codex/hooks/session-context.sh"
COMPACT_HOOK="$REPO_ROOT/core-rules/hooks/post-compact-context.sh"

setup() {
  export TRELLIS_HOME="$BATS_TEST_TMPDIR/trellis-home"
  mkdir -p "$TRELLIS_HOME"
  MAIN="$BATS_TEST_TMPDIR/main"
  mkdir -p "$MAIN"
  git -C "$MAIN" init -q -b main
  git -C "$MAIN" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init
}

hash8() {
  printf '%s' "$1" | shasum -a 256 2>/dev/null | cut -c1-8
}

# save_log <worktree> <unique-marker>
save_log() {
  local wt="$1" marker="$2" transcript="$BATS_TEST_TMPDIR/${marker}.jsonl"
  printf '{"type":"user","message":{"content":"%s"}}\n' "$marker" > "$transcript"
  printf '{"transcript_path":"%s"}' "$transcript" \
    | (cd "$wt" && CLAUDE_PROJECT_DIR="$wt" bash "$SAVE_HOOK") || return 1
}

# session_ctx <worktree>
session_ctx() {
  printf '%s' '{"source":"startup"}' \
    | (cd "$1" && CLAUDE_PROJECT_DIR="$1" CODEX_PROJECT_DIR="$1" TRELLIS_ROOT="$REPO_ROOT" bash "$SESSION_HOOK") \
    | jq -r '.hookSpecificOutput.additionalContext // ""'
}

# codex_session_ctx <worktree> — the Codex twin reader (its deps.sh carries
# its own copy of the _se_context_log_* branch guard).
codex_session_ctx() {
  printf '%s' '{"source":"startup"}' \
    | (cd "$1" && CLAUDE_PROJECT_DIR="$1" CODEX_PROJECT_DIR="$1" TRELLIS_ROOT="$REPO_ROOT" bash "$CODEX_SESSION_HOOK") \
    | jq -r '.hookSpecificOutput.additionalContext // ""'
}

# compact_ctx <worktree>
compact_ctx() {
  printf '%s' '{"source":"compact"}' \
    | (cd "$1" && CLAUDE_PROJECT_DIR="$1" CODEX_PROJECT_DIR="$1" TRELLIS_ROOT="$REPO_ROOT" bash "$COMPACT_HOOK") \
    | jq -r '.hookSpecificOutput.additionalContext // ""'
}

@test "two worktrees on branches that sanitise alike keep separate logs and see only their own" {
  git -C "$MAIN" checkout -qb feat/a-b
  git -C "$MAIN" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m a
  git -C "$MAIN" checkout -qb feat/a/b
  git -C "$MAIN" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m b
  git -C "$MAIN" checkout -q main
  WT1="$BATS_TEST_TMPDIR/wt1"
  WT2="$BATS_TEST_TMPDIR/wt2"
  git -C "$MAIN" worktree add -q "$WT1" feat/a-b
  git -C "$MAIN" worktree add -q "$WT2" feat/a/b

  save_log "$WT1" "UNIQUE_WT_ONE"
  save_log "$WT2" "UNIQUE_WT_TWO"

  local f1="$MAIN/.claude/context-log/feat-a-b-$(hash8 'feat/a-b').md"
  local f2="$MAIN/.claude/context-log/feat-a-b-$(hash8 'feat/a/b').md"
  [ "$f1" != "$f2" ]
  [ -f "$f1" ] || { ls -R "$MAIN/.claude" 2>&1; false; }
  [ -f "$f2" ] || { ls -R "$MAIN/.claude" 2>&1; false; }
  grep -q 'UNIQUE_WT_ONE' "$f1"
  grep -q 'UNIQUE_WT_TWO' "$f2"
  # The legacy single file is not written any more.
  [ ! -f "$MAIN/context-log.md" ]

  local ctx1 ctx2
  ctx1="$(session_ctx "$WT1")"
  ctx2="$(session_ctx "$WT2")"
  [[ "$ctx1" == *"UNIQUE_WT_ONE"* ]] || { echo "$ctx1"; false; }
  [[ "$ctx1" != *"UNIQUE_WT_TWO"* ]] || { echo "$ctx1"; false; }
  [[ "$ctx2" == *"UNIQUE_WT_TWO"* ]] || { echo "$ctx2"; false; }
  [[ "$ctx2" != *"UNIQUE_WT_ONE"* ]] || { echo "$ctx2"; false; }

  local compact1
  compact1="$(compact_ctx "$WT1")"
  [[ "$compact1" == *"UNIQUE_WT_ONE"* ]] || { echo "$compact1"; false; }
  [[ "$compact1" != *"UNIQUE_WT_TWO"* ]] || { echo "$compact1"; false; }
}

@test "detached HEAD uses the worktree directory name, hashed the same way" {
  WT="$BATS_TEST_TMPDIR/detached-wt"
  git -C "$MAIN" worktree add -q --detach "$WT"
  save_log "$WT" "DETACHED_MARKER"
  local expected="$MAIN/.claude/context-log/detached-wt-$(hash8 'detached-wt').md"
  [ -f "$expected" ] || { ls -R "$MAIN/.claude" 2>&1; false; }
  grep -q 'DETACHED_MARKER' "$expected"
  local ctx
  ctx="$(session_ctx "$WT")"
  [[ "$ctx" == *"DETACHED_MARKER"* ]] || { echo "$ctx"; false; }
}

@test "legacy root log falls back once and only on the main checkout" {
  printf '# Context log\n## Branch\nmain\nLEGACY_ONLY_MARKER\n' > "$MAIN/context-log.md"
  git -C "$MAIN" checkout -qb feat/legacy
  git -C "$MAIN" checkout -q main
  WT="$BATS_TEST_TMPDIR/wt-legacy"
  git -C "$MAIN" worktree add -q "$WT" feat/legacy
  git -C "$MAIN" checkout -q main

  local main_ctx wt_ctx main_compact wt_compact
  main_ctx="$(session_ctx "$MAIN")"
  wt_ctx="$(session_ctx "$WT")"
  [[ "$main_ctx" == *"LEGACY_ONLY_MARKER"* ]] || { echo "$main_ctx"; false; }
  [[ "$wt_ctx" != *"LEGACY_ONLY_MARKER"* ]] || { echo "$wt_ctx"; false; }

  main_compact="$(compact_ctx "$MAIN")"
  wt_compact="$(compact_ctx "$WT")"
  [[ "$main_compact" == *"LEGACY_ONLY_MARKER"* ]] || { echo "$main_compact"; false; }
  [[ "$wt_compact" != *"LEGACY_ONLY_MARKER"* ]] || { echo "$wt_compact"; false; }
}

@test "legacy root log written on main is not injected after switching branches in the main checkout" {
  printf '# Context log\n## Branch\nmain\nLEGACY_MAIN_MARKER\n' > "$MAIN/context-log.md"
  git -C "$MAIN" checkout -qb feat/new
  local ctx
  ctx="$(session_ctx "$MAIN")"
  [[ "$ctx" != *"LEGACY_MAIN_MARKER"* ]] || { echo "foreign legacy log injected on feat/new: $ctx"; false; }
  git -C "$MAIN" checkout -q main
  ctx="$(session_ctx "$MAIN")"
  [[ "$ctx" == *"LEGACY_MAIN_MARKER"* ]] || { echo "own legacy log missing on main: $ctx"; false; }
  # A legacy file with no recorded branch proves nothing: never injected.
  printf '# Context log\nNO_BRANCH_MARKER\n' > "$MAIN/context-log.md"
  ctx="$(session_ctx "$MAIN")"
  [[ "$ctx" != *"NO_BRANCH_MARKER"* ]] || { echo "branch-less legacy log injected: $ctx"; false; }
}

@test "legacy root log branch guard holds for the Codex session-context twin" {
  printf '# Context log\n## Branch\nmain\nCODEX_LEGACY_MARKER\n' > "$MAIN/context-log.md"
  git -C "$MAIN" checkout -qb feat/new-codex
  local ctx
  ctx="$(codex_session_ctx "$MAIN")"
  [[ "$ctx" != *"CODEX_LEGACY_MARKER"* ]] || { echo "codex twin injected foreign legacy log on feat/new-codex: $ctx"; false; }
  git -C "$MAIN" checkout -q main
  ctx="$(codex_session_ctx "$MAIN")"
  [[ "$ctx" == *"CODEX_LEGACY_MARKER"* ]] || { echo "codex twin missing own legacy log on main: $ctx"; false; }
}

@test "saved log Files touched excludes the per-branch context-log directory" {
  # Tracked .claude/settings.json first, so porcelain lists
  # .claude/context-log/ itself (a wholly untracked .claude/ collapses to
  # "?? .claude/" and would never exercise the context-log filter).
  mkdir -p "$MAIN/.claude"
  printf '{}\n' > "$MAIN/.claude/settings.json"
  git -C "$MAIN" add .claude/settings.json
  git -C "$MAIN" -c user.name=t -c user.email=t@example.invalid commit -q -m settings
  printf 'untracked junk\n' > "$MAIN/junk-marker.txt"
  save_log "$MAIN" "FILES_TOUCHED_ONE"
  # Second save: the first save's log file now exists as an untracked entry.
  save_log "$MAIN" "FILES_TOUCHED_TWO"
  local f="$MAIN/.claude/context-log/main-$(hash8 'main').md"
  [ -f "$f" ] || { ls -R "$MAIN/.claude" 2>&1; false; }
  grep -q 'junk-marker.txt' "$f" || { echo "junk file missing from Files touched:"; cat "$f"; false; }
  if grep -q '.claude/context-log' "$f"; then echo "context-log dir listed in Files touched:"; cat "$f"; false; fi
  if grep -qx '.claude/' "$f"; then echo "bare .claude/ listed in Files touched:"; cat "$f"; false; fi
}

@test "saved log in a bare-.claude repo does not list the collapsed .claude entry" {
  local bare="$BATS_TEST_TMPDIR/bare"
  mkdir -p "$bare"
  git -C "$bare" init -q -b main
  git -C "$bare" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init
  printf 'untracked junk\n' > "$bare/junk-marker.txt"
  save_log "$bare" "BARE_ONE"
  save_log "$bare" "BARE_TWO"
  local f="$bare/.claude/context-log/main-$(hash8 'main').md"
  [ -f "$f" ] || { ls -R "$bare/.claude" 2>&1; false; }
  grep -q 'junk-marker.txt' "$f" || { echo "junk file missing from Files touched:"; cat "$f"; false; }
  if grep -qx '.claude/' "$f"; then echo "bare .claude/ listed in Files touched:"; cat "$f"; false; fi
  if grep -q '.claude/context-log' "$f"; then echo "context-log dir listed in Files touched:"; cat "$f"; false; fi
}

@test "surface plan excludes the per-branch context-log directory" {
  run bash -c '. "$1" >/dev/null 2>&1 || exit 90; printf "%s\n" "${SURFACE_PLAN_STATE_EXCLUDES[@]}"' _ \
    "$REPO_ROOT/scripts/lib/surface-plan.sh"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"/.claude/context-log/"* ]] || { echo "$output"; false; }
}

@test "janitor candidates are gone-branch logs older than 14 days only" {
  git -C "$MAIN" checkout -qb feat/gone
  git -C "$MAIN" checkout -q main
  git -C "$MAIN" checkout -qb feat/live
  git -C "$MAIN" checkout -q main
  git -C "$MAIN" branch -q -D feat/gone
  mkdir -p "$MAIN/.claude/context-log"
  printf '# Context log\n## Branch\nfeat/gone\n' > "$MAIN/.claude/context-log/feat-gone-$(hash8 'feat/gone').md"
  printf '# Context log\n## Branch\nfeat/live\n' > "$MAIN/.claude/context-log/feat-live-$(hash8 'feat/live').md"
  # A correctly named gone-branch log that is still young must not be a
  # candidate: only its age can exclude it (inverting the 14-day guard
  # without this fixture would still pass the assertions below).
  git -C "$MAIN" checkout -qb feat/gone-young
  git -C "$MAIN" checkout -q main
  git -C "$MAIN" branch -q -D feat/gone-young
  printf '# Context log\n## Branch\nfeat/gone-young\n' > "$MAIN/.claude/context-log/feat-gone-young-$(hash8 'feat/gone-young').md"
  # Backdate the two correctly named old logs; the young one stays young.
  touch -t 202001010000 "$MAIN/.claude/context-log/feat-gone-$(hash8 'feat/gone').md" \
    "$MAIN/.claude/context-log/feat-live-$(hash8 'feat/live').md"
  run bash -c '. "$1"; dj_context_log_candidates "$2" 14 "$(date +%s)"' _ \
    "$REPO_ROOT/scripts/lib/disk-janitor-lib.sh" "$MAIN"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"feat-gone-$(hash8 'feat/gone').md"* ]] || { echo "$output"; false; }
  [[ "$output" != *"feat-live-"* ]] || { echo "$output"; false; }
  [[ "$output" != *"feat-gone-young-"* ]] || { echo "young gone-branch log became a candidate: $output"; false; }
}

@test "filename helper sanitises and hashes the unsanitised name" {
  run bash -c '. "$1/lib/deps.sh"; _se_context_log_filename "$2"' _ \
    "$REPO_ROOT/core-rules/hooks" 'feat/a b@c'
  [ "$status" -eq 0 ]
  [ "$output" = "feat-a-b-c-$(hash8 'feat/a b@c').md" ] || { echo "$output"; false; }
  run bash -c '. "$1/lib/deps.sh"; _se_context_log_filename "$2"' _ \
    "$REPO_ROOT/core-rules/hooks" 'feat/a-b'
  [ "$output" = "feat-a-b-$(hash8 'feat/a-b').md" ]
}
