#!/usr/bin/env bats
# Shared reset/escalation rules live in the Claude-tree fail-counter suite.
# These cases pin Codex-family state locations and payload independence.
load helpers

setup() {
  export HOME="$BATS_TEST_TMPDIR/home" TRELLIS_HOME="$BATS_TEST_TMPDIR/trellis"
  mkdir -p "$HOME"
  setup_deployed_hook
  printf 'const sum = (a, b) => a + b;\n' > "$PROJECT_DIR/app.js"
  # Exclude check-fixture scaffolding so it never joins the hashed file set.
  printf 'package.json\n.eslintrc.json\nbiome.json\nnode_modules/\n' >> "$PROJECT_DIR/.git/info/exclude"
}

stop_input() {
  jq -nc --arg msg "$1" --arg tx "$2" '{last_assistant_message:$msg,transcript_path:$tx}'
}

assert_state() {
  local harness="$1" state="$PROJECT_DIR/$2/.fail-counter" tx_a="$BATS_TEST_TMPDIR/a.jsonl" tx_b="$BATS_TEST_TMPDIR/b.jsonl"
  printf '%s\n' '{"role":"user","content":"Request A"}' '{"role":"assistant","content":"Done A"}' > "$tx_a"
  printf '%s\n' '{"role":"user","content":"Request B"}' '{"role":"assistant","content":"Done B"}' > "$tx_b"
  # Option A: a test script alone is deferred to the push gate, so Stop passes
  # with an unverified deferred receipt and does not write a failure counter.
  printf '{"name":"deferred-fx","scripts":{"test":"node -e \\"process.exit(0)\\""},"devDependencies":{"left-pad":"1.3.0"}}\n' > "$PROJECT_DIR/package.json"
  seed_last_verified
  run env TRELLIS_HARNESS="$harness" bash "$HOOK" <<<"$(stop_input 'Result 0' "$tx_a")"
  [ "$status" -eq 0 ] && [ ! -e "$state" ] || false
  printf '%s' "$output" | jq -e 'keys == ["systemMessage"] and (.systemMessage | contains("deferred to the push gate"))' >/dev/null
  jq -e '.checks_run == 0 and .unverified == "deferred to the push gate" and .deferred == ["package test script"]' \
    "$PROJECT_DIR/.git/trellis-local/last-verified.json" >/dev/null
  # Adding an ESLint config with no node_modules makes lint unrunnable
  # ("dependencies not installed"), so Stop blocks as receipts and records the
  # counter. The code changes too: the deferred record covers the tree before.
  printf '{}\n' > "$PROJECT_DIR/.eslintrc.json"
  printf '// edited\n' >> "$PROJECT_DIR/app.js"
  run env TRELLIS_HARNESS="$harness" bash "$HOOK" <<<"$(stop_input 'Result A' "$tx_a")"
  [ "$status" -eq 0 ] && [ -f "$state" ] || false
  printf '%s' "$output" | jq -e '.decision == "block" and (.reason | startswith("receipts:")) and (.reason | contains("dependencies not installed")) and (.reason | contains("re-read top-down") | not)' >/dev/null
  # The unignored counter file and changed payload must not change the hash:
  # the second block on the same set escapes, stamped unverified (B-ESC).
  run env TRELLIS_HARNESS="$harness" bash "$HOOK" <<<"$(stop_input 'Result B' "$tx_b")"
  [ "$status" -eq 0 ] && [ -f "$state" ] || false
  printf '%s' "$output" | jq -e '(has("decision") | not) and (.systemMessage | startswith("receipts:") and contains("escaped after 2 blocks on the same files"))' >/dev/null \
    || { echo "$output"; false; }
  jq -e --arg h "$harness" '.unverified == "escaped after 2 blocks" and .harness == $h and .tree_clean == false and (.block_reason | startswith("receipts:"))' \
    "$PROJECT_DIR/.git/trellis-local/last-verified.json" >/dev/null
  # Checks that run and pass (Biome shim, no test script) on a changed tree
  # record the receipt; the pass clears the counter.
  rm -f "$PROJECT_DIR/.eslintrc.json"
  printf '// edited again\n' >> "$PROJECT_DIR/app.js"
  mkdir -p "$PROJECT_DIR/node_modules/.bin"
  printf '{"name":"passing-fx"}\n' > "$PROJECT_DIR/package.json"
  printf '{}\n' > "$PROJECT_DIR/biome.json"
  printf '#!/bin/sh\nexit 0\n' > "$PROJECT_DIR/node_modules/.bin/biome"
  chmod +x "$PROJECT_DIR/node_modules/.bin/biome"
  run env TRELLIS_HARNESS="$harness" bash "$HOOK" <<<"$(stop_input 'Result C' "$tx_b")"
  [ "$status" -eq 0 ] && [ -z "$output" ] && [ ! -e "$state" ] || false
}

@test "Codex Stop stores a Git-only failure counter under .codex" { assert_state codex .codex; }
@test "antigravity Stop stores a Git-only failure counter under .agents" { assert_state antigravity .agents; }
