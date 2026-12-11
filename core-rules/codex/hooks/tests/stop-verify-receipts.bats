#!/usr/bin/env bats
# Deployed Codex Stop adapter: envelope aliases, nullable fields, todo location
# and output schema. Shared gate policy is covered in the Claude-tree suites.
# Chat receipt markers are inert: the receipt is what stop-verify records.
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

# A configured check that cannot run (an ESLint config with declared
# dependencies, no node_modules); the files are git-excluded so they are not
# themselves changed files. A test script alone is a deferral, which passes.
make_checks_unrunnable() {
  printf '{"name":"unrunnable-fx","scripts":{"test":"node -e \\"process.exit(0)\\""},"devDependencies":{"left-pad":"1.3.0"}}\n' > "$PROJECT_DIR/package.json"
  printf '{}\n' > "$PROJECT_DIR/.eslintrc.json"
  printf 'package.json\n.eslintrc.json\n' >> "$PROJECT_DIR/.git/info/exclude"
}

# A configured check that Stop runs and that passes (Biome, no test script,
# so nothing is deferred).
make_checks_passing() {
  mkdir -p "$PROJECT_DIR/node_modules/.bin"
  printf '{"name":"passing-fx"}\n' > "$PROJECT_DIR/package.json"
  printf '{}\n' > "$PROJECT_DIR/biome.json"
  printf '#!/bin/sh\nexit 0\n' > "$PROJECT_DIR/node_modules/.bin/biome"
  chmod +x "$PROJECT_DIR/node_modules/.bin/biome"
  printf 'node_modules/\npackage.json\nbiome.json\n' >> "$PROJECT_DIR/.git/info/exclude"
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
  make_checks_passing
  local input
  input="$(stop_input '"Done."' null)"
  run bash "$HOOK" <<<"$input"
  [ "$status" -eq 0 ] && [ -z "$output" ] || false
  rm "$PROJECT_DIR/.codex/todos.json"
  run bash "$HOOK" <<<"$input"
  assert_block 'TodoWrite:'
  printf '%s' "$output" | jq -e '.reason | contains("shared project todo")' >/dev/null
}

@test "Codex nullable Stop sources: no checks passes unverified, unrunnable checks block" {
  run bash "$HOOK" <<<"$(stop_input null null)"
  [ "$status" -eq 0 ]
  printf '%s' "$output" | jq -se 'length == 1 and (.[0] | keys == ["systemMessage"] and (.systemMessage | contains("receipt recorded as unverified")))' >/dev/null
  make_checks_unrunnable
  run bash "$HOOK" <<<"$(stop_input null null)"
  assert_block 'receipts:'
  run bash "$HOOK" <<<"$(stop_input '"All done."' null)"
  assert_block 'receipts:'
}

@test "Codex filled receipt marker in last_assistant_message no longer satisfies the gate" {
  make_checks_unrunnable
  local input
  input="$(stop_input null null | jq --arg msg "$RECEIPT <!-- follow-ups: none -->" '.last_assistant_message = $msg')"
  run bash "$HOOK" <<<"$input"
  assert_block 'receipts:'
  printf '%s' "$output" | jq -e '.reason | contains("dependencies not installed")' >/dev/null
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

@test "Codex deferred tests pass with a systemMessage naming them and record an unverified deferred receipt" {
  mkdir -p "$PROJECT_DIR/node_modules"
  printf '{"name":"deferred-fx","scripts":{"test":"node -e \\"process.exit(0)\\""}}\n' > "$PROJECT_DIR/package.json"
  printf 'node_modules/\npackage.json\n' >> "$PROJECT_DIR/.git/info/exclude"
  run bash "$HOOK" <<<"$(stop_input '"Done."' null)"
  [ "$status" -eq 0 ]
  printf '%s' "$output" | jq -se 'length == 1 and (.[0] | keys == ["systemMessage"]
    and (.systemMessage | contains("tests deferred to the push gate, not run at Stop: package test script."))
    and (.systemMessage | contains("receipt recorded as unverified (deferred to the push gate)")))' >/dev/null || { echo "$output"; false; }
  jq -e '.checks_run == 0 and .unverified == "deferred to the push gate" and .deferred == ["package test script"] and .harness == "codex"' \
    "$PROJECT_DIR/.git/trellis-local/last-verified.json" >/dev/null || { cat "$PROJECT_DIR/.git/trellis-local/last-verified.json"; false; }
}

@test "Codex uninspectable pytest file listing blocks as unavailable" {
  local shim="$BATS_TEST_TMPDIR/git-ls-fail" real_git
  real_git="$(command -v git)"
  mkdir -p "$shim"
  cat > "$shim/git" <<EOF
#!/bin/sh
case " \$* " in
  *" ls-files "*"test_*.py"*) exit 128 ;;
esac
exec '$real_git' "\$@"
EOF
  chmod +x "$shim/git"
  run env PATH="$shim:$PATH" bash "$HOOK" <<<"$(stop_input '"Done."' null)"
  assert_block 'receipts:'
  printf '%s' "$output" | jq -e '.reason | contains("pytest (test files could not be listed)")' >/dev/null || { echo "$output"; false; }
  [ ! -e "$PROJECT_DIR/.git/trellis-local/last-verified.json" ]
}

@test "Codex untracked fail-counter from a prior block keeps tree_clean true on a clean commit" {
  mkdir -p "$PROJECT_DIR/.codex" "$PROJECT_DIR/node_modules"
  printf '{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"x/turn-baseline.sh"}]}]}}\n' \
    > "$PROJECT_DIR/.codex/hooks.json"
  printf '{"name":"deferred-fx","scripts":{"test":"node -e \\"process.exit(0)\\""}}\n' > "$PROJECT_DIR/package.json"
  printf '/.codex/hooks.json\nnode_modules/\npackage.json\n' >> "$PROJECT_DIR/.git/info/exclude"
  git -C "$PROJECT_DIR" add app.js
  git -C "$PROJECT_DIR" -c user.name='Trellis CI' -c user.email=ci-bats@trellis.test commit -qm code
  # Stop 1 blocks on an open todo and writes an untracked .codex/.fail-counter.
  printf '[{"status":"pending","content":"finish task"}]\n' > "$PROJECT_DIR/.codex/todos.json"
  run bash "$HOOK" <<<"$(stop_input '"Done."' null)"
  assert_block 'TodoWrite:'
  [ -f "$PROJECT_DIR/.codex/.fail-counter" ]
  # Remove the todo: clean committed tree must record tree_clean == true.
  rm -f "$PROJECT_DIR/.codex/todos.json"
  run bash "$HOOK" <<<"$(stop_input '"Done."' null)"
  [ "$status" -eq 0 ]
  [ ! -e "$PROJECT_DIR/.codex/.fail-counter" ]
  jq -e '.checks_run == 0 and .unverified == "deferred to the push gate" and .tree_clean == true and .harness == "codex"' \
    "$PROJECT_DIR/.git/trellis-local/last-verified.json" >/dev/null || { cat "$PROJECT_DIR/.git/trellis-local/last-verified.json"; false; }
}
