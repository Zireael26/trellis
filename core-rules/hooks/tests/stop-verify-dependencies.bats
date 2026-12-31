#!/usr/bin/env bats
# U3(a): dependency availability is advisory, never executed/pass evidence.
# Stop never runs a test suite, so the TypeScript check (npx tsc) carries the
# availability cases; the package test script is only named as deferred.
load helpers

setup() {
  export HOME="$BATS_TEST_TMPDIR/home" TRELLIS_HOME="$BATS_TEST_TMPDIR/trellis"
  export TRELLIS_ROOT="$(cd "$HOOKS_DIR/../.." && pwd -P)"
  PROJECT_DIR="$BATS_TEST_TMPDIR/project"
  mkdir -p "$HOME" "$TRELLIS_HOME" "$PROJECT_DIR" "$BATS_TEST_TMPDIR/bin"
  PROJECT_DIR="$(cd "$PROJECT_DIR" && pwd -P)"
  export CLAUDE_PROJECT_DIR="$PROJECT_DIR" CODEX_PROJECT_DIR="$PROJECT_DIR"
  export CALL_LOG="$BATS_TEST_TMPDIR/calls" TOOL_STATUS=0
  ln -s "$(command -v jq)" "$BATS_TEST_TMPDIR/bin/jq"
  export PATH="$BATS_TEST_TMPDIR/bin:/usr/bin:/bin"
  git -C "$PROJECT_DIR" init -q
  git -C "$PROJECT_DIR" config user.email ci-bats@trellis.test
  git -C "$PROJECT_DIR" config user.name 'Trellis CI'
  git -C "$PROJECT_DIR" commit --allow-empty -qm init
  printf '%s\n' 'export const changed = true;' > "$PROJECT_DIR/app.ts"
  printf '%s\n' '{"scripts":{"test":"turbo run test"},"devDependencies":{"turbo":"1"}}' > "$PROJECT_DIR/package.json"
  touch "$PROJECT_DIR/pnpm-lock.yaml"
  cat > "$BATS_TEST_TMPDIR/bin/pnpm" <<'EOF'
#!/bin/bash
case " $* " in *" --listFilesOnly "*) printf '%s\n' "$PWD/app.ts"; exit 0 ;; esac
printf '%s|%s|%s\n' "$PWD" "$(basename "$0")" "$*" >> "$CALL_LOG"
[ "${TOOL_STATUS:-0}" -eq 0 ] || printf '%s\n' 'turbo: command not found'
exit "${TOOL_STATUS:-0}"
EOF
  chmod +x "$BATS_TEST_TMPDIR/bin/pnpm"
  cp "$BATS_TEST_TMPDIR/bin/pnpm" "$BATS_TEST_TMPDIR/bin/npx"
  printf '{}\n' > "$PROJECT_DIR/tsconfig.json"
  : > "$CALL_LOG"
}

run_hook() {
  : > "$CALL_LOG"
  local input="${1:-}"
  [ -n "$input" ] || input='{}'
  run bash "$candidate" <<<"$input"
}

assert_unavailable() {
  [ "$status" -eq 0 ]
  printf '%s' "$output" | jq -se 'length == 1 and (.[0].decision != "block")' >/dev/null
  [[ "$output" == *'verification unavailable: dependencies not installed'* ]] || false
  [[ "$output" != *'no typecheck/lint/test configured'* ]] || false
  if [ "$candidate" = "$HOOKS_DIR/stop-verify.sh" ]; then
    printf '%s' "$output" | jq -e '.additionalContext | contains("verification unavailable")' >/dev/null
  else
    printf '%s' "$output" | jq -e '.systemMessage | contains("verification unavailable")' >/dev/null
  fi
}

assert_block() {
  if [ "$candidate" = "$HOOKS_DIR/stop-verify.sh" ]; then
    [ "$status" -eq 2 ]
  else
    [ "$status" -eq 0 ]
  fi
  printf '%s' "$output" | jq -e --arg step "$1" '.decision == "block" and (.reason | startswith($step))' >/dev/null
}

# assert_tests_deferred <names> — the visible push-gate line, and no suite ran.
assert_tests_deferred() {
  [[ "$output" == *"tests deferred to the push gate, not run at Stop: $1."* ]] || { echo "$output"; return 1; }
  ! grep -qE '(^|\|)(pytest|pnpm|fast)\||^(cargo|go)\|test' "$CALL_LOG" || { cat "$CALL_LOG"; return 1; }
}

# The local runner stubs record their invocation and fail only the selected
# suite. The scoped Go vet command remains successful.
make_mixed_test_runners() {
  mkdir -p "$PROJECT_DIR/.venv/bin"
  touch "$PROJECT_DIR/test_changed.py"
  cat > "$PROJECT_DIR/.venv/bin/pytest" <<'EOF'
#!/bin/bash
printf 'pytest|%s\n' "$*" >> "$CALL_LOG"
[ "${FAIL_TARGET:-}" != pytest ] || { echo 'pytest failed'; exit 17; }
EOF
  cat > "$BATS_TEST_TMPDIR/bin/cargo" <<'EOF'
#!/bin/bash
printf 'cargo|%s\n' "$*" >> "$CALL_LOG"
[ "${FAIL_TARGET:-}" != cargo ] || [ "$1" != test ] || { echo 'cargo test failed'; exit 18; }
EOF
  cat > "$BATS_TEST_TMPDIR/bin/go" <<'EOF'
#!/bin/bash
printf 'go|%s\n' "$*" >> "$CALL_LOG"
[ "${FAIL_TARGET:-}" != go ] || [ "$1" != test ] || { echo 'go test failed'; exit 19; }
EOF
  chmod +x "$PROJECT_DIR/.venv/bin/pytest" "$BATS_TEST_TMPDIR/bin/cargo" "$BATS_TEST_TMPDIR/bin/go"
}

seed_go_package_change() {
  printf 'module example.invalid/fixture\n' > "$PROJECT_DIR/go.mod"
  printf 'package fixture\n' > "$PROJECT_DIR/main.go"
  git -C "$PROJECT_DIR" add go.mod main.go
  git -C "$PROJECT_DIR" commit -qm go
  printf '\nconst Changed = 1\n' >> "$PROJECT_DIR/main.go"
}

_r2_l4_serial_tests() {
  local harness="$1" candidate runner name
  if [ "$harness" = claude ]; then candidate="$HOOKS_DIR/stop-verify.sh"; else candidate="$CODEX_HOOKS_DIR/stop-verify.sh"; fi
  export PROCESS_GATE_NO_RECEIPTS=1 LOCK_DIR="$BATS_TEST_TMPDIR/test-lock" OVERLAP="$BATS_TEST_TMPDIR/overlap"
  printf '%s\n' '{"scripts":{"test":"echo ok"}}' > "$PROJECT_DIR/package.json"
  touch "$PROJECT_DIR/pyproject.toml" "$PROJECT_DIR/Cargo.toml" "$PROJECT_DIR/test_changed.py"
  seed_go_package_change
  mkdir -p "$PROJECT_DIR/node_modules" "$PROJECT_DIR/.venv/bin"
  cat > "$BATS_TEST_TMPDIR/runner" <<'EOF'
#!/bin/bash
name="$(basename "$0")"
[ "$name" != go ] || [ "$1" != vet ] || { printf 'go|%s\n' "$*" >> "$CALL_LOG"; exit 0; }
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  printf '%s %s\n' "$name" "$*" >> "$OVERLAP"
  exit 0
fi
printf '%s|%s\n' "$name" "$*" >> "$CALL_LOG"
sleep 0.3
rmdir "$LOCK_DIR"
EOF
  for name in pnpm cargo go; do cp "$BATS_TEST_TMPDIR/runner" "$BATS_TEST_TMPDIR/bin/$name"; chmod +x "$BATS_TEST_TMPDIR/bin/$name"; done
  cp "$BATS_TEST_TMPDIR/runner" "$PROJECT_DIR/.venv/bin/pytest"
  chmod +x "$PROJECT_DIR/.venv/bin/pytest"
  (cd "$PROJECT_DIR" && rm tsconfig.json)
  run_hook
  [ "$status" -eq 0 ]; [[ "$output" != *'"decision":"block"'* ]] || false
  [ ! -s "$OVERLAP" ] || { printf 'overlapping checks: '; cat "$OVERLAP"; false; }
  ! grep -q '^cargo|' "$CALL_LOG" || { cat "$CALL_LOG"; false; }
  grep -qx 'go|vet .' "$CALL_LOG"
  [[ "$output" == *'checks that run project build code deferred to the push gate, not run at Stop: cargo check, cargo clippy.'* ]] || { echo "$output"; false; }
  assert_tests_deferred 'package test script, Python tests (runner unspecified), cargo test, go test'
}

@test "R2 L4: Claude mixed manifests run no suite and no cargo build" {
  _r2_l4_serial_tests claude
}

@test "R2 L4: Codex mixed manifests run no suite and no cargo build" {
  _r2_l4_serial_tests codex
}

@test "143-stop package manifest without a test cannot hide pytest from the deferral" {
  export PROCESS_GATE_NO_RECEIPTS=1 FAIL_TARGET=pytest
  printf '{}\n' > "$PROJECT_DIR/package.json"
  touch "$PROJECT_DIR/pyproject.toml"
  make_mixed_test_runners
  local candidate
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    run_hook
    [ "$status" -eq 0 ]
    assert_tests_deferred 'Python tests (runner unspecified)'
  done
}

@test "143-stop package and python tests are both deferred and neither can block" {
  export PROCESS_GATE_NO_RECEIPTS=1 FAIL_TARGET=pytest
  printf '%s\n' '{"scripts":{"test":"echo ok"}}' > "$PROJECT_DIR/package.json"
  touch "$PROJECT_DIR/pyproject.toml"
  make_mixed_test_runners
  local candidate
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    run_hook
    [ "$status" -eq 0 ]
    [[ "$output" != *'"decision":"block"'* ]] || false
    assert_tests_deferred 'package test script, Python tests (runner unspecified)'
  done
}

@test "143-stop mixed package, cargo and go tests are deferred while go vet runs" {
  export PROCESS_GATE_NO_RECEIPTS=1
  printf '%s\n' '{"scripts":{"test":"echo ok"}}' > "$PROJECT_DIR/package.json"
  touch "$PROJECT_DIR/Cargo.toml"
  seed_go_package_change
  make_mixed_test_runners
  local candidate target
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    for target in cargo go; do
      export FAIL_TARGET="$target"
      run_hook
      [ "$status" -eq 0 ]
      [[ "$output" != *'"decision":"block"'* ]] || false
      assert_tests_deferred 'package test script, Python tests (runner unspecified), cargo test, go test'
      ! grep -q '^cargo|' "$CALL_LOG" || { cat "$CALL_LOG"; false; }
      grep -qx 'go|vet .' "$CALL_LOG"
    done
  done
}

@test "143-stop a missing package manager no longer blocks: the test script and fast command are deferred" {
  export PROCESS_GATE_NO_RECEIPTS=1
  printf '%s\n' '{"scripts":{"test":"echo ok"}}' > "$PROJECT_DIR/package.json"
  (cd "$PROJECT_DIR" && rm tsconfig.json)
  mv "$BATS_TEST_TMPDIR/bin/pnpm" "$BATS_TEST_TMPDIR/pnpm.saved"
  local candidate
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    run_hook
    [ "$status" -eq 0 ]; [[ "$output" != *'"decision":"block"'* ]] || false
    assert_tests_deferred 'package test script'
  done
  printf '#!/bin/bash\nprintf "fast|run\\n" >> "$CALL_LOG"\n' > "$BATS_TEST_TMPDIR/bin/fast_suite"
  chmod +x "$BATS_TEST_TMPDIR/bin/fast_suite"
  jq -nc --arg root "$PROJECT_DIR" '{projects:{($root):{stop_checks:{fast:"fast_suite"}}}}' > "$TRELLIS_HOME/config.json"
  chmod 600 "$TRELLIS_HOME/config.json"
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    run_hook
    [ "$status" -eq 0 ]; [[ "$output" != *'"decision":"block"'* ]] || false
    assert_tests_deferred 'package test script'
    [[ "$output" == *'stop-verify: stop_checks.fast (fast_suite) is retired and never runs: the push gate runs only tracked commands, so cover it with PROCESS_GATE_TEST_CMD.'* ]] || { echo "$output"; return 1; }
    [ ! -s "$CALL_LOG" ]
  done
}

@test "143-stop host fast override is named with every mixed-language suite and never runs" {
  export PROCESS_GATE_NO_RECEIPTS=1 FAIL_TARGET=''
  printf '%s\n' '{"scripts":{"test":"echo ok"}}' > "$PROJECT_DIR/package.json"
  touch "$PROJECT_DIR/pyproject.toml" "$PROJECT_DIR/Cargo.toml"
  seed_go_package_change
  make_mixed_test_runners
  printf '#!/bin/bash\nprintf "fast|run\\n" >> "$CALL_LOG"\n' > "$BATS_TEST_TMPDIR/bin/fast_suite"
  chmod +x "$BATS_TEST_TMPDIR/bin/fast_suite"
  jq -nc --arg root "$PROJECT_DIR" '{projects:{($root):{stop_checks:{fast:"fast_suite"}}}}' > "$TRELLIS_HOME/config.json"
  chmod 600 "$TRELLIS_HOME/config.json"
  local candidate
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    run_hook
    [ "$status" -eq 0 ]
    assert_tests_deferred 'package test script, Python tests (runner unspecified), cargo test, go test'
    [[ "$output" == *'stop-verify: stop_checks.fast (fast_suite) is retired and never runs: the push gate runs only tracked commands, so cover it with PROCESS_GATE_TEST_CMD.'* ]] || { echo "$output"; return 1; }
    ! grep -q '^cargo|' "$CALL_LOG" || { cat "$CALL_LOG"; false; }
    grep -qx 'go|vet .' "$CALL_LOG"
  done
}

@test "143-stop Stop lint recognizes supported flat config extensions" {
  export PROCESS_GATE_NO_RECEIPTS=1
  printf '{}\n' > "$PROJECT_DIR/package.json"
  mkdir -p "$PROJECT_DIR/node_modules/.bin"
  cat > "$PROJECT_DIR/node_modules/.bin/eslint" <<'EOF'
#!/bin/bash
printf 'eslint|%s\n' "$*" >> "$CALL_LOG"
[ "$1" != --version ] || { echo v9.0.0; exit 0; }
echo 'flat lint failed'
exit 5
EOF
  chmod +x "$PROJECT_DIR/node_modules/.bin/eslint"
  local candidate ext
  for ext in cjs mts cts; do
    touch "$PROJECT_DIR/eslint.config.$ext"
    for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
      run_hook
      assert_block 'lint (eslint):'
      [[ "$output" == *'flat lint failed'* ]] || false
    done
    mv "$PROJECT_DIR/eslint.config.$ext" "$BATS_TEST_TMPDIR/config.$ext"
  done
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    run_hook
    [ "$status" -eq 0 ]
    ! grep -q '^eslint|' "$CALL_LOG"
  done
}

@test "143-stop broken local eslint version probe cannot silently drop lint" {
  export PROCESS_GATE_NO_RECEIPTS=1
  printf '{}\n' > "$PROJECT_DIR/package.json"
  touch "$PROJECT_DIR/eslint.config.js"
  mkdir -p "$PROJECT_DIR/node_modules/.bin"
  cat > "$PROJECT_DIR/node_modules/.bin/eslint" <<'EOF'
#!/bin/bash
printf 'eslint|%s\n' "$*" >> "$CALL_LOG"
[ "$1" != --version ] || { [ "${BROKEN_VERSION:-1}" = 0 ] && { echo v9.0.0; exit 0; }; exit 4; }
[ "${BROKEN_LINT:-1}" = 0 ] || { echo 'lint failed'; exit 5; }
EOF
  chmod +x "$PROJECT_DIR/node_modules/.bin/eslint"
  local candidate
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    export BROKEN_VERSION=1 BROKEN_LINT=1
    run_hook
    assert_block 'lint (eslint):'
    [[ "$output" == *'lint failed'* ]] || false
    grep -q '^eslint|\. --quiet$' "$CALL_LOG"
    export BROKEN_VERSION=1 BROKEN_LINT=0
    run_hook
    [ "$status" -eq 0 ]
    [[ "$output" != *'"decision":"block"'* ]] || false
    [[ "$output" == *'eslint version probe failed'* ]] || false
    grep -q '^eslint|\. --quiet$' "$CALL_LOG"
    run_hook
    [ "$status" -eq 0 ]
    [[ "$output" == *'eslint version probe failed'* ]] || false
    [[ "$output" != *'checks reused'* ]] || false
    grep -q '^eslint|\. --quiet$' "$CALL_LOG"
    export BROKEN_VERSION=0 BROKEN_LINT=0
    run_hook
    [ "$status" -eq 0 ]
    [[ "$output" != *'"decision":"block"'* ]] || false
    [[ "$output" != *'eslint version probe failed'* ]] || false
  done
}

# A configured eslint that is not installed must be named, never passed over: a
# Stop that only type-checked recorded a verified receipt and said nothing.
missing_eslint_is_named() {
  local candidate="$1" lv="$PROJECT_DIR/.git/trellis-local/last-verified.json"
  printf '#!/bin/bash\nexit 1\n' > "$BATS_TEST_TMPDIR/bin/npx"
  mkdir -p "$PROJECT_DIR/node_modules/.bin"
  cat > "$PROJECT_DIR/node_modules/.bin/tsc" <<'EOF'
#!/bin/bash
case " $* " in *" --listFilesOnly "*) echo "$PWD/app.ts"; exit 0 ;; esac
if grep -q false app.ts; then echo mock-type-error; exit 1; fi
EOF
  chmod +x "$PROJECT_DIR/node_modules/.bin/tsc"
  printf 'node_modules\n' > "$PROJECT_DIR/.gitignore"
  printf '{}\n' > "$PROJECT_DIR/package.json"
  touch "$PROJECT_DIR/eslint.config.js"
  git -C "$PROJECT_DIR" add -A
  git -C "$PROJECT_DIR" commit -qm base
  echo note > "$PROJECT_DIR/note.md"
  run_hook '{"session_id":"s"}'      # a docs-only Stop leaves the first record
  echo 'export const changed = 1' > "$PROJECT_DIR/app.ts"
  run_hook '{"session_id":"s"}'
  [[ "$output" == *'"decision":"block"'* ]] || { echo "not blocked: $output"; cat "$lv"; return 1; }
  [[ "$output" == *'eslint not found on PATH; lint (eslint) skipped'* ]] || { echo "not named: $output"; return 1; }
  # The type check may have passed, but no record may call this tree verified.
  [ ! -f "$lv" ] || jq -e '.unverified != null' "$lv" >/dev/null || { cat "$lv"; return 1; }
}

@test "Claude names a configured eslint that is not installed" {
  missing_eslint_is_named "$HOOKS_DIR/stop-verify.sh"
}

@test "Codex names a configured eslint that is not installed" {
  missing_eslint_is_named "$CODEX_HOOKS_DIR/stop-verify.sh"
}

missing_eslint_then_type_error() {
  local candidate="$1" lv="$PROJECT_DIR/.git/trellis-local/last-verified.json"
  missing_eslint_is_named "$candidate"
  echo 'export const changed: number = false' > "$PROJECT_DIR/app.ts"
  run_hook '{"session_id":"s"}'
  echo "$output"
  assert_block 'typecheck (tsc):'
  [[ "$output" == *mock-type-error* ]] || false
  [ ! -f "$lv" ] || jq -e '.unverified != "escaped after 2 blocks"' "$lv" >/dev/null
  run_hook '{"session_id":"s"}'
  [ "$status" -eq 0 ]
  jq -e '.unverified == "escaped after 2 blocks" and (.block_reason | contains("mock-type-error"))' "$lv" >/dev/null
}

@test "Claude blocks the first type error after a missing eslint on the same paths" {
  missing_eslint_then_type_error "$HOOKS_DIR/stop-verify.sh"
}

@test "Codex blocks the first type error after a missing eslint on the same paths" {
  missing_eslint_then_type_error "$CODEX_HOOKS_DIR/stop-verify.sh"
}

# One Stop per step, each on new content of one file: "missing" has only the
# absent eslint to report, "fail" also has a type error.
stop_sequence() {
  local step value got=""
  rm -f "$PROJECT_DIR/.claude/.fail-counter" "$PROJECT_DIR/.codex/.fail-counter"
  for step in $1; do
    n=$((n + 1)) value="$n"
    [ "$step" = missing ] || value="$n + false"
    echo "export const changed = $value" > "$PROJECT_DIR/app.ts"
    run_hook '{"session_id":"s"}'
    [ "$step" = missing ] || [[ "$output" == *mock-type-error* ]] || { echo "no type error: $output"; return 1; }
    if [[ "$output" == *'"decision":"block"'* ]]; then got="$got block"; else got="$got allow"; fi
  done
  [ "${got# }" = "$2" ] || { echo "$1: got${got}, wanted $2"; return 1; }
}

failed_checks_in_a_row() {
  local candidate="$1" n=1
  missing_eslint_is_named "$candidate"
  # A Stop without a failed check ends the row of failed checks.
  stop_sequence 'fail missing fail fail' 'block allow block allow'
  # No endless loop: every row still reaches the escape.
  stop_sequence 'missing fail fail' 'block block allow'
  stop_sequence 'missing missing missing fail fail' 'block allow allow block allow'
}

@test "Claude blocks a new type error after a Stop with only a missing eslint" {
  failed_checks_in_a_row "$HOOKS_DIR/stop-verify.sh"
}

@test "Codex blocks a new type error after a Stop with only a missing eslint" {
  failed_checks_in_a_row "$CODEX_HOOKS_DIR/stop-verify.sh"
}

# stop_on VALUE WANTED: one Stop with app.ts holding VALUE.
stop_on() {
  local got=allow
  echo "export const changed = $1" > "$PROJECT_DIR/app.ts"
  run_hook '{"session_id":"s"}'
  [[ "$output" != *'"decision":"block"'* ]] || got=block
  [ "$got" = "$2" ] || { echo "$1: got $got, wanted $2: $output"; return 1; }
}

# The Stop on a tree already recorded with only a missing eslint takes a
# shorter path than the first one. It ends the row of failed checks as well.
return_to_missing_eslint() {
  local candidate="$1"
  missing_eslint_is_named "$candidate"    # blocks on the value 1
  stop_on 1 allow                         # and escapes: the record
  stop_on '1 + false' block
  stop_on 1 allow
  [[ "$output" == *'nothing changed since the last Stop'* ]] || { echo "$output"; return 1; }
  stop_on '2 + false' block
  # No endless loop: the second failed check in a row still escapes, and the
  # Stop on that recorded failure does not end the row.
  stop_on '3 + false' allow
  stop_on '3 + false' allow
  [[ "$output" == *'nothing changed since the last Stop'* ]] || { echo "$output"; return 1; }
  stop_on '4 + false' allow
}

@test "Claude blocks a new type error after a return to a recorded missing eslint" {
  return_to_missing_eslint "$HOOKS_DIR/stop-verify.sh"
}

@test "Codex blocks a new type error after a return to a recorded missing eslint" {
  return_to_missing_eslint "$CODEX_HOOKS_DIR/stop-verify.sh"
}

# The same for a tree recorded with nothing worse than a deferred test suite.
return_to_deferred_tests() {
  local candidate="$1" lv="$PROJECT_DIR/.git/trellis-local/last-verified.json"
  missing_eslint_is_named "$candidate"
  rm "$PROJECT_DIR/eslint.config.js"
  printf '{"scripts":{"test":"vitest run"}}\n' > "$PROJECT_DIR/package.json"
  stop_on 1 allow                         # the record
  jq -e '.unverified == "deferred to the push gate" and (.block_reason // "") == ""' "$lv" >/dev/null || { cat "$lv"; return 1; }
  stop_on '1 + false' block
  stop_on 1 allow
  [[ "$output" == *'nothing changed since the last Stop'* ]] || { echo "$output"; return 1; }
  stop_on '2 + false' block
  # No endless loop: the second failed check in a row still escapes, and the
  # Stop on that recorded failure does not end the row.
  stop_on '3 + false' allow
  stop_on '3 + false' allow
  stop_on '4 + false' allow
}

@test "Claude blocks a new type error after a return to a tree with deferred tests" {
  return_to_deferred_tests "$HOOKS_DIR/stop-verify.sh"
}

@test "Codex blocks a new type error after a return to a tree with deferred tests" {
  return_to_deferred_tests "$CODEX_HOOKS_DIR/stop-verify.sh"
}

@test "a repeated missing eslint still records an unverified Stop" {
  local candidate="$HOOKS_DIR/stop-verify.sh"
  missing_eslint_is_named "$candidate"
  run_hook '{"session_id":"s"}'
  [ "$status" -eq 0 ]
  jq -e '.unverified == "escaped after 2 blocks" and (.block_reason | contains("eslint not found"))' \
    "$PROJECT_DIR/.git/trellis-local/last-verified.json" >/dev/null
}

@test "U3 missing dependencies skip runner without failure counter or executed receipt" {
  export TOOL_STATUS=127 PROCESS_GATE_NO_RECEIPTS=1
  local candidate
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    run_hook
    assert_unavailable
    [ ! -s "$CALL_LOG" ]
    [ ! -f "$PROJECT_DIR/.claude/.fail-counter" ]
    [ ! -f "$PROJECT_DIR/.codex/.fail-counter" ]
    [ ! -d "$PROJECT_DIR/.git/trellis-verification-receipts" ]
  done
}

@test "U3 missing dependencies prevent TypeScript and ESLint version probes" {
  export PROCESS_GATE_NO_RECEIPTS=1
  printf '{}\n' > "$PROJECT_DIR/tsconfig.json"
  touch "$PROJECT_DIR/eslint.config.js"
  local candidate
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    run_hook
    assert_unavailable
    [ ! -s "$CALL_LOG" ]
  done
}

@test "U3 installed dependencies preserve command-not-found failures and counters" {
  export TOOL_STATUS=127 PROCESS_GATE_NO_RECEIPTS=1
  mkdir "$PROJECT_DIR/node_modules"
  local candidate
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    run_hook
    assert_block 'typecheck (tsc):'
    [[ "$output" == *'turbo: command not found'* ]] || false
    [[ "$output" != *'verification unavailable'* ]] || false
    [ -s "$CALL_LOG" ]
    if [ "$candidate" = "$HOOKS_DIR/stop-verify.sh" ]; then
      [ -s "$PROJECT_DIR/.claude/.fail-counter" ]
    else
      [ -s "$PROJECT_DIR/.codex/.fail-counter" ]
    fi
  done
}

@test "U3 installed TypeScript and ESLint failures remain real failures" {
  export PROCESS_GATE_NO_RECEIPTS=1 TOOL_STATUS=2
  mkdir "$PROJECT_DIR/node_modules"
  local candidate
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    printf '{}\n' > "$PROJECT_DIR/tsconfig.json"
    run_hook
    assert_block 'typecheck (tsc):'
    cut -d '|' -f2- "$CALL_LOG" | grep -qx 'npx|--no-install tsc --noEmit'
    (cd "$PROJECT_DIR" && rm tsconfig.json)
  done
  touch "$PROJECT_DIR/eslint.config.js"
  cat > "$BATS_TEST_TMPDIR/bin/npx" <<'EOF'
#!/bin/bash
printf '%s|%s|%s\n' "$PWD" npx "$*" >> "$CALL_LOG"
[ "$*" = '--no-install eslint --version' ] && exit 0
printf '%s\n' 'eslint: invalid configuration'
exit 2
EOF
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    run_hook
    assert_block 'lint (eslint):'
    [[ "$output" == *'eslint: invalid configuration'* ]] || false
    [[ "$output" != *'verification unavailable'* ]] || false
    [ "$(cut -d '|' -f2- "$CALL_LOG" | grep '^npx|')" = $'npx|--no-install eslint --version\nnpx|--no-install eslint . --quiet' ]
  done
}

@test "U3 installed dependencies execute normally and persist executed receipts" {
  export PROCESS_GATE_NO_RECEIPTS=1
  mkdir "$PROJECT_DIR/node_modules"
  local candidate
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    run_hook
    [ "$status" -eq 0 ]
    assert_tests_deferred 'package test script'
    [ "$(cut -d '|' -f2- "$CALL_LOG")" = 'npx|--no-install tsc --noEmit' ]
  done
  jq -se 'length == 2 and all(.[]; .executed == true and .exit_status == 0)' \
    "$PROJECT_DIR/.git/trellis-verification-receipts/"*.json >/dev/null
}

@test "U3 workspace uses hoisted ancestor directory without changing selected cwd" {
  export PROCESS_GATE_NO_RECEIPTS=1
  mkdir -p "$PROJECT_DIR/packages/app" "$PROJECT_DIR/node_modules"
  mv "$PROJECT_DIR/package.json" "$PROJECT_DIR/app.ts" "$PROJECT_DIR/tsconfig.json" "$PROJECT_DIR/packages/app/"
  git -C "$PROJECT_DIR" add pnpm-lock.yaml
  git -C "$PROJECT_DIR" commit -qm lock
  local candidate
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    run_hook
    [ "$status" -eq 0 ]
    assert_tests_deferred 'package test script'
    [ "$(cut -d '|' -f1 "$CALL_LOG")" = "$PROJECT_DIR/packages/app" ]
  done
}

@test "U3 Yarn PnP cjs and legacy js artifacts preserve execution" {
  export PROCESS_GATE_NO_RECEIPTS=1
  local candidate artifact
  for artifact in .pnp.cjs .pnp.js; do
    touch "$PROJECT_DIR/$artifact"
    for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
      run_hook
      [ "$status" -eq 0 ]
      assert_tests_deferred 'package test script'
      [ "$(cut -d '|' -f2- "$CALL_LOG")" = 'npx|--no-install tsc --noEmit' ]
    done
    # Relative removal only, within the sandbox.
    (cd "$PROJECT_DIR" && rm "$artifact")
  done
}

@test "U3 a dependency-free package script is deferred, never run" {
  export PROCESS_GATE_NO_RECEIPTS=1
  printf '%s\n' '{"scripts":{"test":"echo ok"}}' > "$PROJECT_DIR/package.json"
  (cd "$PROJECT_DIR" && rm tsconfig.json)
  local candidate
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    run_hook
    [ "$status" -eq 0 ]
    assert_tests_deferred 'package test script'
    [ ! -s "$CALL_LOG" ]
  done
}

@test "U3 unavailable blocks a code change as receipts" {
  local candidate msg input
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    for msg in "Done." ''; do
      input="$(jq -nc --arg msg "$msg" '{last_assistant_message:$msg}')"
      # Each run blocks afresh; a repeat on one file set would escape (B-ESC).
      rm -f "$PROJECT_DIR/.claude/.fail-counter" "$PROJECT_DIR/.codex/.fail-counter"
      run_hook "$input"
      assert_block 'receipts:'
      [[ "$output" == *'dependencies not installed'* ]] || false
      [[ "$output" != *'no typecheck/lint/test configured'* ]] || false
      [ ! -s "$CALL_LOG" ]
    done
  done
}

@test "U3 missing receipt and open Todos still block independently" {
  local candidate
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    run_hook '{"last_assistant_message":"done"}'
    assert_block 'receipts:'
    [ ! -s "$CALL_LOG" ]
    mkdir -p "$PROJECT_DIR/.claude"
    printf '%s\n' '[{"status":"pending","content":"work"}]' > "$PROJECT_DIR/.claude/todos.json"
    run_hook
    assert_block 'TodoWrite:'
    (cd "$PROJECT_DIR" && rm .claude/todos.json)
  done
}

@test "U3 malformed package stays a parse failure before probes despite absent dependencies" {
  export PROCESS_GATE_NO_RECEIPTS=1
  printf '%s\n' '{"devDependencies":' > "$PROJECT_DIR/package.json"
  printf '{}\n' > "$PROJECT_DIR/tsconfig.json"
  local candidate
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    run_hook
    assert_block 'package.json:'
    [ ! -s "$CALL_LOG" ]
  done
}

@test "U3 independent Python failure still blocks when JS dependencies are absent" {
  export PROCESS_GATE_NO_RECEIPTS=1 TOOL_STATUS=7
  printf '[mypy]\n' > "$PROJECT_DIR/mypy.ini"
  touch "$PROJECT_DIR/changed.py"
  cp "$BATS_TEST_TMPDIR/bin/pnpm" "$BATS_TEST_TMPDIR/bin/mypy"
  local candidate
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    run_hook
    assert_block 'typecheck (mypy):'
    [[ "$(cut -d '|' -f2 "$CALL_LOG")" == mypy ]] || false
  done
}

@test "U3 symlinked hoisted installation and hoisted Yarn PnP preserve scoped execution" {
  export PROCESS_GATE_NO_RECEIPTS=1
  mkdir -p "$PROJECT_DIR/packages/app" "$BATS_TEST_TMPDIR/installed"
  # Installed artifacts are not source edits; keep the existing subtree selector
  # scoped to the changed workspace, just as a real workspace's ignore rules do.
  printf 'node_modules\n.pnp.*\n' > "$PROJECT_DIR/.git/info/exclude"
  mv "$PROJECT_DIR/package.json" "$PROJECT_DIR/app.ts" "$PROJECT_DIR/tsconfig.json" "$PROJECT_DIR/packages/app/"
  git -C "$PROJECT_DIR" add pnpm-lock.yaml
  git -C "$PROJECT_DIR" commit -qm lock
  local candidate install
  for install in node_modules .pnp.cjs; do
    if [ "$install" = node_modules ]; then
      ln -s "$BATS_TEST_TMPDIR/installed" "$PROJECT_DIR/node_modules"
    else
      touch "$PROJECT_DIR/.pnp.cjs"
    fi
    for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
      run_hook
      [ "$status" -eq 0 ]
      assert_tests_deferred 'package test script'
      [ "$(cut -d '|' -f1 "$CALL_LOG")" = "$PROJECT_DIR/packages/app" ]
    done
    (cd "$PROJECT_DIR" && rm "$install")
  done
}

@test "U3 missing JS checks remain unavailable after independent Python checks pass" {
  export PROCESS_GATE_NO_RECEIPTS=1
  printf '[mypy]\n' > "$PROJECT_DIR/mypy.ini"
  touch "$PROJECT_DIR/changed.py"
  cp "$BATS_TEST_TMPDIR/bin/pnpm" "$BATS_TEST_TMPDIR/bin/mypy"
  local candidate
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    run_hook
    assert_unavailable
    [ "$(cut -d '|' -f2 "$CALL_LOG")" = mypy ]
  done
  jq -se 'length == 2 and all(.[]; .check_id == "typecheck.mypy" and .executed == true)' \
    "$PROJECT_DIR/.git/trellis-verification-receipts/"*.json >/dev/null
}

@test "U3 Go checks still execute without a vendor directory; Rust checks are deferred" {
  export PROCESS_GATE_NO_RECEIPTS=1
  (cd "$PROJECT_DIR" && rm package.json tsconfig.json)
  touch "$PROJECT_DIR/Cargo.toml"
  seed_go_package_change
  cp "$BATS_TEST_TMPDIR/bin/pnpm" "$BATS_TEST_TMPDIR/bin/cargo"
  cp "$BATS_TEST_TMPDIR/bin/pnpm" "$BATS_TEST_TMPDIR/bin/go"
  local candidate
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    run_hook
    [ "$status" -eq 0 ]
    assert_tests_deferred 'cargo test, go test'
    [[ "$output" == *'checks that run project build code deferred to the push gate, not run at Stop: cargo check, cargo clippy.'* ]] || { echo "$output"; false; }
    # The reuse key may probe `go version` for toolchain proxies.
    [ "$(cut -d '|' -f2- "$CALL_LOG" | grep -vx -e 'go|version')" = 'go|vet .' ] || { cat "$CALL_LOG"; false; }
  done
}

@test "U3 non-directory node_modules and installations above checkout do not count" {
  export PROCESS_GATE_NO_RECEIPTS=1
  mkdir "$BATS_TEST_TMPDIR/node_modules"
  touch "$PROJECT_DIR/node_modules"
  local candidate
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    run_hook
    assert_unavailable
    [ ! -s "$CALL_LOG" ]
  done
}

@test "1.11.3: local node_modules/.bin/eslint runs without npx on PATH, and falls back only when absent" {
  export PROCESS_GATE_NO_RECEIPTS=1
  (cd "$PROJECT_DIR" && rm tsconfig.json)
  printf '{}\n' > "$PROJECT_DIR/package.json"
  touch "$PROJECT_DIR/eslint.config.js"
  mkdir -p "$PROJECT_DIR/node_modules/.bin"
  cat > "$PROJECT_DIR/node_modules/.bin/eslint" <<'EOF'
#!/bin/bash
printf 'local-eslint|%s\n' "$*" >> "$CALL_LOG"
[ "$1" != --version ] || { echo v9.1.0; exit 0; }
[ "${LOCAL_ESLINT_RC:-0}" -eq 0 ] || { echo 'local eslint error'; exit "$LOCAL_ESLINT_RC"; }
exit 0
EOF
  chmod +x "$PROJECT_DIR/node_modules/.bin/eslint"

  # Build an isolated fixture PATH containing system tools from /bin and /usr/bin
  # plus jq, explicitly excluding any host-installed npx.
  local no_npx="$BATS_TEST_TMPDIR/no-npx-bin" d f name
  mkdir -p "$no_npx"
  ln -sf "$(command -v jq)" "$no_npx/jq"
  for d in /bin /usr/bin; do
    [ -d "$d" ] || continue
    for f in "$d"/*; do
      [ -x "$f" ] && [ ! -d "$f" ] || continue
      name="${f##*/}"
      [ "$name" != npx ] || continue
      [ -e "$no_npx/$name" ] || ln -s "$f" "$no_npx/$name"
    done
  done
  local orig_path="$PATH"
  export PATH="$no_npx"
  if command -v npx >/dev/null 2>&1; then
    echo "npx unexpectedly present on isolated PATH"
    return 1
  fi

  local candidate
  # 1. Local eslint passes with no npx on PATH.
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    LOCAL_ESLINT_RC=0 run_hook
    [ "$status" -eq 0 ] || { echo "$candidate: $output"; return 1; }
    [[ "$output" != *'"decision":"block"'* ]] || { echo "$candidate: $output"; return 1; }
    [[ "$output" != *'npx not found'* ]] || { echo "$candidate: $output"; return 1; }
    grep -qx 'local-eslint|. --quiet' "$CALL_LOG"
  done

  # 2. Local eslint failure blocks with lint (eslint) when npx is absent.
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    rm -f "$PROJECT_DIR/.claude/.fail-counter" "$PROJECT_DIR/.codex/.fail-counter"
    LOCAL_ESLINT_RC=1 run_hook
    assert_block 'lint (eslint):'
    [[ "$output" == *'local eslint error'* ]] || { echo "$candidate: $output"; return 1; }
  done

  # 3. Neither local eslint nor npx installed -> names missing npx.
  rm -f "$PROJECT_DIR/node_modules/.bin/eslint"
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    run_hook
    [ "$status" -eq 0 ]
    [[ "$output" == *'npx not found on PATH; lint (eslint) skipped.'* ]] || { echo "$candidate: $output"; return 1; }
  done

  # 4. Local eslint absent + npx present -> falls back to npx --no-install eslint.
  cat > "$no_npx/npx" <<'EOF'
#!/bin/bash
printf 'npx|%s\n' "$*" >> "$CALL_LOG"
[ "$2" = eslint ] && [ "$3" = --version ] && { echo v9.2.0; exit 0; }
exit 0
EOF
  chmod +x "$no_npx/npx"
  for candidate in "$HOOKS_DIR/stop-verify.sh" "$CODEX_HOOKS_DIR/stop-verify.sh"; do
    run_hook
    [ "$status" -eq 0 ]
    grep -qx 'npx|--no-install eslint . --quiet' "$CALL_LOG"
  done
  export PATH="$orig_path"
}
