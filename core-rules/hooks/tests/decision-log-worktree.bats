#!/usr/bin/env bats
# Session start reads the main checkout's decisions-log.md only. The rule must
# send an entry there, or a ruling given in a linked worktree is lost with it.

load helpers

setup() {
  export TRELLIS_HOME="$BATS_TEST_TMPDIR/trellis-home"
  TRELLIS_ROOT="$(cd "$HOOKS_DIR/../.." && pwd -P)"
  export TRELLIS_ROOT
  MAIN="$(cd "$BATS_TEST_TMPDIR" && pwd -P)/project"
  LANE="${MAIN%/project}/lane"
  mkdir -p "$MAIN"
  git -C "$MAIN" init -q
  git -C "$MAIN" config user.name Test
  git -C "$MAIN" config user.email test@example.invalid
  printf -- '- 2026-10-01T00:00Z [owner] Old ruling. Reasoning: base.\n' > "$MAIN/decisions-log.md"
  git -C "$MAIN" add decisions-log.md
  git -C "$MAIN" commit -q -m init
  git -C "$MAIN" worktree add -q "$LANE" -b lane
}

# started <hooks dir> <checkout>: the text session start gives there
started() {
  printf '{"source":"startup"}' \
    | (cd "$2" && CLAUDE_PROJECT_DIR="$2" CODEX_PROJECT_DIR="$2" bash "$1/session-context.sh") \
    | jq -r '.hookSpecificOutput.additionalContext // ""'
}

@test "the rule sends every entry to the log that session start reads" {
  local rule
  rule="$(sed -n '/^## Decision log/,/^## Preset/p' "$TRELLIS_ROOT/core-rules/autonomy.md")"
  [[ "$rule" == *"at the end of the main checkout's file"* ]] || { echo "$rule"; false; }
  [[ "$rule" != *'in the change it belongs to'* ]] || { echo "$rule"; false; }
}

@test "the always-loaded root names the main checkout's log" {
  local line
  line="$(grep -F 'decisions-log.md' "$TRELLIS_ROOT/core-rules/AGENTS.md")"
  [[ "$line" == *'`decisions-log.md` in the main checkout'* ]] || { echo "$line"; false; }
}

@test "a lasting choice that no commit, spec, ADR or PR will hold goes in the log everywhere" {
  local rule unattended carveout review kind
  rule="$(sed -n '/^## Decision log/,/^## Preset/p' "$TRELLIS_ROOT/core-rules/autonomy.md")"
  for kind in '`owner`' '`exception`' '`action`' '`rejected`' '`choice`'; do
    grep -qF -- "- $kind:" <<< "$rule" || { echo "missing bullet $kind in autonomy.md"; false; }
  done
  [[ "$rule" == *'log it here as `choice` only when none of these will hold it'* ]] || { echo "$rule"; false; }
  run grep -F 'four kinds' "$TRELLIS_ROOT/core-rules/autonomy.md"
  [ "$status" -ne 0 ] || { echo "stale four kinds in autonomy.md: $output"; false; }
  grep -qF 'lasting choices no commit, spec, ADR or PR will hold' "$TRELLIS_ROOT/core-rules/AGENTS.md"
  run grep -F 'lasting choices no commit explains' "$TRELLIS_ROOT/core-rules/AGENTS.md"
  [ "$status" -ne 0 ] || { echo "stale wording in AGENTS.md: $output"; false; }
  unattended="$(sed -n '/^## Unattended runs/,/^## Reporting/p' "$TRELLIS_ROOT/core-rules/autonomy.md")"
  [[ "$unattended" == *'`choice`'* && "$unattended" == *'commit, spec, ADR or PR'* ]] || { echo "$unattended"; false; }
  carveout="$(sed -n '/^## Reversibility carve-out/,/^## Uncertainty/p' "$TRELLIS_ROOT/core-rules/autonomy.md")"
  [[ "$carveout" == *'`choice`'* && "$carveout" == *'commit, spec, ADR or PR'* ]] || { echo "$carveout"; false; }
  review="$(sed -n '/^### Decisions-log review/,/^## Stack-profile/p' "$TRELLIS_ROOT/core-rules/skills/process-gate/SKILL.md")"
  for kind in '`owner`' '`exception`' '`action`' '`rejected`' '`choice`'; do
    [[ "$review" == *"$kind"* ]] || { echo "missing $kind in process-gate review clause"; false; }
  done
  [[ "$review" == *'when none of these will hold it'* ]] || { echo "$review"; false; }
}

@test "a ruling given in a linked worktree is shown there and outlives the branch" {
  local hooks ctx
  printf -- '- 2026-12-24T10:00Z [owner] Never ship X. Reasoning: owner.\n' >> "$MAIN/decisions-log.md"
  for hooks in "$HOOKS_DIR" "$CODEX_HOOKS_DIR"; do
    ctx="$(started "$hooks" "$LANE")"
    [[ "$ctx" == *'Never ship X.'* ]] || { echo "$ctx"; false; }
  done
  git -C "$MAIN" worktree remove "$LANE"
  git -C "$MAIN" branch -q -D lane
  for hooks in "$HOOKS_DIR" "$CODEX_HOOKS_DIR"; do
    ctx="$(started "$hooks" "$MAIN")"
    [[ "$ctx" == *'Never ship X.'* ]] || { echo "$ctx"; false; }
  done
}
