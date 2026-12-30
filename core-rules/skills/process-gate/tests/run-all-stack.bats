#!/usr/bin/env bats
# Tests for run-all.sh idx-5 stack-profile validator (DL-P7-08).
#
# Invariant: resolve_stack_validator uses `[ -f ... ]` (regular-file) because
# validators are run via `bash "$vpath"` — the exec bit is irrelevant. A
# present-but-mode-644 validator (e.g. after mirror-sync) must be located and
# run; only a missing regular file is "validator missing". Both lookup arms
# (absolute-path and candidate-loop) use `-f`.
#
# Discriminator: with -f a 644 validator is LOCATED + run via bash (its rc/output
# flows through); with -x it is treated as MISSING -> idx 5 fail -> BLOCKED.
#
# RED-GREEN (DL-P5-11 mandate): each scenario runs against BOTH the on-disk -f
# aggregator (GREEN: validator INVOKED) and a copy with -f flipped back to -x
# (RED: "validator missing" + BLOCKED). Same scenario, only the flip differs ->
# non-tautological.
#
# The staged validator is chmod 644 (NOT executable) on purpose — that is the
# whole point of the test.

setup() {
  unset PG_PUSH_TEST_SCOPE
  export TRELLIS_GATE_STATE_DIR="$BATS_TEST_TMPDIR/trellis-gate-state"
  REAL_SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)/scripts"
  STUB="$(mktemp -d)"
  mkdir -p "$STUB/scripts/lib"
  cp "$REAL_SCRIPTS/run-all.sh"      "$STUB/scripts/run-all.sh"
  # The Review row's validator (a missing one fails merge mode closed).
  printf '#!/usr/bin/env bash\necho "pass Review (fixture)"\nexit 0\n' > "$STUB/scripts/check-review.sh"
  chmod +x "$STUB/scripts/check-review.sh"
  cp "$REAL_SCRIPTS/lib/common.sh"   "$STUB/scripts/lib/common.sh"
  cp "$REAL_SCRIPTS/lib/diff-base.sh" "$STUB/scripts/lib/diff-base.sh"
  # The validator source guard run-all.sh loads through BASH_ENV.
  if [ -f "$REAL_SCRIPTS/lib/validator-env.sh" ]; then
    cp "$REAL_SCRIPTS/lib/validator-env.sh" "$STUB/scripts/lib/validator-env.sh"
  fi
  chmod +x "$STUB/scripts/run-all.sh"

  # One passing stub per run_gate idx so the only non-pass verdict driver is
  # idx 5 (the stack profile). Each exits 0 (pass).
  _stub() {
    local name="$1"
    cat > "$STUB/scripts/$name" <<EOF
#!/usr/bin/env bash
echo "[stub:$name] ran"
exit 0
EOF
    chmod +x "$STUB/scripts/$name"
  }
  _stub check-pr.sh
  _stub check-secrets.sh
  _stub check-bypass.sh
  _stub check-tests.sh
  _stub check-docs.sh
  _stub check-security-diff.sh

  # Row 8 (Anti-slop) is not dispatched through run_gate: the aggregator reads its
  # level off the first printed token so the row can render `n/a`, which no exit
  # code carries. It also fails closed when the script is absent, so a stub is
  # required here rather than optional — leaving it out makes every case in this
  # file BLOCKED on a missing validator instead of on idx 5.
  cat > "$STUB/scripts/check-slop.sh" <<'EOF'
#!/usr/bin/env bash
echo "info Anti-slop: n/a — posture off or undeclared"
exit 0
EOF
  chmod +x "$STUB/scripts/check-slop.sh"

  # Fixture git repo so common.sh range/project resolution does not error.
  PROJECT_DIR="$(mktemp -d)"
  (
    cd "$PROJECT_DIR" || exit 1
    git init -q -b main
    git config user.email "test@example.com"
    git config user.name  "test"
    git commit --allow-empty -q -m "init"
  )
  export CLAUDE_PROJECT_DIR="$PROJECT_DIR"
  unset CODEX_PROJECT_DIR

  # Side-file the validator writes to when INVOKED — observable regardless of
  # findings rendering (idx-5 pass suppresses the Findings section).
  INVOKED_MARKER="$(mktemp -u)"
}

teardown() {
  # Plain `&&` chains are unsafe here: a chain whose final condition is
  # legitimately false (e.g. the RED cases where INVOKED_MARKER never exists)
  # returns non-zero and bats fails the test on teardown. Use if-blocks so the
  # cleanup is a no-op-success, never a failure signal.
  if [ -n "${STUB:-}" ] && [ -d "$STUB" ]; then rm -rf "$STUB"; fi
  if [ -n "${PROJECT_DIR:-}" ] && [ -d "$PROJECT_DIR" ]; then rm -rf "$PROJECT_DIR"; fi
  if [ -n "${INVOKED_MARKER:-}" ] && [ -f "$INVOKED_MARKER" ]; then rm -f "$INVOKED_MARKER"; fi
  return 0
}

# Stage a 644 (NON-executable) validator that records its invocation to
# $INVOKED_MARKER and exits 0 (pass). $1 = absolute destination path.
_stage_validator_644() {
  local dest="$1"
  mkdir -p "$(dirname "$dest")"
  cat > "$dest" <<EOF
#!/usr/bin/env bash
printf 'invoked' > '$INVOKED_MARKER'
exit 0
EOF
  chmod 644 "$dest"   # deliberately NOT executable
  # Sanity: confirm the file is present and NOT executable (the test premise).
  [ -f "$dest" ]
  [ ! -x "$dest" ]
}

# Commit the fixture's gate config: pg_load_config and the validator lookup
# read the range BASE (main here), never the working tree.
_commit_gate_config() {
  git -C "$PROJECT_DIR" add -A
  git -C "$PROJECT_DIR" commit -qm "gate config"
}

# Stage and commit a local.config.sh that pg_load_config reads as data. It sets
# the stack profile + validators array (arrays cannot be exported, so config
# is the only path). Commits any validator staged in the project before it.
# $1 = the single validator entry (bare name or absolute path).
_stage_config() {
  local entry="$1"
  local cfgdir="$PROJECT_DIR/.claude/skills/process-gate-local"
  mkdir -p "$cfgdir"
  cat > "$cfgdir/local.config.sh" <<EOF
PROCESS_GATE_STACK_PROFILE="custom"
PROCESS_GATE_STACK_VALIDATORS=("$entry")
EOF
  _commit_gate_config
}

# Build a RED copy of the aggregator: flip the two `-f` tests back to `-x`.
# Guard: assert EXACTLY two `[ -f ` sites before the flip so we touch only the
# intended tests and nothing has drifted. Echoes the path to the red copy.
_make_red_copy() {
  local src="$STUB/scripts/run-all.sh"
  local red="$STUB/scripts/run-all-red.sh"
  local n
  n="$(grep -c '\[ -f ' "$src")"
  [ "$n" -eq 2 ]
  sed 's/\[ -f /[ -x /g' "$src" > "$red"
  chmod +x "$red"
  # The red copy must now have two `-x` tests and zero `-f` tests.
  [ "$(grep -c '\[ -x ' "$red")" -eq 2 ]
  [ "$(grep -c '\[ -f ' "$red")" -eq 0 ]
  printf '%s' "$red"
}

# --- candidate-loop arm (bare name -> resolved under a resolve dir) ----------

@test "GREEN candidate-loop: 644 validator at process-gate-local is LOCATED + INVOKED (idx5 pass)" {
  # Bare name resolves to $PROJECT_DIR/.claude/skills/process-gate-local/<name>
  # (a resolve dir for the candidate loop, line ~116).
  _stage_validator_644 "$PROJECT_DIR/.claude/skills/process-gate-local/stack-check.sh"
  _stage_config "stack-check.sh"

  run bash -c "cd '$PROJECT_DIR' && '$STUB/scripts/run-all.sh' --mode=merge --range=main..HEAD"
  [ "$status" -eq 0 ]                                  # MERGEABLE: validator passed
  [[ "$output" == *"Overall: MERGEABLE"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Stack profile:"* ]] || { echo "$output"; false; }
  [[ "$output" != *"validator missing"* ]] || { echo "$output"; false; }  # NOT reported missing
  [ -f "$INVOKED_MARKER" ]                             # the 644 validator RAN
  [ "$(cat "$INVOKED_MARKER")" = "invoked" ]
}

@test "RED candidate-loop: -x copy treats the 644 validator as MISSING -> idx5 fail -> BLOCKED" {
  _stage_validator_644 "$PROJECT_DIR/.claude/skills/process-gate-local/stack-check.sh"
  _stage_config "stack-check.sh"
  RED="$(_make_red_copy)"

  run bash -c "cd '$PROJECT_DIR' && '$RED' --mode=merge --range=main..HEAD"
  [ "$status" -eq 1 ]                                  # BLOCKED
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }
  [[ "$output" == *"validator missing"* ]] || { echo "$output"; false; }  # reported missing under -x
  [ ! -f "$INVOKED_MARKER" ]                           # validator was NEVER run
}

# --- absolute-path arm (an absolute path inside the project) -----------------
# An absolute validator must be a project file: it runs as its base copy, like
# a bare name. One outside the project is refused (config-validators.bats).

@test "GREEN absolute-path: 644 validator given by absolute path is LOCATED + INVOKED (idx5 pass)" {
  local vabs="$PROJECT_DIR/abs-validator.sh"
  _stage_validator_644 "$vabs"
  _stage_config "$vabs"

  run bash -c "cd '$PROJECT_DIR' && '$STUB/scripts/run-all.sh' --mode=merge --range=main..HEAD"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Overall: MERGEABLE"* ]] || { echo "$output"; false; }
  [[ "$output" != *"validator missing"* ]] || { echo "$output"; false; }
  [ -f "$INVOKED_MARKER" ]
  [ "$(cat "$INVOKED_MARKER")" = "invoked" ]
}

@test "RED absolute-path: -x copy treats the 644 absolute validator as MISSING -> BLOCKED" {
  local vabs="$PROJECT_DIR/abs-validator.sh"
  _stage_validator_644 "$vabs"
  _stage_config "$vabs"
  RED="$(_make_red_copy)"

  run bash -c "cd '$PROJECT_DIR' && '$RED' --mode=merge --range=main..HEAD"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }
  [[ "$output" == *"validator missing"* ]] || { echo "$output"; false; }
  [ ! -f "$INVOKED_MARKER" ]
}

# --- BRIGHT LINE survives (DL-P7-04): a PRESENT validator that RUNS + FAILS
# still hard-fails. -f must not loosen a genuine failure to warn. -----------

@test "BRIGHT LINE: a 644 validator that RUNS and exits 1 still hard-fails (idx5 fail -> BLOCKED)" {
  local vabs="$PROJECT_DIR/abs-failing.sh"
  mkdir -p "$(dirname "$vabs")"
  cat > "$vabs" <<EOF
#!/usr/bin/env bash
printf 'invoked' > '$INVOKED_MARKER'
echo "stack validator says NO"
exit 1
EOF
  chmod 644 "$vabs"
  _stage_config "$vabs"

  run bash -c "cd '$PROJECT_DIR' && '$STUB/scripts/run-all.sh' --mode=merge --range=main..HEAD"
  [ "$status" -eq 1 ]                                  # BLOCKED (genuine fail)
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }
  [[ "$output" != *"validator missing"* ]] || { echo "$output"; false; }  # it was FOUND, not missing
  [ -f "$INVOKED_MARKER" ]                             # and it actually RAN
}

# --- Stack profile with no validators renders n/a, never warn --------------

@test "stack: an UNSET validators array with a declared profile renders n/a and leaves Overall MERGEABLE" {
  local cfgdir="$PROJECT_DIR/.claude/skills/process-gate-local"
  mkdir -p "$cfgdir"
  cat > "$cfgdir/local.config.sh" <<EOF
PROCESS_GATE_STACK_PROFILE="custom"
EOF
  _commit_gate_config
  run bash -c "cd '$PROJECT_DIR' && unset PROCESS_GATE_STACK_VALIDATORS; '$STUB/scripts/run-all.sh' --mode=merge --range=main..HEAD"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Overall: MERGEABLE"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Stack profile:"*"n/a"* ]] || { echo "$output"; false; }
}

@test "stack: a DECLARED-EMPTY validators array renders n/a and leaves Overall MERGEABLE" {
  local cfgdir="$PROJECT_DIR/.claude/skills/process-gate-local"
  mkdir -p "$cfgdir"
  cat > "$cfgdir/local.config.sh" <<EOF
PROCESS_GATE_STACK_PROFILE="custom"
PROCESS_GATE_STACK_VALIDATORS=()
EOF
  _commit_gate_config
  run bash -c "cd '$PROJECT_DIR' && '$STUB/scripts/run-all.sh' --mode=merge --range=main..HEAD"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Overall: MERGEABLE"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Stack profile:"*"n/a"* ]] || { echo "$output"; false; }
}

@test "stack: a BLANK-ONLY validators array renders n/a and leaves Overall MERGEABLE" {
  local cfgdir="$PROJECT_DIR/.claude/skills/process-gate-local"
  mkdir -p "$cfgdir"
  cat > "$cfgdir/local.config.sh" <<EOF
PROCESS_GATE_STACK_PROFILE="custom"
PROCESS_GATE_STACK_VALIDATORS=("" "")
EOF
  _commit_gate_config
  run bash -c "cd '$PROJECT_DIR' && '$STUB/scripts/run-all.sh' --mode=merge --range=main..HEAD"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Overall: MERGEABLE"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Stack profile:"*"n/a"* ]] || { echo "$output"; false; }
}

@test "a found validator leaves no broken-pipe noise when SIGPIPE is ignored" {
  local slow='    pg_normalize_rel "$dir/$v"'
  _stage_validator_644 "$PROJECT_DIR/.claude/skills/process-gate-local/stack-check.sh"
  _stage_config "stack-check.sh"
  # Git and some harnesses start hooks with SIGPIPE ignored, so a producer
  # whose reader has left prints an error instead of ending quietly. A pause
  # after each candidate lets the reader leave first, every time.
  [ "$(grep -cxF "$slow" "$STUB/scripts/run-all.sh")" -eq 1 ]
  awk -v line="$slow" '{ print } $0 == line { print "    sleep 0.3" }' "$STUB/scripts/run-all.sh" > "$STUB/slow"
  cat "$STUB/slow" > "$STUB/scripts/run-all.sh"
  run env CLAUDE_PROJECT_DIR="$PROJECT_DIR" bash -c "trap '' PIPE; cd '$PROJECT_DIR' && '$STUB/scripts/run-all.sh' --mode=merge --range=main..HEAD"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" != *'Broken pipe'* ]] || { echo "$output"; false; }
}

@test "a push hands check-pr.sh the live branch tips of the remote; a merge does not" {
  local seen="$BATS_TEST_TMPDIR/seen"
  printf '#!/usr/bin/env bash\necho "args=[$*] env=[${TRELLIS_PREPUSH_REMOTE_TIPS_FILE-unset}]" > "%s"\necho "pass PR hygiene"\n' "$seen" > "$STUB/scripts/check-pr.sh"
  run env TRELLIS_PREPUSH_REMOTE_TIPS_FILE=/x/tips bash -c "cd '$PROJECT_DIR' && '$STUB/scripts/run-all.sh' --mode=push --range=main..HEAD"
  grep -qF -- '--published-tips=/x/tips' "$seen" && grep -qF 'env=[unset]' "$seen" || { echo "$output"; cat "$seen"; false; }
  rm -f "$seen"
  run env TRELLIS_PREPUSH_REMOTE_TIPS_FILE=/x/tips bash -c "cd '$PROJECT_DIR' && '$STUB/scripts/run-all.sh' --mode=merge --range=main..HEAD"
  grep -qF 'args=[' "$seen" && ! grep -qF -- '--published-tips' "$seen" || { echo "$output"; cat "$seen"; false; }
}
