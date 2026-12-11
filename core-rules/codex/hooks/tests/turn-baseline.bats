#!/usr/bin/env bats
# C01, Codex twin: the Stop receipt demand fires only when THIS turn mutated
# the tree, judged against the UserPromptSubmit baseline. Unknown → receipt.
#
# Deployed layout as in helpers.setup_deployed_hook: the real turn-baseline.sh,
# stop-verify.sh and libs run from <tmp>/deploy/.codex/hooks; the project is a
# separate git repo, so the deployment never enters the changed-file set.
# Codex reads a Stop block from stdout on exit 0. The project is "armed" (its
# .codex/hooks.json registers turn-baseline.sh, git-excluded), and baselines
# live under a private TRELLIS_HOME, never ~/.trellis.

load helpers
load ../../../hooks/tests/native-arming-fixture
bats_require_minimum_version 1.5.0

setup() {
  setup_deployed_hook
  BASELINE_HOOK="${HOOK%/*}/turn-baseline.sh"
  cp "$BATS_TEST_DIRNAME/../turn-baseline.sh" "$BASELINE_HOOK"
  cp "$(_claude_core_lib_dir)/turn-baseline-core.sh" "${HOOK%/*}/lib/"
  chmod +x "$BASELINE_HOOK"
  export TRELLIS_HOME="$BATS_TEST_TMPDIR/trellis-home"
  (
    cd "$PROJECT_DIR" || exit 1
    mkdir -p .codex
    printf '{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"x/turn-baseline.sh"}]}]}}\n' \
      > .codex/hooks.json
    printf '/.codex/hooks.json\n' >> .git/info/exclude
    git config user.email "ci-bats@trellis.test"
    git config user.name "Trellis CI"
    printf 'one\n' > app.js
    printf 'two\n' > lib.js
    git add app.js lib.js
    git commit -q -m seed
    printf 'pre-existing edit\n' >> app.js
    printf 'pre-existing scratch\n' > scratch.js
  )
  make_checks_unrunnable
  TX="$BATS_TEST_TMPDIR/transcript.jsonl"
  cat > "$TX" <<'EOF'
{"type":"user","message":{"role":"user","content":"what does app.js do?"}}
{"type":"assistant","message":{"role":"assistant","content":"It prints one line."}}
EOF
}

# A configured check that cannot run: an ESLint config and declared
# dependencies with no node_modules make stop-verify report "dependencies not
# installed", so a changed or unknown turn still demands a receipt (a repo with
# no checks passes as unverified, and a test script alone is a deferral that
# passes). Both files are excluded from Git so they never count as changes.
make_checks_unrunnable() {
  local project="${1:-$PROJECT_DIR}"
  printf '{"name":"unrunnable-fx","scripts":{"test":"node -e \\"process.exit(0)\\""},"devDependencies":{"left-pad":"1.3.0"}}\n' > "$project/package.json"
  printf '{}\n' > "$project/.eslintrc.json"
  mkdir -p "$project/.git/info"
  printf 'package.json\n.eslintrc.json\n' >> "$project/.git/info/exclude"
}

prompt_payload() {
  jq -nc --arg sid "${1:-sess-1}" --arg cwd "$PROJECT_DIR" \
    '{session_id: $sid, turn_id: "turn-1", transcript_path: null, cwd: $cwd,
      hook_event_name: "UserPromptSubmit", model: "codex-test", prompt: "go"}'
}

stop_payload() {
  jq -nc --arg sid "${1:-sess-1}" --arg tx "$TX" --arg cwd "$PROJECT_DIR" \
    '{session_id: $sid, turn_id: "turn-1", transcript_path: $tx, cwd: $cwd,
      hook_event_name: "Stop", model: "codex-test", stop_hook_active: false,
      last_assistant_message: "It prints one line."}'
}

turn_entry() {
  run bash "$BASELINE_HOOK" <<<"$(prompt_payload "$@")"
  [ "$status" -eq 0 ] || { echo "turn-baseline exited $status: $output"; return 1; }
  [ -z "$output" ] || { echo "turn-baseline printed: $output"; return 1; }
}

turn_stop() {
  run bash "$HOOK" <<<"$(stop_payload "$@")"
}

assert_receipt_demanded() {
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  printf '%s' "$output" | jq -e '.decision == "block" and (.reason | startswith("receipts:"))' >/dev/null ||
    { echo "not a receipts block: $output"; return 1; }
}

assert_no_receipt_demand() {
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  [[ "$output" != *'"decision"'* ]] || { echo "unexpected block: $output"; return 1; }
}

baseline_file() {
  local dir files
  dir="$TRELLIS_HOME/state/turn-baseline"
  files="$(find "$dir" -type f -name 'codex.*' 2>/dev/null)"
  [ "$(printf '%s\n' "$files" | awk 'NF' | wc -l | tr -d ' ')" = "1" ] ||
    { echo "expected one baseline file under $dir, got: $files"; return 1; }
  printf '%s' "$files"
}

# Fingerprint and hash portability are covered by the canonical suite, which
# also checks exact parity of the underlying deps-heavy functions and Perl.

@test "codex: shared core resolves in place but never through project hooks/lib" {
  local root="$BATS_TEST_DIRNAME/../../../.." in_place="$BATS_TEST_DIRNAME/../turn-baseline.sh"
  local deploy="${BASELINE_HOOK%/*}" deployment="${BASELINE_HOOK%/*/*/*}"
  run env TRELLIS_ROOT="$root" bash "$in_place" <<<"$(prompt_payload)"
  [ "$status" -eq 0 ] && [ -z "$output" ] || false
  baseline_file >/dev/null

  # An attached adapter with a missing sibling must not fall back into the
  # deployment's own (project-controlled) hooks/lib.
  mkdir -p "$deployment/hooks/lib"
  mv "$deploy/lib/turn-baseline-core.sh" "$deployment/hooks/lib/"
  run env TRELLIS_ROOT="$root" bash "$BASELINE_HOOK" <<<"$(prompt_payload)"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | jq -e '.hookSpecificOutput.hookEventName == "UserPromptSubmit" and (.hookSpecificOutput.additionalContext | startswith("turn-baseline degraded"))' >/dev/null
}

@test "codex: no-op turn on a dirty tree: no receipt demand" {
  turn_entry
  turn_stop
  assert_no_receipt_demand
}

@test "codex: doc-only change and Claude hook state do not require code receipt" {
  ( cd "$PROJECT_DIR" && git show HEAD:app.js > app.js && rm scratch.js )
  turn_entry
  mkdir -p "$PROJECT_DIR/.claude/.reread-state" "$PROJECT_DIR/.pi/.reread-state" "$PROJECT_DIR/.codex/.reread-state"
  for path in .claude/.fail-counter .claude/.reread-state/turn \
    .claude/.review-done-123 .claude/session-surgical \
    .claude/spec-gate-audit.log .pi/.reread-state/turn \
    .codex/.fail-counter .codex/.reread-state/turn .codex/.review-done-123; do
    printf 'state\n' > "$PROJECT_DIR/$path"
  done
  printf 'notes\n' > "$PROJECT_DIR/notes.md"
  turn_stop
  assert_no_receipt_demand
}

@test "codex: another agent's pi runtime output on a no-edit turn: no receipt demand" {
  turn_entry
  mkdir -p "$PROJECT_DIR/.pi/subagent-schedules"
  printf '{}\n' > "$PROJECT_DIR/.pi/subagent-schedules/0001.json"
  turn_stop
  assert_no_receipt_demand
}

@test "codex: a turn that edits a file: receipt demanded" {
  turn_entry
  printf 'edited this turn\n' >> "$PROJECT_DIR/app.js"
  turn_stop
  assert_receipt_demanded
}

@test "codex: a Bash mutation that read-state never saw: receipt demanded" {
  turn_entry
  bash -c 'cd "$1" && rm lib.js' _ "$PROJECT_DIR"
  [ ! -e "$PROJECT_DIR/.codex/.reread-state" ]
  turn_stop
  assert_receipt_demanded
}

@test "codex: commit-and-clean turn: receipt demanded although the tree is clean" {
  turn_entry
  ( cd "$PROJECT_DIR" && git add -A && git commit -q -m work )
  [ -z "$(git -C "$PROJECT_DIR" status --porcelain)" ]
  turn_stop
  assert_receipt_demanded
}

@test "codex: missing baseline (the prompt hook was skipped): receipt demanded" {
  turn_stop
  assert_receipt_demanded
}

@test "codex: malformed prompt JSON voids the baseline: receipt demanded" {
  turn_entry
  run bash "$BASELINE_HOOK" <<<'{"session_id": "sess-1", "prompt": '
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  turn_stop
  assert_receipt_demanded
}

@test "codex: missing baseline, code committed, clean tree: receipt demanded" {
  ( cd "$PROJECT_DIR" && git add -A && git commit -q -m clean-start )
  printf 'edited\n' >> "$PROJECT_DIR/app.js"
  ( cd "$PROJECT_DIR" && git add app.js && git commit -q -m work )
  [ -z "$(git -C "$PROJECT_DIR" status --porcelain)" ]
  turn_stop
  assert_receipt_demanded
}

@test "B9 unreadable or malformed settings block Codex fallback Stop" {
  local file="$PROJECT_DIR/.codex/hooks.json" layout
  ( cd "$PROJECT_DIR" && git add -A && git commit -q -m clean-start )
  for layout in absent present; do
    export TRELLIS_HOME="$BATS_TEST_TMPDIR/stop-home-$layout"
    mkdir -p "$TRELLIS_HOME/state"
    [ "$layout" != present ] || mkdir -p "$TRELLIS_HOME/state/attachments"
    printf '%s\n' '{"native":"/bin/native/companion"}' > "$file"
    chmod 000 "$file"
    [ ! -r "$file" ] || skip 'requires a non-root user to make a settings file unreadable'
    turn_stop
    chmod 600 "$file"
    [ "$status" -eq 0 ] || { echo "unreadable $layout: $status $output"; return 1; }
    printf '%s' "$output" | jq -e '.decision == "block" and (.reason | startswith("turn-baseline:"))' >/dev/null || return 1
    printf '%s\n' '{"hooks":' > "$file"
    turn_stop
    [ "$status" -eq 0 ] || { echo "malformed $layout: $status $output"; return 1; }
    printf '%s' "$output" | jq -e '.decision == "block" and (.reason | startswith("turn-baseline:"))' >/dev/null || return 1
  done
}

@test "T62 Codex native prompt arms a clean committed fallback Stop" {
  local state
  ( cd "$PROJECT_DIR" && git add -A && git commit -q -m clean-start )
  HOOKS_DIR="$(cd "$BATS_TEST_DIRNAME/../../../hooks" && pwd -P)"
  native_prompt_candidate codex
  source "${HOOK%/*}/lib/deps.sh"
  state="$(_se_turn_baseline_arming "$PROJECT_DIR" codex)"
  [ "$state" = native ] || { echo "Codex native candidate: $state"; return 1; }
  turn_stop
  assert_receipt_demanded
}

@test "T62 Codex native fractional prompt timeout is unknown" {
  local file="$PROJECT_DIR/.codex/hooks.json" original="$BATS_TEST_TMPDIR/original.json" state
  HOOKS_DIR="$(cd "$BATS_TEST_DIRNAME/../../../hooks" && pwd -P)"
  native_prompt_candidate codex
  source "${HOOK%/*}/lib/deps.sh"
  state="$(_se_turn_baseline_arming "$PROJECT_DIR" codex)"
  [ "$state" = native ] || { echo "Codex positive control: $state"; return 1; }
  cp "$file" "$original"
  jq '(.hooks.UserPromptSubmit[0].hooks[0].timeout) = 30.5' "$original" > "$file"
  turn_stop
  [ "$status" -eq 0 ] || { echo "fractional Codex timeout: status=$status output=$output"; return 1; }
  printf '%s' "$output" | jq -e '.decision == "block" and (.reason | startswith("turn-baseline:"))' >/dev/null || {
    echo "fractional Codex timeout was not an arming block: $output"; return 1;
  }
}

@test "B9 L2 an escaped native marker blocks Codex fallback Stop" {
  ( cd "$PROJECT_DIR" && git add -A && git commit -q -m clean-start )
  printf '%s\n' '{"note":"\/bin\/native\/companion"}' > "$PROJECT_DIR/.codex/hooks.json"
  turn_stop
  [ "$status" -eq 0 ] || { echo "escaped Codex Stop: $status $output"; return 1; }
  printf '%s' "$output" | jq -e '.decision == "block" and (.reason | startswith("turn-baseline:"))' >/dev/null
}

@test "B9 L1 an unsearchable Codex directory blocks fallback Stop" {
  ( cd "$PROJECT_DIR" && git add -A && git commit -q -m clean-start )
  chmod 600 "$PROJECT_DIR/.codex"
  [ ! -x "$PROJECT_DIR/.codex" ] || { chmod 700 "$PROJECT_DIR/.codex"; skip 'requires non-root permission checks'; }
  run --separate-stderr bash "$HOOK" <<<"$(stop_payload)"
  chmod 700 "$PROJECT_DIR/.codex"
  [ "$status" -eq 0 ] || { echo "unsearchable Codex Stop: $status $output"; return 1; }
  printf '%s' "$output" | jq -e '.decision == "block" and (.reason | startswith("turn-baseline:"))' >/dev/null
}

@test "codex: unarmed project: a clean tree with no baseline passes as before" {
  rm -f "$PROJECT_DIR/.codex/hooks.json"
  ( cd "$PROJECT_DIR" && git add -A && git commit -q -m clean-start )
  turn_stop
  assert_no_receipt_demand
}

@test "codex: a valid-looking baseline whose nonce the hook never logged: receipt demanded" {
  local file line
  turn_entry
  file="$(baseline_file)"
  line="$(cat "$file")"
  printf '%s\n' "$line" | awk '{ $3 = "00000000000000000000000000000000"; print }' > "$file"
  turn_stop
  assert_receipt_demanded
}

@test "codex: the baseline lives in TRELLIS_HOME state at mode 0600" {
  local file
  turn_entry
  file="$(baseline_file)"
  [ "$(ls -l "$file" | cut -c1-10)" = "-rw-------" ]
  [ ! -e "$(git -C "$PROJECT_DIR" rev-parse --path-format=absolute --git-path trellis-turn-baseline)" ]
}

@test "codex: carry: a promptless turn after a clean Stop, with no change: no demand" {
  turn_entry
  turn_stop
  assert_no_receipt_demand
  turn_stop
  assert_no_receipt_demand
}

@test "codex: carry: a promptless turn after a Stop, with code then edited: demand" {
  turn_entry
  turn_stop
  assert_no_receipt_demand
  printf 'edited by a notification turn\n' >> "$PROJECT_DIR/app.js"
  turn_stop
  assert_receipt_demanded
}

@test "codex: carry: the first-ever turn, with no carry and no prompt baseline: demand" {
  [ ! -d "$TRELLIS_HOME/state/turn-baseline" ]
  turn_stop
  assert_receipt_demanded
}

@test "codex: carry: a re-Stop after a blocked Stop, with no change, still demands" {
  turn_entry
  printf 'edited this turn\n' >> "$PROJECT_DIR/app.js"
  turn_stop
  assert_receipt_demanded
  turn_stop
  assert_receipt_demanded
}

@test "T28 Codex consumed prompt is replaced, not retained alongside the carry" {
  local file prompt carry
  turn_entry
  file="$(baseline_file)"
  prompt="$(<"$file")"
  turn_stop
  assert_no_receipt_demand
  carry="$(<"$file")"
  [[ "$carry" = 'trellis-turn-carry v2 '* ]] || { echo "not a carry: $carry"; return 1; }
  [ "$(printf '%s\n' "$carry" | wc -l | tr -d ' ')" = 1 ] || { echo 'consumed prompt was retained'; return 1; }
  [ "$(printf '%s\n' "$prompt" | awk '{print $3}')" != "$(printf '%s\n' "$carry" | awk '{print $3}')" ]
}

@test "T28 Codex replaying a consumed prompt cannot waive the receipt" {
  local file prompt
  turn_entry
  file="$(baseline_file)"
  prompt="$(<"$file")"
  turn_stop
  assert_no_receipt_demand
  # Restore the exact prior line with its original, now-consumed nonce. This
  # tests nonce consumption separately from removal of the baseline file.
  printf '%s\n' "$prompt" > "$file"
  turn_stop
  assert_receipt_demanded
}

@test "T28 Codex consuming one session preserves another session nonce" {
  local file nonce1 nonce2 log
  turn_entry sess-1
  file="$(baseline_file)"
  nonce1="$(awk '{print $3}' "$file")"
  log="${file%/*}/nonces.log"
  turn_entry sess-2
  nonce2="$(awk -v n="$nonce1" '$2 != n {print $2}' "$log")"
  [ "${#nonce2}" -eq 32 ] || { echo 'second session nonce missing'; return 1; }
  turn_stop sess-1
  assert_no_receipt_demand
  ! grep -q " $nonce1\$" "$log" || { echo 'consumed nonce survived'; return 1; }
  grep -q " $nonce2\$" "$log" || { echo 'another session nonce was removed'; return 1; }
}

@test "T28 Codex a nonce from another session cannot validate this prompt" {
  local file nonce1 nonce2 log
  turn_entry sess-1
  file="$(baseline_file)"
  nonce1="$(awk '{print $3}' "$file")"
  log="${file%/*}/nonces.log"
  turn_entry sess-2
  nonce2="$(awk -v n="$nonce1" '$2 != n {print $2}' "$log")"
  [ "${#nonce2}" -eq 32 ] || { echo 'second session nonce missing'; return 1; }
  awk -v n="$nonce2" '{ $3 = n; print }' "$file" > "$file.next" && mv "$file.next" "$file"
  turn_stop sess-1
  assert_receipt_demanded
  grep -q " $nonce2\$" "$log" || { echo 'another session nonce was removed'; return 1; }
}

@test "T28 Codex an unarmed project writes no carry state" {
  rm -f "${PROJECT_DIR:?}/.codex/hooks.json"
  ( cd "$PROJECT_DIR" && git add -A && git commit -qm clean-start )
  turn_stop
  assert_no_receipt_demand
  [ ! -e "$TRELLIS_HOME/state/turn-baseline" ]
}

@test "codex: unarmed project: a dirty tree with no baseline demands, as on base" {
  rm -f "$PROJECT_DIR/.codex/hooks.json"
  turn_stop
  assert_receipt_demanded
}

@test "codex: carry: a prompt baseline takes precedence over the carry" {
  turn_entry
  turn_stop
  assert_no_receipt_demand
  printf 'edited between turns, outside any turn\n' >> "$PROJECT_DIR/app.js"
  turn_entry
  turn_stop
  assert_no_receipt_demand
}

@test "codex: open todos still block an unchanged turn" {
  printf '[{"content":"finish it","status":"pending"}]\n' > "$BATS_TEST_TMPDIR/todos.json"
  export TODOS_FILE="$BATS_TEST_TMPDIR/todos.json"
  turn_entry
  turn_stop
  [ "$status" -eq 0 ]
  printf '%s' "$output" | jq -e '.decision == "block" and (.reason | startswith("TodoWrite:"))' >/dev/null
}

@test "codex: recording the baseline never dirties the tree it measures" {
  local before after
  before="$(git -C "$PROJECT_DIR" status --porcelain=v2 --untracked-files=all)"
  turn_entry
  after="$(git -C "$PROJECT_DIR" status --porcelain=v2 --untracked-files=all)"
  [ "$before" = "$after" ]
  baseline_file >/dev/null
}

@test "codex: both Codex manifests register turn-baseline once on UserPromptSubmit" {
  local manifest
  # T34: the project template routes UserPromptSubmit through the native
  # entry (member turn-baseline); its shell registration is pinned in the
  # legacy surface.
  jq -e '[.hooks.UserPromptSubmit[]?.hooks[]? | .args // [] | select(. == ["hook","event","codex","UserPromptSubmit"])] | length == 1' \
    "$BATS_TEST_DIRNAME/../../../templates/codex-hooks.local.json" >/dev/null || { echo "native UserPromptSubmit not wired once"; return 1; }
  for manifest in "$BATS_TEST_DIRNAME/../../hooks.json" "$BATS_TEST_DIRNAME/../../../legacy-hooks/codex-hooks.local.json"; do
    jq -e '
      [.hooks.UserPromptSubmit[]?.hooks[]?.command | select(test("/turn-baseline\\.sh\"?$"))]
      | length == 1
    ' "$manifest" >/dev/null || { echo "not wired once: $manifest"; return 1; }
    jq -e '[.. | strings | select(contains("turn-baseline.sh"))] | length == 1' \
      "$manifest" >/dev/null || { echo "wired elsewhere too: $manifest"; return 1; }
  done
}

# --- bug #6: non-code dirty status must not run the heavy checks -------------
# Record the compiler inventory and typecheck calls separately. The npm
# stub records any attempt by Stop to start the deferred package test.
suite_project() {
  local fake_bin="$BATS_TEST_TMPDIR/suite-bin" tool
  FULL_LOG="$BATS_TEST_TMPDIR/full-suite.log"
  export FULL_LOG
  : > "$FULL_LOG"
  mkdir -p "$fake_bin" "$PROJECT_DIR/node_modules"
  for tool in npx npm; do
    cat > "$fake_bin/$tool" <<'EOF'
#!/bin/sh
tool=${0##*/}
printf '%s %s\n' "$tool" "$*" >> "$FULL_LOG"
if [ "$tool" = npx ]; then
  case " $* " in *" --listFilesOnly "*)
    for file in "$PWD/app.js" "$PWD/lib.js"; do
      [ ! -f "$file" ] || printf '%s\n' "$file"
    done
  ;; esac
fi
EOF
    chmod +x "$fake_bin/$tool"
  done
  export PATH="$fake_bin:$PATH"
  (
    cd "$PROJECT_DIR" || exit 1
    printf '{"scripts":{"test":"fake-test"}}\n' > package.json
    printf '{"compilerOptions":{"allowJs":true}}\n' > tsconfig.json
    git add -f package.json tsconfig.json
    git commit -q -m "toolchain manifests"
  )
}

# Drop the setup's pre-existing code edits so only the turn's dirt is in play.
clean_code_dirt() {
  ( cd "$PROJECT_DIR" && git show HEAD:app.js > app.js && rm -f scratch.js )
}

assert_no_heavy_checks() {
  [ ! -s "$FULL_LOG" ] || { echo "heavy checks ran:"; cat "$FULL_LOG"; return 1; }
}

assert_heavy_checks_ran() {
  grep -Fxq 'npx --no-install tsc --noEmit' "$FULL_LOG" || { echo "typecheck did not run"; cat "$FULL_LOG"; return 1; }
  ! grep -q '^npm ' "$FULL_LOG" || { echo "Stop invoked the deferred test runner"; cat "$FULL_LOG"; return 1; }
}

# The receipts gate was reached and the only gap was the deferred test suite
# (option A, 2026-12-08): the Stop passes with a systemMessage naming it and
# records it unverified. The deployed Codex hook warns on stderr when no
# verification-receipt lib sits beside it; `run` merges stderr, so the JSON
# document is the last output line.
assert_deferral_recorded_last_line() {
  [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
  printf '%s\n' "$output" | tail -n 1 | jq -e '(has("decision") | not)
    and (.systemMessage | contains("tests deferred to the push gate, not run at Stop: package test script."))' >/dev/null ||
    { echo "not a deferral pass: $output"; return 1; }
  jq -e '.checks_run == 0 and .unverified == "deferred to the push gate" and (.deferred | index("package test script"))' \
    "$PROJECT_DIR/.git/trellis-local/last-verified.json" >/dev/null \
    || { echo "no deferred receipt: $(cat "$PROJECT_DIR/.git/trellis-local/last-verified.json" 2>/dev/null)"; return 1; }
}

@test "codex: bug #6: a doc-only edit on a dirty tree runs no typecheck, lint or test" {
  suite_project
  clean_code_dirt
  turn_entry
  printf 'notes\n' > "$PROJECT_DIR/notes.md"
  turn_stop
  assert_no_receipt_demand
  assert_no_heavy_checks
}

@test "codex: bug #6: a no-op turn with doc-only dirt runs no typecheck, lint or test" {
  suite_project
  clean_code_dirt
  printf 'notes\n' > "$PROJECT_DIR/notes.md"
  turn_entry
  turn_stop
  assert_no_receipt_demand
  assert_no_heavy_checks
}

@test "codex: bug #6: a code edit still runs the checks and reaches the receipts gate" {
  suite_project
  clean_code_dirt
  turn_entry
  printf 'x\n' >> "$PROJECT_DIR/lib.js"
  printf 'notes\n' > "$PROJECT_DIR/notes.md"
  turn_stop
  assert_heavy_checks_ran
  assert_deferral_recorded_last_line
}

@test "codex: bug #6: a committed code change plus doc dirt still runs the checks" {
  suite_project
  clean_code_dirt
  turn_entry
  printf 'x\n' >> "$PROJECT_DIR/lib.js"
  ( cd "$PROJECT_DIR" && git add lib.js && git commit -q -m "code change" )
  printf 'notes\n' > "$PROJECT_DIR/notes.md"
  turn_stop
  assert_heavy_checks_ran
  assert_deferral_recorded_last_line
}

@test "codex: bug #6: pre-existing dirty code does not rerun checks on a known no-op turn" {
  suite_project
  turn_entry
  turn_stop
  assert_no_receipt_demand
  assert_no_heavy_checks
}

@test "codex: bug #6: committed code with a clean tree still runs checks" {
  suite_project
  clean_code_dirt
  turn_entry
  printf 'new code\n' >> "$PROJECT_DIR/lib.js"
  ( cd "$PROJECT_DIR" && git add lib.js && git commit -q -m "code committed this turn" )
  turn_stop
  assert_heavy_checks_ran
  assert_deferral_recorded_last_line
}

@test "codex: bug #6: a committed code-to-doc rename plus doc dirt still runs checks" {
  suite_project
  clean_code_dirt
  turn_entry
  ( cd "$PROJECT_DIR" && git mv lib.js guide.md && git commit -q -m "rename code to doc" )
  printf 'notes\n' > "$PROJECT_DIR/notes.md"
  turn_stop
  assert_heavy_checks_ran
  assert_deferral_recorded_last_line
}

@test "codex: bug #6: a new doc in a new directory runs no typecheck, lint or test" {
  suite_project
  clean_code_dirt
  turn_entry
  mkdir -p "$PROJECT_DIR/docs/new"
  printf 'notes\n' > "$PROJECT_DIR/docs/new/guide.md"
  turn_stop
  assert_no_receipt_demand
  assert_no_heavy_checks
}

@test "codex: bug #6: a staged code-to-doc rename still runs the checks" {
  suite_project
  clean_code_dirt
  turn_entry
  ( cd "$PROJECT_DIR" && git mv lib.js guide.md )
  turn_stop
  assert_heavy_checks_ran
}

@test "codex: bug #6: an unknown baseline keeps the checks on doc-only dirt" {
  suite_project
  clean_code_dirt
  printf 'notes\n' > "$PROJECT_DIR/notes.md"
  turn_stop
  assert_heavy_checks_ran
}
