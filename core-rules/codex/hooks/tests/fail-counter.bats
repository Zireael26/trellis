#!/usr/bin/env bats
# Shared reset/escalation rules live in the Claude-tree fail-counter suite.
# These cases pin Codex-family state locations and payload independence.
load helpers

setup() {
  export HOME="$BATS_TEST_TMPDIR/home" TRELLIS_HOME="$BATS_TEST_TMPDIR/trellis"
  mkdir -p "$HOME"
  setup_deployed_hook
  printf 'const sum = (a, b) => a + b;\n' > "$PROJECT_DIR/app.js"
}

stop_input() {
  jq -nc --arg msg "$1" --arg tx "$2" '{last_assistant_message:$msg,transcript_path:$tx}'
}

assert_state() {
  local harness="$1" state="$PROJECT_DIR/$2/.fail-counter" tx_a="$BATS_TEST_TMPDIR/a.jsonl" tx_b="$BATS_TEST_TMPDIR/b.jsonl"
  printf '%s\n' '{"role":"user","content":"Request A"}' '{"role":"assistant","content":"Done A"}' > "$tx_a"
  printf '%s\n' '{"role":"user","content":"Request B"}' '{"role":"assistant","content":"Done B"}' > "$tx_b"
  run env TRELLIS_HARNESS="$harness" bash "$HOOK" <<<"$(stop_input 'Result A' "$tx_a")"
  [ "$status" -eq 0 ] && [ -f "$state" ] || false
  printf '%s' "$output" | jq -e '.decision == "block" and (.reason | contains("re-read top-down") | not)' >/dev/null
  # The unignored counter file and changed payload must not change the hash.
  run env TRELLIS_HARNESS="$harness" bash "$HOOK" <<<"$(stop_input 'Result B' "$tx_b")"
  [ "$status" -eq 0 ] || false
  printf '%s' "$output" | jq -e '.decision == "block" and (.reason | contains("re-read top-down"))' >/dev/null
  run env TRELLIS_HARNESS="$harness" bash "$HOOK" <<<"$(stop_input '<!-- dod-receipt cmd=true exit=0 diff=+1 --> <!-- follow-ups: none -->' "$tx_b")"
  [ "$status" -eq 0 ] && [ -z "$output" ] && [ ! -e "$state" ] || false
}

@test "Codex Stop stores a Git-only failure counter under .codex" { assert_state codex .codex; }
@test "antigravity Stop stores a Git-only failure counter under .agents" { assert_state antigravity .agents; }
