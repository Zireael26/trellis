#!/usr/bin/env bats
# Codex adapter tests: deployed siblings, Stop envelopes and harness namespaces.
# Shared review policy is covered in core-rules/hooks/tests/code-review*.bats.
bats_require_minimum_version 1.5.0

REPO="$(cd "$BATS_TEST_DIRNAME/../../../.." && pwd -P)"

setup() {
  unset HC_SCOPE HC_TERMINAL_ID HC_TERMINAL_SOCKET TRELLIS_ROOT TRELLIS_HARNESS \
    CLAUDE_PROJECT_DIR CODE_REVIEWER_CMD TRELLIS_REVIEW_IN_PROGRESS TRELLIS_REVIEW_OVERRIDE \
    REVIEW_MIN_FILES REVIEW_MIN_LINES
  export HOME="$BATS_TEST_TMPDIR/home" TRELLIS_HOME="$BATS_TEST_TMPDIR/trellis-home"
  export CODEX_PROJECT_DIR="$BATS_TEST_TMPDIR/project"
  local deploy="$BATS_TEST_TMPDIR/install/.codex/hooks" core="$REPO/core-rules/hooks/lib"
  local codex="$REPO/core-rules/codex/hooks" cmd src
  BIN="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$HOME" "$CODEX_PROJECT_DIR" "$deploy/lib" "$BIN"
  HOOK="$deploy/code-review-subagent.sh"
  ln -s "$codex/code-review-subagent.sh" "$HOOK"
  for src in "$codex/lib/deps.sh" "$codex/lib/autonomy.sh" \
    "$core/code-review-subagent-core.sh" "$core/code-reviewer.sh" "$REPO/scripts/lib/trellis-python.sh"; do
    ln -s "$src" "$deploy/lib/"
  done

  # No installed `claude` or `pi`: deterministic-only unless we choose a stub.
  for cmd in bash sh cat head tail mktemp date git basename dirname readlink id stat rm mv cp mkdir \
    tr cut sort uniq wc env jq perl python3 shasum sha256sum cksum touch ls find xargs grep sed awk od; do
    src="$(command -v "$cmd" 2>/dev/null)"
    case "$src" in /*) ln -s "$src" "$BIN/$cmd" ;; esac
  done
  git -C "$CODEX_PROJECT_DIR" init -q
  git -C "$CODEX_PROJECT_DIR" -c user.name=Test -c user.email=test@example.invalid commit --allow-empty -qm init
  printf 'alpha = 1\n' > "$CODEX_PROJECT_DIR/alpha.py"
  printf 'beta = 2\n' > "$CODEX_PROJECT_DIR/beta.py"
  printf 'gamma = 3\n' > "$CODEX_PROJECT_DIR/gamma.py"
  git -C "$CODEX_PROJECT_DIR" add alpha.py beta.py gamma.py
}

run_hook() {
  local payload="${1:-}"
  [ -n "$payload" ] || payload='{"hook_event_name":"Stop","session_id":"s1","stop_hook_active":false}'
  run --separate-stderr env PATH="$BIN" bash "$HOOK" <<<"$payload"
}

stub_reviewer() {
  export REVIEW_RESPONSE="$1" CAPTURE_FILE="$BATS_TEST_TMPDIR/request.json"
  export REVIEW_CALLS="$BATS_TEST_TMPDIR/review-calls" CODE_REVIEWER_CMD="$BIN/reviewer"
  cat > "$CODE_REVIEWER_CMD" <<'EOF'
#!/usr/bin/env bash
cat > "$CAPTURE_FILE"
printf x >> "$REVIEW_CALLS"
printf '%s\n' "$REVIEW_RESPONSE"
EOF
  chmod +x "$CODE_REVIEWER_CMD"
}

assert_block() {
  [ "$status" -eq 0 ] || { printf '%s\n' "$output" "$stderr"; false; }
  printf '%s\n' "$output" | jq -se --arg text "$1" '
    length == 1 and (.[0] | keys == ["decision","reason"] and .decision == "block" and (.reason | contains($text)))' >/dev/null
}

assert_advisory() {
  [ "$status" -eq 0 ] || { printf '%s\n' "$output" "$stderr"; false; }
  printf '%s\n' "$output" | jq -se --arg text "$1" '
    length == 1 and (.[0] | keys == ["systemMessage"] and (.systemMessage | contains($text)))' >/dev/null
}

@test "Codex Stop skips review for either continuation flag or the recursion sentinel" {
  stub_reviewer '{"findings":[{"severity":"critical","file":"alpha.py","msg":"critical stub"}]}'
  local guard inactive='{"stop_hook_active":false,"continuationActive":false}'
  for guard in stop_hook_active continuationActive TRELLIS_REVIEW_IN_PROGRESS; do
    case "$guard" in
      TRELLIS_REVIEW_IN_PROGRESS) TRELLIS_REVIEW_IN_PROGRESS=1 run_hook "$inactive" ;;
      *) run_hook "{\"$guard\":true}" ;;
    esac
    [ "$status" -eq 0 ]
    [ -z "$output$stderr" ]
    [ ! -e "$REVIEW_CALLS" ]
  done
  run_hook "$inactive"
  assert_block 'critical stub'
  [ -e "$REVIEW_CALLS" ]
}

@test "deployed deterministic ladder carries critical findings in a Codex block envelope" {
  printf 'aws_key = "AKIA%s"\n' 'IOSFODNN7EXAMPLE' > "$CODEX_PROJECT_DIR/config.py"
  run_hook
  assert_block 'AWS access key'
}

@test "deployed deterministic ladder carries advisory findings in a Codex Stop systemMessage" {
  printf 'function c() { debugger; }\n' > "$CODEX_PROJECT_DIR/app.js"
  run_hook
  assert_advisory '[important]'
  [[ "$output" == *'<review>'*'debugger'* ]] || false
}

@test "Codex uses exit zero for fresh and cached critical blocks on incomplete coverage" {
  stub_reviewer '{"status":"completed","findings":[{"severity":"critical","file":"alpha.py","msg":"incomplete critical"}]}'
  printf 'opaque data\n' > "$CODEX_PROJECT_DIR/opaque.png"
  run_hook
  assert_block 'incomplete critical'
  [[ "$output" == *'Coverage remains UNREVIEWED'* ]] || false
  run_hook
  assert_block 'incomplete critical'
  [ "$(wc -c < "$REVIEW_CALLS" | tr -d ' ')" -eq 1 ]
}

@test "Codex uses exit zero for a parseable critical in an invalid reviewer envelope" {
  stub_reviewer '{"status":"bogus","findings":{"severity":"critical","file":"alpha.py","msg":"invalid envelope critical"}}'
  run_hook
  assert_block 'invalid envelope critical'
}

@test "deployed Codex reports a missing sibling reviewer ladder without blocking" {
  rm "$(dirname "$HOOK")/lib/code-reviewer.sh"
  run_hook
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [[ "$stderr" == *'review degraded: reviewer library unavailable'* ]] || false
}

@test "unwritable deferral log reaches the Codex Stop advisory envelope" {
  mkdir "$CODEX_PROJECT_DIR/decisions-log.md"
  TRELLIS_REVIEW_OVERRIDE=1 run_hook
  assert_advisory 'decisions-log'
  [[ "$output" == *'was unwritable'* ]] || false
}

@test "deployed Codex sends the resolved level and includes the decisions log only at L4+" {
  local fixture="$BATS_TEST_TMPDIR/runtime"
  export TRELLIS_ROOT="$fixture"
  mkdir -p "$fixture/core-rules/presets" "$CODEX_PROJECT_DIR/.claude"
  printf '%s\n' '{"autonomy_default":3}' > "$fixture/trellis.config.json"
  printf '%s\n' '---' 'autonomy_ceiling: 5' 'autonomy_default: 4' '---' > "$fixture/core-rules/presets/experimental.md"
  printf '%s\n' '{"presets":["experimental"]}' > "$CODEX_PROJECT_DIR/.trellis.config.json"
  printf '%s\n' 'a documented decision' > "$CODEX_PROJECT_DIR/decisions-log.md"
  printf '3\n' > "$CODEX_PROJECT_DIR/.claude/session-autonomy"
  stub_reviewer '{"status":"completed","findings":[]}'
  run_hook
  [ "$status" -eq 0 ]
  jq -e '.autonomy_level == 3 and .decisions_log == "" and (.diff | contains("alpha.py"))' "$CAPTURE_FILE" >/dev/null

  # The diff is unchanged, but lower-level coverage cannot satisfy L4.
  rm "$CODEX_PROJECT_DIR/.claude/session-autonomy"
  run_hook
  [ "$status" -eq 0 ]
  jq -e '.autonomy_level == 4 and (.decisions_log | contains("a documented decision"))' "$CAPTURE_FILE" >/dev/null
}

@test "Codex, pi and antigravity preserve their separate review state and marker placement" {
  stub_reviewer '{"status":"completed","findings":[]}'
  local harness marker state
  for harness in codex pi antigravity; do
    TRELLIS_HARNESS="$harness" run_hook
    [ "$status" -eq 0 ]
    case "$harness" in antigravity) marker=.agents ;; *) marker=.codex ;; esac
    [ "$(find "$CODEX_PROJECT_DIR/$marker" -name '.review-done-*' | wc -l | tr -d ' ')" -eq 1 ]
    state="$(find "$TRELLIS_HOME/state/code-review" -name "reviewed.$harness" -type f)"
    [ -f "$state" ]
    # A marker already written by Codex cannot satisfy Pi's separate state.
  done
  [ "$(wc -c < "$REVIEW_CALLS" | tr -d ' ')" -eq 3 ]
  [ ! -d "$CODEX_PROJECT_DIR/.pi" ]
  [ ! -d "$CODEX_PROJECT_DIR/.claude" ]
}

@test "pi and antigravity emit repeated capture notices in the right Stop envelope and state namespace" {
  awk 'BEGIN {for (i=0; i<200001; i++) printf "x"}' > "$CODEX_PROJECT_DIR/too-big.py"
  stub_reviewer '{"status":"completed","findings":[]}'
  local harness state
  for harness in pi antigravity; do
    TRELLIS_HARNESS="$harness" run_hook
    assert_advisory 'untracked logical size exceeds 200000 bytes'
    state="$(find "$TRELLIS_HOME/state/code-review" -name "unmet.capture.$harness" -type f)"
    [ -f "$state" ]
    TRELLIS_HARNESS="$harness" run_hook
    assert_advisory 'identical unmet capture, no model call'
  done
  [ ! -e "$REVIEW_CALLS" ]
}
