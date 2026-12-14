#!/usr/bin/env bats
# Tests for stop-verify.sh — Stop hook.
# Covers P1.3 (todo check runs before dirty-tree skip).

load helpers
bats_require_minimum_version 1.5.0

HOOK="$HOOKS_DIR/stop-verify.sh"
CODEX_HOOK="$CODEX_HOOKS_DIR/stop-verify.sh"
POST_EDIT_HOOK="$HOOKS_DIR/post-edit-verify.sh"
CODEX_POST_EDIT_HOOK="$CODEX_HOOKS_DIR/post-edit-verify.sh"

setup() {
  export TRELLIS_ROOT="$(cd "$HOOKS_DIR/../.." && pwd -P)"
  setup_project_dir
}

teardown() {
  teardown_project_dir
}

# Write a todos.json with given status entries.
seed_todos() {
  local mode="$1"
  mkdir -p "$PROJECT_DIR/.claude"
  case "$mode" in
    open)
      cat > "$PROJECT_DIR/.claude/todos.json" <<'EOF'
[{"status":"in_progress","content":"do thing"},{"status":"pending","content":"do other"}]
EOF
      ;;
    completed)
      cat > "$PROJECT_DIR/.claude/todos.json" <<'EOF'
[{"status":"completed","content":"done"}]
EOF
      ;;
    none)
      rm -f "$PROJECT_DIR/.claude/todos.json"
      ;;
  esac
}

make_dirty() {
  echo "x" > "$PROJECT_DIR/scratch.txt"
}

make_clean() {
  rm -f "$PROJECT_DIR/scratch.txt"
}

make_python_command() {
  local path="$1"
  local label="$2"
  cat > "$path" <<EOF
#!/usr/bin/env bash
printf '%s %s\n' '$label' "\$*" >> "\$PYTHON_TOOL_LOG"
EOF
  chmod +x "$path"
}

prepare_python_tool_project() {
  local fake_bin="$1"

  mkdir -p "$fake_bin"
  ln -s "$(command -v jq)" "$fake_bin/jq"
  printf '[mypy]\n' > "$PROJECT_DIR/mypy.ini"
  printf '[pytest]\n' > "$PROJECT_DIR/pytest.ini"
  touch "$PROJECT_DIR/test_changed.py"
  make_dirty
}

assert_python_hook_calls() {
  local fake_bin="$1"
  local call_log="$2"
  local expected="$3"
  local candidate

  for candidate in "$HOOK" "$CODEX_HOOK"; do
    : > "$call_log"
    run env PROCESS_GATE_NO_RECEIPTS=1 PYTHON_TOOL_LOG="$call_log" \
      PATH="$fake_bin:/usr/bin:/bin" bash "$candidate" <<<'{}'
    [ "$status" -eq 0 ]
    # Checks run concurrently (spec 072 U8), so the log order is not fixed.
    [ "$(sort "$call_log")" = "$(printf '%s\n' "$expected" | sort)" ]
  done
}

@test "P1.3: clean tree + open todo blocks (rc=2)" {
  seed_todos open
  make_clean
  run bash "$HOOK" <<<'{}'
  [ "$status" -eq 2 ]
  [[ "$output" == *block* ]] || false
}

@test "P1.3: clean tree + no todos passes (rc=0)" {
  seed_todos none
  make_clean
  run bash "$HOOK" <<<'{}'
  [ "$status" -eq 0 ]
}

@test "P1.3: dirty tree + open todo blocks (rc=2)" {
  seed_todos open
  make_dirty
  run bash "$HOOK" <<<'{}'
  [ "$status" -eq 2 ]
  [[ "$output" == *block* ]] || false
}

@test "P1.3: dirty tree + all-completed passes (rc=0; no toolchains)" {
  seed_todos completed
  make_dirty
  run bash "$HOOK" <<<'{}'
  [ "$status" -eq 0 ]
}

@test "P1.3: clean tree + all-completed passes (rc=0)" {
  seed_todos completed
  make_clean
  run bash "$HOOK" <<<'{}'
  [ "$status" -eq 0 ]
}

@test "P1.3: stop_hook_active short-circuits (no todo check)" {
  seed_todos open
  make_dirty
  run bash "$HOOK" <<<'{"stop_hook_active": true}'
  [ "$status" -eq 0 ]
}

@test "malformed todos.json blocks instead of reading as no open todos" {
  mkdir -p "$PROJECT_DIR/.claude"
  printf '%s\n' '{"status":"pending"' > "$PROJECT_DIR/.claude/todos.json"

  run bash "$HOOK" <<<'{}'
  [ "$status" -eq 2 ]
  printf '%s' "$output" | jq -e '.decision == "block"' >/dev/null
  printf '%s' "$output" | jq -e '.reason | startswith("TodoWrite:")' >/dev/null
  printf '%s' "$output" | jq -r '.reason' | grep -qi 'parse'
}

@test "git status failure blocks instead of taking the clean-tree shortcut" {
  local fake_bin="$BATS_TEST_TMPDIR/git-bin"
  local real_git
  real_git="$(command -v git)"
  mkdir -p "$fake_bin"
  cat > "$fake_bin/git" <<'EOF'
#!/usr/bin/env bash
for arg in "$@"; do
  if [ "$arg" = "status" ]; then
    printf '%s\n' 'fixture: git status unavailable' >&2
    exit 41
  fi
done
exec "$REAL_GIT" "$@"
EOF
  chmod +x "$fake_bin/git"

  # The decision is on stdout; the failing git also writes to stderr.
  run --separate-stderr env REAL_GIT="$real_git" PATH="$fake_bin:$PATH" bash "$HOOK" <<<'{}'
  [ "$status" -eq 2 ]
  printf '%s' "$output" | jq -e '.decision == "block"' >/dev/null
  printf '%s' "$output" | jq -e '.reason | startswith("git status:")' >/dev/null
}

@test "a selected subtree whose name starts with a hyphen is entered, not left at the root" {
  local subtree="$PROJECT_DIR/-unenterable"
  local fake_bin="$BATS_TEST_TMPDIR/lint-bin" log="$BATS_TEST_TMPDIR/lint.log"
  mkdir -p -- "$subtree" "$fake_bin"
  printf '%s\n' '{"name":"nested"}' > "$subtree/package.json"
  printf '{}\n' > "$subtree/.oxlintrc.json"
  printf '%s\n' 'changed' > "$subtree/app.js"
  # Selection resolves directories without dirname, so an option-like name
  # can neither break it nor send the checks to the repository root.
  printf '#!/bin/sh\npwd -P >> "%s"\n' "$log" > "$fake_bin/oxlint"
  chmod +x "$fake_bin/oxlint"

  run env PROCESS_GATE_NO_RECEIPTS=1 PATH="$fake_bin:$PATH" bash "$HOOK" <<<'{}'
  [ "$status" -eq 0 ]
  [ "$(cat "$log")" = "$(cd -- "$subtree" && pwd -P)" ]
}

@test "malformed package.json blocks instead of reading as no test script" {
  printf '%s\n' '{"scripts":{"test":"true"}' > "$PROJECT_DIR/package.json"

  run env PROCESS_GATE_NO_RECEIPTS=1 bash "$HOOK" <<<'{}'
  [ "$status" -eq 2 ]
  printf '%s' "$output" | jq -e '.decision == "block"' >/dev/null
  printf '%s' "$output" | jq -e '.reason | startswith("package.json:")' >/dev/null
  printf '%s' "$output" | jq -r '.reason' | grep -qi 'parse'
}

@test "L1: nested-review bypass skips dirty-tree verification in both twins; normal calls still block" {
  seed_todos open
  make_dirty

  local candidate jq_free_path
  jq_free_path="$(make_jq_free_path)"
  for candidate in "$HOOK" "$CODEX_HOOK"; do
    run env TRELLIS_REVIEW_IN_PROGRESS=1 PATH="$jq_free_path" bash "$candidate" <<<'{}'
    [ "$status" -eq 0 ]
    [ -z "$output" ]

    run env -u TRELLIS_REVIEW_IN_PROGRESS bash "$candidate" <<<'{}'
    if [ "$candidate" = "$CODEX_HOOK" ]; then
      [ "$status" -eq 0 ]
    else
      [ "$status" -eq 2 ]
    fi
    printf '%s' "$output" | jq -e '.decision == "block"' >/dev/null
    printf '%s' "$output" | jq -e '.reason | startswith("TodoWrite:")' >/dev/null
  done
}

@test "M14: absolute edited Go file formats in place via gofmt in both post-edit verifier twins" {
  local module_dir="$PROJECT_DIR/services/api"
  local source_file
  local fake_bin="$BATS_TEST_TMPDIR/bin"
  local call_log="$BATS_TEST_TMPDIR/go-calls.log"
  local input candidate

  printf '{"schema_version":1,"project_id":"go-fx","post_edit":{"format_on_save":true}}\n' > "$PROJECT_DIR/.trellis.json"
  mkdir -p "$module_dir/pkg" "$fake_bin"
  module_dir="$(cd "$module_dir" && pwd -P)"
  source_file="$module_dir/pkg/handler.go"
  printf 'module example.com/api\n\ngo 1.22\n' > "$module_dir/go.mod"
  printf 'package pkg\n' > "$source_file"
  ln -s "$(command -v jq)" "$fake_bin/jq"
  cat > "$fake_bin/gofmt" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GO_CALL_LOG"
EOF
  chmod +x "$fake_bin/gofmt"
  input="$(jq -nc --arg path "$source_file" '{tool_input: {file_path: $path}}')"

  # The Codex twin runs in place from this tree, as the rendered hooks.json
  # does; its shared-lib fallback is bound to TRELLIS_ROOT (spec 055 R1.1).
  for candidate in "$POST_EDIT_HOOK" "$CODEX_POST_EDIT_HOOK"; do
    : > "$call_log"
    run env GO_CALL_LOG="$call_log" PATH="$fake_bin:/usr/bin:/bin" \
      TRELLIS_ROOT="$(cd "$HOOKS_DIR/../.." && pwd -P)" bash "$candidate" <<<"$input"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ "$(wc -l < "$call_log" | tr -d ' ')" -eq 1 ]
    [ "$(cat "$call_log")" = "-w $source_file" ]
  done
}

@test "Python checks prefer the project venv in both stop-hook twins" {
  local fake_bin="$BATS_TEST_TMPDIR/bin"
  local local_log="$BATS_TEST_TMPDIR/local-tools.log"
  local global_log="$BATS_TEST_TMPDIR/global-tools.log"
  local candidate tool

  seed_todos completed
  mkdir -p "$PROJECT_DIR/.venv/bin" "$fake_bin"
  printf '[tool.mypy]\n' > "$PROJECT_DIR/pyproject.toml"
  printf 'value: int = 1\n' > "$PROJECT_DIR/test_changed.py"

  for tool in mypy pytest; do
    cat > "$PROJECT_DIR/.venv/bin/$tool" <<'EOF'
#!/bin/sh
printf '%s %s\n' "$(basename "$0")" "$*" >> "$LOCAL_TOOL_LOG"
EOF
    cat > "$fake_bin/$tool" <<'EOF'
#!/bin/sh
printf '%s %s\n' "$(basename "$0")" "$*" >> "$GLOBAL_TOOL_LOG"
exit 99
EOF
    chmod +x "$PROJECT_DIR/.venv/bin/$tool" "$fake_bin/$tool"
  done

  for candidate in "$HOOK" "$CODEX_HOOK"; do
    : > "$local_log"
    : > "$global_log"
    run env PROCESS_GATE_NO_RECEIPTS=1 LOCAL_TOOL_LOG="$local_log" \
      GLOBAL_TOOL_LOG="$global_log" PATH="$fake_bin:/usr/bin:/bin" \
      bash "$candidate" <<<'{}'
    [ "$status" -eq 0 ]
    [ "$(sort "$local_log")" = 'mypy ./test_changed.py' ]
    [ ! -s "$global_log" ]
  done
}


# mypy files fixtures: pyproject-only config (no mypy.ini) plus a fake global
# mypy that records its argv. Both independent Stop-hook copies must honor
# the same configured targets and tool precedence.
prepare_mypy_files_project() {
  local fake_bin="$1"

  mkdir -p "$fake_bin"
  ln -s "$(command -v jq)" "$fake_bin/jq"
  touch "$PROJECT_DIR/test_changed.py"
  make_dirty
  make_python_command "$fake_bin/mypy" global-mypy
}

run_mypy_files_hook() {
  local fake_bin="$1"
  local call_log="$2"

  : > "$call_log"
  run env PROCESS_GATE_NO_RECEIPTS=1 PYTHON_TOOL_LOG="$call_log" \
    PATH="$fake_bin:/usr/bin:/bin" bash "${3:-$HOOK}" <<<'{}'
}

@test "mypy files: configured [tool.mypy] files are deferred to the gate" {
  local fake_bin="$BATS_TEST_TMPDIR/mypy-files-bin"
  local call_log="$BATS_TEST_TMPDIR/mypy-files.log"

  prepare_mypy_files_project "$fake_bin"
  printf '%s\n' '[tool.ruff]' 'line-length = 100' \
    '[tool.mypy] # typed' 'files=["src"]' > "$PROJECT_DIR/pyproject.toml"

  assert_python_hook_calls "$fake_bin" "$call_log" ''
  [[ "$output" == *'typecheck (mypy) deferred to the gate'* ]] || { echo "$output"; false; }
}

@test "mypy files: [tool.mypy] without files checks changed Python files" {
  local fake_bin="$BATS_TEST_TMPDIR/mypy-files-bin"
  local call_log="$BATS_TEST_TMPDIR/mypy-files.log"

  prepare_mypy_files_project "$fake_bin"
  printf '%s\n' '[tool.mypy]' 'strict = true' > "$PROJECT_DIR/pyproject.toml"

  assert_python_hook_calls "$fake_bin" "$call_log" 'global-mypy ./test_changed.py'
}

@test "mypy files: commented, other-table, and override files keys keep changed-file targeting" {
  local fake_bin="$BATS_TEST_TMPDIR/mypy-files-bin"
  local call_log="$BATS_TEST_TMPDIR/mypy-files.log"

  prepare_mypy_files_project "$fake_bin"
  printf '%s\n' \
    '# files = ["commented"]' \
    '[tool.ruff]' 'files = ["ruff-only"]' \
    '[tool.mypy]' \
    '# files = ["also-commented"]' \
    'strict = true # files = ["trailing-comment"]' \
    '[tool.pytest.ini_options]' 'files = ["tests"]' \
    '[[tool.mypy.overrides]]' 'module = "pkg.*"' 'files = ["override"]' \
    > "$PROJECT_DIR/pyproject.toml"

  assert_python_hook_calls "$fake_bin" "$call_log" 'global-mypy ./test_changed.py'
}

@test "mypy files: mypy.ini keeps changed-file targeting over pyproject files" {
  local fake_bin="$BATS_TEST_TMPDIR/mypy-files-bin"
  local call_log="$BATS_TEST_TMPDIR/mypy-files.log"

  prepare_mypy_files_project "$fake_bin"
  printf '[mypy]\n' > "$PROJECT_DIR/mypy.ini"
  printf '[tool.mypy]\nfiles = ["src"]\n' > "$PROJECT_DIR/pyproject.toml"

  assert_python_hook_calls "$fake_bin" "$call_log" 'global-mypy ./test_changed.py'
}

@test "mypy files: .mypy.ini keeps changed-file targeting over pyproject files" {
  local fake_bin="$BATS_TEST_TMPDIR/mypy-files-bin"
  local call_log="$BATS_TEST_TMPDIR/mypy-files.log"

  prepare_mypy_files_project "$fake_bin"
  printf '[mypy]\n' > "$PROJECT_DIR/.mypy.ini"
  printf '[tool.mypy]\nfiles = ["src"]\n' > "$PROJECT_DIR/pyproject.toml"

  assert_python_hook_calls "$fake_bin" "$call_log" 'global-mypy ./test_changed.py'
}

@test "mypy files: empty or malformed [tool.mypy] files are gate work" {
  local fake_bin="$BATS_TEST_TMPDIR/mypy-files-bin"
  local call_log="$BATS_TEST_TMPDIR/mypy-files.log"
  local body candidate

  prepare_mypy_files_project "$fake_bin"
  cat > "$fake_bin/mypy" <<'EOF'
#!/usr/bin/env bash
printf '%s %s\n' 'global-mypy' "$*" >> "$PYTHON_TOOL_LOG"
printf '%s\n' 'mypy: error: fixture failure'
exit 2
EOF
  for candidate in "$HOOK" "$CODEX_HOOK"; do
    for body in 'files = []' 'files = ['; do
      printf '[tool.mypy]\n%s\n' "$body" > "$PROJECT_DIR/pyproject.toml"
      run_mypy_files_hook "$fake_bin" "$call_log" "$candidate"
      [ "$status" -eq 0 ]
      [[ "$output" == *'typecheck (mypy) deferred to the gate'* ]] || { echo "$output"; false; }
      [ ! -s "$call_log" ]
    done
  done
}

@test "mypy files: configured files defer mypy and the venv pytest never runs" {
  local fake_bin="$BATS_TEST_TMPDIR/mypy-files-bin"
  local call_log="$BATS_TEST_TMPDIR/mypy-files.log"
  local local_log="$BATS_TEST_TMPDIR/mypy-venv.log"
  local tool candidate

  prepare_mypy_files_project "$fake_bin"
  mkdir -p "$PROJECT_DIR/.venv/bin"
  printf '%s\n' '[tool.mypy]' 'files = ["src"]' > "$PROJECT_DIR/pyproject.toml"
  touch "$PROJECT_DIR/uv.lock"
  make_python_command "$fake_bin/uv" uv
  for tool in mypy pytest; do
    cat > "$PROJECT_DIR/.venv/bin/$tool" <<'EOF'
#!/bin/sh
printf '%s %s\n' "$(basename "$0")" "$*" >> "$LOCAL_TOOL_LOG"
EOF
    chmod +x "$PROJECT_DIR/.venv/bin/$tool"
  done

  for candidate in "$HOOK" "$CODEX_HOOK"; do
    : > "$local_log"
    : > "$call_log"
    run env PROCESS_GATE_NO_RECEIPTS=1 LOCAL_TOOL_LOG="$local_log" \
      PYTHON_TOOL_LOG="$call_log" PATH="$fake_bin:/usr/bin:/bin" bash "$candidate" <<<'{}'
    [ "$status" -eq 0 ]
    [ ! -s "$local_log" ]
    [ ! -s "$call_log" ]
  done
}

@test "mypy files: configured files defer mypy and uv runs no pytest" {
  local fake_bin="$BATS_TEST_TMPDIR/mypy-files-bin"
  local call_log="$BATS_TEST_TMPDIR/mypy-files.log"

  prepare_mypy_files_project "$fake_bin"
  printf '%s\n' '[tool.mypy]' 'files = ["src"]' > "$PROJECT_DIR/pyproject.toml"
  touch "$PROJECT_DIR/uv.lock"
  make_python_command "$fake_bin/uv" uv

  assert_python_hook_calls "$fake_bin" "$call_log" ''
}

# The doc-only classifier reads its input to the end: a producer that writes
# after the first code path never meets a closed pipe (the intermittent
# "printf: write error: Broken pipe" on stderr beside the Stop document).
@test "the doc-only classifier drains its input after the first code path" {
  local core="$HOOKS_DIR/lib/stop-verify-core.sh" defs
  defs="$(awk '/^_se_doc_path\(\) \{/,/^\}/; /^_se_all_doc_paths\(\) \{/,/^\}/' "$core")"
  [ -n "$defs" ]
  run bash -c 'eval "$1"; trap "" PIPE
    { printf "src/app.py\n"; sleep 0.3; for i in $(seq 1 2000); do printf "docs/n%s.md\n" "$i"; done; } | _se_all_doc_paths' _ "$defs"
  [ "$status" -eq 1 ] || { echo "$status: $output"; false; }
  [[ "$output" != *'Broken pipe'* ]] || { echo "$output"; false; }
  run bash -c 'eval "$1"; printf "a.md\nb.rst\n" | _se_all_doc_paths' _ "$defs"
  [ "$status" -eq 0 ]
}

@test "mixed Python and Rust manifests defer every cargo command, the build checks included" {
  local fake_bin="$BATS_TEST_TMPDIR/bin"
  local cargo_log="$BATS_TEST_TMPDIR/cargo.log"
  local candidate

  seed_todos completed
  mkdir -p "$fake_bin"
  printf '[build-system]\nrequires = []\n' > "$PROJECT_DIR/pyproject.toml"
  printf '[package]\nname = "mixed"\nversion = "0.1.0"\n' > "$PROJECT_DIR/Cargo.toml"
  cat > "$fake_bin/cargo" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$CARGO_LOG"
EOF
  chmod +x "$fake_bin/cargo"

  for candidate in "$HOOK" "$CODEX_HOOK"; do
    : > "$cargo_log"
    run env PROCESS_GATE_NO_RECEIPTS=1 CARGO_LOG="$cargo_log" \
      PATH="$fake_bin:/usr/bin:/bin" bash "$candidate" <<<'{}'
    [ "$status" -eq 0 ]
    [ ! -s "$cargo_log" ] || { cat "$cargo_log"; false; }
    [[ "$output" == *'checks that run project build code deferred to the push gate, not run at Stop: cargo check, cargo clippy.'* ]] || { echo "$output"; false; }
  done
}

@test "T8: lock files do not make Stop provision mypy" {
  local fake_bin="$BATS_TEST_TMPDIR/python-bin"
  local call_log="$BATS_TEST_TMPDIR/python-calls.log"

  prepare_python_tool_project "$fake_bin"
  touch "$PROJECT_DIR/poetry.lock" "$PROJECT_DIR/uv.lock"
  make_python_command "$fake_bin/poetry" poetry
  make_python_command "$fake_bin/uv" uv
  make_python_command "$fake_bin/mypy" global-mypy
  make_python_command "$fake_bin/pytest" global-pytest

  assert_python_hook_calls "$fake_bin" "$call_log" 'global-mypy ./test_changed.py'
}

@test "T8: Stop uses installed mypy when uv also has a lockfile" {
  local fake_bin="$BATS_TEST_TMPDIR/python-bin"
  local call_log="$BATS_TEST_TMPDIR/python-calls.log"

  prepare_python_tool_project "$fake_bin"
  touch "$PROJECT_DIR/uv.lock"
  make_python_command "$fake_bin/uv" uv
  make_python_command "$fake_bin/mypy" global-mypy
  make_python_command "$fake_bin/pytest" global-pytest

  assert_python_hook_calls "$fake_bin" "$call_log" 'global-mypy ./test_changed.py'
}

@test "T8: poetry.lock alone does not select Poetry in both stop verifiers" {
  local fake_bin="$BATS_TEST_TMPDIR/python-bin"
  local call_log="$BATS_TEST_TMPDIR/python-calls.log"

  prepare_python_tool_project "$fake_bin"
  touch "$PROJECT_DIR/poetry.lock"
  make_python_command "$fake_bin/poetry" poetry
  make_python_command "$fake_bin/mypy" global-mypy
  make_python_command "$fake_bin/pytest" global-pytest

  assert_python_hook_calls "$fake_bin" "$call_log" "$(printf '%s\n' \
    'global-mypy ./test_changed.py')"
}

@test "T8: global Python tools remain the final fallback in both stop verifiers" {
  local fake_bin="$BATS_TEST_TMPDIR/python-bin"
  local call_log="$BATS_TEST_TMPDIR/python-calls.log"

  prepare_python_tool_project "$fake_bin"
  make_python_command "$fake_bin/mypy" global-mypy
  make_python_command "$fake_bin/pytest" global-pytest

  assert_python_hook_calls "$fake_bin" "$call_log" "$(printf '%s\n' \
    'global-mypy ./test_changed.py')"
}
