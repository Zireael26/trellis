#!/usr/bin/env bats
# Tests for save-context-log.sh — PreCompact hook.
# Covers P1.4 (JSONL filter excludes tool_result wrappers; envelope validation).

load helpers

HOOK="$HOOKS_DIR/save-context-log.sh"
CODEX_HOOK="$CODEX_HOOKS_DIR/save-context-log.sh"

setup() {
  export TRELLIS_ROOT="${HOOKS_DIR%/core-rules/hooks}"
  setup_project_dir
  # Spec 087 T35: the log is per branch under .claude/context-log/.
  CTX_LOG="$(ctx_log_path "$PROJECT_DIR")"
  CTX_DIR="${CTX_LOG%/*}"
}

teardown() {
  # Ensure unwritable fixtures don't block cleanup
  if [ -n "${PROJECT_DIR:-}" ] && [ -d "$PROJECT_DIR" ]; then
    chmod 700 "$PROJECT_DIR" 2>/dev/null || true
    [ ! -d "$CTX_DIR" ] || chmod 700 "$CTX_DIR" 2>/dev/null || true
  fi
  teardown_project_dir
}

# Build a synthetic transcript JSONL covering the shapes save-context-log
# parses: real user prompts (string content) and tool_result wrappers
# (array content where items have .type == "tool_result").
seed_transcript() {
  local file="$1"
  cat > "$file" <<'EOF'
{"type":"user","message":{"role":"user","content":"first real user prompt"}}
{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"abc","content":"tool output here"}]}}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"first assistant decision"},{"type":"tool_use","name":"Bash","input":{}}]}}
{"type":"user","message":{"role":"user","content":"second real user prompt"}}
{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"def","content":"more tool output"}]}}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"second assistant decision"}]}}
EOF
}

@test "P1.4: real transcript → user section has only user-typed prompts" {
  TRANSCRIPT="$PROJECT_DIR/transcript.jsonl"
  seed_transcript "$TRANSCRIPT"
  run bash "$HOOK" <<<"{\"transcript_path\": \"$TRANSCRIPT\"}"
  [ "$status" -eq 0 ]
  [ -f "$CTX_LOG" ]
  # Real user prompts present
  grep -q "first real user prompt" "$CTX_LOG"
  grep -q "second real user prompt" "$CTX_LOG"
  # tool_result content NOT present. Counted, not `! grep -q`: a leading `!`
  # is never fatal under `set -e`, so the bare form asserted nothing.
  [ "$(grep -cF "tool output here" "$CTX_LOG")" -eq 0 ] ||
    { cat "$CTX_LOG"; false; }
  [ "$(grep -cF "tool_use_id" "$CTX_LOG")" -eq 0 ] ||
    { cat "$CTX_LOG"; false; }
}

@test "P1.4: real transcript → assistant section extracts text blocks only" {
  TRANSCRIPT="$PROJECT_DIR/transcript.jsonl"
  seed_transcript "$TRANSCRIPT"
  run bash "$HOOK" <<<"{\"transcript_path\": \"$TRANSCRIPT\"}"
  grep -q "first assistant decision" "$CTX_LOG"
  grep -q "second assistant decision" "$CTX_LOG"
}

@test "P1.4: bad PROJECT_DIR → rc=1 + stderr line" {
  CLAUDE_PROJECT_DIR="/nonexistent/path/xyz"
  run_with_stderr "$HOOK" '{}'
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"PROJECT_DIR not a directory"* ]] || false
}

@test "P1.4: bad transcript_path → rc=1 + stderr line" {
  run_with_stderr "$HOOK" '{"transcript_path": "/nonexistent/transcript.jsonl"}'
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"transcript_path"* ]] || { echo "$stderr"; false; }
  [[ "$stderr" == *"does not exist"* ]] || false
}

@test "P1.4: empty envelope → rc=0 (transcript_path optional)" {
  run bash "$HOOK" <<<'{}'
  [ "$status" -eq 0 ]
}

# C6-F12 + C8-F14: malformed envelope JSON must return 1 before any write, no file for each twin

@test "C6-F12: malformed envelope → exit1 and no file (canonical)" {
  run_with_stderr "$HOOK" '{'
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"save-context-log"* ]] || false
  [[ "$stderr" == *"malformed envelope"* ]] || false
  [ ! -f "$CTX_LOG" ]
}

@test "C6-F12: malformed envelope with not json → exit1 and no file (canonical)" {
  run_with_stderr "$HOOK" 'not json'
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"save-context-log"* ]] || false
  [ ! -f "$CTX_LOG" ]
}

@test "C8-F14: malformed envelope → exit1 and no file (codex)" {
  run_with_stderr "$CODEX_HOOK" '{'
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"save-context-log"* ]] || false
  [[ "$stderr" == *"malformed envelope"* ]] || false
  [ ! -f "$CTX_LOG" ]
}

@test "C8-F14: malformed envelope with not json → exit1 and no file (codex)" {
  run_with_stderr "$CODEX_HOOK" 'not json'
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"save-context-log"* ]] || false
  [ ! -f "$CTX_LOG" ]
}

@test "todo input stays harness-specific: Claude file, Codex override then Codex and Claude files" {
  local log="$CTX_LOG" override="$BATS_TEST_TMPDIR/todos.json"
  mkdir -p "$PROJECT_DIR/.claude" "$PROJECT_DIR/.codex"
  printf '%s\n' '[{"status":"pending","content":"claude-todo"}]' > "$PROJECT_DIR/.claude/todos.json"
  printf '%s\n' '[{"status":"pending","content":"codex-todo"}]' > "$PROJECT_DIR/.codex/todos.json"
  printf '%s\n' '[{"status":"pending","content":"override-todo"}]' > "$override"

  run env TODOS_FILE="$override" bash "$HOOK" <<<'{}'
  [ "$status" -eq 0 ]
  [ "$(grep -oE '(claude|codex|override)-todo' "$log")" = claude-todo ]

  run env TODOS_FILE="$override" bash "$CODEX_HOOK" <<<'{}'
  [ "$status" -eq 0 ]
  [ "$(grep -oE '(claude|codex|override)-todo' "$log")" = override-todo ]

  run env -u TODOS_FILE bash "$CODEX_HOOK" <<<'{}'
  [ "$status" -eq 0 ]
  [ "$(grep -oE '(claude|codex|override)-todo' "$log")" = codex-todo ]

  rm "$PROJECT_DIR/.codex/todos.json"
  run env -u TODOS_FILE bash "$CODEX_HOOK" <<<'{}'
  [ "$status" -eq 0 ]
  [ "$(grep -oE '(claude|codex|override)-todo' "$log")" = claude-todo ]
}

# Per-section jq status: invalid todos must be visible, not silent omission

@test "C6-F12: malformed todos visible and valid sections kept (canonical)" {
  mkdir -p "$PROJECT_DIR/.claude"
  echo "{ invalid" > "$PROJECT_DIR/.claude/todos.json"
  run bash "$HOOK" <<<'{}'
  [ "$status" -eq 0 ]
  [ -f "$CTX_LOG" ]
  grep -q "malformed" "$CTX_LOG"
  grep -q "todos" "$CTX_LOG"
  # valid bounded sections still present
  grep -q "Branch" "$CTX_LOG"
}

@test "C8-F14: malformed todos visible (codex)" {
  mkdir -p "$PROJECT_DIR/.codex"
  echo "{ invalid" > "$PROJECT_DIR/.codex/todos.json"
  run bash "$CODEX_HOOK" <<<'{}'
  [ "$status" -eq 0 ]
  [ -f "$CTX_LOG" ]
  grep -q "malformed" "$CTX_LOG"
  grep -q "todos" "$CTX_LOG"
  grep -q "Branch" "$CTX_LOG"
}

# Per-section jq status: invalid transcript must be visible

@test "C6-F12: malformed transcript visible and valid sections kept (canonical)" {
  TRANSCRIPT="$PROJECT_DIR/transcript.jsonl"
  echo "not json" > "$TRANSCRIPT"
  run_with_stderr "$HOOK" "{\"transcript_path\": \"$TRANSCRIPT\"}"
  [ "$status" -eq 0 ]
  [ -f "$CTX_LOG" ]
  grep -q "malformed" "$CTX_LOG"
  grep -q "transcript" "$CTX_LOG"
  grep -q "Branch" "$CTX_LOG"
}

@test "C8-F14: malformed transcript visible (codex)" {
  TRANSCRIPT="$PROJECT_DIR/transcript.jsonl"
  echo "not json" > "$TRANSCRIPT"
  run_with_stderr "$CODEX_HOOK" "{\"transcript_path\": \"$TRANSCRIPT\"}"
  [ "$status" -eq 0 ]
  [ -f "$CTX_LOG" ]
  grep -q "malformed" "$CTX_LOG"
  grep -q "transcript" "$CTX_LOG"
}

# Select last two JSON records before rendering — multiline safe

@test "C6-F12: multiline last two user asks complete (canonical)" {
  TRANSCRIPT="$PROJECT_DIR/transcript.jsonl"
  cat > "$TRANSCRIPT" <<'EOF'
{"type":"user","message":{"role":"user","content":"first\nmultiline\nprompt"}}
{"type":"user","message":{"role":"user","content":"second\nprompt"}}
{"type":"user","message":{"role":"user","content":"third\nwith\nmany\nlines"}}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"first\nassistant"}]}}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"second assistant"}]}}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"third\nassistant\nmultiline"}]}}
EOF
  run bash "$HOOK" <<<"{\"transcript_path\": \"$TRANSCRIPT\"}"
  [ "$status" -eq 0 ]
  # last two user messages must be complete, not fragments
  grep -q "second" "$CTX_LOG"
  grep -q "third" "$CTX_LOG"
  grep -q "many" "$CTX_LOG"
  # first should not be present (we take last two)
  [ "$(grep -c "first" "$CTX_LOG")" -eq 0 ] || { cat "$CTX_LOG"; false; }
  # assistant last two complete
  grep -q "second assistant" "$CTX_LOG"
  grep -q "multiline" "$CTX_LOG"
}

@test "C8-F14: multiline last two asks complete (codex)" {
  TRANSCRIPT="$PROJECT_DIR/transcript.jsonl"
  cat > "$TRANSCRIPT" <<'EOF'
{"type":"user","message":{"role":"user","content":"a\nb"}}
{"type":"user","message":{"role":"user","content":"c\nd"}}
{"type":"user","message":{"role":"user","content":"e\nf"}}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"x\ny"}]}}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"p\nq"}]}}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"m\nn"}]}}
EOF
  run bash "$CODEX_HOOK" <<<"{\"transcript_path\": \"$TRANSCRIPT\"}"
  [ "$status" -eq 0 ]
  # last two user records: c/d and e/f should be present, a/b should not
  grep -q "c" "$CTX_LOG"
  grep -q "e" "$CTX_LOG"
  grep -q "f" "$CTX_LOG"
  [ "$(grep -c "^a$" "$CTX_LOG")" -eq 0 ] || { cat "$CTX_LOG"; false; }
  # assistant last two
  grep -q "p" "$CTX_LOG"
  grep -q "m" "$CTX_LOG"
}

# NUL-delimited porcelain: preserve names with spaces and rename paths, bounded to 40

@test "C6-F12: filename with spaces and rename complete (canonical)" {
  echo "hi" > "$PROJECT_DIR/old.txt"
  git -C "$PROJECT_DIR" add . && git -C "$PROJECT_DIR" commit -q -m "init2"
  touch "$PROJECT_DIR/file with spaces.txt"
  git -C "$PROJECT_DIR" mv old.txt "new with spaces.txt"
  run bash "$HOOK" <<<'{}'
  [ "$status" -eq 0 ]
  grep -q "file with spaces" "$CTX_LOG"
  grep -q "old.txt" "$CTX_LOG"
  grep -q "new with spaces" "$CTX_LOG"
}

@test "C8-F14: filename with spaces and rename complete (codex)" {
  echo "hi" > "$PROJECT_DIR/old.txt"
  git -C "$PROJECT_DIR" add . && git -C "$PROJECT_DIR" commit -q -m "init2"
  touch "$PROJECT_DIR/file with spaces.txt"
  git -C "$PROJECT_DIR" mv old.txt "new with spaces.txt"
  run bash "$CODEX_HOOK" <<<'{}'
  [ "$status" -eq 0 ]
  grep -q "file with spaces" "$CTX_LOG"
  grep -q "old.txt" "$CTX_LOG"
  grep -q "new with spaces" "$CTX_LOG"
}

# Atomic temp+rename: write/setup/rename failure emits one stderr diagnostic while non-blocking

@test "C6-F12: unwritable output → exit0 + stderr diagnostic (canonical)" {
  chmod 500 "$PROJECT_DIR"
  run_with_stderr "$HOOK" '{}'
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"save-context-log"* ]] || false
  [[ "$stderr" == *"failed"* ]] || false
  chmod 700 "$PROJECT_DIR"
}

@test "C8-F14: unwritable output → exit0 + stderr diagnostic (codex)" {
  chmod 500 "$PROJECT_DIR"
  run_with_stderr "$CODEX_HOOK" '{}'
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"save-context-log"* ]] || false
  [[ "$stderr" == *"failed"* ]] || false
  chmod 700 "$PROJECT_DIR"
}

# Guard: adjacent temp directory proves atomic same-filesystem rename; single mktemp -d and fixed private names inside
@test "guard: temp directory in the shared writer is adjacent for atomic rename" {
  local core="$HOOKS_DIR/lib/save-context-log-core.sh"
  grep -Fq 'mktemp -d "${OUT}.tmp' "$core"
  [ "$(grep -c 'mktemp' "$core")" -eq 1 ]
  grep -Fq 'TMPDIR}/' "$core"
  grep -Fq 'rm -rf "${TMPDIR:?}"' "$core"
}

# A hook timeout terminates the writer mid-run; the adjacent temp directory must
# not outlive it. The slow git holds the run inside the write, after mktemp.
@test "guard: a terminated or failed run leaves no temp directory beside the log (both twins)" {
  local hook real slow="$BATS_TEST_TMPDIR/slow-git" pid git_pid temp_dir leftovers rc diagnostic i
  real="$(command -v git)"
  mkdir -p "$slow"
  # The sleep inherits the fake git's PID, so the test can unblock the hook
  # after TERM even when the sandbox denies process enumeration.
  printf '#!/bin/bash\ncase " $* " in *" status "*) echo "$$" > %q; exec sleep 30 ;; esac\nexec %q "$@"\n' \
    "$slow/child-pid" "$real" > "$slow/git"
  chmod 755 "$slow/git"
  for hook in "$HOOK" "$CODEX_HOOK"; do
    rm -f "$slow/child-pid"
    PATH="$slow:$PATH" CODEX_PROJECT_DIR="$PROJECT_DIR" bash "$hook" </dev/null >/dev/null 2>&1 &
    pid=$!
    for i in $(seq 1 100); do [ -s "$slow/child-pid" ] && break; sleep 0.1; done
    if ! IFS= read -r git_pid < "$slow/child-pid"; then
      kill -TERM "$pid" 2>/dev/null || :
      wait "$pid" || :
      echo "$hook never reached git status"
      false
    fi
    temp_dir="$(find "$CTX_DIR" -maxdepth 1 -name "${CTX_LOG##*/}.tmp.*" 2>/dev/null)"
    kill -TERM "$pid"
    kill -TERM "$git_pid" 2>/dev/null || :
    rc=0
    wait "$pid" || rc=$?
    [ -n "$temp_dir" ] || { echo "$hook had no temp dir mid-run"; false; }
    leftovers="$(find "$CTX_DIR" -maxdepth 1 -name "${CTX_LOG##*/}.tmp.*" 2>/dev/null)"
    [ -z "$leftovers" ] || { echo "$hook left after TERM: $leftovers"; false; }
    [ "$rc" -eq 143 ] || { echo "$hook exited $rc after TERM"; false; }
  done
  # A write failure takes the error path; it must clean up the same way.
  jq -nc --arg x "$(printf 'x%.0s' {1..5000})" '{type:"user",message:{role:"user",content:$x}}' > "$BATS_TEST_TMPDIR/t.jsonl"
  for hook in "$HOOK" "$CODEX_HOOK"; do
    diagnostic="$(trap '' XFSZ; ulimit -f 1; printf '{"transcript_path":"%s"}' "$BATS_TEST_TMPDIR/t.jsonl" | CODEX_PROJECT_DIR="$PROJECT_DIR" bash "$hook" 2>&1)"
    [[ "$diagnostic" == *'failed to write temp file'* ]] || { echo "$hook: $diagnostic"; false; }
    leftovers="$(find "$CTX_DIR" -maxdepth 1 -name "${CTX_LOG##*/}.tmp.*" 2>/dev/null)"
    [ -z "$leftovers" ] || { echo "$hook left after write failure: $leftovers"; false; }
  done
}

@test "guard: mktemp -d setup failure logs and exits 0 (canonical)" {
  mkdir -p "$CTX_DIR"
  chmod 500 "$CTX_DIR"
  run_with_stderr "$HOOK" '{}'
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"failed to create temp directory"* ]] || false
  chmod 700 "$CTX_DIR"
}

@test "guard: mktemp -d setup failure logs and exits 0 (codex)" {
  mkdir -p "$CTX_DIR"
  chmod 500 "$CTX_DIR"
  run_with_stderr "$CODEX_HOOK" '{}'
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"failed to create temp directory"* ]] || false
  chmod 700 "$CTX_DIR"
}

@test "sweep-fx1: write-failure flag prevents truncated replace" {
  # Behavioural: ENOSPC-class write failure must not replace the good log.
  # Uses trap XFSZ ignore + ulimit -f 1 so builtin writes fail with EFBIG
  # instead of killing the shell, matching the reported truncated-replace.
  local proj="$BATS_TEST_TMPDIR/save-enospc"
  mkdir -p "$proj"
  git -C "$proj" init -q
  git -C "$proj" config user.email test@test.invalid
  git -C "$proj" config user.name test
  git -C "$proj" commit -q --allow-empty -m init
  local log
  log="$(ctx_log_path "$proj")"
  mkdir -p "${log%/*}"
  printf '# Context log\n\n_GOOD_SENTINEL_\n' > "$log"
  jq -nc --arg x "$(printf 'x%.0s' {1..5000})" '{type:"user",message:{role:"user",content:$x}}' > "$proj/transcript.jsonl"
  local hook
  for hook in "$HOOK" "$CODEX_HOOK"; do
    ( trap '' XFSZ; ulimit -f 1; printf '{"transcript_path":"%s"}' "$proj/transcript.jsonl" | CLAUDE_PROJECT_DIR="$proj" CODEX_PROJECT_DIR="$proj" bash "$hook" >/dev/null 2>&1 )
    grep -q '_GOOD_SENTINEL_' "$log" || { echo "good log lost for $hook"; cat "$log"; false; }
  done
}

# ------------------------------------------------------------------ T61
# Process-count proxy: one jq parse per input (event, todos, transcript), no
# per-entry cut, no tr, and one work-tree probe shared by both Git sections.
t61_spies() {
  local tool real
  T61_SPY="$PROJECT_DIR/.t61-spy"
  mkdir -p "$T61_SPY"
  for tool in jq git cut tr; do
    real="$(command -v "$tool")"
    printf '#!/bin/bash\nprintf "%%s\\n" "%s $*" >> %q\nexec %q "$@"\n' "$tool" "$T61_SPY/calls" "$real" > "$T61_SPY/$tool"
    chmod 755 "$T61_SPY/$tool"
  done
}

t61_fixture() {
  seed_transcript "$PROJECT_DIR/t.jsonl"
  printf 'a' > "$PROJECT_DIR/a file.txt"
  printf 'b' > "$PROJECT_DIR/b.txt"
  printf 'c' > "$PROJECT_DIR/c.txt"
  mkdir -p "$PROJECT_DIR/.claude"
  printf '[{"status":"pending","content":"open item"}]' > "$PROJECT_DIR/.claude/todos.json"
  printf '/.t61-spy/\n/.trellis-t61/\n' > "$PROJECT_DIR/.gitignore"
}

@test "T61: one parse per input and one shared work-tree probe (both twins)" {
  local hook
  t61_fixture
  t61_spies
  for hook in "$HOOK" "$CODEX_HOOK"; do
    rm -f "$T61_SPY/calls" "$CTX_LOG"
    printf '{"transcript_path":"%s"}' "$PROJECT_DIR/t.jsonl" |
      TRELLIS_HOME="$PROJECT_DIR/.trellis-t61" PATH="$T61_SPY:$PATH" bash "$hook"
    grep -q 'second real user prompt' "$CTX_LOG"
    grep -q 'second assistant decision' "$CTX_LOG"
    grep -q 'a file.txt' "$CTX_LOG"
    grep -q 'open item' "$CTX_LOG"
    [ "$(grep -c '^jq ' "$T61_SPY/calls")" -eq 3 ] || { echo "$hook"; cat "$T61_SPY/calls"; false; }
    [ "$(grep -c '^git .*rev-parse --is-inside-work-tree' "$T61_SPY/calls")" -eq 1 ] || { cat "$T61_SPY/calls"; false; }
    [ "$(grep -c '^cut ' "$T61_SPY/calls")" -eq 0 ] || { cat "$T61_SPY/calls"; false; }
    # Spec 087 T35 adds one tr per run, the log-file name sanitiser; a
    # per-entry tr would show once per changed file (three here).
    [ "$(grep -c '^tr ' "$T61_SPY/calls")" -le 1 ] || { cat "$T61_SPY/calls"; false; }
    [ "$(grep -c '^tr ' "$T61_SPY/calls")" -eq "$(grep -cx 'tr -c A-Za-z0-9._- -' "$T61_SPY/calls")" ] ||
      { cat "$T61_SPY/calls"; false; }
  done
}

@test "T61: Codex Stop skips an unchanged transcript and rewrites after it grows; Claude PreCompact always writes" {
  local first second
  export TRELLIS_HOME="$PROJECT_DIR/.trellis-t61"
  t61_fixture
  printf '{"transcript_path":"%s"}' "$PROJECT_DIR/t.jsonl" | bash "$CODEX_HOOK"
  first="$(ls -i "$CTX_LOG")"
  sleep 1.1
  printf '{"transcript_path":"%s"}' "$PROJECT_DIR/t.jsonl" | bash "$CODEX_HOOK"
  [ "$(ls -i "$CTX_LOG")" = "$first" ] || { echo "unchanged transcript rewrote the log"; false; }
  printf '%s\n' '{"type":"user","message":{"role":"user","content":"third prompt"}}' >> "$PROJECT_DIR/t.jsonl"
  printf '{"transcript_path":"%s"}' "$PROJECT_DIR/t.jsonl" | bash "$CODEX_HOOK"
  grep -q 'third prompt' "$CTX_LOG"
  second="$(ls -i "$CTX_LOG")"
  printf '{"transcript_path":"%s"}' "$PROJECT_DIR/t.jsonl" | bash "$HOOK"
  [ "$(ls -i "$CTX_LOG")" != "$second" ] || { echo "PreCompact skipped its write"; false; }
}

@test "T61: a linked worktree writes the log atomically at the canonical root (both twins)" {
  local hook wt
  export TRELLIS_HOME="$PROJECT_DIR/.trellis-t61"
  t61_fixture
  wt="$(mktemp -d)/linked wt"
  git -C "$PROJECT_DIR" worktree add -q -b t61-linked "$wt"
  CTX_LOG="$(ctx_log_path "$PROJECT_DIR" "$wt")"
  for hook in "$HOOK" "$CODEX_HOOK"; do
    rm -f "$CTX_LOG"
    printf '{"transcript_path":"%s"}' "$PROJECT_DIR/t.jsonl" |
      CLAUDE_PROJECT_DIR="$wt" CODEX_PROJECT_DIR="$wt" bash "$hook"
    grep -q 't61-linked' "$CTX_LOG" || { cat "$CTX_LOG"; false; }
    [ ! -e "$wt/context-log.md" ]
    [ ! -e "$wt/.claude/context-log" ]
    [ -z "$(find "$CTX_DIR" -maxdepth 1 -name "${CTX_LOG##*/}.tmp.*" 2>/dev/null)" ]
  done
  git -C "$PROJECT_DIR" worktree remove --force "$wt"
}

@test "P43 + AGY: redacts secrets and extracts AGY USER_INPUT / PLANNER_RESPONSE records" {
  local hook tx="$PROJECT_DIR/agy-t.jsonl" sk_pfx="sk-ant-api03-" ghp_pfx="ghp_"
  local sk="${sk_pfx}abcdefghijklmnopqrstuvwxyz012345"
  local ghp="${ghp_pfx}ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789" goog azure sig
  # Built here so the secrets scan does not flag this file.
  goog="X-Goog-Signature=$(printf '0a%.0s' {1..256})"
  azure="$(printf 'aB3%%2F%.0s' {1..10})xY9%3D"
  sig="$(printf 'aB3~-%.0s' {1..20})__"
  cat > "$tx" <<EOF
{"type":"USER_INPUT","content":"Deploy using $sk please"}
{"type":"PLANNER_RESPONSE","content":"Confirmed token $ghp and updated config. See $goog, https://blob.example/a?sv=1&sig=$azure and https://cdn.example/a?Expires=1700000000&Signature=$sig&Key-Pair-Id=KEXAMPLE for X-Amz-Signature= docs; nested https://app.example/open?u=https%3A%2F%2Fl.example%2Fo%3FSignature%3D$sig%26file%3Dreport.pdf%26page%3D7 and https%3A%2F%2Fb.example%2Fo%3Fsig%3D${azure//%/%25}%26sp%3Dr%26se%3D2026"}
EOF
  for hook in "$HOOK" "$CODEX_HOOK"; do
    rm -f "$CTX_LOG"
    run env TRELLIS_HOME="$BATS_TEST_TMPDIR/th-p43-$(basename "$(dirname "$hook")")" \
      CLAUDE_PROJECT_DIR="$PROJECT_DIR" CODEX_PROJECT_DIR="$PROJECT_DIR" \
      bash "$hook" <<<"{\"transcriptPath\":\"$tx\"}"
    [ "$status" -eq 0 ] || { echo "$hook: $status $output"; false; }
    grep -q 'Deploy using \[REDACTED\] please' "$CTX_LOG" || { cat "$CTX_LOG"; false; }
    grep -q 'Confirmed token \[REDACTED\] and updated config.' "$CTX_LOG" || { cat "$CTX_LOG"; false; }
    # The signature goes; the rest of the link, also of a link encoded inside
    # another, and a bare parameter name stay.
    grep -qF 'See [REDACTED], https://blob.example/a?sv=1[REDACTED] and https://cdn.example/a?Expires=1700000000[REDACTED]&Key-Pair-Id=KEXAMPLE for X-Amz-Signature= docs; nested https://app.example/open?u=https%3A%2F%2Fl.example%2Fo[REDACTED]%26file%3Dreport.pdf%26page%3D7 and https%3A%2F%2Fb.example%2Fo[REDACTED]%26sp%3Dr%26se%3D2026' "$CTX_LOG" || { cat "$CTX_LOG"; false; }
    [ "$(grep -cF "$sk" "$CTX_LOG")" -eq 0 ]
    [ "$(grep -cF "$ghp" "$CTX_LOG")" -eq 0 ]
  done
}

# The begin marker alone was hidden and the key body stayed. The fake key is
# assembled here so no scanner reads this file as holding one.
@test "a private key never reaches the log, whole or cut, and the log is private (both twins)" {
  local hook kind msg bad d=----- k='PRIVATE KEY' body tx="$PROJECT_DIR/key-t.jsonl"
  body="$(printf 'FAKEKEYBODY%.0s' 1 2 3 4 5 6)"
  for hook in "$HOOK" "$CODEX_HOOK"; do
    for kind in whole pgp no-end no-begin; do
      case "$kind" in
        whole) msg="ask $d""BEGIN RSA $k$d"$'\n'"$body"$'\n'"$d""END RSA $k$d done" ;;
        pgp) msg="ask $d""BEGIN PGP $k BLOCK$d"$'\n'"$body"$'\n'"$d""END PGP $k BLOCK$d done" ;;
        no-end) msg="ask $d""BEGIN $k$d"$'\n'"$body" ;;
        no-begin) msg="$body"$'\n'"$d""END $k$d done" ;;
      esac
      rm -rf "$PROJECT_DIR/.claude"; mkdir "$PROJECT_DIR/.claude"
      jq -nc --arg m "$msg" '[{status:"pending",content:$m}]' > "$PROJECT_DIR/.claude/todos.json"
      jq -nc --arg m "$msg" '{type:"user",message:{content:$m}},{type:"assistant",message:{content:[{type:"text",text:$m}]}}' > "$tx"
      # Once through the combined filter, once through each fallback filter.
      for bad in '' '{"type":"assistant","message":{"content":[5]}}' '{"type":"user","message":5}'; do
        printf '%s\n' "$bad" >> "$tx"
        run env TRELLIS_HOME="$BATS_TEST_TMPDIR/th-$RANDOM" CODEX_PROJECT_DIR="$PROJECT_DIR" bash "$hook" <<<"{\"transcript_path\":\"$tx\"}"
        [ "$status" -eq 0 ] || { echo "$hook $kind: $output"; return 1; }
        [ "$(grep -cF FAKEKEYBODY "$CTX_LOG")" -eq 0 ] || { echo "$hook $kind"; cat "$CTX_LOG"; return 1; }
        grep -qF '[REDACTED PRIVATE KEY]' "$CTX_LOG" || { echo "$hook $kind"; cat "$CTX_LOG"; return 1; }
        [ "$(find "$CTX_LOG" -perm 600)" = "$CTX_LOG" ] || { ls -l "$CTX_LOG"; return 1; }
      done
    done
  done
}

@test "the redaction list is one block, equal in both deps.sh files and written nowhere else" {
  local claude codex
  claude="$(sed -n "/^_SCL_REDACT='/,/;'\$/p" "$HOOKS_DIR/lib/deps.sh")"
  codex="$(sed -n "/^_SCL_REDACT='/,/;'\$/p" "$CODEX_HOOKS_DIR/lib/deps.sh")"
  [ "$(printf '%s\n' "$claude" | grep -c 'gsub(')" -eq 13 ]
  [ "$claude" = "$codex" ]
  run grep -rl 'def redact:' "$HOOKS_DIR" "$CODEX_HOOKS_DIR" --include='*.sh'
  [ "$(printf '%s\n' "$output" | sort)" = "$(printf '%s\n' "$HOOKS_DIR/lib/deps.sh" "$CODEX_HOOKS_DIR/lib/deps.sh" | sort)" ] || { echo "$output"; false; }
}

@test "G8: Codex rollout JSONL extracts asks and decisions, deduplicates equivalent events, redacts secrets, excludes tool output" {
  local hook tx="$PROJECT_DIR/codex-rollout.jsonl" sk="sk-ant-api03-abcdefghijklmnopqrstuvwxyz012345"
  cat > "$tx" <<EOF
{"type":"event_msg","payload":{"type":"user_message","message":"First ask"}}
{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"First ask"}]}}
{"type":"response_item","payload":{"type":"message","role":"developer","content":[{"type":"input_text","text":"DEVELOPER_INSTRUCTIONS_NOISE"}]}}
{"type":"response_item","payload":{"type":"function_call","name":"shell","arguments":"ls"}}
{"type":"response_item","payload":{"type":"function_call_output","call_id":"c1","output":"TOOL_OUTPUT_SECRET_NOISE"}}
{"type":"response_item","payload":{"type":"custom_tool_call_output","call_id":"c2","output":"CUSTOM_TOOL_NOISE"}}
{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"First decision"}]}}
{"type":"event_msg","payload":{"type":"agent_message","message":"First decision"}}
{"type":"event_msg","payload":{"type":"user_message","message":"Second ask with $sk"}}
{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Second ask with $sk"}]}}
{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Second decision"}]}}
{"type":"event_msg","payload":{"type":"agent_message","message":"Second decision"}}
EOF
  for hook in "$HOOK" "$CODEX_HOOK"; do
    rm -f "$CTX_LOG"
    run env TRELLIS_HOME="$BATS_TEST_TMPDIR/th-g8-$(basename "$(dirname "$hook")")" \
      CLAUDE_PROJECT_DIR="$PROJECT_DIR" CODEX_PROJECT_DIR="$PROJECT_DIR" \
      bash "$hook" <<<"{\"transcript_path\":\"$tx\"}"
    [ "$status" -eq 0 ] || { echo "$hook: $status $output"; false; }
    # Both distinct asks and both distinct decisions survive deduplication.
    [ "$(grep -cF 'First ask' "$CTX_LOG")" -eq 1 ] || { cat "$CTX_LOG"; false; }
    [ "$(grep -cF 'Second ask with [REDACTED]' "$CTX_LOG")" -eq 1 ] || { cat "$CTX_LOG"; false; }
    [ "$(grep -cF 'First decision' "$CTX_LOG")" -eq 1 ] || { cat "$CTX_LOG"; false; }
    [ "$(grep -cF 'Second decision' "$CTX_LOG")" -eq 1 ] || { cat "$CTX_LOG"; false; }
    # Secrets redacted and tool/developer noise excluded.
    [ "$(grep -cF "$sk" "$CTX_LOG")" -eq 0 ] || { cat "$CTX_LOG"; false; }
    [ "$(grep -cF 'TOOL_OUTPUT_SECRET_NOISE' "$CTX_LOG")" -eq 0 ] || { cat "$CTX_LOG"; false; }
    [ "$(grep -cF 'CUSTOM_TOOL_NOISE' "$CTX_LOG")" -eq 0 ] || { cat "$CTX_LOG"; false; }
    [ "$(grep -cF 'DEVELOPER_INSTRUCTIONS_NOISE' "$CTX_LOG")" -eq 0 ] || { cat "$CTX_LOG"; false; }
  done
}

@test "distinct signed links keep both slots after masking, including each fallback" {
  local hook bad tx="$PROJECT_DIR/links.jsonl" msg a b db
  db="postgresql://fixture:FAKE_PASSWORD_ONLY"
  db="${db}@host.invalid/example"
  a="https://host.invalid/file?X-Amz-Signature=$(printf 'a%.0s' {1..64})"
  b="https://host.invalid/file?X-Amz-Signature=$(printf 'b%.0s' {1..64})"
  for hook in "$HOOK" "$CODEX_HOOK"; do
    for bad in '' '{"type":"assistant","message":{"content":[5]}}' '{"type":"user","message":5}'; do
      {
        for msg in "$db" "$a" "$b" "$b"; do
          printf '{"type":"user","message":{"content":"ask %s"}}\n' "$msg"
          printf '{"type":"event_msg","payload":{"type":"agent_message","message":"reply %s"}}\n' "$msg"
        done
        printf '%s\n' "$bad"
      } > "$tx"
      rm -f "$CTX_LOG"
      run env TRELLIS_HOME="$BATS_TEST_TMPDIR/th-$RANDOM" CODEX_PROJECT_DIR="$PROJECT_DIR" bash "$hook" <<<"{\"transcript_path\":\"$tx\"}"
      [ "$status" -eq 0 ]
      [ "$(grep -Ec 'fixture|FAKE_PASSWORD_ONLY|X-Amz-Signature|host.invalid/example' "$CTX_LOG")" -eq 0 ] || { cat "$CTX_LOG"; return 1; }
      if [[ "$bad" != *'"user"'* ]]; then
        [ "$(grep -Fxc 'ask https://host.invalid/file?[REDACTED]' "$CTX_LOG")" -eq 2 ]
      else
        grep -A1 -Fx '## Last user asks' "$CTX_LOG" | grep '^_transcript malformed' || { cat "$CTX_LOG"; return 1; }
      fi
      if [[ "$bad" != *'"assistant"'* ]]; then
        [ "$(grep -Fxc 'reply https://host.invalid/file?[REDACTED]' "$CTX_LOG")" -eq 2 ]
      else
        grep -A1 -Fx '## Last assistant decisions' "$CTX_LOG" | grep '^_transcript malformed' || { cat "$CTX_LOG"; return 1; }
      fi
    done
  done
}

@test "a true repeat keeps the preceding message with its database password hidden" {
  local hook tx="$PROJECT_DIR/db.jsonl" db="redis://fixture:FAKE_PASSWORD_ONLY"
  cat > "$tx" <<EOF
{"type":"user","message":{"content":"open ${db}@host.invalid/db"}}
{"type":"USER_INPUT","content":"done"}
{"type":"USER_INPUT","content":"done"}
EOF
  for hook in "$HOOK" "$CODEX_HOOK"; do
    rm -f "$CTX_LOG"
    run env TRELLIS_HOME="$BATS_TEST_TMPDIR/th-$RANDOM" CODEX_PROJECT_DIR="$PROJECT_DIR" bash "$hook" <<<"{\"transcript_path\":\"$tx\"}"
    [ "$status" -eq 0 ]
    grep -Fx 'open [REDACTED]host.invalid/db' "$CTX_LOG" || { cat "$CTX_LOG"; return 1; }
    [ "$(grep -Fxc done "$CTX_LOG")" -eq 1 ]
  done
}

@test "the database mask gives what the list shared with save.rs says (both twins)" {
  local deps want="$BATS_TEST_TMPDIR/samples"
  sed -e '/^#/d' -e 's/~/@/g' "$BATS_TEST_DIRNAME/database-urls.txt" > "$want"
  [ "$(wc -l < "$want")" -ge 20 ]
  for deps in "$HOOKS_DIR/lib/deps.sh" "$CODEX_HOOKS_DIR/lib/deps.sh"; do
    run bash -c '. "$1" && jq -rR "$_SCL_REDACT"'"' split(\" => \")[0] | . + \" => \" + redact'"' "$2"' _ "$deps" "$want"
    [ "$status" -eq 0 ]
    diff "$want" <(printf '%s\n' "$output")
  done
}

@test "a database address without a password does not hide the text up to a later @" {
  local hook tx="$PROJECT_DIR/plain.jsonl" text="redis:"'//localhost:6379 then mail me at bob@h'
  printf '{"type":"user","message":{"content":"%s"}}\n' "$text" > "$tx"
  for hook in "$HOOK" "$CODEX_HOOK"; do
    rm -f "$CTX_LOG"
    run env TRELLIS_HOME="$BATS_TEST_TMPDIR/th-$RANDOM" CODEX_PROJECT_DIR="$PROJECT_DIR" bash "$hook" <<<"{\"transcript_path\":\"$tx\"}"
    [ "$status" -eq 0 ]
    grep -Fx "$text" "$CTX_LOG" || { cat "$CTX_LOG"; return 1; }
  done
}
