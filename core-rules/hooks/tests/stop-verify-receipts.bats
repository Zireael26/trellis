#!/usr/bin/env bats
# Tests for stop-verify.sh — Phase 2a RECEIPTS gate (Step 5, structural
# done-detection). The gate is reached only on a DIRTY tree (clean-tree pure-chat
# turns exit 0 earlier), with no open todos and all configured checks passing.
#
# PORTABLE: no absolute machine paths (mirror-clean for the public template).
# PROJECT_DIR is a fresh git repo per test (helpers.setup_project_dir). Transcript
# fixtures live UNDER BATS_TEST_TMPDIR — never inside PROJECT_DIR — so they never
# enter the hook's changed-file set. The only changed file in each dirty turn is a
# genuine non-doc file (app.js), which trips the receipts gate (.txt would be
# treated as a doc and SKIP the gate — see make_dirty_code below).

load helpers

HOOK="$HOOKS_DIR/stop-verify.sh"

setup() {
  export TRELLIS_ROOT="$(cd "$HOOKS_DIR/../.." && pwd -P)"
  setup_project_dir
}

teardown() {
  teardown_project_dir
}

# Ensure no open todos so the Step-1 TodoWrite gate never fires first (it would
# block at step "TodoWrite", masking the receipts behaviour under test). A fresh
# PROJECT_DIR has no todos.json at all; this makes that explicit + defensive.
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

# Build a Stop-hook envelope JSON carrying transcript_path = $1 (omit arg → no
# transcript_path key at all). Uses jq so paths are escaped correctly.
make_envelope() {
  if [ "$#" -ge 1 ]; then
    jq -nc --arg t "$1" '{transcript_path: $t}'
  else
    printf '%s' '{}'
  fi
}

# Write a transcript JSONL that ends with a CURRENT-turn receipt: a user line
# followed by an assistant line carrying a valid <!-- dod-receipt ... --> marker.
# Lives outside PROJECT_DIR so it is never seen as a changed file.
write_transcript_current_receipt() {
  local path="$1"
  cat > "$path" <<'EOF'
{"type":"user","message":{"role":"user","content":"please implement add()"}}
{"type":"assistant","message":{"role":"assistant","content":"Done. <!-- dod-receipt cmd=\"node -e 'require(\\\"./app.js\\\")'\" exit=0 diff=\"+1/-0 (1 files)\" -->"}}
EOF
}

# Transcript with a done-claim assistant line but NO receipt marker anywhere.
write_transcript_no_receipt() {
  local path="$1"
  cat > "$path" <<'EOF'
{"type":"user","message":{"role":"user","content":"please implement add()"}}
{"type":"assistant","message":{"role":"assistant","content":"All done — the change is complete."}}
EOF
}

# Transcript with a VALID receipt that predates the last user message, and NO
# receipt after it. The stale prior-turn receipt must NOT satisfy this turn.
write_transcript_stale_receipt() {
  local path="$1"
  cat > "$path" <<'EOF'
{"type":"user","message":{"role":"user","content":"first task"}}
{"type":"assistant","message":{"role":"assistant","content":"Prior turn done. <!-- dod-receipt cmd=\"npm test\" exit=0 diff=\"+3/-0 (1 files)\" -->"}}
{"type":"user","message":{"role":"user","content":"now do a second change"}}
{"type":"assistant","message":{"role":"assistant","content":"Made the second change."}}
EOF
}

assert_143_stop_block() {
  if [ "$1" = "$HOOKS_DIR/stop-verify.sh" ]; then [ "$status" -eq 2 ]; else [ "$status" -eq 0 ]; fi
  printf '%s' "$output" | jq -e --arg prefix "$2" '.decision == "block" and (.reason | startswith($prefix))' >/dev/null
}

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
  export CLAUDE_PROJECT_DIR="$project" CODEX_PROJECT_DIR="$project"
  printf 'const x = 1;\n' > "$project/app.js"
  git -C "$project" add app.js
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    run bash "$candidate" <<<'{"last_assistant_message":"Done."}'
    assert_143_stop_block "$candidate" 'receipts:'
    run bash "$candidate" <<<'{"last_assistant_message":"Done. <!-- dod-receipt cmd=fixture exit=0 diff=+1 --> <!-- follow-ups: none -->"}'
    [ "$status" -eq 0 ]
    [[ "$output" != *'"decision":"block"'* ]] || false
  done
  export CLAUDE_PROJECT_DIR="$docs" CODEX_PROJECT_DIR="$docs"
  printf '# documentation\n' > "$docs/readme.md"
  git -C "$docs" add readme.md
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    run bash "$candidate" <<<'{"last_assistant_message":"Done."}'
    [ "$status" -eq 0 ]
    [[ "$output" != *'"decision":"block"'* ]] || false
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

@test "143-stop unreadable git changed files cannot waive a receipt" {
  local bin="$BATS_TEST_TMPDIR/no-git" candidate
  mkdir -p "$bin"
  printf '#!/bin/sh\nexit 127\n' > "$bin/git"
  chmod +x "$bin/git"
  export CODEX_PROJECT_DIR="$PROJECT_DIR"
  make_dirty_code
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    run env PATH="$bin:$PATH" bash "$candidate" <<<'{"last_assistant_message":"Done."}'
    assert_143_stop_block "$candidate" 'git changed files:'
    run bash "$candidate" <<<'{"last_assistant_message":"Done. <!-- dod-receipt cmd=fixture exit=0 diff=+1 --> <!-- follow-ups: none -->"}'
    [ "$status" -eq 0 ]
    [[ "$output" != *'"decision":"block"'* ]] || false
  done
}

# =========================================================================
# Receipt present THIS turn on a dirty non-doc tree → pass (exit 0).
# =========================================================================
@test "receipts: current-turn receipt on dirty non-doc tree → pass (0)" {
  seed_todos_none
  make_dirty_code
  local tx="$BATS_TEST_TMPDIR/transcript.jsonl"
  write_transcript_current_receipt "$tx"

  run bash "$HOOK" <<<"$(make_envelope "$tx")"
  [ "$status" -eq 0 ]
}

@test "receipts: accepts a current-turn receipt on an unterminated JSONL record" {
  make_dirty_code
  local tx="$BATS_TEST_TMPDIR/transcript.jsonl"
  printf '%s\n%s' \
    '{"role":"user","content":"implement add()"}' \
    '{"role":"assistant","content":"<!-- dod-receipt cmd=test exit=0 diff=+1 --> <!-- follow-ups: none -->"}' > "$tx"

  run bash "$HOOK" <<<"$(make_envelope "$tx")"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

# =========================================================================
# Done-claim WITHOUT a receipt on a dirty non-doc tree → block (exit 2),
# step "receipts".
# =========================================================================
@test "receipts: done-claim without receipt on dirty non-doc tree → block (2, receipts)" {
  seed_todos_none
  make_dirty_code
  local tx="$BATS_TEST_TMPDIR/transcript.jsonl"
  write_transcript_no_receipt "$tx"

  run bash "$HOOK" <<<"$(make_envelope "$tx")"
  [ "$status" -eq 2 ]
  printf '%s' "$output" | jq -e '.decision == "block"' >/dev/null
  printf '%s' "$output" | jq -e '.reason | startswith("receipts:")' >/dev/null
}

# =========================================================================
# STALE receipt (LOAD-BEARING): a valid receipt BEFORE the last user message,
# none after → must BLOCK. The prior-turn receipt must not satisfy this turn.
# =========================================================================
@test "receipts: stale prior-turn receipt does NOT satisfy this turn → block (2, receipts)" {
  seed_todos_none
  make_dirty_code
  local tx="$BATS_TEST_TMPDIR/transcript.jsonl"
  write_transcript_stale_receipt "$tx"

  run bash "$HOOK" <<<"$(make_envelope "$tx")"
  [ "$status" -eq 2 ]
  printf '%s' "$output" | jq -e '.decision == "block"' >/dev/null
  printf '%s' "$output" | jq -e '.reason | startswith("receipts:")' >/dev/null
}

# =========================================================================
# Conversational: clean tree → exit 0 (pure-chat skip; never reaches receipts).
# A receipt-less transcript is supplied to prove the clean-tree skip wins.
# =========================================================================
@test "receipts: clean tree → pass (0), never reaches receipts gate" {
  seed_todos_none
  # No dirty file written → worktree matches HEAD.
  local tx="$BATS_TEST_TMPDIR/transcript.jsonl"
  write_transcript_no_receipt "$tx"

  run bash "$HOOK" <<<"$(make_envelope "$tx")"
  [ "$status" -eq 0 ]
}

# =========================================================================
# Doc-only: only .md files changed → doc-only skip → exit 0 even without a
# receipt and with a done-claim transcript.
# =========================================================================
@test "receipts: doc-only change (.md) → skip gate → pass (0)" {
  seed_todos_none
  make_dirty_docs
  local tx="$BATS_TEST_TMPDIR/transcript.jsonl"
  write_transcript_no_receipt "$tx"

  run bash "$HOOK" <<<"$(make_envelope "$tx")"
  [ "$status" -eq 0 ]
}

# =========================================================================
# Missing transcript: dirty non-doc tree, no transcript_path in the envelope →
# receipt is unverifiable → advisory PASS (exit 0, additionalContext).
# =========================================================================
@test "receipts: no transcript_path → advisory-pass (0, additionalContext)" {
  seed_todos_none
  make_dirty_code

  run bash "$HOOK" <<<"$(make_envelope)"
  [ "$status" -eq 0 ]
  printf '%s' "$output" | jq -e 'has("additionalContext")' >/dev/null
}

# =========================================================================
# Opt-out: PROCESS_GATE_NO_RECEIPTS=1 → receipts gate skipped → exit 0 on a
# dirty non-doc tree even with a receipt-less, done-claim transcript.
# =========================================================================
@test "receipts: PROCESS_GATE_NO_RECEIPTS=1 → skip gate → pass (0)" {
  seed_todos_none
  make_dirty_code
  local tx="$BATS_TEST_TMPDIR/transcript.jsonl"
  write_transcript_no_receipt "$tx"

  PROCESS_GATE_NO_RECEIPTS=1 run bash "$HOOK" <<<"$(make_envelope "$tx")"
  [ "$status" -eq 0 ]
}

# --- last_assistant_message (Stop envelope) ------------------------------------
# Claude Code can fire Stop before the final assistant message reaches the
# transcript file. The envelope's last_assistant_message carries that text, so a
# receipt there must count even when the transcript still ends at the prompt.

# Envelope with transcript_path = $1 (empty → key omitted) and
# last_assistant_message = $2.
make_envelope_msg() {
  jq -nc --arg t "$1" --arg m "$2" \
    'if $t == "" then {} else {transcript_path: $t} end + {last_assistant_message: $m}'
}

# Transcript whose final assistant line has not been written yet.
write_transcript_lagging() {
  local path="$1"
  cat > "$path" <<'EOF'
{"type":"user","message":{"role":"user","content":"please implement add()"}}
EOF
}

@test "last message: receipt + marker in envelope, transcript lagging → silent pass (0)" {
  seed_todos_none
  make_dirty_code
  local tx="$BATS_TEST_TMPDIR/transcript.jsonl"
  write_transcript_lagging "$tx"

  run bash "$HOOK" <<<"$(make_envelope_msg "$tx" 'Done. <!-- dod-receipt cmd="node -e 1" exit=0 diff="+1/-0 (1 files)" --> <!-- follow-ups: none -->')"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "issue #476: first Stop uses only the pending envelope without a transcript retry" {
  seed_todos_none
  make_dirty_code
  local tx="$BATS_TEST_TMPDIR/transcript.jsonl"
  local hook="${STOP_VERIFY_476_HOOK:-$HOOK}"
  write_transcript_lagging "$tx"
  cp "$tx" "$tx.before"

  run bash "$hook" <<<"$(make_envelope_msg "$tx" 'Done. <!-- dod-receipt cmd="node -e 1" exit=0 diff="+1/-0 (1 files)" --> <!-- follow-ups: none -->')"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  cmp -s "$tx.before" "$tx"

  # No receipt has landed in the transcript: removing the pending message
  # must still block, rather than inheriting a pass from the first Stop.
  run bash "$hook" <<<"$(make_envelope_msg "$tx" 'Done.')"
  [ "$status" -eq 2 ]
  printf '%s' "$output" | jq -e '.reason | startswith("receipts:")' >/dev/null
  cmp -s "$tx.before" "$tx"
}

@test "an anchorless Claude transcript cannot certify a receipt, but the pending envelope can" {
  make_dirty_code
  local tx="$BATS_TEST_TMPDIR/anchorless.jsonl"
  printf '%s\n' '{"role":"assistant","content":"Old result. <!-- dod-receipt cmd=true exit=0 diff=+1 --> <!-- follow-ups: none -->"}' > "$tx"
  run bash "$HOOK" <<<"$(make_envelope_msg "$tx" 'Done.')"
  [ "$status" -eq 2 ]
  printf '%s' "$output" | jq -e '.reason | startswith("transcript-unusable:")' >/dev/null
  run bash "$HOOK" <<<"$(make_envelope_msg "$tx" '<!-- dod-receipt cmd=true exit=0 diff=+1 --> <!-- follow-ups: none -->')"
  [ "$status" -eq 0 ] && [ -z "$output" ] || false
}

@test "last message: receipt without marker, transcript lagging → warn, not block (0)" {
  seed_todos_none
  make_dirty_code
  local tx="$BATS_TEST_TMPDIR/transcript.jsonl"
  write_transcript_lagging "$tx"

  run bash "$HOOK" <<<"$(make_envelope_msg "$tx" 'Done. <!-- dod-receipt cmd="node -e 1" exit=0 diff="+1/-0 (1 files)" -->')"
  [ "$status" -eq 0 ]
  printf '%s' "$output" | jq -e '.additionalContext | contains("follow-ups")' >/dev/null
}

@test "last message: unfilled template in envelope → block (2, receipts)" {
  seed_todos_none
  make_dirty_code
  local tx="$BATS_TEST_TMPDIR/transcript.jsonl"
  write_transcript_lagging "$tx"

  run bash "$HOOK" <<<"$(make_envelope_msg "$tx" 'Done. <!-- dod-receipt cmd="<verification command>" exit=<int> diff="+N/-M (K files)" -->')"
  [ "$status" -eq 2 ]
  printf '%s' "$output" | jq -e '.reason | startswith("receipts:")' >/dev/null
}

@test "last message: no receipt in envelope, stale receipt in transcript → block (2, receipts)" {
  seed_todos_none
  make_dirty_code
  local tx="$BATS_TEST_TMPDIR/transcript.jsonl"
  write_transcript_stale_receipt "$tx"

  run bash "$HOOK" <<<"$(make_envelope_msg "$tx" 'Made the second change.')"
  [ "$status" -eq 2 ]
  printf '%s' "$output" | jq -e '.reason | startswith("receipts:")' >/dev/null
}

@test "last message: receipt in envelope, no transcript_path → pass without advisory (0)" {
  seed_todos_none
  make_dirty_code

  run bash "$HOOK" <<<"$(make_envelope_msg "" 'Done. <!-- dod-receipt cmd="node -e 1" exit=0 diff="+1/-0 (1 files)" --> <!-- follow-ups: 2 -->')"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "last message: no receipt in envelope, no transcript_path → block (2, receipts)" {
  seed_todos_none
  make_dirty_code

  run bash "$HOOK" <<<"$(make_envelope_msg "" 'All done.')"
  [ "$status" -eq 2 ]
  printf '%s' "$output" | jq -e '.reason | startswith("receipts:")' >/dev/null
}

@test "last message: non-string envelope value carrying a receipt → block (2, receipts)" {
  seed_todos_none
  make_dirty_code
  local tx="$BATS_TEST_TMPDIR/transcript.jsonl"
  write_transcript_lagging "$tx"

  run bash "$HOOK" <<<"$(jq -nc --arg t "$tx" '{transcript_path: $t, last_assistant_message: {hidden: "<!-- dod-receipt cmd=\"true\" exit=0 diff=\"+1/-0 (1 files)\" --> <!-- follow-ups: none -->"}}')"
  [ "$status" -eq 2 ]
  printf '%s' "$output" | jq -e '.reason | startswith("receipts:")' >/dev/null
}

@test "transcript: receipt only inside a thinking block → block (2, receipts)" {
  seed_todos_none
  make_dirty_code
  local tx="$BATS_TEST_TMPDIR/transcript.jsonl"
  cat > "$tx" <<'EOF'
{"type":"user","message":{"role":"user","content":"please implement add()"}}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"thinking","thinking":"<!-- dod-receipt cmd=\"true\" exit=0 diff=\"+1/-0 (1 files)\" --> <!-- follow-ups: none -->"},{"type":"text","text":"Done."}]}}
EOF

  run bash "$HOOK" <<<"$(make_envelope_msg "$tx" 'Done.')"
  [ "$status" -eq 2 ]
  printf '%s' "$output" | jq -e '.reason | startswith("receipts:")' >/dev/null
}

@test "transcript: receipt in a text block of array content → silent pass (0)" {
  seed_todos_none
  make_dirty_code
  local tx="$BATS_TEST_TMPDIR/transcript.jsonl"
  cat > "$tx" <<'EOF'
{"type":"user","message":{"role":"user","content":"please implement add()"}}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Done. <!-- dod-receipt cmd=\"node -e 1\" exit=0 diff=\"+1/-0 (1 files)\" --> <!-- follow-ups: none -->"}]}}
EOF

  run bash "$HOOK" <<<"$(make_envelope "$tx")"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

# --- Follow-ups marker fixtures (spec 012) -------------------------------------

# Current-turn receipt AND a follow-ups count marker on the assistant line.
write_transcript_receipt_and_followups() {
  local path="$1"
  cat > "$path" <<'EOF'
{"type":"user","message":{"role":"user","content":"please implement add()"}}
{"type":"assistant","message":{"role":"assistant","content":"Done. <!-- dod-receipt cmd=\"node -e 'require(\\\"./app.js\\\")'\" exit=0 diff=\"+1/-0 (1 files)\" --> <!-- follow-ups: 2 -->"}}
EOF
}

# Current-turn receipt AND an explicit `none` follow-ups marker.
write_transcript_receipt_and_followups_none() {
  local path="$1"
  cat > "$path" <<'EOF'
{"type":"user","message":{"role":"user","content":"please implement add()"}}
{"type":"assistant","message":{"role":"assistant","content":"Done. <!-- dod-receipt cmd=\"node -e 'require(\\\"./app.js\\\")'\" exit=0 diff=\"+1/-0 (1 files)\" --> <!-- follow-ups: none -->"}}
EOF
}

# A follow-ups marker (with a valid receipt) BEFORE the last user line; after
# it, a fresh valid receipt with NO marker. The stale prior-turn marker must
# NOT satisfy this turn — the warn should fire.
write_transcript_stale_followups() {
  local path="$1"
  cat > "$path" <<'EOF'
{"type":"user","message":{"role":"user","content":"first task"}}
{"type":"assistant","message":{"role":"assistant","content":"Prior turn done. <!-- dod-receipt cmd=\"npm test\" exit=0 diff=\"+3/-0 (1 files)\" --> <!-- follow-ups: 1 -->"}}
{"type":"user","message":{"role":"user","content":"now do a second change"}}
{"type":"assistant","message":{"role":"assistant","content":"Second change done. <!-- dod-receipt cmd=\"npm test\" exit=0 diff=\"+2/-1 (1 files)\" -->"}}
EOF
}

# ONLY a follow-ups marker + a done-claim — no dod-receipt anywhere. Must still
# BLOCK: the follow-ups marker cannot satisfy dod-receipt parsing (spec 012 §4
# collision constraint, direction 2).
write_transcript_followups_no_receipt() {
  local path="$1"
  cat > "$path" <<'EOF'
{"type":"user","message":{"role":"user","content":"please implement add()"}}
{"type":"assistant","message":{"role":"assistant","content":"All done — the change is complete. <!-- follow-ups: 2 -->"}}
EOF
}

# =========================================================================
# Follow-ups (spec 012): receipt + count marker → silent clean pass (0, no
# output at all).
# =========================================================================
@test "follow-ups: receipt + count marker → silent pass (0)" {
  seed_todos_none
  make_dirty_code
  local tx="$BATS_TEST_TMPDIR/transcript.jsonl"
  write_transcript_receipt_and_followups "$tx"

  run bash "$HOOK" <<<"$(make_envelope "$tx")"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

# =========================================================================
# Follow-ups (spec 012): receipt + explicit `none` marker → silent clean pass
# (SC2 clause 2: explicit none passes clean).
# =========================================================================
@test "follow-ups: receipt + none marker → silent pass (0)" {
  seed_todos_none
  make_dirty_code
  local tx="$BATS_TEST_TMPDIR/transcript.jsonl"
  write_transcript_receipt_and_followups_none "$tx"

  run bash "$HOOK" <<<"$(make_envelope "$tx")"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

# =========================================================================
# Follow-ups (spec 012): receipt WITHOUT a marker → NON-BLOCKING warn (SC2
# clause 3): exit 0, additionalContext, no decision key. Anti-template
# assertion: the rendered warn text itself must NOT satisfy the detection ERE
# (its `<count-or-none>` placeholder is deliberately unfilled), so the warn
# can never self-satisfy a future scan.
# =========================================================================
@test "follow-ups: receipt without marker → warn (0, additionalContext, no block)" {
  seed_todos_none
  make_dirty_code
  local tx="$BATS_TEST_TMPDIR/transcript.jsonl"
  write_transcript_current_receipt "$tx"

  run bash "$HOOK" <<<"$(make_envelope "$tx")"
  [ "$status" -eq 0 ]
  printf '%s' "$output" | jq -e 'has("additionalContext")' >/dev/null
  printf '%s' "$output" | jq -e 'has("decision") | not' >/dev/null
  printf '%s' "$output" | jq -r '.additionalContext' | grep -q 'follow-ups'
  # Anti-template: rendered warn must not match the detection regex. Counted,
  # not `! ... | grep -Eq`: a leading `!` never trips `set -e`, so the bare
  # form passed whatever the hook rendered.
  [ "$(printf '%s' "$output" | jq -r '.additionalContext' \
      | grep -Ec '<!-- follow-ups: (none|[0-9]+) -->')" -eq 0 ] || { echo "$output"; false; }
}

# =========================================================================
# Follow-ups (spec 012, turn-scoping load-bearing): a stale prior-turn marker
# + a fresh current-turn receipt with no marker → the warn still fires.
# =========================================================================
@test "follow-ups: stale prior-turn marker does NOT satisfy this turn → warn fires" {
  seed_todos_none
  make_dirty_code
  local tx="$BATS_TEST_TMPDIR/transcript.jsonl"
  write_transcript_stale_followups "$tx"

  run bash "$HOOK" <<<"$(make_envelope "$tx")"
  [ "$status" -eq 0 ]
  printf '%s' "$output" | jq -e 'has("additionalContext")' >/dev/null
  printf '%s' "$output" | jq -e 'has("decision") | not' >/dev/null
}

# =========================================================================
# Follow-ups (spec 012, collision direction 2): a follow-ups marker WITHOUT a
# dod-receipt must still BLOCK — the new marker cannot satisfy dod-receipt
# parsing.
# =========================================================================
@test "follow-ups: marker without receipt → still block (2, receipts)" {
  seed_todos_none
  make_dirty_code
  local tx="$BATS_TEST_TMPDIR/transcript.jsonl"
  write_transcript_followups_no_receipt "$tx"

  run bash "$HOOK" <<<"$(make_envelope "$tx")"
  [ "$status" -eq 2 ]
  printf '%s' "$output" | jq -e '.decision == "block"' >/dev/null
  printf '%s' "$output" | jq -e '.reason | startswith("receipts:")' >/dev/null
}

# F1 regression (012 Codex review): a receipt QUOTING the follow-ups marker
# inside its cmd="…" must NOT satisfy the marker scan — dod-receipt spans are
# stripped (perl non-greedy) before the FOLLOWUPS_RE grep.
write_transcript_receipt_quoting_marker() {
  local path="$1"
  cat > "$path" <<'INNER'
{"type":"user","message":{"role":"user","content":"please implement add()"}}
{"type":"assistant","message":{"role":"assistant","content":"Done. <!-- dod-receipt cmd=\"grep -F '<!-- follow-ups: 1 -->' notes.md\" exit=0 diff=\"+1/-0 (1 files)\" -->"}}
INNER
}

@test "follow-ups: receipt quoting marker inside cmd → warn still fires (F1)" {
  seed_todos_none
  make_dirty_code
  local tx="$BATS_TEST_TMPDIR/transcript.jsonl"
  write_transcript_receipt_quoting_marker "$tx"

  run bash "$HOOK" <<<"$(make_envelope "$tx")"
  [ "$status" -eq 0 ]
  printf '%s' "$output" | jq -e 'has("additionalContext")' >/dev/null
  printf '%s' "$output" | jq -e 'has("decision") | not' >/dev/null
}

@test "P37: hook-executed checks write last-verified.json and satisfy Stop without HTML comments" {
  seed_todos_none
  make_dirty_code
  mkdir -p "$PROJECT_DIR/node_modules"
  printf '{"name":"p37-fx","scripts":{"test":"node -e \\"process.exit(0)\\""}}\n' > "$PROJECT_DIR/package.json"
  local candidate lv
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    rm -rf "$PROJECT_DIR/.git/trellis-local"
    run env CLAUDE_PROJECT_DIR="$PROJECT_DIR" CODEX_PROJECT_DIR="$PROJECT_DIR" \
      PROCESS_GATE_STRUCTURAL_RECEIPTS=1 TRELLIS_HOME="$BATS_TEST_TMPDIR/th-p37" \
      bash "$candidate" <<<'{"last_assistant_message":"All checks green and ready."}'
    [ "$status" -eq 0 ] || { echo "$candidate: $status $output"; return 1; }
    [ -z "$output" ] || { echo "$candidate unexpected output: $output"; return 1; }
    lv="$PROJECT_DIR/.git/trellis-local/last-verified.json"
    [ -f "$lv" ]
    jq -e '.schema_version == 1 and .checks_run >= 1 and (.tree_fingerprint | length > 10)' "$lv" >/dev/null
  done
  rm -rf "$PROJECT_DIR/.git/trellis-local"
  run env CLAUDE_PROJECT_DIR="$PROJECT_DIR" CODEX_PROJECT_DIR="$PROJECT_DIR" \
    TRELLIS_HARNESS=antigravity TRELLIS_HOME="$BATS_TEST_TMPDIR/th-p37" \
    bash "$CODEX_HOOKS_DIR/stop-verify.sh" <<<'{}'
  [ "$status" -eq 0 ] || { echo "antigravity: $status $output"; return 1; }
}

@test "pinned-app toolchain shim: .nvmrc Node 26 and Python >=3.10 resolve under empty system PATH" {
  seed_todos_none
  make_dirty_code
  local fake_home="$BATS_TEST_TMPDIR/fake-home" th="$BATS_TEST_TMPDIR/th-shim"
  local nvm_bin="$fake_home/.nvm/versions/node/v26.13.1/bin"
  local py_bin="$fake_home/.pyenv/versions/3.12.8/bin"
  mkdir -p "$nvm_bin" "$py_bin" "$PROJECT_DIR/node_modules"
  cat > "$nvm_bin/node" <<'EOF'
#!/bin/sh
if [ "$1" = "-p" ]; then printf '26.13.1\n'; exit 0; fi
printf 'v26.13.1\n'
exit 0
EOF
  cat > "$nvm_bin/npm" <<'EOF'
#!/bin/sh
[ "$(node -v)" = "v26.13.1" ] || { echo "wrong node: $(node -v)" >&2; exit 1; }
[ "$(python3 -c 'import sys; print("ok")')" = "3.12.8" ] || { echo "wrong py" >&2; exit 1; }
[ "$(command -v git)" = "/usr/bin/git" ] || { echo "git shadowed: $(command -v git)" >&2; exit 1; }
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
  chmod +x "$nvm_bin/node" "$nvm_bin/npm" "$py_bin/python3"
  printf '26.13.1\n' > "$PROJECT_DIR/.nvmrc"
  printf '3.12\n' > "$PROJECT_DIR/.python-version"
  printf '{"name":"sample-fx","scripts":{"test":"echo ok"}}\n' > "$PROJECT_DIR/package.json"

  run env -i HOME="$fake_home" TRELLIS_HOME="$th" PATH="$sys_path" \
    CLAUDE_PROJECT_DIR="$PROJECT_DIR" CODEX_PROJECT_DIR="$PROJECT_DIR" \
    /bin/bash "$HOOKS_DIR/stop-verify.sh" <<<'{"last_assistant_message":"Done. <!-- dod-receipt cmd=\"npm test\" exit=0 diff=\"+1/-0 (1 files)\" --> <!-- follow-ups: none -->"}'
  [ "$status" -eq 0 ] || { echo "status=$status output=$output"; return 1; }
  [ -f "$PROJECT_DIR/.git/trellis-local/last-verified.json" ]
}
