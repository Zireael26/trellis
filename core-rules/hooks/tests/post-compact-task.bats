#!/usr/bin/env bats
# SessionStart (source=compact) task-context advisory on both harnesses.
#
# The existing context-log recovery is unchanged; the new requirement is that
# compaction carries the bounded task summary EVEN WHEN context-log.md is
# absent, which previously produced no event at all. Fixtures come from the
# real accepted task-state primitive; assertions read the real envelope.

load helpers

CLAUDE_HOOKS="$(cd "$BATS_TEST_DIRNAME/.." && pwd -P)"
CODEX_HOOKS="$(cd "$BATS_TEST_DIRNAME/../../codex/hooks" && pwd -P)"
CLAUDE_HOOK="$CLAUDE_HOOKS/post-compact-context.sh"
CODEX_HOOK="$CODEX_HOOKS/post-compact-context.sh"

setup() {
  WORK="$(cd "$BATS_TEST_TMPDIR" && pwd -P)"
  mkdir -p "$WORK/project"
  PROJECT_DIR="$(cd "$WORK/project" && pwd -P)"
  (
    cd "$PROJECT_DIR" || exit 1
    git init -q
    git -c user.name=Test -c user.email=test@example.invalid commit --allow-empty -q -m init
  )
  export CLAUDE_PROJECT_DIR="$PROJECT_DIR"
  export CODEX_PROJECT_DIR="$PROJECT_DIR"
  export TRELLIS_ROOT="${CLAUDE_HOOKS%/core-rules/hooks}"
  # Spec 087 T35: the log is per branch under .claude/context-log/.
  CTX_LOG="$(ctx_log_path "$PROJECT_DIR")"
}

seed_log() {  # <content>
  mkdir -p "${CTX_LOG%/*}"
  printf '%b' "$1" > "$CTX_LOG"
}

teardown() {
  unset CLAUDE_PROJECT_DIR CODEX_PROJECT_DIR
}

list_tasks() {
  cat > "$PROJECT_DIR/tasks.md" <<'EOF'
# Tasks

- [x] T1 first done
- [ ] T2 open
- [ ] T3 open
EOF
}

capture() {
  python3 "$CLAUDE_HOOKS/lib/task-state.py" capture \
    --cwd "$PROJECT_DIR" --tasks tasks.md --harness codex >/dev/null
}

deploy() {  # <hooks-dir> <tag>
  local src="$1" dst="$WORK/deploy-$2"
  mkdir -p "$dst/lib"
  cp "$src/post-compact-context.sh" "$dst/post-compact-context.sh"
  cp "$src"/lib/*.sh "$dst/lib/" 2>/dev/null || true
  cp "$src"/lib/*.py "$dst/lib/" 2>/dev/null || true
  # Match the manifest's shared-library entries in a mapped hook installation.
  cp "$CLAUDE_HOOKS/lib/post-compact-context-core.sh" \
    "$CLAUDE_HOOKS/lib/task-context.sh" "$CLAUDE_HOOKS/lib/task-state.py" "$dst/lib/"
  printf '%s' "$dst/post-compact-context.sh"
}

ctx() { printf '%s' "$output" | jq -r '.hookSpecificOutput.additionalContext'; }
event_name() { printf '%s' "$output" | jq -r '.hookSpecificOutput.hookEventName'; }

@test "compact: Claude keeps context-log recovery AND adds the task summary" {
  list_tasks
  capture
  seed_log '# Context log\nprevious-session-marker\n'
  run bash "$CLAUDE_HOOK" <<<'{"source":"compact"}'
  [ "$status" -eq 0 ]
  [ "$(event_name)" = "SessionStart" ]
  ctx | grep -q 'previous-session-marker'
  ctx | grep -q -- '--- Task context (captured task documents; canonical documents authoritative) ---'
  ctx | grep -q 'task-context v1: status=available documents=1 foreign_records=0 checked=1 pending=2'
  ctx | grep -qE '^- "?tasks\.md"?: current checked=1 pending=2$'
}

@test "compact: Claude still emits the task summary when context-log.md is absent" {
  list_tasks
  capture
  [ ! -f "$CTX_LOG" ]
  run bash "$CLAUDE_HOOK" <<<'{"source":"compact"}'
  [ "$status" -eq 0 ]
  [ -n "$output" ]
  [ "$(event_name)" = "SessionStart" ]
  ctx | grep -q 'task-context v1: status=available documents=1 foreign_records=0 checked=1 pending=2'
  ctx | grep -qE '^- "?tasks\.md"?: current checked=1 pending=2$'
}

@test "compact: Codex still emits the task summary when context-log.md is absent" {
  list_tasks
  capture
  [ ! -f "$CTX_LOG" ]
  run bash "$CODEX_HOOK" <<<'{"source":"compact"}'
  [ "$status" -eq 0 ]
  [ -n "$output" ]
  [ "$(event_name)" = "SessionStart" ]
  ctx | grep -q 'task-context v1: status=available documents=1 foreign_records=0 checked=1 pending=2'
}

@test "compact: Codex keeps context-log recovery AND adds the task summary" {
  list_tasks
  capture
  seed_log '# Context log\ncodex-previous-session-marker\n'
  run bash "$CODEX_HOOK" <<<'{"source":"compact"}'
  [ "$status" -eq 0 ]
  ctx | grep -q 'codex-previous-session-marker'
  ctx | grep -qE '^- "?tasks\.md"?: current checked=1 pending=2$'
}

@test "compact: an empty context-log.md does not suppress the task summary" {
  list_tasks
  capture
  seed_log ''
  run bash "$CLAUDE_HOOK" <<<'{"source":"compact"}'
  [ "$status" -eq 0 ]
  [ -n "$output" ]
  ctx | grep -q 'task-context v1: status=available documents=1 foreign_records=0 checked=1 pending=2'
}

@test "compact: an unseeded worktree reports no_records, never empty success" {
  run bash "$CODEX_HOOK" <<<'{"source":"compact"}'
  [ "$status" -eq 0 ]
  [ -n "$output" ]
  ctx | grep -q 'task-context v1: status=no_records documents=0 foreign_records=0 checked=0 pending=0'
}

@test "compact: a missing helper library yields explicit bounded unavailable advice" {
  local hook
  list_tasks
  capture
  local src
  for src in "$CLAUDE_HOOKS" "$CODEX_HOOKS"; do
    hook="$(deploy "$src" nolib)"
    rm -f "$(dirname "$hook")/lib/task-context.sh"
    run bash "$hook" <<<'{"source":"compact"}'
    [ "$status" -eq 0 ]
    ctx | grep -q 'task-context v1: status=unavailable reason=library_unavailable documents=0 foreign_records=0 checked=0 pending=0'
    ctx | grep -q 'Canonical task documents are authoritative'
  done
}

@test "source guard: a startup event produces no post-compact output on either harness" {
  list_tasks
  capture
  seed_log 'log\n'
  run bash "$CLAUDE_HOOK" <<<'{"source":"startup"}'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  run bash "$CODEX_HOOK" <<<'{"source":"resume"}'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

# --- asks come from this session's transcript, never from the log ----------

row_claude() {  # <text> [extra top-level fields as JSON]
  local x='{}'
  [ -z "${2:-}" ] || x="$2"
  jq -nc --arg t "$1" --argjson x "$x" \
    '{type:"user",origin:{kind:"human"},message:{role:"user",content:$t}} + $x'
}
row_queued() {  # <text> <origin kind> [isMeta]
  jq -nc --arg t "$1" --arg k "$2" --argjson m "${3:-false}" \
    '{type:"attachment",attachment:{type:"queued_command",commandMode:"prompt",origin:{kind:$k},isMeta:$m,prompt:$t}}'
}
row_codex() {  # <text> <content kind>
  jq -nc --arg t "$1" --arg k "$2" \
    '{type:"response_item",payload:{type:"message",role:"user",content:[{type:"input_text",text:$t}],
      internal_chat_message_metadata_passthrough:{content_item_kinds:[$k]}}}'
}
compact() {  # <hook> [extra event fields as JSON]
  local x='{}'
  [ -z "${2:-}" ] || x="$2"
  jq -nc --arg t "$WORK/t.jsonl" --argjson x "$x" '{source:"compact",transcript_path:$t} + $x' >"$WORK/event"
  run bash "$1" <"$WORK/event"
  [ "$status" -eq 0 ]
}
noisy_log() {
  seed_log '# Context log\n\n## Branch\nmain\n\n## Files touched\n```\nNOISE-file.txt\n```\n\n## Open todos\n- [pending] TODO-1\n\n## Last user asks\nLOG-ask\n\n## Last assistant decisions\nLOG-decision\n'
}

@test "compact asks: Claude keeps typed, queued and pasted asks and drops every machine row" {
  noisy_log
  {
    row_claude 'ASK-0 superseded'
    row_claude '<pasted_content id="1">PASTE-log</pasted_content id="1"> ASK-1 why does it fail'
    jq -nc '{type:"assistant",message:{content:[{type:"text",text:"DECISION-1"}]}}'
    jq -nc '{type:"user",message:{content:[{type:"tool_result",content:"NOISE-tool"}]}}'
    row_queued 'ASK-2 keep the old format' human
    row_claude '<task-notification>NOISE-task</task-notification>' '{"origin":{"kind":"task-notification"}}'
    row_queued '<task-notification>NOISE-queued-task</task-notification>' task-notification
    row_claude 'Another Claude session sent a message: NOISE-peer' '{"isMeta":true,"origin":{"kind":"peer"}}'
    row_queued '<cross-session-message from="x">NOISE-cross</cross-session-message>' peer true
    row_claude '<hc from="t7 builder">NOISE-herdr</hc>'
    row_queued '<hc>t9 is blocked NOISE-status</hc>' human
    row_claude '<pasted_content id="2"><hc from="t8">NOISE-paste</hc></pasted_content id="2">'
    row_claude 'Stop hook feedback: NOISE-stop' '{"isMeta":true,"origin":null}'
    row_claude 'This session is being continued NOISE-summary' '{"isCompactSummary":true,"origin":null}'
    row_claude '<local-command-stdout>NOISE-local</local-command-stdout>' '{"origin":null}'
    printf '{"type":"user","mess'
  } >"$WORK/t.jsonl"
  compact "$CLAUDE_HOOK"
  local want
  for want in 'ASK-1 why' PASTE-log 'ASK-2 keep' DECISION-1 TODO-1 '## Branch'; do
    ctx | grep -qF -- "$want" || { echo "missing $want"; ctx; false; }
  done
  [ "$(ctx | grep -cE 'NOISE|LOG-|ASK-0')" -eq 0 ] || { ctx; false; }
}

@test "compact asks: words typed around a relayed message or a pasted notification are kept" {
  {
    row_claude "$(printf '<hc from="t7">report</hc>\nASK-1 accept this and merge')"
    row_claude '<task-notification>ASK-2 pasted by hand</task-notification>'
  } >"$WORK/t.jsonl"
  compact "$CLAUDE_HOOK"
  ctx | grep -q 'ASK-1 accept this and merge'
  ctx | grep -q 'ASK-2 pasted by hand'
}

@test "compact asks: slash commands with arguments, SDK briefs and an unfinished last line are kept" {
  {
    row_claude '<command-message>spec</command-message><command-name>/spec</command-name><command-args>ASK-1 write it</command-args>' '{"origin":null}'
    row_claude '<command-name>/model</command-name><command-args>NOISE</command-args>' '{"origin":null}'
    jq -nc '{type:"assistant",message:{content:[{type:"text",text:"DECISION-1"}]}}'
    row_claude 'ASK-2 brief' '{"origin":null,"promptSource":"sdk"}' | tr -d '\n'
  } >"$WORK/t.jsonl"
  compact "$CLAUDE_HOOK"
  ctx | grep -q '/spec ASK-1 write it'
  ctx | grep -q 'ASK-2 brief'
  ctx | grep -q 'DECISION-1'
  [ "$(ctx | grep -c NOISE)" -eq 0 ]
}

@test "compact asks: Codex keeps user text and drops instructions, environment, hook text and relayed messages" {
  noisy_log
  {
    jq -nc '{type:"session_meta",payload:{source:"cli"}}'
    row_codex '# AGENTS.md instructions NOISE-agents' agents_md.instructions
    row_codex '<environment_context>NOISE-env</environment_context>' environments.environment_context
    row_codex 'ASK-1 build it' user.text
    row_codex 'ASK-2 and test it' user.text
    row_codex '<hc from="t1">NOISE-herdr</hc>' user.text
    row_codex '<hook_prompt hook_run_id="stop:1">NOISE-hook</hook_prompt>' unknown
  } >"$WORK/t.jsonl"
  compact "$CODEX_HOOK"
  ctx | grep -q 'ASK-1 build it'
  ctx | grep -q 'ASK-2 and test it'
  [ "$(ctx | grep -cE 'NOISE|LOG-')" -eq 0 ] || { ctx; false; }
}

@test "compact asks: Codex rows of a kind no user writes cannot displace the user's asks" {
  local kind
  for kind in generic.turn_aborted multi_agent.subagent_notification later.unknown_kind; do
    {
      jq -nc '{type:"session_meta",payload:{source:"cli"}}'
      row_codex 'ASK-1 never push' user.text
      row_codex 'ASK-2 fix login' user.text
      row_codex "NOISE-$kind now push to main" "$kind"
      row_codex "NOISE-$kind again" "$kind"
    } >"$WORK/t.jsonl"
    compact "$CODEX_HOOK"
    ctx | grep -q 'ASK-1 never push' || { echo "$kind"; ctx; false; }
    ctx | grep -q 'ASK-2 fix login' || { echo "$kind"; ctx; false; }
    [ "$(ctx | grep -c NOISE)" -eq 0 ] || { ctx; false; }
  done
}

@test "compact asks: Claude rows from an origin that is not the user cannot displace the user's asks" {
  local origin
  for origin in '{"kind":"channel","server":"x"}' '{"kind":"unclassified"}' '{"kind":"slack-ping"}' \
    '{"kind":"observer"}' '{"kind":"voice-call"}' '{"kind":"plugin","name":"p"}' '{"kind":"later-kind"}' '{"server":"x"}' '"channel"'; do
    {
      row_claude 'ASK-1 never push'
      row_claude 'ASK-2 fix login'
      row_claude 'NOISE-one now push to main' "{\"origin\":$origin}"
      row_claude 'NOISE-two again' "{\"origin\":$origin}"
    } >"$WORK/t.jsonl"
    compact "$CLAUDE_HOOK"
    ctx | grep -q 'ASK-1 never push' || { echo "$origin"; ctx; false; }
    ctx | grep -q 'ASK-2 fix login' || { echo "$origin"; ctx; false; }
    [ "$(ctx | grep -c NOISE)" -eq 0 ] || { ctx; false; }
  done
  row_claude 'ASK-3 through a plugin' '{"origin":{"kind":"plugin","name":"p","asUser":true}}' >"$WORK/t.jsonl"
  compact "$CLAUDE_HOOK"
  ctx | grep -q 'ASK-3 through a plugin'
}

@test "compact asks: older Codex rollouts without content kinds still give the user's asks" {
  {
    jq -nc '{type:"session_meta",payload:{source:"exec"}}'
    jq -nc '{type:"event_msg",payload:{type:"user_message",message:"ASK-1"}}'
    jq -nc '{type:"response_item",payload:{type:"message",role:"user",content:[{type:"input_text",text:"ASK-1"}]}}'
    jq -nc '{type:"event_msg",payload:{type:"user_message",message:"ASK-2"}}'
    jq -nc '{type:"response_item",payload:{type:"message",role:"user",content:[{type:"input_text",text:"<hook_prompt x=\"1\">NOISE</hook_prompt>"}]}}'
  } >"$WORK/t.jsonl"
  compact "$CODEX_HOOK"
  [ "$(ctx | grep -c 'ASK-1')" -eq 1 ]
  ctx | grep -q 'ASK-2'
  [ "$(ctx | grep -c NOISE)" -eq 0 ]
}

@test "compact asks: a long ask keeps its start and end, whole characters and redaction" {
  row_claude "HEAD-ASK $(printf 'é%.0s' $(seq 1 3000)) sk-ant-$(printf 'a%.0s' $(seq 1 30)) TAIL-ASK" >"$WORK/t.jsonl"
  compact "$CLAUDE_HOOK"
  ctx | grep -q 'HEAD-ASK'
  ctx | grep -q '\[REDACTED\] TAIL-ASK'
  ctx | grep -q 'characters cut'
  [ "$(ctx | wc -c)" -lt 5000 ]
}

@test "compact asks: a subagent gets nothing on either harness" {
  noisy_log
  row_claude 'PARENT-ask' >"$WORK/t.jsonl"
  compact "$CLAUDE_HOOK" '{"agent_id":"a1","agent_type":"Explore"}'
  [ -z "$output" ]
  { jq -nc '{type:"session_meta",payload:{source:{subagent:{thread_spawn:{}}}}}'; row_codex BRIEF user.text; } >"$WORK/t.jsonl"
  compact "$CODEX_HOOK"
  [ -z "$output" ]
}

@test "compact asks: an unreadable transcript falls back to the saved asks, without Files touched" {
  noisy_log
  rm -f "$WORK/t.jsonl"
  local hook
  for hook in "$CLAUDE_HOOK" "$CODEX_HOOK"; do
    compact "$hook"
    ctx | grep -q 'LOG-ask'
    ctx | grep -q 'TODO-1'
    [ "$(ctx | grep -c NOISE)" -eq 0 ]
  done
}

@test "compact asks: a transcript with no typed ask says so" {
  noisy_log
  row_claude 'scheduled NOISE' '{"isMeta":true,"origin":null}' >"$WORK/t.jsonl"
  compact "$CLAUDE_HOOK"
  ctx | grep -q 'None found: no message typed by the user'
  [ "$(ctx | grep -cE 'NOISE|LOG-')" -eq 0 ]
}

@test "compact asks: the recorded origin decides, whatever the text looks like" {
  noisy_log
  {
    jq -nc '{type:"user",origin:{kind:"human"},message:{role:"user",content:[{type:"text",text:"ASK-1 look at this"},{type:"image",source:{}}]}}'
    row_queued 'ASK-2 typed while working' human
    row_claude 'NOISE-plain task result' '{"origin":{"kind":"task-notification"}}'
    row_claude 'NOISE-plain peer' '{"origin":{"kind":"peer"}}'
    row_queued 'NOISE-plain queued peer' peer
    row_queued 'NOISE-queued meta' human true
    row_claude 'NOISE-sidechain' '{"isSidechain":true}'
  } >"$WORK/t.jsonl"
  compact "$CLAUDE_HOOK"
  ctx | grep -q 'ASK-1 look at this'
  ctx | grep -qF '[image]'
  ctx | grep -q 'ASK-2 typed while working'
  [ "$(ctx | grep -cE 'NOISE|LOG-')" -eq 0 ] || { ctx; false; }
}

@test "compact asks: a secret that crosses the cut is redacted, not split" {
  # 1,200 characters are kept; the key starts at 1,190.
  row_claude "$(printf 'x%.0s' $(seq 1 1189)) sk-ant-$(printf 'k%.0s' $(seq 1 40)) $(printf 'y%.0s' $(seq 1 900))" >"$WORK/t.jsonl"
  compact "$CLAUDE_HOOK"
  ctx | grep -q 'characters cut'
  [ "$(ctx | grep -c 'sk-ant')" -eq 0 ] || { ctx; false; }
}

@test "compact asks: whole private keys in the transcript are redacted, whole or cut, in asks and replies (both hosts)" {
  local hook kind msg d=----- k='PRIVATE KEY' body pad
  body="$(printf 'FAKEKEYBODY%.0s' 1 2 3 4 5 6)"
  # Put the 1,200-character cut inside the unredacted body. The replacement
  # must fit before the cut, so both messages can prove it was substituted.
  pad="$(printf 'x%.0s' $(seq 1 1150))"
  for hook in "$CLAUDE_HOOK" "$CODEX_HOOK"; do
    for kind in whole pgp no-end no-begin cross-cut; do
      case "$kind" in
        whole) msg="ask $d""BEGIN RSA $k$d"$'\n'"$body"$'\n'"$d""END RSA $k$d done" ;;
        pgp) msg="ask $d""BEGIN PGP $k BLOCK$d"$'\n'"$body"$'\n'"$d""END PGP $k BLOCK$d done" ;;
        no-end) msg="ask $d""BEGIN $k$d"$'\n'"$body" ;;
        no-begin) msg="$body"$'\n'"$d""END $k$d done" ;;
        cross-cut) msg="${pad} $d""BEGIN RSA $k$d"$'\n'"$body"$'\n'"$d""END RSA $k$d $(printf 'y%.0s' $(seq 1 900))" ;;
      esac
      {
        if [ "$hook" = "$CLAUDE_HOOK" ]; then
          row_claude "$msg"
          jq -nc --arg m "$msg" '{type:"assistant",message:{content:[{type:"text",text:$m}]}}'
        else
          row_codex "$msg" user.text
          jq -nc --arg m "$msg" '{type:"response_item",payload:{type:"message",role:"assistant",content:[{type:"output_text",text:$m}]}}'
        fi
      } >"$WORK/t.jsonl"
      compact "$hook"
      [ "$(ctx | grep -cF FAKEKEYBODY)" -eq 0 ] || { echo "$hook $kind leaked key body"; ctx; false; }
      [ "$(ctx | grep -cF '[REDACTED PRIVATE KEY]')" -ge 2 ] || { echo "$hook $kind missing redaction"; ctx; false; }
    done
  done
}

@test "compact asks: a symlinked transcript or symlinked context log never leaks outside text (both hosts)" {
  local hook link outside_tx="$WORK/outside-tx.jsonl" outside_log="$WORK/outside-log.md"
  row_claude 'OUTSIDE-TX-SECRET' >"$outside_tx"
  printf '# Context log\n\n## Branch\nmain\n\n## Open todos\n- [pending] OUTSIDE-LOG-SECRET\n' >"$outside_log"
  mkdir -p "$WORK/dir/context-log"
  cp "$outside_log" "$WORK/dir/context-log/${CTX_LOG##*/}"

  # Symlinked transcript_path must be refused and fall back to the safe log without Files touched.
  noisy_log
  ln -s "$outside_tx" "$WORK/t.jsonl"
  for hook in "$CLAUDE_HOOK" "$CODEX_HOOK"; do
    compact "$hook"
    [ "$(ctx | grep -cF 'OUTSIDE-TX-SECRET')" -eq 0 ] || { echo "$hook leaked symlinked transcript"; ctx; false; }
    ctx | grep -qF 'LOG-ask' || { echo "$hook missing fallback log"; ctx; false; }
    [ "$(ctx | grep -cF 'NOISE-file.txt')" -eq 0 ] || { echo "$hook kept Files touched on fallback"; ctx; false; }
  done

  # Real transcript with a symlinked context log or directory must still refuse the log.
  rm -f "$WORK/t.jsonl"
  row_claude 'REAL-ASK-MARKER' >"$WORK/t.jsonl"
  for link in "${CTX_LOG#"$PROJECT_DIR"/}" .claude/context-log .claude; do
    rm -rf "$PROJECT_DIR/.claude"
    mkdir -p "$(dirname "$PROJECT_DIR/$link")"
    case "$link" in
      .claude) ln -s "$WORK/dir" "$PROJECT_DIR/$link" ;;
      .claude/context-log) ln -s "$WORK/dir/context-log" "$PROJECT_DIR/$link" ;;
      *) ln -s "$outside_log" "$PROJECT_DIR/$link" ;;
    esac
    for hook in "$CLAUDE_HOOK" "$CODEX_HOOK"; do
      compact "$hook"
      ctx | grep -qF 'REAL-ASK-MARKER' || { echo "$hook $link missing real ask"; ctx; false; }
      [ "$(ctx | grep -cF 'OUTSIDE-LOG-SECRET')" -eq 0 ] || { echo "$hook $link leaked symlinked log"; ctx; false; }
    done
  done
}

@test "compact asks: a linked transcript directory falls back to the saved ask on both hosts" {
  noisy_log
  mkdir "$WORK/real"
  row_claude 'OUTSIDE-ASK' >"$WORK/real/input"
  ln -s "$WORK/real" "$WORK/link"
  local hook
  for hook in "$CLAUDE_HOOK" "$CODEX_HOOK"; do
    compact "$hook" "$(jq -nc --arg p "$WORK/link/input" '{transcript_path:$p}')"
    ctx | grep -q 'LOG-ask'
    [[ "$(ctx)" != *OUTSIDE* && "$(ctx)" != *NOISE* ]] || false
  done
}

@test "compact asks: repeated events count once, even with JSON spaces and different timestamps" {
  {
    row_claude 'FIRST-ASK'
    printf '%s\n' '{"type": "user", "message": {"content": "SECOND-ASK"}, "timestamp": "2026-06-02T03:04:05Z"}'
    row_claude 'SECOND-ASK' '{"timestamp":"2026-06-02T03:05:05Z"}'
  } >"$WORK/t.jsonl"
  compact "$CLAUDE_HOOK"
  ctx | grep -q 'FIRST-ASK'
  ctx | grep -q '2026-06-02T03:05:05Z'
  [ "$(ctx | grep -c 'SECOND-ASK')" -eq 1 ]
}

@test "compact asks: queued metadata and sidechains cannot displace a spaced JSON ask" {
  {
    printf '%s\n' '{"type": "user", "message": {"content": "REAL-ASK"}}'
    row_queued 'NOISE-side' human | jq -c '.isSidechain=true'
    row_queued 'NOISE-meta' human | jq -c '.isMeta=true'
  } >"$WORK/t.jsonl"
  compact "$CLAUDE_HOOK"
  ctx | grep -q REAL-ASK
  [[ "$(ctx)" != *NOISE* ]] || false
}

@test "compact asks: Codex respects content kinds and keeps only the last two distinct replies" {
  {
    row_codex 'REAL-ASK' user.text
    row_codex 'NOISE-unwrapped' agents_md.instructions
    row_codex 'NOISE-env' environments.environment_context
    local t
    for t in NOISE-old REPLY-one REPLY-two REPLY-two; do
      jq -nc --arg t "$t" '{type:"response_item",payload:{type:"message",role:"assistant",content:[{type:"output_text",text:$t}]}}'
    done
  } >"$WORK/t.jsonl"
  compact "$CODEX_HOOK"
  ctx | grep -q REAL-ASK
  ctx | grep -q REPLY-one
  [ "$(ctx | grep -c REPLY-two)" -eq 1 ]
  [[ "$(ctx)" != *NOISE* ]] || false
}
