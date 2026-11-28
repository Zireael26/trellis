#!/usr/bin/env bats
# Codex SessionStart adapter contract. Autonomy and decision-window policy
# tests live in core-rules/hooks/tests/session-context-autonomy.bats.

CODEX_HOOKS="$(cd "$BATS_TEST_DIRNAME/.." && pwd -P)"
SHARED_LIB="$(cd "$CODEX_HOOKS/../../hooks/lib" && pwd -P)"

setup() {
  # Exercise the mapped sibling layout, independent of any runtime policy.
  export TRELLIS_HOME="$BATS_TEST_TMPDIR/trellis-home"
  unset TRELLIS_ROOT
  PROJECT="$BATS_TEST_TMPDIR/codex project"
  OTHER="$BATS_TEST_TMPDIR/claude project"
  local mapped="$PROJECT/.codex/hooks" lib
  mkdir -p "$mapped/lib" "$OTHER"
  HOOK="$mapped/session-context.sh"
  ln -s "$CODEX_HOOKS/session-context.sh" "$HOOK"
  for lib in deps.sh autonomy.sh; do
    ln -s "$CODEX_HOOKS/lib/$lib" "$mapped/lib/$lib"
  done
  for lib in session-context-core.sh task-context.sh task-state.py verification-receipt.sh hookspath-check.sh; do
    ln -s "$SHARED_LIB/$lib" "$mapped/lib/$lib"
  done
  printf '%s\n' 'context from the Codex project' > "$PROJECT/context-log.md"
  printf '%s\n' 'context from the Claude project' > "$OTHER/context-log.md"
  export CODEX_PROJECT_DIR="$PROJECT" CLAUDE_PROJECT_DIR="$OTHER"
}

@test "mapped Codex uses its own project directory and emits the SessionStart envelope" {
  local event
  for event in '{"source":"resume"}' '{}'; do
    run bash "$HOOK" <<<"$event"
    [ "$status" -eq 0 ]
    jq -es 'length == 1 and (.[0] |
      keys == ["hookSpecificOutput"] and (.hookSpecificOutput |
        keys == ["additionalContext", "hookEventName"] and .hookEventName == "SessionStart" and
        (.additionalContext | contains("context from the Codex project") and
          (contains("context from the Claude project") | not) and endswith("\n\n"))))' <<<"$output"
  done
}

@test "mapped Codex is silent for other SessionStart sources" {
  local source
  for source in compact clear; do
    run bash "$HOOK" <<<"{\"source\":\"$source\"}"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
  done
}
