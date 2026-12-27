#!/usr/bin/env bats
# A long run keeps its status in implementation-notes.md at the checkout root.
# The "Files touched" list cannot show that file where git ignores it, so
# session start and compaction name it from a file test.

load helpers

CLAUDE_HOOKS="$HOOKS_DIR"
CODEX_HOOKS="$CODEX_HOOKS_DIR"

setup() {
  export TRELLIS_HOME="$BATS_TEST_TMPDIR/trellis-home"
  TRELLIS_ROOT="$(cd "$HOOKS_DIR/../.." && pwd -P)"
  export TRELLIS_ROOT
  MAIN="$(cd "$BATS_TEST_TMPDIR" && pwd -P)/project"
  mkdir -p "$MAIN"
  git -C "$MAIN" init -q
  git -C "$MAIN" -c user.name=Test -c user.email=test@example.invalid commit --allow-empty -q -m init
  printf '/implementation-notes.md\n' >> "$MAIN/.git/info/exclude"
}

# context <hook> <source> <project dir>: the text the hook adds to the session
context() {
  printf '{"source":"%s"}' "$2" \
    | (cd "$3" && CLAUDE_PROJECT_DIR="$3" CODEX_PROJECT_DIR="$3" bash "$1") \
    | jq -r '.hookSpecificOutput.additionalContext // ""'
}

# each_context <project dir>: every hook and harness that must name the note
each_context() {
  local hooks
  for hooks in "$CLAUDE_HOOKS" "$CODEX_HOOKS"; do
    printf '== %s startup\n%s\n' "$hooks" "$(context "$hooks/session-context.sh" startup "$1")"
    printf '== %s compact\n%s\n' "$hooks" "$(context "$hooks/post-compact-context.sh" compact "$1")"
  done
}

pointers() { grep -c '^Progress note: implementation-notes\.md ' <<< "$1" || true; }

@test "a note that git ignores is named at session start and after compaction" {
  local all
  printf 'STATUS-BODY lane two is running\n' > "$MAIN/implementation-notes.md"
  [ -z "$(git -C "$MAIN" status --porcelain)" ]
  all="$(each_context "$MAIN")"
  [ "$(pointers "$all")" -eq 4 ] || { echo "$all"; false; }
  # Only the name and date: the note is read on demand, never injected.
  ! grep -q STATUS-BODY <<< "$all" || { echo "$all"; false; }
}

@test "the note is found from a subdirectory of the checkout" {
  local all
  printf 'status\n' > "$MAIN/implementation-notes.md"
  mkdir -p "$MAIN/sub/dir"
  all="$(each_context "$MAIN/sub/dir")"
  [ "$(pointers "$all")" -eq 4 ] || { echo "$all"; false; }
}

@test "an inherited GIT_DIR does not hide the note" {
  local all
  printf 'status\n' > "$MAIN/implementation-notes.md"
  mkdir -p "$MAIN/sub"
  export GIT_DIR="$MAIN/.git"
  all="$(each_context "$MAIN/sub")"
  unset GIT_DIR
  [ "$(pointers "$all")" -eq 4 ] || { echo "$all"; false; }
}

@test "a linked worktree names its own note, not the main checkout's" {
  local all wt="$BATS_TEST_TMPDIR/linked"
  git -C "$MAIN" worktree add -q "$wt" -b lane
  wt="$(cd "$wt" && pwd -P)"
  printf 'status\n' > "$MAIN/implementation-notes.md"
  all="$(each_context "$wt")"
  [ "$(pointers "$all")" -eq 0 ] || { echo "$all"; false; }
  mv "$MAIN/implementation-notes.md" "$wt/implementation-notes.md"
  all="$(each_context "$wt")"
  [ "$(pointers "$all")" -eq 4 ] || { echo "$all"; false; }
}

@test "no note, an empty note or a link adds nothing" {
  local all
  all="$(each_context "$MAIN")"
  [ "$(pointers "$all")" -eq 0 ] || { echo "$all"; false; }
  : > "$MAIN/implementation-notes.md"
  all="$(each_context "$MAIN")"
  [ "$(pointers "$all")" -eq 0 ] || { echo "$all"; false; }
  rm "$MAIN/implementation-notes.md"
  printf 'elsewhere\n' > "$BATS_TEST_TMPDIR/elsewhere.md"
  ln -s "$BATS_TEST_TMPDIR/elsewhere.md" "$MAIN/implementation-notes.md"
  all="$(each_context "$MAIN")"
  [ "$(pointers "$all")" -eq 0 ] || { echo "$all"; false; }
}

@test "the note is still named when the start text must be trimmed" {
  local ctx i log
  printf 'status\n' > "$MAIN/implementation-notes.md"
  for i in 1 2 3 4 5 6 7 8 9; do
    printf -- '- 2026-12-0%s [owner] %0300d\n' "$i" 0
  done > "$MAIN/decisions-log.md"
  log="$(ctx_log_path "$MAIN")"
  mkdir -p "${log%/*}"
  printf '%01500d\n' 0 > "$log"
  printf '%0800d\n' 0 > "$MAIN/.claude/audit-digest.md"
  ctx="$(context "$CLAUDE_HOOKS/session-context.sh" startup "$MAIN")"
  [[ "$ctx" == *'...[trimmed]'* ]] || { echo "$ctx"; false; }
  [ "$(pointers "$ctx")" -eq 1 ] || { echo "$ctx"; false; }
}

@test "rules allow ignoring the note and require collecting it before worktree removal" {
  local orch loops
  orch="$(tr '\n' ' ' < "$TRELLIS_ROOT/core-rules/skills/orchestrate/SKILL.md" | tr -s ' ')"
  loops="$(tr '\n' ' ' < "$TRELLIS_ROOT/core-rules/references/loops.md" | tr -s ' ')"
  [[ "$orch" != *'Do not hide it with'* ]] || { echo "contradicting .gitignore prohibition still present"; false; }
  [[ "$orch" == *'before removing a worktree'* ]] || { echo "missing worktree removal rule in orchestrate/SKILL.md"; false; }
  [[ "$loops" == *'before removing a worktree'* ]] || { echo "missing worktree removal rule in loops.md"; false; }
  grep -qF 'implementation-notes.md' "$TRELLIS_ROOT/core-rules/AGENTS.md"
}
