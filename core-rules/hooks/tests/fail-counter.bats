#!/usr/bin/env bats
# Tests for stop-verify.sh — Phase 2a FAIL-COUNTER (emit_block consecutive-block
# escalation). emit_block hashes the changed FILE SET (cksum of sorted paths,
# POSIX-portable) and counts consecutive blocks against the SAME set. The
# second+ block of an unchanged set escapes (B-ESC): the Stop passes with an
# advisory and last-verified.json records "escaped after 2 blocks". Refusals
# that never escape (TodoWrite, attachment, native wiring) instead append:
#   "STOP: re-read top-down, ... (same files failed N times)."
# A different file set resets the count to 1. A non-blocking pass removes the
# .claude/.fail-counter state file.
#
# PORTABLE: no absolute machine paths (mirror-clean for the public template).
# Fresh git PROJECT_DIR per test. Transcript fixtures live under BATS_TEST_TMPDIR
# (outside PROJECT_DIR) so they never enter the changed-file set; the hook also
# self-filters .claude/.fail-counter, so the only set member is the code file(s)
# we write — keeping the hash stable across the two consecutive blocking runs.

load helpers

HOOK="$HOOKS_DIR/stop-verify.sh"
STATE_REL=".claude/.fail-counter"
ESCALATION="STOP: re-read top-down"
ESCAPE="escaped after 2 blocks on the same files"
LV_REL=".git/trellis-local/last-verified.json"

setup() {
  setup_project_dir
}

teardown() {
  teardown_project_dir
}

seed_todos_none() {
  rm -f "$PROJECT_DIR/.claude/todos.json"
}

make_envelope() {
  if [ "$#" -ge 1 ]; then
    jq -nc --arg t "$1" '{transcript_path: $t}'
  else
    printf '%s' '{}'
  fi
}

# A configured check that cannot run: an ESLint config with declared
# dependencies and no node_modules reports "dependencies not installed", so
# the receipts gate blocks the code change. The files are git-excluded so they
# never join the hashed file set. (A repo with no checks at all passes as
# unverified; a test script alone is a deferral, which passes.)
make_checks_unrunnable() {
  printf '{"name":"unrunnable-fx","scripts":{"test":"node -e \\"process.exit(0)\\""},"devDependencies":{"left-pad":"1.3.0"}}\n' > "$PROJECT_DIR/package.json"
  printf '{}\n' > "$PROJECT_DIR/.eslintrc.json"
  mkdir -p "$PROJECT_DIR/.git/info"
  printf 'package.json\n.eslintrc.json\n' >> "$PROJECT_DIR/.git/info/exclude"
}

# Checks that run and pass: stop-verify records the receipt itself.
make_checks_passing() {
  # Biome runs at Stop and passes; with no test script nothing is deferred.
  mkdir -p "$PROJECT_DIR/node_modules/.bin"
  printf '{"name":"passing-fx"}\n' > "$PROJECT_DIR/package.json"
  printf '{}\n' > "$PROJECT_DIR/biome.json"
  printf '#!/bin/sh\nexit 0\n' > "$PROJECT_DIR/node_modules/.bin/biome"
  chmod +x "$PROJECT_DIR/node_modules/.bin/biome"
  printf 'node_modules/\npackage.json\nbiome.json\n' >> "$PROJECT_DIR/.git/info/exclude"
}

# A done-claim transcript (chat markers are inert; kept as a realistic envelope).
write_transcript_no_receipt() {
  local path="$1"
  cat > "$path" <<'EOF'
{"type":"user","message":{"role":"user","content":"please implement add()"}}
{"type":"assistant","message":{"role":"assistant","content":"All done — the change is complete."}}
EOF
}

# =========================================================================
# Same-file-set: two consecutive RECEIPTS blocks on the same {app.js} set →
# the FIRST blocks; the SECOND escapes, stamped unverified (B-ESC). A third
# Stop with no change never reads that record as a pass: it says again that
# the tree is unverified and keeps the record.
# =========================================================================
@test "fail-counter: same file set → 2nd consecutive receipts block escapes, stamped unverified" {
  seed_todos_none
  make_checks_unrunnable
  echo "function add(a,b){return a+b}" > "$PROJECT_DIR/app.js"
  local tx="$BATS_TEST_TMPDIR/transcript.jsonl"
  write_transcript_no_receipt "$tx"

  run bash "$HOOK" <<<"$(make_envelope "$tx")"
  [ "$status" -eq 2 ]
  [[ "$output" != *"$ESCALATION"* && "$output" != *"$ESCAPE"* ]] || { echo "$output"; false; }
  [ ! -e "$PROJECT_DIR/$LV_REL" ] || { cat "$PROJECT_DIR/$LV_REL"; false; }

  run bash "$HOOK" <<<"$(make_envelope "$tx")"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  printf '%s' "$output" | jq -e --arg e "$ESCAPE" '.additionalContext | startswith("receipts:") and contains($e) and contains("push gate refuses this head")' >/dev/null \
    || { echo "$output"; false; }
  jq -e --arg head "$(git -C "$PROJECT_DIR" rev-parse HEAD)" '
    .unverified == "escaped after 2 blocks" and .checks_run == 0 and .commands == [] and .stop_key == ""
    and .tree_clean == false and .head == $head and (.block_reason | startswith("receipts:"))
    and (.block_reason | contains("dependencies not installed")) and (has("deferred") | not)' \
    "$PROJECT_DIR/$LV_REL" >/dev/null || { cat "$PROJECT_DIR/$LV_REL"; false; }
  [ -f "$PROJECT_DIR/$STATE_REL" ]

  # Third Stop, nothing changed: the escaped record is not a pass receipt.
  local record; record="$(cat "$PROJECT_DIR/$LV_REL")"
  run bash "$HOOK" <<<"$(make_envelope "$tx")"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  printf '%s' "$output" | jq -e '.additionalContext | contains("recorded this tree as unverified (escaped after 2 blocks: receipts:")
    and contains("push gate refuses this head")' >/dev/null || { echo "$output"; false; }
  [ "$(cat "$PROJECT_DIR/$LV_REL")" = "$record" ] || { cat "$PROJECT_DIR/$LV_REL"; false; }
}

# =========================================================================
# A Stop that cannot record its escape keeps blocking: with <git-dir>/
# trellis-local a regular file, last-verified.json cannot be written, so the
# second block on the same set blocks with the escalation instead of escaping.
# =========================================================================
@test "fail-counter: an escape that cannot be recorded keeps blocking" {
  seed_todos_none
  make_checks_unrunnable
  echo "function add(a,b){return a+b}" > "$PROJECT_DIR/app.js"
  : > "$PROJECT_DIR/.git/trellis-local"
  local tx="$BATS_TEST_TMPDIR/transcript.jsonl"
  write_transcript_no_receipt "$tx"
  run bash "$HOOK" <<<"$(make_envelope "$tx")"
  [ "$status" -eq 2 ]
  run bash "$HOOK" <<<"$(make_envelope "$tx")"
  [ "$status" -eq 2 ] || { echo "$output"; false; }
  [[ "$output" == *"$ESCALATION"* && "$output" != *"$ESCAPE"* ]] || { echo "$output"; false; }
  [ -f "$PROJECT_DIR/.git/trellis-local" ] && [ ! -s "$PROJECT_DIR/.git/trellis-local" ]
}

# =========================================================================
# Only verification blocks count toward the escape (M2): an open-todos block
# on the same file set does not make the first verification block escape.
# =========================================================================
@test "fail-counter: a TodoWrite block does not bring the first verification block to the escape" {
  make_checks_unrunnable
  mkdir -p "$PROJECT_DIR/.claude"
  printf '.claude/todos.json\n' >> "$PROJECT_DIR/.git/info/exclude"
  printf '%s\n' '[{"status":"in_progress","content":"do thing"}]' > "$PROJECT_DIR/.claude/todos.json"
  echo "function add(a,b){return a+b}" > "$PROJECT_DIR/app.js"
  local tx="$BATS_TEST_TMPDIR/transcript.jsonl"
  write_transcript_no_receipt "$tx"
  run bash "$HOOK" <<<"$(make_envelope "$tx")"
  [ "$status" -eq 2 ] && printf '%s' "$output" | jq -e '.reason | startswith("TodoWrite:")' >/dev/null || { echo "$output"; false; }
  seed_todos_none
  # The first verification block blocks, with the repeat escalation of the counter.
  run bash "$HOOK" <<<"$(make_envelope "$tx")"
  [ "$status" -eq 2 ] || { echo "first verification block escaped: $output"; false; }
  printf '%s' "$output" | jq -e '.reason | startswith("receipts:")' >/dev/null || { echo "$output"; false; }
  [[ "$output" != *"$ESCAPE"* ]] || { echo "$output"; false; }
  [ ! -e "$PROJECT_DIR/$LV_REL" ]
  # The second verification block escapes.
  run bash "$HOOK" <<<"$(make_envelope "$tx")"
  [ "$status" -eq 0 ] && [[ "$output" == *"$ESCAPE"* ]] || { echo "$output"; false; }
}

# =========================================================================
# Open todos are not a verification failure: the TodoWrite refusal never
# escapes and keeps the escalation, with no record written.
# =========================================================================
@test "fail-counter: an open-todos block never escapes" {
  mkdir -p "$PROJECT_DIR/.claude"
  printf '%s\n' '[{"status":"in_progress","content":"do thing"}]' > "$PROJECT_DIR/.claude/todos.json"
  echo "function add(a,b){return a+b}" > "$PROJECT_DIR/app.js"

  run bash "$HOOK" <<<"$(make_envelope)"
  [ "$status" -eq 2 ]
  run bash "$HOOK" <<<"$(make_envelope)"
  [ "$status" -eq 2 ] || { echo "$output"; false; }
  printf '%s' "$output" | jq -e '.reason | startswith("TodoWrite:")' >/dev/null || { echo "$output"; false; }
  [[ "$output" == *"$ESCALATION"* && "$output" != *"$ESCAPE"* ]] || { echo "$output"; false; }
  [ ! -e "$PROJECT_DIR/$LV_REL" ]
}

# =========================================================================
# Different file set: block on set A {app.js}, then block on set B
# {app.js, other.js} → B's count resets to 1 → NO escalation on B.
# =========================================================================
@test "fail-counter: different file set resets count → no escalation" {
  seed_todos_none
  make_checks_unrunnable
  echo "function add(a,b){return a+b}" > "$PROJECT_DIR/app.js"
  local tx="$BATS_TEST_TMPDIR/transcript.jsonl"
  write_transcript_no_receipt "$tx"

  run bash "$HOOK" <<<"$(make_envelope "$tx")"
  [ "$status" -eq 2 ]
  [[ "$output" != *"$ESCALATION"* ]] || { echo "$output"; false; }

  # Change the file SET (add a second non-doc file).
  echo "function sub(a,b){return a-b}" > "$PROJECT_DIR/other.js"

  run bash "$HOOK" <<<"$(make_envelope "$tx")"
  [ "$status" -eq 2 ]
  [[ "$output" != *"$ESCALATION"* && "$output" != *"$ESCAPE"* ]] || { echo "$output"; false; }
}

# =========================================================================
# Pass resets: a receipts block, then a clean PASS (checks made runnable and
# passing on the SAME dirty set, so stop-verify records the receipt) → the .fail-counter STATE file is removed.
# (Clean-tree exit does NOT rm the state file by design; the resolving signal is
# the receipts gate passing — line that rm's STATE_FILE on receipt-found.)
# =========================================================================
@test "fail-counter: a block then a receipt-pass removes the state file" {
  seed_todos_none
  make_checks_unrunnable
  echo "function add(a,b){return a+b}" > "$PROJECT_DIR/app.js"
  local tx_block="$BATS_TEST_TMPDIR/block.jsonl"
  write_transcript_no_receipt "$tx_block"

  run bash "$HOOK" <<<"$(make_envelope "$tx_block")"
  [ "$status" -eq 2 ]
  [ -f "$PROJECT_DIR/$STATE_REL" ]

  make_checks_passing
  run bash "$HOOK" <<<"$(make_envelope "$tx_block")"
  [ "$status" -eq 0 ]
  [ ! -f "$PROJECT_DIR/$STATE_REL" ]
}

# =========================================================================
# Fires on repeated TYPECHECK failure too (not only receipts): tsconfig.json +
# a .ts file at PROJECT_DIR root, with a compiler that fails typechecking. Two
# consecutive same-file-set blocks → escalation injected on the second. The
# typecheck step blocks at Step 2 (before receipts), so no transcript needed.
# =========================================================================
@test "fail-counter: repeated typecheck failure on same set escapes on 2nd" {
  seed_todos_none
  echo '{"compilerOptions":{"noEmit":true}}' > "$PROJECT_DIR/tsconfig.json"
  echo 'export const x: number = "nope"' > "$PROJECT_DIR/index.ts"
  # The compiler can inventory the package before the actual typecheck fails.
  mkdir -p "$PROJECT_DIR/node_modules/.bin"
  cat > "$PROJECT_DIR/node_modules/.bin/tsc" <<'SH'
#!/bin/sh
case " $* " in *" --listFilesOnly "*) printf '%s\n' "$PWD/index.ts"; exit 0 ;; esac
printf '%s\n' 'error TS1005: synthetic typecheck failure' >&2
exit 1
SH
  chmod +x "$PROJECT_DIR/node_modules/.bin/tsc"

  run bash "$HOOK" <<<"$(make_envelope)"
  [ "$status" -eq 2 ]
  printf '%s' "$output" | jq -e '.reason | startswith("typecheck (tsc):")' >/dev/null
  [[ "$output" != *"$ESCALATION"* ]] || { echo "$output"; false; }

  run bash "$HOOK" <<<"$(make_envelope)"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  printf '%s' "$output" | jq -e --arg e "$ESCAPE" '.additionalContext | startswith("typecheck (tsc):") and contains($e)' >/dev/null || { echo "$output"; false; }
  jq -e '.unverified == "escaped after 2 blocks" and (.block_reason | startswith("typecheck (tsc):"))' "$PROJECT_DIR/$LV_REL" >/dev/null \
    || { cat "$PROJECT_DIR/$LV_REL"; false; }
}
