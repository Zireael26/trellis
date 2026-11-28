#!/usr/bin/env bats
# Deployed Codex Stop adapter: envelope aliases, nullable fields, todo location
# and output schema. Shared gate policy is covered in the Claude-tree suites;
# response_item transcript coverage lives in stop-verify-rollout.bats.
load helpers

setup() {
  export HOME="$BATS_TEST_TMPDIR/home" TRELLIS_HOME="$BATS_TEST_TMPDIR/trellis"
  mkdir -p "$HOME"
  setup_deployed_hook
  printf 'function add(a, b) { return a + b; }\n' > "$PROJECT_DIR/app.js"
  RECEIPT='<!-- dod-receipt cmd="npm test" exit=0 diff="+1/-0 (1 files)" -->'
}

stop_input() {
  jq -nc --arg cwd "$PROJECT_DIR" --argjson lam "$1" --argjson tx "$2" '{
    cwd: $cwd, hook_event_name: "Stop", last_assistant_message: $lam,
    model: "fixture", permission_mode: "default", session_id: "sess-1",
    stop_hook_active: false, transcript_path: $tx, turn_id: "turn-1"
  }'
}

assert_block() {
  [ "$status" -eq 0 ] && printf '%s' "$output" | jq -se --arg prefix "$1" '
    length == 1 and (.[0] | keys == ["decision", "reason"] and
      .decision == "block" and (.reason | startswith($prefix)))
  ' >/dev/null
}

@test "Codex prefers its own todo file and falls back to Claude only when absent" {
  mkdir -p "$PROJECT_DIR/.codex" "$PROJECT_DIR/.claude"
  printf '%s\n' '[{"status":"pending","content":"shared project todo"}]' > "$PROJECT_DIR/.claude/todos.json"
  printf '%s\n' '[]' > "$PROJECT_DIR/.codex/todos.json"
  local input
  input="$(stop_input null null | jq --arg msg "$RECEIPT <!-- follow-ups: none -->" '.last_assistant_message = $msg')"
  run bash "$HOOK" <<<"$input"
  [ "$status" -eq 0 ] && [ -z "$output" ] || false
  rm "$PROJECT_DIR/.codex/todos.json"
  run bash "$HOOK" <<<"$input"
  assert_block 'TodoWrite:'
  printf '%s' "$output" | jq -e '.reason | contains("shared project todo")' >/dev/null
}

@test "Codex nullable Stop sources: both null advise, receiptless text blocks" {
  run bash "$HOOK" <<<"$(stop_input null null)"
  [ "$status" -eq 0 ]
  printf '%s' "$output" | jq -se 'length == 1 and (.[0] | keys == ["systemMessage"] and (.systemMessage | contains("receipts unverifiable")))' >/dev/null
  run bash "$HOOK" <<<"$(stop_input '"All done."' null)"
  assert_block 'receipts:'
}

@test "Codex receipt from last_assistant_message with null transcript uses the Stop-safe advisory" {
  local input
  input="$(stop_input null null | jq --arg msg "$RECEIPT" '.last_assistant_message = $msg')"
  run bash "$HOOK" <<<"$input"
  [ "$status" -eq 0 ]
  printf '%s' "$output" | jq -se 'length == 1 and (.[0] | keys == ["systemMessage"] and (.systemMessage | contains("follow-ups")))' >/dev/null
}

@test "Codex preserves cross-source follow-ups with the antigravity transcriptPath alias" {
  local tx="$BATS_TEST_TMPDIR/agy.jsonl" input
  printf '%s\n' '{"type":"USER_INPUT","content":"Make a change."}' \
    '{"type":"PLANNER_RESPONSE","content":"Done. <!-- follow-ups: 1 -->"}' > "$tx"
  input="$(stop_input null null | jq --arg tx "$tx" --arg msg "$RECEIPT" '.transcriptPath = $tx | .last_assistant_message = $msg')"
  run env TRELLIS_HARNESS=antigravity bash "$HOOK" <<<"$input"
  [ "$status" -eq 0 ] && [ -z "$output" ] || false
}

@test "Codex ignores non-string last_assistant_message rather than scanning embedded receipt-shaped data" {
  local tx="$BATS_TEST_TMPDIR/receiptless.jsonl" input
  printf '%s\n' '{"role":"user","content":"Make a change."}' '{"role":"assistant","content":"Done."}' > "$tx"
  input="$(stop_input null null | jq --arg tx "$tx" --arg msg "$RECEIPT" '.transcript_path = $tx | .last_assistant_message = {hidden: $msg}')"
  run bash "$HOOK" <<<"$input"
  assert_block 'receipts:'
}

@test "Codex blocks a supplied anchorless transcript even if the envelope carries a receipt" {
  local tx="$BATS_TEST_TMPDIR/anchorless.jsonl" input
  printf '%s\n' 'not-json' '{"role":"assistant","content":"Old result."}' > "$tx"
  input="$(stop_input null null | jq --arg tx "$tx" --arg msg "$RECEIPT" '.transcript_path = $tx | .last_assistant_message = $msg')"
  run bash "$HOOK" <<<"$input"
  assert_block 'transcript-unusable:'
}

@test "Codex continuationActive is a Boolean alias, not an override of explicit false" {
  mkdir -p "$PROJECT_DIR/.codex"
  printf '%s\n' '[{"status":"pending","content":"must still verify"}]' > "$PROJECT_DIR/.codex/todos.json"
  run bash "$HOOK" <<<'{"continuationActive":true}'
  [ "$status" -eq 0 ] && [ -z "$output" ] || false
  local input
  for input in '{"stop_hook_active":false,"continuationActive":true}' '{"stop_hook_active":"true"}' $'{"stop_hook_active":false}\n{"stop_hook_active":true}'; do
    run bash "$HOOK" <<<"$input"
    assert_block 'TodoWrite:'
  done
}
