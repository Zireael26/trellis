#!/usr/bin/env bats
# Synthetic Codex 0.157.1 rollout SHAPES only; all fixture content is invented.
# The copied JSONL lives outside the dirty project. Chat receipt markers are
# inert: stop-verify no longer reads the transcript, so a filled current-turn
# dod-receipt in the rollout cannot satisfy the receipts gate.

load helpers

setup() {
  export HOME="$BATS_TEST_TMPDIR/home" TRELLIS_HOME="$BATS_TEST_TMPDIR/trellis"
  export GIT_AUTHOR_NAME='Synthetic Tester' GIT_AUTHOR_EMAIL='synthetic@example.invalid'
  export GIT_COMMITTER_NAME='Synthetic Tester' GIT_COMMITTER_EMAIL='synthetic@example.invalid'
  mkdir -p "$HOME"
  setup_deployed_hook
  printf 'invented code\n' > "$PROJECT_DIR/example.js"
  FIXTURE="$BATS_TEST_DIRNAME/fixtures/stop-verify-rollout-0157-synthetic.jsonl"
  TX="$BATS_TEST_TMPDIR/rollout.jsonl"
  cp "$FIXTURE" "$TX"
  # Fixture manifests are git-excluded so they are not themselves changed files.
  printf '{"name":"unrunnable-fx","scripts":{"test":"node -e \\"process.exit(0)\\""},"devDependencies":{"left-pad":"1.3.0"}}\n' > "$PROJECT_DIR/package.json"
  printf 'package.json\n.eslintrc.json\n' >> "$PROJECT_DIR/.git/info/exclude"
}

stop_input() {
  jq -nc --arg cwd "$PROJECT_DIR" --arg tx "$TX" '{
    cwd: $cwd, hook_event_name: "Stop", last_assistant_message: null,
    model: "synthetic", permission_mode: "default", session_id: "synthetic",
    stop_hook_active: false, transcript_path: $tx, turn_id: "synthetic-turn-2"
  }'
}

assert_block_reason() {
  [ "$status" -eq 0 ]
  printf '%s' "$output" | jq -e --arg prefix "$1" '
    type == "object" and (keys == ["decision", "reason"])
    and .decision == "block" and (.reason | type == "string" and startswith($prefix))
  ' >/dev/null
}

@test "rollout: a filled current-turn receipt marker no longer satisfies the gate" {
  jq -e 'select(.type == "response_item" and .payload.id == "synthetic-assistant-2")
    | .payload.content[0].text | contains("<!-- dod-receipt") and contains("<!-- follow-ups: none -->")' "$TX" >/dev/null
  # ESLint config with declared dependencies and no node_modules cannot run at
  # Stop ("dependencies not installed"), so the gate blocks despite the marker.
  printf '{}\n' > "$PROJECT_DIR/.eslintrc.json"
  run bash "$HOOK" <<<"$(stop_input)"
  assert_block_reason 'receipts:'
  printf '%s' "$output" | jq -e '.reason | contains("dependencies not installed")' >/dev/null
  [ ! -e "$PROJECT_DIR/.git/trellis-local/last-verified.json" ]
}

@test "rollout: a filled current-turn receipt marker does not turn deferred tests into a verified receipt" {
  jq -e 'select(.type == "response_item" and .payload.id == "synthetic-assistant-2")
    | .payload.content[0].text | contains("<!-- dod-receipt") and contains("<!-- follow-ups: none -->")' "$TX" >/dev/null
  # Option A: with only a package test script (no unrunnable Stop check), Stop
  # passes with an unverified deferral advisory and never records a pass receipt.
  run bash "$HOOK" <<<"$(stop_input)"
  [ "$status" -eq 0 ]
  printf '%s' "$output" | jq -se 'length == 1 and (.[0] | keys == ["systemMessage"]
    and (.systemMessage | contains("tests deferred to the push gate, not run at Stop: package test script."))
    and (.systemMessage | contains("receipt recorded as unverified (deferred to the push gate)")))' >/dev/null || { echo "$output"; false; }
  jq -e '.checks_run == 0 and .unverified == "deferred to the push gate" and .deferred == ["package test script"] and .harness == "codex"' \
    "$PROJECT_DIR/.git/trellis-local/last-verified.json" >/dev/null || { cat "$PROJECT_DIR/.git/trellis-local/last-verified.json"; false; }
}
