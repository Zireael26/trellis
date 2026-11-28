#!/usr/bin/env bats
# Codex Stop envelopes, transcript format, and harness-specific arming.
# Shared decision-entry grammar and autonomy policy: ../../../hooks/tests/decision-receipt.bats.

load helpers

setup() {
  export TRELLIS_ROOT="$(cd "$BATS_TEST_DIRNAME/../../../.." && pwd -P)"
  local deploy="$BATS_TEST_TMPDIR/deploy/.codex/hooks"
  mkdir -p "$deploy/lib"
  cp "$BATS_TEST_DIRNAME/../decision-receipt.sh" "$deploy/decision-receipt.sh"
  cp "$BATS_TEST_DIRNAME/../lib/deps.sh" "$deploy/lib/deps.sh"
  cp "$BATS_TEST_DIRNAME/../lib/deps-heavy.sh" "$deploy/lib/deps-heavy.sh"
  cp "$BATS_TEST_DIRNAME/../lib/autonomy.sh" "$deploy/lib/autonomy.sh"
  cp "$(_claude_core_lib_dir)/decision-receipt-"*.sh "$deploy/lib/"
  HOOK="$deploy/decision-receipt.sh"

  PROJECT_DIR="$BATS_TEST_TMPDIR/project"
  mkdir -p "$PROJECT_DIR"
  git -C "$PROJECT_DIR" init -q
  git -C "$PROJECT_DIR" commit --allow-empty -q -m init
  export CODEX_PROJECT_DIR="$PROJECT_DIR"
  unset CLAUDE_PROJECT_DIR

  TODAY="$(date -u '+%Y-%m-%d')"
  VALID_ENTRY="- ${TODAY}T12:34:56Z [L4] [scope] Keep the validator forward-only. Reasoning: Legacy entries remain immutable. Alternatives considered: Rewriting history."
  printf '{"autonomy":4}\n' >"$PROJECT_DIR/.trellis.config.json"
  printf '# Decisions log\n\n%s\n' "$VALID_ENTRY" >"$PROJECT_DIR/decisions-log.md"
  git -C "$PROJECT_DIR" add .trellis.config.json decisions-log.md
  git -C "$PROJECT_DIR" commit -q -m fixture
}

make_dirty_code() {
  printf 'changed\n' >"$PROJECT_DIR/app.js"
}

message_with_entry() {
  printf 'Done.\n\n## Decisions made (L%s)\n\n%s\n\n## Follow-ups\n\nNone.\n' "$1" "$2"
}

make_envelope() {
  local message="$1" transcript="${2:-}" active="${3:-false}"
  jq -nc --arg message "$message" --arg transcript "$transcript" --argjson active "$active" \
    '{hook_event_name:"Stop", stop_hook_active:$active, last_assistant_message:$message, transcript_path:(if ($transcript | length) > 0 then $transcript else null end)}'
}

write_transcript() {
  local message="$1" prior="${2:-old turn}" path="$BATS_TEST_TMPDIR/transcript.jsonl"
  jq -nc --arg content "$prior" '{type:"response_item",payload:{type:"message",role:"assistant",content:[{type:"output_text",text:$content}]}}' >"$path"
  jq -nc --arg content "current request" '{type:"response_item",payload:{type:"message",role:"user",content:[{type:"input_text",text:$content}]}}' >>"$path"
  jq -nc --arg content "$message" '{type:"response_item",payload:{type:"message",role:"assistant",content:[{type:"output_text",text:$content}]}}' >>"$path"
  printf '%s' "$path"
}

run_preserving_log() {
  local envelope="$1" before after
  before="$(shasum -a 256 "$PROJECT_DIR/decisions-log.md" | cut -d' ' -f1)"
  run bash "$HOOK" <<<"$envelope"
  after="$(shasum -a 256 "$PROJECT_DIR/decisions-log.md" | cut -d' ' -f1)"
  [ "$after" = "$before" ]
}

assert_block() {
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | jq -e '.decision == "block" and (.reason | startswith("decision-receipt:"))' >/dev/null
}

@test "T27: non-Boolean stop_hook_active takes the strict-parser failure path" {
  local active
  # Even a valid read-only L1 turn cannot turn malformed input into a pass.
  printf '{"autonomy":1}\n' > "$PROJECT_DIR/.trellis.json"
  for active in '"true"' '"false"' 'null' '1' '[]' '{}' '"true\\u0000\\n"'; do
    run_preserving_log "$(make_envelope 'Read only.' '' "$active")"
    assert_block
    [[ "$output" == *stop_hook_active*Boolean* ]] || false
  done
  run_preserving_log "$(make_envelope 'Read only.' '' true)"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "transcript supplies the current receipt when final message is absent" {
  make_dirty_code
  local transcript
  transcript="$(write_transcript "$(message_with_entry 4 "$VALID_ENTRY")")"
  run_preserving_log "$(make_envelope "" "$transcript")"
  [ "$status" -eq 0 ]
}

@test "prior-turn receipt does not contaminate a receiptless current transcript turn" {
  make_dirty_code
  local transcript
  transcript="$(write_transcript "Current answer without a decision block." "$(message_with_entry 5 "- ${TODAY}T11:00:00Z [L5] [scope] Prior wrong level. Reasoning: Test scoping. Alternatives considered: L4.")")"
  run_preserving_log "$(make_envelope "" "$transcript")"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "prior conflicting block does not contaminate a valid current transcript turn" {
  make_dirty_code
  local prior transcript
  prior="$(message_with_entry 5 "- ${TODAY}T11:00:00Z [L5] [scope] Conflict with the current level. Reasoning: Exercise turn scoping. Alternatives considered: L4.")"
  transcript="$(write_transcript "$(message_with_entry 4 "$VALID_ENTRY")" "$prior")"
  run_preserving_log "$(make_envelope "" "$transcript")"
  [ "$status" -eq 0 ]
}

@test "Codex continuation alias short-circuits before validation unless the primary key is present" {
  printf '%s\n' '{"autonomy":' > "$PROJECT_DIR/.trellis.json"
  run_preserving_log '{"continuationActive":true}'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  run_preserving_log '{"stop_hook_active":false,"continuationActive":true}'
  assert_block
  [[ "$output" == *malformed* ]] || false
}

@test "clean read-only turn skips decision validation" {
  local sid="clean-readonly-codex-1"
  export TRELLIS_HOME="$BATS_TEST_TMPDIR/trellis-home"
  mkdir -p "$TRELLIS_HOME"
  . "$BATS_TEST_DIRNAME/../lib/deps.sh"
  _se_turn_baseline_publish "$PROJECT_DIR" codex "$sid"
  _se_turn_baseline_publish "$PROJECT_DIR" claude "$sid"
  local env="$(jq -nc --arg m 'Read-only answer.' --arg sid "$sid" '{hook_event_name:"Stop", stop_hook_active:false, last_assistant_message:$m, transcript_path:null, session_id:$sid}')"
  run_preserving_log "$env"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

make_envelope_sid() {
  local message="$1" sid="$2" transcript="${3:-}"
  jq -nc --arg message "$message" --arg sid "$sid" --arg transcript "$transcript" \
    '{hook_event_name:"Stop", stop_hook_active:false, last_assistant_message:$message, transcript_path:(if ($transcript | length) > 0 then $transcript else null end), session_id:$sid}'
}

publish_baseline_codex() {
  local sid="$1"
  export TRELLIS_HOME="$BATS_TEST_TMPDIR/trellis-home"
  mkdir -p "$TRELLIS_HOME" "$PROJECT_DIR/.claude" "$PROJECT_DIR/.codex"
  printf '{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"turn-baseline.sh"}]}]}}\n' > "$PROJECT_DIR/.claude/settings.local.json"
  printf '/.claude/settings.local.json\n' >> "$PROJECT_DIR/.git/info/exclude"
  printf '{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"turn-baseline.sh"}]}]}}\n' > "$PROJECT_DIR/.codex/hooks.json"
  printf '/.codex/hooks.json\n' >> "$PROJECT_DIR/.git/info/exclude"
  # shellcheck disable=SC1090
  . "$BATS_TEST_DIRNAME/../lib/deps.sh"
  _se_turn_baseline_publish "$PROJECT_DIR" codex "$sid"
  _se_turn_baseline_publish "$PROJECT_DIR" claude "$sid"
}

@test "codex deps publish and carry write turn-start copies" {
  local sid="sweep-fx1-turnstart-codex-1"
  export TRELLIS_HOME="$BATS_TEST_TMPDIR/trellis-home-turnstart"
  mkdir -p "$TRELLIS_HOME"
  # shellcheck disable=SC1090
  . "$BATS_TEST_DIRNAME/../lib/deps.sh"
  _se_turn_baseline_publish "$PROJECT_DIR" codex "$sid"
  local key sdir
  key=$(_se_state_key "" "$sid")
  sdir=$(_se_turn_state_dir "$PROJECT_DIR")
  [ -f "$sdir/turn-start.codex.$key" ]
  grep -q "^trellis-turn-baseline v2 " "$sdir/turn-start.codex.$key"
  _se_turn_carry_write "$sdir" "codex.$key" "$PROJECT_DIR"
  [ -f "$sdir/turn-start.codex.$key" ]
  grep -q "^trellis-turn-carry v2 " "$sdir/turn-start.codex.$key"
}

assert_codex_block() {
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | jq -e '.decision == "block"' >/dev/null
}

@test "sweep-fx1: commit-then-Stop runs gate even with clean tree" {
  local sid="sweep-fx1-commit-codex-1"
  publish_baseline_codex "$sid"
  git -C "$PROJECT_DIR" commit --allow-empty -q -m "work committed this turn"
  run bash "$HOOK" <<<"$(make_envelope_sid "$(message_with_entry 5 "- ${TODAY}T13:00:00Z [L5] [scope] Wrong level. Reasoning: Test commit. Alternatives considered: L4.")" "$sid")"
  assert_codex_block
}

@test "sweep-fx1: truly idle turn with matching baseline skips" {
  local sid="sweep-fx1-idle-codex-1"
  publish_baseline_codex "$sid"
  run bash "$HOOK" <<<"$(make_envelope_sid "$(message_with_entry 5 "- ${TODAY}T13:00:00Z [L5] [scope] Wrong level. Reasoning: Test idle. Alternatives considered: L4.")" "$sid")"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "sweep-fx1: missing baseline runs gate fail-closed" {
  local sid="sweep-fx1-missing-codex-1"
  export TRELLIS_HOME="$BATS_TEST_TMPDIR/trellis-home-missing"
  mkdir -p "$TRELLIS_HOME" "$PROJECT_DIR/.claude" "$PROJECT_DIR/.codex"
  printf '{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"turn-baseline.sh"}]}]}}\n' > "$PROJECT_DIR/.claude/settings.local.json"
  printf '/.claude/settings.local.json\n' >> "$PROJECT_DIR/.git/info/exclude"
  printf '{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"turn-baseline.sh"}]}]}}\n' > "$PROJECT_DIR/.codex/hooks.json"
  printf '/.codex/hooks.json\n' >> "$PROJECT_DIR/.git/info/exclude"
  run bash "$HOOK" <<<"$(make_envelope_sid "$(message_with_entry 5 "- ${TODAY}T13:00:00Z [L5] [scope] Wrong level. Reasoning: Test missing. Alternatives considered: L4.")" "$sid")"
  assert_codex_block
}

@test "sweep-fx1-M4: unknown poison line always runs the gate" {
  local sid="sweep-fx1-unknown-codex-1"
  publish_baseline_codex "$sid"
  local key sdir
  key=$(_se_state_key "" "$sid")
  sdir=$(_se_turn_state_dir "$PROJECT_DIR")
  printf 'trellis-turn-baseline v2 unknown\n' >> "$sdir/turn-start.claude.$key"
  printf 'trellis-turn-baseline v2 unknown\n' >> "$sdir/turn-start.codex.$key"
  run bash "$HOOK" <<<"$(make_envelope_sid "$(message_with_entry 5 "- ${TODAY}T13:00:00Z [L5] [scope] Wrong level. Reasoning: Test poison. Alternatives considered: L4.")" "$sid")"
  assert_codex_block
}

@test "sweep-fx1-H3-concurrent: stop-verify deleting baseline does not block idle decision" {
  local sid="sweep-fx1-concurrent-codex-1"
  publish_baseline_codex "$sid"
  local tx="$BATS_TEST_TMPDIR/big-transcript-codex.jsonl"
  # The generator runs isolated: a sitecustomize planted on PYTHONPATH never runs.
  local planted="$BATS_TEST_TMPDIR/planted-py"
  mkdir -p "$planted"
  printf 'open("%s", "w").close()\n' "$BATS_TEST_TMPDIR/planted-ran" > "$planted/sitecustomize.py"
  PYTHONPATH="$planted" python3 -I -c "print('{\"type\":\"response_item\",\"payload\":{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"x\"}]}}')" > "$tx"
  PYTHONPATH="$planted" python3 -I -c "for i in range(2000): print('{\"type\":\"response_item\",\"payload\":{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"' + 'y'*40 + '\"}]}}')" >> "$tx"
  [ ! -e "$BATS_TEST_TMPDIR/planted-ran" ]
  local stop_hook="$BATS_TEST_DIRNAME/../stop-verify.sh"
  local stop_input
  stop_input=$(jq -nc --arg sid "$sid" --arg tx "$tx" '{hook_event_name:"Stop", stop_hook_active:false, session_id:$sid, transcript_path:$tx, last_assistant_message:"Read-only answer."}')
  printf '%s' "$stop_input" | bash "$stop_hook" >/dev/null 2>&1 &
  local stop_pid=$!
  run bash "$HOOK" <<<"$(make_envelope_sid 'Read-only answer.' "$sid")"
  wait "$stop_pid" || true
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "sweep-fx1-L12: unarmed project keeps old dirty trigger" {
  local sid="sweep-fx1-unarmed-codex-1"
  export TRELLIS_HOME="$BATS_TEST_TMPDIR/trellis-home-unarmed-codex"
  mkdir -p "$TRELLIS_HOME"
  run bash "$HOOK" <<<"$(make_envelope_sid 'Read-only answer.' "$sid")"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

# R2-H1: the real prompt and Stop hooks, armed and published only for the
# running harness.
arm_running_harness() {
  export TRELLIS_HOME="$BATS_TEST_TMPDIR/trellis-home"
  mkdir -p "$TRELLIS_HOME" "$PROJECT_DIR/.codex"
  printf '{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"turn-baseline.sh"}]}]}}\n' > "$PROJECT_DIR/.codex/hooks.json"
  printf '/.codex/hooks.json\n' >> "$PROJECT_DIR/.git/info/exclude"
  # shellcheck disable=SC1090
  . "$BATS_TEST_DIRNAME/../lib/deps.sh"
}

prompt_turn() {
  jq -nc --arg sid "$1" --arg cwd "$PROJECT_DIR" '{hook_event_name:"UserPromptSubmit", session_id:$sid, cwd:$cwd, prompt:"hi"}' \
    | (cd "$PROJECT_DIR" && TRELLIS_ROOT="$BATS_TEST_DIRNAME/../../../.." bash "$BATS_TEST_DIRNAME/../turn-baseline.sh")
}

stop_verify_turn() {
  make_envelope_sid 'Read-only answer.' "$1" | (cd "$PROJECT_DIR" && bash "$BATS_TEST_DIRNAME/../stop-verify.sh") >/dev/null 2>&1
}

# Hold stop-verify inside its run, after it has consumed the baseline and its
# nonces and before its exit carry: the window a parallel decision-receipt sees.
stop_verify_paused() {
  local sid="$1" key sdir shim="$BATS_TEST_TMPDIR/shim" i=0
  key=$(_se_state_key "" "$sid")
  sdir=$(_se_turn_state_dir "$PROJECT_DIR")
  mkdir -p "$shim"
  cat > "$shim/git" <<SHIM
#!/bin/bash
if [ ! -e "$sdir/codex.$key" ] && [ ! -e "$BATS_TEST_TMPDIR/paused" ]; then
  : > "$BATS_TEST_TMPDIR/paused"
  i=0; while [ ! -e "$BATS_TEST_TMPDIR/resume" ] && [ \$i -lt 400 ]; do sleep 0.05; i=\$((i+1)); done
fi
exec "$(command -v git)" "\$@"
SHIM
  chmod +x "$shim/git"
  make_envelope_sid 'Read-only answer.' "$sid" \
    | (cd "$PROJECT_DIR" && PATH="$shim:$PATH" bash "$BATS_TEST_DIRNAME/../stop-verify.sh") >/dev/null 2>&1 &
  STOP_PID=$!
  while [ ! -e "$BATS_TEST_TMPDIR/paused" ] && [ "$i" -lt 400 ]; do sleep 0.05; i=$((i + 1)); done
  [ -e "$BATS_TEST_TMPDIR/paused" ]
  [ ! -e "$sdir/codex.$key" ]
}

resume_stop_verify() {
  : > "$BATS_TEST_TMPDIR/resume"
  wait "$STOP_PID" || true
  rm -f "$BATS_TEST_TMPDIR/paused" "$BATS_TEST_TMPDIR/resume"
}

@test "sweep-fx1-R2-H1: stop-verify then decision-receipt on an idle turn skips" {
  local sid="sweep-fx1-r2-stop-first-codex"
  arm_running_harness
  prompt_turn "$sid"
  stop_verify_paused "$sid"
  run bash "$HOOK" <<<"$(make_envelope_sid 'Read-only answer.' "$sid")"
  resume_stop_verify
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  grep -q '^trellis-turn-carry v2 ' "$(_se_turn_state_dir "$PROJECT_DIR")/codex.$(_se_state_key "" "$sid")"
  run bash "$HOOK" <<<"$(make_envelope_sid 'Read-only answer.' "$sid")"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "sweep-fx1-R2-H1: second idle turn skips" {
  local sid="sweep-fx1-r2-second-turn-codex"
  arm_running_harness
  prompt_turn "$sid"
  run bash "$HOOK" <<<"$(make_envelope_sid 'Read-only answer.' "$sid")"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  stop_verify_turn "$sid"
  grep -q '^trellis-turn-carry v2 ' "$(_se_turn_state_dir "$PROJECT_DIR")/codex.$(_se_state_key "" "$sid")"
  prompt_turn "$sid"
  run bash "$HOOK" <<<"$(make_envelope_sid 'Read-only answer.' "$sid")"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  stop_verify_paused "$sid"
  run bash "$HOOK" <<<"$(make_envelope_sid 'Read-only answer.' "$sid")"
  resume_stop_verify
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "sweep-fx1-R2-H1: an earlier turn's start HEAD does not excuse a later turn's reset" {
  local sid="sweep-fx1-r2-reset-codex"
  arm_running_harness
  prompt_turn "$sid"
  stop_verify_turn "$sid"
  git -C "$PROJECT_DIR" commit --allow-empty -q -m "operator commit between turns"
  prompt_turn "$sid"
  # The turn moves HEAD back to where the first turn started; the tree is clean.
  git -C "$PROJECT_DIR" reset -q --hard HEAD~1
  run bash "$HOOK" <<<"$(make_envelope_sid "$(message_with_entry 5 "- ${TODAY}T13:00:00Z [L5] [scope] Wrong level. Reasoning: Test reset. Alternatives considered: L4.")" "$sid")"
  assert_codex_block
  [[ "$output" == *"does not match resolved L4"* ]] || false
}

@test "sweep-fx1-R2-L6: pi is not armed by a Claude- or Codex-armed project" {
  local sid="sweep-fx1-r2-l6-pi"
  export TRELLIS_HOME="$BATS_TEST_TMPDIR/trellis-home"
  mkdir -p "$TRELLIS_HOME" "$PROJECT_DIR/.claude" "$PROJECT_DIR/.codex"
  printf '{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"turn-baseline.sh"}]}]}}\n' > "$PROJECT_DIR/.claude/settings.local.json"
  printf '{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"turn-baseline.sh"}]}]}}\n' > "$PROJECT_DIR/.codex/hooks.json"
  printf '/.claude/settings.local.json\n/.codex/hooks.json\n' >> "$PROJECT_DIR/.git/info/exclude"
  # Pi runs no turn-baseline; a clean pi turn keeps the unarmed trigger.
  run env TRELLIS_HARNESS=pi bash "$HOOK" <<<"$(make_envelope_sid "$(message_with_entry 5 "- ${TODAY}T13:00:00Z [L5] [scope] Wrong level. Reasoning: Test pi. Alternatives considered: L4.")" "$sid")"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  # Pi still validates a dirty turn when a decision block is emitted.
  make_dirty_code
  run env TRELLIS_HARNESS=pi bash "$HOOK" <<<"$(make_envelope_sid "$(message_with_entry 5 "- ${TODAY}T13:00:00Z [L5] [scope] Wrong level. Reasoning: Test pi. Alternatives considered: L4.")" "$sid")"
  assert_codex_block
}

@test "sweep-fx1-R2-L6: a Claude-armed project does not arm the Codex hook" {
  local sid="sweep-fx1-r2-l6-claude-armed"
  export TRELLIS_HOME="$BATS_TEST_TMPDIR/trellis-home"
  mkdir -p "$TRELLIS_HOME" "$PROJECT_DIR/.claude"
  printf '{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"turn-baseline.sh"}]}]}}\n' > "$PROJECT_DIR/.claude/settings.local.json"
  printf '/.claude/settings.local.json\n' >> "$PROJECT_DIR/.git/info/exclude"
  run bash "$HOOK" <<<"$(make_envelope_sid "$(message_with_entry 5 "- ${TODAY}T13:00:00Z [L5] [scope] Wrong level. Reasoning: Test unarmed. Alternatives considered: L4.")" "$sid")"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "sweep-fx1-R2-L6: the Codex hook reads only the Codex turn-start" {
  local sid="sweep-fx1-r2-l6-own-file-codex" key sdir
  arm_running_harness
  _se_turn_baseline_publish "$PROJECT_DIR" codex "$sid"
  _se_turn_baseline_publish "$PROJECT_DIR" claude "$sid"
  key=$(_se_state_key "" "$sid")
  sdir=$(_se_turn_state_dir "$PROJECT_DIR")
  printf 'trellis-turn-baseline v2 unknown\n' >> "$sdir/turn-start.codex.$key"
  run bash "$HOOK" <<<"$(make_envelope_sid "$(message_with_entry 5 "- ${TODAY}T13:00:00Z [L5] [scope] Wrong level. Reasoning: Test own file. Alternatives considered: L4.")" "$sid")"
  assert_codex_block
}
