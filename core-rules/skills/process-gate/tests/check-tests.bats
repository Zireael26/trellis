#!/usr/bin/env bats
# Tests for check-tests.sh — the tests/coverage gate.
#
# Invariant (specs/001): a check that is DECLARED/DETECTED and FAILS at runtime
# is a HARD fail (exit 1); a check that is ABSENT/UNDECLARED/COULDN'T-RUN is a
# WARN (exit 2), never a fail. A genuinely failing declared+runnable check must
# still BLOCK; the warn downgrade is only for absent/couldn't-run.
#
# Approach mirrors the sibling process-gate bats (check-secrets.bats /
# check-security-diff.bats): a throwaway fixture dir under
# mktemp -d, CLAUDE_PROJECT_DIR pointed at it, and the script invoked via
# `run bash -c "cd ... && SCRIPT --range=HEAD~1..HEAD"`. The range feeds the
# mutation spot-check and names the base gate config loads from, so the fixture
# is a repo with two empty commits; merge mode refuses without one (R1). It
# also reads PROJECT_DIR + PROCESS_GATE_*_CMD.
#
# Exit codes: 0=pass, 2=warn, 1=fail(BLOCK).

setup() {
  unset PG_PUSH_TEST_SCOPE
  # SCRIPT is overridable (PG_TEST_SCRIPT) so the red-green driver @test can
  # point the SAME fixtures at a reconstructed PRE-FIX copy of the scripts/
  # tree (see "RED-GREEN DRIVER" below, DL-P7-08 item 2). Default is the
  # on-disk script; normal runs are unaffected.
  SCRIPT="${PG_TEST_SCRIPT:-$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)/scripts/check-tests.sh}"
  COMMON="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)/scripts/lib/common.sh"
  PROJECT_DIR="$(mktemp -d)"
  # Spec 067: a run without --range resolves its diff base through the shared
  # resolver, which needs a checkout. Seed one (main, no remote: HEAD..HEAD).
  git init -q -b main "$PROJECT_DIR"
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit --allow-empty -qm base
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit --allow-empty -qm head
  export CLAUDE_PROJECT_DIR="$PROJECT_DIR"
  unset CODEX_PROJECT_DIR TRELLIS_ROOT
  unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE
  unset GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX
  # Don't let an operator's ambient PROCESS_GATE_* config leak into auto-detect.
  unset PROCESS_GATE_TYPECHECK_CMD PROCESS_GATE_LINT_CMD PROCESS_GATE_TEST_CMD
  unset PROCESS_GATE_COVERAGE_CMD PROCESS_GATE_COVERAGE_FLOOR
  unset PROCESS_GATE_MUTATION_SPOTCHECK PROCESS_GATE_MUTATION_TIMEOUT
  unset PROCESS_GATE_TEST_TIMEOUT PROCESS_GATE_CHECK_TIMEOUT PROCESS_GATE_SERIAL_CHECKS
  unset PROCESS_GATE_TEST_SELECTION
  unset MUTATION_BEHAVIOR MUTATION_LOG
  # Keep the heavy-slot preflight off the operator's real launcher and
  # ~/.trellis: use a genuinely unmanaged home unless a test sets up a gate.
  export HOME="$BATS_TEST_TMPDIR/home"
  mkdir -p "$HOME"
  unset TRELLIS_HOME
  export PROCESS_GATE_HEAVY_LAUNCHER="$BATS_TEST_TMPDIR/no-trellis-launcher"
  export TRELLIS_GATE_STATE_DIR="$BATS_TEST_TMPDIR/trellis-gate-state"
  unset TRELLIS_HEAVY_FD TRELLIS_HEAVY_SLOT TRELLIS_HEAVY_DIR_ID HEAVY_HOLDER_PID
}

teardown() {
  if [ -n "${HEAVY_HOLDER_PID:-}" ]; then
    kill -KILL "$HEAVY_HOLDER_PID" 2>/dev/null || true
  fi
  if [ -n "${PROJECT_DIR:-}" ] && [ -d "$PROJECT_DIR" ]; then
    rm -rf "$PROJECT_DIR"
  fi
  if [ -n "${MUTATION_LOG:-}" ] && [ -f "$MUTATION_LOG" ]; then
    rm -f "$MUTATION_LOG"
  fi
}

run_gate() {
  run bash -c 'cd "$1" && shift && bash "$@"' _ "$PROJECT_DIR" "$SCRIPT" "${1:---range=HEAD~1..HEAD}" "${@:2}"
}

@test "default test timeout allows a full suite plus database-lock wait" {
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  cat > "$BATS_TEST_TMPDIR/bin/timeout" <<'SH'
#!/bin/sh
# The bounded runner passes a kill-after grace (-k N) before the limit.
[ "$1" != -k ] || shift 2
printf '%s\n' "$1" >> "$PG_TIMEOUT_LOG"
shift
exec "$@"
SH
  chmod +x "$BATS_TEST_TMPDIR/bin/timeout"
  export PG_TIMEOUT_LOG="$BATS_TEST_TMPDIR/timeout-limits"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true \
    PROCESS_GATE_TEST_CMD=true run_gate
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx '5400' "$PG_TIMEOUT_LOG"
}

@test "test-database lock wait timeout is an infrastructure failure, not a failed test" {
  export PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true
  export PROCESS_GATE_TEST_CMD='printf "process-gate-infra: test-database lock wait timed out\\n"; exit 75'
  run_gate
  [ "$status" -eq 1 ] || { echo "$output"; return 1; }
  [[ "$output" == *"infrastructure failure: test-database lock wait timed out"* ]] || { echo "$output"; return 1; }
  [[ "$output" != *"exited 75"* ]] || { echo "$output"; return 1; }
  local failure_file
  failure_file="$(printf '%s\n' "$output" | awk '/full output saved at / { sub(/^.*full output saved at /, ""); print; exit }')"
  [[ "$failure_file" == "$TRELLIS_GATE_STATE_DIR/failed-shards/process-gate-failure."*/output.txt ]] ||
    { echo "test-database lock failure output path missing: $output"; return 1; }
  [ -f "$failure_file" ] || { echo "test-database lock failure output was not saved: $failure_file"; return 1; }
  [ "$(<"$failure_file")" = 'process-gate-infra: test-database lock wait timed out' ] ||
    { echo "unexpected saved test-database lock output: $failure_file"; return 1; }
  export PROCESS_GATE_TEST_CMD='printf "Error: timed out waiting for test-postgres lock after 900s\\n"; exit 75'
  run_gate
  [ "$status" -eq 1 ]
  [[ "$output" == *"infrastructure failure: test-database lock wait timed out"* ]] || { echo "$output"; return 1; }
  export PROCESS_GATE_TEST_CMD='printf "lock-related assertion failed\\n"; exit 1'
  run_gate
  [ "$status" -eq 1 ] || { echo "$output"; return 1; }
  [[ "$output" == *"exited 1"* ]] || { echo "$output"; return 1; }
}

# make_mutation_fixture <js|python|go>
#   Build a clean two-commit repo whose second commit changes supported tests.
# The committed runner passes the control, then either kills, survives, or hangs
# only after it observes the language-specific assertion flip in the clone.
make_mutation_fixture() {
  local kind="$1"
  command -v git >/dev/null 2>&1 || skip "git not installed"
  if ! command -v timeout >/dev/null 2>&1 \
    && ! command -v gtimeout >/dev/null 2>&1 \
    && ! command -v perl >/dev/null 2>&1; then
    skip "no bounded timeout runner"
  fi

  git init -q "$PROJECT_DIR"
  git -C "$PROJECT_DIR" config user.name "Process Gate Fixture"
  git -C "$PROJECT_DIR" config user.email "process-gate@example.invalid"
  git -C "$PROJECT_DIR" config commit.gpgsign false
  git -C "$PROJECT_DIR" config core.hooksPath /dev/null
  MUTATION_LOG="$(mktemp)"
  export MUTATION_LOG

  cat > "$PROJECT_DIR/mutation-runner.sh" <<'SH'
#!/usr/bin/env bash
# The baseline intentionally inherits its caller context. Disposable
# control/mutant runs must not: a leaked GIT_DIR could redirect their Git work
# back into the caller checkout.
if [ "$PWD" != "${CLAUDE_PROJECT_DIR:-}" ] && [ "${GIT_DIR+x}" = x ]; then
  exit 86
fi
js=0
python=0
go=0
[ ! -f tests/a.test.js ] || js="$(grep -cF '.not.toBe' tests/a.test.js)"
[ ! -f tests/test_example.py ] || python="$(grep -cF 'assert not True' tests/test_example.py)"
[ ! -f sample_test.go ] || go="$(grep -cF 'if got == want {' sample_test.go)"
printf '%s|%s|%s|%s\n' "$PWD" "$js" "$python" "$go" >> "$MUTATION_LOG"
[ "$((js + python + go))" -gt 0 ] || exit 0
case "${MUTATION_BEHAVIOR:-kill}" in
  survive) exit 0 ;;
  timeout) exec sleep 30 ;;
  *)       exit 1 ;;
esac
SH
  chmod +x "$PROJECT_DIR/mutation-runner.sh"

  case "$kind" in
    js)
      mkdir -p "$PROJECT_DIR/tests"
      printf '%s\n' 'test("a", () => expect(true).toBe(true))' > "$PROJECT_DIR/tests/a.test.js"
      printf '%s\n' 'test("z", () => expect(true).toBe(true))' > "$PROJECT_DIR/tests/z.test.js"
      ;;
    python)
      mkdir -p "$PROJECT_DIR/tests"
      printf '%s\n' 'def test_example():' '    assert True' > "$PROJECT_DIR/tests/test_example.py"
      ;;
    go)
      printf '%s\n' \
        'package sample' \
        'import "testing"' \
        'func TestExample(t *testing.T) {' \
        '    got, want := 1, 1' \
        '    if got != want {' \
        '        t.Fatalf("got %d want %d", got, want)' \
        '    }' \
        '}' > "$PROJECT_DIR/sample_test.go"
      ;;
  esac
  git -C "$PROJECT_DIR" add .
  git -C "$PROJECT_DIR" commit -qm "base fixture"

  case "$kind" in
    js)
      printf '%s\n' '// changed' >> "$PROJECT_DIR/tests/a.test.js"
      printf '%s\n' '// changed' >> "$PROJECT_DIR/tests/z.test.js"
      ;;
    python) printf '%s\n' '# changed' >> "$PROJECT_DIR/tests/test_example.py" ;;
    go)     printf '%s\n' '// changed' >> "$PROJECT_DIR/sample_test.go" ;;
  esac
  git -C "$PROJECT_DIR" add .
  git -C "$PROJECT_DIR" commit -qm "change test contract"
}

# The product default ceiling (30s) bounds each clone, checkout, control and
# mutant step. A 3s ceiling flaked under machine load (load average ~90): one
# slow `git clone` turned "killed" into "skipped". The timeout test sets 5s.
run_mutation_gate() {
  run env \
    "MUTATION_LOG=$MUTATION_LOG" \
    "MUTATION_BEHAVIOR=${MUTATION_BEHAVIOR:-kill}" \
    "PROCESS_GATE_TYPECHECK_CMD=true" \
    "PROCESS_GATE_LINT_CMD=true" \
    "PROCESS_GATE_TEST_CMD=./mutation-runner.sh" \
    "PROCESS_GATE_MUTATION_SPOTCHECK=${PROCESS_GATE_MUTATION_SPOTCHECK:-1}" \
    "PROCESS_GATE_MUTATION_TIMEOUT=${PROCESS_GATE_MUTATION_TIMEOUT:-30}" \
    bash -c 'cd "$1" && "$2" --range=HEAD~1..HEAD' _ "$PROJECT_DIR" "$SCRIPT"
}

# run_resolver [runtime_root]
run_resolver() {
  local runtime="${1:-}"
  run env "TRELLIS_ROOT=$runtime" bash -c 'source "$1"; pg_resolve_pm "$2"' \
    _ "$COMMON" "$PROJECT_DIR"
}

@test "pg_resolve_pm uses canonical, legacy, then immutable runtime policy" {
  command -v jq >/dev/null 2>&1 || skip "jq not installed"
  local runtime="$PROJECT_DIR/.trellis/runtime"
  mkdir -p "$runtime"
  printf '%s\n' '{"package_manager":"auto"}' > "$PROJECT_DIR/.trellis.json"
  printf '%s\n' '{"package_manager":"yarn"}' > "$PROJECT_DIR/.trellis.config.json"
  printf '%s\n' '{"package_manager":"npm"}' > "$runtime/trellis.config.json"
  : > "$PROJECT_DIR/bun.lock"

  run_resolver "$runtime"
  [ "$status" -eq 0 ]
  [ "$output" = "bun" ]

  printf '%s\n' '{"package_manager":"pnpm"}' > "$PROJECT_DIR/.trellis.json"
  run_resolver "$runtime"
  [ "$status" -eq 0 ]
  [ "$output" = "pnpm" ]

  rm "$PROJECT_DIR/.trellis.json"
  run_resolver "$runtime"
  [ "$status" -eq 0 ]
  [ "$output" = "yarn" ]

  rm "$PROJECT_DIR/.trellis.config.json"
  printf '%s\n' '{"package_manager":"yarn"}' > "$PROJECT_DIR/trellis.config.json"
  run_resolver "$runtime"
  [ "$status" -eq 0 ]
  [ "$output" = "npm" ]
}

@test "pg_resolve_pm preserves explicit PM" {
  command -v jq >/dev/null 2>&1 || skip "jq not installed"
  printf '%s\n' '{"name":"fixture"}' > "$PROJECT_DIR/package.json"
  printf '%s\n' '{"package_manager":"pnpm"}' > "$PROJECT_DIR/.trellis.json"

  run_resolver
  [ "$status" -eq 0 ]
  [ "$output" = "pnpm" ]
}

@test "pg_resolve_pm preserves empty no-lockfile result" {
  printf '%s\n' '{"name":"fixture"}' > "$PROJECT_DIR/package.json"

  run_resolver
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "pg_resolve_pm suppresses legacy/runtime PM after malformed or null canonical policy" {
  command -v jq >/dev/null 2>&1 || skip "jq not installed"
  local runtime="$PROJECT_DIR/.trellis/runtime"
  mkdir -p "$runtime"
  printf '%s\n' '{"package_manager":"yarn"}' > "$PROJECT_DIR/.trellis.config.json"
  printf '%s\n' '{"package_manager":"pnpm"}' > "$runtime/trellis.config.json"

  printf '%s\n' '{"package_manager":' > "$PROJECT_DIR/.trellis.json"
  run_resolver "$runtime"
  [ "$status" -eq 0 ]
  [ -z "$output" ]

  printf '%s\n' '{"package_manager":null}' > "$PROJECT_DIR/.trellis.json"
  : > "$PROJECT_DIR/bun.lock"
  run_resolver "$runtime"
  [ "$status" -eq 0 ]
  [ "$output" = "bun" ]

  rm "$PROJECT_DIR/bun.lock"
  run_resolver "$runtime"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "pg_resolve_pm rejects hostile canonical PM values over lower policy" {
  command -v jq >/dev/null 2>&1 || skip "jq not installed"
  local runtime="$PROJECT_DIR/.trellis/runtime"
  mkdir -p "$runtime"
  printf '%s\n' '{"package_manager":"yarn"}' > "$PROJECT_DIR/.trellis.config.json"
  printf '%s\n' '{"package_manager":"pnpm"}' > "$runtime/trellis.config.json"

  printf '%s\n' '{"package_manager":true}' > "$PROJECT_DIR/.trellis.json"
  run_resolver "$runtime"
  [ "$status" -eq 0 ]
  [ -z "$output" ]

  printf '%s\n' '{"package_manager":"/tmp/hostile-package-manager"}' > "$PROJECT_DIR/.trellis.json"
  run_resolver "$runtime"
  [ "$status" -eq 0 ]
  [ -z "$output" ]

  : > "$PROJECT_DIR/package-lock.json"
  run_resolver "$runtime"
  [ "$status" -eq 0 ]
  [ "$output" = "npm" ]
}

# make_toolbox <dir> [extra-tool ...]
#   Populate <dir> with symlinks to the ABSOLUTE paths of the externals the
#   gate + common.sh actually invoke (bash/sed/grep/git/dirname/head/tail/
#   mktemp/cat/rm/env), so a test can run the gate under a CONTROLLED PATH that
#   omits jq and node (to exercise the grep fallback) without losing the tools
#   the script needs. Each link target is resolved via `command -v` (absolute
#   under bash) — NO host paths are baked into the file. Refuses any tool that
#   does not resolve to an absolute path (keeps a dangling relative symlink,
#   which silently breaks the tool, out of the toolbox).
make_toolbox() {
  local dir="$1"; shift
  local b p
  for b in bash sh sed grep git dirname head tail mktemp cat rm env "$@"; do
    p="$(command -v "$b" 2>/dev/null || true)"
    case "$p" in
      /*) ln -sf "$p" "$dir/$b" ;;
    esac
  done
}

seed_autodetect_javascript() {
  mkdir -p "$BATS_TEST_TMPDIR/poly-bin"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "$POLY_TEST_LOG"\n' > "$BATS_TEST_TMPDIR/poly-bin/pnpm"
  chmod +x "$BATS_TEST_TMPDIR/poly-bin/pnpm"
  export POLY_TEST_LOG="$BATS_TEST_TMPDIR/poly-tests.log"
  printf '%s\n' '{"scripts":{"typecheck":"true","lint":"true","test":"true"}}' > "$PROJECT_DIR/package.json"
  printf 'lock\n' > "$PROJECT_DIR/pnpm-lock.yaml"
}

@test "mixed autodetection reports skipped Python and Go suites as partial" {
  seed_autodetect_javascript
  printf '[tool.pytest.ini_options]\n' > "$PROJECT_DIR/pyproject.toml"
  printf 'module example.invalid/fixture\n' > "$PROJECT_DIR/go.mod"
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate
  [ "$status" -eq 2 ] || { echo "$output"; false; }
  [[ "$output" == *'Python (pytest)'* && "$output" == *'Go (go test)'* && "$output" == *'PROCESS_GATE_TEST_CMD'* ]] || { echo "$output"; false; }
  [[ "$output" == *'Tests: partial'* && "$output" != *'Tests: full'* ]] || { echo "$output"; false; }
  grep -qx 'run test' "$POLY_TEST_LOG"
}

@test "mixed autodetection names JavaScript when Python is selected" {
  mkdir -p "$BATS_TEST_TMPDIR/poly-bin"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$BATS_TEST_TMPDIR/poly-bin/python"
  chmod +x "$BATS_TEST_TMPDIR/poly-bin/python"
  printf '%s\n' '{"scripts":{"test":"true"}}' > "$PROJECT_DIR/package.json"
  printf '[tool.pytest.ini_options]\n' > "$PROJECT_DIR/pyproject.toml"
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate
  [ "$status" -eq 2 ] || { echo "$output"; false; }
  [[ "$output" == *'JavaScript (package.json test)'* && "$output" == *'Tests: partial'* ]] || { echo "$output"; false; }
}

@test "single-language autodetection remains full" {
  seed_autodetect_javascript
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *'Tests: full'* && "$output" != *'Tests: partial'* ]] || { echo "$output"; false; }
}

@test "a declared project-wide test command remains authoritative for mixed projects" {
  seed_autodetect_javascript
  mkdir -p "$PROJECT_DIR/python" "$PROJECT_DIR/rust" "$PROJECT_DIR/go" "$PROJECT_DIR/web"
  printf '[tool.pytest.ini_options]\n' > "$PROJECT_DIR/python/pyproject.toml"
  printf '[package]\nname = "crate"\nversion = "0.1.0"\n' > "$PROJECT_DIR/rust/Cargo.toml"
  printf 'module example.invalid/fixture\n' > "$PROJECT_DIR/go/go.mod"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/web/package.json"
  mkdir -p "$PROJECT_DIR/.claude/skills/process-gate-local"
  printf 'PROCESS_GATE_TYPECHECK_CMD=true\nPROCESS_GATE_LINT_CMD=true\nPROCESS_GATE_TEST_CMD=true\n' > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh"
  git -C "$PROJECT_DIR" add .claude/skills/process-gate-local/local.config.sh python rust go web
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid commit -qm config
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid commit --allow-empty -qm head
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *'Tests: full'* && "$output" != *'Tests: partial'* ]] || { echo "$output"; false; }
}

# Stop defers every suite to this gate. Each handoff below runs with inert
# runners that only log their argv: a suite the gate runs is in the log, a
# suite it cannot run is named, and only a run of every detected suite is full.
# seed_handoff_runners <tool>... — logging stubs; `<tool>.fail` makes the
# version probe fail.
seed_handoff_runners() {
  local tool
  mkdir -p "$BATS_TEST_TMPDIR/handoff-bin"
  export HANDOFF_LOG="$BATS_TEST_TMPDIR/handoff.log"
  : > "$HANDOFF_LOG"
  # The verdict store creates the machine home on a cargo or pytest run; give
  # it the config an attached host has, so the heavy preflight reads cap 1.
  mkdir -p "$HOME/.trellis"
  chmod 700 "$HOME/.trellis"
  printf '{}\n' > "$HOME/.trellis/config.json"
  chmod 600 "$HOME/.trellis/config.json"
  for tool in "$@"; do
    printf '#!/usr/bin/env bash\ncase " $* " in *" --version "*) [ ! -e "%s.fail" ] || exit 1; exit 0 ;; esac\nprintf "%s %%s\\n" "$*" >> "$HANDOFF_LOG"\n' \
      "$BATS_TEST_TMPDIR/handoff-bin/$tool" "$tool" > "$BATS_TEST_TMPDIR/handoff-bin/$tool"
    chmod +x "$BATS_TEST_TMPDIR/handoff-bin/$tool"
  done
}

commit_fixture() {
  git -C "$PROJECT_DIR" add -A
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm fixture
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit --allow-empty -qm head
}

@test "handoff full: a tracked Cargo crate or workspace runs cargo test and clippy across the workspace" {
  local manifest
  seed_handoff_runners cargo
  for manifest in '[package]\nname = "crate"\nversion = "0.1.0"\n' '[workspace]\nmembers = ["member"]\n'; do
    : > "$HANDOFF_LOG"
    printf "$manifest" > "$PROJECT_DIR/Cargo.toml"
    printf '# lock\n' > "$PROJECT_DIR/Cargo.lock"
    commit_fixture
    PATH="$BATS_TEST_TMPDIR/handoff-bin:$PATH" run_gate
    # No typecheck is detected beside them: a warning, never a failure.
    [ "$status" -eq 2 ] || { echo "$output"; cat "$HANDOFF_LOG"; false; }
    [[ "$output" == *'Tests: full'* && "$output" != *'did not run'* ]] || { echo "$output"; false; }
    grep -qx 'cargo test --workspace --locked' "$HANDOFF_LOG" || { cat "$HANDOFF_LOG"; false; }
    grep -qx 'cargo clippy --workspace --locked -- -D warnings' "$HANDOFF_LOG" || { cat "$HANDOFF_LOG"; false; }
  done
}

@test "handoff full: pytest runs for the layouts Stop defers, a packaging-only pyproject does not" {
  local layout
  seed_handoff_runners python
  for layout in pytest.ini .pytest.ini tox.ini setup.cfg pyproject.toml tests/test_unit.py tests/unit_test.py conftest.py packaging; do
    rm -rf "$PROJECT_DIR/tests" "$PROJECT_DIR"/*.ini "$PROJECT_DIR"/*.cfg "$PROJECT_DIR"/*.py "$PROJECT_DIR/pyproject.toml"
    rm -f "$PROJECT_DIR/.pytest.ini"
    : > "$HANDOFF_LOG"
    case "$layout" in
      pytest.ini|.pytest.ini) printf '[pytest]\n' > "$PROJECT_DIR/$layout" ;;
      tox.ini) printf '[pytest]\n' > "$PROJECT_DIR/tox.ini" ;;
      setup.cfg) printf '[tool:pytest]\n' > "$PROJECT_DIR/setup.cfg" ;;
      pyproject.toml) printf '  [tool.pytest.ini_options]\npython_files = ["spec_*.py"]\n' > "$PROJECT_DIR/pyproject.toml" ;;
      tests/*) mkdir -p "$PROJECT_DIR/tests"; printf 'def test_x():\n    pass\n' > "$PROJECT_DIR/$layout" ;;
      conftest.py) : > "$PROJECT_DIR/conftest.py" ;;
      packaging) printf '[project]\nname = "fixture"\n' > "$PROJECT_DIR/pyproject.toml" ;;
    esac
    commit_fixture
    PATH="$BATS_TEST_TMPDIR/handoff-bin:$PATH" run_gate
    if [ "$layout" = packaging ]; then
      [[ "$output" == *'Tests: not run'* ]] || { echo "$layout: $output"; false; }
      ! grep -q 'pytest' "$HANDOFF_LOG" || { echo "$layout"; cat "$HANDOFF_LOG"; false; }
      [[ "$output" != *'Python (pytest)'* ]] || { echo "$layout: $output"; false; }
    else
      [ "$status" -eq 2 ] || { echo "$layout: $output"; false; }
      [[ "$output" == *'Tests: full'* && "$output" != *'did not run'* ]] || { echo "$layout: $output"; false; }
      grep -qx 'python -m pytest' "$HANDOFF_LOG" || { echo "$layout"; cat "$HANDOFF_LOG"; false; }
    fi
  done
}

@test "handoff partial: a JavaScript battery with a Cargo crate is partial and names the Rust suite" {
  seed_autodetect_javascript
  seed_handoff_runners cargo
  printf '[package]\nname = "crate"\nversion = "0.1.0"\n' > "$PROJECT_DIR/Cargo.toml"
  printf '# lock\n' > "$PROJECT_DIR/Cargo.lock"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/handoff-bin:$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate
  [ "$status" -eq 2 ] || { echo "$output"; false; }
  [[ "$output" == *'Tests: partial'* && "$output" != *'Tests: full'* ]] || { echo "$output"; false; }
  [[ "$output" == *'autodetection did not run Rust (cargo test --workspace --locked)'* ]] || { echo "$output"; false; }
  grep -qx 'run test' "$POLY_TEST_LOG"
  ! grep -q '^cargo test' "$HANDOFF_LOG" || { cat "$HANDOFF_LOG"; false; }
}

@test "handoff partial: a JavaScript battery cannot cover an independent nested Cargo crate" {
  seed_autodetect_javascript
  seed_handoff_runners cargo
  mkdir -p "$PROJECT_DIR/services/crate"
  printf '[package]\nname = "crate"\nversion = "0.1.0"\n' > "$PROJECT_DIR/services/crate/Cargo.toml"
  printf '# lock\n' > "$PROJECT_DIR/services/crate/Cargo.lock"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/handoff-bin:$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate
  [ "$status" -eq 2 ] || { echo "$output"; return 1; }
  [[ "$output" == *'Tests: partial'* && "$output" == *'Rust (cargo test --workspace --locked at services/crate)'* ]] || { echo "$output"; return 1; }
  grep -qx 'run test' "$POLY_TEST_LOG"
  [ ! -s "$HANDOFF_LOG" ]
}

@test "handoff partial: a JavaScript battery cannot cover a nested pytest suite with custom names" {
  seed_autodetect_javascript
  mkdir -p "$PROJECT_DIR/services/api"
  printf '  [tool.pytest.ini_options]\npython_files = ["spec_*.py"]\n' > "$PROJECT_DIR/services/api/pyproject.toml"
  printf 'def test_x():\n    pass\n' > "$PROJECT_DIR/services/api/spec_unit.py"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate
  [ "$status" -eq 2 ] || { echo "$output"; return 1; }
  [[ "$output" == *'Tests: partial'* && "$output" == *'Python (pytest at services/api)'* ]] || { echo "$output"; return 1; }
  grep -qx 'run test' "$POLY_TEST_LOG"
}

@test "handoff partial: JavaScript leaves nested Go modules and workspaces uncovered" {
  seed_autodetect_javascript
  mkdir -p "$PROJECT_DIR/tools/helper" "$PROJECT_DIR/tools/workspace"
  printf 'module example.invalid/helper\n' > "$PROJECT_DIR/tools/helper/go.mod"
  printf 'go 1.21\nuse ../helper\n' > "$PROJECT_DIR/tools/workspace/go.work"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=push
  [ "$status" -eq 2 ] || { echo "$output"; return 1; }
  [[ "$output" == *'Tests: partial'* && "$output" == *'Go (go test at tools/helper)'* &&
    "$output" == *'Go workspace (go test at tools/workspace)'* ]] || { echo "$output"; return 1; }
  grep -qx 'run test' "$POLY_TEST_LOG"
}

@test "handoff partial: a root Go run leaves a nested Go module uncovered" {
  seed_handoff_runners go golangci-lint
  printf 'module example.invalid/root\n' > "$PROJECT_DIR/go.mod"
  mkdir -p "$PROJECT_DIR/tools/helper"
  printf 'module example.invalid/helper\n' > "$PROJECT_DIR/tools/helper/go.mod"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/handoff-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=push
  [ "$status" -eq 2 ] || { echo "$output"; return 1; }
  [[ "$output" == *'Tests: partial'* && "$output" == *'Go (go test at tools/helper)'* ]] || { echo "$output"; return 1; }
  grep -qx 'go test ./...' "$HANDOFF_LOG"
}

@test "handoff partial: pytest leaves a nested JavaScript test suite uncovered" {
  seed_handoff_runners python
  printf '[pytest]\n' > "$PROJECT_DIR/pytest.ini"
  printf '[mypy]\n' > "$PROJECT_DIR/mypy.ini"
  : > "$PROJECT_DIR/ruff.toml"
  mkdir -p "$PROJECT_DIR/frontend"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/frontend/package.json"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/handoff-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=push
  [ "$status" -eq 2 ] || { echo "$output"; return 1; }
  [[ "$output" == *'Tests: partial'* && "$output" == *'JavaScript (package.json test at frontend)'* ]] || { echo "$output"; return 1; }
  grep -qx 'python -m pytest' "$HANDOFF_LOG"
}

@test "handoff full: tracked node_modules and packages without real tests do not count as suites" {
  seed_autodetect_javascript
  mkdir -p "$PROJECT_DIR/node_modules/dep" "$PROJECT_DIR/frontend/node_modules/dep" "$PROJECT_DIR/template"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/node_modules/dep/package.json"
  printf 'module example.invalid/vendored\n' > "$PROJECT_DIR/frontend/node_modules/dep/go.mod"
  printf 'go 1.21\nuse .\n' > "$PROJECT_DIR/frontend/node_modules/dep/go.work"
  printf '%s\n' '{"devDependencies":{"test":"^1.0.0"}}' > "$PROJECT_DIR/frontend/package.json"
  printf '%s\n' '{"scripts":{"test":"echo \"Error: no test specified\" && exit 1"}}' > "$PROJECT_DIR/template/package.json"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=push
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *'Tests: full'* ]] || { echo "$output"; return 1; }
}

@test "suite inventory: vendor, third_party and node_modules are excluded by default across languages" {
  seed_autodetect_javascript
  mkdir -p \
    "$PROJECT_DIR/vendor/three" \
    "$PROJECT_DIR/vendor/broken" \
    "$PROJECT_DIR/third_party/godep" \
    "$PROJECT_DIR/apps/web/third_party/crate" \
    "$PROJECT_DIR/third_party/pydep" \
    "$PROJECT_DIR/node_modules/pydep" \
    "$PROJECT_DIR/node_modules/rustdep"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/vendor/three/package.json"
  # Even malformed JSON under established top-level vendor/ must not mark suite inventory unavailable.
  printf '%s\n' '{"scripts":' > "$PROJECT_DIR/vendor/broken/package.json"
  printf 'module example.invalid/thirdparty\n' > "$PROJECT_DIR/third_party/godep/go.mod"
  printf '[package]\nname = "tp"\nversion = "0.1.0"\n' > "$PROJECT_DIR/apps/web/third_party/crate/Cargo.toml"
  printf '[tool.pytest.ini_options]\n' > "$PROJECT_DIR/third_party/pydep/pyproject.toml"
  printf 'def test_tp():\n    pass\n' > "$PROJECT_DIR/third_party/pydep/test_tp.py"
  printf 'def test_nm():\n    pass\n' > "$PROJECT_DIR/node_modules/pydep/test_nm.py"
  printf '[package]\nname = "nm"\nversion = "0.1.0"\n' > "$PROJECT_DIR/node_modules/rustdep/Cargo.toml"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=push
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *'Tests: full'* && "$output" != *'Tests: partial'* ]] || { echo "$output"; return 1; }
}

@test "suite inventory: base-only PROCESS_GATE_SUITE_EXCLUDE_PATHS excludes custom paths; candidate and env cannot" {
  seed_autodetect_javascript
  mkdir -p "$PROJECT_DIR/assets/three" "$PROJECT_DIR/external/helper" "$PROJECT_DIR/apps/studio"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/assets/three/package.json"
  printf 'module example.invalid/ext\n' > "$PROJECT_DIR/external/helper/go.mod"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/apps/studio/package.json"
  commit_fixture

  # 1. Caller env PROCESS_GATE_SUITE_EXCLUDE_PATHS must be ignored.
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" PROCESS_GATE_SUITE_EXCLUDE_PATHS='assets/three/**' \
    run_gate --range=HEAD~1..HEAD --mode=push
  [ "$status" -eq 2 ] || { echo "$output"; return 1; }
  [[ "$output" == *'Tests: partial'* && "$output" == *'assets/three'* && "$output" == *'external/helper'* && "$output" == *'apps/studio'* ]] || { echo "$output"; return 1; }

  # 2. Candidate-only local.config.sh (changed in HEAD, absent in BASE) must be ignored.
  mkdir -p "$PROJECT_DIR/.claude/skills/process-gate-local"
  cat > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" <<'EOF'
PROCESS_GATE_SUITE_EXCLUDE_PATHS=(
  "assets/three/**"
  "external/helper"
  "apps/studio/**"
)
EOF
  printf 'export const v = 1;\n' > "$PROJECT_DIR/index.js"
  git -C "$PROJECT_DIR" add -A
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "candidate config"
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=push
  [ "$status" -eq 2 ] || { echo "$output"; return 1; }
  [[ "$output" == *'Tests: partial'* && "$output" == *'assets/three'* && "$output" == *'apps/studio'* ]] || { echo "$output"; return 1; }

  # 3. Once in BASE (next commit), excluded paths are ignored while non-excluded first-party suites still warn at push and fail closed at merge.
  cat > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" <<'EOF'
PROCESS_GATE_SUITE_EXCLUDE_PATHS=(
  "assets/three/**"
  "external/helper"
)
EOF
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=push
  [ "$status" -eq 2 ] || { echo "$output"; return 1; }
  [[ "$output" == *'Tests: partial'* && "$output" == *'apps/studio'* && "$output" != *'assets/three'* && "$output" != *'external/helper'* ]] || { echo "$output"; return 1; }

  # Merge mode also refuses unrun first-party suite (non-zero, Tests: partial).
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -ne 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *'Tests: partial'* && "$output" == *'apps/studio'* ]] || { echo "$output"; return 1; }

  # 4. Excluding only vendored/custom suites with no unrun first-party suites left yields Tests: full.
  git -C "$PROJECT_DIR" rm -qr apps/studio
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=push
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *'Tests: full'* ]] || { echo "$output"; return 1; }
}

@test "F4: nested domain vendor dir, workspace member under vendor, and moved first-party suite cannot hide at merge" {
  mkdir -m 700 -p "$HOME/.trellis"
  (umask 077; printf '{"process_gate_slots":1}\n' > "$HOME/.trellis/config.json")
  seed_autodetect_javascript
  # 1. Actual vendored library at top-level vendor/three is excluded, while
  #    nested domain dir services/vendor/portal/package.json is NOT excluded.
  mkdir -p "$PROJECT_DIR/vendor/three" "$PROJECT_DIR/services/vendor/portal"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/vendor/three/package.json"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/services/vendor/portal/package.json"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -ne 0 ] || { echo "services/vendor/portal hid at merge! $output"; return 1; }
  [[ "$output" == *'Tests: partial'* && "$output" == *'services/vendor/portal'* && "$output" != *'vendor/three'* ]] || { echo "$output"; return 1; }

  # 2. Explicit workspace membership under top-level vendor/ is first-party (never excluded).
  git -C "$PROJECT_DIR" rm -qr services/vendor/portal
  printf '%s\n' '{"workspaces":["vendor/portal"],"scripts":{"typecheck":"tsc","lint":"eslint","test":"vitest run"}}' > "$PROJECT_DIR/package.json"
  mkdir -p "$PROJECT_DIR/vendor/portal"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/vendor/portal/package.json"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -ne 0 ] || { echo "workspace member vendor/portal hid at merge! $output"; return 1; }
  [[ "$output" == *'Tests: partial'* && "$output" == *'vendor/portal'* ]] || { echo "$output"; return 1; }

  # 3. Moving an existing first-party package under top-level vendor/ cannot hide it at merge.
  git -C "$PROJECT_DIR" rm -qr vendor/portal
  printf '%s\n' '{"scripts":{"typecheck":"tsc","lint":"eslint","test":"vitest run"}}' > "$PROJECT_DIR/package.json"
  mkdir -p "$PROJECT_DIR/packages/billing"
  printf '%s\n' '{"name":"billing","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/packages/billing/package.json"
  commit_fixture
  local base_before_move
  base_before_move="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  git -C "$PROJECT_DIR" mv packages/billing vendor/billing
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -qm "refactor: move billing under vendor"
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate "--range=$base_before_move..HEAD" --mode=merge
  [ "$status" -ne 0 ] || { echo "moved first-party suite hid under vendor/! $output"; return 1; }
  [[ "$output" == *'Tests: partial'* && "$output" == *'vendor/billing'* ]] || { echo "$output"; return 1; }
}

@test "R3 F4: moving unmarked nested vendor suite or base workspace member into top-level vendor preserves it across rename and delete/add" {
  mkdir -m 700 -p "$HOME/.trellis"
  (umask 077; printf '{"process_gate_slots":1}\n' > "$HOME/.trellis/config.json")
  seed_autodetect_javascript

  # 1. Unmarked nested services/vendor/portal moved via git mv (R100) into vendor/portal.
  mkdir -p "$PROJECT_DIR/services/vendor/portal"
  printf '%s\n' '{"name":"portal","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/services/vendor/portal/package.json"
  commit_fixture
  local base_mv
  base_mv="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  mkdir -p "$PROJECT_DIR/vendor"
  git -C "$PROJECT_DIR" mv services/vendor/portal vendor/portal
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -qm "move nested portal to top-level vendor"
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate "--range=$base_mv..HEAD" --mode=merge
  [ "$status" -ne 0 ] || { echo "git mv services/vendor/portal -> vendor/portal hid at merge! $output"; return 1; }
  [[ "$output" == *'Tests: partial'* && "$output" == *'vendor/portal'* ]] || { echo "$output"; return 1; }

  # 2. Unmarked nested services/vendor/billing moved via delete + rewritten add (D+A) into vendor/billing.
  git -C "$PROJECT_DIR" rm -qr vendor/portal
  mkdir -p "$PROJECT_DIR/services/vendor/billing"
  printf '%s\n' '{"name":"billing-old","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/services/vendor/billing/package.json"
  commit_fixture
  local base_da
  base_da="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  git -C "$PROJECT_DIR" rm -qr services/vendor/billing
  mkdir -p "$PROJECT_DIR/vendor/billing"
  printf '%s\n' '{"name":"completely-different-name","version":"9.9.9","private":true,"description":"rewritten so git emits D+A","scripts":{"test":"jest --ci"}}' \
    > "$PROJECT_DIR/vendor/billing/package.json"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate "--range=$base_da..HEAD" --mode=merge
  [ "$status" -ne 0 ] || { echo "D+A services/vendor/billing -> vendor/billing hid at merge! $output"; return 1; }
  [[ "$output" == *'Tests: partial'* && "$output" == *'vendor/billing'* ]] || { echo "$output"; return 1; }

  # 3. Explicit base workspace member under vendor/ moved into third_party/ cannot hide.
  git -C "$PROJECT_DIR" rm -qr vendor/billing
  mkdir -p "$PROJECT_DIR/vendor/ws-app"
  printf '%s\n' '{"workspaces":["vendor/ws-app"],"scripts":{"typecheck":"true","lint":"true","test":"true"}}' > "$PROJECT_DIR/package.json"
  printf '%s\n' '{"name":"ws-app","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/vendor/ws-app/package.json"
  commit_fixture
  local base_ws
  base_ws="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  mkdir -p "$PROJECT_DIR/third_party"
  git -C "$PROJECT_DIR" mv vendor/ws-app third_party/ws-app
  printf '%s\n' '{"scripts":{"typecheck":"true","lint":"true","test":"true"}}' > "$PROJECT_DIR/package.json"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate "--range=$base_ws..HEAD" --mode=merge
  [ "$status" -ne 0 ] || { echo "moved base workspace member hid under third_party/! $output"; return 1; }
  [[ "$output" == *'Tests: partial'* && "$output" == *'third_party/ws-app'* ]] || { echo "$output"; return 1; }

  # 4. Negative control: established nested vendor (Go go.mod + vendor/modules.txt) moved to vendor/ stays excluded.
  git -C "$PROJECT_DIR" rm -qr third_party/ws-app
  mkdir -p "$PROJECT_DIR/services/goapp/vendor/dep"
  printf 'module example.invalid/goapp\n' > "$PROJECT_DIR/services/goapp/go.mod"
  printf '# example.invalid/dep v1.0.0\n' > "$PROJECT_DIR/services/goapp/vendor/modules.txt"
  printf '%s\n' '{"name":"dep","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/services/goapp/vendor/dep/package.json"
  mkdir -p "$PROJECT_DIR/.claude/skills/process-gate-local"
  printf 'PROCESS_GATE_SUITE_EXCLUDE_PATHS=("services/goapp/go.mod")\n' > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh"
  commit_fixture
  local base_est
  base_est="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  mkdir -p "$PROJECT_DIR/vendor"
  git -C "$PROJECT_DIR" mv services/goapp/vendor/dep vendor/dep
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate "--range=$base_est..HEAD" --mode=merge
  [ "$status" -eq 0 ] || { echo "established nested vendor dep falsely flagged after move: $output"; return 1; }
  [[ "$output" == *'Tests: full'* ]] || { echo "$output"; return 1; }
}

@test "R3 F4: pnpm-workspace.yaml flow and block sequences retain workspace members and uncertain manifests while excluding unrelated vendor deps" {
  mkdir -m 700 -p "$HOME/.trellis"
  (umask 077; printf '{"process_gate_slots":1}\n' > "$HOME/.trellis/config.json")
  seed_autodetect_javascript
  mkdir -p "$PROJECT_DIR/vendor/portal" "$PROJECT_DIR/vendor/three"
  printf '%s\n' '{"name":"portal","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/vendor/portal/package.json"
  printf '%s\n' '{"name":"three","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/vendor/three/package.json"
  commit_fixture

  # 1. Inline YAML flow sequence: packages: ['vendor/portal'] retains portal, excludes unrelated vendor/three.
  printf "packages: ['vendor/portal']\n" > "$PROJECT_DIR/pnpm-workspace.yaml"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -ne 0 ] || { echo "inline flow pnpm-workspace.yaml hid vendor/portal! $output"; return 1; }
  [[ "$output" == *'Tests: partial'* && "$output" == *'vendor/portal'* && "$output" != *'vendor/three'* ]] || { echo "$output"; return 1; }

  # 2. Inline YAML flow sequence with glob + negation: packages: ['vendor/*', '!vendor/three'].
  printf "packages: ['vendor/*', '!vendor/three'] # inline comment\n" > "$PROJECT_DIR/pnpm-workspace.yaml"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -ne 0 ] || { echo "inline flow glob+negation hid vendor/portal! $output"; return 1; }
  [[ "$output" == *'Tests: partial'* && "$output" == *'vendor/portal'* && "$output" != *'vendor/three'* ]] || { echo "$output"; return 1; }

  # 3. Indented block sequence: excludes unrelated vendor/three, retains vendor/portal.
  printf "packages:\n  - 'vendor/portal'\n" > "$PROJECT_DIR/pnpm-workspace.yaml"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -ne 0 ] || { echo "block sequence hid vendor/portal! $output"; return 1; }
  [[ "$output" == *'Tests: partial'* && "$output" == *'vendor/portal'* && "$output" != *'vendor/three'* ]] || { echo "$output"; return 1; }

  # 4. Unparseable / uncertain pnpm-workspace.yaml retains ambiguous vendor suites instead of hiding them.
  printf "packages: ['vendor/*'\n" > "$PROJECT_DIR/pnpm-workspace.yaml"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -ne 0 ] || { echo "unparseable pnpm-workspace.yaml hid ambiguous vendor suites! $output"; return 1; }
  [[ "$output" == *'Tests: partial'* && "$output" == *'vendor/portal'* ]] || { echo "$output"; return 1; }
}

@test "R4 F4: indented pnpm YAML, doc-start flow, brace patterns, and Cargo comments preserve explicit and moved suites" {
  mkdir -m 700 -p "$HOME/.trellis"
  (umask 077; printf '{"process_gate_slots":1}\n' > "$HOME/.trellis/config.json")
  seed_autodetect_javascript
  mkdir -p "$PROJECT_DIR/vendor/portal" "$PROJECT_DIR/vendor/three"
  printf '%s\n' '{"name":"portal","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/vendor/portal/package.json"
  printf '%s\n' '{"name":"three","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/vendor/three/package.json"
  commit_fixture

  # 1. Uniformly indented inline YAML root mapping: retains vendor/portal.
  printf "  packages: ['vendor/*']\n" > "$PROJECT_DIR/pnpm-workspace.yaml"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] || { echo "indented inline pnpm-workspace.yaml hid vendor/portal: status=$status output=$output"; return 1; }
  [[ "$output" == *'Tests: partial'* && "$output" == *'vendor/portal'* ]] || { echo "$output"; return 1; }

  # 2. Uniformly indented block list: retains vendor/portal, excludes unrelated vendor/three.
  printf "  packages:\n    - 'vendor/portal'\n" > "$PROJECT_DIR/pnpm-workspace.yaml"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] || { echo "indented block pnpm-workspace.yaml hid vendor/portal: status=$status output=$output"; return 1; }
  [[ "$output" == *'Tests: partial'* && "$output" == *'vendor/portal'* && "$output" != *'vendor/three'* ]] || { echo "$output"; return 1; }

  # 3. Document-start flow mapping (--- {packages: ['vendor/*']}): treated as uncertain -> retains vendor/portal.
  printf -- "--- {packages: ['vendor/*']}\n" > "$PROJECT_DIR/pnpm-workspace.yaml"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] || { echo "doc-start flow pnpm-workspace.yaml hid vendor/portal: status=$status output=$output"; return 1; }
  [[ "$output" == *'Tests: partial'* && "$output" == *'vendor/portal'* ]] || { echo "$output"; return 1; }

  # 4. Brace alternatives in leaf position: retains vendor/portal, excludes unrelated vendor/three.
  printf "packages: ['vendor/{portal,billing}']\n" > "$PROJECT_DIR/pnpm-workspace.yaml"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] || { echo "leaf brace pattern hid vendor/portal: status=$status output=$output"; return 1; }
  [[ "$output" == *'Tests: partial'* && "$output" == *'vendor/portal'* && "$output" != *'vendor/three'* ]] || { echo "$output"; return 1; }

  # 5. Brace alternatives in leading position + negation control.
  printf "packages: ['{packages,vendor}/*', '!vendor/three']\n" > "$PROJECT_DIR/pnpm-workspace.yaml"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] || { echo "leading brace pattern hid vendor/portal: status=$status output=$output"; return 1; }
  [[ "$output" == *'Tests: partial'* && "$output" == *'vendor/portal'* && "$output" != *'vendor/three'* ]] || { echo "$output"; return 1; }

  # 6. Base-revision reader preserves a moved base workspace member declared with indented YAML / braces.
  local base_move1
  base_move1="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  rm -rf "$PROJECT_DIR/vendor/three"
  mkdir -p "$PROJECT_DIR/third_party"
  git -C "$PROJECT_DIR" rm -qf pnpm-workspace.yaml
  git -C "$PROJECT_DIR" mv vendor/portal third_party/portal
  git -C "$PROJECT_DIR" add -A
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "move workspace member"
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate "--range=$base_move1..HEAD" --mode=merge
  [ "$status" -eq 2 ] || { echo "moved brace workspace member lost across base revision: status=$status output=$output"; return 1; }
  [[ "$output" == *'Tests: partial'* && "$output" == *'third_party/portal'* ]] || { echo "$output"; return 1; }

  # 7. Cargo config comment '# no vendoring' must NOT classify services/vendor/portal as Cargo-vendored
  #    in either the working tree or when moved into top-level vendor/ while deleting Cargo files.
  rm -rf "$PROJECT_DIR/third_party"
  mkdir -p "$PROJECT_DIR/services/.cargo" "$PROJECT_DIR/services/vendor/portal"
  printf '[package]\nname = "svc"\nversion = "0.1.0"\n' > "$PROJECT_DIR/services/Cargo.toml"
  printf '# no vendoring\n' > "$PROJECT_DIR/services/.cargo/config.toml"
  printf '%s\n' '{"name":"portal","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/services/vendor/portal/package.json"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] || { echo "Cargo comment hid services/vendor/portal in working tree: status=$status output=$output"; return 1; }
  [[ "$output" == *'Tests: partial'* && "$output" == *'services/vendor/portal'* ]] || { echo "$output"; return 1; }

  local base_move2
  base_move2="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  mkdir -p "$PROJECT_DIR/vendor"
  git -C "$PROJECT_DIR" rm -qf services/Cargo.toml services/.cargo/config.toml
  git -C "$PROJECT_DIR" mv services/vendor/portal vendor/portal
  git -C "$PROJECT_DIR" add -A
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "move portal from cargo-comment tree"
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate "--range=$base_move2..HEAD" --mode=merge
  [ "$status" -eq 2 ] || { echo "Cargo comment hid moved vendor/portal: status=$status output=$output"; return 1; }
  [[ "$output" == *'Tests: partial'* && "$output" == *'vendor/portal'* ]] || { echo "$output"; return 1; }

  # 8. Real Cargo vendored source directory excludes services/vendor/dep when stdlib tomllib is available (Python 3.11+);
  #    Python < 3.11 conservatively retains on doubt.
  if python3 -c 'import tomllib' 2>/dev/null; then
    rm -rf "$PROJECT_DIR/vendor"
    mkdir -p "$PROJECT_DIR/services/.cargo" "$PROJECT_DIR/services/vendor/dep"
    printf '[package]\nname = "svc"\nversion = "0.1.0"\n' > "$PROJECT_DIR/services/Cargo.toml"
    printf '[source.crates-io]\nreplace-with = "vendored-sources"\n[source.vendored-sources]\ndirectory = "vendor"\n' \
      > "$PROJECT_DIR/services/.cargo/config.toml"
    printf '%s\n' '{"name":"dep","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/services/vendor/dep/package.json"
    commit_fixture
    PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
    [ "$status" -eq 2 ] || { echo "expected partial only for services Cargo crate: status=$status output=$output"; return 1; }
    [[ "$output" == *'Rust (cargo test --workspace --locked at services)'* && "$output" != *'services/vendor/dep'* ]] || { echo "$output"; return 1; }

    local base_move3
    base_move3="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
    mkdir -p "$PROJECT_DIR/vendor"
    git -C "$PROJECT_DIR" rm -qf services/Cargo.toml services/.cargo/config.toml
    git -C "$PROJECT_DIR" mv services/vendor/dep vendor/dep
    git -C "$PROJECT_DIR" add -A
    git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "move real cargo vendor dep"
    PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate "--range=$base_move3..HEAD" --mode=merge
    [ "$status" -eq 0 ] || { echo "moved real Cargo vendor dep should stay excluded: status=$status output=$output"; return 1; }
    [[ "$output" == *'Tests: full'* && "$output" != *'vendor/dep'* ]] || { echo "$output"; return 1; }
  fi
}

@test "R4 F10: missing pnpm with Cargo autodetection reports partial coverage and blocks deferred package test" {
  mkdir -m 700 -p "$HOME/.trellis"
  (umask 077; printf '{"process_gate_slots":1}\n' > "$HOME/.trellis/config.json")
  local no_pm_bin="$BATS_TEST_TMPDIR/r4-f10-nopm"
  mkdir -p "$no_pm_bin" "$PROJECT_DIR/node_modules/.bin"
  local cmd src
  for cmd in bash sh env python3 git jq perl awk sed tr grep sort uniq cut head tail cat rm mv cp mkdir mktemp chmod cksum date uname shasum sha256sum wc od id stat realpath dirname basename find xargs true false printf echo getconf; do
    src="$(command -v "$cmd" 2>/dev/null || true)"
    [ -n "$src" ] && ln -sf "$src" "$no_pm_bin/$cmd"
  done
  [ ! -e "$no_pm_bin/pnpm" ]
  cat > "$no_pm_bin/cargo" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$no_pm_bin/cargo"
  cat > "$PROJECT_DIR/node_modules/.bin/tsc" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$PROJECT_DIR/node_modules/.bin/tsc"

  : > "$PROJECT_DIR/pnpm-lock.yaml"
  printf '%s\n' '{}' > "$PROJECT_DIR/tsconfig.json"
  printf '%s\n' '{"scripts":{"typecheck":"tsc","lint":"eslint","test":"vitest run"}}' > "$PROJECT_DIR/package.json"
  printf '[package]\nname = "app"\nversion = "0.1.0"\n' > "$PROJECT_DIR/Cargo.toml"
  printf 'version = 3\n' > "$PROJECT_DIR/Cargo.lock"
  printf 'export const a = 1;\n' > "$PROJECT_DIR/index.ts"
  commit_fixture
  local b1
  b1="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  printf 'export const a = 2;\n' > "$PROJECT_DIR/index.ts"
  commit_fixture

  # 1. Without deferral: Cargo runs and passes, but missing pnpm + unexecuted JS test -> rc 2, Tests: partial.
  PATH="$no_pm_bin" run_gate --mode=merge "--range=$b1..HEAD"
  [ "$status" -eq 2 ] || { echo "expected rc 2 (partial) with missing pnpm and Cargo runner, got $status: $output"; return 1; }
  [[ "$output" == *'Tests: partial'* ]] || { echo "$output"; return 1; }
  [[ "$output" == *'JavaScript (package.json test)'* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"package manager 'pnpm' not on PATH"* ]] || { echo "$output"; return 1; }

  # 2. With Stop deferring both 'package test script' and 'cargo test': must block (rc 1, unmet tests).
  local head_sha dir="$PROJECT_DIR/.git/trellis-local"
  head_sha="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  mkdir -p "$dir" && chmod 700 "$dir"
  jq -nc --arg h "$head_sha" '
    {schema_version:1,head:$h,tree_fingerprint:($h + " " + ("0" * 64)),stop_key:"",checks_run:0,
     commands:[],harness:"claude",verified_at:"2026-12-16T00:00:00Z",
     unverified:"deferred to the push gate",deferred:["package test script","cargo test"],tree_clean:true}' \
    > "$dir/last-verified.json"
  chmod 600 "$dir/last-verified.json"

  PATH="$no_pm_bin" run_gate --mode=push "--range=$b1..HEAD"
  [ "$status" -eq 1 ] || { echo "expected rc 1 (blocked deferral) when pnpm missing and Cargo ran, got $status: $output"; return 1; }
  [[ "$output" == *'tests: stop deferral:'* && "$output" == *'Tests: partial'* ]] || { echo "$output"; return 1; }
}

@test "R5 F10: Clippy does not discharge deferred ESLint while Clippy-only and explicit lint overrides pass" {
  mkdir -m 700 -p "$HOME/.trellis"
  (umask 077; printf '{"process_gate_slots":1}\n' > "$HOME/.trellis/config.json")
  local no_pm_bin="$BATS_TEST_TMPDIR/r5-f10-nopm"
  mkdir -p "$no_pm_bin" "$PROJECT_DIR/node_modules/.bin"
  local cmd src
  for cmd in bash sh env python3 git jq perl awk sed tr grep sort uniq cut head tail cat rm mv cp mkdir mktemp chmod cksum date uname shasum sha256sum wc od id stat realpath dirname basename find xargs true false printf echo getconf; do
    src="$(command -v "$cmd" 2>/dev/null || true)"
    [ -n "$src" ] && ln -sf "$src" "$no_pm_bin/$cmd"
  done
  [ ! -e "$no_pm_bin/pnpm" ]
  printf '#!/usr/bin/env bash\nexit 0\n' > "$no_pm_bin/cargo"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$PROJECT_DIR/node_modules/.bin/tsc"
  chmod +x "$no_pm_bin/cargo" "$PROJECT_DIR/node_modules/.bin/tsc"

  : > "$PROJECT_DIR/pnpm-lock.yaml"
  printf "packages: ['packages/*']\n" > "$PROJECT_DIR/pnpm-workspace.yaml"
  printf 'export default [];\n' > "$PROJECT_DIR/eslint.config.js"
  printf '%s\n' '{}' > "$PROJECT_DIR/tsconfig.json"
  printf '%s\n' '{"scripts":{"typecheck":"tsc","lint":"eslint ."}}' > "$PROJECT_DIR/package.json"
  printf '[package]\nname = "app"\nversion = "0.1.0"\n' > "$PROJECT_DIR/Cargo.toml"
  printf 'version = 3\n' > "$PROJECT_DIR/Cargo.lock"
  printf 'export const a = 1;\n' > "$PROJECT_DIR/index.ts"
  commit_fixture
  local b1 head_sha dir="$PROJECT_DIR/.git/trellis-local"
  b1="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  printf 'export const a = 2;\n' > "$PROJECT_DIR/index.ts"
  commit_fixture
  head_sha="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  mkdir -p "$dir" && chmod 700 "$dir"

  # 1. With scripts.lint and deferred lint (eslint) + cargo clippy: Clippy passes, but ESLint did NOT run -> rc 1.
  jq -nc --arg h "$head_sha" '
    {schema_version:1,head:$h,tree_fingerprint:($h + " " + ("0" * 64)),stop_key:"",checks_run:0,
     commands:[],harness:"claude",verified_at:"2026-12-16T00:00:00Z",
     unverified:"deferred to the push gate",
     deferred:["typecheck (tsc)","lint (eslint)","cargo check","cargo clippy","cargo test"],tree_clean:true}' \
    > "$dir/last-verified.json"
  chmod 600 "$dir/last-verified.json"
  PATH="$no_pm_bin" run_gate --mode=push "--range=$b1..HEAD"
  [ "$status" -eq 1 ] || { echo "Clippy discharged deferred ESLint (with scripts.lint): status=$status output=$output"; return 1; }
  [[ "$output" == *'tests: stop deferral:'*'lint'* ]] || { echo "$output"; return 1; }

  # 2. Remove scripts.lint while keeping eslint.config.js: still blocks (rc 1) on unmet deferred lint (eslint).
  printf '%s\n' '{"scripts":{"typecheck":"tsc"}}' > "$PROJECT_DIR/package.json"
  commit_fixture
  head_sha="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  jq -nc --arg h "$head_sha" '
    {schema_version:1,head:$h,tree_fingerprint:($h + " " + ("0" * 64)),stop_key:"",checks_run:0,
     commands:[],harness:"claude",verified_at:"2026-12-16T00:00:00Z",
     unverified:"deferred to the push gate",
     deferred:["typecheck (tsc)","lint (eslint)","cargo check","cargo clippy","cargo test"],tree_clean:true}' \
    > "$dir/last-verified.json"
  chmod 600 "$dir/last-verified.json"
  PATH="$no_pm_bin" run_gate --mode=push "--range=$b1..HEAD"
  [ "$status" -eq 1 ] || { echo "Clippy discharged deferred ESLint (without scripts.lint): status=$status output=$output"; return 1; }
  [[ "$output" == *'tests: stop deferral:'*'lint'* ]] || { echo "$output"; return 1; }

  # 3. Control: Clippy-only deferral (no ESLint deferred) passes cleanly (rc 0).
  jq -nc --arg h "$head_sha" '
    {schema_version:1,head:$h,tree_fingerprint:($h + " " + ("0" * 64)),stop_key:"",checks_run:0,
     commands:[],harness:"claude",verified_at:"2026-12-16T00:00:00Z",
     unverified:"deferred to the push gate",
     deferred:["typecheck (tsc)","cargo check","cargo clippy","cargo test"],tree_clean:true}' \
    > "$dir/last-verified.json"
  chmod 600 "$dir/last-verified.json"
  PATH="$no_pm_bin" run_gate --mode=push "--range=$b1..HEAD"
  [ "$status" -eq 0 ] || { echo "Clippy-only deferral control failed: status=$status output=$output"; return 1; }

  # 4. Control: authoritative configured PROCESS_GATE_LINT_CMD satisfies deferred ESLint.
  jq -nc --arg h "$head_sha" '
    {schema_version:1,head:$h,tree_fingerprint:($h + " " + ("0" * 64)),stop_key:"",checks_run:0,
     commands:[],harness:"claude",verified_at:"2026-12-16T00:00:00Z",
     unverified:"deferred to the push gate",
     deferred:["typecheck (tsc)","lint (eslint)","cargo check","cargo clippy","cargo test"],tree_clean:true}' \
    > "$dir/last-verified.json"
  chmod 600 "$dir/last-verified.json"
  PATH="$no_pm_bin" PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true \
    run_gate --mode=push "--range=$b1..HEAD"
  [ "$status" -eq 0 ] || { echo "configured lint override control failed: status=$status output=$output"; return 1; }
}

@test "R5 F4: trailing globstar, escaped YAML key, char-class braces, jq backslash, and Cargo config precedence/TOML" {
  mkdir -m 700 -p "$HOME/.trellis"
  (umask 077; printf '{"process_gate_slots":1}\n' > "$HOME/.trellis/config.json")
  seed_autodetect_javascript
  mkdir -p "$PROJECT_DIR/vendor/portal" "$PROJECT_DIR/vendor/portal/sub" "$PROJECT_DIR/vendor/three"
  printf '%s\n' '{"name":"portal","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/vendor/portal/package.json"
  printf '%s\n' '{"name":"sub","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/vendor/portal/sub/package.json"
  printf '%s\n' '{"name":"three","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/vendor/three/package.json"
  commit_fixture

  # 1. Trailing /** matches both direct (vendor/portal) and deeper (vendor/portal/sub), excludes vendor/three.
  printf "packages: ['vendor/{portal,billing}/**']\n" > "$PROJECT_DIR/pnpm-workspace.yaml"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] || { echo "trailing globstar hid vendor/portal: status=$status output=$output"; return 1; }
  [[ "$output" == *'vendor/portal'* && "$output" == *'vendor/portal/sub'* && "$output" != *'vendor/three'* ]] || { echo "$output"; return 1; }

  # 2. Dot and duplicate separators (vendor/./portal, vendor//portal/sub).
  printf "packages: ['vendor/./portal', 'vendor//portal/sub']\n" > "$PROJECT_DIR/pnpm-workspace.yaml"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] || { echo "dot/double-slash pattern hid portal: status=$status output=$output"; return 1; }
  [[ "$output" == *'vendor/portal'* && "$output" == *'vendor/portal/sub'* && "$output" != *'vendor/three'* ]] || { echo "$output"; return 1; }

  # 3. Escaped double-quoted YAML key "pack\u0061ges".
  printf '"pack\\u0061ges": ["vendor/portal"]\n' > "$PROJECT_DIR/pnpm-workspace.yaml"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] || { echo "escaped YAML key hid vendor/portal: status=$status output=$output"; return 1; }
  [[ "$output" == *'vendor/portal'* && "$output" != *'vendor/three'* ]] || { echo "$output"; return 1; }

  # 4. Character class combined with braces: reader must fail closed (rc 2, no broken split patterns) and retain portal.
  local ws_helper="$BATS_TEST_DIRNAME/../../../../scripts/lib/suite_workspace.py"
  printf "packages: ['vendor/{[p,t]ortal,billing}']\n" > "$PROJECT_DIR/pnpm-workspace.yaml"
  commit_fixture
  local helper_rc=0 helper_out=""
  helper_out="$(python3 -I -B "$ws_helper" --root "$PROJECT_DIR" 2>/dev/null)" || helper_rc=$?
  [ "$helper_rc" -eq 2 ] && [ -z "$helper_out" ] || { echo "expected rc 2 and empty output for char-class+brace, got rc=$helper_rc out=$helper_out"; return 1; }
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal'* ]] || { echo "$output"; return 1; }

  # 5. jq fallback with single backslash in package.json workspaces ("vendor\\portal") when python3 is absent.
  rm -rf "$PROJECT_DIR/pnpm-workspace.yaml" "$PROJECT_DIR/pnpm-lock.yaml" "$PROJECT_DIR/vendor/portal/sub"
  : > "$PROJECT_DIR/package-lock.json"
  printf '%s\n' '{"name":"root","workspaces":["vendor\\portal"],"scripts":{"typecheck":"tsc","lint":"eslint","test":"vitest run"}}' > "$PROJECT_DIR/package.json"
  commit_fixture
  local no_py="$BATS_TEST_TMPDIR/r5-f4-nopy"
  mkdir -p "$no_py"
  local cmd src
  for cmd in bash sh env git jq perl awk sed tr grep sort uniq cut head tail cat rm mv cp mkdir mktemp chmod cksum date uname shasum sha256sum wc od id stat realpath dirname basename find xargs true false printf echo getconf; do
    src="$(command -v "$cmd" 2>/dev/null || true)"
    [ -n "$src" ] && ln -sf "$src" "$no_py/$cmd"
  done
  printf '#!/usr/bin/env bash\nexit 0\n' > "$no_py/npm"
  chmod +x "$no_py/npm"
  [ ! -e "$no_py/python3" ]
  PATH="$no_py" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal'* ]] || { echo "jq fallback missed single backslash: status=$status output=$output"; return 1; }

  # 6. Cargo config precedence (.cargo/config beats .cargo/config.toml), trailing-space directory,
  #    duplicate directory key, and U+2028 in comment on BOTH Python 3.12 and Python 3.9 fallback.
  rm -rf "$PROJECT_DIR/vendor" "$PROJECT_DIR/package-lock.json"
  seed_autodetect_javascript
  mkdir -p "$PROJECT_DIR/services/.cargo" "$PROJECT_DIR/services/vendor/portal"
  printf '[package]\nname = "svc"\nversion = "0.1.0"\n' > "$PROJECT_DIR/services/Cargo.toml"
  printf '%s\n' '{"name":"portal","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/services/vendor/portal/package.json"
  printf '# no vendoring\n' > "$PROJECT_DIR/services/.cargo/config"
  printf '[source.crates-io]\nreplace-with = "vendored-sources"\n[source.vendored-sources]\ndirectory = "vendor"\n' \
    > "$PROJECT_DIR/services/.cargo/config.toml"
  commit_fixture
  local base_cargo
  base_cargo="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  mkdir -p "$PROJECT_DIR/vendor"
  git -C "$PROJECT_DIR" rm -qf services/Cargo.toml services/.cargo/config services/.cargo/config.toml
  git -C "$PROJECT_DIR" mv services/vendor/portal vendor/portal
  git -C "$PROJECT_DIR" add -A
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "move portal with extensionless cargo config"
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate "--range=$base_cargo..HEAD" --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal'* ]] || { echo "inactive config.toml overrode .cargo/config: status=$status output=$output"; return 1; }

  # Trailing space in directory = "vendor ", duplicate directory key, and U+2028 comment: all must return 1 (not vendored).
  rm -rf "$PROJECT_DIR/vendor"
  mkdir -p "$PROJECT_DIR/services/.cargo" "$PROJECT_DIR/services/vendor/portal"
  printf '[package]\nname = "svc"\nversion = "0.1.0"\n' > "$PROJECT_DIR/services/Cargo.toml"
  printf '%s\n' '{"name":"portal","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/services/vendor/portal/package.json"
  local pybin
  for pybin in python3 /usr/bin/python3; do
    command -v "$pybin" >/dev/null 2>&1 || continue
    printf '[source.vendored-sources]\ndirectory = "vendor "\n' > "$PROJECT_DIR/services/.cargo/config.toml"
    ! "$pybin" -I -B "$ws_helper" --root "$PROJECT_DIR" --cargo-vendor-path "services/vendor/portal/package.json"
    printf '[source.vendored-sources]\ndirectory = "vendor"\ndirectory = "vendor/rust"\n' > "$PROJECT_DIR/services/.cargo/config.toml"
    ! "$pybin" -I -B "$ws_helper" --root "$PROJECT_DIR" --cargo-vendor-path "services/vendor/portal/package.json"
    "$pybin" -c 'open("'"$PROJECT_DIR"'/services/.cargo/config.toml","w",encoding="utf-8").write("# example only\u2028[source.demo]\u2028directory = \"vendor\"\n")'
    ! "$pybin" -I -B "$ws_helper" --root "$PROJECT_DIR" --cargo-vendor-path "services/vendor/portal/package.json"
    # Real-source control succeeds when stdlib tomllib is present, fails closed (rc 1) on Python < 3.11.
    printf '[source.crates-io]\nreplace-with = "vendored-sources"\n[source.vendored-sources]\ndirectory = "vendor"\n' > "$PROJECT_DIR/services/.cargo/config.toml"
    if "$pybin" -c 'import tomllib' 2>/dev/null; then
      "$pybin" -I -B "$ws_helper" --root "$PROJECT_DIR" --cargo-vendor-path "services/vendor/portal/package.json"
    else
      ! "$pybin" -I -B "$ws_helper" --root "$PROJECT_DIR" --cargo-vendor-path "services/vendor/portal/package.json"
    fi
  done
}

@test "R6 F4: jq trailing/leading/dot globs, npm negation, literal brackets, go.work quotes, bare CR, and TOML fail-closed" {
  mkdir -m 700 -p "$HOME/.trellis"
  (umask 077; printf '{"process_gate_slots":1}\n' > "$HOME/.trellis/config.json")
  local ws_helper="$BATS_TEST_DIRNAME/../../../../scripts/lib/suite_workspace.py"
  local no_py="$BATS_TEST_TMPDIR/r6-f4-nopy"
  mkdir -p "$no_py"
  local cmd src
  for cmd in bash sh env git jq perl awk sed tr grep sort uniq cut head tail cat rm mv cp mkdir mktemp chmod cksum date uname shasum sha256sum wc od id stat realpath dirname basename find xargs true false printf echo getconf; do
    src="$(command -v "$cmd" 2>/dev/null || true)"
    [ -n "$src" ] && ln -sf "$src" "$no_py/$cmd"
  done
  printf '#!/usr/bin/env bash\nexit 0\n' > "$no_py/npm"
  chmod +x "$no_py/npm"
  [ ! -e "$no_py/python3" ]

  # 1. jq fallback with trailing slash after globstar, terminal dot, and leading slash (direct package only).
  mkdir -p "$PROJECT_DIR/vendor/portal"
  printf '%s\n' '{"name":"portal","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/vendor/portal/package.json"
  : > "$PROJECT_DIR/package-lock.json"
  local ws_pat
  for ws_pat in 'vendor/portal/**/' 'vendor/portal/.' '/vendor/portal'; do
    printf '{"name":"root","workspaces":["%s"],"scripts":{"typecheck":"tsc","lint":"eslint","test":"vitest run"}}\n' "$ws_pat" > "$PROJECT_DIR/package.json"
    commit_fixture
    PATH="$no_py" run_gate --range=HEAD~1..HEAD --mode=merge
    [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal'* ]] || { echo "jq fallback missed $ws_pat: status=$status output=$output"; return 1; }
  done

  # 2. npm negation: positive after negative and repeated bangs fail closed in BOTH Python and jq; trailing negative stays certain.
  mkdir -p "$PROJECT_DIR/vendor/billing" "$PROJECT_DIR/vendor/three"
  printf '%s\n' '{"name":"billing","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/vendor/billing/package.json"
  printf '%s\n' '{"name":"three","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/vendor/three/package.json"
  for ws_json in '["vendor/*","!vendor/*","vendor/billing"]' '["!!vendor/portal"]'; do
    printf '{"name":"root","workspaces":%s,"scripts":{"typecheck":"tsc","lint":"eslint","test":"vitest run"}}\n' "$ws_json" > "$PROJECT_DIR/package.json"
    commit_fixture
    local hrc=0
    python3 -I -B "$ws_helper" --root "$PROJECT_DIR" >/dev/null 2>&1 || hrc=$?
    [ "$hrc" -eq 2 ] || { echo "expected rc 2 from suite_workspace.py for $ws_json, got $hrc"; return 1; }
    PATH="$no_py" run_gate --range=HEAD~1..HEAD --mode=merge
    [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal'* ]] || { echo "jq missed negation $ws_json: status=$status output=$output"; return 1; }
    PATH="$BATS_TEST_TMPDIR/poly-bin:$no_py:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
    [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal'* ]] || { echo "python path missed negation $ws_json: status=$status output=$output"; return 1; }
  done
  # Ordinary trailing negative control stays certain and excludes vendor/three.
  printf '{"name":"root","workspaces":["vendor/*","!vendor/three"],"scripts":{"typecheck":"tsc","lint":"eslint","test":"vitest run"}}\n' > "$PROJECT_DIR/package.json"
  commit_fixture
  python3 -I -B "$ws_helper" --root "$PROJECT_DIR" >/dev/null 2>&1
  PATH="$BATS_TEST_TMPDIR/poly-bin:$no_py:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal'* && "$output" != *'vendor/three'* ]] || { echo "$output"; return 1; }

  # 3. Literal bracketed directory vendor/[id] with packages: ['vendor/[id]/**'].
  rm -rf "$PROJECT_DIR/vendor" "$PROJECT_DIR/package-lock.json"
  seed_autodetect_javascript
  mkdir -p "$PROJECT_DIR/vendor/[id]"
  printf '%s\n' '{"name":"id","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/vendor/[id]/package.json"
  printf "packages: ['vendor/[id]/**']\n" > "$PROJECT_DIR/pnpm-workspace.yaml"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'vendor/\[id\]'* ]] || { echo "bracketed dir lost: status=$status output=$output"; return 1; }

  # 4. Quoted go.work path with duplicate separator "./vendor//portal" (single-line and block) across move.
  rm -rf "$PROJECT_DIR/vendor" "$PROJECT_DIR/pnpm-workspace.yaml"
  mkdir -p "$PROJECT_DIR/vendor/portal"
  printf 'module example.com/portal\n\ngo 1.21\n' > "$PROJECT_DIR/vendor/portal/go.mod"
  printf 'go 1.21\nuse "./vendor//portal"\n' > "$PROJECT_DIR/go.work"
  commit_fixture
  local gw_out
  gw_out="$(python3 -I -B "$ws_helper" --root "$PROJECT_DIR")"
  [ "$gw_out" = "vendor/portal" ] || { echo "go.work single-line got: $gw_out"; return 1; }
  printf 'go 1.21\nuse (\n  "./vendor//portal" // trailing comment\n)\n' > "$PROJECT_DIR/go.work"
  commit_fixture
  gw_out="$(python3 -I -B "$ws_helper" --root "$PROJECT_DIR")"
  [ "$gw_out" = "vendor/portal" ] || { echo "go.work block got: $gw_out"; return 1; }
  local base_gw
  base_gw="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  mkdir -p "$PROJECT_DIR/third_party"
  git -C "$PROJECT_DIR" rm -qf go.work
  git -C "$PROJECT_DIR" mv vendor/portal third_party/portal
  git -C "$PROJECT_DIR" add -A
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "move go.work member"
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate "--range=$base_gw..HEAD" --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'third_party/portal'* ]] || { echo "moved go.work member lost: status=$status output=$output"; return 1; }

  # 5. Dotted Cargo.toml workspace.members, bare CR in working tree, and conflicting Cargo TOML tables
  #    on BOTH Python 3.12 and Python 3.9.
  rm -rf "$PROJECT_DIR/third_party"
  mkdir -p "$PROJECT_DIR/services/.cargo" "$PROJECT_DIR/services/vendor/portal"
  printf 'workspace.members = ["vendor/portal"]\n' > "$PROJECT_DIR/Cargo.toml"
  printf '[package]\nname = "svc"\nversion = "0.1.0"\n' > "$PROJECT_DIR/services/Cargo.toml"
  printf '%s\n' '{"name":"portal","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/services/vendor/portal/package.json"
  local pybin
  for pybin in python3 /usr/bin/python3; do
    command -v "$pybin" >/dev/null 2>&1 || continue
    local crc=0 cout=""
    cout="$("$pybin" -I -B "$ws_helper" --root "$PROJECT_DIR" 2>/dev/null)" || crc=$?
    if "$pybin" -c 'import tomllib' 2>/dev/null; then
      [ "$crc" -eq 0 ] && [ "$cout" = "vendor/portal" ] || { echo "$pybin dotted Cargo.toml failed: rc=$crc out=$cout"; return 1; }
    else
      [ "$crc" -eq 2 ] || { echo "$pybin without tomllib must return rc 2 for Cargo.toml, got $crc"; return 1; }
    fi
    # Bare CR must fail identically on working tree and git blob.
    "$pybin" -c 'open("'"$PROJECT_DIR"'/services/.cargo/config.toml","wb").write(b"# example only\r[source.demo]\rdirectory = \"vendor\"\n")'
    ! "$pybin" -I -B "$ws_helper" --root "$PROJECT_DIR" --cargo-vendor-path "services/vendor/portal/package.json"
    # Conflicting scalar/table redefinition and invalid leading-zero integer must fail closed.
    printf '[source.crates-io]\nreplace-with = "demo"\n[source.demo]\ndirectory = "vendor"\n[source.demo.directory]\nvalue = "vendor/rust"\n' \
      > "$PROJECT_DIR/services/.cargo/config.toml"
    ! "$pybin" -I -B "$ws_helper" --root "$PROJECT_DIR" --cargo-vendor-path "services/vendor/portal/package.json"
    printf '[source.crates-io]\nreplace-with = "demo"\n[source.demo]\ndirectory = "vendor"\n[build]\njobs = 01\n' \
      > "$PROJECT_DIR/services/.cargo/config.toml"
    ! "$pybin" -I -B "$ws_helper" --root "$PROJECT_DIR" --cargo-vendor-path "services/vendor/portal/package.json"
  done
}

@test "R7 F4: negative dot/cross-manifest/whitespace/jq-LF, dot-dir wildcard negation, and literal go.work paths" {
  mkdir -m 700 -p "$HOME/.trellis"
  (umask 077; printf '{"process_gate_slots":1}\n' > "$HOME/.trellis/config.json")
  local ws_helper="$BATS_TEST_DIRNAME/../../../../scripts/lib/suite_workspace.py"
  local no_py="$BATS_TEST_TMPDIR/r7-f4-nopy"
  mkdir -p "$no_py"
  local cmd src
  for cmd in bash sh env git jq perl awk sed tr grep sort uniq cut head tail cat rm mv cp mkdir mktemp chmod cksum date uname shasum sha256sum wc od id stat realpath dirname basename find xargs true false printf echo getconf; do
    src="$(command -v "$cmd" 2>/dev/null || true)"
    [ -n "$src" ] && ln -sf "$src" "$no_py/$cmd"
  done
  printf '#!/usr/bin/env bash\nexit 0\n' > "$no_py/npm"
  chmod +x "$no_py/npm"
  [ ! -e "$no_py/python3" ]

  mkdir -p "$PROJECT_DIR/vendor/portal"
  printf '%s\n' '{"name":"portal","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/vendor/portal/package.json"
  : > "$PROJECT_DIR/package-lock.json"

  # 1. Negative terminal dot (!vendor/*/., !vendor/portal/.) fails closed (rc 2) and retains portal.
  local ws_json
  for ws_json in '["vendor/*","!vendor/*/."]' '["vendor/*","!vendor/portal/."]'; do
    printf '{"name":"root","workspaces":%s,"scripts":{"typecheck":"tsc","lint":"eslint","test":"vitest run"}}\n' "$ws_json" > "$PROJECT_DIR/package.json"
    commit_fixture
    local hrc=0
    python3 -I -B "$ws_helper" --root "$PROJECT_DIR" >/dev/null 2>&1 || hrc=$?
    [ "$hrc" -eq 2 ] || { echo "expected rc 2 for $ws_json, got $hrc"; return 1; }
    PATH="$no_py:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
    [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal'* ]] || { echo "neg dot dropped portal ($ws_json): $output"; return 1; }
  done

  # 2. Cross-manifest exclusion (pnpm !vendor/** beside npm vendor/portal) fails closed and retains portal.
  printf '{"name":"root","workspaces":["vendor/portal"],"scripts":{"typecheck":"tsc","lint":"eslint","test":"vitest run"}}\n' > "$PROJECT_DIR/package.json"
  printf "packages: ['apps/*', '!vendor/**']\n" > "$PROJECT_DIR/pnpm-workspace.yaml"
  commit_fixture
  local hrc2=0
  python3 -I -B "$ws_helper" --root "$PROJECT_DIR" >/dev/null 2>&1 || hrc2=$?
  [ "$hrc2" -eq 2 ] || { echo "expected rc 2 for cross-manifest negation, got $hrc2"; return 1; }
  PATH="$no_py:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal'* ]] || { echo "cross-manifest negation dropped portal: $output"; return 1; }
  rm -f "$PROJECT_DIR/pnpm-workspace.yaml"

  # 3. Meaningful leading/trailing whitespace in JSON strings (!vendor/portal , " !vendor/portal") fails closed.
  for ws_json in '["vendor/*","!vendor/portal "]' '["vendor/*"," !vendor/portal"]'; do
    printf '{"name":"root","workspaces":%s,"scripts":{"typecheck":"tsc","lint":"eslint","test":"vitest run"}}\n' "$ws_json" > "$PROJECT_DIR/package.json"
    commit_fixture
    local hrc3=0
    python3 -I -B "$ws_helper" --root "$PROJECT_DIR" >/dev/null 2>&1 || hrc3=$?
    [ "$hrc3" -eq 2 ] || { echo "expected rc 2 for edge whitespace $ws_json, got $hrc3"; return 1; }
    PATH="$no_py:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
    [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal'* ]] || { echo "edge whitespace dropped portal ($ws_json): $output"; return 1; }
  done

  # 4. jq fallback rejects trailing and embedded LF inside JSON workspace entries.
  for ws_json in '["vendor/*","!vendor/portal\n"]' '["vendor/*","!vendor/\nportal"]'; do
    printf '{"name":"root","workspaces":%s,"scripts":{"typecheck":"tsc","lint":"eslint","test":"vitest run"}}\n' "$ws_json" > "$PROJECT_DIR/package.json"
    commit_fixture
    PATH="$no_py" run_gate --range=HEAD~1..HEAD --mode=merge
    [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal'* ]] || { echo "jq LF dropped portal ($ws_json): $output"; return 1; }
  done

  # 5. Wildcard negation (!vendor/* and !vendor/**) does NOT clear explicit dot directory vendor/.hidden,
  #    whereas explicit !vendor/.hidden does exclude it.
  rm -rf "$PROJECT_DIR/vendor" "$PROJECT_DIR/package-lock.json"
  seed_autodetect_javascript
  mkdir -p "$PROJECT_DIR/vendor/.hidden"
  printf '%s\n' '{"name":"hidden","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/vendor/.hidden/package.json"
  for neg_pat in '!vendor/*' '!vendor/**'; do
    printf "packages: ['vendor/.hidden', '%s']\n" "$neg_pat" > "$PROJECT_DIR/pnpm-workspace.yaml"
    commit_fixture
    PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
    [ "$status" -eq 2 ] && [[ "$output" == *'vendor/.hidden'* ]] || { echo "wildcard neg $neg_pat dropped vendor/.hidden: $output"; return 1; }
  done
  printf "packages: ['vendor/.hidden', '!vendor/.hidden']\n" > "$PROJECT_DIR/pnpm-workspace.yaml"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 0 ] && [[ "$output" != *'vendor/.hidden'* ]] || { echo "explicit !vendor/.hidden should exclude: $output"; return 1; }

  # 6. Quoted go.work literal paths with braces or trailing space fail closed (rc 2) and preserve moves.
  rm -rf "$PROJECT_DIR/vendor" "$PROJECT_DIR/pnpm-workspace.yaml"
  mkdir -p "$PROJECT_DIR/vendor/{portal,billing}"
  printf 'module example.com/pb\n\ngo 1.21\n' > "$PROJECT_DIR/vendor/{portal,billing}/go.mod"
  printf 'go 1.21\nuse "./vendor/{portal,billing}"\n' > "$PROJECT_DIR/go.work"
  commit_fixture
  local hrc6=0
  python3 -I -B "$ws_helper" --root "$PROJECT_DIR" >/dev/null 2>&1 || hrc6=$?
  [ "$hrc6" -eq 2 ] || { echo "expected rc 2 for go.work literal brace path, got $hrc6"; return 1; }
  local base_gw
  base_gw="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  mkdir -p "$PROJECT_DIR/third_party"
  git -C "$PROJECT_DIR" rm -qf go.work
  git -C "$PROJECT_DIR" mv 'vendor/{portal,billing}' third_party/portal
  git -C "$PROJECT_DIR" add -A
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "move literal-brace go.work member"
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate "--range=$base_gw..HEAD" --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'third_party/portal'* ]] || { echo "moved go.work literal-brace member lost: $output"; return 1; }
}

@test "R8 F4: Cargo wildcards on hidden crates, wildcard braces on dot dirs, ./! positive entries, and ? globs fail closed" {
  mkdir -m 700 -p "$HOME/.trellis"
  (umask 077; printf '{"process_gate_slots":1}\n' > "$HOME/.trellis/config.json")
  local ws_helper="$BATS_TEST_DIRNAME/../../../../scripts/lib/suite_workspace.py"
  local no_py="$BATS_TEST_TMPDIR/r8-f4-nopy"
  mkdir -p "$no_py"
  local cmd src
  for cmd in bash sh env git jq perl awk sed tr grep sort uniq cut head tail cat rm mv cp mkdir mktemp chmod cksum date uname shasum sha256sum wc od id stat realpath dirname basename find xargs true false printf echo getconf; do
    src="$(command -v "$cmd" 2>/dev/null || true)"
    [ -n "$src" ] && ln -sf "$src" "$no_py/$cmd"
  done
  printf '#!/usr/bin/env bash\nexit 0\n' > "$no_py/npm"
  chmod +x "$no_py/npm"
  [ ! -e "$no_py/python3" ]

  # 1. Cargo workspace wildcard members = ["vendor/*"] on vendor/.hidden preserves move to third_party/portal.
  seed_autodetect_javascript
  mkdir -p "$PROJECT_DIR/vendor/.hidden"
  printf '[workspace]\nmembers = ["vendor/*"]\n' > "$PROJECT_DIR/Cargo.toml"
  printf '[package]\nname = "hid"\nversion = "0.1.0"\n' > "$PROJECT_DIR/vendor/.hidden/Cargo.toml"
  commit_fixture
  local hrc1=0
  python3 -I -B "$ws_helper" --root "$PROJECT_DIR" >/dev/null 2>&1 || hrc1=$?
  [ "$hrc1" -eq 2 ] || { echo "expected rc 2 for Cargo wildcard member, got $hrc1"; return 1; }
  local base_c
  base_c="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  mkdir -p "$PROJECT_DIR/third_party"
  git -C "$PROJECT_DIR" rm -qf Cargo.toml
  git -C "$PROJECT_DIR" mv vendor/.hidden third_party/portal
  git -C "$PROJECT_DIR" add -A
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "move hidden cargo member"
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate "--range=$base_c..HEAD" --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'third_party/portal'* ]] || { echo "Cargo hidden wildcard move lost: $output"; return 1; }

  # 2. Wildcard inside brace alternatives ('vendor/{*,*/*}', 'vendor/{*hidden,portal}') retains vendor/.hidden.
  rm -rf "$PROJECT_DIR/third_party"
  mkdir -p "$PROJECT_DIR/vendor/.hidden"
  printf '%s\n' '{"name":"hidden","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/vendor/.hidden/package.json"
  local bpat
  for bpat in 'vendor/{*,*/*}' 'vendor/{*hidden,portal}'; do
    printf "packages: ['%s']\n" "$bpat" > "$PROJECT_DIR/pnpm-workspace.yaml"
    commit_fixture
    local hrc2=0
    python3 -I -B "$ws_helper" --root "$PROJECT_DIR" >/dev/null 2>&1 || hrc2=$?
    [ "$hrc2" -eq 2 ] || { echo "expected rc 2 for wildcard brace $bpat, got $hrc2"; return 1; }
    PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
    [ "$status" -eq 2 ] && [[ "$output" == *'vendor/.hidden'* ]] || { echo "wildcard brace $bpat dropped .hidden: $output"; return 1; }
  done

  # 3. Positive entries normalizing to leading '!' ("./!vendor/portal", "{apps/*,!vendor/portal}", mixed manifest) fail closed.
  rm -rf "$PROJECT_DIR/vendor" "$PROJECT_DIR/pnpm-workspace.yaml" "$PROJECT_DIR/pnpm-lock.yaml"
  : > "$PROJECT_DIR/package-lock.json"
  mkdir -p "$PROJECT_DIR/vendor/portal"
  printf '%s\n' '{"name":"portal","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/vendor/portal/package.json"
  local ws_json
  for ws_json in '["vendor/*","./!vendor/portal"]' '["vendor/*","{apps/*,!vendor/portal}"]'; do
    printf '{"name":"root","workspaces":%s,"scripts":{"typecheck":"tsc","lint":"eslint","test":"vitest run"}}\n' "$ws_json" > "$PROJECT_DIR/package.json"
    commit_fixture
    local hrc3=0
    python3 -I -B "$ws_helper" --root "$PROJECT_DIR" >/dev/null 2>&1 || hrc3=$?
    [ "$hrc3" -eq 2 ] || { echo "expected rc 2 for ./! entry $ws_json, got $hrc3"; return 1; }
    PATH="$no_py:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
    [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal'* ]] || { echo "./! entry dropped portal ($ws_json): $output"; return 1; }
  done
  # Mixed manifest: npm ["vendor/portal"] + pnpm ['apps/*', './!vendor/portal'].
  printf '{"name":"root","workspaces":["vendor/portal"],"scripts":{"typecheck":"tsc","lint":"eslint","test":"vitest run"}}\n' > "$PROJECT_DIR/package.json"
  printf "packages: ['apps/*', './!vendor/portal']\n" > "$PROJECT_DIR/pnpm-workspace.yaml"
  commit_fixture
  local hrc3m=0
  python3 -I -B "$ws_helper" --root "$PROJECT_DIR" >/dev/null 2>&1 || hrc3m=$?
  [ "$hrc3m" -eq 2 ] || { echo "expected rc 2 for mixed ./! entry, got $hrc3m"; return 1; }
  PATH="$no_py:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal'* ]] || { echo "mixed ./! entry dropped portal: $output"; return 1; }
  rm -f "$PROJECT_DIR/pnpm-workspace.yaml"

  # 4. Question-mark globs (positive and negative) fail closed in BOTH Python and jq paths.
  rm -rf "$PROJECT_DIR/vendor"
  mkdir -p "$PROJECT_DIR/vendor/🚀"
  printf '%s\n' '{"name":"rocket","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/vendor/🚀/package.json"
  for ws_json in '["vendor/??"]' '["vendor/*","!vendor/?"]'; do
    printf '{"name":"root","workspaces":%s,"scripts":{"typecheck":"tsc","lint":"eslint","test":"vitest run"}}\n' "$ws_json" > "$PROJECT_DIR/package.json"
    commit_fixture
    local hrc4=0
    python3 -I -B "$ws_helper" --root "$PROJECT_DIR" >/dev/null 2>&1 || hrc4=$?
    [ "$hrc4" -eq 2 ] || { echo "expected rc 2 for ? glob $ws_json, got $hrc4"; return 1; }
    PATH="$no_py" run_gate --range=HEAD~1..HEAD --mode=merge
    [ "$status" -eq 2 ] && [[ "$output" == *'Tests: partial'* ]] || { echo "jq ? glob dropped rocket ($ws_json): $output"; return 1; }
    PATH="$no_py:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
    [ "$status" -eq 2 ] && [[ "$output" == *'Tests: partial'* ]] || { echo "python ? glob dropped rocket ($ws_json): $output"; return 1; }
  done
}

@test "R9 F4: base uncertainty protects node_modules renames, adjacent-wildcard braces, and comma-mixed brace ranges" {
  mkdir -m 700 -p "$HOME/.trellis"
  (umask 077; printf '{"process_gate_slots":1}\n' > "$HOME/.trellis/config.json")
  local ws_helper="$BATS_TEST_DIRNAME/../../../../scripts/lib/suite_workspace.py"
  seed_autodetect_javascript

  # 1. R100 rename out of node_modules when base Cargo.toml has wildcard members = ["node_modules/*"].
  mkdir -p "$PROJECT_DIR/node_modules/portal"
  printf '[workspace]\nmembers = ["node_modules/*"]\n' > "$PROJECT_DIR/Cargo.toml"
  printf '[package]\nname = "portal"\nversion = "0.1.0"\n' > "$PROJECT_DIR/node_modules/portal/Cargo.toml"
  git -C "$PROJECT_DIR" add -f Cargo.toml node_modules/portal/Cargo.toml
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "add base cargo node_modules wildcard"
  local base_nm
  base_nm="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  mkdir -p "$PROJECT_DIR/third_party"
  git -C "$PROJECT_DIR" rm -qf Cargo.toml
  git -C "$PROJECT_DIR" mv node_modules/portal third_party/portal
  git -C "$PROJECT_DIR" add -A
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "rename node_modules crate to third_party"
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate "--range=$base_nm..HEAD" --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'third_party/portal'* ]] || { echo "R100 rename out of node_modules lost: $output"; return 1; }

  # 2. Wildcard adjacent to closing brace ('{vendor/,apps/}*', 'vendor/{,foo}*', '!{vendor/,apps/}**') fails closed.
  rm -rf "$PROJECT_DIR/third_party"
  mkdir -p "$PROJECT_DIR/vendor/.hidden" "$PROJECT_DIR/vendor/portal/lib"
  printf '%s\n' '{"name":"hidden","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/vendor/.hidden/package.json"
  printf '%s\n' '{"name":"lib","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/vendor/portal/lib/package.json"
  local ypat
  for ypat in "packages: ['{vendor/,apps/}*']" "packages: ['vendor/{,foo}*']" "packages: ['vendor/**', '!{vendor/,apps/}**']"; do
    printf '%s\n' "$ypat" > "$PROJECT_DIR/pnpm-workspace.yaml"
    commit_fixture
    local hrc2=0
    python3 -I -B "$ws_helper" --root "$PROJECT_DIR" >/dev/null 2>&1 || hrc2=$?
    [ "$hrc2" -eq 2 ] || { echo "expected rc 2 for $ypat, got $hrc2"; return 1; }
    PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
    [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal/lib'* ]] || { echo "adjacent wildcard brace dropped suite ($ypat): $output"; return 1; }
  done

  # 3. Comma-mixed brace ranges ('!vendor/{a..z,portal}', 'vendor/{a..z,b}') fail closed while plain '!vendor/{portal,billing}' stays certain.
  rm -rf "$PROJECT_DIR/vendor"
  mkdir -p "$PROJECT_DIR/vendor/portal" "$PROJECT_DIR/vendor/c"
  printf '%s\n' '{"name":"portal","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/vendor/portal/package.json"
  printf '%s\n' '{"name":"c","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/vendor/c/package.json"
  for ypat in "packages: ['vendor/*', '!vendor/{a..z,portal}']" "packages: ['vendor/{a..z,b}']"; do
    printf '%s\n' "$ypat" > "$PROJECT_DIR/pnpm-workspace.yaml"
    commit_fixture
    local hrc3=0
    python3 -I -B "$ws_helper" --root "$PROJECT_DIR" >/dev/null 2>&1 || hrc3=$?
    [ "$hrc3" -eq 2 ] || { echo "expected rc 2 for mixed brace range $ypat, got $hrc3"; return 1; }
    PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
    [ "$status" -eq 2 ] && [[ "$output" == *'vendor/c'* ]] || { echo "mixed brace range dropped suite ($ypat): $output"; return 1; }
  done
  printf "packages: ['vendor/*', '!vendor/{portal,billing}']\n" > "$PROJECT_DIR/pnpm-workspace.yaml"
  commit_fixture
  python3 -I -B "$ws_helper" --root "$PROJECT_DIR" >/dev/null 2>&1
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'vendor/c'* && "$output" != *'vendor/portal'* ]] || { echo "plain !vendor/{portal,billing} control failed: $output"; return 1; }
}

@test "R10 F4: pnpm brace alternation/quoting fails closed and stationary explicit node_modules workspace member reaches classifier" {
  mkdir -m 700 -p "$HOME/.trellis"
  (umask 077; printf '{"process_gate_slots":1}\n' > "$HOME/.trellis/config.json")
  local ws_helper="$BATS_TEST_DIRNAME/../../../../scripts/lib/suite_workspace.py"
  seed_autodetect_javascript

  # 1. pnpm brace alternation ('|') and quoting ('"..."') fail closed (rc 2) and retain vendor/portal + moves.
  mkdir -p "$PROJECT_DIR/vendor/portal"
  printf '%s\n' '{"name":"portal","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/vendor/portal/package.json"
  local ypat
  for ypat in \
    "packages: ['vendor/{portal|billing,apps}']" \
    "packages: ['vendor/{\"portal\",apps}']" \
    "packages: ['vendor/*', '!vendor/{\"misc,portal,billing\",other}']"; do
    printf '%s\n' "$ypat" > "$PROJECT_DIR/pnpm-workspace.yaml"
    commit_fixture
    local hrc=0
    python3 -I -B "$ws_helper" --root "$PROJECT_DIR" >/dev/null 2>&1 || hrc=$?
    [ "$hrc" -eq 2 ] || { echo "expected rc 2 for $ypat, got $hrc"; return 1; }
    PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
    [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal'* ]] || { echo "brace alternation/quoting dropped portal ($ypat): $output"; return 1; }
  done
  # Move preservation when deleting the pnpm-workspace.yaml with quoted braces.
  local base_mv
  base_mv="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  mkdir -p "$PROJECT_DIR/third_party"
  git -C "$PROJECT_DIR" rm -qf pnpm-workspace.yaml
  git -C "$PROJECT_DIR" mv vendor/portal third_party/portal
  git -C "$PROJECT_DIR" add -A
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "move quoted-brace portal"
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate "--range=$base_mv..HEAD" --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'third_party/portal'* ]] || { echo "moved quoted-brace portal lost: $output"; return 1; }

  # 2. Stationary explicit workspace member under node_modules/ (go.work use ./node_modules/portal with Cargo crate)
  #    reaches classifier, while undeclared node_modules/dep stays excluded and approved exclusions still win.
  rm -rf "$PROJECT_DIR/third_party" "$PROJECT_DIR/package.json" "$PROJECT_DIR/pnpm-lock.yaml"
  local go_bin="$BATS_TEST_TMPDIR/r10-go-bin"
  mkdir -p "$go_bin" "$PROJECT_DIR/node_modules/portal" "$PROJECT_DIR/node_modules/dep"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$go_bin/go"
  chmod +x "$go_bin/go"
  printf 'go 1.22.0\nuse ./node_modules/portal\n' > "$PROJECT_DIR/go.work"
  printf 'vet:\n\t@true\nlint:\n\t@true\ntest:\n\t@true\n' > "$PROJECT_DIR/Makefile"
  printf 'module example.com/portal\n\ngo 1.22.0\n' > "$PROJECT_DIR/node_modules/portal/go.mod"
  printf '[package]\nname = "portal"\nversion = "0.1.0"\n' > "$PROJECT_DIR/node_modules/portal/Cargo.toml"
  printf '[package]\nname = "dep"\nversion = "0.1.0"\n' > "$PROJECT_DIR/node_modules/dep/Cargo.toml"
  git -C "$PROJECT_DIR" add -f go.work Makefile node_modules/portal/go.mod node_modules/portal/Cargo.toml node_modules/dep/Cargo.toml
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "add stationary node_modules go.work member"
  local base_go
  base_go="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  printf 'package portal\n' > "$PROJECT_DIR/node_modules/portal/p.go"
  git -C "$PROJECT_DIR" add -f node_modules/portal/p.go
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "touch portal go file"
  PATH="$go_bin:$PATH" run_gate "--range=$base_go..HEAD" --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'Rust (cargo test --workspace --locked at node_modules/portal)'* && "$output" != *'node_modules/dep'* ]] \
    || { echo "stationary node_modules workspace member missed or dep leaked: status=$status output=$output"; return 1; }
}

@test "R11 F4: quoted suffixes fail closed, nested pytest below workspace member is retained, and broad pnpm globs ignore node_modules" {
  mkdir -m 700 -p "$HOME/.trellis"
  (umask 077; printf '{"process_gate_slots":1}\n' > "$HOME/.trellis/config.json")
  local ws_helper="$BATS_TEST_DIRNAME/../../../../scripts/lib/suite_workspace.py"
  seed_autodetect_javascript

  # 1. Quotes outside braces ('{vendor,apps}/"portal"' and brace-free 'vendor/"portal"') fail closed and preserve moves.
  mkdir -p "$PROJECT_DIR/vendor/portal"
  printf '%s\n' '{"name":"portal","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/vendor/portal/package.json"
  local ypat
  for ypat in "packages: ['{vendor,apps}/\"portal\"']" "packages: ['apps/*', 'vendor/\"portal\"']"; do
    printf '%s\n' "$ypat" > "$PROJECT_DIR/pnpm-workspace.yaml"
    commit_fixture
    local hrc1=0
    python3 -I -B "$ws_helper" --root "$PROJECT_DIR" >/dev/null 2>&1 || hrc1=$?
    [ "$hrc1" -eq 2 ] || { echo "expected rc 2 for quoted suffix $ypat, got $hrc1"; return 1; }
    PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
    [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal'* ]] || { echo "quoted suffix dropped portal ($ypat): $output"; return 1; }
  done
  local base_q
  base_q="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  mkdir -p "$PROJECT_DIR/third_party"
  git -C "$PROJECT_DIR" rm -qf pnpm-workspace.yaml
  git -C "$PROJECT_DIR" mv vendor/portal third_party/portal
  git -C "$PROJECT_DIR" add -A
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "move quoted-suffix portal"
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate "--range=$base_q..HEAD" --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'third_party/portal'* ]] || { echo "moved quoted-suffix portal lost: $output"; return 1; }

  # 2. Nested pytest below explicit member (vendor/portal/tests/test_app.py) is retained while nested dep subtree stays excluded.
  git -C "$PROJECT_DIR" rm -rfq third_party
  mkdir -p "$PROJECT_DIR/vendor/portal/tests" "$PROJECT_DIR/vendor/portal/node_modules/pydep/tests"
  printf "packages: ['vendor/{portal,billing}']\n" > "$PROJECT_DIR/pnpm-workspace.yaml"
  printf '%s\n' '{"name":"portal"}' > "$PROJECT_DIR/vendor/portal/package.json"
  printf '[project]\nname = "portal"\nversion = "0.1.0"\n' > "$PROJECT_DIR/vendor/portal/pyproject.toml"
  printf 'def test_ok():\n    assert True\n' > "$PROJECT_DIR/vendor/portal/tests/test_app.py"
  printf 'def test_dep():\n    assert True\n' > "$PROJECT_DIR/vendor/portal/node_modules/pydep/tests/test_dep.py"
  git -C "$PROJECT_DIR" add -f pnpm-workspace.yaml vendor/portal/package.json vendor/portal/pyproject.toml vendor/portal/tests/test_app.py vendor/portal/node_modules/pydep/tests/test_dep.py
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "add nested pytest under workspace member"
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'Python (pytest at vendor/portal)'* ]] \
    || { echo "nested pytest below workspace member lost: status=$status output=$output"; return 1; }

  # 3. Broad pnpm globs ('**' and '{packages,services}/**') do NOT promote tracked node_modules dependencies.
  git -C "$PROJECT_DIR" rm -rfq vendor
  mkdir -p "$PROJECT_DIR/node_modules/dep" "$PROJECT_DIR/packages/p1/node_modules/dep"
  printf '%s\n' '{"name":"dep","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/node_modules/dep/package.json"
  printf '%s\n' '{"name":"p1"}' > "$PROJECT_DIR/packages/p1/package.json"
  printf '%s\n' '{"name":"dep2","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/packages/p1/node_modules/dep/package.json"
  git -C "$PROJECT_DIR" add -f node_modules/dep/package.json packages/p1/package.json packages/p1/node_modules/dep/package.json
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "seed tracked node_modules deps"
  for ypat in "packages: ['**']" "packages: ['{packages,services}/**']"; do
    printf '%s\n' "$ypat" > "$PROJECT_DIR/pnpm-workspace.yaml"
    git -C "$PROJECT_DIR" add -f pnpm-workspace.yaml
    git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "test broad pnpm glob $ypat"
    PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
    [ "$status" -eq 0 ] && [[ "$output" == *'Tests: full'* && "$output" != *'node_modules'* ]] \
      || { echo "broad pnpm glob ($ypat) promoted node_modules dep: status=$status output=$output"; return 1; }
  done
}

@test "R12 F4: inner pytest.ini/no-config under member, moving nested test, symlinked base go.work, and JS-only uncertainty beside go.work" {
  mkdir -m 700 -p "$HOME/.trellis"
  (umask 077; printf '{"process_gate_slots":1}\n' > "$HOME/.trellis/config.json")
  seed_autodetect_javascript

  # 1. Adding tests/pytest.ini inside member vendor/portal/tests AND removing all Python configs both keep suite detected.
  mkdir -p "$PROJECT_DIR/vendor/portal/tests"
  printf "packages: ['vendor/{portal,billing}']\n" > "$PROJECT_DIR/pnpm-workspace.yaml"
  printf '%s\n' '{"name":"portal"}' > "$PROJECT_DIR/vendor/portal/package.json"
  printf '[project]\nname = "portal"\nversion = "0.1.0"\n' > "$PROJECT_DIR/vendor/portal/pyproject.toml"
  printf '[pytest]\n' > "$PROJECT_DIR/vendor/portal/tests/pytest.ini"
  printf 'def test_ok():\n    assert True\n' > "$PROJECT_DIR/vendor/portal/tests/test_app.py"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'Python (pytest at vendor/portal/tests)'* ]] \
    || { echo "inner tests/pytest.ini hid suite: status=$status output=$output"; return 1; }

  git -C "$PROJECT_DIR" rm -qf vendor/portal/pyproject.toml vendor/portal/tests/pytest.ini
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'Python (pytest)'* ]] \
    || { echo "unconfigured test below member did not contribute to root pytest: status=$status output=$output"; return 1; }

  # 2. Moving ONLY vendor/portal/tests/test_app.py to third_party/portal/tests/test_app.py (stationary pyproject.toml) preserves suite (R100 & D+A).
  mkdir -p "$PROJECT_DIR/third_party/portal/tests"
  printf '[project]\nname = "portal"\nversion = "0.1.0"\n' > "$PROJECT_DIR/vendor/portal/pyproject.toml"
  printf '[project]\nname = "tp"\nversion = "0.1.0"\n' > "$PROJECT_DIR/third_party/portal/pyproject.toml"
  commit_fixture
  local base_mv1
  base_mv1="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  git -C "$PROJECT_DIR" mv vendor/portal/tests/test_app.py third_party/portal/tests/test_app.py
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "R100 move nested test"
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate "--range=$base_mv1..HEAD" --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'Python (pytest at third_party/portal)'* ]] \
    || { echo "R100 nested test move lost: status=$status output=$output"; return 1; }

  # Delete/add rewrite variant.
  git -C "$PROJECT_DIR" checkout -q "$base_mv1"
  mkdir -p "$PROJECT_DIR/third_party/portal/tests"
  git -C "$PROJECT_DIR" rm -qf vendor/portal/tests/test_app.py
  printf 'def test_rewritten_completely_different_body():\n    x = 12345\n    assert x == 12345\n' > "$PROJECT_DIR/third_party/portal/tests/test_app.py"
  git -C "$PROJECT_DIR" add third_party/portal/tests/test_app.py
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "D+A move nested test"
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate "--range=$base_mv1..HEAD" --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'Python (pytest at third_party/portal)'* ]] \
    || { echo "D+A nested test move lost: status=$status output=$output"; return 1; }

  # 3. Symlinked base go.work deleted while moving node_modules/portal/Cargo.toml -> third_party/portal/Cargo.toml preserves crate.
  git -C "$PROJECT_DIR" rm -rfq vendor third_party pnpm-workspace.yaml
  mkdir -p "$PROJECT_DIR/node_modules/portal"
  printf 'go 1.22.0\nuse ./node_modules/portal\n' > "$PROJECT_DIR/workspace.txt"
  ln -s workspace.txt "$PROJECT_DIR/go.work"
  printf 'module example.com/portal\n\ngo 1.22.0\n' > "$PROJECT_DIR/node_modules/portal/go.mod"
  printf '[package]\nname = "portal"\nversion = "0.1.0"\n' > "$PROJECT_DIR/node_modules/portal/Cargo.toml"
  git -C "$PROJECT_DIR" add -f workspace.txt go.work node_modules/portal/go.mod node_modules/portal/Cargo.toml
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "add symlinked go.work"
  local base_sym
  base_sym="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  mkdir -p "$PROJECT_DIR/third_party/portal"
  git -C "$PROJECT_DIR" rm -qf go.work
  git -C "$PROJECT_DIR" mv node_modules/portal/Cargo.toml third_party/portal/Cargo.toml
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "delete symlink go.work and move crate"
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate "--range=$base_sym..HEAD" --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'Rust (cargo test --workspace --locked at third_party/portal)'* ]] \
    || { echo "symlinked base go.work move lost crate: status=$status output=$output"; return 1; }

  # 4. JS-only uncertainty (quoted pattern or cross-manifest negation) beside a valid go.work must NOT promote tracked node_modules/dep.
  git -C "$PROJECT_DIR" rm -rfq node_modules third_party workspace.txt package.json pnpm-lock.yaml
  local go_bin="$BATS_TEST_TMPDIR/r12-go-bin"
  mkdir -p "$go_bin" "$PROJECT_DIR/node_modules/dep"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$go_bin/go"
  chmod +x "$go_bin/go"
  printf 'module example.com/root\n\ngo 1.22.0\n' > "$PROJECT_DIR/go.mod"
  printf 'go 1.22.0\nuse .\n' > "$PROJECT_DIR/go.work"
  printf 'vet:\n\t@true\nlint:\n\t@true\ntest:\n\t@true\n' > "$PROJECT_DIR/Makefile"
  printf '%s\n' '{"private":true}' > "$PROJECT_DIR/package.json"
  printf '%s\n' '{"name":"dep","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/node_modules/dep/package.json"
  git -C "$PROJECT_DIR" add -f go.mod go.work Makefile package.json node_modules/dep/package.json
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "seed valid go.work with tracked node_modules dep"
  local ypat
  for ypat in "packages: ['{vendor,apps}/\"portal\"']" "packages: ['**', '!apps/demo']"; do
    printf '%s\n' "$ypat" > "$PROJECT_DIR/pnpm-workspace.yaml"
    git -C "$PROJECT_DIR" add -f pnpm-workspace.yaml
    git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "test JS uncertainty beside valid go.work"
    PATH="$go_bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
    [ "$status" -eq 0 ] && [[ "$output" == *'Tests: full'* && "$output" != *'node_modules/dep'* ]] \
      || { echo "JS uncertainty beside valid go.work promoted node_modules/dep ($ypat): status=$status output=$output"; return 1; }
  done
}

@test "R13 F4: negated leaf exclusion, no-python node_modules move, member named vendor, unmarked inner vendor, and pytest stem rewrite" {
  mkdir -m 700 -p "$HOME/.trellis"
  (umask 077; printf '{"process_gate_slots":1}\n' > "$HOME/.trellis/config.json")
  local no_py="$BATS_TEST_TMPDIR/r13-f4-nopy"
  mkdir -p "$no_py"
  local cmd src
  for cmd in bash sh env git jq perl awk sed tr grep sort uniq cut head tail cat rm mv cp mkdir mktemp chmod cksum date uname shasum sha256sum wc od id stat realpath dirname basename find xargs true false printf echo getconf; do
    src="$(command -v "$cmd" 2>/dev/null || true)"
    [ -n "$src" ] && ln -sf "$src" "$no_py/$cmd"
  done
  printf '#!/usr/bin/env bash\nexit 0\n' > "$no_py/npm"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$no_py/pnpm"
  chmod +x "$no_py/npm" "$no_py/pnpm"
  [ ! -e "$no_py/python3" ]

  # 1. Negated leaf ('!vendor/team/dep') and non-member ancestor ('vendor/*') stay excluded (including nested tests) in place and across R100 move to node_modules/dep.
  : > "$PROJECT_DIR/package-lock.json"
  mkdir -p "$PROJECT_DIR/vendor/team/dep/tests"
  printf '%s\n' '{"name":"dep","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/vendor/team/dep/package.json"
  printf 'def test_dep():\n    assert True\n' > "$PROJECT_DIR/vendor/team/dep/tests/test_app.py"
  local ws_json
  for ws_json in '["vendor/**","!vendor/team/dep"]' '["vendor/*"]'; do
    printf '{"name":"root","workspaces":%s,"scripts":{"typecheck":"tsc","lint":"eslint","test":"vitest run"}}\n' "$ws_json" > "$PROJECT_DIR/package.json"
    commit_fixture
    PATH="$no_py:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
    [ "$status" -eq 0 ] && [[ "$output" == *'Tests: full'* && "$output" != *'vendor/team/dep'* ]] \
      || { echo "non-member/negated $ws_json leaked in place: status=$status output=$output"; return 1; }
    local base_neg
    base_neg="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
    mkdir -p "$PROJECT_DIR/node_modules/dep"
    git -C "$PROJECT_DIR" mv vendor/team/dep/package.json node_modules/dep/package.json
    git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "move negated dep to node_modules"
    PATH="$no_py:$PATH" run_gate "--range=$base_neg..HEAD" --mode=merge
    [ "$status" -eq 0 ] && [[ "$output" == *'Tests: full'* && "$output" != *'node_modules/dep'* ]] \
      || { echo "R100 move of negated/non-member $ws_json leaked node_modules/dep: status=$status output=$output"; return 1; }
    git -C "$PROJECT_DIR" checkout -q "$base_neg"
  done
  # Positive control: ["vendor/*/*"] retains vendor/team/dep.
  printf '{"name":"root","workspaces":["vendor/*/*"],"scripts":{"typecheck":"tsc","lint":"eslint","test":"vitest run"}}\n' > "$PROJECT_DIR/package.json"
  commit_fixture
  PATH="$no_py:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'vendor/team/dep'* ]] || { echo "positive control vendor/*/* failed: $output"; return 1; }

  # 2. Without Python (jq fallback), moving tracked node_modules/dep/package.json -> apps/web/node_modules/dep/package.json stays excluded when Cargo.toml and go.work are absent.
  git -C "$PROJECT_DIR" rm -rfq vendor package-lock.json
  : > "$PROJECT_DIR/pnpm-lock.yaml"
  printf '%s\n' '{"name":"root","scripts":{"typecheck":"tsc","lint":"eslint","test":"vitest run"}}' > "$PROJECT_DIR/package.json"
  mkdir -p "$PROJECT_DIR/node_modules/dep"
  printf '%s\n' '{"name":"dep","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/node_modules/dep/package.json"
  git -C "$PROJECT_DIR" add -f pnpm-lock.yaml package.json node_modules/dep/package.json
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "seed node_modules dep"
  local base_nm2
  base_nm2="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  mkdir -p "$PROJECT_DIR/apps/web/node_modules/dep"
  git -C "$PROJECT_DIR" mv node_modules/dep/package.json apps/web/node_modules/dep/package.json
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "move dep within node_modules"
  PATH="$no_py" run_gate "--range=$base_nm2..HEAD" --mode=merge
  [[ "$output" == *'Tests: full'* && "$output" != *'autodetection did not run'* && "$output" != *'node_modules/dep'* ]] \
    || { echo "no-python fallback falsely promoted node_modules move: status=$status output=$output"; return 1; }
  # Positive control without Python: when go.work IS present, non-JS workspace uncertainty fails closed on the move.
  printf 'go 1.22\nuse ./apps/web/node_modules/dep\n' > "$PROJECT_DIR/go.work"
  git -C "$PROJECT_DIR" add -f go.work
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "add go.work for no-python control"
  PATH="$no_py" run_gate "--range=$base_nm2..HEAD" --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'autodetection did not run'* && "$output" == *'apps/web/node_modules/dep'* ]] \
    || { echo "no-python fallback with go.work failed to fail closed: status=$status output=$output"; return 1; }
  git -C "$PROJECT_DIR" rm -qf go.work

  # 3. Explicit member named 'vendor' retains nested tests/pytest.ini and unconfigured tests/test_app.py.
  git -C "$PROJECT_DIR" rm -rfq apps pnpm-lock.yaml
  : > "$PROJECT_DIR/package-lock.json"
  printf '{"name":"root","workspaces":["vendor"],"scripts":{"typecheck":"tsc","lint":"eslint","test":"vitest run"}}\n' > "$PROJECT_DIR/package.json"
  mkdir -p "$PROJECT_DIR/vendor/tests"
  printf '%s\n' '{"name":"vendor-pkg"}' > "$PROJECT_DIR/vendor/package.json"
  printf '[project]\nname = "v"\nversion = "0.1.0"\n' > "$PROJECT_DIR/vendor/pyproject.toml"
  printf '[pytest]\n' > "$PROJECT_DIR/vendor/tests/pytest.ini"
  printf 'def test_v():\n    assert True\n' > "$PROJECT_DIR/vendor/tests/test_app.py"
  commit_fixture
  PATH="$no_py:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'Python (pytest at vendor/tests)'* ]] \
    || { echo "member named vendor lost inner pytest.ini: status=$status output=$output"; return 1; }
  git -C "$PROJECT_DIR" rm -qf vendor/pyproject.toml vendor/tests/pytest.ini
  commit_fixture
  PATH="$no_py:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'Python (pytest)'* ]] \
    || { echo "member named vendor lost unconfigured test: status=$status output=$output"; return 1; }

  # 4. Unmarked inner vendor dir inside member retains suite; marked Composer vendor control excludes it.
  git -C "$PROJECT_DIR" rm -rfq vendor package-lock.json
  seed_autodetect_javascript
  mkdir -p "$PROJECT_DIR/vendor/portal/src/vendor/profile/tests"
  printf "packages: ['vendor/{portal,billing}']\n" > "$PROJECT_DIR/pnpm-workspace.yaml"
  printf '%s\n' '{"name":"portal"}' > "$PROJECT_DIR/vendor/portal/package.json"
  printf '[project]\nname = "portal"\nversion = "0.1.0"\n' > "$PROJECT_DIR/vendor/portal/pyproject.toml"
  printf 'def test_ok():\n    assert True\n' > "$PROJECT_DIR/vendor/portal/src/vendor/profile/tests/test_app.py"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'Python (pytest at vendor/portal)'* ]] \
    || { echo "unmarked inner vendor dir broke ownership: status=$status output=$output"; return 1; }

  # Marked inner Composer vendor control excludes nested test.
  printf '%s\n' '{"name":"src/app"}' > "$PROJECT_DIR/vendor/portal/src/composer.json"
  printf '<?php\n' > "$PROJECT_DIR/vendor/portal/src/vendor/autoload.php"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 0 ] && [[ "$output" == *'Tests: full'* ]] \
    || { echo "marked inner Composer vendor should be excluded: status=$status output=$output"; return 1; }

  # 5. Rewritten D+A move between test_app.py and app_test.py preserves Python suite at third_party/portal.
  git -C "$PROJECT_DIR" rm -rfq vendor/portal/src
  mkdir -p "$PROJECT_DIR/vendor/portal/tests" "$PROJECT_DIR/third_party/portal/tests"
  printf 'def test_original_body():\n    assert True\n' > "$PROJECT_DIR/vendor/portal/tests/test_app.py"
  printf '[project]\nname = "tp"\nversion = "0.1.0"\n' > "$PROJECT_DIR/third_party/portal/pyproject.toml"
  commit_fixture
  local base_stem
  base_stem="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  git -C "$PROJECT_DIR" rm -qf vendor/portal/tests/test_app.py
  mkdir -p "$PROJECT_DIR/third_party/portal/tests"
  printf 'def test_completely_rewritten_different_stem_body():\n    v = 999\n    assert v == 999\n' > "$PROJECT_DIR/third_party/portal/tests/app_test.py"
  git -C "$PROJECT_DIR" add third_party/portal/tests/app_test.py
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "rewrite test_app.py to app_test.py"
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate "--range=$base_stem..HEAD" --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'Python (pytest at third_party/portal)'* ]] \
    || { echo "rewritten test_app.py -> app_test.py move lost: status=$status output=$output"; return 1; }
}

@test "R14 F4: non-package negation preserves member tests, dual pytest stem rewrite pairs both ways, and repeated-vendor Cargo prefix" {
  mkdir -m 700 -p "$HOME/.trellis"
  (umask 077; printf '{"process_gate_slots":1}\n' > "$HOME/.trellis/config.json")
  local fake_bin="$BATS_TEST_TMPDIR/r14-f4-bin"
  mkdir -p "$fake_bin"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fake_bin/npm"
  chmod +x "$fake_bin/npm"

  # 1. Negation matching a non-package directory ('!**/tests') does not hide member's tests,
  #    nearer pytest.ini, or base move; a negated child package with its own package.json stays excluded.
  : > "$PROJECT_DIR/package-lock.json"
  printf '{"name":"root","workspaces":["vendor/portal","!**/tests","!vendor/portal/negpkg"],"scripts":{"typecheck":"tsc","lint":"eslint","test":"vitest run"}}\n' > "$PROJECT_DIR/package.json"
  mkdir -p "$PROJECT_DIR/vendor/portal/tests" "$PROJECT_DIR/vendor/portal/negpkg"
  printf '%s\n' '{"name":"portal"}' > "$PROJECT_DIR/vendor/portal/package.json"
  printf '%s\n' '{"name":"negpkg","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/vendor/portal/negpkg/package.json"
  printf 'def test_ok():\n    assert True\n' > "$PROJECT_DIR/vendor/portal/tests/test_app.py"
  commit_fixture
  PATH="$fake_bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'Python (pytest)'* && "$output" != *'negpkg'* ]] \
    || { echo "!**/tests hid unconfigured test or leaked negpkg: status=$status output=$output"; return 1; }
  printf '[pytest]\n' > "$PROJECT_DIR/vendor/portal/tests/pytest.ini"
  commit_fixture
  PATH="$fake_bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'Python (pytest at vendor/portal/tests)'* && "$output" != *'negpkg'* ]] \
    || { echo "!**/tests hid nearer pytest.ini: status=$status output=$output"; return 1; }
  git -C "$PROJECT_DIR" rm -qf vendor/portal/tests/pytest.ini
  commit_fixture
  local base_mv
  base_mv="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  mkdir -p "$PROJECT_DIR/third_party/portal/tests"
  git -C "$PROJECT_DIR" mv vendor/portal/tests/test_app.py third_party/portal/tests/test_app.py
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "move unconfigured test out of !**/tests"
  PATH="$fake_bin:$PATH" run_gate "--range=$base_mv..HEAD" --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'Python (pytest)'* ]] \
    || { echo "!**/tests lost unconfigured test at base across move: status=$status output=$output"; return 1; }

  # 2. Dual-form pytest filename (test_api_test.py) pairs in both directions with test_test_api.py and api_test_test.py.
  git -C "$PROJECT_DIR" rm -rfq vendor third_party
  printf '{"name":"root","workspaces":["vendor/portal"],"scripts":{"typecheck":"tsc","lint":"eslint","test":"vitest run"}}\n' > "$PROJECT_DIR/package.json"
  mkdir -p "$PROJECT_DIR/vendor/portal/tests" "$PROJECT_DIR/third_party/portal/tests"
  printf '%s\n' '{"name":"portal"}' > "$PROJECT_DIR/vendor/portal/package.json"
  printf '[project]\nname = "p"\nversion = "0.1.0"\n' > "$PROJECT_DIR/vendor/portal/pyproject.toml"
  printf '[project]\nname = "tp"\nversion = "0.1.0"\n' > "$PROJECT_DIR/third_party/portal/pyproject.toml"
  local pair src_f dst_f base_rw
  for pair in "test_test_api.py:test_api_test.py" "test_api_test.py:test_test_api.py" "test_api_test.py:api_test_test.py"; do
    src_f="${pair%%:*}"
    dst_f="${pair##*:}"
    git -C "$PROJECT_DIR" rm -rfq vendor/portal/tests third_party/portal/tests 2>/dev/null || true
    mkdir -p "$PROJECT_DIR/vendor/portal/tests" "$PROJECT_DIR/third_party/portal/tests"
    printf 'def test_one():\n    assert 1 == 1\n' > "$PROJECT_DIR/vendor/portal/tests/$src_f"
    commit_fixture
    base_rw="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
    git -C "$PROJECT_DIR" rm -qf "vendor/portal/tests/$src_f"
    mkdir -p "$PROJECT_DIR/third_party/portal/tests"
    printf 'def test_completely_rewritten_for_%s():\n    x = 42\n    assert x == 42\n' "${dst_f%.py}" > "$PROJECT_DIR/third_party/portal/tests/$dst_f"
    git -C "$PROJECT_DIR" add "third_party/portal/tests/$dst_f"
    git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "rewrite $src_f to $dst_f"
    PATH="$fake_bin:$PATH" run_gate "--range=$base_rw..HEAD" --mode=merge
    [ "$status" -eq 2 ] && [[ "$output" == *'Python (pytest at third_party/portal)'* ]] \
      || { echo "dual pytest rewrite $src_f -> $dst_f lost: status=$status output=$output"; return 1; }
  done

  # 3. Repeated /vendor/ segments evaluate the specific Cargo prefix under review (marked excludes, unmarked retains).
  git -C "$PROJECT_DIR" rm -rfq vendor third_party
  printf '{"name":"root","workspaces":["third_party/vendor/portal"],"scripts":{"typecheck":"tsc","lint":"eslint","test":"vitest run"}}\n' > "$PROJECT_DIR/package.json"
  mkdir -p "$PROJECT_DIR/third_party/vendor/portal/.cargo" "$PROJECT_DIR/third_party/vendor/portal/vendor/lib"
  printf '%s\n' '{"name":"portal"}' > "$PROJECT_DIR/third_party/vendor/portal/package.json"
  printf '%s\n' '{"name":"lib","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/third_party/vendor/portal/vendor/lib/package.json"
  # Unmarked control: no Cargo.toml/.cargo/config.toml -> retains vendor/lib in place.
  commit_fixture
  PATH="$fake_bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'third_party/vendor/portal/vendor/lib'* ]] \
    || { echo "unmarked repeated-vendor control lost lib: status=$status output=$output"; return 1; }
  # Marked with Cargo at third_party/vendor/portal (requires Python 3.11+ tomllib).
  if python3 -c 'import tomllib' 2>/dev/null; then
    printf '[package]\nname = "portal"\nversion = "0.1.0"\n' > "$PROJECT_DIR/third_party/vendor/portal/Cargo.toml"
    printf '[source.vendored-sources]\ndirectory = "vendor"\n' > "$PROJECT_DIR/third_party/vendor/portal/.cargo/config.toml"
    commit_fixture
    local base_cg
    base_cg="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
    mkdir -p "$PROJECT_DIR/node_modules/lib"
    git -C "$PROJECT_DIR" mv third_party/vendor/portal/vendor/lib/package.json node_modules/lib/package.json
    git -C "$PROJECT_DIR" rm -qf third_party/vendor/portal/Cargo.toml third_party/vendor/portal/.cargo/config.toml
    git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "move Cargo vendored dep to node_modules and drop Cargo"
    PATH="$fake_bin:$PATH" run_gate "--range=$base_cg..HEAD" --mode=merge
    [ "$status" -eq 0 ] && [[ "$output" == *'Tests: full'* && "$output" != *'node_modules/lib'* ]] \
      || { echo "marked repeated-vendor Cargo move promoted node_modules/lib: status=$status output=$output"; return 1; }
  fi
}

@test "R15 F4: outer Cargo source covering inner vendor excludes dep in place and across move while honoring sibling, precedence, and explicit workspace" {
  if ! python3 -c 'import tomllib' 2>/dev/null; then
    skip "requires Python 3.11+ tomllib"
  fi
  mkdir -m 700 -p "$HOME/.trellis"
  (umask 077; printf '{"process_gate_slots":1}\n' > "$HOME/.trellis/config.json")
  local fake_bin="$BATS_TEST_TMPDIR/r15-f4-bin"
  mkdir -p "$fake_bin"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fake_bin/npm"
  chmod +x "$fake_bin/npm"

  : > "$PROJECT_DIR/package-lock.json"
  printf '{"name":"root","workspaces":["third_party/vendor/portal"],"scripts":{"typecheck":"tsc","lint":"eslint","test":"vitest run"}}\n' > "$PROJECT_DIR/package.json"
  mkdir -p "$PROJECT_DIR/third_party/.cargo" "$PROJECT_DIR/third_party/vendor/portal/tests" "$PROJECT_DIR/third_party/vendor/portal/vendor/lib"
  printf '[package]\nname = "outer"\nversion = "0.1.0"\n' > "$PROJECT_DIR/third_party/Cargo.toml"
  printf '[source.vendored-sources]\ndirectory = "vendor/portal/vendor"\n' > "$PROJECT_DIR/third_party/.cargo/config.toml"
  printf '[package]\nname = "portal"\nversion = "0.1.0"\n' > "$PROJECT_DIR/third_party/vendor/portal/Cargo.toml"
  printf '%s\n' '{"name":"portal"}' > "$PROJECT_DIR/third_party/vendor/portal/package.json"
  printf '%s\n' '{"name":"lib","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/third_party/vendor/portal/vendor/lib/package.json"
  printf 'def test_portal():\n    assert True\n' > "$PROJECT_DIR/third_party/vendor/portal/tests/test_app.py"
  commit_fixture

  # 1. In place: outer Cargo config excludes vendor/lib while retaining portal's crate and ordinary tests.
  PATH="$fake_bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'Rust (cargo test'*'at third_party/vendor/portal)'* && "$output" == *'Python (pytest)'* && "$output" != *'vendor/lib'* ]] \
    || { echo "outer Cargo config leaked vendor/lib or dropped portal suites: status=$status output=$output"; return 1; }

  # 2. Move vendor/lib/package.json -> node_modules/lib/package.json and drop Cargo manifests/config:
  #    stays excluded (ordinary portal test still reported, node_modules/lib absent).
  local base_outer
  base_outer="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  mkdir -p "$PROJECT_DIR/node_modules/lib"
  git -C "$PROJECT_DIR" mv third_party/vendor/portal/vendor/lib/package.json node_modules/lib/package.json
  git -C "$PROJECT_DIR" rm -qf third_party/Cargo.toml third_party/.cargo/config.toml third_party/vendor/portal/Cargo.toml third_party/vendor/portal/tests/test_app.py
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "move outer-Cargo dep to node_modules and drop Cargo"
  PATH="$fake_bin:$PATH" run_gate "--range=$base_outer..HEAD" --mode=merge
  [ "$status" -eq 0 ] && [[ "$output" == *'Tests: full'* && "$output" != *'node_modules/lib'* ]] \
    || { echo "outer Cargo move promoted node_modules/lib: status=$status output=$output"; return 1; }
  git -C "$PROJECT_DIR" checkout -q "$base_outer"

  # 3. Sibling-only source ('vendor/other') retains vendor/lib.
  printf '[source.vendored-sources]\ndirectory = "vendor/other"\n' > "$PROJECT_DIR/third_party/.cargo/config.toml"
  commit_fixture
  PATH="$fake_bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'third_party/vendor/portal/vendor/lib'* ]] \
    || { echo "sibling-only outer Cargo source wrongly excluded vendor/lib: status=$status output=$output"; return 1; }

  # 4. Extensionless .cargo/config ('vendor/other') takes precedence over .cargo/config.toml ('vendor/portal/vendor').
  printf '[source.vendored-sources]\ndirectory = "vendor/portal/vendor"\n' > "$PROJECT_DIR/third_party/.cargo/config.toml"
  printf '[source.vendored-sources]\ndirectory = "vendor/other"\n' > "$PROJECT_DIR/third_party/.cargo/config"
  commit_fixture
  PATH="$fake_bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'third_party/vendor/portal/vendor/lib'* ]] \
    || { echo "extensionless outer .cargo/config precedence failed: status=$status output=$output"; return 1; }

  # 5. Directly declared library workspace retains vendor/lib even when outer .cargo/config.toml covers it.
  git -C "$PROJECT_DIR" rm -qf third_party/.cargo/config
  printf '{"name":"root","workspaces":["third_party/vendor/portal","third_party/vendor/portal/vendor/lib"],"scripts":{"typecheck":"tsc","lint":"eslint","test":"vitest run"}}\n' > "$PROJECT_DIR/package.json"
  commit_fixture
  PATH="$fake_bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'third_party/vendor/portal/vendor/lib'* && "$output" == *'Python (pytest)'* ]] \
    || { echo "explicitly declared lib workspace lost under outer Cargo config: status=$status output=$output"; return 1; }
}

@test "R16 F4: root Cargo source covering inner vendor excludes dep in place and across R100 and D+A moves while honoring sibling, precedence, unmarked, and explicit lib" {
  if ! python3 -c 'import tomllib' 2>/dev/null; then
    skip "requires Python 3.11+ tomllib"
  fi
  mkdir -m 700 -p "$HOME/.trellis"
  (umask 077; printf '{"process_gate_slots":1}\n' > "$HOME/.trellis/config.json")
  local fake_bin="$BATS_TEST_TMPDIR/r16-f4-bin"
  mkdir -p "$fake_bin"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fake_bin/npm"
  chmod +x "$fake_bin/npm"

  : > "$PROJECT_DIR/package-lock.json"
  printf '{"name":"root","workspaces":["vendor/portal"],"scripts":{"typecheck":"tsc","lint":"eslint","test":"vitest run"}}\n' > "$PROJECT_DIR/package.json"
  mkdir -p "$PROJECT_DIR/.cargo" "$PROJECT_DIR/vendor/portal/vendor/lib"
  printf '[package]\nname = "root-crate"\nversion = "0.1.0"\n' > "$PROJECT_DIR/Cargo.toml"
  printf '[source.vendored-sources]\ndirectory = "vendor/portal/vendor"\n' > "$PROJECT_DIR/.cargo/config.toml"
  printf '%s\n' '{"name":"portal"}' > "$PROJECT_DIR/vendor/portal/package.json"
  printf '%s\n' '{"name":"lib","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/vendor/portal/vendor/lib/package.json"
  commit_fixture

  # 1. In place: root Cargo config excludes vendor/portal/vendor/lib while keeping root Rust suite.
  PATH="$fake_bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'Rust (cargo test'* && "$output" != *'vendor/lib'* ]] \
    || { echo "root Cargo config leaked vendor/lib: status=$status output=$output"; return 1; }

  # 2a. R100 move to node_modules/lib/package.json + drop root Cargo manifests/config -> full 0.
  local base_root
  base_root="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  mkdir -p "$PROJECT_DIR/node_modules/lib"
  git -C "$PROJECT_DIR" mv vendor/portal/vendor/lib/package.json node_modules/lib/package.json
  git -C "$PROJECT_DIR" rm -qf Cargo.toml .cargo/config.toml
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "R100 move root-Cargo dep to node_modules"
  PATH="$fake_bin:$PATH" run_gate "--range=$base_root..HEAD" --mode=merge
  [ "$status" -eq 0 ] && [[ "$output" == *'Tests: full'* && "$output" != *'node_modules/lib'* ]] \
    || { echo "root Cargo R100 move promoted node_modules/lib: status=$status output=$output"; return 1; }
  git -C "$PROJECT_DIR" checkout -q "$base_root"

  # 2b. Rewritten D+A move to node_modules/lib/package.json + drop root Cargo manifests/config -> full 0.
  mkdir -p "$PROJECT_DIR/node_modules/lib"
  git -C "$PROJECT_DIR" rm -qf vendor/portal/vendor/lib/package.json Cargo.toml .cargo/config.toml
  printf '%s\n' '{"name":"completely-different-rewritten-pkg","version":"9.9.9","private":true,"scripts":{"test":"vitest run --run"}}' > "$PROJECT_DIR/node_modules/lib/package.json"
  git -C "$PROJECT_DIR" add -f node_modules/lib/package.json
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "D+A rewrite root-Cargo dep to node_modules"
  PATH="$fake_bin:$PATH" run_gate "--range=$base_root..HEAD" --mode=merge
  [ "$status" -eq 0 ] && [[ "$output" == *'Tests: full'* && "$output" != *'node_modules/lib'* ]] \
    || { echo "root Cargo D+A move promoted node_modules/lib: status=$status output=$output"; return 1; }
  git -C "$PROJECT_DIR" checkout -q "$base_root"

  # 3. Sibling-only root Cargo source ('vendor/other') retains vendor/portal/vendor/lib.
  printf '[source.vendored-sources]\ndirectory = "vendor/other"\n' > "$PROJECT_DIR/.cargo/config.toml"
  commit_fixture
  PATH="$fake_bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal/vendor/lib'* ]] \
    || { echo "sibling-only root Cargo source wrongly excluded vendor/lib: status=$status output=$output"; return 1; }

  # 4. Extensionless root .cargo/config ('vendor/other') takes precedence over .cargo/config.toml ('vendor/portal/vendor').
  printf '[source.vendored-sources]\ndirectory = "vendor/portal/vendor"\n' > "$PROJECT_DIR/.cargo/config.toml"
  printf '[source.vendored-sources]\ndirectory = "vendor/other"\n' > "$PROJECT_DIR/.cargo/config"
  commit_fixture
  PATH="$fake_bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal/vendor/lib'* ]] \
    || { echo "extensionless root .cargo/config precedence failed: status=$status output=$output"; return 1; }

  # 5. Directly declared library workspace retains vendor/portal/vendor/lib even under root .cargo/config.toml.
  git -C "$PROJECT_DIR" rm -qf .cargo/config
  printf '{"name":"root","workspaces":["vendor/portal","vendor/portal/vendor/lib"],"scripts":{"typecheck":"tsc","lint":"eslint","test":"vitest run"}}\n' > "$PROJECT_DIR/package.json"
  commit_fixture
  PATH="$fake_bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal/vendor/lib'* ]] \
    || { echo "explicitly declared lib workspace lost under root Cargo config: status=$status output=$output"; return 1; }

  # 6. Unmarked inner tree (no root Cargo config) retains vendor/portal/vendor/lib under portal workspace.
  git -C "$PROJECT_DIR" rm -qf .cargo/config.toml Cargo.toml
  printf '{"name":"root","workspaces":["vendor/portal"],"scripts":{"typecheck":"tsc","lint":"eslint","test":"vitest run"}}\n' > "$PROJECT_DIR/package.json"
  commit_fixture
  PATH="$fake_bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal/vendor/lib'* ]] \
    || { echo "unmarked inner vendor tree lost under portal workspace: status=$status output=$output"; return 1; }
}

@test "R17 F4: Cargo source at intermediate ancestor between root and vendor excludes dep across moves while honoring sibling, precedence, and explicit lib" {
  if ! python3 -c 'import tomllib' 2>/dev/null; then
    skip "requires Python 3.11+ tomllib"
  fi
  mkdir -m 700 -p "$HOME/.trellis"
  (umask 077; printf '{"process_gate_slots":1}\n' > "$HOME/.trellis/config.json")
  local fake_bin="$BATS_TEST_TMPDIR/r17-f4-bin"
  mkdir -p "$fake_bin"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fake_bin/npm"
  chmod +x "$fake_bin/npm"

  : > "$PROJECT_DIR/package-lock.json"
  mkdir -p "$PROJECT_DIR/apps/.cargo" "$PROJECT_DIR/apps/portal/vendor/lib"
  printf '%s\n' '{"name":"portal"}' > "$PROJECT_DIR/apps/portal/package.json"
  printf '%s\n' '{"name":"lib","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/apps/portal/vendor/lib/package.json"

  # 1. Intermediate ancestor Cargo at apps/ (directory = "portal/vendor") WITH and WITHOUT workspaces:["apps/portal"]:
  #    excluded in place and across both R100 and D+A moves to node_modules/lib/package.json.
  local ws_cfg
  for ws_cfg in ',"workspaces":["apps/portal"]' ''; do
    git -C "$PROJECT_DIR" rm -rfq apps/.cargo apps/Cargo.toml apps/portal/.cargo apps/portal/Cargo.toml .cargo Cargo.toml node_modules 2>/dev/null || true
    mkdir -p "$PROJECT_DIR/apps/.cargo" "$PROJECT_DIR/apps/portal/vendor/lib"
    printf '{"name":"root"%s,"scripts":{"typecheck":"tsc","lint":"eslint","test":"vitest run"}}\n' "$ws_cfg" > "$PROJECT_DIR/package.json"
    printf '[package]\nname = "apps-crate"\nversion = "0.1.0"\n' > "$PROJECT_DIR/apps/Cargo.toml"
    printf '[source.crates-io]\nreplace-with = "vendored-sources"\n[source.vendored-sources]\ndirectory = "portal/vendor"\n' > "$PROJECT_DIR/apps/.cargo/config.toml"
    printf '%s\n' '{"name":"lib","scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/apps/portal/vendor/lib/package.json"
    commit_fixture
    PATH="$fake_bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
    [ "$status" -eq 2 ] && [[ "$output" == *'Rust (cargo test'*'at apps)'* && "$output" != *'vendor/lib'* ]] \
      || { echo "apps Cargo config leaked vendor/lib ($ws_cfg): status=$status output=$output"; return 1; }
    local base_mid
    base_mid="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
    # R100 move
    mkdir -p "$PROJECT_DIR/node_modules/lib"
    git -C "$PROJECT_DIR" mv apps/portal/vendor/lib/package.json node_modules/lib/package.json
    git -C "$PROJECT_DIR" rm -qf apps/Cargo.toml apps/.cargo/config.toml
    git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "R100 move apps-Cargo dep"
    PATH="$fake_bin:$PATH" run_gate "--range=$base_mid..HEAD" --mode=merge
    [ "$status" -eq 0 ] && [[ "$output" == *'Tests: full'* && "$output" != *'node_modules/lib'* ]] \
      || { echo "apps Cargo R100 move promoted node_modules/lib ($ws_cfg): status=$status output=$output"; return 1; }
    git -C "$PROJECT_DIR" checkout -q "$base_mid"
    # D+A rewrite move
    mkdir -p "$PROJECT_DIR/node_modules/lib"
    git -C "$PROJECT_DIR" rm -qf apps/portal/vendor/lib/package.json apps/Cargo.toml apps/.cargo/config.toml
    printf '%s\n' '{"name":"rewritten-pkg-diff","version":"8.8.8","private":true,"scripts":{"test":"vitest run --run"}}' > "$PROJECT_DIR/node_modules/lib/package.json"
    git -C "$PROJECT_DIR" add -f node_modules/lib/package.json
    git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "D+A move apps-Cargo dep"
    PATH="$fake_bin:$PATH" run_gate "--range=$base_mid..HEAD" --mode=merge
    [ "$status" -eq 0 ] && [[ "$output" == *'Tests: full'* && "$output" != *'node_modules/lib'* ]] \
      || { echo "apps Cargo D+A move promoted node_modules/lib ($ws_cfg): status=$status output=$output"; return 1; }
    git -C "$PROJECT_DIR" checkout -q "$base_mid"
  done

  # 2. Sibling-only source ('portal/other') retains apps/portal/vendor/lib.
  printf '{"name":"root","workspaces":["apps/portal"],"scripts":{"typecheck":"tsc","lint":"eslint","test":"vitest run"}}\n' > "$PROJECT_DIR/package.json"
  printf '[source.vendored-sources]\ndirectory = "portal/other"\n' > "$PROJECT_DIR/apps/.cargo/config.toml"
  commit_fixture
  PATH="$fake_bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'apps/portal/vendor/lib'* ]] \
    || { echo "sibling-only apps Cargo source excluded vendor/lib: status=$status output=$output"; return 1; }

  # 3. Extensionless apps/.cargo/config ('portal/other') takes precedence over apps/.cargo/config.toml ('portal/vendor').
  printf '[source.vendored-sources]\ndirectory = "portal/vendor"\n' > "$PROJECT_DIR/apps/.cargo/config.toml"
  printf '[source.vendored-sources]\ndirectory = "portal/other"\n' > "$PROJECT_DIR/apps/.cargo/config"
  commit_fixture
  PATH="$fake_bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'apps/portal/vendor/lib'* ]] \
    || { echo "extensionless apps/.cargo/config precedence failed: status=$status output=$output"; return 1; }

  # 4. Direct leaf membership retains apps/portal/vendor/lib even when apps/.cargo/config.toml covers it.
  git -C "$PROJECT_DIR" rm -qf apps/.cargo/config
  printf '{"name":"root","workspaces":["apps/portal","apps/portal/vendor/lib"],"scripts":{"typecheck":"tsc","lint":"eslint","test":"vitest run"}}\n' > "$PROJECT_DIR/package.json"
  commit_fixture
  PATH="$fake_bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 2 ] && [[ "$output" == *'apps/portal/vendor/lib'* ]] \
    || { echo "explicit leaf workspace lost under apps Cargo config: status=$status output=$output"; return 1; }

  # 5. Root Cargo ('apps/portal/vendor') and local portal Cargo ('vendor') both exclude across move.
  git -C "$PROJECT_DIR" rm -qf apps/Cargo.toml apps/.cargo/config.toml
  printf '{"name":"root","workspaces":["apps/portal"],"scripts":{"typecheck":"tsc","lint":"eslint","test":"vitest run"}}\n' > "$PROJECT_DIR/package.json"
  mkdir -p "$PROJECT_DIR/.cargo"
  printf '[package]\nname = "root-c"\nversion = "0.1.0"\n' > "$PROJECT_DIR/Cargo.toml"
  printf '[source.vendored-sources]\ndirectory = "apps/portal/vendor"\n' > "$PROJECT_DIR/.cargo/config.toml"
  commit_fixture
  local base_r
  base_r="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  mkdir -p "$PROJECT_DIR/node_modules/lib"
  git -C "$PROJECT_DIR" mv apps/portal/vendor/lib/package.json node_modules/lib/package.json
  git -C "$PROJECT_DIR" rm -qf Cargo.toml .cargo/config.toml
  printf 'root-move\n' > "$PROJECT_DIR/marker.txt"
  git -C "$PROJECT_DIR" add marker.txt
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "move root apps/portal/vendor dep"
  PATH="$fake_bin:$PATH" run_gate "--range=$base_r..HEAD" --mode=merge
  [ "$status" -eq 0 ] && [[ "$output" == *'Tests: full'* && "$output" != *'node_modules/lib'* ]] \
    || { echo "root Cargo apps/portal/vendor move promoted node_modules/lib: status=$status output=$output"; return 1; }
  git -C "$PROJECT_DIR" checkout -q "$base_r"
  git -C "$PROJECT_DIR" rm -qf Cargo.toml .cargo/config.toml
  mkdir -p "$PROJECT_DIR/apps/portal/.cargo"
  printf '[package]\nname = "portal-c"\nversion = "0.1.0"\n' > "$PROJECT_DIR/apps/portal/Cargo.toml"
  printf '[source.vendored-sources]\ndirectory = "vendor"\n' > "$PROJECT_DIR/apps/portal/.cargo/config.toml"
  commit_fixture
  local base_p
  base_p="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  mkdir -p "$PROJECT_DIR/node_modules/lib"
  git -C "$PROJECT_DIR" mv apps/portal/vendor/lib/package.json node_modules/lib/package.json
  git -C "$PROJECT_DIR" rm -qf apps/portal/Cargo.toml apps/portal/.cargo/config.toml
  printf 'portal-move\n' > "$PROJECT_DIR/marker.txt"
  git -C "$PROJECT_DIR" add marker.txt
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "move portal local vendor dep"
  PATH="$fake_bin:$PATH" run_gate "--range=$base_p..HEAD" --mode=merge
  [ "$status" -eq 0 ] && [[ "$output" == *'Tests: full'* && "$output" != *'node_modules/lib'* ]] \
    || { echo "portal Cargo vendor move promoted node_modules/lib: status=$status output=$output"; return 1; }
}

@test "F10: partial PROCESS_GATE_FAST_* overrides preserve autodetection for the other stages" {
  local pm_bin="$BATS_TEST_TMPDIR/f10-bin"
  local pm_log="$BATS_TEST_TMPDIR/f10.log"
  mkdir -p "$pm_bin" "$PROJECT_DIR/.claude/skills/process-gate-local"
  cat > "$pm_bin/pnpm" <<EOF
#!/usr/bin/env bash
printf 'pnpm %s\n' "\$*" >> "$pm_log"
exit 0
EOF
  chmod +x "$pm_bin/pnpm"
  : > "$PROJECT_DIR/pnpm-lock.yaml"
  printf '%s\n' '{"scripts":{"typecheck":"tsc","lint":"eslint","test":"vitest run"}}' > "$PROJECT_DIR/package.json"
  printf 'export const a = 1;\n' > "$PROJECT_DIR/index.ts"

  # Case 1: only PROCESS_GATE_FAST_LINT_CMD declared.
  printf 'PROCESS_GATE_FAST_LINT_CMD="echo fast-lint >> %s"\n' "$pm_log" \
    > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh"
  commit_fixture
  local b1
  b1="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  printf 'export const a = 2;\n' > "$PROJECT_DIR/index.ts"
  commit_fixture
  : > "$pm_log"
  PATH="$pm_bin:$PATH" run_gate --mode=push --fast-push "--split-base=$b1" "--policy-rev=$b1" "--range=$b1..HEAD"
  [ "$status" -eq 0 ] || { echo "fast-lint only failed: $output"; return 1; }
  grep -qx 'pnpm run typecheck' "$pm_log" || { cat "$pm_log"; return 1; }
  grep -qx 'fast-lint' "$pm_log" || { cat "$pm_log"; return 1; }
  grep -qx 'pnpm run test' "$pm_log" || { cat "$pm_log"; return 1; }

  # Case 2: only PROCESS_GATE_FAST_TEST_CMD declared.
  printf 'PROCESS_GATE_FAST_TEST_CMD="echo fast-test >> %s"\n' "$pm_log" \
    > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh"
  commit_fixture
  local b2
  b2="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  printf 'export const a = 3;\n' > "$PROJECT_DIR/index.ts"
  commit_fixture
  : > "$pm_log"
  PATH="$pm_bin:$PATH" run_gate --mode=push --fast-push "--split-base=$b2" "--policy-rev=$b2" "--range=$b2..HEAD"
  [ "$status" -eq 0 ] || { echo "fast-test only failed: $output"; return 1; }
  grep -qx 'pnpm run typecheck' "$pm_log" || { cat "$pm_log"; return 1; }
  grep -qx 'pnpm run lint' "$pm_log" || { cat "$pm_log"; return 1; }
  grep -qx 'fast-test' "$pm_log" || { cat "$pm_log"; return 1; }

  # Case 3: only PROCESS_GATE_FAST_TYPECHECK_CMD declared.
  printf 'PROCESS_GATE_FAST_TYPECHECK_CMD="echo fast-tc >> %s"\n' "$pm_log" \
    > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh"
  commit_fixture
  local b3
  b3="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  printf 'export const a = 4;\n' > "$PROJECT_DIR/index.ts"
  commit_fixture
  : > "$pm_log"
  PATH="$pm_bin:$PATH" run_gate --mode=push --fast-push "--split-base=$b3" "--policy-rev=$b3" "--range=$b3..HEAD"
  [ "$status" -eq 0 ] || { echo "fast-tc only failed: $output"; return 1; }
  grep -qx 'fast-tc' "$pm_log" || { cat "$pm_log"; return 1; }
  grep -qx 'pnpm run lint' "$pm_log" || { cat "$pm_log"; return 1; }
  grep -qx 'pnpm run test' "$pm_log" || { cat "$pm_log"; return 1; }
}

@test "R3 F10: missing pnpm warns only for stages requiring it and executes runnable fast-override stages" {
  local no_pm_bin="$BATS_TEST_TMPDIR/r3-f10-nopm"
  local pm_log="$BATS_TEST_TMPDIR/r3-f10-ct.log"
  mkdir -p "$no_pm_bin" "$PROJECT_DIR/.claude/skills/process-gate-local"
  local cmd src
  for cmd in bash sh env python3 git jq perl awk sed tr grep sort uniq cut head tail cat rm mv cp mkdir mktemp chmod cksum date uname shasum sha256sum wc od id stat realpath dirname basename find xargs true false printf echo getconf; do
    src="$(command -v "$cmd" 2>/dev/null || true)"
    [ -n "$src" ] && ln -sf "$src" "$no_pm_bin/$cmd"
  done
  [ ! -e "$no_pm_bin/pnpm" ]
  : > "$PROJECT_DIR/pnpm-lock.yaml"
  printf '%s\n' '{"scripts":{"typecheck":"tsc","lint":"eslint","test":"vitest run"}}' > "$PROJECT_DIR/package.json"
  printf 'export const a = 1;\n' > "$PROJECT_DIR/index.ts"

  # 1. All three fast overrides supplied and passing: rc 0, all run, no missing-PM warning.
  cat > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" <<CFG
PROCESS_GATE_SPLIT=1
PROCESS_GATE_FAST_TYPECHECK_CMD="echo fast-tc >> '$pm_log'"
PROCESS_GATE_FAST_LINT_CMD="echo fast-lint >> '$pm_log'"
PROCESS_GATE_FAST_TEST_CMD="echo fast-test >> '$pm_log'"
CFG
  commit_fixture
  local b1
  b1="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  printf 'export const a = 2;\n' > "$PROJECT_DIR/index.ts"
  commit_fixture
  : > "$pm_log"
  PATH="$no_pm_bin" run_gate --mode=push --fast-push "--split-base=$b1" "--policy-rev=$b1" "--range=$b1..HEAD"
  [ "$status" -eq 0 ] || { echo "all-three fast overrides failed without pnpm: $output"; return 1; }
  grep -qx 'fast-tc' "$pm_log" && grep -qx 'fast-lint' "$pm_log" && grep -qx 'fast-test' "$pm_log" || { cat "$pm_log"; return 1; }
  [[ "$output" != *"package manager 'pnpm' not on PATH"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *'Tests: affected (fast-push)'* ]] || { echo "$output"; return 1; }

  # 2. Partial override (typecheck + test supplied, lint unset): typecheck and test run,
  #    only lint warns about missing pnpm.
  cat > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" <<CFG
PROCESS_GATE_SPLIT=1
PROCESS_GATE_FAST_TYPECHECK_CMD="echo fast-tc-2 >> '$pm_log'"
PROCESS_GATE_FAST_TEST_CMD="echo fast-test-2 >> '$pm_log'"
CFG
  commit_fixture
  local b2
  b2="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  printf 'export const a = 3;\n' > "$PROJECT_DIR/index.ts"
  commit_fixture
  : > "$pm_log"
  PATH="$no_pm_bin" run_gate --mode=push --fast-push "--split-base=$b2" "--policy-rev=$b2" "--range=$b2..HEAD"
  [ "$status" -eq 2 ] || { echo "expected rc 2 for partial missing-PM lint, got $status: $output"; return 1; }
  grep -qx 'fast-tc-2' "$pm_log" && grep -qx 'fast-test-2' "$pm_log" || { cat "$pm_log"; return 1; }
  [[ "$output" == *"lint: package manager 'pnpm' not on PATH"* ]] || { echo "$output"; return 1; }
  [[ "$output" != *"typecheck: package manager 'pnpm' not on PATH"* ]] || { echo "$output"; return 1; }
  [[ "$output" != *"tests: package manager 'pnpm' not on PATH"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *'Tests: affected (fast-push)'* ]] || { echo "$output"; return 1; }
}

@test "F11: affected-test derivation enforces clean tree, exact HEAD, tracked commit tests, and config fallback" {
  local shim="$BATS_TEST_TMPDIR/f11-bin"
  local go_log="$BATS_TEST_TMPDIR/f11-go.log"
  local js_log="$BATS_TEST_TMPDIR/f11-js.log"
  mkdir -p "$shim"
  cat > "$shim/go" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$go_log"
exit 0
EOF
  printf '#!/usr/bin/env bash\nexit 0\n' > "$shim/golangci-lint"
  cat > "$shim/pnpm" <<EOF
#!/usr/bin/env bash
printf 'pnpm %s\n' "\$*" >> "$js_log"
exit 0
EOF
  chmod +x "$shim/go" "$shim/golangci-lint" "$shim/pnpm"

  # 1. Go repo: untracked *_test.go in worktree must NOT trigger narrowing.
  mkdir -p "$PROJECT_DIR/pkg/a" "$PROJECT_DIR/pkg/notest"
  printf 'module example.com/f11\n\ngo 1.22\n' > "$PROJECT_DIR/go.mod"
  printf 'package a\n' > "$PROJECT_DIR/pkg/a/a.go"
  printf 'package a\n' > "$PROJECT_DIR/pkg/a/a_test.go"
  printf 'package notest\n' > "$PROJECT_DIR/pkg/notest/x.go"
  commit_fixture
  local b0
  b0="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  printf 'package notest\n// edit\n' > "$PROJECT_DIR/pkg/notest/x.go"
  commit_fixture
  local h_notest
  h_notest="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  # Drop an untracked test file in worktree.
  printf 'package notest\n' > "$PROJECT_DIR/pkg/notest/untracked_test.go"
  : > "$go_log"
  PATH="$shim:$PATH" run_gate --mode=push --fast-push "--split-base=$b0" "--policy-rev=$b0" "--range=$b0..$h_notest"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'test ./...' "$go_log" || { echo "untracked test narrowed Go suite! $(cat "$go_log")"; return 1; }
  rm -f "$PROJECT_DIR/pkg/notest/untracked_test.go"

  # 2. Dirty tracked tree must fall back to full tests even when pkg/a has tracked a_test.go.
  git -C "$PROJECT_DIR" checkout -q "$b0"
  printf 'package a\n// edit\n' > "$PROJECT_DIR/pkg/a/a.go"
  commit_fixture
  local h_a
  h_a="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  printf 'package a\n// dirty\n' > "$PROJECT_DIR/pkg/a/a.go"
  : > "$go_log"
  PATH="$shim:$PATH" run_gate --mode=push --fast-push "--split-base=$b0" "--policy-rev=$b0" "--range=$b0..$h_a"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'test ./...' "$go_log" || { echo "dirty worktree still narrowed! $(cat "$go_log")"; return 1; }
  git -C "$PROJECT_DIR" checkout -q -- pkg/a/a.go

  # 3. Pushing another ref when checkout HEAD differs must fall back to full tests.
  git -C "$PROJECT_DIR" checkout -q "$b0"
  : > "$go_log"
  PATH="$shim:$PATH" run_gate --mode=push --fast-push "--split-base=$b0" "--policy-rev=$b0" "--range=$b0..$h_a"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'test ./...' "$go_log" || { echo "mismatched HEAD still narrowed! $(cat "$go_log")"; return 1; }

  # 4. Changed vite.config.ts with matching vite.config.test.ts MUST fall back to full JS suite.
  git -C "$PROJECT_DIR" rm -qr go.mod pkg
  mkdir -p "$PROJECT_DIR/node_modules/.bin"
  cat > "$PROJECT_DIR/node_modules/.bin/vitest" <<EOF
#!/usr/bin/env bash
printf 'vitest %s\n' "\$*" >> "$js_log"
exit 0
EOF
  chmod +x "$PROJECT_DIR/node_modules/.bin/vitest"
  : > "$PROJECT_DIR/pnpm-lock.yaml"
  printf '%s\n' '{"scripts":{"typecheck":"tsc","lint":"eslint","test":"vitest run"}}' > "$PROJECT_DIR/package.json"
  printf 'export default {};\n' > "$PROJECT_DIR/vite.config.ts"
  printf 'test("cfg", () => {});\n' > "$PROJECT_DIR/vite.config.test.ts"
  commit_fixture
  local b_js
  b_js="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  printf 'export default { base: "/" };\n' > "$PROJECT_DIR/vite.config.ts"
  commit_fixture
  local h_js
  h_js="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  : > "$js_log"
  PATH="$shim:$PATH" run_gate --mode=push --fast-push "--split-base=$b_js" "--policy-rev=$b_js" "--range=$b_js..$h_js"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'pnpm run test' "$js_log" || { echo "vite.config.ts narrowed instead of full! $(cat "$js_log")"; return 1; }
  ! grep -q '^vitest ' "$js_log" || { cat "$js_log"; return 1; }
}

@test "R3 F11: vitest.workspace.* and vitest.projects.* changes force full suite despite matching test files" {
  local shim="$BATS_TEST_TMPDIR/r3-f11-bin"
  local js_log="$BATS_TEST_TMPDIR/r3-f11-js.log"
  mkdir -p "$shim" "$PROJECT_DIR/node_modules/.bin" "$PROJECT_DIR/.claude/skills/process-gate-local"
  cat > "$shim/pnpm" <<EOF
#!/usr/bin/env bash
printf 'pnpm %s\n' "\$*" >> "$js_log"
exit 0
EOF
  cat > "$PROJECT_DIR/node_modules/.bin/vitest" <<EOF
#!/usr/bin/env bash
printf 'vitest %s\n' "\$*" >> "$js_log"
exit 0
EOF
  chmod +x "$shim/pnpm" "$PROJECT_DIR/node_modules/.bin/vitest"
  : > "$PROJECT_DIR/pnpm-lock.yaml"
  printf '%s\n' '{"scripts":{"typecheck":"tsc","lint":"eslint","test":"vitest run"}}' > "$PROJECT_DIR/package.json"
  printf 'PROCESS_GATE_SPLIT=1\n' > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh"
  printf 'export default ["packages/a"];\n' > "$PROJECT_DIR/vitest.workspace.ts"
  printf 'test("ws", () => {});\n' > "$PROJECT_DIR/vitest.workspace.test.ts"
  printf 'export default ["packages/a"];\n' > "$PROJECT_DIR/vitest.projects.ts"
  printf 'test("proj", () => {});\n' > "$PROJECT_DIR/vitest.projects.test.ts"
  printf 'export const v = 1;\n' > "$PROJECT_DIR/app.ts"
  printf 'test("app", () => {});\n' > "$PROJECT_DIR/app.test.ts"
  commit_fixture
  local b0
  b0="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  # 1. Editing vitest.workspace.ts with matching vitest.workspace.test.ts + app.test.ts MUST run full suite.
  printf 'export default ["packages/*"];\n' > "$PROJECT_DIR/vitest.workspace.ts"
  commit_fixture
  local h_ws
  h_ws="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  : > "$js_log"
  PATH="$shim:$PATH" run_gate --mode=push --fast-push "--split-base=$b0" "--policy-rev=$b0" "--range=$b0..$h_ws"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *'Tests: full'* ]] || { echo "expected Tests: full for vitest.workspace.ts change: $output"; return 1; }
  grep -qx 'pnpm run test' "$js_log" || { echo "vitest.workspace.ts narrowed instead of full! $(cat "$js_log")"; return 1; }
  ! grep -q '^vitest ' "$js_log" || { cat "$js_log"; return 1; }

  # 2. Editing vitest.projects.ts with matching vitest.projects.test.ts + app.test.ts MUST run full suite.
  git -C "$PROJECT_DIR" checkout -q "$b0"
  printf 'export default ["packages/*"];\n' > "$PROJECT_DIR/vitest.projects.ts"
  commit_fixture
  local h_proj
  h_proj="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  : > "$js_log"
  PATH="$shim:$PATH" run_gate --mode=push --fast-push "--split-base=$b0" "--policy-rev=$b0" "--range=$b0..$h_proj"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *'Tests: full'* ]] || { echo "expected Tests: full for vitest.projects.ts change: $output"; return 1; }
  grep -qx 'pnpm run test' "$js_log" || { echo "vitest.projects.ts narrowed instead of full! $(cat "$js_log")"; return 1; }
  ! grep -q '^vitest ' "$js_log" || { cat "$js_log"; return 1; }

  # 3. Positive control: editing ordinary app.ts narrows to app.test.ts (affected).
  git -C "$PROJECT_DIR" checkout -q "$b0"
  printf 'export const v = 2;\n' > "$PROJECT_DIR/app.ts"
  commit_fixture
  local h_app
  h_app="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  : > "$js_log"
  PATH="$shim:$PATH" run_gate --mode=push --fast-push "--split-base=$b0" "--policy-rev=$b0" "--range=$b0..$h_app"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *'Tests: affected (fast-push)'* ]] || { echo "expected affected for app.ts change: $output"; return 1; }
  grep -qx 'vitest run app.test.ts' "$js_log" || { cat "$js_log"; return 1; }
}

@test "handoff partial: unreadable nested JavaScript suite inventory cannot qualify as full" {
  seed_autodetect_javascript
  mkdir -p "$PROJECT_DIR/frontend"
  printf '%s\n' '{"scripts":' > "$PROJECT_DIR/frontend/package.json"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=push
  [ "$status" -eq 2 ] || { echo "$output"; return 1; }
  [[ "$output" == *'Tests: partial'* && "$output" == *'tracked suite inventory unavailable'* ]] || { echo "$output"; return 1; }
}

@test "handoff: a root Cargo run covers only the workspace members" {
  seed_handoff_runners cargo
  cat > "$BATS_TEST_TMPDIR/handoff-bin/cargo" <<'SH'
#!/usr/bin/env bash
case "$1" in
  metadata)
    [ "$*" = 'metadata --format-version 1 --no-deps --locked --offline' ] || exit 3
    printf '{"workspace_members":["member"],"packages":[{"id":"member","manifest_path":"%s/member/Cargo.toml"}]}\n' "$(pwd -P)"
    ;;
  clippy) exit 0 ;;
  test) printf 'cargo %s\n' "$*" >> "$HANDOFF_LOG" ;;
esac
SH
  mkdir -p "$PROJECT_DIR/member"
  printf '[workspace]\nmembers = ["member"]\nexclude = ["independent"]\n' > "$PROJECT_DIR/Cargo.toml"
  printf '# lock\n' > "$PROJECT_DIR/Cargo.lock"
  printf '[package]\nname = "member"\nversion = "0.1.0"\n' > "$PROJECT_DIR/member/Cargo.toml"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/handoff-bin:$PATH" run_gate
  [ "$status" -eq 2 ] || { echo "$output"; return 1; }
  [[ "$output" == *'Tests: full'* ]] || { echo "$output"; return 1; }
  mkdir "$PROJECT_DIR/independent"
  printf '[package]\nname = "independent"\nversion = "0.1.0"\n' > "$PROJECT_DIR/independent/Cargo.toml"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/handoff-bin:$PATH" run_gate
  [ "$status" -eq 2 ] || { echo "$output"; return 1; }
  [[ "$output" == *'Tests: partial'* && "$output" == *'Rust (cargo test --workspace --locked at independent)'* ]] || { echo "$output"; return 1; }
  [[ "$output" != *'cargo test --workspace --locked at member'* ]] || { echo "$output"; return 1; }
  grep -qx 'cargo test --workspace --locked' "$HANDOFF_LOG"
}

@test "handoff: a large tracked pytest listing is consumed before deciding coverage" {
  local blob
  seed_autodetect_javascript
  commit_fixture
  blob="$(printf 'def test_x():\n    pass\n' | git -C "$PROJECT_DIR" hash-object -w --stdin)"
  # Populate the fixture index without creating thousands of worktree files.
  awk -v blob="$blob" 'BEGIN {
    for (i=0; i<5000; ++i)
      printf "100644 %s\ttest_%05d_abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz.py\n", blob, i
  }' | git -C "$PROJECT_DIR" update-index --index-info
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate
  [ "$status" -eq 2 ] || { echo "$output"; return 1; }
  [[ "$output" == *'Tests: partial'* && "$output" == *'Python (pytest)'* ]] || { echo "$output"; return 1; }
  [[ "$output" != *'tracked suite inventory unavailable'* ]] || { echo "$output"; return 1; }
}

@test "handoff: a failed tracked pytest listing leaves coverage unknown and forbids verdict reuse" {
  mock_handoff_verdict_store
  printf 'full\n' > "$HANDOFF_VERDICT"
  seed_autodetect_javascript
  commit_fixture
  export HANDOFF_GIT="$(command -v git)"
  cat > "$BATS_TEST_TMPDIR/poly-bin/git" <<'SH'
#!/usr/bin/env bash
if [ "$1" = ls-files ] && [[ " $* " = *' :(glob)**/test_*.py '* ]]; then
  # A failed listing must not be trusted even when it already wrote one row.
  if [ "$2" = -z ]; then printf 'test_present.py\0'; else printf 'test_present.py\n'; fi
  exit 1
fi
exec "$HANDOFF_GIT" "$@"
SH
  chmod +x "$BATS_TEST_TMPDIR/poly-bin/git"
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate
  [ "$status" -eq 2 ] || { echo "$output"; return 1; }
  [[ "$output" == *'Tests: partial'* && "$output" == *'tracked suite inventory unavailable'* ]] || { echo "$output"; return 1; }
  [[ "$output" != *'reused verdict'* ]] || { echo "$output"; return 1; }
  grep -qx 'run test' "$POLY_TEST_LOG"
}

mock_handoff_verdict_store() {
  local gate="$BATS_TEST_TMPDIR/verdict/core-rules/skills/process-gate/scripts"
  local helper="$BATS_TEST_TMPDIR/verdict/scripts/lib"
  mkdir -p "$gate" "$helper"
  cp "$SCRIPT" "$gate/check-tests.sh"
  ln -s "$(dirname "$SCRIPT")/lib" "$gate/lib"
  SCRIPT="$gate/check-tests.sh"
  export HANDOFF_VERDICT="$BATS_TEST_TMPDIR/command-verdict"
  cat > "$helper/gate_verdict.py" <<'PY'
import os
from pathlib import Path
import sys

verdict = Path(os.environ["HANDOFF_VERDICT"])
if sys.argv[1] == "lookup":
    if verdict.exists() and "--no-reuse" not in sys.argv:
        print("tests: reused verdict fixture")
        sys.exit(0)
    for arg in sys.argv:
        if arg.startswith("--save="):
            Path(arg[7:]).write_text("intent\n")
    sys.exit(1)
if sys.argv[1] == "record":
    sys.stdin.read()
    verdict.write_text("full\n")
if sys.argv[1] == "forget":
    verdict.unlink(missing_ok=True)
PY
}

seed_handoff_verdict() {
  mock_handoff_verdict_store
  seed_autodetect_javascript
  printf '[pytest]\n' > "$PROJECT_DIR/pytest.ini"
  commit_fixture
}

@test "handoff partial: a passing but incomplete command cannot publish a full verdict" {
  seed_handoff_verdict
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate
  [ "$status" -eq 2 ] || { echo "$output"; return 1; }
  [[ "$output" == *'Tests: partial'* ]] || { echo "$output"; return 1; }
  [ ! -e "$HANDOFF_VERDICT" ]
}

@test "handoff partial: an incomplete command runs even when a verdict could be reused" {
  seed_handoff_verdict
  printf 'full\n' > "$HANDOFF_VERDICT"
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate
  [ "$status" -eq 2 ] || { echo "$output"; return 1; }
  [[ "$output" == *'Tests: partial'* && "$output" != *'reused verdict'* ]] || { echo "$output"; return 1; }
  grep -qx 'run test' "$POLY_TEST_LOG"
}

@test "handoff partial: a root JavaScript run with a nested suite neither records nor reuses a full verdict" {
  mock_handoff_verdict_store
  seed_autodetect_javascript
  mkdir -p "$PROJECT_DIR/frontend"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJECT_DIR/frontend/package.json"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=push
  [ "$status" -eq 2 ] || { echo "$output"; return 1; }
  [[ "$output" == *'Tests: partial'* && "$output" == *'JavaScript (package.json test at frontend)'* ]] || { echo "$output"; return 1; }
  [ ! -e "$HANDOFF_VERDICT" ]

  : > "$POLY_TEST_LOG"
  printf 'full\n' > "$HANDOFF_VERDICT"
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate --range=HEAD~1..HEAD --mode=push
  [ "$status" -eq 2 ] || { echo "$output"; return 1; }
  [[ "$output" == *'Tests: partial'* && "$output" != *'reused verdict'* ]] || { echo "$output"; return 1; }
  grep -qx 'run test' "$POLY_TEST_LOG"
}

@test "handoff partial: a failing incomplete command invalidates its earlier verdict" {
  seed_handoff_verdict
  printf 'full\n' > "$HANDOFF_VERDICT"
  printf '[ "$*" != "run test" ]\n' >> "$BATS_TEST_TMPDIR/poly-bin/pnpm"
  PATH="$BATS_TEST_TMPDIR/poly-bin:$PATH" run_gate
  [ "$status" -eq 1 ] || { echo "$output"; return 1; }
  [[ "$output" == *'Tests: partial'* && "$output" == *'pnpm run test` exited 1'* ]] || { echo "$output"; return 1; }
  [ ! -e "$HANDOFF_VERDICT" ]
}

@test "handoff: autodetected Cargo Clippy finishes before Cargo tests start" {
  seed_handoff_runners cargo
  printf '#!/bin/sh\nprintf "4\\n"\n' > "$BATS_TEST_TMPDIR/handoff-bin/getconf"
  chmod +x "$BATS_TEST_TMPDIR/handoff-bin/getconf"
  cat > "$BATS_TEST_TMPDIR/handoff-bin/cargo" <<'SH'
#!/usr/bin/env bash
case "$1:${2:-}" in
  clippy:--version) exit 0 ;;
  clippy:*)
    printf 'clippy start\n' >> "$HANDOFF_LOG"
    sleep 1
    printf 'clippy done\n' >> "$HANDOFF_LOG"
    ;;
  test:*) printf 'tests start\n' >> "$HANDOFF_LOG" ;;
esac
SH
  printf '[package]\nname = "crate"\nversion = "0.1.0"\n' > "$PROJECT_DIR/Cargo.toml"
  printf '# lock\n' > "$PROJECT_DIR/Cargo.lock"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/handoff-bin:$PATH" run_gate
  [ "$status" -eq 2 ] || { echo "$output"; return 1; }
  [ "$(<"$HANDOFF_LOG")" = $'clippy start\nclippy done\ntests start' ] || { cat "$HANDOFF_LOG"; return 1; }
}

@test "handoff missing: a suite the gate cannot run is named and the scope is not run" {
  seed_handoff_runners cargo python
  # A crate without a tracked lockfile: the gate never resolves dependencies.
  printf '[package]\nname = "crate"\nversion = "0.1.0"\n' > "$PROJECT_DIR/Cargo.toml"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/handoff-bin:$PATH" run_gate
  [ "$status" -eq 2 ] || { echo "$output"; false; }
  [[ "$output" == *'Tests: not run'* ]] || { echo "$output"; false; }
  [[ "$output" == *'autodetection did not run Rust (cargo test --workspace --locked)'* ]] || { echo "$output"; false; }
  [ ! -s "$HANDOFF_LOG" ] || { cat "$HANDOFF_LOG"; false; }
  # A pytest suite whose runner is not installed.
  git -C "$PROJECT_DIR" rm -q Cargo.toml
  printf '[pytest]\n' > "$PROJECT_DIR/pytest.ini"
  touch "$BATS_TEST_TMPDIR/handoff-bin/python.fail"
  commit_fixture
  PATH="$BATS_TEST_TMPDIR/handoff-bin:$PATH" run_gate
  [ "$status" -eq 2 ] || { echo "$output"; false; }
  [[ "$output" == *'Tests: not run'* && "$output" == *'autodetection did not run Python (pytest)'* ]] || { echo "$output"; false; }
  [ ! -s "$HANDOFF_LOG" ] || { cat "$HANDOFF_LOG"; false; }
}

# --- Case 1: package.json with scripts {build} but NO typecheck/lint/test ---
# A package-lock.json is dropped so pg_resolve_pm resolves PM=npm and the JS
# branch fires — this is what actually exercises EDIT A (the has-script guard).
# Pre-fix this built `npm run typecheck`, npm exited "Missing script", BLOCK(1).
@test "package.json with only {build} script -> pass/warn, never fail, no missing-script run" {
  printf '%s\n' '{"name":"fixture","scripts":{"build":"true"}}' > "$PROJECT_DIR/package.json"
  printf '%s\n' '{}' > "$PROJECT_DIR/package-lock.json"
  run_gate
  [ "$status" -ne 1 ]
  [ "$status" -eq 0 ] || [ "$status" -eq 2 ]
  # The guard kept the cmd empty, so npm was never asked to run a missing
  # script — no "Missing script" / "npm error" text in the output.
  [[ "$output" != *"Missing script"* ]] || { echo "$output"; false; }
  [[ "$output" != *"npm error"* ]] || false
}

# --- Case 2: no package.json / pyproject / go.mod (pure shell/docs repo) ---
# Pre-fix the empty-cmd typecheck branch forced worst=fail → BLOCK(1).
@test "no package.json / pyproject / go.mod (shell/docs repo) -> pass/warn, never fail" {
  printf '%s\n' '# just docs' > "$PROJECT_DIR/README.md"
  run_gate
  [ "$status" -ne 1 ]
  [ "$status" -eq 0 ] || [ "$status" -eq 2 ]
}

# --- Case 3: REGRESSION GUARD — a DECLARED check that genuinely FAILS ---
# Setting PROCESS_GATE_TYPECHECK_CMD short-circuits auto-detect entirely and
# drives run_check's preserved rc-nonzero → worst=fail path. The bright line
# must survive: a real failure still BLOCKs.
@test "declared typecheck that exits nonzero still hard-fails (exit 1)" {
  printf '%s\n' '# just docs' > "$PROJECT_DIR/README.md"
  # Export the failing cmd so the inner `bash -c` child inherits it; the
  # detected value short-circuits auto-detect and feeds run_check directly.
  run bash -c "cd '$PROJECT_DIR' && export PROCESS_GATE_TYPECHECK_CMD='false' && '$SCRIPT' --range=HEAD~1..HEAD"
  [ "$status" -eq 1 ]
}

# --- Case 4 (DL-P7-07 Go): go.mod present but `go` forced OFF PATH ---
# A single-module go.mod with `go` off PATH: pre-fix built `go vet ./...` /
# `go test ./...` on go.mod presence ALONE → they exit 127 ("command not
# found") → worst=fail → BLOCK. The command -v go guard now skips the whole Go
# branch when go is absent → all three downgrade to warn. go-absent is
# "couldn't-run", which the bright line maps to WARN.
@test "go.mod present but go off PATH -> pass/warn, never fail (DL-P7-07)" {
  printf '%s\n' 'module example.com/m' 'go 1.21' > "$PROJECT_DIR/go.mod"
  printf '%s\n' 'package main' 'func main() {}' > "$PROJECT_DIR/main.go"
  # Toolbox PATH WITHOUT go (go is not a coreutil; make_toolbox never adds it).
  local tb; tb="$(mktemp -d)"
  make_toolbox "$tb"
  # Sanity: go really is invisible under this PATH.
  PATH="$tb" command -v go >/dev/null 2>&1 && { echo "go leaked into toolbox PATH"; false; }
  run bash -c "cd '$PROJECT_DIR' && PATH='$tb' '$SCRIPT' --range=HEAD~1..HEAD"
  [ -n "$tb" ] && [ -d "$tb" ] && rm -rf "$tb"
  [ "$status" -ne 1 ]
  [ "$status" -eq 0 ] || [ "$status" -eq 2 ]
  # The broken root-level go commands were never built/run.
  [[ "$output" != *"command not found"* ]] || { echo "$output"; false; }
  [[ "$output" != *"go vet"* ]] || false
}

# --- Case 5 (DL-P7-07 Go): go.work workspace ROOT, no Makefile vet/lint/test ---
# `go` is ON PATH here. A go.work workspace root with no Makefile target fell
# through (pre-fix) to root-level `go vet ./...`/`go test ./...`, which exit
# nonzero from a workspace root ("directory prefix . does not contain modules
# listed in go.work") → worst=fail → BLOCK. The restructured branch leaves
# typecheck/test UNDECLARED (warn) for a go.work root with no Makefile target.
# Skips when go is unavailable on the host (the restructure is about NOT running
# go from a workspace root; with go absent Case 4 already covers the path).
@test "go.work workspace root + no Makefile vet/lint/test -> pass/warn, never fail (DL-P7-07)" {
  command -v go >/dev/null 2>&1 || skip "go not installed"
  printf '%s\n' 'go 1.21' '' 'use ./m' > "$PROJECT_DIR/go.work"
  mkdir -p "$PROJECT_DIR/m"
  printf '%s\n' 'module example.com/m' 'go 1.21' > "$PROJECT_DIR/m/go.mod"
  printf '%s\n' 'package m' > "$PROJECT_DIR/m/m.go"
  # Run under a toolbox that HAS go but OMITS golangci-lint, so this case
  # isolates the no-Makefile workspace RESTRUCTURE (typecheck/test left
  # undeclared) from whether the host happens to have golangci-lint installed
  # (which the go.work arm would otherwise declare → host-dependent outcome).
  local tb; tb="$(mktemp -d)"
  make_toolbox "$tb" go
  PATH="$tb" command -v go >/dev/null 2>&1 || { echo "go missing from toolbox"; false; }
  PATH="$tb" command -v golangci-lint >/dev/null 2>&1 && { echo "golangci-lint leaked"; false; }
  run bash -c "cd '$PROJECT_DIR' && PATH='$tb' '$SCRIPT' --range=HEAD~1..HEAD"
  [ -n "$tb" ] && [ -d "$tb" ] && rm -rf "$tb"
  [ "$status" -ne 1 ]
  [ "$status" -eq 0 ] || [ "$status" -eq 2 ]
  # The broken root-level workspace commands must not have been constructed.
  [[ "$output" != *"does not contain modules"* ]] || false
}

# --- Case 6 (DL-P7-07 Python): pyproject [tool.mypy] but mypy NOT runnable ---
# A `python` shim that exits nonzero makes the EXACT invocation form the cmd
# would use — `python -m mypy --version` (the probe) AND `python -m mypy .`
# (the cmd) — both fail deterministically, regardless of whether the host has
# python/mypy. Pre-fix built `python -m mypy .` on [tool.mypy] presence alone →
# exits nonzero → BLOCK. The runnable-probe now leaves the cmd EMPTY → warn.
@test "pyproject [tool.mypy] but mypy not runnable -> pass/warn, never fail (DL-P7-07)" {
  printf '%s\n' '[tool.mypy]' 'strict = true' > "$PROJECT_DIR/pyproject.toml"
  local shim; shim="$(mktemp -d)"
  # python shim exits 1 for ANY argv → probe and cmd both fail.
  printf '%s\n' '#!/usr/bin/env bash' 'exit 1' > "$shim/python"
  chmod +x "$shim/python"
  # Put the shim FIRST so it shadows any real python; keep coreutils reachable.
  run bash -c "cd '$PROJECT_DIR' && PATH='$shim:$PATH' '$SCRIPT' --range=HEAD~1..HEAD"
  [ -n "$shim" ] && [ -d "$shim" ] && rm -rf "$shim"
  [ "$status" -ne 1 ]
  [ "$status" -eq 0 ] || [ "$status" -eq 2 ]
}

# Stop defers mypy to this gate when mypy's config names its own files; the
# gate must then run mypy on that list, also for a mypy.ini-only project.
@test "configured mypy files reach the gate without a positional target" {
  local shim="$BATS_TEST_TMPDIR/shim" log="$BATS_TEST_TMPDIR/python.log" config
  mkdir -p "$shim"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s"\nexit 0\n' "$log" > "$shim/python"
  chmod +x "$shim/python"
  for config in 'files = src' 'strict = True'; do
    : > "$log"
    printf '[mypy]\n%s\n' "$config" > "$PROJECT_DIR/mypy.ini"
    run bash -c "cd '$PROJECT_DIR' && PATH='$shim:$PATH' '$SCRIPT' --range=HEAD~1..HEAD"
    if [ "$config" = 'files = src' ]; then
      grep -qx -- '-m mypy' "$log" || { cat "$log"; echo "$output"; false; }
      ! grep -q -- '-m mypy \.' "$log"
    else
      grep -qx -- '-m mypy \.' "$log" || { cat "$log"; echo "$output"; false; }
    fi
  done
}

# --- Case 7 (DL-P7-08): grep-fallback scoped to .scripts ---
# jq AND node BOTH hidden (forces pg_has_npm_script's last-resort grep tier).
# package.json has a devDependency literally named `test` but NO test script.
# Pre-fix the WHOLE-FILE grep matched the devDep `"test":` → built `npm run
# test` → the (faked) npm exits nonzero "Missing script" → BLOCK. The scoped
# grep (sed-extract the .scripts region first) no longer matches the devDep, so
# npm is never invoked. A multi-line (pretty-printed) package.json is used —
# the real-world shape — because the grep tier is best-effort/coarse and a
# single-line manifest collapses the sed range (documented coarseness, not a
# regression: the jq/node tiers are exact and run first when available).
@test "grep-fallback: devDependency named test (no test script) -> no npm-run-test, never fail (DL-P7-08)" {
  cat > "$PROJECT_DIR/package.json" <<'JSON'
{
  "name": "fixture",
  "scripts": {
    "build": "true"
  },
  "devDependencies": {
    "test": "^1.0.0"
  }
}
JSON
  printf '%s\n' '{}' > "$PROJECT_DIR/package-lock.json"   # → pg_resolve_pm = npm
  local tb; tb="$(mktemp -d)"
  make_toolbox "$tb"   # NO jq, NO node
  # A fake npm that announces itself and FAILS, so a pre-fix `npm run test` is
  # both observable (marker) and BLOCK-inducing.
  printf '%s\n' '#!/usr/bin/env bash' 'echo "FAKE-NPM-INVOKED argv: $*"' 'exit 1' > "$tb/npm"
  chmod +x "$tb/npm"
  # Sanity: jq and node are truly hidden; npm is present.
  PATH="$tb" command -v jq   >/dev/null 2>&1 && { echo "jq leaked";   false; }
  PATH="$tb" command -v node >/dev/null 2>&1 && { echo "node leaked"; false; }
  PATH="$tb" command -v npm  >/dev/null 2>&1 || { echo "npm missing"; false; }
  run bash -c "cd '$PROJECT_DIR' && PATH='$tb' '$SCRIPT' --range=HEAD~1..HEAD"
  [ -n "$tb" ] && [ -d "$tb" ] && rm -rf "$tb"
  [ "$status" -ne 1 ]
  [ "$status" -eq 0 ] || [ "$status" -eq 2 ]
  # The scoped grep kept the test cmd EMPTY → npm was never invoked.
  [[ "$output" != *"FAKE-NPM-INVOKED"* ]] || false
}

# --- Case 8 (DL-P7-09 Go): partial Makefile — ONLY a `test:` target ---
# `go` is ON PATH and a go.mod (single module) is present, so the Go branch
# enters. The Makefile declares ONLY `test:` (no vet:/lint:). Pre-fix the arm
# built all THREE (make vet/make lint/make test) on the branch-entry grep
# matching ANY one target → `make vet`/`make lint` each exit 2 ("No rule to make
# target") → worst=fail → exit 1 → every merge BLOCKED. The PER-TARGET guard now
# builds `make vet`/`make lint` ONLY when their target is declared, so the two
# absent targets leave their cmds EMPTY → run_check WARNs them (couldn't-run).
# Skips when go is unavailable (the Go branch requires `command -v go`).
@test "go.mod + Makefile with ONLY a test target -> pass/warn, never fail (DL-P7-09)" {
  command -v go >/dev/null 2>&1 || skip "go not installed"
  command -v make >/dev/null 2>&1 || skip "make not installed"
  printf '%s\n' 'module example.com/m' 'go 1.21' > "$PROJECT_DIR/go.mod"
  printf '%s\n' 'package main' 'func main() {}' > "$PROJECT_DIR/main.go"
  # Only a test: target — a real, runnable recipe (so it does NOT itself fail).
  printf 'test:\n\t@echo running tests\n' > "$PROJECT_DIR/Makefile"
  run_gate
  [ "$status" -ne 1 ]
  [ "$status" -eq 0 ] || [ "$status" -eq 2 ]
  # The absent vet/lint targets must NOT have been driven through make.
  [[ "$output" != *"No rule to make target"* ]] || { echo "$output"; false; }
  [[ "$output" != *"make vet"* ]] || { echo "$output"; false; }
  [[ "$output" != *"make lint"* ]] || false
}

# --- Case 9 (DL-P7-09 BRIGHT LINE): declared make target whose recipe FAILS ---
# `go` on PATH, a Makefile declaring a `test:` target whose recipe exits 1.
# A DECLARED + RUNNABLE check that genuinely FAILS must STILL hard-fail (exit 1).
# The per-target guard only downgrades ABSENT targets to warn; it must not turn
# the partial-Makefile fix into a never-fails gate. (vet/lint are absent here and
# warn-skip; the `make test` failure alone drives worst=fail.)
@test "go.mod + Makefile test target whose recipe exits 1 still hard-fails (exit 1, DL-P7-09 bright line)" {
  command -v go >/dev/null 2>&1 || skip "go not installed"
  command -v make >/dev/null 2>&1 || skip "make not installed"
  printf '%s\n' 'module example.com/m' 'go 1.21' > "$PROJECT_DIR/go.mod"
  printf '%s\n' 'package main' 'func main() {}' > "$PROJECT_DIR/main.go"
  printf 'test:\n\t@exit 1\n' > "$PROJECT_DIR/Makefile"
  run_gate
  [ "$status" -eq 1 ]
}

# --- Case 10 (DL-P7-10): grep-fallback brace terminator — sole-} on its line ---
# jq AND node BOTH hidden (forces pg_has_npm_script's last-resort grep tier). A
# multi-line package.json whose .scripts has an EARLIER value containing a literal
# `}` ("lint": "... '{...}'") and THEN a real `test` script. Pre-fix the `,/}/`
# sed range stopped at the FIRST line containing ANY `}` (the lint value's inline
# brace) → the region truncated BEFORE the test line → the real test script was
# MISSED → warn-skipped (fail-OPEN). The sole-`}`-line terminator
# (`,/^[[:space:]]*}/`) no longer ends on an in-value brace, so the test script
# is DETECTED. A fake `npm` writes a marker file ONLY when invoked as `run test`
# and exits 0 (so the gate does NOT block on the fake) — the marker's presence
# proves `$PM run test` was built+run, the INVERSE of being truncated/missed.
@test "grep-fallback: in-value } before a real test script still DETECTS the test script (DL-P7-10)" {
  cat > "$PROJECT_DIR/package.json" <<'JSON'
{
  "name": "fixture",
  "scripts": {
    "lint": "eslint --rule '{block-scoped-var: error}'",
    "test": "vitest run"
  }
}
JSON
  printf '%s\n' '{}' > "$PROJECT_DIR/package-lock.json"   # → pg_resolve_pm = npm
  local tb marker; tb="$(mktemp -d)"; marker="$PROJECT_DIR/npm-test-ran"
  make_toolbox "$tb"   # NO jq, NO node
  # Fake npm: touch the marker ONLY for `npm run test`; always exit 0 (a real,
  # passing test run — so detecting+running it does not itself BLOCK the gate).
  printf '%s\n' '#!/usr/bin/env bash' \
    'case "$*" in *"run test"*) : > "'"$marker"'";; esac' \
    'exit 0' > "$tb/npm"
  chmod +x "$tb/npm"
  # Sanity: jq and node are truly hidden; npm is present.
  PATH="$tb" command -v jq   >/dev/null 2>&1 && { echo "jq leaked";   false; }
  PATH="$tb" command -v node >/dev/null 2>&1 && { echo "node leaked"; false; }
  PATH="$tb" command -v npm  >/dev/null 2>&1 || { echo "npm missing"; false; }
  run bash -c "cd '$PROJECT_DIR' && PATH='$tb' '$SCRIPT' --range=HEAD~1..HEAD"
  local found=no; [ -f "$marker" ] && found=yes
  [ -n "$tb" ] && [ -d "$tb" ] && rm -rf "$tb"
  # The fixed scope DETECTED the later test script → `npm run test` was built+run.
  [ "$found" = "yes" ]
  # And detecting+running a passing test does not block.
  [ "$status" -ne 1 ]
}

# --- RED-GREEN DRIVER (DL-P7-09): partial-Makefile pre-fix reconstruction ---
#
# Reconstruct the PRE-DL-P7-09 state IN-TREE at test time and prove the
# only-test-target fixture (Case 8) goes RED (exit 1) against it, GREEN
# (warn, never 1) against the fixed script — so the suite itself, not a manual
# reviewer step, pins the discriminating power of the per-target Makefile guard.
# Same brittleness avoidance as the Python driver below: NO host path baked in,
# NO `git show HEAD:` (HEAD moves on commit). We copy the REAL scripts/ tree and
# sed-rewrite ONLY the three per-target `if grep ...; then PROCESS_GATE_*_CMD=...; fi`
# lines back into the pre-fix UNCONDITIONAL three-command build (make vet/lint/
# test built behind the single branch-entry grep). The reconstruction is asserted
# to still parse (bash -n) and the only-test-target fixture is driven against
# BOTH copies.
@test "RED-GREEN driver: pre-DL-P7-09 unconditional-three-target build BLOCKS the only-test-target fixture (exit 1)" {
  command -v go >/dev/null 2>&1 || skip "go not installed"
  command -v make >/dev/null 2>&1 || skip "make not installed"
  local skill_dir tree
  skill_dir="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
  tree="$(mktemp -d)"
  mkdir -p "$tree/scripts/lib"
  cp "$skill_dir/scripts/lib/common.sh" "$skill_dir/scripts/lib/diff-base.sh" "$tree/scripts/lib/"
  # Collapse the three per-target guarded lines back to the pre-fix
  # unconditional build: replace each
  #   if grep -qE '^vet:'  Makefile 2>/dev/null; then PROCESS_GATE_TYPECHECK_CMD="${PROCESS_GATE_TYPECHECK_CMD:-make vet}"; fi
  # with the bare assignment (no per-target grep). Anchored on the cmd-var name so
  # only these three lines are rewritten.
  sed -E \
    -e 's/^([[:space:]]*if )grep -qE .\^vet:.[[:space:]]+Makefile 2>\/dev\/null && /\1/' \
    -e 's/^([[:space:]]*if )grep -qE .\^lint:.[[:space:]]+Makefile 2>\/dev\/null && /\1/' \
    -e 's/^([[:space:]]*if )grep -qE .\^test:.[[:space:]]+Makefile 2>\/dev\/null && /\1/' \
    "$skill_dir/scripts/check-tests.sh" > "$tree/scripts/check-tests.sh"
  chmod +x "$tree/scripts/check-tests.sh"

  # Confirm the reconstruction actually removed the per-target guards (else the
  # RED below would be a false negative against an un-rewritten copy).
  [ "$(grep -cF "if grep -qE '^vet:'" "$tree/scripts/check-tests.sh")" -eq 0 ] ||
    { grep -nF "if grep -qE '^vet:'" "$tree/scripts/check-tests.sh"; false; }
  grep -qF 'PROCESS_GATE_TYPECHECK_CMD="make vet"' "$tree/scripts/check-tests.sh"
  # The reconstructed script must still parse.
  bash -n "$tree/scripts/check-tests.sh"

  # Only-test-target fixture (Case 8 shape).
  printf '%s\n' 'module example.com/m' 'go 1.21' > "$PROJECT_DIR/go.mod"
  printf '%s\n' 'package main' 'func main() {}' > "$PROJECT_DIR/main.go"
  printf 'test:\n\t@echo running tests\n' > "$PROJECT_DIR/Makefile"

  # RED: pre-fix reconstruction built make vet/make lint unconditionally → each
  # "No rule to make target" exits 2 → worst=fail → BLOCK.
  run bash -c "cd '$PROJECT_DIR' && '$tree/scripts/check-tests.sh' --range=HEAD~1..HEAD"
  local rec_status="$status"
  # GREEN: the fixed script builds only make test (declared) → vet/lint warn-skip.
  run bash -c "cd '$PROJECT_DIR' && '$skill_dir/scripts/check-tests.sh' --range=HEAD~1..HEAD"
  local fixed_status="$status"

  [ -n "$tree" ] && [ -d "$tree" ] && rm -rf "$tree"

  [ "$rec_status" -eq 1 ]
  [ "$fixed_status" -ne 1 ]
}

# --- RED-GREEN DRIVER (DL-P7-08 item 2, codifies DL-P5-11) ---
#
# Reconstruct the PRE-DL-P7-07 state IN-TREE at test time and prove the
# mypy-absent fixture (Case 6) goes RED (exit 1) against it — so the suite
# itself, not a manual reviewer step, pins the discriminating power of the
# Python runnable-probe. We DELIBERATELY avoid two brittle reconstructions:
#   - NO host path (e.g. /tmp/...) is baked in (mirror-bound: core-rules/ must
#     carry no operator paths).
#   - NO `git show HEAD:` (HEAD moves the instant this work commits → the RED
#     would silently flip to GREEN).
# Instead we copy the REAL scripts/ tree to a temp dir and strip ONLY the
# `&& $PY_RUN <tool> --version ...` runnable-probe suffix with one anchored
# sed — yielding a syntactically-valid script whose Python branch builds the
# cmd on config presence alone (exactly the pre-fix semantics). PG_TEST_SCRIPT
# points the gate at the reconstructed copy; the SAME mypy-absent env+fixture
# is driven and asserted RED.
@test "RED-GREEN driver: pre-DL-P7-07 reconstruction BLOCKS the mypy-absent fixture (exit 1)" {
  local skill_dir tree
  skill_dir="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
  tree="$(mktemp -d)"
  mkdir -p "$tree/scripts/lib"
  cp "$skill_dir/scripts/lib/common.sh" "$skill_dir/scripts/lib/diff-base.sh" "$tree/scripts/lib/"
  # Strip the per-tool runnable-probe suffix → reconstruct config-presence-only
  # (pre-DL-P7-07) Python defaulting. The braces remain (valid bash).
  sed -E 's/ && \$PY_RUN (mypy|ruff|pytest) --version >\/dev\/null 2>&1//' \
    "$skill_dir/scripts/check-tests.sh" > "$tree/scripts/check-tests.sh"
  chmod +x "$tree/scripts/check-tests.sh"

  # The reconstructed script must still parse.
  bash -n "$tree/scripts/check-tests.sh"

  # Same fixture + env as Case 6.
  printf '%s\n' '[tool.mypy]' 'strict = true' > "$PROJECT_DIR/pyproject.toml"
  local shim; shim="$(mktemp -d)"
  printf '%s\n' '#!/usr/bin/env bash' 'exit 1' > "$shim/python"
  chmod +x "$shim/python"

  # Drive the RECONSTRUCTED (pre-fix) script directly. (The PG_TEST_SCRIPT
  # setup indirection — which lets the WHOLE suite be re-pointed at a pre-fix
  # copy — is exercised by running this .bats file with PG_TEST_SCRIPT set; this
  # @test pins the reconstruction's RED self-containedly, no host/temp copy.)
  run bash -c "cd '$PROJECT_DIR' && PATH='$shim:$PATH' '$tree/scripts/check-tests.sh' --range=HEAD~1..HEAD"
  local rec_status="$status"

  # And the REAL (fixed) script against the identical fixture+env (GREEN).
  run bash -c "cd '$PROJECT_DIR' && PATH='$shim:$PATH' '$skill_dir/scripts/check-tests.sh' --range=HEAD~1..HEAD"
  local fixed_status="$status"

  [ -n "$tree" ]  && [ -d "$tree" ]  && rm -rf "$tree"
  [ -n "$shim" ]  && [ -d "$shim" ]  && rm -rf "$shim"

  # RED: pre-fix reconstruction BLOCKS (built `python -m mypy .`, it failed).
  [ "$rec_status" -eq 1 ]
  # GREEN: the fixed script never built the cmd → warn, never blocks.
  [ "$fixed_status" -ne 1 ]
}

# `run_check` drives typecheck, lint AND tests, and the timeout it applied was
# read from one variable named for only one of them. A project whose battery
# legitimately runs for hours raises PROCESS_GATE_TEST_TIMEOUT — and silently
# removed the ceiling from typecheck and lint at the same time. The ceilings are
# separate now: PROCESS_GATE_CHECK_TIMEOUT governs typecheck and lint.
@test "raising the test timeout does not raise the typecheck/lint ceiling" {
  # Was skipped on any host without timeout(1) — i.e. every macOS box, which is
  # exactly where the ceiling was not being applied at all. `run_with_timeout`
  # is portable, so this now runs everywhere and the skip is gone.

  run bash -c "cd '$PROJECT_DIR' && \
    PROCESS_GATE_TEST_TIMEOUT=30 PROCESS_GATE_CHECK_TIMEOUT=1 \
    PROCESS_GATE_TYPECHECK_CMD='sleep 5' \
    PROCESS_GATE_LINT_CMD='true' \
    PROCESS_GATE_TEST_CMD='sleep 3' \
    '$SCRIPT' --range=HEAD~1..HEAD"

  # typecheck is killed at its own 1 s ceiling → hard fail, reported as a timeout.
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"typecheck:"*"exceeded 1s and was killed"* ]] || { echo "$output"; false; }
  # ...while the test command, well inside the raised test ceiling, is untouched.
  [[ "$output" != *"tests:"*"exited"* ]] || { echo "$output"; false; }
}

# --- Optional assertion-flip mutation spot-check (Spec 001 Phase 8a) ---
# The feature is opt-in and report-only. Fixtures use real two-commit repos so
# changed-file selection, isolated clone setup, deterministic assertion choice,
# and caller-tree preservation are all exercised together.
@test "mutation spot-check is default-off and runs no extra test command" {
  make_mutation_fixture js
  PROCESS_GATE_MUTATION_SPOTCHECK=0
  run_mutation_gate
  local gate_status="$status" gate_output="$output"

  [ "$gate_status" -eq 0 ] || { echo "$gate_output"; false; }
  [[ "$gate_output" != *"mutation spot-check"* ]] || { echo "$gate_output"; false; }
  [ "$(wc -l < "$MUTATION_LOG" | tr -d '[:space:]')" -eq 1 ] ||
    { cat "$MUTATION_LOG"; false; }

  run git -C "$PROJECT_DIR" status --porcelain --untracked-files=no
  [ "$status" -eq 0 ] && [ -z "$output" ] || { echo "$output"; false; }
}

@test "mutation scratch allocation failure warns instead of aborting under set -e" {
  make_mutation_fixture js
  mkdir -p "$PROJECT_DIR/fail-bin"
  printf '%s\n' '#!/usr/bin/env bash' 'exit 1' > "$PROJECT_DIR/fail-bin/mktemp"
  chmod +x "$PROJECT_DIR/fail-bin/mktemp"

  PATH="$PROJECT_DIR/fail-bin:$PATH" run_mutation_gate
  local gate_status="$status" gate_output="$output"

  [ "$gate_status" -eq 2 ] || { echo "$gate_output"; false; }
  [[ "$gate_output" == *"unable to create mutation scratch directory — skipped"* ]] ||
    { echo "$gate_output"; false; }
  [ "$(wc -l < "$MUTATION_LOG" | tr -d '[:space:]')" -eq 1 ] ||
    { cat "$MUTATION_LOG"; false; }
}

@test "JS assertion flip kills the lexicographically first changed assertion in an isolated clone" {
  make_mutation_fixture js
  run_mutation_gate
  local gate_status="$status" gate_output="$output"
  local last_run
  last_run="$(tail -n 1 "$MUTATION_LOG")"

  [ "$gate_status" -eq 0 ] || { echo "$gate_output"; false; }
  [[ "$gate_output" == *"assertion flip killed in tests/a.test.js"* ]] ||
    { echo "$gate_output"; false; }
  [ "$(wc -l < "$MUTATION_LOG" | tr -d '[:space:]')" -eq 3 ] ||
    { cat "$MUTATION_LOG"; false; }
  [[ "$last_run" == *"|1|0|0" ]] || { cat "$MUTATION_LOG"; false; }
  [ "$(grep -cF "$PROJECT_DIR|" "$MUTATION_LOG")" -eq 1 ] ||
    { cat "$MUTATION_LOG"; false; }
  [ "$(grep -cF '.not.toBe' "$PROJECT_DIR/tests/a.test.js" || true)" -eq 0 ] ||
    { cat "$PROJECT_DIR/tests/a.test.js"; false; }

  run git -C "$PROJECT_DIR" status --porcelain --untracked-files=no
  [ "$status" -eq 0 ] && [ -z "$output" ] || { echo "$output"; false; }
}

@test "JS assertion flip targets the expect matcher after an earlier toFixed call" {
  make_mutation_fixture js
  printf '%s\n' \
    'test("price", () => expect((1).toFixed(2)).toBe("1.00"))' \
    '// changed' > "$PROJECT_DIR/tests/a.test.js"
  git -C "$PROJECT_DIR" add tests/a.test.js
  git -C "$PROJECT_DIR" commit -q --amend --no-edit

  run_mutation_gate
  local gate_status="$status" gate_output="$output"

  [ "$gate_status" -eq 0 ] || { echo "$gate_output"; false; }
  [[ "$gate_output" == *"assertion flip killed in tests/a.test.js"* ]] ||
    { echo "$gate_output"; false; }
  [[ "$(tail -n 1 "$MUTATION_LOG")" == *"|1|0|0" ]] ||
    { cat "$MUTATION_LOG"; false; }
  [ "$(grep -cF '.not.toFixed' "$PROJECT_DIR/tests/a.test.js" || true)" -eq 0 ] ||
    { cat "$PROJECT_DIR/tests/a.test.js"; false; }
}

@test "inherited GIT_DIR cannot redirect scratch checkout or test commands into caller state" {
  make_mutation_fixture js
  local head_before index_before worktree_before status_before
  head_before="$(cat "$PROJECT_DIR/.git/HEAD")"
  index_before="$(git hash-object "$PROJECT_DIR/.git/index")"
  worktree_before="$(git hash-object "$PROJECT_DIR/tests/a.test.js")"
  status_before="$(git -C "$PROJECT_DIR" status --porcelain=v1 --untracked-files=all)"

  export GIT_DIR="$PROJECT_DIR/.git"
  run_mutation_gate
  local gate_status="$status" gate_output="$output"
  unset GIT_DIR

  [ "$gate_status" -eq 0 ] || { echo "$gate_output"; false; }
  [[ "$gate_output" == *"assertion flip killed in tests/a.test.js"* ]] ||
    { echo "$gate_output"; false; }
  [ "$(cat "$PROJECT_DIR/.git/HEAD")" = "$head_before" ] ||
    { cat "$PROJECT_DIR/.git/HEAD"; false; }
  [ "$(git hash-object "$PROJECT_DIR/.git/index")" = "$index_before" ] ||
    { echo "caller index bytes changed"; false; }
  [ "$(git hash-object "$PROJECT_DIR/tests/a.test.js")" = "$worktree_before" ] ||
    { echo "caller test bytes changed"; false; }
  run git -C "$PROJECT_DIR" status --porcelain=v1 --untracked-files=all
  [ "$status" -eq 0 ] && [ "$output" = "$status_before" ] ||
    { echo "$output"; false; }
}

@test "surviving assertion flip is a warning, never a hard failure" {
  make_mutation_fixture js
  MUTATION_BEHAVIOR=survive
  run_mutation_gate
  local gate_status="$status" gate_output="$output"

  [ "$gate_status" -eq 2 ] || { echo "$gate_output"; false; }
  [[ "$gate_output" == *"mutation spot-check: assertion flip survived in tests/a.test.js"* ]] ||
    { echo "$gate_output"; false; }
  [[ "$(tail -n 1 "$MUTATION_LOG")" == *"|1|0|0" ]] ||
    { cat "$MUTATION_LOG"; false; }

  run git -C "$PROJECT_DIR" status --porcelain --untracked-files=no
  [ "$status" -eq 0 ] && [ -z "$output" ] || { echo "$output"; false; }
}

@test "Python assert inversion is recognized and killed" {
  make_mutation_fixture python
  run_mutation_gate
  local gate_status="$status" gate_output="$output"

  [ "$gate_status" -eq 0 ] || { echo "$gate_output"; false; }
  [[ "$gate_output" == *"assertion flip killed in tests/test_example.py"* ]] ||
    { echo "$gate_output"; false; }
  [[ "$(tail -n 1 "$MUTATION_LOG")" == *"|0|1|0" ]] ||
    { cat "$MUTATION_LOG"; false; }

  run git -C "$PROJECT_DIR" status --porcelain --untracked-files=no
  [ "$status" -eq 0 ] && [ -z "$output" ] || { echo "$output"; false; }
}

@test "Go testing comparison inversion is recognized and killed" {
  make_mutation_fixture go
  # Match the gate's 30-second control bound; Go startup can exceed the 3-second fixture default under load.
  PROCESS_GATE_MUTATION_TIMEOUT=30
  run_mutation_gate
  local gate_status="$status" gate_output="$output"

  [ "$gate_status" -eq 0 ] || { echo "$gate_output"; false; }
  [[ "$gate_output" == *"assertion flip killed in sample_test.go"* ]] ||
    { echo "$gate_output"; false; }
  [[ "$(tail -n 1 "$MUTATION_LOG")" == *"|0|0|1" ]] ||
    { cat "$MUTATION_LOG"; false; }

  run git -C "$PROJECT_DIR" status --porcelain --untracked-files=no
  [ "$status" -eq 0 ] && [ -z "$output" ] || { echo "$output"; false; }
}

@test "mutation command timeout warns and stays bounded" {
  make_mutation_fixture js
  MUTATION_BEHAVIOR=timeout
  # The ceiling bounds every step, so the control (which exits at once) must
  # also fit: 1s flaked under load as "isolated control timed out". The mutant
  # execs sleep 30, far past the ceiling, and is killed there.
  PROCESS_GATE_MUTATION_TIMEOUT=5
  run_mutation_gate
  local gate_status="$status" gate_output="$output"

  [ "$gate_status" -eq 2 ] || { echo "$gate_output"; false; }
  [[ "$gate_output" == *"assertion flip timed out after 5s in tests/a.test.js"* ]] ||
    { echo "$gate_output"; false; }

  run git -C "$PROJECT_DIR" status --porcelain --untracked-files=no
  [ "$status" -eq 0 ] && [ -z "$output" ] || { echo "$output"; false; }
}

# --- Bounded main checks (2026-09-04) -----------------------------------------
# `run_check` guarded its ceiling with `command -v timeout`, with no fallback.
# GNU timeout is normally absent on macOS, so on this platform the test leg ran
# UNBOUNDED: two real `git push` runs sat in it for 3h17m and 3h45m against a
# half-dead Docker daemon whose client calls never returned. The mutation probe
# already had a portable `run_with_timeout`; the main checks now share it.
#
# The bats `timeout` on each test is the inversion guard: revert run_check to the
# unbounded path and these do not merely fail, they hang, which is the defect.

@test "failing checks surface buried TAP failures and save complete output privately" {
  local test_cmd='printf "not ok 3 foo\n"; for i in {1..12}; do printf "filler %s\n" "$i"; done; exit 1'
  export PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD="$test_cmd"
  run_gate

  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"not ok 3 foo"* ]] || { echo "$output"; false; }
  local failure_file expected_output i dir_mode file_mode
  failure_file="$(printf '%s\n' "$output" | awk '/full output saved at / { sub(/^.*full output saved at /, ""); print; exit }')"
  [[ "$failure_file" == "$TRELLIS_GATE_STATE_DIR/failed-shards/process-gate-failure."*/output.txt ]] ||
    { echo "missing durable failure path: $output"; false; }
  [ -f "$failure_file" ] || { echo "missing saved output: $failure_file"; false; }
  dir_mode="$(stat -c %a "$(dirname "$failure_file")" 2>/dev/null || stat -f %Lp "$(dirname "$failure_file")")"
  [ "$dir_mode" = 700 ] ||
    { echo "saved output directory is not mode 0700: $failure_file"; false; }
  file_mode="$(stat -c %a "$failure_file" 2>/dev/null || stat -f %Lp "$failure_file")"
  [ "$file_mode" = 600 ] ||
    { echo "saved output is not mode 0600: $failure_file"; false; }
  expected_output='not ok 3 foo'
  for i in {1..12}; do expected_output+=$'\n'filler\ "$i"; done
  [ "$(<"$failure_file")" = "$expected_output" ] || { echo "saved output was incomplete: $failure_file"; false; }
}

@test "passing checks create no failed-shards output" {
  export PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true
  run_gate

  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ ! -e "$TRELLIS_GATE_STATE_DIR/failed-shards" ] ||
    { echo "green run created failure output: $TRELLIS_GATE_STATE_DIR/failed-shards"; false; }
}

@test "failed output pins the default state root independently of XDG_STATE_HOME" {
  heavy_gate_setup 1
  export TMPDIR="$BATS_TEST_TMPDIR/tmp"
  mkdir -p "$TMPDIR"
  unset TRELLIS_GATE_STATE_DIR
  export XDG_STATE_HOME="$BATS_TEST_TMPDIR/agent-state"
  export PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD='printf "pinned output\\n"; exit 1'
  run_gate
  [ "$status" -eq 1 ] || { echo "$output"; return 1; }
  local failure_file
  failure_file="$(printf '%s\n' "$output" | awk '/full output saved at / { sub(/^.*full output saved at /, ""); print; exit }')"
  [[ "$failure_file" == "$HOME/.local/state/trellis-gate/failed-shards/"*/output.txt ]] || { echo "$output"; return 1; }
  [ -f "$failure_file" ]
  [ ! -e "$XDG_STATE_HOME" ]
}

@test "failed output refuses relative and checkout-local state before writing" {
  export PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD='printf "refused output\\n"; exit 1'
  local configured
  for configured in relative-state "" "$PROJECT_DIR/state"; do
    export TRELLIS_GATE_STATE_DIR="$configured"
    run_gate
    [ "$status" -eq 1 ] || { echo "$output"; return 1; }
    [[ "$output" == *"full output could not be saved in an owner-private failed-shards directory"* ]] || { echo "$output"; return 1; }
    [ ! -e "$PROJECT_DIR/state" ]
    [ ! -e "$PROJECT_DIR/relative-state" ]
  done
}

@test "failed output refuses a symlinked state root" {
  local target="$BATS_TEST_TMPDIR/state-target"
  mkdir -m 700 "$target"
  ln -s "$target" "$TRELLIS_GATE_STATE_DIR"
  export PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD='printf "state-root failure\\n"; exit 1'

  run_gate

  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"full output could not be saved in an owner-private failed-shards directory"* ]] ||
    { echo "$output"; false; }
  [ ! -e "$target/failed-shards" ] || { echo "wrote through symlinked state root: $target"; false; }
}

@test "failed output refuses a non-private state root" {
  mkdir -m 700 "$TRELLIS_GATE_STATE_DIR"
  chmod 755 "$TRELLIS_GATE_STATE_DIR"
  export PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD='printf "state-mode failure\\n"; exit 1'

  run_gate

  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"full output could not be saved in an owner-private failed-shards directory"* ]] ||
    { echo "$output"; false; }
  [ -z "$(find "$TRELLIS_GATE_STATE_DIR" -type f -name output.txt -print 2>/dev/null)" ] ||
    { echo "saved output under non-private state root: $TRELLIS_GATE_STATE_DIR"; false; }
}

@test "failed output refuses a non-private failed-shards directory" {
  local failure_root="$TRELLIS_GATE_STATE_DIR/failed-shards"
  mkdir -m 700 "$TRELLIS_GATE_STATE_DIR" "$failure_root"
  chmod 755 "$failure_root"
  export PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD='printf "failed-shards mode failure\\n"; exit 1'

  run_gate

  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"full output could not be saved in an owner-private failed-shards directory"* ]] ||
    { echo "$output"; false; }
  [ -z "$(find "$failure_root" -type f -name output.txt -print 2>/dev/null)" ] ||
    { echo "saved output under non-private failed-shards directory: $failure_root"; false; }
}

@test "failed output refuses a symlinked failed-shards directory" {
  local target="$BATS_TEST_TMPDIR/failed-shards-target"
  mkdir -m 700 "$TRELLIS_GATE_STATE_DIR" "$target"
  ln -s "$target" "$TRELLIS_GATE_STATE_DIR/failed-shards"
  export PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD='printf "failed-shards failure\\n"; exit 1'

  run_gate

  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"full output could not be saved in an owner-private failed-shards directory"* ]] ||
    { echo "$output"; false; }
  [ -z "$(find "$target" -mindepth 1 -print 2>/dev/null)" ] ||
    { echo "wrote through symlinked failed-shards directory: $target"; false; }
}

@test "failure-output retention prunes only old private process-gate directories" {
  local failure_root="$TRELLIS_GATE_STATE_DIR/failed-shards" i
  mkdir -m 700 "$TRELLIS_GATE_STATE_DIR"
  mkdir -m 700 "$failure_root"
  for i in {1..9}; do
    mkdir -m 700 "$failure_root/process-gate-failure.old-$i"
  done
  local expired="$failure_root/process-gate-failure.expired"
  mkdir -m 700 "$expired"
  touch -t 200001010000 "$expired"
  local wrong_mode="$failure_root/process-gate-failure.wrong-mode"
  mkdir -m 755 "$wrong_mode"
  local wrong_prefix="$failure_root/process-gate-failure-not-exact"
  mkdir -m 700 "$wrong_prefix"

  export PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD='exit 1'
  run_gate

  [ "$status" -eq 1 ] || { echo "$output"; false; }
  local private_count
  private_count="$(find "$failure_root" -mindepth 1 -maxdepth 1 -type d \
    -name 'process-gate-failure.*' -uid "$(id -u)" -perm 0700 -print | wc -l | tr -d '[:space:]')"
  [ "$private_count" -eq 8 ] || {
    echo "expected 8 private dirs, found $private_count"
    echo "$output"
    find "$failure_root" -mindepth 1 -maxdepth 1 -print
    false
  }
  [ ! -e "$expired" ] || { echo "expired failure directory was retained: $expired"; false; }
  [ -d "$wrong_mode" ] || { echo "non-private same-prefix directory was pruned: $wrong_mode"; false; }
  [ -d "$wrong_prefix" ] || { echo "non-matching prefix directory was pruned: $wrong_prefix"; false; }
}

@test "a hanging declared test command is killed at the ceiling and reported as a timeout" {
  printf '%s' '{"name":"x","scripts":{"test":"sleep 120"}}' > "$PROJECT_DIR/package.json"

  run bash -c "cd '$PROJECT_DIR' && PROCESS_GATE_TEST_TIMEOUT=2 PROCESS_GATE_TEST_CMD='sleep 120' PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true '$SCRIPT' --range=HEAD~1..HEAD"

  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"exceeded 2s and was killed"* ]] || { echo "$output"; false; }
  local failure_file
  failure_file="$(printf '%s\n' "$output" | awk '/full output saved at / { sub(/^.*full output saved at /, ""); print; exit }')"
  [[ "$failure_file" == "$TRELLIS_GATE_STATE_DIR/failed-shards/process-gate-failure."*/output.txt ]] ||
    { echo "timeout output path missing: $output"; false; }
  [ -f "$failure_file" ] || { echo "timeout output was not saved: $failure_file"; false; }
  # It must not read as an ordinary nonzero exit: that sends the operator
  # hunting for a test bug that is not there.
  [[ "$output" != *"exited 124"* && "$output" != *"exited 142"* ]] ||
    { echo "$output"; false; }
}

@test "a hanging typecheck is bounded by the check ceiling, not the test ceiling" {
  run bash -c "cd '$PROJECT_DIR' && PROCESS_GATE_CHECK_TIMEOUT=2 PROCESS_GATE_TEST_TIMEOUT=900 PROCESS_GATE_TYPECHECK_CMD='sleep 120' PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true '$SCRIPT' --range=HEAD~1..HEAD"

  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"typecheck"* && "$output" == *"exceeded 2s and was killed"* ]] ||
    { echo "$output"; false; }
}

@test "a passing command still passes through the bounded runner with its output" {
  run bash -c "cd '$PROJECT_DIR' && PROCESS_GATE_TEST_TIMEOUT=30 PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD='echo ran-under-timeout' '$SCRIPT' --range=HEAD~1..HEAD"

  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" != *"was killed"* ]] || { echo "$output"; false; }
}

@test "no bounded runner on PATH still runs the checks, and says so once" {
  local tb; tb="$(mktemp -d)"
  make_toolbox "$tb"   # no timeout, no gtimeout, no perl
  PATH="$tb" command -v perl    >/dev/null 2>&1 && { rm -rf "$tb"; echo "perl leaked"; false; }
  PATH="$tb" command -v timeout >/dev/null 2>&1 && { rm -rf "$tb"; echo "timeout leaked"; false; }

  local marker="$PROJECT_DIR/ran"
  run bash -c "cd '$PROJECT_DIR' && PATH='$tb' PROCESS_GATE_TYPECHECK_CMD=': > $marker' PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true '$SCRIPT' --range=HEAD~1..HEAD"
  local gate_status="$status" gate_output="$output"
  rm -rf "$tb"

  # The check RAN — refusing to run would turn the gate into a silent skip.
  [ -f "$marker" ] || { echo "$gate_output"; false; }
  # ...and the unbounded condition is reported, exactly once, as a warn.
  [ "$gate_status" -eq 2 ] || { echo "$gate_output"; false; }
  [[ "$gate_output" == *"checks ran UNBOUNDED"* ]] || { echo "$gate_output"; false; }
  [ "$(grep -c 'checks ran UNBOUNDED' <<<"$gate_output")" -eq 1 ] || { echo "$gate_output"; false; }
}

# --- S3 (C7-F17 residual): coverage status is captured, not swallowed ---------
# Pre-fix the coverage block ran `bash -c "$CMD" || true`: a failing reporter
# exited nonzero, the status was discarded, and with no parseable percent the
# gate stayed pass — a red coverage signal rendered as clean. The fix routes
# coverage through run_with_timeout at the check ceiling and warns naming the
# command and its status (nonzero or 124/142).
@test "coverage: a failing coverage command warns and names its status" {
  run bash -c "cd '$PROJECT_DIR' && PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true PROCESS_GATE_COVERAGE_CMD='exit 7' '$SCRIPT' --range=HEAD~1..HEAD"
  [ "$status" -eq 2 ] || { echo "$output"; false; }
  [[ "$output" == *"coverage"* ]] || { echo "$output"; false; }
  [[ "$output" == *"exited 7"* ]] || { echo "$output"; false; }
}

# Pre-fix the same block ran UNBOUNDED: a hung reporter sat until the operator
# killed it. Coverage is a reporter, not the test battery, so it shares the
# typecheck/lint ceiling (PROCESS_GATE_CHECK_TIMEOUT), not TEST_TIMEOUT.
# NOTE: against a pre-fix script this hangs the full 600 s (the hang IS the
# defect, same convention as the hanging-declared-check cases above); the RED
# receipt bounds it with an outer `timeout` instead of waiting it out.
@test "coverage: a hanging coverage command is killed at the ceiling and warned" {
  run bash -c "cd '$PROJECT_DIR' && PROCESS_GATE_CHECK_TIMEOUT=2 PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true PROCESS_GATE_COVERAGE_CMD='sleep 600' '$SCRIPT' --range=HEAD~1..HEAD"
  [ "$status" -eq 2 ] || { echo "$output"; false; }
  [[ "$output" == *"coverage"* && "$output" == *"exceeded 2s and was killed"* ]] || { echo "$output"; false; }
  # A ceiling firing must not read as an ordinary nonzero exit.
  [[ "$output" != *"exited 124"* && "$output" != *"exited 142"* ]] ||
    { echo "$output"; false; }
}

# --- S3 (C7-F17 residual): mutation setup stderr reaches the warning ----------
# Pre-fix clone/checkout ran `>/dev/null 2>&1`: the skip warning named the
# failure but discarded git's own stderr, so the operator could not see WHY
# the isolated setup failed. The fix carries the clone/checkout output into
# the skip warning.
@test "mutation: clone/checkout failure carries its stderr into the skip warning" {
  make_mutation_fixture js
  local real_git shim
  real_git="$(command -v git)"
  shim="$(mktemp -d)"
  # A git shim that fails ONLY the isolated-setup verbs with a sentinel on
  # stderr; every other git call passes through to the real binary captured
  # above at runtime (no host path baked into the file).
  cat > "$shim/git" <<'SH'
#!/usr/bin/env bash
case " $* " in
  *" clone "*|*" checkout "*)
    echo "CLONE-CHECKOUT-STDERR-SENTINEL" >&2
    exit 1
    ;;
esac
exec "$REAL_GIT" "$@"
SH
  chmod +x "$shim/git"
  export REAL_GIT="$real_git"
  PATH="$shim:$PATH" run_mutation_gate
  local gate_status="$status" gate_output="$output"
  unset REAL_GIT
  rm -rf "$shim"
  [ "$gate_status" -eq 2 ] || { echo "$gate_output"; false; }
  [[ "$gate_output" == *"clone/control setup failed"* ]] || { echo "$gate_output"; false; }
  [[ "$gate_output" == *"CLONE-CHECKOUT-STDERR-SENTINEL"* ]] || { echo "$gate_output"; false; }
}

# Pre-fix the control run discarded stderr to /dev/null: a control that failed
# for an environmental reason (missing dep, bad interpreter) skipped as
# "ambiguous" with no trace of the cause. The fix captures the control
# output into the skip warning (the mutant run gets the same capture).
# The wrapper passes the gate's own run_check (PWD is the project) and fails
# ONLY inside the disposable clone, so worst is still pass when control runs.
@test "mutation: control run stderr reaches the skip warning" {
  make_mutation_fixture js
  cat > "$PROJECT_DIR/control-runner.sh" <<'SH'
#!/usr/bin/env bash
if [ "$PWD" = "${CLAUDE_PROJECT_DIR:-}" ]; then
  exit 0
fi
echo "CONTROL-STDERR-SENTINEL" >&2
exit 3
SH
  chmod +x "$PROJECT_DIR/control-runner.sh"
  git -C "$PROJECT_DIR" add control-runner.sh
  git -C "$PROJECT_DIR" commit -q --amend --no-edit
  run env "PROCESS_GATE_TYPECHECK_CMD=true" "PROCESS_GATE_LINT_CMD=true" "PROCESS_GATE_TEST_CMD=./control-runner.sh" "PROCESS_GATE_MUTATION_SPOTCHECK=1" "PROCESS_GATE_MUTATION_TIMEOUT=30" bash -c 'cd "$1" && "$2" --range=HEAD~1..HEAD' _ "$PROJECT_DIR" "$SCRIPT"
  [ "$status" -eq 2 ] || { echo "$output"; false; }
  [[ "$output" == *"isolated control exited 3"* ]] || { echo "$output"; false; }
  [[ "$output" == *"CONTROL-STDERR-SENTINEL"* ]] || { echo "$output"; false; }
}

# Pre-fix the mutant run discarded stderr to /dev/null: a surviving probe that
# printed (missing dep warning, noisy harness) warned as "survived" with no
# trace of what it printed. The fix carries the mutant output into the
# survive warning via `(mutant output: ...)` (the control run gets the same
# capture). The wrapper passes the gate's own run_check (PWD is the project)
# and passes the isolated control (no flip present), then prints a sentinel
# to stderr while still surviving (exit 0) ONLY on the mutant run, detected
# via the flipped `.not.toBe` marker (mirroring mutation-runner.sh logic).
@test "mutation: mutant run stderr reaches the survive warning" {
  make_mutation_fixture js
  cat > "$PROJECT_DIR/mutant-runner.sh" <<'SH'
#!/usr/bin/env bash
if [ "$PWD" = "${CLAUDE_PROJECT_DIR:-}" ]; then
  exit 0
fi
if [ -f tests/a.test.js ] && grep -qF '.not.toBe' tests/a.test.js; then
  echo "MUTANT-STDERR-SENTINEL" >&2
  exit 0
fi
exit 0
SH
  chmod +x "$PROJECT_DIR/mutant-runner.sh"
  git -C "$PROJECT_DIR" add mutant-runner.sh
  git -C "$PROJECT_DIR" commit -q --amend --no-edit
  run env "PROCESS_GATE_TYPECHECK_CMD=true" "PROCESS_GATE_LINT_CMD=true" "PROCESS_GATE_TEST_CMD=./mutant-runner.sh" "PROCESS_GATE_MUTATION_SPOTCHECK=1" "PROCESS_GATE_MUTATION_TIMEOUT=30" bash -c 'cd "$1" && "$2" --range=HEAD~1..HEAD' _ "$PROJECT_DIR" "$SCRIPT"
  [ "$status" -eq 2 ] || { echo "$output"; false; }
  [[ "$output" == *"assertion flip survived"* ]] || { echo "$output"; false; }
  [[ "$output" == *"MUTANT-STDERR-SENTINEL"* ]] || { echo "$output"; false; }
  [[ "$output" == *"(mutant output:"* ]] || { echo "$output"; false; }
}

# --- S3 (C7-F17): the portable runner bounds declared checks without GNU timeout
# GNU `timeout` is normally absent on macOS; pre-portable-runner, run_check
# guarded its ceiling with `command -v timeout` and no fallback, so a sleeping
# declared check ran UNBOUNDED there. Declared checks already route through
# run_with_timeout on main (4871752d); this case pins that the ceiling fires
# with only perl on PATH, using the stub-PATH-dir-holding-neither-binary
# fixture (plan §6). The RED half reconstructs the pre-runner run_check
# in-tree (same driver convention as the DL-P7-08/09 cases above) and proves
# it runs the full sleep unbounded; the GREEN half proves the fixed script
# kills at the ceiling via the perl fallback.
@test "checks: timeout and gtimeout absent, perl present — a sleeping check is killed at the ceiling" {
  command -v perl >/dev/null 2>&1 || skip "perl not installed"
  local skill_dir tb tree
  skill_dir="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
  tb="$(mktemp -d)"
  make_toolbox "$tb" perl sleep
  PATH="$tb" command -v perl    >/dev/null 2>&1 || { echo "perl missing from toolbox"; false; }
  PATH="$tb" command -v sleep   >/dev/null 2>&1 || { echo "sleep missing from toolbox"; false; }
  PATH="$tb" command -v timeout >/dev/null 2>&1 && { echo "timeout leaked"; false; }
  PATH="$tb" command -v gtimeout >/dev/null 2>&1 && { echo "gtimeout leaked"; false; }

  tree="$(mktemp -d)"
  mkdir -p "$tree/scripts/lib"
  cp "$skill_dir/scripts/lib/common.sh" "$skill_dir/scripts/lib/diff-base.sh" "$tree/scripts/lib/"
  # `elif` since spec 054 put the heavy-slot branch in front of this one.
  sed -e 's/^\( *\)\(el\)*if \[ -n "\$PG_TIMEOUT_RUNNER" \]; then$/\1\2if command -v timeout >\/dev\/null 2>\&1; then/' \
      -e 's/run_with_timeout "\$limit"/timeout "$limit"/' \
      "$skill_dir/scripts/check-tests.sh" > "$tree/scripts/check-tests.sh"
  chmod +x "$tree/scripts/check-tests.sh"
  [ "$(grep -cF 'run_with_timeout "$limit"' "$tree/scripts/check-tests.sh")" -eq 0 ] ||
    { grep -nF 'run_with_timeout "$limit"' "$tree/scripts/check-tests.sh"; false; }
  bash -n "$tree/scripts/check-tests.sh"

  # RED: the reconstruction has no fallback, so under the stub PATH the
  # sleeping check runs the full sleep unbounded (else-branch) — no kill
  # message, only the once-only unbounded warn.
  run bash -c "cd '$PROJECT_DIR' && PATH='$tb' PROCESS_GATE_CHECK_TIMEOUT=2 PROCESS_GATE_TYPECHECK_CMD='sleep 6' PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true '$tree/scripts/check-tests.sh' --range=HEAD~1..HEAD"
  local rec_status="$status" rec_output="$output"
  # GREEN: the fixed script kills via the perl fallback at the 2 s ceiling.
  run bash -c "cd '$PROJECT_DIR' && PATH='$tb' PROCESS_GATE_CHECK_TIMEOUT=2 PROCESS_GATE_TYPECHECK_CMD='sleep 6' PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true '$skill_dir/scripts/check-tests.sh' --range=HEAD~1..HEAD"
  local fixed_status="$status" fixed_output="$output"

  rm -rf "$tb" "$tree"

  [ "$rec_status" -eq 2 ] || { echo "$rec_output"; false; }
  [[ "$rec_output" != *"was killed"* ]] || { echo "$rec_output"; false; }
  [[ "$rec_output" == *"UNBOUNDED"* ]] || { echo "$rec_output"; false; }
  [ "$fixed_status" -eq 1 ] || { echo "$fixed_output"; false; }
  [[ "$fixed_output" == *"exceeded 2s and was killed"* ]] || { echo "$fixed_output"; false; }
}

# ---------------------------------------------------------------------------
# Spec 054 H8: only legacy cap 1 can fall back to the timer. A cap-2 setup
# requires a v2 launcher reporting the configured cap and never falls back.
# The launcher stand-in execs this checkout's dispatcher against a sandboxed
# TRELLIS_HOME and slot directory; no real slot is ever touched.

HEAVY_REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../../../.." && pwd -P)"

# heavy_gate_setup SLOTS_JSON [PROCESS_GATE_SLOTS_JSON]
heavy_gate_setup() {
  local sandbox
  sandbox="$(cd "$(mktemp -d "$BATS_TEST_TMPDIR/heavy.XXXXXX")" && pwd -P)"
  export TRELLIS_HOME="$sandbox/trellis-home"
  export TRELLIS_HEAVY_TEST=1 TRELLIS_HEAVY_DIR="$sandbox/slots" TRELLIS_HEAVY_TEST_POLL=0.1
  mkdir -m 700 "$TRELLIS_HOME"
  local gate_slots="${2:+, \"process_gate_slots\": $2}"
  printf '{"heavy_slots": %s%s}\n' "$1" "$gate_slots" > "$TRELLIS_HOME/config.json"
  chmod 600 "$TRELLIS_HOME/config.json"
  printf '#!/bin/bash\nexec %q "$@"\n' "$HEAVY_REPO_ROOT/scripts/trellis" > "$sandbox/trellis"
  chmod 755 "$sandbox/trellis"
  export PROCESS_GATE_HEAVY_LAUNCHER="$sandbox/trellis"
  HEAVY_SANDBOX="$sandbox"
}

@test "H8: a held gate reservation delays the battery without spending its timeout" {
  heavy_gate_setup 1
  "$PROCESS_GATE_HEAVY_LAUNCHER" heavy --lane process-gate -- sh -c "touch '$HEAVY_SANDBOX/ready'; sleep 2" >/dev/null 2>&1 3>&- &
  HEAVY_HOLDER_PID=$!
  local tries=100
  while [ ! -e "$HEAVY_SANDBOX/ready" ] && [ "$tries" -gt 0 ]; do sleep 0.05; tries=$((tries - 1)); done
  [ -e "$HEAVY_SANDBOX/ready" ]
  local start end
  start="$(perl -MTime::HiRes=time -e 'printf "%.3f", time')"
  export PROCESS_GATE_TEST_TIMEOUT=2 PROCESS_GATE_TEST_CMD='sleep 1' PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true
  run_gate
  end="$(perl -MTime::HiRes=time -e 'printf "%.3f", time')"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" != *"heavy-gate-unavailable"* ]] || { echo "$output"; false; }
  # It waited for the holder (about 2 s) and then ran for 1 s under a 2 s limit.
  perl -e 'exit(($ARGV[1] - $ARGV[0]) >= 2.5 ? 0 : 1)' "$start" "$end" || { echo "elapsed too short: $start $end"; false; }
  wait "$HEAVY_HOLDER_PID"
}

@test "H8: a --check refusal (78) falls back with the notice and runs a failing battery once" {
  heavy_gate_setup '"x"'
  export PROCESS_GATE_TEST_CMD="echo run >> '$HEAVY_SANDBOX/count'; exit 1" PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true
  run_gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"process-gate: notice (heavy-gate-unavailable: trellis heavy --check exited 78: "* ]] || { echo "$output"; false; }
  [ "$(wc -l < "$HEAVY_SANDBOX/count")" -eq 1 ] || { cat "$HEAVY_SANDBOX/count"; false; }
}

@test "H8: a missing launcher falls back with the notice" {
  local marker="$PROJECT_DIR/ran"
  export PROCESS_GATE_TEST_CMD=": > '$marker'" PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true
  run_gate
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"process-gate: notice (heavy-gate-unavailable: trellis launcher not found: $PROCESS_GATE_HEAVY_LAUNCHER)"* ]] ||
    { echo "$output"; false; }
  [ -f "$marker" ]
}

@test "H8: a failing battery on the heavy path runs once and blocks" {
  heavy_gate_setup 1
  export PROCESS_GATE_TEST_CMD="echo run >> '$HEAVY_SANDBOX/count'; exit 1" PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true
  run_gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" != *"heavy-gate-unavailable"* ]] || { echo "$output"; false; }
  [ "$(wc -l < "$HEAVY_SANDBOX/count")" -eq 1 ] || { cat "$HEAVY_SANDBOX/count"; false; }
}

heavy_gate_stub() {
  export CHECK_RC="$1" CHECK_LINE="$2" ADMISSION_LOG="$HEAVY_SANDBOX/admission"
  cat > "$PROCESS_GATE_HEAVY_LAUNCHER" <<'SH'
#!/bin/bash
if [ "$2" = --check ]; then
  printf '%s\n' "$CHECK_LINE"
  exit "$CHECK_RC"
fi
printf '%s\n' "$*" >> "$ADMISSION_LOG"
exit 78
SH
}

heavy_gate_expect_block() {
  run_gate
  [ "$status" -eq 1 ] || { echo "$output"; return 1; }
  [[ "$output" == *"heavy-gate-incompatible:"* && "$output" == *"Tests: not run"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"trellis configure"* && "$output" != *"heavy-gate-unavailable"* ]] || { echo "$output"; return 1; }
  [ ! -e "$HEAVY_SANDBOX/count" ] && [ ! -e "$HEAVY_SANDBOX/admission" ]
}

@test "H8: cap 2 blocks a missing, old, failing, or mismatched --check launcher" {
  heavy_gate_setup 1 2
  export PROCESS_GATE_TEST_CMD="echo run >> '$HEAVY_SANDBOX/count'" PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true
  local correct="trellis heavy: ok (heavy_slots=1, heavy_light_slots=4, process_gate_slots=2, process_gate_protocol=2, slots in $TRELLIS_HEAVY_DIR)"
  local legacy="trellis heavy: ok (heavy_slots=1, heavy_light_slots=4, slots in $TRELLIS_HEAVY_DIR)"
  local cases=("$legacy" "${correct/process_gate_slots=2/process_gate_slots=1}" "${correct/process_gate_protocol=2/process_gate_protocol=3}" "${correct}"$'\n'"${correct}") result
  for result in "${cases[@]}"; do
    heavy_gate_stub 0 "$result"
    heavy_gate_expect_block
  done
  heavy_gate_stub 78 'lock setup failed'
  heavy_gate_expect_block
  [[ "$output" == *'lock setup failed'* ]] || { echo "$output"; false; }
  rm "$PROCESS_GATE_HEAVY_LAUNCHER"
  heavy_gate_expect_block
}

@test "H8: cap 2 uses one gated attempt and never retries a run refusal outside heavy" {
  heavy_gate_setup 1 2
  export PROCESS_GATE_TEST_CMD="echo run >> '$HEAVY_SANDBOX/count'" PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true
  heavy_gate_stub 0 "trellis heavy: ok (heavy_slots=1, heavy_light_slots=4, process_gate_slots=2, process_gate_protocol=2, slots in $TRELLIS_HEAVY_DIR)"
  run_gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *'exited 78'* && "$output" != *'heavy-gate-unavailable'* ]] || { echo "$output"; false; }
  [ "$(wc -l < "$ADMISSION_LOG")" -eq 1 ]
  [[ "$(< "$ADMISSION_LOG")" == 'heavy --require-gate-protocol=2 --lane process-gate --timeout '* ]] || false
  [ ! -e "$HEAVY_SANDBOX/count" ]
}

@test "H8: v2 installed check cannot start the battery through an old payload" {
  heavy_gate_setup 1 2
  export PROCESS_GATE_TEST_CMD="echo run >> '$HEAVY_SANDBOX/count'" PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true
  export CHECK_LINE="trellis heavy: ok (heavy_slots=1, heavy_light_slots=4, process_gate_slots=2, process_gate_protocol=2, slots in $TRELLIS_HEAVY_DIR)"
  cat > "$PROCESS_GATE_HEAVY_LAUNCHER" <<'SH'
#!/bin/bash
shift # heavy
if [ "$1" = --check ]; then
  printf '%s\n' "$CHECK_LINE"
  exit 0
fi
while [ "$#" -gt 0 ]; do
  case "$1" in
    --lane|--timeout) shift 2 ;;
    --) shift; exec "$@" ;;
    *)
      printf 'trellis heavy: unexpected argument: %s (put the command after --)\n' "$1" >&2
      printf 'trellis heavy: run: trellis heavy --help\n' >&2
      exit 2 ;;
  esac
done
SH
  heavy_gate_expect_block
  [[ "$output" == *'the heavy payload does not support process_gate_protocol=2'* ]] || { echo "$output"; false; }
}

@test "H8: cap 2 uses launcher home precedence and runs only in the heavy slot" {
  heavy_gate_setup 1 1
  export PROCESS_GATE_TEST_CMD="printf '%s\\n' \"\${TRELLIS_HEAVY_SLOT:-ungated}\" >> '$HEAVY_SANDBOX/count'"
  export PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true
  mv "$TRELLIS_HOME" "$HOME/.trellis"
  printf '{"process_gate_slots":2}\n' > "$HOME/.trellis/config.json"
  mkdir -m 700 "$TRELLIS_HOME"
  (umask 077; printf '{"process_gate_slots":1}\n' > "$TRELLIS_HOME/config.json")

  # Explicit cap 1 wins even when the default is cap 2. A legacy launcher
  # can fail and use the timer, but without the override that must block.
  export PROCESS_GATE_HEAVY_LAUNCHER="$HEAVY_SANDBOX/missing"
  run_gate
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(< "$HEAVY_SANDBOX/count")" = ungated ]
  rm "$HEAVY_SANDBOX/count"
  unset TRELLIS_HOME
  heavy_gate_expect_block

  export PROCESS_GATE_HEAVY_LAUNCHER="$HEAVY_SANDBOX/trellis"
  run_gate
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(< "$HEAVY_SANDBOX/count")" = 0 ]
}

@test "H8: an unreadable explicitly managed cap 2 is not legacy cap 1" {
  heavy_gate_setup 1 2
  export PROCESS_GATE_TEST_CMD="echo run >> '$HEAVY_SANDBOX/count'" PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true
  heavy_gate_stub 0 'trellis heavy: successful legacy check'
  mkdir -m 700 "$HOME/.trellis"
  (umask 077; printf '{}\n' > "$HOME/.trellis/config.json")
  chmod 000 "$TRELLIS_HOME/config.json"
  heavy_gate_expect_block
  [[ "$output" == *"cannot establish process_gate_slots from $TRELLIS_HOME/config.json"* ]] || false
  rm -f "$TRELLIS_HOME/config.json"
  heavy_gate_expect_block
  ln -s "$HOME/.trellis/config.json" "$TRELLIS_HOME/config.json"
  heavy_gate_expect_block
  rm -f "$TRELLIS_HOME/config.json"
  (umask 077; printf '{"process_gate_slots":2' > "$TRELLIS_HOME/config.json")
  heavy_gate_expect_block
}

@test "H8: invalid process_gate_slots normalizes to 1 but cannot select the timer" {
  heavy_gate_setup 1 '"2"'
  export PROCESS_GATE_TEST_CMD="printf '%s\\n' \"\${TRELLIS_HEAVY_SLOT:-ungated}\" >> '$HEAVY_SANDBOX/count'"
  export PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true
  export PROCESS_GATE_HEAVY_LAUNCHER="$HEAVY_SANDBOX/missing"
  heavy_gate_expect_block
  export PROCESS_GATE_HEAVY_LAUNCHER="$HEAVY_SANDBOX/trellis"
  run_gate
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(< "$HEAVY_SANDBOX/count")" = 0 ]
}

@test "H8: argv with spaces and a nonzero exit survive both paths" {
  export PROCESS_GATE_TEST_CMD='echo "slot=${TRELLIS_HEAVY_SLOT-none}"; printf "<%s>" "a b" c; echo; exit 3'
  export PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true
  run_gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"exited 3"* && "$output" == *"<a b><c>"* && "$output" == *"slot=none"* ]] || { echo "fallback: $output"; false; }

  heavy_gate_setup 1
  run_gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"exited 3"* && "$output" == *"<a b><c>"* && "$output" == *"slot=0"* ]] || { echo "heavy: $output"; false; }
}

@test "H8 (F7): heavy launcher that acknowledges protocol but drops workload fails closed" {
  heavy_gate_setup 1 2
  export PROCESS_GATE_TEST_CMD="touch '$HEAVY_SANDBOX/workload-ran'" PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true
  cat > "$PROCESS_GATE_HEAVY_LAUNCHER" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = heavy ] && [ "\${2:-}" = --check ]; then
  printf 'trellis heavy: ok (heavy_slots=1, heavy_light_slots=4, process_gate_slots=2, process_gate_protocol=2, slots in %s)\n' "$TRELLIS_HEAVY_DIR"
  exit 0
fi
exit 0
SH
  chmod +x "$PROCESS_GATE_HEAVY_LAUNCHER"
  run_gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"Tests: not run"* ]] || { echo "$output"; false; }
  [ ! -e "$HEAVY_SANDBOX/workload-ran" ]
}

# ---------------------------------------------------------------------------
# P45: Fast JS/TS binary auto-detection + concurrent typecheck/lint/tests

@test "P45: fast JS/TS binary fallback prioritizes tsrs -> tsgo -> tsc and oxlint -> biome -> eslint" {
  local log="$PROJECT_DIR/invocations.log"
  mkdir -p "$PROJECT_DIR/node_modules/.bin"
  printf '%s\n' '{"name":"fixture","scripts":{"test":"true"}}' > "$PROJECT_DIR/package.json"
  printf '%s\n' '{}' > "$PROJECT_DIR/package-lock.json"
  printf '%s\n' '{}' > "$PROJECT_DIR/tsconfig.json"
  printf '%s\n' '{}' > "$PROJECT_DIR/.oxlintrc.json"
  printf '%s\n' '{}' > "$PROJECT_DIR/biome.json"
  printf '%s\n' '{}' > "$PROJECT_DIR/eslint.config.js"

  local tool
  for tool in tsrs tsgo tsc oxlint biome eslint; do
    printf '#!/usr/bin/env bash\nprintf "%s:%%s\\n" "$*" >> %q\n' "$tool" "$log" > "$PROJECT_DIR/node_modules/.bin/$tool"
    chmod +x "$PROJECT_DIR/node_modules/.bin/$tool"
  done

  : > "$log"
  run_gate
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -Fxq 'tsrs:--noEmit' "$log"
  grep -Fxq 'oxlint:' "$log"

  rm -f "$PROJECT_DIR/node_modules/.bin/tsrs" "$PROJECT_DIR/node_modules/.bin/oxlint"
  : > "$log"
  run_gate
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -Fxq 'tsgo:--noEmit' "$log"
  grep -Fxq 'biome:check .' "$log"

  rm -f "$PROJECT_DIR/node_modules/.bin/tsgo" "$PROJECT_DIR/node_modules/.bin/biome"
  : > "$log"
  run_gate
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -Fxq 'tsc:--noEmit' "$log"
  grep -Fxq 'eslint:. --quiet' "$log"

  # Configured without local binaries WARNs, never false-BLOCKs.
  rm -rf "$PROJECT_DIR/node_modules"
  run_gate
  [ "$status" -eq 2 ] || { echo "$output"; false; }
}

@test "P45: typecheck, lint, and tests run concurrently while preserving deterministic finding order" {
  local barrier="$BATS_TEST_TMPDIR/p45-barrier"
  mkdir -p "$barrier"
  # 3-way rendezvous barrier: if any stage waited for an earlier stage to finish before
  # starting, none could observe all three markers simultaneously. Have tests exit first,
  # lint second, and typecheck last to verify output order is independent of completion order.
  export PROCESS_GATE_TYPECHECK_CMD=": > '$barrier/tc'; i=0; until [ -f '$barrier/lint' ] && [ -f '$barrier/test' ]; do i=\$((i+1)); [ \"\$i\" -lt 200 ] || exit 99; perl -e 'select(undef,undef,undef,0.05)'; done; perl -e 'select(undef,undef,undef,0.10)'; echo tc-fail; exit 2"
  export PROCESS_GATE_LINT_CMD=": > '$barrier/lint'; i=0; until [ -f '$barrier/tc' ] && [ -f '$barrier/test' ]; do i=\$((i+1)); [ \"\$i\" -lt 200 ] || exit 99; perl -e 'select(undef,undef,undef,0.05)'; done; perl -e 'select(undef,undef,undef,0.05)'; echo lint-fail; exit 3"
  export PROCESS_GATE_TEST_CMD=": > '$barrier/test'; i=0; until [ -f '$barrier/tc' ] && [ -f '$barrier/lint' ]; do i=\$((i+1)); [ \"\$i\" -lt 200 ] || exit 99; perl -e 'select(undef,undef,undef,0.05)'; done; echo test-fail; exit 4"
  run_gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" != *'exited 99'* ]] || { echo "stages did not overlap concurrently: $output"; false; }
  local order
  order="$(printf '%s\n' "$output" | grep -E '^  (typecheck|lint|tests): `.*` exited ' | awk -F: '{print $1}' | tr -d ' ' | paste -sd',' -)"
  [ "$order" = "typecheck,lint,tests" ] || { echo "order=$order; $output"; false; }
}

fixture_commit() {
  git -C "$PROJECT_DIR" add -A && git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -qm fixture
}

@test "tombstones distinguish touched absence sweeps from live contracts in a nested project" {
  export PROCESS_GATE_TYPECHECK_CMD=: PROCESS_GATE_LINT_CMD=: PROCESS_GATE_TEST_CMD=:
  local project="$PROJECT_DIR/app" policy=.claude/skills/process-gate-local/tombstone-tests.denylist probe n=0
  mkdir -p "$project/${policy%/*}" "$project/tests"
  printf '%s\n' 'app/tests/credentials.bats' > "$project/$policy"
  printf '@test "retired ID" {\n  run git grep -q OLD_ID\n  [ "$status" -eq 1 ]\n  run ! git -C "$REPO" grep -q OLD_ID\n}\n\n@test "untouched sibling" {\n  ! git grep -q UNTOUCHED\n}\n\n@test "runtime check removed" {\n  [ -s "$receipt" ]\n  ! git grep -q ANOTHER_RETIRED_ID\n}\n' > "$project/tests/retired.bats"
  fixture_commit
  perl -ni -e 's/OLD_ID/OTHER_ID/; print unless /receipt/' "$project/tests/retired.bats"
  printf '@test "no credential tracked" {\n  ! git grep -q PRIVATE_KEY\n}\n' > "$project/tests/credentials.bats"
  printf '%s\n' 'app/tests/retired.bats' > "$project/$policy"
  awk '/^@test "render: check-slop exiting nonzero/ { copy=1 } copy; copy && /^}$/ { exit }' \
    "$BATS_TEST_DIRNAME/run-all-mode.bats" > "$project/tests/runtime.bats"
  [ -s "$project/tests/runtime.bats" ]
  for probe in 'git grep -L REQUIRED' 'git ls-files | xargs grep --files-without-match REQUIRED' \
    'git ls-files | xargs grep RETIRED | grep -L REQUIRED' 'git ls-files | grep -vE "^(core|docs)/"' \
    'git -C "$FIXTURE" grep -q RETIRED' 'git -C "$BATS_TEST_TMPDIR/repo" grep -q RETIRED'; do
    printf '@test "contract %d" {\n  hits="$(%s)"\n  [ -z "$hits" ]\n}\n' "$((++n))" "$probe"
  done > "$project/tests/contracts.bats"
  # First block and tracked-file helper lifted from the retired no-legacy-herdr.bats.
  cat > "$project/no-legacy-herdr.bats" <<'BATS'
live_files() {
  git -C "$REPO_ROOT" ls-files -- core-rules scripts .pi AGENT_PI_SETUP.md gotchas.md docs \
    ':!docs/UPGRADING.md' ':!docs/adr' ':!docs/specs' ':!docs/plans'
}

BATS
  printf '%s\n' '@test "no live file calls the old herdr CLI" {' >> "$project/no-legacy-herdr.bats"
  cat >> "$project/no-legacy-herdr.bats" <<'BATS'
  local hits
  hits="$(cd "$REPO_ROOT" && live_files | xargs grep -nIE '\bherdr (pane|agent|tab|workspace|machine|server)\b' -- 2>/dev/null |
    grep -vE '^(scripts/tests/no-legacy-herdr\.bats|core-rules/skills/herdr-foreman/tests/foreman-start-hc\.bats|core-rules/hooks/tests/pi-review-route\.bats):' || true)"
  [ -z "$hits" ] || { echo "$hits"; false; }
}
BATS
  fixture_commit
  : > "$project/tests/retired.bats" # The working copy is not the range head.
  export CLAUDE_PROJECT_DIR="$project"
  run_gate
  [ "$status" -eq 2 ] || { echo "$output"; false; }
  [ "$(printf '%s\n' "$output" | awk '/possible tombstone test/ { print $5; if ($0 !~ /only checks absence in tracked source/) print $0 }')" = $'app/no-legacy-herdr.bats:6:\napp/tests/retired.bats:1:\napp/tests/retired.bats:11:' ] || { echo "$output"; false; }
  run_gate --range=HEAD~1..HEAD --tag-push
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run_gate --range=HEAD..HEAD
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "a release tag refuses while the quarantine list at the tagged commit has an expired entry (Spec 087 W15)" {
  local attachment="$PROJECT_DIR/.claude/skills/process-gate-local"
  mkdir -p "$attachment"
  printf '%s\n' PROCESS_GATE_TYPECHECK_CMD=: PROCESS_GATE_LINT_CMD=: PROCESS_GATE_TEST_CMD=: > "$attachment/local.config.sh"
  # Dates relative to the system clock, which is the only date the gate reads.
  day() { python3 -I -c 'import datetime, sys; print(datetime.datetime.now(datetime.timezone.utc).date() + datetime.timedelta(days=int(sys.argv[1])))' "$1"; }
  printf 'tests/a.bats::slow test\ttiming\t%s\t%s\n' "$(day -5)" "$(day 5)" > "$attachment/quarantine.tsv"
  fixture_commit
  echo change > "$PROJECT_DIR/notes.txt"
  fixture_commit
  run_gate --range=HEAD~1..HEAD --tag-push
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  printf 'tests/a.bats::slow test\ttiming\t%s\t%s\n' "$(day -10)" "$(day -1)" > "$attachment/quarantine.tsv"
  fixture_commit
  echo change2 > "$PROJECT_DIR/notes.txt"
  fixture_commit
  # A caller-supplied date cannot move the clock back past the expiry.
  TRELLIS_TODAY=2000-01-01 run_gate --range=HEAD~1..HEAD --tag-push
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"quarantine list .claude/skills/process-gate-local/quarantine.tsv blocks the release tag: expired: tests/a.bats::slow test ($(day -1))"* ]] || { echo "$output"; false; }
  # An ordinary push is not a release: the list does not block it.
  run_gate --range=HEAD~1..HEAD
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "the quarantine gate fails closed on a range it cannot resolve, except on a plain push (Spec 087 W15)" {
  local attachment="$PROJECT_DIR/.claude/skills/process-gate-local" mode
  mkdir -p "$attachment"
  printf '%s\n' PROCESS_GATE_TYPECHECK_CMD=: PROCESS_GATE_LINT_CMD=: PROCESS_GATE_TEST_CMD=: > "$attachment/local.config.sh"
  day() { python3 -I -c 'import datetime, sys; print(datetime.datetime.now(datetime.timezone.utc).date() + datetime.timedelta(days=int(sys.argv[1])))' "$1"; }
  printf 'tests/a.bats::slow test\ttiming\t%s\t%s\n' "$(day -10)" "$(day -1)" > "$attachment/quarantine.tsv"
  fixture_commit
  # Merge and checks need the base to see what changed: an unresolvable one fails.
  for mode in merge checks; do
    run_gate --range=missing-base..HEAD --mode=$mode
    [ "$status" -eq 1 ] && [[ "$output" == *"quarantine list: cannot resolve the base of missing-base..HEAD"* ]] || { echo "$mode: $output"; false; }
  done
  # An unresolvable head fails, whatever else resolves.
  run_gate --range=HEAD..missing-head --mode=merge
  [ "$status" -eq 1 ] && [[ "$output" == *"quarantine list: cannot resolve the head of HEAD..missing-head"* ]] || { echo "$output"; false; }
  # A release tag judges the list at the head even when the base is unknown.
  run_gate --range=missing-base..HEAD --tag-push
  [ "$status" -eq 1 ] && [[ "$output" == *"blocks the release tag: expired: tests/a.bats::slow test"* ]] || { echo "$output"; false; }
  # A plain push is not protected: the row's own notice makes it a warning.
  run_gate --range=missing-base..HEAD --mode=push
  [ "$status" -eq 2 ] && [[ "$output" != *"quarantine list"* ]] || { echo "$output"; false; }
}

@test "merge mode: the quarantine list changes only alone, and its 2% cap counts the suite this run ran (Spec 087 W15)" {
  local attachment="$PROJECT_DIR/.claude/skills/process-gate-local"
  mkdir -p "$attachment"
  day() { python3 -I -c 'import datetime, sys; print(datetime.datetime.now(datetime.timezone.utc).date() + datetime.timedelta(days=int(sys.argv[1])))' "$1"; }
  # A 100-test TAP suite: the cap is 2 entries.
  printf 'echo 1..100\nfor i in $(seq 100); do echo "ok $i t$i"; done\n' > "$PROJECT_DIR/tap.sh"
  printf '%s\n' PROCESS_GATE_TYPECHECK_CMD=: PROCESS_GATE_LINT_CMD=: "PROCESS_GATE_TEST_CMD='bash tap.sh'" \
    > "$attachment/local.config.sh"
  fixture_commit
  entry() { printf 'tests/a.bats::t%s\ttiming\t%s\t%s\n' "$1" "$(day -1)" "$(day 5)"; }
  # Alone, two entries: fine.
  { entry 1; entry 2; } > "$attachment/quarantine.tsv"
  fixture_commit
  run_gate --range=HEAD~1..HEAD --mode=merge
  [[ "$output" != *"quarantine list"* ]] || { echo "$output"; false; }
  # Alone, three entries in a 100-test suite: over the 2% cap.
  entry 3 >> "$attachment/quarantine.tsv"
  fixture_commit
  run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 1 ] && [[ "$output" == *"quarantine list .claude/skills/process-gate-local/quarantine.tsv is invalid: 3 entries exceed the cap of 2"* ]] || { echo "$output"; false; }
  # With another file in the same change.
  : > "$attachment/quarantine.tsv"
  echo code > "$PROJECT_DIR/code.txt"
  fixture_commit
  run_gate --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 1 ] && [[ "$output" == *"quarantine list must change in its own PR"* ]] || { echo "$output"; false; }
  # A push is not judged on it.
  run_gate --range=HEAD~1..HEAD --mode=push
  [[ "$output" != *"quarantine list must change"* ]] || { echo "$output"; false; }
}

@test "large +9000 test diff passes without any budget finding and ignores legacy budget config and env" {
  mkdir -p "$PROJECT_DIR/tests"
  local attachment="$PROJECT_DIR/.claude/skills/process-gate-local"
  mkdir -p "$attachment"
  printf '%s\n' \
    PROCESS_GATE_TYPECHECK_CMD=: \
    PROCESS_GATE_LINT_CMD=: \
    PROCESS_GATE_TEST_CMD=: \
    PROCESS_GATE_TEST_NET_BUDGET=10 \
    PROCESS_GATE_TEST_NET_BUDGET_MODE=block \
    > "$attachment/local.config.sh"
  fixture_commit

  perl -e 'print "it(\"case $_\", () => {});\n" for 1..9000' > "$PROJECT_DIR/tests/big.test.ts"
  fixture_commit

  run_gate
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" != *"exceeds budget"* && "$output" != *"BUDGET"* ]] || { echo "$output"; false; }

  PROCESS_GATE_TEST_NET_BUDGET=5 PROCESS_GATE_TEST_NET_BUDGET_MODE=block run_gate
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" != *"exceeds budget"* && "$output" != *"BUDGET"* ]] || { echo "$output"; false; }
}

# =========================================================================
# Stop deferral guard (option A, 2026-12-08): a Stop that deferred checks to
# the push gate records an unverified last-verified.json; the gate refuses
# the head it speaks for until it has run and passed what was deferred.
# =========================================================================

# seed_stop_deferral <tree_clean> <head> <name>... — write the record
# stop-verify writes (core-rules/hooks/lib/deps-heavy.sh).
seed_stop_deferral() {
  local clean="$1" head="$2" dir="$PROJECT_DIR/.git/trellis-local"
  shift 2
  mkdir -p "$dir" && chmod 700 "$dir"
  printf '%s\0' "$@" | jq -Rsc --arg head "$head" --argjson clean "$clean" '
    (split("\u0000") | .[:-1]) as $names |
    {schema_version: 1, head: $head, tree_fingerprint: ($head + " " + ("0" * 64)), stop_key: "", checks_run: 0,
     commands: [], harness: "claude", verified_at: "", unverified: "deferred to the push gate", deferred: $names, tree_clean: $clean}' \
    > "$dir/last-verified.json"
  chmod 600 "$dir/last-verified.json"
}

@test "stop deferral guard: a deferred receipt on the pushed head refuses a gate that did not run its tests, and admits one that ran and passed them" {
  seed_stop_deferral true "$(git -C "$PROJECT_DIR" rev-parse HEAD)" 'package test script'
  # Nothing declared or detected: the gate would warn and admit the push.
  run_gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *'stop deferral: the last Stop on'*'deferred package test script to the push gate'*'did not run and pass tests'* ]] || { echo "$output"; false; }
  [ "$(printf '%s\n' "$output" | grep -c 'tests: stop deferral:')" -eq 1 ] || { echo "duplicate stop deferral finding: $output"; false; }
  # The gate runs the suite and it passes: admitted.
  PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true run_gate
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" != *'stop deferral'* ]] || { echo "$output"; false; }
  # A failing suite still fails, as the gate's own failure.
  PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=false run_gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *'did not run and pass tests'* ]] || { echo "$output"; false; }
  [ "$(printf '%s\n' "$output" | grep -c 'tests: stop deferral:')" -eq 1 ] || { echo "duplicate stop deferral finding: $output"; false; }
}

@test "stop deferral guard: binds only a clean-tree record for the pushed head" {
  local head base
  head="$(git -C "$PROJECT_DIR" rev-parse HEAD)" base="$(git -C "$PROJECT_DIR" rev-parse HEAD~1)"
  # No record: an undeclared suite warns as before.
  run_gate
  [ "$status" -eq 2 ] && [[ "$output" != *'stop deferral'* ]] || { echo "$output"; false; }
  # A record for another head does not speak for this push.
  seed_stop_deferral true "$base" 'package test script'
  run_gate
  [ "$status" -eq 2 ] && [[ "$output" != *'stop deferral'* ]] || { echo "$output"; false; }
  # A Stop that saw uncommitted changes deferred checks for them, not for the
  # head commit itself.
  seed_stop_deferral false "$head" 'package test script'
  run_gate
  [ "$status" -eq 2 ] && [[ "$output" != *'stop deferral'* ]] || { echo "$output"; false; }
  # A verified or no-checks record never binds.
  jq -c '{schema_version: 1, head: .head, tree_fingerprint: .tree_fingerprint, stop_key: "", checks_run: 0, commands: [], harness: "claude", verified_at: "", unverified: "no checks configured"}' \
    "$PROJECT_DIR/.git/trellis-local/last-verified.json" > "$BATS_TEST_TMPDIR/lv.json"
  cat "$BATS_TEST_TMPDIR/lv.json" > "$PROJECT_DIR/.git/trellis-local/last-verified.json"
  run_gate
  [ "$status" -eq 2 ] && [[ "$output" != *'stop deferral'* ]] || { echo "$output"; false; }
}

# seed_stop_escape <tree_clean> <head> — the escaped record stop-verify writes
# on a second consecutive block of the same file set (B-ESC, deps-heavy.sh).
seed_stop_escape() {
  local dir="$PROJECT_DIR/.git/trellis-local"
  mkdir -p "$dir" && chmod 700 "$dir"
  jq -nc --arg head "$2" --argjson clean "$1" '
    {schema_version: 1, head: $head, tree_fingerprint: ($head + " " + ("0" * 64)), stop_key: "", checks_run: 0,
     commands: [], harness: "claude", verified_at: "", unverified: "escaped after 2 blocks",
     block_reason: "typecheck (tsc): error TS1005", tree_clean: $clean}' > "$dir/last-verified.json"
  chmod 600 "$dir/last-verified.json"
}

@test "stop escape guard: a push of a head an escaped record speaks for is refused before any check runs" {
  local head base ran="$BATS_TEST_TMPDIR/ran"
  head="$(git -C "$PROJECT_DIR" rev-parse HEAD)" base="$(git -C "$PROJECT_DIR" rev-parse HEAD~1)"
  seed_stop_escape true "$head"
  PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD="touch '$ran'" run_gate --range=HEAD~1..HEAD --mode=push
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"tests: stop escape: the last Stop on ${head:0:12} recorded unverified status 'escaped after 2 blocks'"* ]] || { echo "$output"; false; }
  [[ "$output" == *'Tests: not run'* ]] || { echo "$output"; false; }
  [ ! -e "$ran" ] || { echo "tests ran despite the escape"; false; }
  # Merge mode does not read the author's Stop record.
  PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true run_gate --range=HEAD~1..HEAD
  [ "$status" -eq 0 ] && [[ "$output" != *'stop escape'* ]] || { echo "$output"; false; }
  # A Stop that saw uncommitted changes, or a record for another head, does
  # not speak for the pushed commit.
  seed_stop_escape false "$head"
  PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true run_gate --range=HEAD~1..HEAD --mode=push
  [ "$status" -eq 0 ] && [[ "$output" != *'stop escape'* ]] || { echo "$output"; false; }
  seed_stop_escape true "$base"
  PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true run_gate --range=HEAD~1..HEAD --mode=push
  [ "$status" -eq 0 ] && [[ "$output" != *'stop escape'* ]] || { echo "$output"; false; }
  # A later verified Stop replaces the record and lifts the refusal.
  jq -c '{schema_version: 1, head: .head, tree_fingerprint: .tree_fingerprint, stop_key: "k", checks_run: 2, commands: ["a", "b"], harness: "claude", verified_at: ""}' \
    <(jq -nc --arg head "$head" '{head: $head, tree_fingerprint: ($head + " x")}') > "$PROJECT_DIR/.git/trellis-local/last-verified.json"
  PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true run_gate --range=HEAD~1..HEAD --mode=push
  [ "$status" -eq 0 ] && [[ "$output" != *'stop escape'* ]] || { echo "$output"; false; }
  # An unreadable record fails closed.
  printf '{corrupt\n' > "$PROJECT_DIR/.git/trellis-local/last-verified.json"
  PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true run_gate --range=HEAD~1..HEAD --mode=push
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *'tests: stop escape:'*'unreadable last-verified.json'* ]] || { echo "$output"; false; }
}

@test "stop escape guard: a non-object record or a trellis-local that is not a real directory refuses the push" {
  local value no_py="$BATS_TEST_TMPDIR/no-py" dir="$PROJECT_DIR/.git/trellis-local"
  mkdir -p "$no_py" "$dir" && chmod 700 "$dir"
  printf '#!/bin/sh\nexit 127\n' > "$no_py/python3"
  chmod +x "$no_py/python3"
  # Valid JSON that is not an object is as unreadable as corrupt JSON, read by
  # python3 or, without it, by jq.
  for value in '[]' 'null' '"ok"' '123'; do
    printf '%s\n' "$value" > "$dir/last-verified.json"
    PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true run_gate --range=HEAD~1..HEAD --mode=push
    [ "$status" -eq 1 ] && [[ "$output" == *'tests: stop escape:'*'unreadable last-verified.json'* ]] || { echo "python $value: $output"; false; }
    PATH="$no_py:$PATH" PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true run_gate --range=HEAD~1..HEAD --mode=push
    [ "$status" -eq 1 ] && [[ "$output" == *'tests: stop escape:'*'unreadable last-verified.json'* ]] || { echo "jq $value: $output"; false; }
  done
  # A trellis-local that is a regular file, or a symlink (even to an empty
  # directory), hides the Stop's record: refuse instead of reading it as absent.
  rm -rf "$dir"
  : > "$dir"
  PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true run_gate --range=HEAD~1..HEAD --mode=push
  [ "$status" -eq 1 ] && [[ "$output" == *'tests: stop escape:'*'unreadable trellis-local directory'* ]] || { echo "file: $output"; false; }
  rm -f "$dir"
  mkdir -p "$BATS_TEST_TMPDIR/empty-local"
  ln -s "$BATS_TEST_TMPDIR/empty-local" "$dir"
  PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true run_gate --range=HEAD~1..HEAD --mode=push
  [ "$status" -eq 1 ] && [[ "$output" == *'tests: stop escape:'*'unreadable trellis-local directory'* ]] || { echo "symlink: $output"; false; }
  # With no trellis-local at all there is no record and nothing to refuse.
  rm -f "$dir"
  PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true run_gate --range=HEAD~1..HEAD --mode=push
  [ "$status" -eq 0 ] && [[ "$output" != *'stop escape'* ]] || { echo "absent: $output"; false; }
}

@test "stop deferral guard: a deferred typecheck or lint needs that stage to run, and a malformed record binds as a generic deferral" {
  local head
  head="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  seed_stop_deferral true "$head" 'typecheck (tsc)' 'lint (eslint)'
  PROCESS_GATE_TEST_CMD=true run_gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *'did not run and pass typecheck, lint for that head'* ]] || { echo "$output"; false; }
  PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true run_gate
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  # Claims a deferral for this head but names nothing: tests are owed.
  jq -c '.deferred = []' "$PROJECT_DIR/.git/trellis-local/last-verified.json" > "$BATS_TEST_TMPDIR/lv.json"
  cat "$BATS_TEST_TMPDIR/lv.json" > "$PROJECT_DIR/.git/trellis-local/last-verified.json"
  run_gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *'deferred checks (malformed deferred record) to the push gate'* ]] || { echo "$output"; false; }
  [ "$(printf '%s\n' "$output" | grep -c 'tests: stop deferral:')" -eq 1 ] || { echo "duplicate stop deferral finding: $output"; false; }
}

@test "stop deferral guard: incomplete autodetection refuses both plain partial and narrowed-receipt runs" {
  printf '{"name":"multi","scripts":{"test":"exit 0"}}\n' > "$PROJECT_DIR/package.json"
  printf '{"lockfileVersion":3}\n' > "$PROJECT_DIR/package-lock.json"
  printf '[package]\nname = "fx"\nversion = "0.1.0"\n' > "$PROJECT_DIR/Cargo.toml"
  printf '{"gate":{"verdict_reuse":false}}\n' > "$PROJECT_DIR/.trellis.json"
  git -C "$PROJECT_DIR" add package.json package-lock.json Cargo.toml .trellis.json
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -qm multi-base
  printf 'x = 1\n' > "$PROJECT_DIR/app.js"
  git -C "$PROJECT_DIR" add app.js
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -qm multi-head
  local shim="$BATS_TEST_TMPDIR/npm-shim"
  mkdir -p "$shim"
  cat > "$shim/npm" <<'SH'
#!/bin/sh
if [ "${EMIT_NARROWED:-0}" = 1 ] && [ -n "${PG_TESTS_RECEIPT_FILE:-}" ]; then
  printf 'PG_TESTS_RECEIPT narrowed 1\n' > "$PG_TESTS_RECEIPT_FILE"
fi
exit 0
SH
  chmod +x "$shim/npm"
  seed_stop_deferral true "$(git -C "$PROJECT_DIR" rev-parse HEAD)" 'package test script' 'cargo test'
  # Narrowed receipt from an incomplete autodetected run must downgrade to partial and refuse.
  PATH="$shim:$PATH" EMIT_NARROWED=1 run_gate --range=HEAD~1..HEAD --mode=push
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *'Tests: partial'* ]] || { echo "$output"; false; }
  [[ "$output" == *'tests: stop deferral:'*'did not run and pass tests'* ]] || { echo "$output"; false; }
  [ "$(printf '%s\n' "$output" | grep -c 'tests: stop deferral:')" -eq 1 ] || { echo "$output"; false; }
  # Plain partial scope from incomplete autodetection must also refuse.
  PATH="$shim:$PATH" EMIT_NARROWED=0 run_gate --range=HEAD~1..HEAD --mode=push
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *'Tests: partial'* ]] || { echo "$output"; false; }
  [[ "$output" == *'tests: stop deferral:'*'did not run and pass tests'* ]] || { echo "$output"; false; }
  [ "$(printf '%s\n' "$output" | grep -c 'tests: stop deferral:')" -eq 1 ] || { echo "$output"; false; }
  # Pin the guard-side pg_autodetect_complete check independently of the scope
  # downgrade so reverting either half of the fix fails this test.
  run bash -c '
    set -euo pipefail
    eval "$(awk "/^pg_stop_deferred_names\\(\\)/,/^}/; /^pg_stop_deferral_guard\\(\\)/,/^}/" "$1")"
    PROJECT_DIR="$2"
    docs_head="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
    pg_tests_passed=1; pg_typecheck_passed=0; pg_lint_passed=0
    docs_only_files=""; release_metadata_class=""; static_checks_in_battery=""; PG_REUSED_VERDICT=""
    pg_autodetect_complete=0; tests_scope="narrowed: 1 selected"; findings=(); worst=pass
    pg_stop_deferral_guard
    [ "$worst" = fail ] || { echo "guard admitted incomplete autodetect: worst=$worst finding=$pg_deferral_finding"; exit 1; }
    [[ "$pg_deferral_finding" == *"did not run and pass tests"* ]] || { echo "unexpected finding: $pg_deferral_finding"; exit 1; }
    pg_autodetect_complete=1; tests_scope="narrowed: 1 selected"; findings=(); worst=pass
    pg_stop_deferral_guard
    [ "$worst" = pass ] && [ -z "$pg_deferral_finding" ] || { echo "control refused: worst=$worst finding=$pg_deferral_finding"; exit 1; }
  ' _ "$SCRIPT" "$PROJECT_DIR"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "stop deferral guard: deferred Go vet and golangci-lint require typecheck and lint stages" {
  local head
  head="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  seed_stop_deferral true "$head" 'Go vet and golangci-lint'
  PROCESS_GATE_TEST_CMD=true run_gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *'did not run and pass typecheck, lint for that head'* ]] || { echo "$output"; false; }
  [ "$(printf '%s\n' "$output" | grep -c 'tests: stop deferral:')" -eq 1 ] || { echo "$output"; false; }
  PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true run_gate
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" != *'stop deferral'* ]] || { echo "$output"; false; }

  seed_stop_deferral true "$head" 'Go vet and tests'
  PROCESS_GATE_TEST_CMD=true run_gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *'did not run and pass typecheck for that head'* ]] || { echo "$output"; false; }
  PROCESS_GATE_TYPECHECK_CMD=true run_gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *'did not run and pass tests for that head'* ]] || { echo "$output"; false; }
  PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true run_gate
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" != *'stop deferral'* ]] || { echo "$output"; false; }
}

@test "stop deferral guard: Go multi-package and manifest deferrals admit push without golangci-lint and require lint when installed" {
  local core_root trellis_root tb shim_go shim_lint stop_claude stop_codex cmd src head h hook sid record="$BATS_TEST_TMPDIR/lv-before.json"
  core_root="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd -P)"
  trellis_root="$(cd "$core_root/.." && pwd -P)"
  stop_claude="$core_root/hooks/stop-verify.sh"
  stop_codex="$core_root/codex/hooks/stop-verify.sh"
  tb="$BATS_TEST_TMPDIR/go-tb"
  shim_go="$BATS_TEST_TMPDIR/go-shim"
  shim_lint="$BATS_TEST_TMPDIR/golangci-shim"
  mkdir -p "$tb" "$shim_go" "$shim_lint" "$BATS_TEST_TMPDIR/th"
  chmod 700 "$BATS_TEST_TMPDIR/th"
  for cmd in bash sh test [ echo printf grep sed awk cat head tail mktemp date git basename dirname readlink realpath pwd id stat rm rmdir mv cp mkdir chmod ls tr cut sort uniq wc env jq perl od cksum shasum sha256sum openssl find uname ps kill sleep true false touch ln comm diff xargs; do
    src="$(command -v "$cmd" 2>/dev/null || true)"
    case "$src" in /*) ln -s "$src" "$tb/$cmd" ;; esac
  done
  if [ -x /opt/homebrew/bin/python3 ]; then
    ln -s /opt/homebrew/bin/python3 "$tb/python3"
  else
    src="$(command -v python3 2>/dev/null || true)"
    case "$src" in /*) ln -s "$src" "$tb/python3" ;; esac
  fi
  printf '#!/bin/sh\nexit 0\n' > "$shim_go/go"
  printf '#!/bin/sh\nexit 0\n' > "$shim_lint/golangci-lint"
  chmod +x "$shim_go/go" "$shim_lint/golangci-lint"
  ! PATH="$shim_go:$tb" command -v golangci-lint >/dev/null 2>&1 || { echo "golangci-lint leaked"; false; }

  mkdir -p "$PROJECT_DIR/pkg/a" "$PROJECT_DIR/pkg/b" "$PROJECT_DIR/.claude" "$PROJECT_DIR/.codex"
  printf '[]\n' > "$PROJECT_DIR/.claude/todos.json"
  printf '[]\n' > "$PROJECT_DIR/.codex/todos.json"
  printf '/.claude/\n/.codex/\n' >> "$PROJECT_DIR/.git/info/exclude"
  printf 'module example.invalid/fx\n\ngo 1.22\n' > "$PROJECT_DIR/go.mod"
  printf 'package a\n' > "$PROJECT_DIR/pkg/a/a.go"
  printf 'package b\n' > "$PROJECT_DIR/pkg/b/b.go"
  printf '{"gate":{"verdict_reuse":false}}\n' > "$PROJECT_DIR/.trellis.json"
  git -C "$PROJECT_DIR" add go.mod pkg .trellis.json
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -qm go-base

  # record_before — the last recorded Stop saw the tree as it is now; each
  # Stop below starts from that record, so the commits after it are known.
  record_before() {
    rm -rf "$PROJECT_DIR/.git/trellis-local"
    bash -c 'source "$1"; fp=$(_se_tree_fingerprint "$2" "") && _se_last_verified_write "$2" "$fp" claude 1 "" "" "go vet"' \
      _ "$core_root/hooks/lib/deps.sh" "$PROJECT_DIR"
    cp "$PROJECT_DIR/.git/trellis-local/last-verified.json" "$record"
  }
  restore_record() {
    rm -rf "$PROJECT_DIR/.git/trellis-local"
    mkdir -m 700 "$PROJECT_DIR/.git/trellis-local"
    cp "$record" "$PROJECT_DIR/.git/trellis-local/last-verified.json"
    chmod 600 "$PROJECT_DIR/.git/trellis-local/last-verified.json"
  }

  # 1) Multi-package Go edit committed cleanly in a turn.
  record_before
  printf '\nconst A = 1\n' >> "$PROJECT_DIR/pkg/a/a.go"
  printf '\nconst B = 2\n' >> "$PROJECT_DIR/pkg/b/b.go"
  git -C "$PROJECT_DIR" add pkg
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -qm go-multi
  head="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  # With golangci-lint ABSENT: Stop records typecheck (go vet) (both adapters) and push gate admits when vet + tests pass.
  for h in claude codex; do
    restore_record
    if [ "$h" = claude ]; then hook="$stop_claude"; sid="s-multi-claude-absent"; else hook="$stop_codex"; sid="s-multi-codex-absent"; fi
    run env PATH="$shim_go:$tb" TRELLIS_ROOT="$trellis_root" CLAUDE_PROJECT_DIR="$PROJECT_DIR" CODEX_PROJECT_DIR="$PROJECT_DIR" \
      TRELLIS_HOME="$BATS_TEST_TMPDIR/th" bash "$hook" <<<"$(jq -nc --arg sid "$sid" '{session_id:$sid}')"
    [ "$status" -eq 0 ] || { echo "$h absent multi: $output"; false; }
    jq -e --arg head "$head" '.unverified == "deferred to the push gate" and .tree_clean == true and .head == $head and .deferred == ["typecheck (go vet)","go test"]' \
      "$PROJECT_DIR/.git/trellis-local/last-verified.json" >/dev/null \
      || { echo "$h absent multi output=$output lv=$(cat "$PROJECT_DIR/.git/trellis-local/last-verified.json" 2>&1)"; false; }
  done
  PATH="$shim_go:$tb" run_gate --range=HEAD~1..HEAD
  [ "$status" -eq 2 ] || { echo "absent multi push gate refused: status=$status output=$output"; false; }
  [[ "$output" == *'Tests: full'* ]] || { echo "$output"; false; }
  [[ "$output" == *'lint: not declared/detected — skipped'* ]] || { echo "$output"; false; }
  [[ "$output" != *'stop deferral'* ]] || { echo "$output"; false; }
  # And typecheck (go vet) still enforces typecheck when vet does not run.
  PATH="$tb" PROCESS_GATE_TEST_CMD=true run_gate --range=HEAD~1..HEAD
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *'did not run and pass typecheck for that head'* ]] || { echo "$output"; false; }
  [[ "$output" != *'typecheck, lint'* ]] || { echo "$output"; false; }
  [ "$(printf '%s\n' "$output" | grep -c 'tests: stop deferral:')" -eq 1 ] || { echo "$output"; false; }

  # With golangci-lint PRESENT: Stop records Go vet and golangci-lint; lint is still required at push.
  restore_record
  run env PATH="$shim_lint:$shim_go:$tb" CLAUDE_PROJECT_DIR="$PROJECT_DIR" TRELLIS_HOME="$BATS_TEST_TMPDIR/th" \
    bash "$stop_claude" <<<'{"session_id":"s-multi-claude-present"}'
  [ "$status" -eq 0 ] || { echo "present multi: $output"; false; }
  jq -e --arg head "$head" '.unverified == "deferred to the push gate" and .tree_clean == true and .head == $head and .deferred == ["Go vet and golangci-lint","go test"]' \
    "$PROJECT_DIR/.git/trellis-local/last-verified.json" >/dev/null \
    || { echo "present multi output=$output lv=$(cat "$PROJECT_DIR/.git/trellis-local/last-verified.json" 2>&1)"; false; }
  # Push without lint running must be refused for lint.
  PATH="$shim_go:$tb" run_gate --range=HEAD~1..HEAD
  [ "$status" -eq 1 ] || { echo "present multi push without lint admitted: status=$status output=$output"; false; }
  [[ "$output" == *'did not run and pass lint for that head'* ]] || { echo "$output"; false; }
  [ "$(printf '%s\n' "$output" | grep -c 'tests: stop deferral:')" -eq 1 ] || { echo "$output"; false; }
  # Push with vet + golangci-lint + tests all passing is admitted.
  PATH="$shim_lint:$shim_go:$tb" run_gate --range=HEAD~1..HEAD
  [ "$status" -eq 0 ] || { echo "present multi push with lint refused: status=$status output=$output"; false; }
  [[ "$output" != *'stop deferral'* ]] || { echo "$output"; false; }

  # 2) go.mod manifest edit committed cleanly in a turn (pins the GO_MANIFEST branch).
  record_before
  printf 'module example.invalid/fx\n\ngo 1.23\n' > "$PROJECT_DIR/go.mod"
  git -C "$PROJECT_DIR" add go.mod
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -qm go-mod
  head="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  restore_record
  run env PATH="$shim_go:$tb" CLAUDE_PROJECT_DIR="$PROJECT_DIR" TRELLIS_HOME="$BATS_TEST_TMPDIR/th" \
    bash "$stop_claude" <<<'{"session_id":"s-mod-absent"}'
  [ "$status" -eq 0 ] || { echo "absent mod: $output"; false; }
  jq -e --arg head "$head" '.unverified == "deferred to the push gate" and .tree_clean == true and .head == $head and .deferred == ["typecheck (go vet)","go test"]' \
    "$PROJECT_DIR/.git/trellis-local/last-verified.json" >/dev/null \
    || { echo "absent mod output=$output lv=$(cat "$PROJECT_DIR/.git/trellis-local/last-verified.json" 2>&1)"; false; }
  PATH="$shim_go:$tb" run_gate --range=HEAD~1..HEAD
  [ "$status" -eq 2 ] || { echo "absent mod push gate refused: status=$status output=$output"; false; }
  [[ "$output" != *'stop deferral'* ]] || { echo "$output"; false; }

  restore_record
  run env PATH="$shim_lint:$shim_go:$tb" CLAUDE_PROJECT_DIR="$PROJECT_DIR" TRELLIS_HOME="$BATS_TEST_TMPDIR/th" \
    bash "$stop_claude" <<<'{"session_id":"s-mod-present"}'
  [ "$status" -eq 0 ] || { echo "present mod: $output"; false; }
  jq -e --arg head "$head" '.unverified == "deferred to the push gate" and .tree_clean == true and .head == $head and .deferred == ["Go vet and golangci-lint","go test"]' \
    "$PROJECT_DIR/.git/trellis-local/last-verified.json" >/dev/null \
    || { echo "present mod output=$output lv=$(cat "$PROJECT_DIR/.git/trellis-local/last-verified.json" 2>&1)"; false; }
  PATH="$shim_go:$tb" run_gate --range=HEAD~1..HEAD
  [ "$status" -eq 1 ] || { echo "present mod push without lint admitted: status=$status output=$output"; false; }
  [[ "$output" == *'did not run and pass lint for that head'* ]] || { echo "$output"; false; }
  [ "$(printf '%s\n' "$output" | grep -c 'tests: stop deferral:')" -eq 1 ] || { echo "$output"; false; }
}

@test "stop deferral guard: missing or failing python3 falls back to jq and fails closed if neither can read last-verified.json" {
  local head no_py="$BATS_TEST_TMPDIR/no-py" no_both="$BATS_TEST_TMPDIR/no-py-jq"
  head="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  mkdir -p "$no_py" "$no_both"
  printf '#!/bin/sh\nexit 127\n' > "$no_py/python3"
  printf '#!/bin/sh\nexit 127\n' > "$no_both/python3"
  printf '#!/bin/sh\nexit 127\n' > "$no_both/jq"
  chmod +x "$no_py/python3" "$no_both/python3" "$no_both/jq"

  seed_stop_deferral true "$head" 'package test script'
  # python3 fails, jq succeeds: binds with the exact deferred suite name.
  PATH="$no_py:$PATH" run_gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *'deferred package test script to the push gate'* ]] || { echo "$output"; false; }
  [ "$(printf '%s\n' "$output" | grep -c 'tests: stop deferral:')" -eq 1 ] || { echo "$output"; false; }

  # Missing-PM early exit with failing python3 still refuses via jq fallback.
  printf '{"name":"fx","packageManager":"nonexistent-pm-xyz@1.0.0","scripts":{"test":"exit 0"}}\n' > "$PROJECT_DIR/package.json"
  PATH="$no_py:$PATH" run_gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *'deferred package test script to the push gate'* ]] || { echo "$output"; false; }
  rm -f "$PROJECT_DIR/package.json"

  # Both python3 and jq fail while last-verified.json exists: fails closed.
  PATH="$no_both:$PATH" run_gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *'deferred checks (unreadable deferred record) to the push gate'* ]] || { echo "$output"; false; }
  [ "$(printf '%s\n' "$output" | grep -c 'tests: stop deferral:')" -eq 1 ] || { echo "$output"; false; }

  # Non-deferred (no checks configured) record with failing python3 does not false-positive.
  jq -c '{schema_version: 1, head: .head, tree_fingerprint: .tree_fingerprint, stop_key: "", checks_run: 0, commands: [], harness: "claude", verified_at: "", unverified: "no checks configured"}' \
    "$PROJECT_DIR/.git/trellis-local/last-verified.json" > "$BATS_TEST_TMPDIR/lv.json"
  cat "$BATS_TEST_TMPDIR/lv.json" > "$PROJECT_DIR/.git/trellis-local/last-verified.json"
  PATH="$no_py:$PATH" run_gate
  [ "$status" -eq 2 ] && [[ "$output" != *'stop deferral'* ]] || { echo "$output"; false; }

  # Corrupt JSON in last-verified.json fails closed even when python3 works.
  printf '{not valid json\n' > "$PROJECT_DIR/.git/trellis-local/last-verified.json"
  run_gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *'deferred checks (unreadable deferred record) to the push gate'* ]] || { echo "$output"; false; }
}

@test "stop deferral guard: docs-only refusal, missing-PM early exit, static_checks_in_battery, and reused verdict" {
  # Missing-PM early exit with working python3 refuses.
  printf '{"name":"fx","packageManager":"nonexistent-pm-xyz@1.0.0","scripts":{"test":"exit 0"}}\n' > "$PROJECT_DIR/package.json"
  seed_stop_deferral true "$(git -C "$PROJECT_DIR" rev-parse HEAD)" 'package test script'
  run_gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *'tests: stop deferral:'* ]] || { echo "$output"; false; }
  rm -f "$PROJECT_DIR/package.json"

  # static_checks_in_battery satisfies deferred typecheck and lint once tests pass.
  mkdir -p "$HOME/.trellis" && chmod 700 "$HOME/.trellis"
  (umask 077; printf '{"process_gate_slots":1}\n' > "$HOME/.trellis/config.json")
  local pybin="$BATS_TEST_TMPDIR/pytest-shim" pyruns="$BATS_TEST_TMPDIR/pytest.runs"
  mkdir -p "$pybin" "$PROJECT_DIR/.claude/skills/process-gate-local"
  cat > "$pybin/pytest" <<SH
#!/bin/sh
if [ "\${1:-}" = "--version" ]; then echo "pytest 8.0.0"; exit 0; fi
printf 'run\\n' >> '$pyruns'
exit 0
SH
  chmod +x "$pybin/pytest"
  cat > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" <<'SH'
PROCESS_GATE_TYPECHECK_CMD='true'
PROCESS_GATE_LINT_CMD='true'
PROCESS_GATE_TEST_CMD='pytest'
PROCESS_GATE_TEST_COVERS_STATIC=('pytest' 'true' 'true')
SH
  cat > "$PROJECT_DIR/.claude/skills/process-gate-local/docs-only-tests.policy" <<'EOF'
allow ^docs/[A-Za-z0-9._-]+\.md$
EOF
  git -C "$PROJECT_DIR" add .claude/skills/process-gate-local
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -qm base-cfg
  printf 'code\n' > "$PROJECT_DIR/app.js"
  git -C "$PROJECT_DIR" add app.js
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -qm code-change
  local code_head
  code_head="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  # Isolate the verdict-reuse runs from outer test-runner seams (run-tests.sh
  # exports TRELLIS_TEST_* and AGGREGATE_SCRIPT, which gate_verdict.py refuses
  # by design) and strip any outer bats-core libexec entry from PATH, mirroring
  # test_gate_verdict.py's AMBIENT_KEPT environment.
  local clean_path="" path_part
  local -a path_parts=() clean_env=()
  IFS=: read -r -a path_parts <<< "$PATH"
  for path_part in "${path_parts[@]}"; do
    [ -n "$path_part" ] || continue
    if [ -n "${BATS_LIBEXEC:-}" ] && [ "$path_part" = "$BATS_LIBEXEC" ]; then continue; fi
    if [ "$(basename "$path_part")" = "bats-core" ] && [ -e "$path_part/bats-exec-suite" ]; then continue; fi
    clean_path="${clean_path:+$clean_path:}$path_part"
  done
  clean_env=(
    "PATH=$pybin:$clean_path"
    "HOME=$HOME"
    "TMPDIR=${TMPDIR:-/tmp}"
    "CLAUDE_PROJECT_DIR=$PROJECT_DIR"
    "PROCESS_GATE_HEAVY_LAUNCHER=$PROCESS_GATE_HEAVY_LAUNCHER"
    "TRELLIS_GATE_STATE_DIR=$TRELLIS_GATE_STATE_DIR"
    "PYTHONDONTWRITEBYTECODE=1"
  )
  local var
  for var in USER LOGNAME SHELL TERM LANG LC_ALL LC_CTYPE GIT_CONFIG_GLOBAL GIT_CONFIG_NOSYSTEM DOCKER_HOST; do
    [ -z "${!var+x}" ] || clean_env+=("$var=${!var}")
  done
  seed_stop_deferral true "$code_head" 'typecheck (tsc)' 'lint (eslint)' 'Go vet and golangci-lint' 'package test script'
  run env -i "${clean_env[@]}" bash -c 'cd "$1" && shift && bash "$@"' _ "$PROJECT_DIR" "$SCRIPT" --range=HEAD~1..HEAD
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *'typecheck and lint: included in full test battery'* ]] || { echo "$output"; false; }
  [[ "$output" != *'stop deferral'* ]] || { echo "$output"; false; }
  [ "$(wc -l < "$pyruns")" -eq 1 ] || { echo "expected 1 pytest run: $(cat "$pyruns" 2>&1)"; false; }

  # Reused verdict (PG_REUSED_VERDICT) for the same head satisfies a deferred test suite.
  seed_stop_deferral true "$code_head" 'package test script'
  run env -i "${clean_env[@]}" bash -c 'cd "$1" && shift && bash "$@"' _ "$PROJECT_DIR" "$SCRIPT" --range=HEAD~1..HEAD
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *'Tests: reused: configured command'* ]] || { echo "$output"; false; }
  [[ "$output" != *'heavy-gate-unavailable'* ]] || { echo "$output"; false; }
  [[ "$output" != *'stop deferral'* ]] || { echo "$output"; false; }
  [ "$(wc -l < "$pyruns")" -eq 1 ] || { echo "expected reused verdict without re-running pytest: $(cat "$pyruns" 2>&1)"; false; }

  # Docs-only range on a head carrying a clean-tree deferred receipt still refuses.
  mkdir -p "$PROJECT_DIR/docs"
  printf '# notes\n' > "$PROJECT_DIR/docs/guide.md"
  git -C "$PROJECT_DIR" add docs/guide.md
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -qm docs-only
  seed_stop_deferral true "$(git -C "$PROJECT_DIR" rev-parse HEAD)" 'package test script'
  run_gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *'Tests: narrowed (docs-only:'* ]] || { echo "$output"; false; }
  [[ "$output" == *'tests: stop deferral:'* ]] || { echo "$output"; false; }
  [ "$(printf '%s\n' "$output" | grep -c 'tests: stop deferral:')" -eq 1 ] || { echo "$output"; false; }
}

@test "stop deferral guard: affected (fast-push) satisfies deferred tests only when pg_fast_push=1 and pg_tests_passed=1; no-tests still refuses" {
  mkdir -p "$PROJECT_DIR/.claude/skills/process-gate-local"
  cat > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" <<'SH'
PROCESS_GATE_SPLIT=1
PROCESS_GATE_TYPECHECK_CMD=:
PROCESS_GATE_LINT_CMD=:
PROCESS_GATE_TEST_CMD='exit 9'
PROCESS_GATE_FAST_TEST_CMD='true'
SH
  git -C "$PROJECT_DIR" add .claude/skills/process-gate-local/local.config.sh
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -qm split-base
  local split_base head
  split_base="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  printf 'x = 1\n' > "$PROJECT_DIR/app.js"
  git -C "$PROJECT_DIR" add app.js
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -qm split-head
  head="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  # Passing fast-push test command satisfies a deferred test record on head.
  seed_stop_deferral true "$head" 'package test script'
  run_gate "--range=$split_base..$head" --mode=push --fast-push "--split-base=$split_base"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *'Tests: affected (fast-push)'* ]] || { echo "$output"; false; }
  [[ "$output" != *'stop deferral'* ]] || { echo "$output"; false; }

  # A fast-push command that reports no-tests docs-only still refuses a deferred test record.
  printf 'printf "PG_TESTS_RECEIPT no-tests docs-only\\n" > "$PG_TESTS_RECEIPT_FILE"\n' > "$PROJECT_DIR/fast-notests.sh"
  cat > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" <<'SH'
PROCESS_GATE_SPLIT=1
PROCESS_GATE_TYPECHECK_CMD=:
PROCESS_GATE_LINT_CMD=:
PROCESS_GATE_TEST_CMD='exit 9'
PROCESS_GATE_FAST_TEST_CMD='bash fast-notests.sh'
SH
  git -C "$PROJECT_DIR" add .claude/skills/process-gate-local/local.config.sh fast-notests.sh
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -qm split-base-notests
  split_base="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  printf 'x = 2\n' > "$PROJECT_DIR/app.js"
  git -C "$PROJECT_DIR" add app.js
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -qm split-head-notests
  head="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  seed_stop_deferral true "$head" 'package test script'
  run_gate "--range=$split_base..$head" --mode=push --fast-push "--split-base=$split_base"
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *'Tests: no-tests: docs-only'* ]] || { echo "$output"; false; }
  [[ "$output" == *'tests: stop deferral:'* ]] || { echo "$output"; false; }

  # Unit-pin pg_stop_deferral_guard directly: pg_fast_push=0 or pg_tests_passed=0 must refuse.
  run bash -c '
    set -euo pipefail
    eval "$(awk "/^pg_stop_deferred_names\\(\\)/,/^}/; /^pg_stop_deferral_guard\\(\\)/,/^}/" "$1")"
    PROJECT_DIR="$2"
    docs_head="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
    pg_typecheck_passed=1; pg_lint_passed=1; gate_config_only_push=0; pg_push_mode=1
    docs_only_files=""; release_metadata_class=""; static_checks_in_battery=""; PG_REUSED_VERDICT=""
    pg_autodetect_complete=1; tests_scope="affected (fast-push)"

    pg_fast_push=0; pg_tests_passed=1; findings=(); worst=pass
    pg_stop_deferral_guard
    [ "$worst" = fail ] || { echo "admitted with pg_fast_push=0: $pg_deferral_finding"; exit 1; }

    pg_fast_push=1; pg_tests_passed=0; findings=(); worst=pass
    pg_stop_deferral_guard
    [ "$worst" = fail ] || { echo "admitted with pg_tests_passed=0: $pg_deferral_finding"; exit 1; }

    pg_fast_push=1; pg_tests_passed=1; findings=(); worst=pass
    pg_stop_deferral_guard
    [ "$worst" = pass ] && [ -z "$pg_deferral_finding" ] || { echo "refused valid fast-push: $pg_deferral_finding"; exit 1; }
  ' _ "$SCRIPT" "$PROJECT_DIR"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "gate-config-only push: skips battery and warns on identical twins, runs typecheck/lint, satisfies stop deferral, and runs full on extra files, twin drift, or non-push modes" {
  local bat_mark="$BATS_TEST_TMPDIR/battery-ran" tc_mark="$BATS_TEST_TMPDIR/tc-ran" lint_mark="$BATS_TEST_TMPDIR/lint-ran"
  mkdir -p "$PROJECT_DIR/.claude/skills/process-gate-local" "$PROJECT_DIR/.agents/skills/process-gate-local"
  cat > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" <<SH
PROCESS_GATE_TYPECHECK_CMD="touch '$tc_mark'"
PROCESS_GATE_LINT_CMD="touch '$lint_mark'"
PROCESS_GATE_TEST_CMD="touch '$bat_mark' && exit 1"
PROCESS_GATE_TEST_COVERS_STATIC=("touch '$bat_mark' && exit 1" "touch '$tc_mark'" "touch '$lint_mark'")
PROCESS_GATE_TEST_TIMEOUT=1
SH
  cp "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" \
    "$PROJECT_DIR/.agents/skills/process-gate-local/local.config.sh"
  printf 'src\n' > "$PROJECT_DIR/src.txt"
  git -C "$PROJECT_DIR" add .claude .agents src.txt
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -qm broken-base
  local base head
  base="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  # 1. Positive case: both twins of local.config.sh and quarantine.tsv updated identically; Stop deferral present.
  git -C "$PROJECT_DIR" checkout -qb fix/cfg "$base"
  sed 's/PROCESS_GATE_TEST_TIMEOUT=1/PROCESS_GATE_TEST_TIMEOUT=7200/' \
    "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" > "$BATS_TEST_TMPDIR/cfg.new"
  cp "$BATS_TEST_TMPDIR/cfg.new" "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh"
  cp "$BATS_TEST_TMPDIR/cfg.new" "$PROJECT_DIR/.agents/skills/process-gate-local/local.config.sh"
  printf 'tests/a.bats::flaky\treason\t2026-12-10\t2026-12-20\n' \
    > "$PROJECT_DIR/.claude/skills/process-gate-local/quarantine.tsv"
  cp "$PROJECT_DIR/.claude/skills/process-gate-local/quarantine.tsv" \
    "$PROJECT_DIR/.agents/skills/process-gate-local/quarantine.tsv"
  git -C "$PROJECT_DIR" add .claude .agents
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -qm "chore: raise gate test timeout"
  head="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  seed_stop_deferral true "$head" 'package test script'

  rm -f "$bat_mark" "$tc_mark" "$lint_mark"
  # Even if an attacker sets an env var claiming gate_config_only_push, only git objects decide.
  run_gate "--range=$base..$head" --mode=push
  [ "$status" -eq 2 ] || { echo "expected warn (2), got $status: $output"; false; }
  [ ! -f "$bat_mark" ] || { echo "battery ran on gate-config-only push: $output"; false; }
  [ -f "$tc_mark" ] && [ -f "$lint_mark" ] || { echo "typecheck/lint skipped despite covers_static: $output"; false; }
  [[ "$output" == *'Tests: deferred: gate-config-only push (merge runs the suite)'* ]] || { echo "$output"; false; }
  [[ "$output" != *'stop deferral'* ]] || { echo "$output"; false; }
  rm -f "$PROJECT_DIR/.git/trellis-local/last-verified.json"

  # 2. Merge, checks, tag-push, and --target=main all still run the test suite.
  for args in "--mode=merge" "--mode=checks" "--mode=push --tag-push" "--mode=push --target=main"; do
    rm -f "$bat_mark" "$tc_mark" "$lint_mark"
    # shellcheck disable=SC2086
    run_gate "--range=$base..$head" $args
    [ "$status" -eq 1 ] || { echo "expected suite failure for $args, got $status: $output"; false; }
    [ -f "$bat_mark" ] || { echo "battery did not run for $args: $output"; false; }
    [[ "$output" != *'gate-config-only push'* ]] || { echo "$output"; false; }
  done

  # 3. Twins that differ at head (only .claude edited while .agents still exists at head) run the full battery.
  git -C "$PROJECT_DIR" checkout -qb fix/twin-drift "$base"
  cp "$BATS_TEST_TMPDIR/cfg.new" "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh"
  git -C "$PROJECT_DIR" add .claude/skills/process-gate-local/local.config.sh
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -qm "chore: update one twin only"
  rm -f "$bat_mark"
  run_gate "--range=$base..HEAD" --mode=push
  [ "$status" -eq 1 ] && [ -f "$bat_mark" ] || { echo "twin drift did not run battery: $output"; false; }

  # 3b. A one-sided add (quarantine.tsv in .claude only) while both twin dirs exist runs the full battery.
  git -C "$PROJECT_DIR" checkout -qb fix/one-sided "$base"
  cp "$BATS_TEST_TMPDIR/cfg.new" "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh"
  cp "$BATS_TEST_TMPDIR/cfg.new" "$PROJECT_DIR/.agents/skills/process-gate-local/local.config.sh"
  printf 'tests/a.bats::flaky\treason\t2026-12-10\t2026-12-20\n' \
    > "$PROJECT_DIR/.claude/skills/process-gate-local/quarantine.tsv"
  git -C "$PROJECT_DIR" add .claude .agents
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -qm "chore: quarantine in one twin only"
  rm -f "$bat_mark"
  run_gate "--range=$base..HEAD" --mode=push
  [ "$status" -eq 1 ] && [ -f "$bat_mark" ] || { echo "one-sided twin add did not run battery: $output"; false; }

  # 4. One extra file (including a file changed and reverted earlier in the range) runs the full battery.
  git -C "$PROJECT_DIR" checkout -qb fix/extra "$base"
  cp "$BATS_TEST_TMPDIR/cfg.new" "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh"
  cp "$BATS_TEST_TMPDIR/cfg.new" "$PROJECT_DIR/.agents/skills/process-gate-local/local.config.sh"
  printf 'extra\n' > "$PROJECT_DIR/extra.txt"
  git -C "$PROJECT_DIR" add .claude .agents extra.txt
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -qm "chore: config plus extra file"
  rm -f "$bat_mark"
  run_gate "--range=$base..HEAD" --mode=push
  [ "$status" -eq 1 ] && [ -f "$bat_mark" ] || { echo "extra file did not run battery: $output"; false; }

  git -C "$PROJECT_DIR" rm -q extra.txt
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -qm "chore: revert extra file"
  rm -f "$bat_mark"
  run_gate "--range=$base..HEAD" --mode=push
  [ "$status" -eq 1 ] && [ -f "$bat_mark" ] || { echo "reverted extra file in history did not run battery: $output"; false; }

  # 5. Merge commit inside range and empty range run the full battery.
  git -C "$PROJECT_DIR" checkout -qb fix/side "$base"
  printf '# comment\n' >> "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh"
  cp "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" \
    "$PROJECT_DIR/.agents/skills/process-gate-local/local.config.sh"
  git -C "$PROJECT_DIR" commit -qam "chore: side config"
  git -C "$PROJECT_DIR" checkout -q fix/cfg
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false merge -q --no-ff -X ours --no-edit fix/side
  rm -f "$bat_mark"
  run_gate "--range=$base..HEAD" --mode=push
  [ "$status" -eq 1 ] && [ -f "$bat_mark" ] || { echo "merge commit range did not run battery: $output"; false; }

  rm -f "$bat_mark"
  gate_config_only_push=1 run_gate "--range=$base..$base" --mode=push
  [ "$status" -eq 1 ] && [ -f "$bat_mark" ] || { echo "empty range or env var skipped battery: $output"; false; }
}

@test "R1 H3: clean-head deferral survives a later dirty Stop and transfers to committed dirty work" {
  local trellis_root stop_claude stop_codex head_a head_b head_doc tb="$BATS_TEST_TMPDIR/tb"
  trellis_root="$(cd "$PROJECT_DIR" && cd "$(dirname "$SCRIPT")/../../../.." && pwd -P)"
  stop_claude="$trellis_root/core-rules/hooks/stop-verify.sh"
  stop_codex="$trellis_root/core-rules/codex/hooks/stop-verify.sh"
  mkdir -p "$tb" "$BATS_TEST_TMPDIR/th"
  chmod 700 "$BATS_TEST_TMPDIR/th"
  local cmd src
  for cmd in bash sh env python3 git jq perl awk sed tr grep sort uniq cut head tail cat rm mv cp mkdir mktemp chmod cksum date uname shasum sha256sum wc od id stat realpath dirname basename find xargs true false; do
    src="$(command -v "$cmd" 2>/dev/null)" || continue
    ln -sf "$src" "$tb/$cmd"
  done

  printf '[pytest]\n' > "$PROJECT_DIR/pytest.ini"
  printf 'def test_ok():\n    assert True\n' > "$PROJECT_DIR/test_ok.py"
  git -C "$PROJECT_DIR" add pytest.ini test_ok.py
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -qm "add pytest suite"
  head_a="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  # 1. Clean Stop on A defers pytest.
  run env PATH="$tb" TRELLIS_ROOT="$trellis_root" CLAUDE_PROJECT_DIR="$PROJECT_DIR" \
    TRELLIS_HOME="$BATS_TEST_TMPDIR/th" bash "$stop_claude" <<< '{"session_id":"h3-a"}'
  [ "$status" -eq 0 ] || { echo "stop1 clean A: $output"; false; }
  jq -e --arg h "$head_a" '.unverified == "deferred to the push gate" and .tree_clean == true and .head == $h and (.deferred | index("pytest") != null)' \
    "$PROJECT_DIR/.git/trellis-local/last-verified.json" >/dev/null

  # 2. Edit a Python file (dirty A) and run Stop again (Codex) -> last-verified.json becomes dirty.
  printf '\ndef test_more():\n    assert True\n' >> "$PROJECT_DIR/test_ok.py"
  run env PATH="$tb" TRELLIS_ROOT="$trellis_root" CODEX_PROJECT_DIR="$PROJECT_DIR" \
    TRELLIS_HOME="$BATS_TEST_TMPDIR/th" bash "$stop_codex" <<< '{"session_id":"h3-dirty"}'
  [ "$status" -eq 0 ] || { echo "stop2 dirty A: $output"; false; }
  jq -e --arg h "$head_a" '.unverified == "deferred to the push gate" and .tree_clean == false and .head == $h' \
    "$PROJECT_DIR/.git/trellis-local/last-verified.json" >/dev/null

  # 3. Pushing A (even though latest last-verified.json is dirty) MUST still enforce A's clean-head obligation.
  PATH="$tb" run_gate --range=HEAD~1..HEAD --mode=push
  [ "$status" -eq 1 ] || { echo "push A skipped deferral guard after dirty Stop: status=$status output=$output"; false; }
  [[ "$output" == *'tests: stop deferral:'*'pytest'* ]] || { echo "push A missing stop deferral: $output"; false; }

  # 4. Commit the dirty Python edit as B and push B WITHOUT another Stop:
  # validated transfer from dirty A -> descendant B must still enforce pytest.
  git -C "$PROJECT_DIR" add test_ok.py
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -qm "commit dirty python"
  head_b="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  PATH="$tb" run_gate --range="$head_a..$head_b" --mode=push
  [ "$status" -eq 1 ] || { echo "push B skipped deferral guard after committing dirty work: status=$status output=$output"; false; }
  [[ "$output" == *'tests: stop deferral:'*'pytest'* ]] || { echo "push B missing stop deferral: $output"; false; }

  # When the push gate actually runs and passes tests, pushing B is admitted.
  PATH="$tb" PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true \
    run_gate --range="$head_a..$head_b" --mode=push
  [ "$status" -eq 0 ] || { echo "push B with passing tests refused: status=$status output=$output"; false; }
  [[ "$output" != *'stop deferral'* ]] || { echo "$output"; false; }

  # 5. If dirty work is discarded and only docs are committed on a descendant, dirty deferral does not falsely transfer.
  git -C "$PROJECT_DIR" checkout -q "$head_a"
  printf 'doc only\n' > "$PROJECT_DIR/NOTES.md"
  git -C "$PROJECT_DIR" add NOTES.md
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -qm "docs only commit"
  head_doc="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  PATH="$tb" run_gate --range="$head_a..$head_doc" --mode=push
  [[ "$output" != *'stop deferral'* ]] || { echo "docs-only descendant falsely inherited dirty deferral: $output"; false; }
}

@test "R1 H4: push gate fails closed on a deferred record missing head and names (python3 and jq fallback)" {
  local head no_py="$BATS_TEST_TMPDIR/h4-no-py" dir="$PROJECT_DIR/.git/trellis-local"
  head="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  mkdir -p "$dir" "$no_py" && chmod 700 "$dir"
  printf '#!/bin/sh\nexit 127\n' > "$no_py/python3"
  chmod +x "$no_py/python3"
  jq -nc --arg fp "$head 0000000000000000000000000000000000000000000000000000000000000000" \
    '{schema_version: 1, tree_fingerprint: $fp, unverified: "deferred to the push gate"}' > "$dir/last-verified.json"
  chmod 600 "$dir/last-verified.json"

  run_gate
  [ "$status" -eq 1 ] || { echo "python3 path ignored missing-head deferred record: status=$status output=$output"; false; }
  [[ "$output" == *'checks (malformed deferred record)'* ]] || { echo "python3 path output: $output"; false; }

  PATH="$no_py:$PATH" run_gate
  [ "$status" -eq 1 ] || { echo "jq fallback ignored missing-head deferred record: status=$status output=$output"; false; }
  [[ "$output" == *'checks (malformed deferred record)'* ]] || { echo "jq fallback output: $output"; false; }
}

@test "R2 H3 companion: clean escape survives later dirty deferral and ordinary deferral until exact head verified (python3 and jq)" {
  local head no_py="$BATS_TEST_TMPDIR/r2-esc-no-py" trellis_root stop_claude head_a
  trellis_root="$(cd "$PROJECT_DIR" && cd "$(dirname "$SCRIPT")/../../../.." && pwd -P)"
  stop_claude="$trellis_root/core-rules/hooks/stop-verify.sh"
  mkdir -p "$no_py"
  printf '#!/bin/sh\nexit 127\n' > "$no_py/python3"
  chmod +x "$no_py/python3"

  head_a="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  local fp
  fp="$(bash -c 'source "$1/core-rules/hooks/lib/deps.sh"; _se_load_heavy; _se_tree_fingerprint "$2" ""' _ "$trellis_root" "$PROJECT_DIR")"

  # 1. Clean escape on A writes escaped-heads/A.json and last-verified.json.
  bash -c 'source "$1/core-rules/hooks/lib/deps.sh"; _se_load_heavy; _se_last_verified_write_escaped "$2" "$3" claude "" true "typecheck (tsc): failed"' \
    _ "$trellis_root" "$PROJECT_DIR" "$fp"

  # 2. Later dirty deferral on A replaces last-verified.json.
  bash -c 'source "$1/core-rules/hooks/lib/deps.sh"; _se_load_heavy; _se_last_verified_write_deferred "$2" "$3" claude "" false pytest' \
    _ "$trellis_root" "$PROJECT_DIR" "$fp"

  # 3. Pushing A MUST still be refused by the stop escape guard (both python3 and jq).
  PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true \
    run_gate --range=HEAD~1..HEAD --mode=push
  [ "$status" -eq 1 ] || { echo "python3 path allowed push A after escape -> dirty deferral: status=$status output=$output"; false; }
  [[ "$output" == *'tests: stop escape:'* ]] || { echo "python3 path missing stop escape: $output"; false; }

  PATH="$no_py:$PATH" PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true \
    run_gate --range=HEAD~1..HEAD --mode=push
  [ "$status" -eq 1 ] || { echo "jq path allowed push A after escape -> dirty deferral: status=$status output=$output"; false; }
  [[ "$output" == *'tests: stop escape:'* ]] || { echo "jq path missing stop escape: $output"; false; }

  # 4. Ordinary clean deferral on A STILL preserves the stronger escape refusal.
  bash -c 'source "$1/core-rules/hooks/lib/deps.sh"; _se_load_heavy; _se_last_verified_write_deferred "$2" "$3" claude "" true pytest' \
    _ "$trellis_root" "$PROJECT_DIR" "$fp"
  PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true \
    run_gate --range=HEAD~1..HEAD --mode=push
  [ "$status" -eq 1 ] && [[ "$output" == *'tests: stop escape:'* ]] \
    || { echo "ordinary clean deferral weakened escape refusal: status=$status output=$output"; false; }

  # 5. Clean verification of exact head A clears escaped-heads/A.json and admits push.
  bash -c 'source "$1/core-rules/hooks/lib/deps.sh"; _se_load_heavy; _se_last_verified_write "$2" "$3" claude 1 "" "k" "ruff" && _se_deferred_head_clear "$2" "$4" ""' \
    _ "$trellis_root" "$PROJECT_DIR" "$fp" "$head_a"
  PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true \
    run_gate --range=HEAD~1..HEAD --mode=push
  [ "$status" -eq 0 ] && [[ "$output" != *'stop escape'* ]] \
    || { echo "clean verification did not clear escape: status=$status output=$output"; false; }
}

@test "R2 H3: unrelated dirty document does not hide committed code deferral on B or on a docs-only descendant C" {
  local trellis_root stop_claude head_a head_b head_c tb="$BATS_TEST_TMPDIR/r2-h3-tb" no_py="$BATS_TEST_TMPDIR/r2-h3-no-py"
  trellis_root="$(cd "$PROJECT_DIR" && cd "$(dirname "$SCRIPT")/../../../.." && pwd -P)"
  stop_claude="$trellis_root/core-rules/hooks/stop-verify.sh"
  mkdir -p "$tb" "$no_py" "$BATS_TEST_TMPDIR/r2-h3-th"
  chmod 700 "$BATS_TEST_TMPDIR/r2-h3-th"
  local cmd src
  for cmd in bash sh env python3 git jq perl awk sed tr grep sort uniq cut head tail cat rm mv cp mkdir mktemp chmod cksum date uname shasum sha256sum wc od id stat realpath dirname basename find xargs true false; do
    src="$(command -v "$cmd" 2>/dev/null)" || continue
    ln -sf "$src" "$tb/$cmd"
  done
  printf '#!/bin/sh\nexit 127\n' > "$no_py/python3"
  chmod +x "$no_py/python3"

  # 1. Seed verified Stop on A.
  printf '[pytest]\n' > "$PROJECT_DIR/pytest.ini"
  printf 'x = 1\n' > "$PROJECT_DIR/app.py"
  git -C "$PROJECT_DIR" add pytest.ini app.py
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -qm "base A"
  head_a="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  local fp_a
  fp_a="$(bash -c 'source "$1/core-rules/hooks/lib/deps.sh"; _se_load_heavy; _se_tree_fingerprint "$2" ""' _ "$trellis_root" "$PROJECT_DIR")"
  bash -c 'source "$1/core-rules/hooks/lib/deps.sh"; _se_load_heavy; _se_last_verified_write "$2" "$3" claude 1 "" "k" "ruff"' \
    _ "$trellis_root" "$PROJECT_DIR" "$fp_a"

  # 2. Commit a Python change as B, and leave only notes.md dirty.
  printf 'x = 2\n' > "$PROJECT_DIR/app.py"
  git -C "$PROJECT_DIR" add app.py
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -qm "python change B"
  head_b="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  printf 'wip doc\n' > "$PROJECT_DIR/notes.md"

  # 3. Stop on B + dirty notes.md defers pytest.
  run env PATH="$tb" TRELLIS_ROOT="$trellis_root" CLAUDE_PROJECT_DIR="$PROJECT_DIR" \
    TRELLIS_HOME="$BATS_TEST_TMPDIR/r2-h3-th" bash "$stop_claude" <<< '{"session_id":"r2-h3-b"}'
  [ "$status" -eq 0 ] || { echo "stop on B + dirty notes.md failed: $output"; false; }
  [ -f "$PROJECT_DIR/.git/trellis-local/deferred-heads/$head_b.json" ] \
    || { echo "missing per-head obligation for committed code B despite dirty notes.md"; false; }
  jq -e --arg h "$head_b" '.tree_clean == false and .head == $h' \
    "$PROJECT_DIR/.git/trellis-local/last-verified.json" >/dev/null \
    || { echo "expected dirty last-verified.json for later transfer: $(cat "$PROJECT_DIR/.git/trellis-local/last-verified.json")"; false; }

  # 4. Pushing B immediately MUST enforce pytest (python3 and jq).
  PATH="$tb" run_gate --range="$head_a..$head_b" --mode=push
  [ "$status" -eq 1 ] && [[ "$output" == *'tests: stop deferral:'*'pytest'* ]] \
    || { echo "push B (python3) missed pytest deferral: status=$status output=$output"; false; }
  PATH="$no_py:$tb" run_gate --range="$head_a..$head_b" --mode=push
  [ "$status" -eq 1 ] && [[ "$output" == *'tests: stop deferral:'*'pytest'* ]] \
    || { echo "push B (jq) missed pytest deferral: status=$status output=$output"; false; }

  # 5. Commit notes.md as docs-only descendant C and push A..C MUST still enforce pytest (python3 and jq).
  git -C "$PROJECT_DIR" add notes.md
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -qm "docs descendant C"
  head_c="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  PATH="$tb" run_gate --range="$head_a..$head_c" --mode=push
  [ "$status" -eq 1 ] && [[ "$output" == *'tests: stop deferral:'*'pytest'* ]] \
    || { echo "push A..C (python3) missed B's pytest deferral: status=$status output=$output"; false; }
  PATH="$no_py:$tb" run_gate --range="$head_a..$head_c" --mode=push
  [ "$status" -eq 1 ] && [[ "$output" == *'tests: stop deferral:'*'pytest'* ]] \
    || { echo "push A..C (jq) missed B's pytest deferral: status=$status output=$output"; false; }
}

@test "R2 H3: ancestry and git-dir lookup failures fail closed while unrelated histories do not inherit (python3 and jq)" {
  local head no_py="$BATS_TEST_TMPDIR/r2-anc-no-py" fail_git="$BATS_TEST_TMPDIR/r2-anc-fail-git"
  local dir="$PROJECT_DIR/.git/trellis-local" real_git
  real_git="$(command -v git)"
  mkdir -p "$dir" "$no_py" "$fail_git" && chmod 700 "$dir"
  printf '#!/bin/sh\nexit 127\n' > "$no_py/python3"
  chmod +x "$no_py/python3"

  head="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  # 1. Valid dirty record whose 40-hex base object is unavailable (shallow clone / missing commit):
  # both python3 and jq readers MUST fail closed (require re-verification), NOT exit 3 / no obligation.
  local missing_sha="deadbeefdeadbeefdeadbeefdeadbeefdeadbeef"
  jq -nc --arg h "$missing_sha" '
    {schema_version:1,head:$h,tree_fingerprint:($h + " " + ("0" * 64)),stop_key:"",checks_run:0,
     commands:[],harness:"claude",verified_at:"2026-12-15T00:00:00Z",
     unverified:"deferred to the push gate",deferred:["pytest"],tree_clean:false}' > "$dir/last-verified.json"
  chmod 600 "$dir/last-verified.json"

  run_gate
  [ "$status" -eq 1 ] && [[ "$output" == *'tests: stop deferral:'* ]] \
    || { echo "python3 path discarded transfer on unavailable 40-hex base: status=$status output=$output"; false; }
  PATH="$no_py:$PATH" run_gate
  [ "$status" -eq 1 ] && [[ "$output" == *'tests: stop deferral:'* ]] \
    || { echo "jq path discarded transfer on unavailable 40-hex base: status=$status output=$output"; false; }

  # 2. Injected operational failure in git merge-base (exit 128) MUST fail closed in both readers.
  # First create a genuine unrelated (orphan) commit so we test both:
  # - unrelated commit with normal git -> rc=1 -> proven non-ancestor -> NO deferral!
  # - same commit with injected merge-base rc=128 -> operational error -> FAIL CLOSED!
  git -C "$PROJECT_DIR" checkout -q --orphan r2-unrelated
  git -C "$PROJECT_DIR" rm -rfq . >/dev/null 2>&1 || true
  printf 'other\n' > "$PROJECT_DIR/other.txt"
  git -C "$PROJECT_DIR" add other.txt
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -qm "unrelated"
  local unrelated_sha
  unrelated_sha="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  git -C "$PROJECT_DIR" checkout -q "$head"

  jq -nc --arg h "$unrelated_sha" '
    {schema_version:1,head:$h,tree_fingerprint:($h + " " + ("0" * 64)),stop_key:"",checks_run:0,
     commands:[],harness:"claude",verified_at:"2026-12-15T00:00:00Z",
     unverified:"deferred to the push gate",deferred:["pytest"],tree_clean:false}' > "$dir/last-verified.json"
  chmod 600 "$dir/last-verified.json"

  run_gate
  [[ "$output" != *'tests: stop deferral:'* ]] \
    || { echo "python3 path falsely inherited unrelated history: $output"; false; }
  PATH="$no_py:$PATH" run_gate
  [[ "$output" != *'tests: stop deferral:'* ]] \
    || { echo "jq path falsely inherited unrelated history: $output"; false; }

  # Inject git merge-base exit 128 via wrapper:
  cat > "$fail_git/git" <<EOF
#!/usr/bin/env bash
case " \$* " in
  *" merge-base --is-ancestor "*) exit 128 ;;
esac
exec "$real_git" "\$@"
EOF
  chmod +x "$fail_git/git"

  PATH="$fail_git:$PATH" run_gate
  [ "$status" -eq 1 ] && [[ "$output" == *'tests: stop deferral:'* ]] \
    || { echo "python3 path ignored injected merge-base failure: status=$status output=$output"; false; }
  PATH="$fail_git:$no_py:$PATH" run_gate
  [ "$status" -eq 1 ] && [[ "$output" == *'tests: stop deferral:'* ]] \
    || { echo "jq path ignored injected merge-base failure: status=$status output=$output"; false; }

  # 3. Injected git rev-parse --git-dir failure MUST fail closed rather than returning absence.
  cat > "$fail_git/git" <<EOF
#!/usr/bin/env bash
case " \$* " in
  *" --git-dir"*) exit 128 ;;
esac
exec "$real_git" "\$@"
EOF
  chmod +x "$fail_git/git"
  run bash -c '
    set -u
    PROJECT_DIR="$2"
    eval "$(sed -n "/^pg_stop_deferred_names()/,/^}/p" "$1")"
    PATH="$3:$PATH" pg_stop_deferred_names "$4"
  ' _ "$SCRIPT" "$PROJECT_DIR" "$fail_git" "$head"
  [ "$status" -eq 0 ] && [[ "$output" == *'unreadable'* ]] \
    || { echo "pg_stop_deferred_names mapped git-dir failure to absence: status=$status output=$output"; false; }
}

@test "R3 F5: dirty doc with committed code escape refuses push B in python3 and jq until clean verification of B" {
  local trellis_root stop_claude head_a head_b tb="$BATS_TEST_TMPDIR/r3-f5-tb" no_py="$BATS_TEST_TMPDIR/r3-f5-no-py"
  trellis_root="$(cd "$PROJECT_DIR" && cd "$(dirname "$SCRIPT")/../../../.." && pwd -P)"
  stop_claude="$trellis_root/core-rules/hooks/stop-verify.sh"
  mkdir -p "$tb" "$no_py" "$BATS_TEST_TMPDIR/r3-f5-th"
  chmod 700 "$BATS_TEST_TMPDIR/r3-f5-th"
  local cmd src
  for cmd in bash sh env python3 git jq perl awk sed tr grep sort uniq cut head tail cat rm mv cp mkdir mktemp chmod cksum date uname shasum sha256sum wc od id stat realpath dirname basename find xargs true false; do
    src="$(command -v "$cmd" 2>/dev/null)" || continue
    ln -sf "$src" "$tb/$cmd"
  done
  cat > "$tb/mypy" <<EOF
#!/usr/bin/env bash
if [ -f "$BATS_TEST_TMPDIR/r3-f5-mypy-fail" ]; then
  echo "app.py:1: error: bad type"
  exit 1
fi
exit 0
EOF
  chmod +x "$tb/mypy"
  printf '#!/bin/sh\nexit 127\n' > "$no_py/python3"
  chmod +x "$no_py/python3"

  # 1. Seed verified commit A.
  printf '[mypy]\n' > "$PROJECT_DIR/mypy.ini"
  printf 'x: int = 1\n' > "$PROJECT_DIR/app.py"
  git -C "$PROJECT_DIR" add mypy.ini app.py
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -qm "verified A"
  head_a="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  local fp_a
  fp_a="$(bash -c 'source "$1/core-rules/hooks/lib/deps.sh"; _se_load_heavy; _se_tree_fingerprint "$2" ""' _ "$trellis_root" "$PROJECT_DIR")"
  bash -c 'source "$1/core-rules/hooks/lib/deps.sh"; _se_load_heavy; _se_last_verified_write "$2" "$3" claude 1 "" "k" "mypy"' \
    _ "$trellis_root" "$PROJECT_DIR" "$fp_a"
  jq -e --arg h "$head_a" '.head == $h and .checks_run > 0' "$PROJECT_DIR/.git/trellis-local/last-verified.json" >/dev/null

  # 2. Commit a type error as B and leave only notes.md dirty; fail twice -> escape.
  printf 'x: int = "bad"\n' > "$PROJECT_DIR/app.py"
  git -C "$PROJECT_DIR" add app.py
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -qm "broken code B"
  head_b="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  printf 'wip doc\n' > "$PROJECT_DIR/notes.md"
  : > "$BATS_TEST_TMPDIR/r3-f5-mypy-fail"

  run env PATH="$tb" TRELLIS_ROOT="$trellis_root" CLAUDE_PROJECT_DIR="$PROJECT_DIR" \
    TRELLIS_HOME="$BATS_TEST_TMPDIR/r3-f5-th" bash "$stop_claude" <<< '{"session_id":"r3-f5-b1"}'
  [ "$status" -ne 0 ] || { echo "expected 1st Stop on B to block: $output"; false; }
  run env PATH="$tb" TRELLIS_ROOT="$trellis_root" CLAUDE_PROJECT_DIR="$PROJECT_DIR" \
    TRELLIS_HOME="$BATS_TEST_TMPDIR/r3-f5-th" bash "$stop_claude" <<< '{"session_id":"r3-f5-b2"}'
  [ "$status" -eq 0 ] || { echo "expected 2nd Stop on B to escape: $output"; false; }

  [ -f "$PROJECT_DIR/.git/trellis-local/escaped-heads/$head_b.json" ] \
    || { echo "missing escaped-heads/$head_b.json after committed-code escape"; false; }

  # 3. Both python3 and jq readers refuse pushing B via escaped-heads/<B>.json.
  PATH="$tb" PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true \
    run_gate --range="$head_a..$head_b" --mode=push
  [ "$status" -eq 1 ] && [[ "$output" == *'tests: stop escape:'* ]] \
    || { echo "python3 path did not refuse committed-code escape on B: status=$status output=$output"; false; }
  PATH="$no_py:$tb" PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true \
    run_gate --range="$head_a..$head_b" --mode=push
  [ "$status" -eq 1 ] && [[ "$output" == *'tests: stop escape:'* ]] \
    || { echo "jq path did not refuse committed-code escape on B: status=$status output=$output"; false; }

  # 4. Even with escaped-heads/<B>.json temporarily removed, last-verified.json with
  #    committed_code:true ALSO refuses pushing B in both python3 and jq.
  mv "$PROJECT_DIR/.git/trellis-local/escaped-heads/$head_b.json" "$BATS_TEST_TMPDIR/saved-eh.json"
  PATH="$tb" PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true \
    run_gate --range="$head_a..$head_b" --mode=push
  [ "$status" -eq 1 ] && [[ "$output" == *'tests: stop escape:'* ]] \
    || { echo "python3 path did not refuse lv committed_code escape on B: status=$status output=$output"; false; }
  PATH="$no_py:$tb" PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true \
    run_gate --range="$head_a..$head_b" --mode=push
  [ "$status" -eq 1 ] && [[ "$output" == *'tests: stop escape:'* ]] \
    || { echo "jq path did not refuse lv committed_code escape on B: status=$status output=$output"; false; }
  mv "$BATS_TEST_TMPDIR/saved-eh.json" "$PROJECT_DIR/.git/trellis-local/escaped-heads/$head_b.json"

  # 5. A dirty verification of B (editing app.py while tree is dirty) runs mypy and
  #    passes, replacing last-verified.json, but MUST NOT clear escaped-heads/<B>.json.
  rm -f "$BATS_TEST_TMPDIR/r3-f5-mypy-fail"
  printf 'x: int = 2\n' > "$PROJECT_DIR/app.py"
  run env PATH="$tb" TRELLIS_ROOT="$trellis_root" CLAUDE_PROJECT_DIR="$PROJECT_DIR" \
    TRELLIS_HOME="$BATS_TEST_TMPDIR/r3-f5-th" bash "$stop_claude" <<< '{"session_id":"r3-f5-b-dirty-pass"}'
  [ "$status" -eq 0 ] || { echo "dirty pass on B failed: $output"; false; }
  jq -e --arg h "$head_b" '.head == $h and .checks_run > 0' "$PROJECT_DIR/.git/trellis-local/last-verified.json" >/dev/null \
    || { echo "expected dirty verified last-verified.json on B: $(cat "$PROJECT_DIR/.git/trellis-local/last-verified.json")"; false; }
  [ -f "$PROJECT_DIR/.git/trellis-local/escaped-heads/$head_b.json" ] \
    || { echo "dirty verification cleared escaped-heads/$head_b.json"; false; }
  PATH="$tb" PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true \
    run_gate --range="$head_a..$head_b" --mode=push
  [ "$status" -eq 1 ] && [[ "$output" == *'tests: stop escape:'* ]] \
    || { echo "push B was admitted after dirty-only pass: status=$status output=$output"; false; }

  # 6. Clean verification of B clears escaped-heads/<B>.json and admits push B.
  git -C "$PROJECT_DIR" checkout -q -- app.py
  rm -f "$PROJECT_DIR/notes.md"
  bash -c 'source "$1/core-rules/hooks/lib/deps.sh"; _se_load_heavy; _se_last_verified_write "$2" "$3" claude 1 "" "k" "mypy"' \
    _ "$trellis_root" "$PROJECT_DIR" "$fp_a"
  run env PATH="$tb" TRELLIS_ROOT="$trellis_root" CLAUDE_PROJECT_DIR="$PROJECT_DIR" \
    TRELLIS_HOME="$BATS_TEST_TMPDIR/r3-f5-th" bash "$stop_claude" <<< '{"session_id":"r3-f5-b-clean-pass"}'
  [ "$status" -eq 0 ] || { echo "clean pass on B failed: $output"; false; }
  [ ! -e "$PROJECT_DIR/.git/trellis-local/escaped-heads/$head_b.json" ] \
    || { echo "clean verification did not clear escaped-heads/$head_b.json"; false; }
  PATH="$tb" PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true \
    run_gate --range="$head_a..$head_b" --mode=push
  [ "$status" -eq 0 ] && [[ "$output" != *'stop escape'* ]] \
    || { echo "push B still refused after clean verification (python3): status=$status output=$output"; false; }
  PATH="$no_py:$tb" PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true \
    run_gate --range="$head_a..$head_b" --mode=push
  [ "$status" -ne 1 ] && [[ "$output" != *'stop escape'* ]] \
    || { echo "push B still refused after clean verification (jq): status=$status output=$output"; false; }

  # 7. Dirty-only control on already-verified head A: dirty code escape does NOT refuse push A.
  git -C "$PROJECT_DIR" checkout -q "$head_a"
  fp_a="$(bash -c 'source "$1/core-rules/hooks/lib/deps.sh"; _se_load_heavy; _se_tree_fingerprint "$2" ""' _ "$trellis_root" "$PROJECT_DIR")"
  bash -c 'source "$1/core-rules/hooks/lib/deps.sh"; _se_load_heavy; _se_last_verified_write "$2" "$3" claude 1 "" "k" "mypy"' \
    _ "$trellis_root" "$PROJECT_DIR" "$fp_a"
  printf 'x: int = "dirty"\n' > "$PROJECT_DIR/app.py"
  : > "$BATS_TEST_TMPDIR/r3-f5-mypy-fail"
  run env PATH="$tb" TRELLIS_ROOT="$trellis_root" CLAUDE_PROJECT_DIR="$PROJECT_DIR" \
    TRELLIS_HOME="$BATS_TEST_TMPDIR/r3-f5-th" bash "$stop_claude" <<< '{"session_id":"r3-f5-a-dirty1"}'
  [ "$status" -ne 0 ]
  run env PATH="$tb" TRELLIS_ROOT="$trellis_root" CLAUDE_PROJECT_DIR="$PROJECT_DIR" \
    TRELLIS_HOME="$BATS_TEST_TMPDIR/r3-f5-th" bash "$stop_claude" <<< '{"session_id":"r3-f5-a-dirty2"}'
  [ "$status" -eq 0 ] || { echo "dirty escape on A failed: $output"; false; }
  PATH="$tb" PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true \
    run_gate --range=HEAD~1..HEAD --mode=push
  [ "$status" -eq 0 ] && [[ "$output" != *'stop escape'* ]] \
    || { echo "python3 path falsely refused verified head A on dirty-only escape: status=$status output=$output"; false; }
  PATH="$no_py:$tb" PROCESS_GATE_TYPECHECK_CMD=true PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true \
    run_gate --range=HEAD~1..HEAD --mode=push
  [ "$status" -ne 1 ] && [[ "$output" != *'stop escape'* ]] \
    || { echo "jq path falsely refused verified head A on dirty-only escape: status=$status output=$output"; false; }
}

@test "R3 F6: jq fallback classifies legal filename trellis-diff-status 0.py as code and fails closed on diff error" {
  local head_b head_c head_doc no_py="$BATS_TEST_TMPDIR/r3-f6-no-py" fail_git="$BATS_TEST_TMPDIR/r3-f6-fail-git"
  local dir="$PROJECT_DIR/.git/trellis-local" real_git
  real_git="$(command -v git)"
  mkdir -p "$dir" "$no_py" "$fail_git" && chmod 700 "$dir"
  printf '#!/bin/sh\nexit 127\n' > "$no_py/python3"
  chmod +x "$no_py/python3"

  head_b="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  # Seed a dirty pytest deferral on B.
  jq -nc --arg h "$head_b" '
    {schema_version:1,head:$h,tree_fingerprint:($h + " " + ("0" * 64)),stop_key:"",checks_run:0,
     commands:[],harness:"claude",verified_at:"2026-12-15T00:00:00Z",
     unverified:"deferred to the push gate",deferred:["pytest"],tree_clean:false}' > "$dir/last-verified.json"
  chmod 600 "$dir/last-verified.json"

  # Commit ONLY "trellis-diff-status 0.py" on descendant C.
  printf 'x = 1\n' > "$PROJECT_DIR/trellis-diff-status 0.py"
  git -C "$PROJECT_DIR" add -- "trellis-diff-status 0.py"
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -qm "add legal filename trellis-diff-status 0.py"
  head_c="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  # 1. Both python3 and jq fallback MUST enforce pytest for C.
  run_gate --range="$head_b..$head_c" --mode=push
  [ "$status" -eq 1 ] && [[ "$output" == *'tests: stop deferral:'*'pytest'* ]] \
    || { echo "python3 path missed pytest on trellis-diff-status 0.py: status=$status output=$output"; false; }
  PATH="$no_py:$PATH" run_gate --range="$head_b..$head_c" --mode=push
  [ "$status" -eq 1 ] && [[ "$output" == *'tests: stop deferral:'*'pytest'* ]] \
    || { echo "jq fallback missed pytest on trellis-diff-status 0.py: status=$status output=$output"; false; }

  # 2. A doc file with the same prefix ("trellis-diff-status 0.md") on a descendant
  #    from B does NOT falsely transfer the dirty deferral in either reader.
  git -C "$PROJECT_DIR" checkout -q "$head_b"
  printf 'notes\n' > "$PROJECT_DIR/trellis-diff-status 0.md"
  git -C "$PROJECT_DIR" add -- "trellis-diff-status 0.md"
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -qm "add doc trellis-diff-status 0.md"
  head_doc="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  run_gate --range="$head_b..$head_doc" --mode=push
  [[ "$output" != *'tests: stop deferral:'* ]] \
    || { echo "python3 path falsely transferred deferral for doc trellis-diff-status 0.md: $output"; false; }
  PATH="$no_py:$PATH" run_gate --range="$head_b..$head_doc" --mode=push
  [[ "$output" != *'tests: stop deferral:'* ]] \
    || { echo "jq fallback falsely transferred deferral for doc trellis-diff-status 0.md: $output"; false; }

  # 3. Failing git diff (exit 128) MUST fail closed (indeterminate deferred transfer + pytest)
  #    in both python3 and jq fallback even on a docs-only descendant.
  cat > "$fail_git/git" <<EOF
#!/usr/bin/env bash
case " \$* " in
  *" diff --no-ext-diff --no-renames --name-only -z "*) exit 128 ;;
esac
exec "$real_git" "\$@"
EOF
  chmod +x "$fail_git/git"

  PATH="$fail_git:$PATH" run_gate --range="$head_b..$head_doc" --mode=push
  [ "$status" -eq 1 ] && [[ "$output" == *'indeterminate deferred transfer'* ]] && [[ "$output" == *'pytest'* ]] \
    || { echo "python3 path did not fail closed on failing git diff: status=$status output=$output"; false; }
  PATH="$fail_git:$no_py:$PATH" run_gate --range="$head_b..$head_doc" --mode=push
  [ "$status" -eq 1 ] && [[ "$output" == *'indeterminate deferred transfer'* ]] && [[ "$output" == *'pytest'* ]] \
    || { echo "jq fallback did not fail closed on failing git diff: status=$status output=$output"; false; }

  # 4. Incomplete/unterminated NUL framing from git diff (e.g. truncated path without trailing NUL)
  #    MUST fail closed in the jq fallback rather than accepting the trailing status as clean.
  cat > "$fail_git/git" <<EOF
#!/usr/bin/env bash
case " \$* " in
  *" diff --no-ext-diff --no-renames --name-only -z "*) printf 'notes.md'; exit 0 ;;
esac
exec "$real_git" "\$@"
EOF
  chmod +x "$fail_git/git"
  PATH="$fail_git:$no_py:$PATH" run_gate --range="$head_b..$head_doc" --mode=push
  [ "$status" -eq 1 ] && [[ "$output" == *'indeterminate deferred transfer'* ]] && [[ "$output" == *'pytest'* ]] \
    || { echo "jq fallback did not fail closed on unterminated NUL framing: status=$status output=$output"; false; }
}

@test "explicit PROCESS_GATE_TEST_CMD passing downgrades undeclared typecheck/lint to notice" {
  local tb="$BATS_TEST_TMPDIR/tb-notice"
  mkdir -p "$tb"
  ln -s "$(command -v git)" "$tb/git"
  ln -s "$(command -v bash)" "$tb/bash"
  ln -s "$(command -v python3)" "$tb/python3"
  ln -s "$(command -v tr)" "$tb/tr"
  ln -s "$(command -v mktemp)" "$tb/mktemp"
  ln -s "$(command -v rm)" "$tb/rm"
  ln -s "$(command -v cat)" "$tb/cat"
  ln -s "$(command -v sed)" "$tb/sed"
  ln -s "$(command -v awk)" "$tb/awk"
  ln -s "$(command -v grep)" "$tb/grep"
  ln -s "$(command -v jq)" "$tb/jq"
  ln -s "$(command -v date)" "$tb/date"
  ln -s "$(command -v wc)" "$tb/wc"
  ln -s "$(command -v head)" "$tb/head"
  ln -s "$(command -v tail)" "$tb/tail"
  ln -s "$(command -v sort)" "$tb/sort"
  ln -s "$(command -v env)" "$tb/env"
  ln -s "$(command -v mkdir)" "$tb/mkdir"
  ln -s "$(command -v chmod)" "$tb/chmod"
  ln -s "$(command -v cp)" "$tb/cp"
  ln -s "$(command -v mv)" "$tb/mv"
  ln -s "$(command -v dirname)" "$tb/dirname"
  ln -s "$(command -v basename)" "$tb/basename"
  ln -s "$(command -v perl)" "$tb/perl"

  printf 'def ok():\n    return True\n' > "$PROJECT_DIR/app.py"
  git -C "$PROJECT_DIR" add app.py
  git -C "$PROJECT_DIR" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -qm "add pure python module"

  PATH="$tb" PROCESS_GATE_TEST_CMD=true run_gate --range=HEAD~1..HEAD
  [ "$status" -eq 0 ] || { echo "expected notice (exit 0), got status=$status output=$output"; false; }
  [[ "$output" == *'notice Tests & coverage'* ]] || { echo "$output"; false; }
  [[ "$output" == *'typecheck: not declared/detected — skipped'* ]] || { echo "$output"; false; }
  [[ "$output" == *'lint: not declared/detected — skipped'* ]] || { echo "$output"; false; }
  [[ "$output" == *'Tests: full'* ]] || { echo "$output"; false; }
}
