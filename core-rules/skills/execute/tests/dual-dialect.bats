#!/usr/bin/env bats
# dual-dialect.bats — exercises the REAL tick.sh against the THREE checkbox
# shapes across the TWO loci it must handle.
#
# LIST locus  — prefix-anchored "- [ ]" lines. Three shapes feed it:
#   • flat tasks.md     - [x] `path` — description   (located by backtick path)
#   • plan steps        - [ ] **Step N: label**       (located by "Step N:" label)
#   • Done-criteria      - [ ] free text               (located by text substring)
# TABLE locus — canonical tasks.md "| ID | Task | … | Status |" rows. The first
#   data cell is the ID (located by EXACT equality, T1 != T10); the LAST cell is
#   the "[ ]" Status that gets flipped.
#
# THE CONTRACT: tick.sh flips the single matching checkbox and writes NOTHING
# ELSE into the tasks file. Optional --cmd / --exit / --diff fields are
# validated (no newlines, integer --exit) and logged out-of-band.
#
# Signature:  tick.sh <tasks-file> <section> <locator> [--cmd <cmd>] [--exit <rc>] [--diff <diff>]
#   <section> "" = whole file; otherwise scopes to the "## <section>" header up
#   to the next "## " header — this is what resolves locator collisions. The
#   match is EXACT (section arg and header are BOTH normalized — leading "#" +
#   surrounding whitespace stripped — and compared for equality), so the caller
#   passes the COMPLETE header line and "Phase 1" never leaks into "Phase 10".
#
# Run:  bats core-rules/skills/execute/tests/dual-dialect.bats

setup() {
  # Resolve the script from the test file location: tests/ -> skills/execute.
  SCRIPT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)/scripts/tick.sh"
  WORK="$(mktemp -d)"
  CMD_ARG="bats tests/foo.bats"
  EXIT_ARG="0"
  DIFF_ARG="+12/-3 (2 files)"
}

teardown() {
  if [ -n "${WORK:-}" ] && [ -d "$WORK" ]; then
    rm -rf "$WORK"
  fi
}

# ===========================================================================
# LIST locus
# ===========================================================================

# --- LIST-FLAT-VALID --------------------------------------------------------
@test "LIST-FLAT-VALID: flat box flips with --cmd/--exit/--diff, exit 0, fields logged, file clean" {
  f="$WORK/tasks.md"
  logf="$WORK/tick.log"
  cat > "$f" <<'EOF'
# Tasks for spec 042

## Phase 1 — scaffolding

- [ ] `core-rules/skills/execute/scripts/tick.sh` — implement the tick contract
- [ ] `core-rules/skills/execute/tests/dual-dialect.bats` — dual-dialect suite

## Phase 2 — wiring

- [ ] `core-rules/skills/execute/SKILL.md` — author the skill body
EOF
  TICK_LOG_FILE="$logf" run "$SCRIPT" "$f" "## Phase 1 — scaffolding" '`core-rules/skills/execute/scripts/tick.sh`' \
    --cmd "$CMD_ARG" --exit "$EXIT_ARG" --diff "$DIFF_ARG"
  [ "$status" -eq 0 ]
  # Logged to stderr (captured in $output) and TICK_LOG_FILE.
  [[ "$output" == *"cmd=$CMD_ARG"* ]]
  [[ "$output" == *"exit=$EXIT_ARG"* ]]
  [[ "$output" == *"diff=$DIFF_ARG"* ]]
  [ -f "$logf" ]
  run grep -F -- "cmd=$CMD_ARG exit=$EXIT_ARG diff=$DIFF_ARG" "$logf"
  [ "$status" -eq 0 ]
  # The line flipped to "- [x]" — and is OTHERWISE byte-identical to the
  # original (no evidence text appended).
  run grep -F -- '- [x] `core-rules/skills/execute/scripts/tick.sh` — implement the tick contract' "$f"
  [ "$status" -eq 0 ]
  [ "$(grep -c -F -- "$CMD_ARG" "$f")" -eq 0 ]
  # Exactly one box flipped; the other two stay unchecked.
  [ "$(grep -c -F -- '- [x]' "$f")" -eq 1 ]
  [ "$(grep -c -F -- '- [ ]' "$f")" -eq 2 ]
}

# --- LIST-OPTIONAL-FIELDS ---------------------------------------------------
@test "LIST-OPTIONAL-FIELDS: ticking with no optional flags succeeds cleanly" {
  f="$WORK/tasks.md"
  cat > "$f" <<'EOF'
## Phase 1

- [ ] `src/plain.ts` — plain tick
EOF
  run "$SCRIPT" "$f" "## Phase 1" '`src/plain.ts`'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  run grep -F -- '- [x] `src/plain.ts` — plain tick' "$f"
  [ "$status" -eq 0 ]
}

# --- LIST-COLLISION-PATH ----------------------------------------------------
@test "LIST-COLLISION-PATH: same path in two phases — only the in-section box flips" {
  f="$WORK/tasks.md"
  cat > "$f" <<'EOF'
# Tasks

## Phase 0 — seeding

- [ ] `src/shared.ts` — phase 0 reference

## Phase 8b — final

- [ ] `src/shared.ts` — phase 8b reference
EOF
  run "$SCRIPT" "$f" "## Phase 8b — final" '`src/shared.ts`' --cmd "$CMD_ARG" --exit "$EXIT_ARG" --diff "$DIFF_ARG"
  [ "$status" -eq 0 ]
  # Phase 8b box flipped...
  run grep -F -- '- [x] `src/shared.ts` — phase 8b reference' "$f"
  [ "$status" -eq 0 ]
  # ...and the Phase 0 box with the SAME path stayed unchecked.
  run grep -F -- '- [ ] `src/shared.ts` — phase 0 reference' "$f"
  [ "$status" -eq 0 ]
  [ "$(grep -c -F -- '- [x]' "$f")" -eq 1 ]
}

# --- LIST-PLAN-VALID --------------------------------------------------------
@test "LIST-PLAN-VALID: nested '- [ ] **Step 2: Verify**' flips" {
  f="$WORK/plan.md"
  cat > "$f" <<'EOF'
# Plan: execute skill

## Task 9: build the loop

- [ ] **Step 1: Read the task list**
- [ ] **Step 2: Verify** run the verification command
- [ ] **Step 3: Commit**
EOF
  run "$SCRIPT" "$f" "## Task 9: build the loop" 'Step 2:' --cmd "$CMD_ARG" --exit "$EXIT_ARG" --diff "$DIFF_ARG"
  [ "$status" -eq 0 ]
  run grep -F -- '- [x] **Step 2: Verify** run the verification command' "$f"
  [ "$status" -eq 0 ]
  [ "$(grep -c -F -- "$CMD_ARG" "$f")" -eq 0 ]
  [ "$(grep -c -F -- '- [x]' "$f")" -eq 1 ]
  [ "$(grep -c -F -- '- [ ]' "$f")" -eq 2 ]
}

# --- LIST-COLLISION-STEP ----------------------------------------------------
@test "LIST-COLLISION-STEP: 'Step 1:' under two Tasks — only the in-section box flips" {
  f="$WORK/plan.md"
  cat > "$f" <<'EOF'
# Plan

## Task 9: alpha

- [ ] **Step 1: do alpha**

## Task 10: beta

- [ ] **Step 1: do beta**
EOF
  run "$SCRIPT" "$f" "## Task 10: beta" 'Step 1:'
  [ "$status" -eq 0 ]
  run grep -F -- '- [x] **Step 1: do beta**' "$f"
  [ "$status" -eq 0 ]
  run grep -F -- '- [ ] **Step 1: do alpha**' "$f"
  [ "$status" -eq 0 ]
  [ "$(grep -c -F -- '- [x]' "$f")" -eq 1 ]
}

# --- LIST-EMBEDDED-TOKEN ----------------------------------------------------
@test "LIST-EMBEDDED-TOKEN: '- [ ]' inside the description survives; 2nd run is a byte-identical no-op" {
  f="$WORK/tasks.md"
  cat > "$f" <<'EOF'
# Tasks

## Phase 1

- [ ] fix the - [ ] parser bug
EOF
  run "$SCRIPT" "$f" "## Phase 1" 'parser bug' --cmd "$CMD_ARG" --exit "$EXIT_ARG" --diff "$DIFF_ARG"
  [ "$status" -eq 0 ]
  # Only the LEADING box flipped; the embedded "- [ ]" token is intact.
  run grep -F -- '- [x] fix the - [ ] parser bug' "$f"
  [ "$status" -eq 0 ]
  [ "$(grep -c -F -- "$CMD_ARG" "$f")" -eq 0 ]
  # Idempotency: re-run is a no-op, file byte-identical.
  cp "$f" "$f.after1"
  run "$SCRIPT" "$f" "## Phase 1" 'parser bug' --cmd "$CMD_ARG" --exit "$EXIT_ARG" --diff "$DIFF_ARG"
  [ "$status" -eq 0 ]
  run cmp -s "$f" "$f.after1"
  [ "$status" -eq 0 ]
}

# ===========================================================================
# TABLE locus  (canonical tasks.md "| ID | … | Status |")
# ===========================================================================

# --- TABLE-VALID ------------------------------------------------------------
@test "TABLE-VALID: T2 row LAST cell flips, exit 0, NO evidence text written into file" {
  f="$WORK/tasks.md"
  cat > "$f" <<'EOF'
# Tasks

## Tasks

| ID | Task | Est. | Depends | Covers (spec §3 criterion) | Status |
|----|------|------|---------|------|--------|
| T1 | scaffold the loop | ~2h | — | c1 | [ ] |
| T2 | implement the tick | ~2h | T1 | c2 | [ ] |
| T3 | wire enforcement | ~1h | T1 | c3 | [ ] |
EOF
  run "$SCRIPT" "$f" "" "T2" --cmd="$CMD_ARG" --exit="$EXIT_ARG" --diff="$DIFF_ARG"
  [ "$status" -eq 0 ]
  [[ "$output" == *"cmd=$CMD_ARG"* ]]
  # The T2 row's Status cell flipped to [x].
  run grep -F -- '| T2 | implement the tick | ~2h | T1 | c2 | [x] |' "$f"
  [ "$status" -eq 0 ]
  # No evidence text written; exactly one Status cell flipped.
  [ "$(grep -c -F -- "$CMD_ARG" "$f")" -eq 0 ]
  [ "$(grep -c -F -- '| [x] |' "$f")" -eq 1 ]
}

# --- TABLE-T1-NOT-T10 -------------------------------------------------------
@test "TABLE-T1-NOT-T10: locator T1 flips only T1, T10 stays unchecked (exact-ID)" {
  f="$WORK/tasks.md"
  cat > "$f" <<'EOF'
## Tasks

| ID | Task | Est. | Depends | Covers | Status |
|----|------|------|---------|--------|--------|
| T1 | first | ~2h | — | c1 | [ ] |
| T10 | tenth | ~1h | — | c10 | [ ] |
EOF
  run "$SCRIPT" "$f" "" "T1"
  [ "$status" -eq 0 ]
  run grep -F -- '| T1 | first | ~2h | — | c1 | [x] |' "$f"
  [ "$status" -eq 0 ]
  # T10 untouched — substring T1 must NOT have matched T10.
  run grep -F -- '| T10 | tenth | ~1h | — | c10 | [ ] |' "$f"
  [ "$status" -eq 0 ]
  [ "$(grep -c -F -- '| [x] |' "$f")" -eq 1 ]
}

# --- TABLE-LASTCELL-NOT-DESC ------------------------------------------------
@test "TABLE-LASTCELL-NOT-DESC: a '[ ]' in the description cell is untouched; only Status flips" {
  f="$WORK/tasks.md"
  cat > "$f" <<'EOF'
## Tasks

| ID | Task | Est. | Depends | Covers | Status |
|----|------|------|---------|--------|--------|
| T5 | handle the [ ] empty token in the parser | ~2h | — | c5 | [ ] |
EOF
  run "$SCRIPT" "$f" "" "T5" --cmd "$CMD_ARG"
  [ "$status" -eq 0 ]
  # Only the supplied field is logged; omitted fields are never invented.
  [[ "$output" == *"cmd=$CMD_ARG"* ]]
  [[ "$output" != *"exit="* ]]
  [[ "$output" != *"diff="* ]]
  # The description's "[ ]" survived; only the trailing Status cell flipped.
  run grep -F -- '| T5 | handle the [ ] empty token in the parser | ~2h | — | c5 | [x] |' "$f"
  [ "$status" -eq 0 ]
  [ "$(grep -c -F -- "$CMD_ARG" "$f")" -eq 0 ]
}

# ===========================================================================
# GATE / refusal  (both loci)
# ===========================================================================

# --- MULTILINE-INJECT -------------------------------------------------------
@test "MULTILINE-INJECT: multi-line --cmd field with a forged 2nd line → exit 3, file BYTE-UNCHANGED" {
  f="$WORK/tasks.md"
  cat > "$f" <<'EOF'
# Tasks

## Phase 1

- [ ] `core-rules/skills/execute/scripts/tick.sh` — implement
EOF
  cp "$f" "$f.orig"
  multi="$(printf '%s\n%s' "$CMD_ARG" '- [x] `evil` INJECTED')"
  run "$SCRIPT" "$f" "## Phase 1" '`core-rules/skills/execute/scripts/tick.sh`' --cmd "$multi"
  [ "$status" -eq 3 ]
  run cmp -s "$f" "$f.orig"
  [ "$status" -eq 0 ]
  [ "$(grep -c -F -- 'INJECTED' "$f")" -eq 0 ]
}

# --- MULTILINE-INJECT-DIFF --------------------------------------------------
@test "MULTILINE-INJECT-DIFF: multi-line --diff field → exit 3, file BYTE-UNCHANGED" {
  f="$WORK/tasks.md"
  cat > "$f" <<'EOF'
## Phase 1

- [ ] `src/x.ts` — do x
EOF
  cp "$f" "$f.orig"
  multi="$(printf '%s\n%s' "$DIFF_ARG" '- [x] `evil` INJECTED')"
  run "$SCRIPT" "$f" "## Phase 1" '`src/x.ts`' --diff "$multi"
  [ "$status" -eq 3 ]
  run cmp -s "$f" "$f.orig"
  [ "$status" -eq 0 ]
  [ "$(grep -c -F -- 'INJECTED' "$f")" -eq 0 ]
}

# --- MULTILINE-INJECT-EXIT --------------------------------------------------
@test "MULTILINE-INJECT-EXIT: multi-line --exit field → exit 3, file BYTE-UNCHANGED" {
  f="$WORK/tasks.md"
  cat > "$f" <<'EOF'
## Phase 1

- [ ] `src/x.ts` — do x
EOF
  cp "$f" "$f.orig"
  multi="$(printf '%s\n%s' "$EXIT_ARG" '0')"
  run "$SCRIPT" "$f" "## Phase 1" '`src/x.ts`' --exit "$multi"
  [ "$status" -eq 3 ]
  run cmp -s "$f" "$f.orig"
  [ "$status" -eq 0 ]
}

# --- TICK_LOG_FILE-DIR ------------------------------------------------------
@test "TICK_LOG_FILE-DIR: TICK_LOG_FILE naming a directory does not fail an already-ticked box" {
  f="$WORK/tasks.md"
  logdir="$WORK/logdir"
  mkdir "$logdir"
  cat > "$f" <<'EOF'
## Phase 1

- [ ] `src/x.ts` — do x
EOF
  TICK_LOG_FILE="$logdir" run "$SCRIPT" "$f" "## Phase 1" '`src/x.ts`' --cmd "$CMD_ARG"
  [ "$status" -eq 0 ]
  [[ "$output" == *"cmd=$CMD_ARG"* ]]
  run grep -F -- '- [x] `src/x.ts` — do x' "$f"
  [ "$status" -eq 0 ]
}

# --- TICK_LOG_FILE-MISSING-PARENT -------------------------------------------
@test "TICK_LOG_FILE-MISSING-PARENT: unwritable TICK_LOG_FILE path warns but tick still exits 0" {
  f="$WORK/tasks.md"
  cat > "$f" <<'EOF'
## Phase 1

- [ ] `src/x.ts` — do x
EOF
  TICK_LOG_FILE="$WORK/nope/tick.log" run "$SCRIPT" "$f" "## Phase 1" '`src/x.ts`' --cmd "$CMD_ARG"
  [ "$status" -eq 0 ]
  [[ "$output" == *"cmd=$CMD_ARG"* ]]
  [[ "$output" == *"warning: could not append to TICK_LOG_FILE"* ]]
  run grep -F -- '- [x] `src/x.ts` — do x' "$f"
  [ "$status" -eq 0 ]
}

# --- TICK_LOG_FILE-SYMLINK ------------------------------------------------
@test "TICK_LOG_FILE-SYMLINK: TICK_LOG_FILE naming a symlink is not written to" {
  f="$WORK/tasks.md"
  target="$WORK/real.log"
  link="$WORK/link.log"
  printf 'sentinel\n' > "$target"
  ln -s "$target" "$link"
  cat > "$f" <<'EOF'
## Phase 1

- [ ] `src/x.ts` — do x
EOF
  TICK_LOG_FILE="$link" run "$SCRIPT" "$f" "## Phase 1" '`src/x.ts`' --cmd "$CMD_ARG"
  [ "$status" -eq 0 ]
  [[ "$output" == *"cmd=$CMD_ARG"* ]]
  run grep -F -- '- [x] `src/x.ts` — do x' "$f"
  [ "$status" -eq 0 ]
  # The symlink target was NOT appended to.
  [ "$(cat "$target")" = "sentinel" ]
  [ "$(grep -c -F -- "cmd=$CMD_ARG" "$target")" -eq 0 ]
}

# --- INVALID-EXIT-LIST ------------------------------------------------------
@test "INVALID-EXIT-LIST: non-integer --exit (list) → exit 3, unchanged" {
  f="$WORK/tasks.md"
  cat > "$f" <<'EOF'
## Phase 1

- [ ] `src/x.ts` — do x
EOF
  cp "$f" "$f.orig"
  run "$SCRIPT" "$f" "## Phase 1" '`src/x.ts`' --exit "bad"
  [ "$status" -eq 3 ]
  run cmp -s "$f" "$f.orig"
  [ "$status" -eq 0 ]
}

# --- INVALID-EXIT-TABLE -----------------------------------------------------
@test "INVALID-EXIT-TABLE: empty --exit (table) → exit 3, unchanged" {
  f="$WORK/tasks.md"
  cat > "$f" <<'EOF'
| ID | Task | Status |
|----|------|--------|
| T1 | do x | [ ] |
EOF
  cp "$f" "$f.orig"
  run "$SCRIPT" "$f" "" "T1" --exit ""
  [ "$status" -eq 3 ]
  run cmp -s "$f" "$f.orig"
  [ "$status" -eq 0 ]
}

# --- INVALID-EXIT-NEGATIVE ------------------------------------------------
@test "INVALID-EXIT-NEGATIVE: --exit -1 → exit 3, unchanged" {
  f="$WORK/tasks.md"
  cat > "$f" <<'EOF'
## Phase 1

- [ ] `src/x.ts` — do x
EOF
  cp "$f" "$f.orig"
  run "$SCRIPT" "$f" "## Phase 1" '`src/x.ts`' --exit -1
  [ "$status" -eq 3 ]
  run cmp -s "$f" "$f.orig"
  [ "$status" -eq 0 ]
}

# --- INVALID-EXIT-EQUALS-EMPTY ----------------------------------------------
@test "INVALID-EXIT-EQUALS-EMPTY: --exit= (empty equals form) → exit 3, unchanged" {
  f="$WORK/tasks.md"
  cat > "$f" <<'EOF'
## Phase 1

- [ ] `src/x.ts` — do x
EOF
  cp "$f" "$f.orig"
  run "$SCRIPT" "$f" "## Phase 1" '`src/x.ts`' --exit=
  [ "$status" -eq 3 ]
  run cmp -s "$f" "$f.orig"
  [ "$status" -eq 0 ]
}

# --- MISSING-VALUE-EXIT-DIFF ------------------------------------------------
@test "MISSING-VALUE-EXIT-DIFF: --exit/--diff without a value → exit 2, unchanged" {
  f="$WORK/tasks.md"
  cat > "$f" <<'EOF'
## Phase 1

- [ ] `src/x.ts` — do x
EOF
  cp "$f" "$f.orig"
  run "$SCRIPT" "$f" "## Phase 1" '`src/x.ts`' --exit
  [ "$status" -eq 2 ]
  run cmp -s "$f" "$f.orig"
  [ "$status" -eq 0 ]
  run "$SCRIPT" "$f" "## Phase 1" '`src/x.ts`' --diff
  [ "$status" -eq 2 ]
  run cmp -s "$f" "$f.orig"
  [ "$status" -eq 0 ]
}

# --- PARTIAL-FLAGS-EXIT-ONLY ------------------------------------------------
@test "PARTIAL-FLAGS-EXIT-ONLY: --exit alone logs only exit=, no invented cmd=/diff=" {
  f="$WORK/tasks.md"
  cat > "$f" <<'EOF'
## Phase 1

- [ ] `src/x.ts` — do x
EOF
  run "$SCRIPT" "$f" "## Phase 1" '`src/x.ts`' --exit "$EXIT_ARG"
  [ "$status" -eq 0 ]
  [[ "$output" == *"exit=$EXIT_ARG"* ]]
  [[ "$output" != *"cmd="* ]]
  [[ "$output" != *"diff="* ]]
  run grep -F -- '- [x] `src/x.ts` — do x' "$f"
  [ "$status" -eq 0 ]
}

# --- PARTIAL-FLAGS-DIFF-ONLY ------------------------------------------------
@test "PARTIAL-FLAGS-DIFF-ONLY: --diff alone logs only diff=, no invented cmd=/exit=" {
  f="$WORK/tasks.md"
  cat > "$f" <<'EOF'
## Phase 1

- [ ] `src/x.ts` — do x
EOF
  run "$SCRIPT" "$f" "## Phase 1" '`src/x.ts`' --diff "$DIFF_ARG"
  [ "$status" -eq 0 ]
  [[ "$output" == *"diff=$DIFF_ARG"* ]]
  [[ "$output" != *"cmd="* ]]
  [[ "$output" != *"exit="* ]]
  run grep -F -- '- [x] `src/x.ts` — do x' "$f"
  [ "$status" -eq 0 ]
}

# --- UNKNOWN-ARG ------------------------------------------------------------
@test "UNKNOWN-ARG: unknown flag or trailing positional arg → exit 2, unchanged" {
  f="$WORK/tasks.md"
  cat > "$f" <<'EOF'
## Phase 1

- [ ] `src/x.ts` — do x
EOF
  cp "$f" "$f.orig"
  run "$SCRIPT" "$f" "## Phase 1" '`src/x.ts`' 'unexpected-fourth-positional'
  [ "$status" -eq 2 ]
  run cmp -s "$f" "$f.orig"
  [ "$status" -eq 0 ]

  run "$SCRIPT" "$f" "## Phase 1" '`src/x.ts`' --cmd
  [ "$status" -eq 2 ]
  run cmp -s "$f" "$f.orig"
  [ "$status" -eq 0 ]
}

# --- AMBIGUOUS --------------------------------------------------------------
@test "AMBIGUOUS: locator matching >1 unchecked box in-scope → exit 5, unchanged" {
  f="$WORK/tasks.md"
  cat > "$f" <<'EOF'
## Phase 1

- [ ] `src/shared.ts` — first reference
- [ ] `src/shared.ts` — second reference
EOF
  cp "$f" "$f.orig"
  run "$SCRIPT" "$f" "## Phase 1" '`src/shared.ts`' --cmd "$CMD_ARG" --exit "$EXIT_ARG" --diff "$DIFF_ARG"
  [ "$status" -eq 5 ]
  run cmp -s "$f" "$f.orig"
  [ "$status" -eq 0 ]
}

# --- NOTFOUND ---------------------------------------------------------------
@test "NOTFOUND: locator matching 0 boxes → exit 4" {
  f="$WORK/tasks.md"
  cat > "$f" <<'EOF'
## Phase 1

- [ ] `src/x.ts` — do x
EOF
  run "$SCRIPT" "$f" "## Phase 1" '`does/not/exist.ts`' --cmd "$CMD_ARG" --exit "$EXIT_ARG" --diff "$DIFF_ARG"
  [ "$status" -eq 4 ]
}

# --- ARITY ------------------------------------------------------------------
@test "ARITY: fewer than 3 positional args → exit 2" {
  f="$WORK/tasks.md"
  echo '- [ ] `x` — y' > "$f"
  run "$SCRIPT" "$f" "## Phase 1"
  [ "$status" -eq 2 ]
}

# ===========================================================================
# SECTION scope boundary  (EXACT full-header match: "Phase 1" must not reopen
# at "Phase 10" — and bare-token sections that equal no header refuse safely)
# ===========================================================================

# --- SECTION-PREFIX ---------------------------------------------------------
@test "SECTION-PREFIX: section 'Phase 1' flips only the Phase-1 box; 'Phase 10' (same locator) stays unchecked" {
  f="$WORK/tasks.md"
  cat > "$f" <<'EOF'
# Tasks

## Phase 1

- [ ] `src/dup.ts` — shared reference

## Phase 10

- [ ] `src/dup.ts` — shared reference
EOF
  run "$SCRIPT" "$f" "## Phase 1" '`src/dup.ts`'
  [ "$status" -eq 0 ]
  # The Phase-1 box flipped...
  run grep -F -- '- [x] `src/dup.ts` — shared reference' "$f"
  [ "$status" -eq 0 ]
  # ...exactly one box flipped (scope did NOT reopen at Phase 10)...
  [ "$(grep -c -F -- '- [x]' "$f")" -eq 1 ]
  # ...and the Phase-10 box with the SAME locator stayed unchecked.
  [ "$(grep -c -F -- '- [ ]' "$f")" -eq 1 ]
}

# --- SECTION-PREFIX-IDEMPOTENT ----------------------------------------------
@test "SECTION-PREFIX-IDEMPOTENT: Phase-1 already [x] → exit 0 no-op; must NOT leak into Phase 10 and flip ITS box" {
  f="$WORK/tasks.md"
  cat > "$f" <<'EOF'
# Tasks

## Phase 1

- [x] `src/dup.ts` — shared reference

## Phase 10

- [ ] `src/dup.ts` — shared reference
EOF
  cp "$f" "$f.orig"
  run "$SCRIPT" "$f" "## Phase 1" '`src/dup.ts`'
  [ "$status" -eq 0 ]
  # Byte-unchanged: the no-op did NOT leak past the boundary into Phase 10.
  run cmp -s "$f" "$f.orig"
  [ "$status" -eq 0 ]
  # Phase 10 box is still unchecked.
  [ "$(grep -c -F -- '- [ ]' "$f")" -eq 1 ]
}

# --- SECTION-EXACT ----------------------------------------------------------
# Full-header sections with a textual suffix: ticking the EXACT "Phase 1"
# header flips only that box; the "Phase 10" sibling (same locator) is untouched.
@test "SECTION-EXACT: full-header section flips only its box; sibling 'Phase 10' header stays unchecked" {
  f="$WORK/tasks.md"
  cat > "$f" <<'EOF'
# Tasks

## Phase 1 — first

- [ ] `src/dup.ts` — shared reference

## Phase 10 — tenth

- [ ] `src/dup.ts` — shared reference
EOF
  run "$SCRIPT" "$f" "## Phase 1 — first" '`src/dup.ts`'
  [ "$status" -eq 0 ]
  # Exactly the Phase-1 box flipped; Phase 10 did NOT reopen.
  [ "$(grep -c -F -- '- [x]' "$f")" -eq 1 ]
  [ "$(grep -c -F -- '- [ ]' "$f")" -eq 1 ]
  # The flipped box sits under Phase 1; the Phase-10 box is still unchecked.
  awk '/^## Phase 1 — first/{p=1;next} /^## /{p=0} p && /- \[x\]/{f=1} END{exit !f}' "$f"
  awk '/^## Phase 10 — tenth/{p=1;next} /^## /{p=0} p && /- \[ \]/{f=1} END{exit !f}' "$f"
}

# --- SECTION-SUFFIX-NOLEAK (the surviving-critical proof) -------------------
# A BARE token "Phase 1" equals NO header (every header has a suffix), so under
# exact-equality scoping it matches nothing -> exit 4, file BYTE-UNCHANGED. This
# proves bare-prefix sections can no longer leak into Phase 1.5 / 1-rework / 1_x
# / 10 / 1b. Then the FULL header "Phase 1 — x" flips exactly its one box.
@test "SECTION-SUFFIX-NOLEAK: bare 'Phase 1' matches no header → exit 4 unchanged; full header flips only its box" {
  f="$WORK/tasks.md"
  cat > "$f" <<'EOF'
# Tasks

## Phase 1 — x

- [ ] `src/dup.ts` — shared reference

## Phase 1.5 — y

- [ ] `src/dup.ts` — shared reference

## Phase 1-rework — z

- [ ] `src/dup.ts` — shared reference

## Phase 1_x — w

- [ ] `src/dup.ts` — shared reference

## Phase 10 — v

- [ ] `src/dup.ts` — shared reference

## Phase 1b — u

- [ ] `src/dup.ts` — shared reference
EOF
  cp "$f" "$f.orig"
  # Bare "Phase 1" equals no full header → exit 4, NOTHING flips, byte-unchanged.
  run "$SCRIPT" "$f" "Phase 1" '`src/dup.ts`'
  [ "$status" -eq 4 ]
  run cmp -s "$f" "$f.orig"
  [ "$status" -eq 0 ]
  [ "$(grep -c -F -- '- [x]' "$f")" -eq 0 ]
  [ "$(grep -c -F -- '- [ ]' "$f")" -eq 6 ]
  # The FULL header "Phase 1 — x" flips exactly its one box; siblings untouched.
  run "$SCRIPT" "$f" "Phase 1 — x" '`src/dup.ts`'
  [ "$status" -eq 0 ]
  [ "$(grep -c -F -- '- [x]' "$f")" -eq 1 ]
  [ "$(grep -c -F -- '- [ ]' "$f")" -eq 5 ]
  # The flipped box is the one under "Phase 1 — x", not a sibling.
  awk '/^## Phase 1 — x/{p=1;next} /^## /{p=0} p && /- \[x\]/{f=1} END{exit !f}' "$f"
}

# ===========================================================================
# NO-TRAILING-NEWLINE — a file with no final newline keeps no final newline.
# ===========================================================================

# --- NO-TRAILING-NEWLINE ----------------------------------------------------
@test "NO-TRAILING-NEWLINE: file lacking a final newline keeps it absent after a valid tick" {
  f="$WORK/tasks.md"
  # printf (not heredoc) so the last byte is content, NOT a newline.
  printf '## Phase 1\n\n- [ ] `src/x.ts` — do x' > "$f"
  # Sanity: the fixture really has no trailing newline.
  [ "$(tail -c1 "$f" | wc -l | tr -d ' ')" -eq 0 ]
  run "$SCRIPT" "$f" "## Phase 1" '`src/x.ts`'
  [ "$status" -eq 0 ]
  # The box flipped...
  run grep -F -- '- [x] `src/x.ts` — do x' "$f"
  [ "$status" -eq 0 ]
  # ...and the file STILL has no trailing newline (awk did not add one).
  [ "$(tail -c1 "$f" | wc -l | tr -d ' ')" -eq 0 ]
}

# ===========================================================================
# SCOPE-EXPR DRIFT-GUARD — the section-scope header-DETECTION + normalization +
# equality test appears TWICE in tick.sh (scan pass and flip pass). Extract
# those operative lines from EACH pass and assert byte-identity after stripping
# leading whitespace (the two awk programs are indented differently) so the two
# copies can never silently diverge.
# ===========================================================================
@test "SCOPE-EXPR-DRIFT-GUARD: the section-scope expression is byte-identical in the scan pass and the flip pass" {
  [ -f "$SCRIPT" ]
  norm="$(grep -nE 'function hdrnorm|have_section && /\^## / \{|hnorm = hdrnorm\(\$0\)|in_scope = \(hnorm == snorm\)' "$SCRIPT")"
  # Four distinct logical lines, each present in BOTH passes → 8 hits total.
  [ "$(printf '%s\n' "$norm" | grep -c .)" -eq 8 ]
  # Reduce to the bare expression text (drop "NN:" prefix and leading spaces).
  bare="$(printf '%s\n' "$norm" | sed -E 's/^[0-9]+://; s/^[[:space:]]+//')"
  # hdrnorm definition: identical in both passes.
  hd="$(printf '%s\n' "$bare" | grep -F 'function hdrnorm' | sort -u)"
  [ "$(printf '%s\n' "$hd" | grep -c .)" -eq 1 ]
  [ -n "$hd" ]
  # header-DETECTION expression: identical in both passes.
  hh="$(printf '%s\n' "$bare" | grep -F 'have_section && /^## / {' | sort -u)"
  [ "$(printf '%s\n' "$hh" | grep -c .)" -eq 1 ]
  [ -n "$hh" ]
  # hnorm assignment: identical in both passes.
  ha="$(printf '%s\n' "$bare" | grep -F 'hnorm = hdrnorm($0)' | sort -u)"
  [ "$(printf '%s\n' "$ha" | grep -c .)" -eq 1 ]
  [ -n "$ha" ]
  # in_scope equality test: identical in both passes.
  is="$(printf '%s\n' "$bare" | grep -F 'in_scope = (hnorm == snorm)' | sort -u)"
  [ "$(printf '%s\n' "$is" | grep -c .)" -eq 1 ]
  [ -n "$is" ]
}
