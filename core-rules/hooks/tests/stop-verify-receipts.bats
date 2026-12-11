#!/usr/bin/env bats
# Tests for stop-verify.sh — the receipts gate (Step 5, structural
# done-detection). The gate is reached only on a DIRTY tree (clean-tree pure-chat
# turns exit 0 earlier), with no open todos and all configured checks passing.
#
# The receipt is what stop-verify itself records, on every harness (Claude,
# Codex, pi, antigravity): checks it ran and passed on this Stop, or
# <git-dir>/trellis-local/last-verified.json matching the tree. dod-receipt and
# follow-ups markers in chat are inert. A code change in a repo with no checks
# configured passes with an "unverified" receipt (owner ruling 2026-12-07);
# checks that exist but cannot run (dependencies missing, tool missing) still
# block with step "receipts". A test suite, a Cargo build or a check Stop
# cannot bound is deferred to the push gate by design (option A, 2026-12-08):
# when every check that ran passed, the Stop passes and records an unverified
# receipt naming what was deferred; the push gate guard (process-gate
# check-tests.sh) then refuses that head until it has run them.
#
# PORTABLE: no absolute machine paths (mirror-clean for the public template).
# PROJECT_DIR is a fresh git repo per test (helpers.setup_project_dir). The only
# changed file in each dirty turn is a genuine non-doc file (app.js).

load helpers

HOOK="$HOOKS_DIR/stop-verify.sh"

setup() {
  export TRELLIS_ROOT="$(cd "$HOOKS_DIR/../.." && pwd -P)"
  setup_project_dir
}

teardown() {
  teardown_project_dir
}

# Ensure no open todos so the Step-1 TodoWrite gate never fires first.
seed_todos_none() {
  rm -f "$PROJECT_DIR/.claude/todos.json"
}

# Dirty the tree with a genuine NON-DOC file. The receipts gate's doc-only skip
# filters .md/.mdx/.rst/.txt; a .js file keeps NONDOC_COUNT>0 so the gate runs.
make_dirty_code() {
  echo "function add(a, b){ return a + b }" > "$PROJECT_DIR/app.js"
}

# Dirty the tree with ONLY doc files → receipts gate's doc-only skip applies.
make_dirty_docs() {
  echo "# notes" > "$PROJECT_DIR/NOTES.md"
}

# A configured check that cannot run: an ESLint config and declared
# dependencies with no node_modules make stop-verify report "dependencies not
# installed". (The test script alone is a deferral, which passes.) Both files
# are excluded from Git so they never count as changed files themselves.
make_checks_unrunnable() {
  local project="${1:-$PROJECT_DIR}"
  printf '{"name":"unrunnable-fx","scripts":{"test":"node -e \\"process.exit(0)\\""},"devDependencies":{"left-pad":"1.3.0"}}\n' > "$project/package.json"
  printf '{}\n' > "$project/.eslintrc.json"
  mkdir -p "$project/.git/info"
  printf 'package.json\n.eslintrc.json\n' >> "$project/.git/info/exclude"
}

# A configured check that Stop runs and that passes: Biome from the
# package's node_modules/.bin, with no test script, so nothing is deferred.
# $1, when given, is the shim's body (default: exit 0).
make_checks_passing() {
  mkdir -p "$PROJECT_DIR/node_modules/.bin"
  printf '{"name":"p37-fx"}\n' > "$PROJECT_DIR/package.json"
  printf '{}\n' > "$PROJECT_DIR/biome.json"
  printf '#!/bin/sh\n%s\n' "${1:-exit 0}" > "$PROJECT_DIR/node_modules/.bin/biome"
  chmod +x "$PROJECT_DIR/node_modules/.bin/biome"
  printf 'node_modules/\npackage.json\nbiome.json\n' >> "$PROJECT_DIR/.git/info/exclude"
}

# A package whose only check is its test suite, which Stop defers.
make_checks_deferred() {
  mkdir -p "$PROJECT_DIR/node_modules"
  printf '{"name":"deferred-fx","scripts":{"test":"node -e \\"process.exit(0)\\""}}\n' > "$PROJECT_DIR/package.json"
  printf 'node_modules/\npackage.json\n' >> "$PROJECT_DIR/.git/info/exclude"
}

# A filled dod-receipt plus follow-ups marker, the text that used to satisfy
# the gate.
MARKER_MSG='Done. <!-- dod-receipt cmd="npm test" exit=0 diff="+1/-0 (1 files)" --> <!-- follow-ups: none -->'

write_transcript_with_marker() {
  jq -nc --arg m "$MARKER_MSG" '{type:"user",message:{role:"user",content:"please implement add()"}}, {type:"assistant",message:{role:"assistant",content:$m}}' > "$1"
}

assert_143_stop_block() {
  if [ "$1" = "$HOOKS_DIR/stop-verify.sh" ]; then [ "$status" -eq 2 ]; else [ "$status" -eq 0 ]; fi
  printf '%s' "$output" | jq -e --arg prefix "$2" '.decision == "block" and (.reason | startswith($prefix))' >/dev/null
}

assert_no_block() {
  [ "$status" -eq 0 ] || { echo "status=$status output=$output"; return 1; }
  [[ "$output" != *'"decision":"block"'* ]] || { echo "unexpected block: $output"; return 1; }
}

# Run one harness path: claude | codex | pi | antigravity.
run_harness() {
  local harness="$1" payload="${2:-{\}}"
  case "$harness" in
    claude) run env CLAUDE_PROJECT_DIR="$PROJECT_DIR" TRELLIS_HOME="$BATS_TEST_TMPDIR/th" bash "$HOOKS_DIR/stop-verify.sh" <<<"$payload" ;;
    codex) run env CLAUDE_PROJECT_DIR="$PROJECT_DIR" CODEX_PROJECT_DIR="$PROJECT_DIR" TRELLIS_HOME="$BATS_TEST_TMPDIR/th" bash "$CODEX_HOOKS_DIR/stop-verify.sh" <<<"$payload" ;;
    pi|antigravity) run env TRELLIS_HARNESS="$harness" CLAUDE_PROJECT_DIR="$PROJECT_DIR" CODEX_PROJECT_DIR="$PROJECT_DIR" TRELLIS_HOME="$BATS_TEST_TMPDIR/th" bash "$CODEX_HOOKS_DIR/stop-verify.sh" <<<"$payload" ;;
  esac
}

LV() { printf '%s/.git/trellis-local/last-verified.json' "$PROJECT_DIR"; }

@test "R2 L1: non-Git Stop policy is documented accurately and remains fail-closed" {
  local candidate outside="$BATS_TEST_TMPDIR/not-a-worktree"
  mkdir -p "$outside"
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    # A comment-only fix: prevent the old promise from returning while pinning
    # the actual behavior and the valid-worktree negative case beside it.
    if grep -Fq "If git isn't here, fall through" "$candidate"; then
      echo "stale non-Git fall-through promise: $candidate" >&2
      return 1
    fi
    run env CLAUDE_PROJECT_DIR="$outside" CODEX_PROJECT_DIR="$outside" bash "$candidate" \
      <<<'{"last_assistant_message":"Done. <!-- dod-receipt cmd=fixture exit=0 diff=+1 --> <!-- follow-ups: none -->"}'
    assert_143_stop_block "$candidate" 'git changed files:'
    run env CLAUDE_PROJECT_DIR="$PROJECT_DIR" CODEX_PROJECT_DIR="$PROJECT_DIR" bash "$candidate" <<<'{}'
    [ "$status" -eq 0 ]; [[ "$output" != *'"decision":"block"'* ]]
  done
}

@test "143-stop unborn staged code requires a receipt and staged docs stay exempt" {
  local project="$BATS_TEST_TMPDIR/unborn-code" docs="$BATS_TEST_TMPDIR/unborn-docs" candidate
  mkdir -p "$project" "$docs"
  git -C "$project" init -q
  git -C "$docs" init -q
  make_checks_unrunnable "$project"
  make_checks_unrunnable "$docs"
  export CLAUDE_PROJECT_DIR="$project" CODEX_PROJECT_DIR="$project"
  printf 'const x = 1;\n' > "$project/app.js"
  git -C "$project" add app.js
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    run bash "$candidate" <<<'{"last_assistant_message":"Done."}'
    assert_143_stop_block "$candidate" 'receipts:'
  done
  export CLAUDE_PROJECT_DIR="$docs" CODEX_PROJECT_DIR="$docs"
  printf '# documentation\n' > "$docs/readme.md"
  git -C "$docs" add readme.md
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    run bash "$candidate" <<<'{"last_assistant_message":"Done."}'
    assert_no_block
  done
}

@test "143-stop code-to-doc rename requires a receipt but doc-only rename does not" {
  local project="$BATS_TEST_TMPDIR/rename" candidate
  mkdir -p "$project/src" "$project/docs"
  git -C "$project" init -q
  git -C "$project" config user.name 'Trellis CI'
  git -C "$project" config user.email ci-bats@trellis.test
  git -C "$project" config diff.renames true
  printf 'const x = 1;\n' > "$project/src/app.ts"
  printf '# notes\n' > "$project/docs/old.md"
  git -C "$project" add .
  git -C "$project" commit -qm seed
  make_checks_unrunnable "$project"
  export CLAUDE_PROJECT_DIR="$project" CODEX_PROJECT_DIR="$project"
  git -C "$project" mv docs/old.md docs/new.md
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    run bash "$candidate" <<<'{"last_assistant_message":"Done."}'
    [ "$status" -eq 0 ]
    [[ "$output" != *'"decision":"block"'* ]] || false
  done
  git -C "$project" mv src/app.ts docs/app.md
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    run bash "$candidate" <<<'{"last_assistant_message":"Done."}'
    assert_143_stop_block "$candidate" 'receipts:'
  done
}

@test "143-stop unreadable git changed files cannot waive a receipt, and a marker cannot either" {
  local bin="$BATS_TEST_TMPDIR/no-git" candidate
  mkdir -p "$bin"
  printf '#!/bin/sh\nexit 127\n' > "$bin/git"
  chmod +x "$bin/git"
  export CODEX_PROJECT_DIR="$PROJECT_DIR"
  make_dirty_code
  make_checks_unrunnable
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    run env PATH="$bin:$PATH" bash "$candidate" <<<'{"last_assistant_message":"Done."}'
    assert_143_stop_block "$candidate" 'git changed files:'
    run bash "$candidate" <<<"$(jq -nc --arg m "$MARKER_MSG" '{last_assistant_message: $m}')"
    assert_143_stop_block "$candidate" 'receipts:'
  done
}

# =========================================================================
# P37 on every harness: hook-executed checks are the receipt; no marker needed.
# =========================================================================

@test "P37: every harness passes a code change on hook-run checks with no marker and writes last-verified.json" {
  seed_todos_none
  make_dirty_code
  make_checks_passing
  local h
  for h in claude codex pi antigravity; do
    rm -rf "$PROJECT_DIR/.git/trellis-local"
    # A session id: Pi treats a Stop without one as an untrusted baseline,
    # whose unknown commits are deferred to the push gate.
    run_harness "$h" "{\"session_id\":\"s-$h\",\"last_assistant_message\":\"All checks green and ready.\"}"
    [ "$status" -eq 0 ] || { echo "$h: $status $output"; return 1; }
    [ -z "$output" ] || { echo "$h unexpected output: $output"; return 1; }
    [ -f "$(LV)" ] || { echo "$h: no last-verified.json"; return 1; }
    jq -e --arg h "$h" '.schema_version == 1 and .checks_run >= 1 and (.tree_fingerprint | length > 10) and (has("unverified") | not)' "$(LV)" >/dev/null \
      || { echo "$h: bad record $(cat "$(LV)")"; return 1; }
  done
}

@test "P37: a last-verified.json matching the tree satisfies the gate with no checks run" {
  seed_todos_none
  make_dirty_code
  run_harness claude '{}'
  assert_no_block
  [[ "$output" == *unverified* ]] || false
  # Promote the recorded unverified receipt into a verified one for the same
  # tree: the gate must now pass silently on it.
  local tmp="$BATS_TEST_TMPDIR/lv.json"
  jq '.checks_run = 1 | .commands = ["npm test"] | del(.unverified)' "$(LV)" > "$tmp"
  cat "$tmp" > "$(LV)"
  run_harness claude '{}'
  [ "$status" -eq 0 ] || { echo "$status $output"; return 1; }
  [[ "$output" != *unverified* ]] || { echo "matching record ignored: $output"; return 1; }
  # A different tree no longer matches: back to the unverified advisory.
  echo "// more" >> "$PROJECT_DIR/app.js"
  run_harness claude '{}'
  assert_no_block
  [[ "$output" == *unverified* ]] || false
}

# =========================================================================
# No checks configured: never block; record the receipt as unverified.
# =========================================================================

@test "no checks configured: a code change passes on every harness and records an unverified receipt" {
  seed_todos_none
  make_dirty_code
  local h
  for h in claude codex pi antigravity; do
    rm -rf "$PROJECT_DIR/.git/trellis-local"
    # A session id: Pi treats a Stop without one as an untrusted baseline.
    run_harness "$h" "{\"session_id\":\"s-$h\",\"last_assistant_message\":\"All done.\"}"
    assert_no_block
    [[ "$output" == *"receipt recorded as unverified"* ]] || { echo "$h: no unverified advisory: $output"; return 1; }
    jq -e '.schema_version == 1 and .checks_run == 0 and .unverified == "no checks configured" and .commands == [] and (.tree_fingerprint | length > 10)' "$(LV)" >/dev/null \
      || { echo "$h: bad record $(cat "$(LV)" 2>/dev/null)"; return 1; }
  done
}

@test "no checks configured: an unverified receipt never counts as verification" {
  seed_todos_none
  make_dirty_code
  run_harness claude '{}'
  assert_no_block
  jq -e '.checks_run == 0' "$(LV)" >/dev/null
  # Same tree, but now a check exists that cannot run: the unverified record
  # must not satisfy the gate.
  make_checks_unrunnable
  run_harness claude '{}'
  assert_143_stop_block "$HOOKS_DIR/stop-verify.sh" 'receipts:'
}

@test "no checks configured: removing a tracked test script does not earn the unverified pass" {
  seed_todos_none
  printf '{"name":"fx","scripts":{"test":"node -e \\"process.exit(0)\\""}}\n' > "$PROJECT_DIR/package.json"
  git -C "$PROJECT_DIR" add package.json
  git -C "$PROJECT_DIR" -c user.name=t -c user.email=t@t commit -qm seed
  make_dirty_code
  printf '{"name":"fx"}\n' > "$PROJECT_DIR/package.json"
  local h
  for h in claude codex; do
    run_harness "$h" '{}'
    printf '%s' "$output" | jq -e '.decision == "block" and (.reason | startswith("receipts:")) and (.reason | test("changed a check configuration file"))' >/dev/null \
      || { echo "$h: $status $output"; return 1; }
  done
  # A new manifest with no checks cannot have removed one: unverified pass.
  git -C "$PROJECT_DIR" rm -q --cached package.json
  git -C "$PROJECT_DIR" -c user.name=t -c user.email=t@t commit -qm drop
  run_harness claude '{}'
  assert_no_block
  [[ "$output" == *"receipt recorded as unverified"* ]] || false
}

@test "no checks configured: a subtree with no checks does not skip the repository's checks" {
  seed_todos_none
  printf '{"name":"root","scripts":{"test":"node -e \\"process.exit(0)\\""}}\n' > "$PROJECT_DIR/package.json"
  git -C "$PROJECT_DIR" add package.json
  git -C "$PROJECT_DIR" -c user.name=t -c user.email=t@t commit -qm seed
  mkdir -p "$PROJECT_DIR/pkg"
  printf '{"name":"sub"}\n' > "$PROJECT_DIR/pkg/package.json"
  git -C "$PROJECT_DIR" add pkg/package.json
  git -C "$PROJECT_DIR" -c user.name=t -c user.email=t@t commit -qm sub
  echo "x = 1" > "$PROJECT_DIR/pkg/app.js"
  run_harness claude '{}'
  printf '%s' "$output" | jq -e '.decision == "block" and (.reason | startswith("receipts:")) and (.reason | test("subtree"))' >/dev/null \
    || { echo "$status $output"; return 1; }
}

@test "no checks configured: a deferred native Stop stages the unverified receipt and publishes nothing" {
  seed_todos_none
  make_dirty_code
  local token stage="$BATS_TEST_TMPDIR/stop-tmp" h
  token=$(printf '%032x' 7)
  for h in claude codex; do
    rm -rf "$PROJECT_DIR/.git/trellis-local" "$stage"
    mkdir -p "$stage" && chmod 700 "$stage"
    case "$h" in
      claude) run env CLAUDE_PROJECT_DIR="$PROJECT_DIR" TRELLIS_HOME="$BATS_TEST_TMPDIR/th" TRELLIS_NATIVE_STOP_DEFER="$token" TRELLIS_NATIVE_STOP_TMP_ROOT="$stage" bash "$HOOKS_DIR/stop-verify.sh" <<<'{}' ;;
      codex) run env CLAUDE_PROJECT_DIR="$PROJECT_DIR" CODEX_PROJECT_DIR="$PROJECT_DIR" TRELLIS_HOME="$BATS_TEST_TMPDIR/th" TRELLIS_NATIVE_STOP_DEFER="$token" TRELLIS_NATIVE_STOP_TMP_ROOT="$stage" bash "$CODEX_HOOKS_DIR/stop-verify.sh" <<<'{}' ;;
    esac
    assert_no_block
    [[ "$output" == *"receipt recorded as unverified"* ]] || { echo "$h: $output"; return 1; }
    [ ! -e "$(LV)" ] || { echo "$h: deferred Stop published last-verified.json before the batch was accepted"; return 1; }
    jq -e '.checks_run == 0 and .unverified == "no checks configured"' "$stage/t30-deferred.$token/last-verified.json" >/dev/null \
      || { echo "$h: nothing staged: $(ls -la "$stage/t30-deferred.$token" 2>&1)"; return 1; }
  done
}

# Arm the project as an attached one: its settings register turn-baseline.sh,
# so a Stop with no prompt baseline reads the turn as unknown, never as docs.
arm_project() {
  mkdir -p "$PROJECT_DIR/.claude"
  printf '{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"x/turn-baseline.sh"}]}]}}\n' \
    > "$PROJECT_DIR/.claude/settings.local.json"
  printf '/.claude/settings.local.json\n' >> "$PROJECT_DIR/.git/info/exclude"
}

@test "no checks configured: commits that could not be inspected do not earn the unverified pass" {
  seed_todos_none
  arm_project
  printf '{"name":"fx","scripts":{"test":"node -e \\"process.exit(1)\\""}}\n' > "$PROJECT_DIR/package.json"
  git -C "$PROJECT_DIR" add package.json
  git -C "$PROJECT_DIR" -c user.name=t -c user.email=t@t commit -qm seed
  # With no prompt baseline the turn's commits are unknown; one of them
  # removed the failing test script.
  git -C "$PROJECT_DIR" rm -q package.json
  make_dirty_code
  git -C "$PROJECT_DIR" add app.js
  git -C "$PROJECT_DIR" -c user.name=t -c user.email=t@t commit -qm 'drop the checks'
  run_harness claude '{"session_id":"s-unknown"}'
  assert_143_stop_block "$HOOKS_DIR/stop-verify.sh" 'receipts:'
  [[ "$output" == *"commits could not be inspected"* ]] || { echo "$output"; return 1; }
  [ ! -e "$(LV)" ]
  # Pi with no trustworthy session baseline reads its commits as unknown too,
  # armed or not.
  git -C "$PROJECT_DIR" rm -q --cached .claude/settings.local.json 2>/dev/null || true
  rm -f "$PROJECT_DIR/.claude/settings.local.json"
  run_harness pi '{}'
  printf '%s' "$output" | jq -e '.decision == "block" and (.reason | startswith("receipts:")) and (.reason | test("commits could not be inspected"))' >/dev/null \
    || { echo "pi: $status $output"; return 1; }
}

@test "no checks configured: deleting a tracked uv.lock does not earn the unverified pass" {
  seed_todos_none
  printf 'version = 1\n' > "$PROJECT_DIR/uv.lock"
  git -C "$PROJECT_DIR" add uv.lock
  git -C "$PROJECT_DIR" -c user.name=t -c user.email=t@t commit -qm seed
  rm "$PROJECT_DIR/uv.lock"
  make_dirty_code
  run_harness claude '{}'
  printf '%s' "$output" | jq -e '.decision == "block" and (.reason | startswith("receipts:")) and (.reason | test("changed a check configuration file"))' >/dev/null \
    || { echo "$status $output"; return 1; }
}

@test "receipts: a tree that changed while the checks ran is neither verified nor carried" {
  seed_todos_none
  arm_project
  local runs="$BATS_TEST_TMPDIR/runs"
  # The check rewrites app.js while it runs.
  make_checks_passing "printf x >> '$runs'; printf 'BROKEN_UNVERIFIED\\n' > app.js"
  make_dirty_code
  run_harness claude '{"session_id":"s-moved"}'
  assert_143_stop_block "$HOOKS_DIR/stop-verify.sh" 'receipts:'
  [[ "$output" == *"changed while the checks ran"* ]] || { echo "$output"; return 1; }
  [ "$(cat "$runs")" = x ]
  [ ! -e "$(LV)" ]
  # No carry was published for the mutated tree: the next Stop runs the checks
  # again, and on a tree that now holds still they pass. With no baseline the
  # armed turn's commits are unknown, so they are deferred to the push gate:
  # an unverified deferred record, never a verified one.
  run_harness claude '{"session_id":"s-moved"}'
  [ "$(cat "$runs")" = xx ] || { echo "checks not re-run: runs=$(cat "$runs") $output"; return 1; }
  assert_no_block
  jq -e '.checks_run == 0 and .unverified == "deferred to the push gate" and .deferred == ["checks for committed paths"]' "$(LV)" >/dev/null \
    || { echo "record: $(cat "$(LV)")"; return 1; }
}

@test "receipts: a change after the checks passed leaves no carry for the next Stop" {
  seed_todos_none
  arm_project
  local runs="$BATS_TEST_TMPDIR/runs" once="$BATS_TEST_TMPDIR/late-once"
  make_checks_passing "exec sh node_modules/late.sh"
  # The check passes and exits at once, leaving a detached child that edits
  # app.js as soon as the Stop has recorded its receipt, before the Stop exits.
  cat > "$PROJECT_DIR/node_modules/late.sh" <<EOF
printf x >> '$runs'
if [ ! -e '$once' ]; then
  : > '$once'
  ( i=0; while [ ! -e '$(LV)' ] && [ \$i -lt 1000 ]; do sleep 0.005; i=\$((i+1)); done; printf 'LATE\\n' > app.js ) </dev/null >/dev/null 2>&1 &
fi
exit 0
EOF
  make_dirty_code
  run_harness claude '{"session_id":"s-late"}'
  assert_no_block
  local i=0
  until [ "$(cat "$PROJECT_DIR/app.js")" = LATE ] || [ $i -ge 100 ]; do sleep 0.05; i=$((i+1)); done
  [ "$(cat "$PROJECT_DIR/app.js")" = LATE ]
  # The carry, if any, names the tree the checks passed on, so the late edit
  # is a change: the next Stop runs the checks again.
  run_harness claude '{"session_id":"s-late"}'
  [ "$(cat "$runs")" = xx ] || { echo "late edit certified without a re-run: runs=$(cat "$runs") $output"; return 1; }
}

@test "no checks configured: a degraded deferred Stop stages no receipt, unverified included" {
  seed_todos_none
  make_dirty_code
  local token stage="$BATS_TEST_TMPDIR/stop-tmp" h hooks state key
  token=$(printf '%032x' 9)
  for h in claude codex; do
    hooks="$HOOKS_DIR"; [ "$h" = claude ] || hooks="$CODEX_HOOKS_DIR"
    rm -rf "$PROJECT_DIR/.git/trellis-local" "$stage" "$BATS_TEST_TMPDIR/th"
    mkdir -p "$stage" && chmod 700 "$stage"
    # Unarmed repo whose turn state exists but is poisoned for this session:
    # the nonce state is degraded.
    state="$(TRELLIS_HOME="$BATS_TEST_TMPDIR/th" bash -c 'source "$1"; _se_turn_state_dir "$2"' _ "$hooks/lib/deps.sh" "$PROJECT_DIR")"
    key="$(bash -c 'source "$1"; _se_state_key "" "$2"' _ "$hooks/lib/deps.sh" s-degraded)"
    mkdir -p "$state" && chmod 700 "$state"
    bash -c 'source "$1"; _se_turn_poison "$2" "$3"' _ "$hooks/lib/deps.sh" "$state" "$h.$key"
    run env CLAUDE_PROJECT_DIR="$PROJECT_DIR" CODEX_PROJECT_DIR="$PROJECT_DIR" TRELLIS_HOME="$BATS_TEST_TMPDIR/th" \
      TRELLIS_NATIVE_STOP_DEFER="$token" TRELLIS_NATIVE_STOP_TMP_ROOT="$stage" bash "$hooks/stop-verify.sh" <<<'{"session_id":"s-degraded"}'
    assert_no_block
    [ "$(sed -n 5p "$stage/t30-deferred.$token/binding")" = degraded ] || { echo "$h: not degraded: $(cat "$stage/t30-deferred.$token/binding")"; return 1; }
    # Native PendingStop accepts a degraded Stop only when it staged exactly
    # binding and consumed.
    [ "$(ls -A "$stage/t30-deferred.$token" | sort | tr '\n' ' ')" = "binding consumed " ] \
      || { echo "$h: degraded Stop staged success state: $(ls -A "$stage/t30-deferred.$token")"; return 1; }
    [ ! -e "$(LV)" ]
    [[ "$output" == *"no receipt recorded"* ]] || { echo "$h: $output"; return 1; }
  done
}

@test "receipts: PROCESS_GATE_NO_RECEIPTS=1 passes passing checks in a non-Git directory" {
  local nongit="$BATS_TEST_TMPDIR/not-a-repo" h hooks
  mkdir -p "$nongit/node_modules"
  printf '{"name":"nongit-fx","scripts":{"test":"node -e \\"process.exit(0)\\""}}\n' > "$nongit/package.json"
  for h in claude codex; do
    hooks="$HOOKS_DIR"; [ "$h" = claude ] || hooks="$CODEX_HOOKS_DIR"
    run env CLAUDE_PROJECT_DIR="$nongit" CODEX_PROJECT_DIR="$nongit" TRELLIS_HOME="$BATS_TEST_TMPDIR/th" PROCESS_GATE_NO_RECEIPTS=1 \
      bash "$hooks/stop-verify.sh" <<<'{}'
    assert_no_block
    # Without the opt-out the Stop still fails closed: no Git view, no receipt.
    # (stderr carries a durable-evidence note; the decision is on stdout.)
    run env CLAUDE_PROJECT_DIR="$nongit" CODEX_PROJECT_DIR="$nongit" TRELLIS_HOME="$BATS_TEST_TMPDIR/th" \
      bash -c 'bash "$1" 2>/dev/null <<<"{}"' _ "$hooks/stop-verify.sh"
    assert_143_stop_block "$hooks/stop-verify.sh" 'git changed files:'
  done
}

@test "receipts: an edit after a last-verified.json match leaves no carry for the next Stop" {
  seed_todos_none
  make_dirty_code
  run_harness claude '{"session_id":"s-match"}'
  assert_no_block
  arm_project
  # Promote the unverified record into a verified one for this tree, as P37.
  local tmp="$BATS_TEST_TMPDIR/lv.json" shim="$BATS_TEST_TMPDIR/shim" trigger="$BATS_TEST_TMPDIR/edit-once"
  jq '.checks_run = 1 | .commands = ["npm test"] | del(.unverified)' "$(LV)" > "$tmp"
  cat "$tmp" > "$(LV)"
  # A prompt baseline that differs from this tree (an extra file, removed
  # again), so the Stop below reads a changed turn whose range it can
  # inspect. With no baseline an armed Stop defers the unknown commits to the
  # push gate, and a deferral never matches a record.
  printf 'x\n' > "$PROJECT_DIR/extra.js"
  run env CLAUDE_PROJECT_DIR="$PROJECT_DIR" TRELLIS_HOME="$BATS_TEST_TMPDIR/th" bash "$HOOKS_DIR/turn-baseline.sh" \
    <<<"$(jq -nc --arg cwd "$PROJECT_DIR" '{session_id: "s-match", cwd: $cwd, hook_event_name: "UserPromptSubmit", prompt: "go"}')"
  [ "$status" -eq 0 ] && [ -z "$output" ] || { echo "turn-baseline: $status $output"; return 1; }
  rm "$PROJECT_DIR/extra.js"
  # The edit lands after the record matched and before the Stop exits: the
  # gate's own rm of the fail counter makes it.
  mkdir -p "$shim"
  cat > "$shim/rm" <<EOF
#!/bin/sh
for a in "\$@"; do
  case "\$a" in
    */.fail-counter) if [ -e '$trigger' ]; then /bin/rm -f '$trigger'; printf 'LATE\\n' > '$PROJECT_DIR/app.js'; fi ;;
  esac
done
exec /bin/rm "\$@"
EOF
  chmod +x "$shim/rm"
  : > "$trigger"
  run env PATH="$shim:$PATH" CLAUDE_PROJECT_DIR="$PROJECT_DIR" TRELLIS_HOME="$BATS_TEST_TMPDIR/th" bash "$HOOK" <<<'{"session_id":"s-match"}'
  [ "$status" -eq 0 ] || { echo "$status $output"; return 1; }
  [[ "$output" != *unverified* ]] || { echo "matching record ignored: $output"; return 1; }
  [ ! -e "$trigger" ] && [ "$(cat "$PROJECT_DIR/app.js")" = LATE ] || { echo "edit did not land"; return 1; }
  # No carry for the edited tree: the next Stop reads the turn as unknown and
  # the edit, which no record covers, still owes a receipt.
  run_harness claude '{"session_id":"s-match"}'
  assert_143_stop_block "$HOOKS_DIR/stop-verify.sh" 'receipts:' || { echo "late edit carried as the baseline: $status $output"; return 1; }
}

@test "no checks configured: a doc-only change records no receipt" {
  seed_todos_none
  make_dirty_docs
  run_harness claude '{}'
  assert_no_block
  [ ! -e "$(LV)" ]
}

# =========================================================================
# Deferral is not failure (option A, 2026-12-08): the only gap is a check
# deferred to the push gate by design. Pass, name it, record it unverified.
# =========================================================================

# The deferred record's shape: the no-checks shape plus the deferral fields.
assert_deferred_record() {
  jq -e --argjson names "$1" --argjson clean "$2" '
    .schema_version == 1 and .checks_run == 0 and .commands == [] and .stop_key == ""
    and .unverified == "deferred to the push gate" and .deferred == $names and .tree_clean == $clean
    and (.tree_fingerprint | length > 10) and .head == (.tree_fingerprint | split(" ")[0])' "${3:-$(LV)}" >/dev/null \
    || { echo "bad deferred record: $(cat "${3:-$(LV)}" 2>/dev/null)"; return 1; }
}

@test "deferral: deferred tests alone pass on every harness, name the deferral and record an unverified receipt" {
  seed_todos_none
  make_dirty_code
  make_checks_deferred
  local h
  for h in claude codex pi antigravity; do
    rm -rf "$PROJECT_DIR/.git/trellis-local"
    run_harness "$h" "{\"session_id\":\"s-$h\",\"last_assistant_message\":\"All done.\"}"
    assert_no_block || { echo "$h"; return 1; }
    [[ "$output" == *"stop-verify: tests deferred to the push gate, not run at Stop: package test script."* ]] \
      || { echo "$h: deferral not named: $output"; return 1; }
    [[ "$output" == *"every check that ran at Stop passed; the checks named above are deferred to the push gate, which must run them before this work is pushed; receipt recorded as unverified (deferred to the push gate). Task completion is unverified until the push gate passes"* ]] \
      || { echo "$h: deferral advisory: $output"; return 1; }
    [[ "$output" != *"no typecheck/lint/test configured"* ]] || { echo "$h: read as no checks: $output"; return 1; }
    assert_deferred_record '["package test script"]' false || { echo "$h"; return 1; }
  done
}

@test "deferral: checks that ran and passed plus deferred tests pass, but write and reuse no pass receipt" {
  seed_todos_none
  make_dirty_code
  local runs="$BATS_TEST_TMPDIR/runs"
  make_checks_passing "printf x >> '$runs'; exit 0"
  printf '{"name":"p37-fx","scripts":{"test":"node -e \\"process.exit(0)\\""}}\n' > "$PROJECT_DIR/package.json"
  run_harness claude '{"session_id":"s-both"}'
  assert_no_block
  [ "$(cat "$runs")" = x ]
  [[ "$output" == *"tests deferred to the push gate"* ]] || { echo "$output"; return 1; }
  assert_deferred_record '["package test script"]' false
  # No pass receipt in the reuse store, so the same tree re-runs its checks.
  [ -z "$(ls -A "$BATS_TEST_TMPDIR/th/state/stop-receipts" 2>/dev/null)" ] \
    || { echo "pass receipt written: $(ls -la "$BATS_TEST_TMPDIR/th/state/stop-receipts")"; return 1; }
  run_harness claude '{"session_id":"s-both"}'
  assert_no_block
  [ "$(cat "$runs")" = xx ] || { echo "checks reused across a deferral: runs=$(cat "$runs")"; return 1; }
}

@test "deferral: a verified last-verified.json for the same tree is not reused across a deferral" {
  seed_todos_none
  make_dirty_code
  make_checks_deferred
  run_harness claude '{"session_id":"s-lv"}'
  assert_no_block
  # Promote the deferred record into a verified one for this tree. A deferral
  # must neither match it nor leave it in place.
  local tmp="$BATS_TEST_TMPDIR/lv.json"
  jq '.checks_run = 1 | .commands = ["npm test"] | del(.unverified, .deferred, .tree_clean)' "$(LV)" > "$tmp"
  cat "$tmp" > "$(LV)"
  run_harness claude '{"session_id":"s-lv"}'
  assert_no_block
  [[ "$output" == *"receipt recorded as unverified (deferred to the push gate)"* ]] \
    || { echo "verified record reused across a deferral: $output"; return 1; }
  assert_deferred_record '["package test script"]' false
}

@test "deferral: a record that says unverified or deferred never matches, whatever its checks_run" {
  seed_todos_none
  make_dirty_code
  run_harness claude '{"session_id":"s-forged"}'
  assert_no_block
  local tmp="$BATS_TEST_TMPDIR/lv.json" field
  for field in '.unverified = "deferred to the push gate"' '.deferred = ["package test script"] | del(.unverified)'; do
    jq "$field | .checks_run = 1 | .commands = [\"npm test\"]" "$(LV)" > "$tmp"
    cat "$tmp" > "$(LV)"
    run_harness claude '{"session_id":"s-forged"}'
    assert_no_block
    [[ "$output" == *"receipt recorded as unverified"* ]] || { echo "matched an unverified record ($field): $output"; return 1; }
  done
}

@test "deferral: a missing tool or dependency still blocks beside a deferral" {
  seed_todos_none
  make_dirty_code
  make_checks_deferred
  command -v oxlint >/dev/null 2>&1 && skip "oxlint is on PATH"
  # An oxlint config with no oxlint anywhere: the tool is missing.
  printf '{}\n' > "$PROJECT_DIR/.oxlintrc.json"
  printf '.oxlintrc.json\n' >> "$PROJECT_DIR/.git/info/exclude"
  run_harness claude '{"session_id":"s-tool"}'
  printf '%s' "$output" | jq -e '.decision == "block" and (.reason | startswith("receipts:")) and (.reason | test("oxlint not found on PATH"))
    and (.reason | test("tests deferred to the push gate"))' >/dev/null || { echo "$status $output"; return 1; }
  [ ! -e "$(LV)" ] || { echo "a blocked Stop recorded: $(cat "$(LV)")"; return 1; }
  # Dependencies not installed (no node_modules) block the same way.
  rm -rf "$PROJECT_DIR/.oxlintrc.json" "$PROJECT_DIR/node_modules"
  make_checks_unrunnable
  run_harness claude '{"session_id":"s-tool"}'
  printf '%s' "$output" | jq -e '.decision == "block" and (.reason | startswith("receipts:")) and (.reason | test("dependencies not installed"))' >/dev/null \
    || { echo "$status $output"; return 1; }
  [ ! -e "$(LV)" ]
}

@test "deferral: a committed turn with unknown commits and deferred tests passes with a clean-tree record" {
  seed_todos_none
  arm_project
  make_checks_deferred
  make_dirty_code
  git -C "$PROJECT_DIR" add app.js
  git -C "$PROJECT_DIR" -c user.name=t -c user.email=t@t commit -qm code
  run_harness claude '{"session_id":"s-commit"}'
  assert_no_block
  [[ "$output" == *"checks for committed paths deferred to the gate (the turn range is unavailable)"* ]] || { echo "$output"; return 1; }
  assert_deferred_record '["checks for committed paths","package test script"]' true
  [ "$(jq -r .head "$(LV)")" = "$(git -C "$PROJECT_DIR" rev-parse HEAD)" ]
}

@test "deferral: an uninspectable pytest file listing still blocks as unavailable on both adapters" {
  seed_todos_none
  make_dirty_code
  local shim="$BATS_TEST_TMPDIR/git-ls-fail" real_git h hook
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
  for h in claude codex; do
    rm -rf "$PROJECT_DIR/.git/trellis-local"
    hook="$HOOKS_DIR/stop-verify.sh"; [ "$h" = claude ] || hook="$CODEX_HOOKS_DIR/stop-verify.sh"
    run env PATH="$shim:$PATH" CLAUDE_PROJECT_DIR="$PROJECT_DIR" CODEX_PROJECT_DIR="$PROJECT_DIR" \
      TRELLIS_HOME="$BATS_TEST_TMPDIR/th" bash "$hook" <<<'{"session_id":"s-pytest-unavail"}'
    assert_143_stop_block "$hook" 'receipts:' || { echo "$h: $status $output"; return 1; }
    printf '%s' "$output" | jq -e '.reason | contains("pytest (test files could not be listed)")' >/dev/null \
      || { echo "$h: missing pytest reason: $output"; return 1; }
    [ ! -e "$(LV)" ] || { echo "$h: blocked Stop wrote receipt: $(cat "$(LV)")"; return 1; }
  done
  # Even alongside another deferred suite, the unavailable pytest probe still blocks.
  make_checks_deferred
  run env PATH="$shim:$PATH" CLAUDE_PROJECT_DIR="$PROJECT_DIR" TRELLIS_HOME="$BATS_TEST_TMPDIR/th" \
    bash "$HOOKS_DIR/stop-verify.sh" <<<'{"session_id":"s-pytest-unavail-2"}'
  assert_143_stop_block "$HOOKS_DIR/stop-verify.sh" 'receipts:' || { echo "$status $output"; return 1; }
  [ ! -e "$(LV)" ] || { echo "blocked Stop wrote receipt"; return 1; }
}

@test "deferral: an untracked fail-counter from a prior block does not flip tree_clean to false on a clean commit" {
  seed_todos_none
  arm_project
  mkdir -p "$PROJECT_DIR/.codex"
  printf '{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"x/turn-baseline.sh"}]}]}}\n' \
    > "$PROJECT_DIR/.codex/hooks.json"
  printf '/.codex/hooks.json\n' >> "$PROJECT_DIR/.git/info/exclude"
  make_checks_deferred
  make_dirty_code
  git -C "$PROJECT_DIR" add app.js
  git -C "$PROJECT_DIR" -c user.name=t -c user.email=t@t commit -qm code
  local h todo_file fail_file
  for h in claude codex; do
    rm -rf "$PROJECT_DIR/.git/trellis-local" "$PROJECT_DIR/.claude/.fail-counter" "$PROJECT_DIR/.codex/.fail-counter"
    if [ "$h" = claude ]; then
      todo_file="$PROJECT_DIR/.claude/todos.json"
      fail_file="$PROJECT_DIR/.claude/.fail-counter"
    else
      todo_file="$PROJECT_DIR/.codex/todos.json"
      fail_file="$PROJECT_DIR/.codex/.fail-counter"
    fi
    # Stop 1 blocks on an open todo and leaves an untracked .fail-counter.
    printf '[{"status":"pending","content":"finish task"}]\n' > "$todo_file"
    run_harness "$h" "{\"session_id\":\"s-fc-$h\"}"
    [ -f "$fail_file" ] || { echo "$h: expected fail-counter at $fail_file"; return 1; }
    # Remove the blocker; the committed tree is clean except for .fail-counter.
    rm -f "$todo_file"
    run_harness "$h" "{\"session_id\":\"s-fc-$h\"}"
    assert_no_block || { echo "$h"; return 1; }
    [ ! -e "$fail_file" ] || { echo "$h: fail-counter was not removed"; return 1; }
    assert_deferred_record '["checks for committed paths","package test script"]' true || { echo "$h"; return 1; }
  done
  # Push-gate guard must bind on that clean-tree deferred record and refuse
  # when the gate has no test command to run (package.json was git-excluded).
  rm -f "$PROJECT_DIR/package.json"
  local check_tests="$TRELLIS_ROOT/core-rules/skills/process-gate/scripts/check-tests.sh"
  run env HOME="$BATS_TEST_TMPDIR/pg-home" CLAUDE_PROJECT_DIR="$PROJECT_DIR" \
    TRELLIS_GATE_STATE_DIR="$BATS_TEST_TMPDIR/pg-state" \
    PROCESS_GATE_HEAVY_LAUNCHER="$BATS_TEST_TMPDIR/no-launcher" \
    bash -c 'cd "$1" && unset TRELLIS_HOME PROCESS_GATE_TYPECHECK_CMD PROCESS_GATE_LINT_CMD PROCESS_GATE_TEST_CMD && bash "$2" --range=HEAD~1..HEAD' \
    _ "$PROJECT_DIR" "$check_tests"
  [ "$status" -eq 1 ] || { echo "push gate did not refuse clean deferred head: status=$status output=$output"; return 1; }
  [[ "$output" == *'tests: stop deferral:'* ]] || { echo "$output"; return 1; }
}

@test "deferral: passing checks beside a deferral skip _se_stop_key ignored-file hashing" {
  seed_todos_none
  make_dirty_code
  make_checks_passing
  printf '{"name":"p37-fx","scripts":{"test":"node -e \\"process.exit(0)\\""}}\n' > "$PROJECT_DIR/package.json"
  local shim="$BATS_TEST_TMPDIR/git-ignored-spy" log="$BATS_TEST_TMPDIR/ignored-calls" real_git
  real_git="$(command -v git)"
  mkdir -p "$shim"
  cat > "$shim/git" <<EOF
#!/bin/sh
case " \$* " in
  *" --ignored=matching "*) printf 'ignored\n' >> '$log' ;;
esac
exec '$real_git' "\$@"
EOF
  chmod +x "$shim/git"
  : > "$log"
  run env PATH="$shim:$PATH" CLAUDE_PROJECT_DIR="$PROJECT_DIR" TRELLIS_HOME="$BATS_TEST_TMPDIR/th" \
    bash "$HOOKS_DIR/stop-verify.sh" <<<'{"session_id":"s-no-key"}'
  assert_no_block
  assert_deferred_record '["package test script"]' false
  [ ! -s "$log" ] || { echo "_se_stop_key walked ignored files on a deferred Stop: $(cat "$log")"; return 1; }
}

@test "deferral: missing mypy blocks in a bare Python repo and defers only when uv.lock or pdm.lock is present" {
  seed_todos_none
  printf '[mypy]\n' > "$PROJECT_DIR/mypy.ini"
  printf 'x = 1\n' > "$PROJECT_DIR/app.py"
  printf 'mypy.ini\n' >> "$PROJECT_DIR/.git/info/exclude"
  local no_mypy="$BATS_TEST_TMPDIR/no-mypy-bin" cmd src h hook
  mkdir -p "$no_mypy"
  for cmd in bash sh test [ echo printf grep sed awk cat head tail mktemp date git basename dirname readlink id stat rm mv cp mkdir chmod ls tr cut sort uniq wc env jq perl cksum shasum sha256sum openssl; do
    src="$(command -v "$cmd" 2>/dev/null || true)"
    [ -n "$src" ] && ln -s "$src" "$no_mypy/$cmd"
  done
  for h in claude codex; do
    rm -rf "$PROJECT_DIR/.git/trellis-local"
    hook="$HOOKS_DIR/stop-verify.sh"; [ "$h" = claude ] || hook="$CODEX_HOOKS_DIR/stop-verify.sh"
    run env PATH="$no_mypy" CLAUDE_PROJECT_DIR="$PROJECT_DIR" CODEX_PROJECT_DIR="$PROJECT_DIR" \
      TRELLIS_HOME="$BATS_TEST_TMPDIR/th" bash "$hook" <<<'{"session_id":"s-mypy-bare"}'
    assert_143_stop_block "$hook" 'receipts:' || { echo "$h bare: $status $output"; return 1; }
    printf '%s' "$output" | jq -e '.reason | contains("mypy not found on PATH")' >/dev/null \
      || { echo "$h bare: wrong reason: $output"; return 1; }
    [ ! -e "$(LV)" ] || { echo "$h bare: wrote receipt"; return 1; }
  done
  # With uv.lock present, Stop does not sync the env and defers mypy to the push gate.
  printf 'version = 1\n' > "$PROJECT_DIR/uv.lock"
  printf 'uv.lock\n' >> "$PROJECT_DIR/.git/info/exclude"
  for h in claude codex; do
    rm -rf "$PROJECT_DIR/.git/trellis-local"
    hook="$HOOKS_DIR/stop-verify.sh"; [ "$h" = claude ] || hook="$CODEX_HOOKS_DIR/stop-verify.sh"
    run env PATH="$no_mypy" CLAUDE_PROJECT_DIR="$PROJECT_DIR" CODEX_PROJECT_DIR="$PROJECT_DIR" \
      TRELLIS_HOME="$BATS_TEST_TMPDIR/th" bash "$hook" <<<'{"session_id":"s-mypy-uv"}'
    assert_no_block || { echo "$h uv"; return 1; }
    assert_deferred_record '["typecheck (mypy)"]' false || { echo "$h uv"; return 1; }
  done
}

@test "no checks configured: deleting a tracked root manifest blocks, while deleting a nested manifest defers" {
  seed_todos_none
  printf '{"name":"root","scripts":{"test":"node -e \\"process.exit(0)\\""}}\n' > "$PROJECT_DIR/package.json"
  git -C "$PROJECT_DIR" add package.json
  git -C "$PROJECT_DIR" -c user.name=t -c user.email=t@t commit -qm seed
  git -C "$PROJECT_DIR" rm -q package.json
  make_dirty_code
  local h
  for h in claude codex; do
    rm -rf "$PROJECT_DIR/.git/trellis-local"
    run_harness "$h" '{}'
    printf '%s' "$output" | jq -e '.decision == "block" and (.reason | startswith("receipts:")) and (.reason | test("changed a check configuration file"))' >/dev/null \
      || { echo "$h root delete: $status $output"; return 1; }
    [ ! -e "$(LV)" ] || { echo "$h root delete: wrote receipt"; return 1; }
  done
  # Restore root manifest and delete a nested manifest instead: nested deletion defers.
  git -C "$PROJECT_DIR" checkout -q HEAD -- package.json
  mkdir -p "$PROJECT_DIR/web"
  printf '{"name":"web"}\n' > "$PROJECT_DIR/web/package.json"
  printf 'export const x = 1;\n' > "$PROJECT_DIR/web/app.js"
  git -C "$PROJECT_DIR" add web
  git -C "$PROJECT_DIR" -c user.name=t -c user.email=t@t commit -qm web
  git -C "$PROJECT_DIR" rm -q web/package.json
  printf 'export const x = 2;\n' > "$PROJECT_DIR/web/app.js"
  rm -f "$PROJECT_DIR/app.js"
  for h in claude codex; do
    rm -rf "$PROJECT_DIR/.git/trellis-local"
    run_harness "$h" '{}'
    assert_no_block || { echo "$h nested delete"; return 1; }
    assert_deferred_record '["checks"]' false || { echo "$h nested delete"; return 1; }
  done
}

@test "deferral: a deferred native Stop stages the deferred record, a degraded one stages none" {
  seed_todos_none
  make_dirty_code
  make_checks_deferred
  local token stage="$BATS_TEST_TMPDIR/stop-tmp" h hooks state key
  for h in claude codex; do
    hooks="$HOOKS_DIR"; [ "$h" = claude ] || hooks="$CODEX_HOOKS_DIR"
    token=$(printf '%032x' 11)
    rm -rf "$PROJECT_DIR/.git/trellis-local" "$stage" "$BATS_TEST_TMPDIR/th"
    mkdir -p "$stage" && chmod 700 "$stage"
    run env CLAUDE_PROJECT_DIR="$PROJECT_DIR" CODEX_PROJECT_DIR="$PROJECT_DIR" TRELLIS_HOME="$BATS_TEST_TMPDIR/th" \
      TRELLIS_NATIVE_STOP_DEFER="$token" TRELLIS_NATIVE_STOP_TMP_ROOT="$stage" bash "$hooks/stop-verify.sh" <<<'{}'
    assert_no_block
    [ ! -e "$(LV)" ] || { echo "$h: published before the batch was accepted"; return 1; }
    assert_deferred_record '["package test script"]' false "$stage/t30-deferred.$token/last-verified.json" || { echo "$h"; return 1; }
    # Degraded nonce state: no success state is staged, deferred included.
    token=$(printf '%032x' 12)
    rm -rf "$stage" "$BATS_TEST_TMPDIR/th"
    mkdir -p "$stage" && chmod 700 "$stage"
    state="$(TRELLIS_HOME="$BATS_TEST_TMPDIR/th" bash -c 'source "$1"; _se_turn_state_dir "$2"' _ "$hooks/lib/deps.sh" "$PROJECT_DIR")"
    key="$(bash -c 'source "$1"; _se_state_key "" "$2"' _ "$hooks/lib/deps.sh" s-degraded)"
    mkdir -p "$state" && chmod 700 "$state"
    bash -c 'source "$1"; _se_turn_poison "$2" "$3"' _ "$hooks/lib/deps.sh" "$state" "$h.$key"
    run env CLAUDE_PROJECT_DIR="$PROJECT_DIR" CODEX_PROJECT_DIR="$PROJECT_DIR" TRELLIS_HOME="$BATS_TEST_TMPDIR/th" \
      TRELLIS_NATIVE_STOP_DEFER="$token" TRELLIS_NATIVE_STOP_TMP_ROOT="$stage" bash "$hooks/stop-verify.sh" <<<'{"session_id":"s-degraded"}'
    assert_no_block
    [ "$(ls -A "$stage/t30-deferred.$token" | sort | tr '\n' ' ')" = "binding consumed " ] \
      || { echo "$h: degraded Stop staged success state: $(ls -A "$stage/t30-deferred.$token")"; return 1; }
    [[ "$output" == *"no receipt recorded"* ]] || { echo "$h: $output"; return 1; }
  done
}

# =========================================================================
# Checks configured but unrunnable: still block, on every harness.
# =========================================================================

@test "receipts: checks that cannot run block a code change on every harness" {
  seed_todos_none
  make_dirty_code
  make_checks_unrunnable
  local h
  for h in claude codex pi antigravity; do
    run_harness "$h" '{"last_assistant_message":"All done."}'
    if [ "$h" = claude ]; then [ "$status" -eq 2 ]; else [ "$status" -eq 0 ]; fi
    printf '%s' "$output" | jq -e '.decision == "block" and (.reason | startswith("receipts:")) and (.reason | test("dependencies not installed"))' >/dev/null \
      || { echo "$h: $status $output"; return 1; }
    [[ "$output" != *"CLAUDE.md:43"* && "$output" != *"dod-receipt"* ]] || { echo "$h: stale marker text: $output"; return 1; }
  done
}

# =========================================================================
# Markers are inert: neither required nor accepted.
# =========================================================================

@test "markers inert: a filled marker in last_assistant_message does not satisfy the gate" {
  seed_todos_none
  make_dirty_code
  make_checks_unrunnable
  local h payload
  payload=$(jq -nc --arg m "$MARKER_MSG" '{last_assistant_message: $m}')
  for h in claude codex pi antigravity; do
    run_harness "$h" "$payload"
    printf '%s' "$output" | jq -e '.decision == "block" and (.reason | startswith("receipts:"))' >/dev/null \
      || { echo "$h: marker satisfied the gate: $status $output"; return 1; }
  done
}

@test "markers inert: a filled marker in the transcript does not satisfy the gate" {
  seed_todos_none
  make_dirty_code
  make_checks_unrunnable
  local tx="$BATS_TEST_TMPDIR/transcript.jsonl" h payload
  write_transcript_with_marker "$tx"
  payload=$(jq -nc --arg t "$tx" --arg m "$MARKER_MSG" '{transcript_path: $t, last_assistant_message: $m}')
  for h in claude codex; do
    run_harness "$h" "$payload"
    printf '%s' "$output" | jq -e '.decision == "block" and (.reason | startswith("receipts:"))' >/dev/null \
      || { echo "$h: transcript marker satisfied the gate: $status $output"; return 1; }
  done
}

@test "markers inert: hook-run checks pass with no follow-ups marker and no advisory" {
  seed_todos_none
  make_dirty_code
  make_checks_passing
  run_harness claude '{"last_assistant_message":"Done, no receipt comment, no follow-ups comment."}'
  [ "$status" -eq 0 ]
  [ -z "$output" ] || { echo "unexpected advisory: $output"; return 1; }
}

# =========================================================================
# Unchanged waivers.
# =========================================================================

@test "receipts: clean tree → pass (0), never reaches receipts gate" {
  seed_todos_none
  make_checks_unrunnable
  run bash "$HOOK" <<<'{}'
  assert_no_block
}

@test "receipts: doc-only change (.md) → skip gate → pass (0)" {
  seed_todos_none
  make_dirty_docs
  make_checks_unrunnable
  run bash "$HOOK" <<<'{}'
  assert_no_block
}

@test "receipts: PROCESS_GATE_NO_RECEIPTS=1 → skip gate → pass (0)" {
  seed_todos_none
  make_dirty_code
  make_checks_unrunnable
  PROCESS_GATE_NO_RECEIPTS=1 run bash "$HOOK" <<<'{}'
  assert_no_block
}

@test "pinned-app toolchain shim: .nvmrc Node 26 and Python >=3.10 resolve under empty system PATH" {
  seed_todos_none
  make_dirty_code
  local fake_home="$BATS_TEST_TMPDIR/fake-home" th="$BATS_TEST_TMPDIR/th-shim"
  local nvm_bin="$fake_home/.nvm/versions/node/v26.14.0/bin"
  local py_bin="$fake_home/.pyenv/versions/3.12.8/bin"
  mkdir -p "$nvm_bin" "$py_bin" "$PROJECT_DIR/node_modules"
  cat > "$nvm_bin/node" <<'EOF'
#!/bin/sh
if [ "$1" = "-p" ]; then printf '26.14.0\n'; exit 0; fi
printf 'v26.14.0\n'
exit 0
EOF
  cat > "$nvm_bin/npx" <<'EOF'
#!/bin/sh
[ "$(node -v)" = "v26.14.0" ] || { echo "wrong node: $(node -v)" >&2; exit 1; }
[ "$(python3 -c 'import sys; print("ok")')" = "3.12.8" ] || { echo "wrong py" >&2; exit 1; }
[ "$(command -v git)" = "/usr/bin/git" ] || { echo "git shadowed: $(command -v git)" >&2; exit 1; }
case " $* " in *" --listFilesOnly "*) printf '%s\n' "$PWD/typecheck.ts" ;; esac
exit 0
EOF
  cat > "$py_bin/python3" <<'EOF'
#!/bin/sh
printf '3.12.8\n'
exit 0
EOF
  # Also expose jq on a fallback dir only if /usr/bin/jq is absent on host
  local sys_path="/usr/bin:/bin:/usr/sbin:/sbin"
  if [ ! -x /usr/bin/jq ] && command -v jq >/dev/null 2>&1; then
    mkdir -p "$BATS_TEST_TMPDIR/jqbin"
    ln -s "$(command -v jq)" "$BATS_TEST_TMPDIR/jqbin/jq"
    sys_path="$sys_path:$BATS_TEST_TMPDIR/jqbin"
  fi
  chmod +x "$nvm_bin/node" "$nvm_bin/npx" "$py_bin/python3"
  printf '26.14.0\n' > "$PROJECT_DIR/.nvmrc"
  printf '3.12\n' > "$PROJECT_DIR/.python-version"
  # Stop runs no test suite, so the TypeScript check (npx tsc) proves the
  # pinned toolchain.
  printf '{"name":"sample-fx"}\n' > "$PROJECT_DIR/package.json"
  printf '{}\n' > "$PROJECT_DIR/tsconfig.json"
  printf 'export const fixture = 1;\n' > "$PROJECT_DIR/typecheck.ts"

  run env -i HOME="$fake_home" TRELLIS_HOME="$th" PATH="$sys_path" \
    CLAUDE_PROJECT_DIR="$PROJECT_DIR" CODEX_PROJECT_DIR="$PROJECT_DIR" \
    /bin/bash "$HOOKS_DIR/stop-verify.sh" <<<'{"last_assistant_message":"Done."}'
  [ "$status" -eq 0 ] || { echo "status=$status output=$output"; return 1; }
  [ -f "$PROJECT_DIR/.git/trellis-local/last-verified.json" ]
}
