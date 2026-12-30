#!/usr/bin/env bats

load helpers

setup() {
  export HOME="$BATS_TEST_TMPDIR/home" TRELLIS_HOME="$BATS_TEST_TMPDIR/trellis"
  export TRELLIS_ROOT="$(cd "$HOOKS_DIR/../.." && pwd -P)"
  export PROCESS_GATE_NO_RECEIPTS=1 CALL_LOG="$BATS_TEST_TMPDIR/calls"
  unset DOCKER_HOST DOCKER_CONTEXT CONTAINER_HOST
  mkdir -p "$HOME" "$TRELLIS_HOME" "$BATS_TEST_TMPDIR/bin" "$BATS_TEST_TMPDIR/main"
  project="$(cd "$BATS_TEST_TMPDIR/main" && pwd -P)"
  export CODEX_PROJECT_DIR="$project" CLAUDE_PROJECT_DIR="$project"
  git -C "$project" init -q
  git -C "$project" config user.name test
  git -C "$project" config user.email test@example.invalid
  printf '[pytest]\n' > "$project/pytest.ini"
  : > "$project/ruff.toml"
  mkdir "$project/tests"
  touch "$project/tests/test_changed.py" "$project/tests/test_other.py"
  git -C "$project" add .
  git -C "$project" commit -qm init
  ln -s "$(command -v jq)" "$BATS_TEST_TMPDIR/bin/jq"
  # Every runner logs its working directory, argv and container environment
  # as one JSON record, so a test compares argument boundaries, not a joined
  # string. Ruff takes the changed Python files, so it carries the scope
  # assertions; no test runner may ever start.
  recorder "$BATS_TEST_TMPDIR/bin/ruff" ruff 0
  inert pytest npm pnpm npx yarn vitest jest fasttest
  # go also typechecks and lints at Stop; only its test subcommand is a suite,
  # and it fails if called. cargo compiles build scripts, so Stop never runs it.
  inert cargo
  recorder "$BATS_TEST_TMPDIR/bin/go" go '97 if sys.argv[1:2] == ["test"] else 0'
  export PATH="$BATS_TEST_TMPDIR/bin:/usr/bin:/bin"
  : > "$CALL_LOG"
}

# recorder <path> <name> <exit expression> [interpreter]
recorder() {
  cat > "$1" <<PY
#!${4:-/usr/bin/env python3}
import json, os, sys
with open(os.environ["CALL_LOG"], "a") as f:
    f.write(json.dumps({"tool": "$2", "cwd": os.path.realpath(os.getcwd()), "argv": sys.argv[1:],
        "env": {k: os.environ[k] for k in ("DOCKER_HOST", "DOCKER_CONTEXT", "CONTAINER_HOST") if k in os.environ}}) + "\n")
sys.exit($3)
PY
  chmod +x "$1"
}

# inert <name>... — a runner that must never start: it records the call and
# fails, so a run would also block the Stop.
inert() {
  local name
  for name in "$@"; do recorder "$BATS_TEST_TMPDIR/bin/$name" "$name" 97; done
}

# record_stop — last-verified.json records a Stop on the tree as it is now
# (one that deferred its checks); the commits after it are the committed
# range of the next Stop.
record_stop() {
  bash -c 'source "$1/lib/deps.sh"; fp=$(_se_tree_fingerprint "$2" "") && _se_last_verified_write_deferred "$2" "$fp" codex "" true checks' \
    _ "$CODEX_HOOKS_DIR" "$project"
  [ -f "$project/.git/trellis-local/last-verified.json" ]
}

invoke_stop() {
  run bash -c 'cd "$1" && exec /bin/bash "$2"' _ "$2" "$1" <<<"$3"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

both_hooks() { printf '%s\n' "$CODEX_HOOKS_DIR/stop-verify.sh" "$HOOKS_DIR/stop-verify.sh"; }

# assert_calls <jq array of {tool,cwd,argv}> — exactly these runs, in any order.
assert_calls() {
  jq -se --argjson want "$1" 'map({tool, cwd, argv}) | sort_by(.tool, .argv) == ($want | sort_by(.tool, .argv))' "$CALL_LOG" >/dev/null \
    || { echo "calls:"; cat "$CALL_LOG"; echo "output: $output"; return 1; }
}

# ruff_call <cwd> <path>... — the one Ruff run Stop plans for these files.
ruff_call() {
  local cwd="$1"
  shift
  jq -nc --arg cwd "$cwd" '[{tool:"ruff",cwd:$cwd,argv:(["check","--"] + $ARGS.positional)}]' --args "$@"
}

# No test runner started, and the deferral left no pass to reuse or present.
assert_no_tests() {
  jq -se 'all(.[]; (.tool | IN("pytest","npm","pnpm","npx","yarn","vitest","jest","fasttest") | not)
    and .tool != "cargo" and (.tool == "go" and .argv[0] == "test" | not))' "$CALL_LOG" >/dev/null \
    || { echo "calls:"; cat "$CALL_LOG"; return 1; }
  # Explicit returns: called in an || list, a bare failing test would be
  # masked by the next one.
  [ -z "$(find "$TRELLIS_HOME" -path '*/stop-receipts/*' -type f -print -quit)" ] || { echo "a pass receipt was written"; return 1; }
  local lv
  lv="$(find "$project/.git" -name last-verified.json -print -quit)"
  if [ -n "$lv" ]; then
    jq -e '.checks_run == 0 and .unverified == "deferred to the push gate"' "$lv" >/dev/null \
      || { echo "a verified structural record was written: $(cat "$lv")"; return 1; }
  fi
}

# assert_tests_deferred <names> — the one visible line naming the suites.
assert_tests_deferred() {
  printf '%s\n' "$output" | jq -es --arg line "stop-verify: tests deferred to the push gate, not run at Stop: $1." \
    'length == 1 and (.[0] | (.systemMessage // .additionalContext) | split("\n") | index($line) != null)' >/dev/null \
    || { echo "$output"; return 1; }
  assert_no_tests
}

assert_deferred() {
  printf '%s\n' "$output" | jq -es --arg what "${1:-}" 'length == 1 and (.[0] | (.systemMessage // .additionalContext)
    | contains("deferred to the") and contains($what))' >/dev/null || { echo "$output"; return 1; }
  [ ! -s "$CALL_LOG" ] || { cat "$CALL_LOG"; return 1; }
  assert_no_tests
}

write_fast() {
  jq -nc --arg root "$project" --arg cmd "$1" '{projects:{($root):{stop_checks:{fast:$cmd}}}}' > "$TRELLIS_HOME/config.json"
  chmod 600 "$TRELLIS_HOME/config.json"
}

@test "Stop never runs a test suite: pytest, a vitest script, cargo test, go test and the fast command are deferred" {
  local hook
  printf '{"name":"root","scripts":{"test":"vitest run"}}\n' > "$project/package.json"
  printf '[package]\nname = "root"\nversion = "0.1.0"\n' > "$project/Cargo.toml"
  printf 'module example.invalid/stop\n' > "$project/go.mod"
  mkdir -p "$project/src" "$project/pkg/one"
  printf 'fn main() {}\n' > "$project/src/main.rs"
  printf 'package one\n' > "$project/pkg/one/one.go"
  printf 'def test_changed():\n    pass\n' > "$project/tests/test_changed.py"
  write_fast fasttest
  while IFS= read -r hook; do
    : > "$CALL_LOG"
    invoke_stop "$hook" "$project" '{}'
    assert_tests_deferred 'package test script, pytest, cargo test, go test' || { echo "$hook"; return 1; }
    [[ "$output" == *'stop-verify: stop_checks.fast (fasttest) is retired and never runs: the push gate runs only tracked commands, so cover it with PROCESS_GATE_TEST_CMD.'* ]] || { echo "$hook: $output"; return 1; }
    [[ "$output" == *'checks that run project build code deferred to the push gate, not run at Stop: cargo check, cargo clippy.'* ]] || { echo "$hook: $output"; return 1; }
    [[ "$output" == *'typecheck (go vet) deferred to the gate (the module manifest changed'* ]] || { echo "$hook: $output"; return 1; }
    assert_calls "$(ruff_call "$project" ./tests/test_changed.py)"
  done < <(both_hooks)
}

@test "a selected package's jest script is deferred, never run" {
  local hook
  mkdir -p "$project/web"
  printf '{"name":"web","scripts":{"test":"jest --ci"}}\n' > "$project/web/package.json"
  printf 'console.log(1)\n' > "$project/web/app.js"
  while IFS= read -r hook; do
    invoke_stop "$hook" "$project" '{}'
    assert_tests_deferred 'package test script' || { echo "$hook"; return 1; }
    [ ! -s "$CALL_LOG" ]
  done < <(both_hooks)
}

@test "every check Stop runs sees an unreachable DOCKER_HOST and no other container endpoint" {
  local hook
  printf '# edit\n' > "$project/tests/test_changed.py"
  while IFS= read -r hook; do
    : > "$CALL_LOG"
    run env DOCKER_HOST=unix:///var/run/docker.sock DOCKER_CONTEXT=colima CONTAINER_HOST=unix:///run/podman.sock \
      bash -c 'cd "$1" && exec /bin/bash "$2"' _ "$project" "$hook" <<<'{}'
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    jq -se 'length == 1 and .[0].tool == "ruff" and .[0].env == {"DOCKER_HOST":"unix:///nonexistent/docker.sock"}' "$CALL_LOG" >/dev/null \
      || { echo "$hook"; cat "$CALL_LOG"; return 1; }
  done < <(both_hooks)
}

@test "legacy Stop launchers pin the endpoint before their first subprocess" {
  local bin="$BATS_TEST_TMPDIR/bin" tool dir hook observed failed=0
  for tool in cat dirname git; do
    cat > "$bin/$tool" <<'SH'
#!/bin/sh
tool=${0##*/}
printf '%s|%s|%s|%s\n' "$tool" "${DOCKER_HOST-unset}" "${DOCKER_CONTEXT-unset}" "${CONTAINER_HOST-unset}" >> "$CALL_LOG"
if [ -x "/usr/bin/$tool" ]; then exec "/usr/bin/$tool" "$@"; fi
exec "/bin/$tool" "$@"
SH
    chmod +x "$bin/$tool"
  done
  for dir in "$HOOKS_DIR" "$CODEX_HOOKS_DIR"; do
    for hook in stop-verify ui-verify stamp-turn save-context-log; do
      # Claude's writer is PreCompact, whereas Codex's writer runs at Stop.
      if [ "$hook" = save-context-log ] && [ "$dir" = "$HOOKS_DIR" ]; then continue; fi
      : > "$CALL_LOG"
      run env DOCKER_HOST=unix:///trellis-fixture/docker.sock DOCKER_CONTEXT=fixture CONTAINER_HOST=unix:///trellis-fixture/podman.sock \
        /bin/bash -c 'cd "$1" && exec /bin/bash "$2"' _ "$project" "$dir/$hook.sh" <<<'{"stop_hook_active":true}'
      [ "$status" -eq 0 ] || { echo "$dir/$hook: $output"; return 1; }
      IFS= read -r observed < "$CALL_LOG" || { echo "$dir/$hook started no probe"; return 1; }
      [[ "$observed" = *'|unix:///nonexistent/docker.sock|unset|unset' ]] || { echo "$dir/$hook: $observed"; failed=1; }
      if [ "$hook" = stop-verify ]; then
        # The reentrant Stop exits early: every probe it starts sees the pin.
        observed=$(grep -v '|unix:///nonexistent/docker.sock|unset|unset$' "$CALL_LOG") && { echo "$dir/$hook: $observed"; failed=1; }
      fi
    done
  done
  [ "$failed" -eq 0 ]
}

@test "Stop checks changed files in the linked worktree named by the event" {
  local linked="$BATS_TEST_TMPDIR/lane" event hook
  git -C "$project" worktree add -q -b lane "$linked"
  linked="$(cd "$linked" && pwd -P)"
  event="$(jq -nc --arg cwd "$linked/tests" '{cwd:$cwd}')"
  printf '# outside lane\n' > "$project/tests/test_other.py"
  printf '# lane edit\n' > "$linked/tests/test_changed.py"
  while IFS= read -r hook; do
    : > "$CALL_LOG"
    invoke_stop "$hook" "$project" "$event"
    assert_calls "$(ruff_call "$linked" ./tests/test_changed.py)"
    assert_tests_deferred pytest
  done < <(both_hooks)
}

@test "Stop keeps every changed path whole, including spaces, Unicode and a leading hyphen" {
  local hook
  mkdir -p "$project/tests/with space" "$project/-dash"
  printf '# edit\n' > "$project/tests/test_changed.py"
  printf '# new\n' > "$project/tests/with space/test_ünï.py"
  printf '# new\n' > "$project/-dash/test_h.py"
  while IFS= read -r hook; do
    : > "$CALL_LOG"
    invoke_stop "$hook" "$project" '{}'
    assert_calls "$(ruff_call "$project" ./-dash/test_h.py ./tests/test_changed.py "./tests/with space/test_ünï.py")"
  done < <(both_hooks)
}

@test "Stop selects a package whose name starts with a hyphen" {
  mkdir "$project/-pkg"
  printf '[tool.ruff]\n' > "$project/-pkg/pyproject.toml"
  printf '# new\n' > "$project/-pkg/test_dash.py"
  invoke_stop "$CODEX_HOOKS_DIR/stop-verify.sh" "$project" '{}'
  assert_calls "$(ruff_call "$project/-pkg" ./test_dash.py)"
}

@test "Stop binds a deleted event cwd through its linked worktree, never the primary" {
  local linked="$BATS_TEST_TMPDIR/lane" event hook
  git -C "$project" worktree add -q --detach "$linked"
  linked="$(cd "$linked" && pwd -P)"
  printf '# lane edit\n' > "$linked/tests/test_changed.py"
  event="$(jq -nc --arg cwd "$linked/tests/gone/deeper" '{cwd:$cwd}')"
  while IFS= read -r hook; do
    : > "$CALL_LOG"
    invoke_stop "$hook" "$project" "$event"
    assert_calls "$(ruff_call "$linked" ./tests/test_changed.py)"
  done < <(both_hooks)
}

@test "Stop refuses a cwd inside a registered worktree that no longer exists" {
  local linked event hook relative="$project/nested/rel"
  linked="$project/.claude/worktrees/lane"
  mkdir -p "$project/.claude/worktrees" "$project/nested"
  printf '/.claude/\n/nested/\n' >> "$project/.git/info/exclude"
  git -C "$project" worktree add -q --detach "$linked"
  # Relative worktree metadata is resolved from its own entry, not the caller.
  git -C "$project" worktree add -q --detach --relative-paths "$relative"
  printf '# primary edit\n' > "$project/tests/test_changed.py"
  rm -rf "$linked" "$relative"
  inert ruff
  for event in "$(jq -nc --arg cwd "$linked/tests" '{cwd:$cwd}')" "$(jq -nc --arg cwd "$relative/tests" '{cwd:$cwd}')"; do
    while IFS= read -r hook; do
      run bash -c 'cd "$1" && exec /bin/bash "$2"' _ "$project" "$hook" <<<"$event"
      printf '%s\n' "$output" | jq -e '.decision == "block" and (.reason | startswith("project directory:"))' >/dev/null || { echo "$event: $output"; return 1; }
      [ ! -s "$CALL_LOG" ]
    done < <(both_hooks)
  done
}

@test "Stop refuses a lane that lost its .git marker instead of checking the enclosing primary" {
  local linked="$project/.claude/worktrees/lane" event hook
  mkdir -p "$project/.claude/worktrees"
  printf '/.claude/\n' >> "$project/.git/info/exclude"
  git -C "$project" worktree add -q --detach "$linked"
  printf '# primary edit\n' > "$project/tests/test_changed.py"
  printf '# lane edit\n' > "$linked/tests/test_changed.py"
  rm "$linked/.git"
  # Git now discovers the primary from the lane's directories.
  [ "$(git -C "$linked/tests" rev-parse --show-toplevel)" = "$project" ]
  inert ruff
  while IFS= read -r hook; do
    # From inside the lane, from the lane as the project, and named by the event.
    for event in '{}' "$(jq -nc --arg cwd "$linked/tests" '{cwd:$cwd}')"; do
      run bash -c 'cd "$1" && exec /bin/bash "$2"' _ "$linked/tests" "$hook" <<<"$event"
      printf '%s\n' "$output" | jq -e '.decision == "block" and (.reason | startswith("project directory:"))' >/dev/null || { echo "$hook $event: $output"; return 1; }
      run env CLAUDE_PROJECT_DIR="$linked" CODEX_PROJECT_DIR="$linked" bash -c 'cd "$1" && exec /bin/bash "$2"' _ "$linked" "$hook" <<<"$event"
      printf '%s\n' "$output" | jq -e '.decision == "block" and (.reason | startswith("project directory:"))' >/dev/null || { echo "$hook $event as project: $output"; return 1; }
    done
    [ ! -s "$CALL_LOG" ] || { cat "$CALL_LOG"; return 1; }
  done < <(both_hooks)
}

@test "Stop refuses an unmarked lane outside the primary instead of checking the primary" {
  local linked="$BATS_TEST_TMPDIR/outside-lane" event hook
  git -C "$project" worktree add -q --detach "$linked"
  linked="$(cd "$linked" && pwd -P)"
  printf '# primary edit\n' > "$project/tests/test_changed.py"
  printf '# lane edit\n' > "$linked/tests/test_changed.py"
  rm "$linked/.git"
  # No checkout owns the lane's directories any more.
  ! git -C "$linked/tests" rev-parse --show-toplevel 2>/dev/null
  inert ruff
  while IFS= read -r hook; do
    for event in '{}' "$(jq -nc --arg cwd "$linked/tests" '{cwd:$cwd}')"; do
      run bash -c 'cd "$1" && exec /bin/bash "$2"' _ "$linked/tests" "$hook" <<<"$event"
      printf '%s\n' "$output" | jq -e '.decision == "block" and (.reason | startswith("project directory:"))' >/dev/null || { echo "$hook $event: $output"; return 1; }
    done
    [ ! -s "$CALL_LOG" ] || { cat "$CALL_LOG"; return 1; }
  done < <(both_hooks)
  # A directory no checkout owns and no worktree is registered at still binds
  # to the configured project.
  mkdir "$BATS_TEST_TMPDIR/stray"
  recorder "$BATS_TEST_TMPDIR/bin/ruff" ruff 0
  invoke_stop "$CODEX_HOOKS_DIR/stop-verify.sh" "$BATS_TEST_TMPDIR/stray" '{}'
  assert_calls "$(ruff_call "$project" ./tests/test_changed.py)"
}

@test "Stop refuses an unmarked lane inside an unrelated Git checkout" {
  local enclosing="$project/unrelated" linked hook event
  linked="$enclosing/lane"
  mkdir "$enclosing"
  printf '/unrelated/\n' >> "$project/.git/info/exclude"
  git -C "$enclosing" init -q
  git -C "$project" worktree add -q --detach "$linked"
  printf '# primary edit\n' > "$project/tests/test_changed.py"
  rm "$linked/.git"
  [ "$(git -C "$linked/tests" rev-parse --show-toplevel)" = "$enclosing" ]
  while IFS= read -r hook; do
    : > "$CALL_LOG"
    invoke_stop "$hook" "$enclosing" '{}'
    assert_calls "$(ruff_call "$project" ./tests/test_changed.py)"
    : > "$CALL_LOG"
    for event in '{}' "$(jq -nc --arg cwd "$linked/tests" '{cwd:$cwd}')"; do
      run bash -c 'cd "$1" && exec /bin/bash "$2"' _ "$linked/tests" "$hook" <<<"$event"
      printf '%s\n' "$output" | jq -e '.decision == "block" and (.reason | startswith("project directory:"))' >/dev/null || { echo "$hook $event: $output"; return 1; }
      [ ! -s "$CALL_LOG" ] || { cat "$CALL_LOG"; return 1; }
    done
  done < <(both_hooks)
}

@test "Stop preserves a registered lane's trailing newline even after the lane loses its marker" {
  local plain="$project/wt/lane" linked hook event
  linked="$plain"$'\n'
  mkdir -p "$plain/tests"
  printf '/wt/\n' >> "$project/.git/info/exclude"
  git -C "$project" worktree add -q --detach "$linked"
  printf '# primary edit\n' > "$project/tests/test_changed.py"
  rm "$linked/.git"
  while IFS= read -r hook; do
    : > "$CALL_LOG"
    for event in '{}' "$(jq -nc --arg cwd "$linked/tests" '{cwd:$cwd}')"; do
      run bash -c 'cd "$1" && exec /bin/bash "$2"' _ "$linked/tests" "$hook" <<<"$event"
      printf '%s\n' "$output" | jq -e '.decision == "block" and (.reason | startswith("project directory:"))' >/dev/null || { echo "$hook $event: $output"; return 1; }
      [ ! -s "$CALL_LOG" ] || { cat "$CALL_LOG"; return 1; }
    done
    # The neighboring path without the newline is not a registered lane.
    invoke_stop "$hook" "$plain/tests" '{}'
    assert_calls "$(ruff_call "$project" ./tests/test_changed.py)"
  done < <(both_hooks)
}

@test "Stop never binds a newline-terminated checkout to a worktree with the same name minus the newline" {
  local neighbor linked hook event
  neighbor="$(cd "$BATS_TEST_TMPDIR" && pwd -P)/lane"
  linked="$neighbor"$'\n'
  git -C "$project" worktree add -q --detach "$neighbor"
  git -C "$project" worktree add -q --detach "$linked"
  printf '# neighbor edit\n' > "$neighbor/tests/test_changed.py"
  event="$(jq -nc --arg cwd "$linked" '{cwd:$cwd}')"
  while IFS= read -r hook; do
    run bash -c 'cd "$1" && exec /bin/bash "$2"' _ "$project" "$hook" <<<"$event"
    printf '%s\n' "$output" | jq -e '.decision == "block" and (.reason | contains("path ends in a newline"))' >/dev/null || { echo "$hook: $output"; return 1; }
    [ ! -s "$CALL_LOG" ] || { cat "$CALL_LOG"; return 1; }
  done < <(both_hooks)
}

@test "Stop reads a worktree path holding a byte the old inventory used as a separator" {
  local linked event hook
  linked="$project/wt/a"$'\001'"b"
  mkdir -p "$project/wt"
  printf '/wt/\n' >> "$project/.git/info/exclude"
  git -C "$project" worktree add -q --detach "$linked"
  printf '# primary edit\n' > "$project/tests/test_changed.py"
  rm -rf "$linked"
  event="$(jq -nc --arg cwd "$linked/tests" '{cwd:$cwd}')"
  inert ruff
  while IFS= read -r hook; do
    run bash -c 'cd "$1" && exec /bin/bash "$2"' _ "$project" "$hook" <<<"$event"
    printf '%s\n' "$output" | jq -e '.decision == "block" and (.reason | startswith("project directory:"))' >/dev/null || { echo "$hook: $output"; return 1; }
    [ ! -s "$CALL_LOG" ]
  done < <(both_hooks)
}

@test "Stop refuses a deleted cwd when Git cannot list the registered worktrees" {
  local linked="$BATS_TEST_TMPDIR/lane" real_git hook event
  git -C "$project" worktree add -q --detach "$linked"
  linked="$(cd "$linked" && pwd -P)"
  printf '# lane edit\n' > "$linked/tests/test_changed.py"
  real_git="$(command -v git)"
  printf '#!/bin/sh\ncase " $* " in *" worktree list "*) exit 128 ;; esac\nexec %s "$@"\n' "$real_git" > "$BATS_TEST_TMPDIR/bin/git"
  chmod +x "$BATS_TEST_TMPDIR/bin/git"
  event="$(jq -nc --arg cwd "$linked/tests/gone" '{cwd:$cwd}')"
  inert ruff
  while IFS= read -r hook; do
    run bash -c 'cd "$1" && exec /bin/bash "$2"' _ "$project" "$hook" <<<"$event"
    printf '%s\n' "$output" | jq -e '.decision == "block" and (.reason | startswith("project directory:"))' >/dev/null || { echo "$output"; return 1; }
    [ ! -s "$CALL_LOG" ]
  done < <(both_hooks)
}

@test "Stop uses the caller's detached linked checkout for an omitted or invalid event cwd" {
  local linked="$BATS_TEST_TMPDIR/lane" event hook
  git -C "$project" worktree add -q --detach "$linked"
  linked="$(cd "$linked" && pwd -P)"
  printf '# lane edit\n' > "$linked/tests/test_changed.py"
  for event in '{}' '{"cwd":""}' '{"cwd":"tests"}' '{"cwd":7}'; do
    while IFS= read -r hook; do
      : > "$CALL_LOG"
      invoke_stop "$hook" "$linked/tests" "$event"
      assert_calls "$(ruff_call "$linked" ./tests/test_changed.py)" || { echo "event $event via $hook"; return 1; }
    done < <(both_hooks)
  done
}

@test "a packaging-only pyproject is not a deferred pytest suite" {
  local plain="$BATS_TEST_TMPDIR/plain"
  mkdir "$plain"
  git -C "$plain" init -q
  printf '[project]\nname = "plain"\n' > "$plain/pyproject.toml"
  printf 'answer = 42\n' > "$plain/application.py"
  run env CLAUDE_PROJECT_DIR="$plain" CODEX_PROJECT_DIR="$plain" bash -c 'cd "$1" && exec /bin/bash "$2"' _ "$plain" "$CODEX_HOOKS_DIR/stop-verify.sh" <<<'{}'
  [ "$status" -eq 0 ]
  [[ "$output" != *'pytest'* ]] || false
  assert_no_tests
}

@test "Stop discards inherited Git pointers before inspecting its own worktree" {
  local other="$BATS_TEST_TMPDIR/other"
  mkdir "$other"
  git -C "$other" init -q
  printf '# lane edit\n' > "$project/tests/test_changed.py"
  export GIT_DIR="$other/.git" GIT_WORK_TREE="$other" GIT_CEILING_DIRECTORIES="$BATS_TEST_TMPDIR" GIT_CONFIG_COUNT=1 \
    GIT_CONFIG_KEY_0=core.worktree GIT_CONFIG_VALUE_0="$other"
  invoke_stop "$CODEX_HOOKS_DIR/stop-verify.sh" "$project" '{}'
  assert_calls "$(ruff_call "$project" ./tests/test_changed.py)"
}

@test "a malformed host fast command is reported and still nothing runs" {
  printf '# edit\n' > "$project/tests/test_changed.py"
  printf '{"projects":{"stop_checks":' > "$TRELLIS_HOME/config.json"
  chmod 600 "$TRELLIS_HOME/config.json"
  invoke_stop "$CODEX_HOOKS_DIR/stop-verify.sh" "$project" '{}'
  [[ "$output" == *'stop_checks.fast in TRELLIS_HOME config.json is unreadable or malformed'* ]] || { echo "$output"; false; }
  assert_tests_deferred pytest
}

@test "a workspace root defers package tests, TypeScript and lint whatever the script is called" {
  printf '{"name":"root","scripts":{"test":"vitest run"}}\n' > "$project/package.json"
  printf 'packages:\n  - packages/*\n' > "$project/pnpm-workspace.yaml"
  printf '{}\n' > "$project/tsconfig.json"
  printf 'export default [];\n' > "$project/eslint.config.js"
  mkdir -p "$project/node_modules/.bin"
  printf '/node_modules/\n' >> "$project/.git/info/exclude"
  printf 'export const x = 1;\n' > "$project/root.ts"
  inert tsc
  invoke_stop "$CODEX_HOOKS_DIR/stop-verify.sh" "$project" '{}'
  assert_deferred 'typecheck (tsc) deferred to the gate (no single package selected in the workspace)'
  assert_deferred 'lint (eslint) deferred to the gate (no single package selected in the workspace)'
  assert_tests_deferred 'package test script, pytest'
}

@test "a selected nested Cargo workspace runs no cargo command" {
  mkdir -p "$project/rust/member/src"
  printf '[workspace]\nmembers = ["member"]\n' > "$project/rust/Cargo.toml"
  printf 'fn main() {}\n' > "$project/rust/member/src/main.rs"
  printf '[package]\nname = "member"\nversion = "0.1.0"\n' > "$project/rust/member/Cargo.toml"
  git -C "$project" add rust
  git -C "$project" commit -qm rust
  printf '# changed\n' >> "$project/rust/Cargo.toml"
  invoke_stop "$CODEX_HOOKS_DIR/stop-verify.sh" "$project" '{}'
  assert_deferred 'checks that run project build code deferred to the push gate, not run at Stop: cargo check, cargo clippy.'
}

@test "a quoted pnpm packages key still marks the workspace root" {
  printf '{"name":"root"}\n' > "$project/package.json"
  printf '"packages":\n  - "packages/*"\n' > "$project/pnpm-workspace.yaml"
  printf '{}\n' > "$project/tsconfig.json"
  printf 'export default [];\n' > "$project/eslint.config.js"
  mkdir -p "$project/node_modules/.bin"
  printf '/node_modules/\n' >> "$project/.git/info/exclude"
  git -C "$project" add package.json pnpm-workspace.yaml tsconfig.json eslint.config.js
  git -C "$project" commit -qm workspace
  printf 'export const x = 1;\n' > "$project/root.ts"
  inert tsc eslint
  invoke_stop "$CODEX_HOOKS_DIR/stop-verify.sh" "$project" '{}'
  assert_deferred 'typecheck (tsc) deferred to the gate (no single package selected in the workspace)'
  assert_deferred 'lint (eslint) deferred to the gate (no single package selected in the workspace)'
}

@test "a member tsconfig that reaches a sibling package defers tsc" {
  local config
  mkdir -p "$project/web/node_modules/.bin" "$project/shared"
  printf '/web/node_modules/\n' >> "$project/.git/info/exclude"
  printf '{"name":"web"}\n' > "$project/web/package.json"
  printf 'export const s = 1;\n' > "$project/shared/s.ts"
  inert tsc
  cp "$BATS_TEST_TMPDIR/bin/tsc" "$project/web/node_modules/.bin/tsc"
  for config in '{"include":["src","../shared"]}' '{"extends":"../tsconfig.base.json"}' '{"references":[{"path":"x"}]}'; do
    printf '%s\n' "$config" > "$project/web/tsconfig.json"
    git -C "$project" add web/package.json web/tsconfig.json shared
    git -C "$project" commit -qm "member $config"
    printf 'export const x = %s;\n' "${#config}" > "$project/web/app.ts"
    invoke_stop "$CODEX_HOOKS_DIR/stop-verify.sh" "$project" '{}'
    assert_deferred 'typecheck (tsc) deferred to the gate (tsconfig.json reaches outside the selected package)' || { echo "$config"; return 1; }
  done
}

@test "effective TypeScript inputs must belong to the selected package" {
  local hook layout
  mkdir -p "$project/web/node_modules/.bin" "$project/shared" "$project/web/embedded"
  printf '/web/node_modules/\n' >> "$project/.git/info/exclude"
  printf '{"name":"web"}\n' > "$project/web/package.json"
  printf '{"name":"shared"}\n' > "$project/shared/package.json"
  printf '{"name":"embedded"}\n' > "$project/web/embedded/package.json"
  printf 'export const shared = 1;\n' > "$project/shared/shared.ts"
  printf 'export const embedded = 1;\n' > "$project/web/embedded/embedded.ts"
  printf 'export const app = 1;\n' > "$project/web/app.ts"
  ln -s ../shared/shared.ts "$project/web/linked.ts"
  git -C "$project" add web shared
  git -C "$project" commit -qm packages
  export TS_FIXTURE_LIST="$BATS_TEST_TMPDIR/ts-files"
  cat > "$project/web/node_modules/.bin/tsc" <<'EOF'
#!/bin/bash
case " $* " in *" --listFilesOnly "*) cat "$TS_FIXTURE_LIST"; exit ;; esac
printf '%s\n' "$*" >> "$CALL_LOG"
EOF
  chmod +x "$project/web/node_modules/.bin/tsc"
  for layout in inherited absolute imported linked embedded unknown bounded; do
    printf '{}\n' > "$project/web/tsconfig.json"
    printf 'export const app = 2;\n' > "$project/web/app.ts"
    while IFS= read -r hook; do
      : > "$CALL_LOG"
      printf '%s\n' "$project/web/app.ts" > "$TS_FIXTURE_LIST"
      case "$layout" in
        inherited)
          printf '{"extends":"./local.json"}\n' > "$project/web/tsconfig.json"
          printf '{"include":["../shared/shared.ts"]}\n' > "$project/web/local.json"
          printf '%s\n' "$project/shared/shared.ts" >> "$TS_FIXTURE_LIST" ;;
        absolute)
          jq -nc --arg path "$project/shared/shared.ts" '{include:[$path]}' > "$project/web/tsconfig.json"
          printf '%s\n' "$project/shared/shared.ts" >> "$TS_FIXTURE_LIST" ;;
        imported)
          printf '{}\n' > "$project/web/tsconfig.json"
          printf 'import {shared} from "../shared/shared";\n' > "$project/web/app.ts"
          printf '%s\n' "$project/shared/shared.ts" >> "$TS_FIXTURE_LIST" ;;
        linked) printf '%s\n' "$project/web/linked.ts" >> "$TS_FIXTURE_LIST" ;;
        embedded) printf '%s\n' "$project/web/embedded/embedded.ts" >> "$TS_FIXTURE_LIST" ;;
        unknown) printf 'compiler output without a file inventory\n' > "$TS_FIXTURE_LIST" ;;
      esac
      invoke_stop "$hook" "$project" '{}'
      if [ "$layout" = bounded ]; then
        [ "$(cat "$CALL_LOG")" = --noEmit ] || { echo "$hook: $output"; return 1; }
      else
        assert_deferred 'typecheck (tsc) deferred to the gate (the effective TypeScript project could not be bounded to one package)' \
          || { echo "$hook: $layout"; return 1; }
      fi
    done < <(both_hooks)
  done
}

@test "Stop does not use uv to provision mypy" {
  local hook
  printf '[mypy]\n' > "$project/mypy.ini"
  printf 'version = 1\n' > "$project/uv.lock"
  printf 'x = 1\n' > "$project/app.py"
  inert uv
  while IFS= read -r hook; do
    : > "$CALL_LOG"
    invoke_stop "$hook" "$project" '{}'
    [[ "$output" == *'typecheck (mypy) deferred to the gate (mypy is not installed; Stop does not synchronize the project environment)'* ]] \
      || { echo "$hook: $output"; return 1; }
    assert_calls "$(ruff_call "$project" ./app.py)"
    assert_tests_deferred pytest
  done < <(both_hooks)
}

@test "ruff that is installed only in the project's .venv is found and run" {
  local hook
  mkdir -p "$project/.venv/bin"
  printf '/.venv/\n' >> "$project/.git/info/exclude"
  mv "$BATS_TEST_TMPDIR/bin/ruff" "$project/.venv/bin/ruff"
  printf 'x = 1\n' > "$project/app.py"
  while IFS= read -r hook; do
    : > "$CALL_LOG"
    invoke_stop "$hook" "$project" '{}'
    [[ "$output" != *'ruff not found'* && "$output" != *'"decision":"block"'* ]] || { echo "$hook: $output"; return 1; }
    assert_calls "$(ruff_call "$project" ./app.py)"
  done < <(both_hooks)
  # Its findings still block, and with no ruff anywhere it is named as before.
  recorder "$project/.venv/bin/ruff" ruff 1
  while IFS= read -r hook; do
    printf 'x = "%s"\n' "$hook" > "$project/app.py"
    invoke_stop "$hook" "$project" '{}' >/dev/null || true # A block has its own exit status.
    [[ "$output" == *'"decision":"block"'*'lint (ruff)'* ]] || { echo "$hook: $output"; return 1; }
  done < <(both_hooks)
  rm "$project/.venv/bin/ruff"
  while IFS= read -r hook; do
    invoke_stop "$hook" "$project" '{}' >/dev/null || true
    [[ "$output" == *'ruff not found'* ]] || { echo "$hook: $output"; return 1; }
  done < <(both_hooks)
}

@test "a deleted nested manifest defers every check instead of selecting the root" {
  local hook
  mkdir -p "$project/web" "$project/node_modules/.bin"
  printf '/node_modules/\n' >> "$project/.git/info/exclude"
  printf '{"name":"root"}\n' > "$project/package.json"
  printf '{}\n' > "$project/tsconfig.json"
  printf '{"name":"web"}\n' > "$project/web/package.json"
  printf 'export const x = 1;\n' > "$project/web/app.ts"
  git -C "$project" add package.json tsconfig.json web
  git -C "$project" commit -qm packages
  inert tsc
  cp "$BATS_TEST_TMPDIR/bin/tsc" "$project/node_modules/.bin/tsc"
  rm "$project/web/package.json"
  printf 'export const x = 2;\n' > "$project/web/app.ts"
  unset PROCESS_GATE_NO_RECEIPTS
  export PROCESS_GATE_STRUCTURAL_RECEIPTS=1
  while IFS= read -r hook; do
    rm -rf "$project/.git/trellis-local"
    seed_last_verified "$project"
    run bash -c 'cd "$1" && exec /bin/bash "$2"' _ "$project" "$hook" <<<'{"last_assistant_message":"Done."}'
    [ "$status" -eq 0 ] || { echo "$hook: status=$status $output"; return 1; }
    [[ "$output" != *'"decision":"block"'* ]] || { echo "$hook: unexpected block: $output"; return 1; }
    [[ "$output" == *'checks deferred to the gate (a project manifest was deleted)'* ]] \
      || { echo "$hook: $output"; return 1; }
    jq -e '.checks_run == 0 and .unverified == "deferred to the push gate" and .deferred == ["checks"]' \
      "$project/.git/trellis-local/last-verified.json" >/dev/null || { echo "$hook: bad record"; return 1; }
    [ ! -s "$CALL_LOG" ] || { cat "$CALL_LOG"; return 1; }
    assert_no_tests
  done < <(both_hooks)
}

@test "a committed requirements/ file keeps its package in scope" {
  mkdir -p "$project/svc/requirements" "$project/web"
  printf '[pytest]\n' > "$project/svc/pytest.ini"
  printf 'requests\n' > "$project/svc/requirements/base.txt"
  printf '{"name":"web"}\n' > "$project/web/package.json"
  printf 'console.log(1)\n' > "$project/web/app.js"
  git -C "$project" add svc web
  git -C "$project" commit -qm packages
  printf 'httpx\n' >> "$project/svc/requirements/base.txt"
  printf 'console.log(2)\n' > "$project/web/app.js"
  invoke_stop "$CODEX_HOOKS_DIR/stop-verify.sh" "$project" '{}'
  assert_deferred 'changes span multiple project subtrees'
}

@test "a Go module manifest change defers go vet and golangci-lint across several packages" {
  mkdir -p "$project/pkg/one" "$project/pkg/two"
  printf 'module example.invalid/stop\n' > "$project/go.mod"
  printf 'package one\n' > "$project/pkg/one/one.go"
  printf 'package two\n' > "$project/pkg/two/two.go"
  git -C "$project" add go.mod pkg
  git -C "$project" commit -qm go
  printf 'module example.invalid/stop\n\ngo 1.22\n' > "$project/go.mod"
  inert go golangci-lint
  invoke_stop "$CODEX_HOOKS_DIR/stop-verify.sh" "$project" '{}'
  assert_deferred 'Go vet and golangci-lint deferred to the gate (the module manifest changed'
}

@test "Go vet and lint defer when changes span multiple packages in one module" {
  local hook
  mkdir -p "$project/pkg/one" "$project/pkg/two"
  printf 'module example.invalid/stop\n' > "$project/go.mod"
  printf 'package one\n' > "$project/pkg/one/one.go"
  printf 'package two\n' > "$project/pkg/two/two.go"
  git -C "$project" add go.mod pkg
  git -C "$project" commit -qm go
  printf '\nconst Edit = 1\n' >> "$project/pkg/one/one.go"
  printf '\nconst Edit = 2\n' >> "$project/pkg/two/two.go"
  inert go golangci-lint
  while IFS= read -r hook; do
    invoke_stop "$hook" "$project" '{}'
    assert_deferred 'Go vet and golangci-lint deferred to the gate (changed Go files span more than one package)' \
      || { echo "$hook"; return 1; }
  done < <(both_hooks)
}

@test "Go vet defers as typecheck (go vet) without golangci-lint on PATH when manifest or multiple packages change" {
  local hook
  ! command -v golangci-lint >/dev/null 2>&1 || { echo "golangci-lint leaked onto PATH"; return 1; }
  mkdir -p "$project/pkg/one" "$project/pkg/two"
  printf 'module example.invalid/stop\n' > "$project/go.mod"
  printf 'package one\n' > "$project/pkg/one/one.go"
  printf 'package two\n' > "$project/pkg/two/two.go"
  git -C "$project" add go.mod pkg
  git -C "$project" commit -qm go
  printf '\nconst Edit = 1\n' >> "$project/pkg/one/one.go"
  printf '\nconst Edit = 2\n' >> "$project/pkg/two/two.go"
  inert go
  while IFS= read -r hook; do
    invoke_stop "$hook" "$project" '{}'
    assert_deferred 'typecheck (go vet) deferred to the gate (changed Go files span more than one package)' \
      || { echo "$hook"; return 1; }
    [[ "$output" != *'Go vet and golangci-lint'* ]] || { echo "$hook: $output"; return 1; }
  done < <(both_hooks)
  git -C "$project" checkout -- pkg
  printf 'module example.invalid/stop\n\ngo 1.22\n' > "$project/go.mod"
  while IFS= read -r hook; do
    invoke_stop "$hook" "$project" '{}'
    assert_deferred 'typecheck (go vet) deferred to the gate (the module manifest changed' \
      || { echo "$hook"; return 1; }
    [[ "$output" != *'Go vet and golangci-lint'* ]] || { echo "$hook: $output"; return 1; }
  done < <(both_hooks)
}

@test "a requirements.txt change keeps its package in scope" {
  mkdir -p "$project/svc" "$project/web"
  printf '[pytest]\n' > "$project/svc/pytest.ini"
  printf '{"name":"web"}\n' > "$project/web/package.json"
  printf 'requests\n' > "$project/svc/requirements.txt"
  printf 'console.log(1)\n' > "$project/web/app.js"
  invoke_stop "$CODEX_HOOKS_DIR/stop-verify.sh" "$project" '{}'
  assert_deferred 'changes span multiple project subtrees'
}

@test "a confirmed non-Git directory defers checks instead of refusing when receipts are off" {
  local plain="$BATS_TEST_TMPDIR/not-git" hook
  mkdir "$plain"
  printf '[pytest]\n' > "$plain/pytest.ini"
  printf '# new\n' > "$plain/test_x.py"
  while IFS= read -r hook; do
    run env CLAUDE_PROJECT_DIR="$plain" CODEX_PROJECT_DIR="$plain" bash -c 'cd "$1" && exec /bin/bash "$2"' _ "$plain" "$hook" <<<'{}'
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    assert_deferred 'not a Git worktree'
  done < <(both_hooks)
}

@test "a checkout stays unverified when Git is missing from PATH" {
  local no_git="$BATS_TEST_TMPDIR/no-git" tool hook
  mkdir "$no_git"
  for tool in cat date dirname jq mkdir mktemp rm; do
    ln -s "$(command -v "$tool")" "$no_git/$tool"
  done
  printf '# changed\n' > "$project/tests/test_changed.py"
  while IFS= read -r hook; do
    run env PATH="$no_git" /bin/bash -c 'cd "$1" && exec /bin/bash "$2"' _ "$project" "$hook" <<<'{}'
    case "$hook" in
      "$CODEX_HOOKS_DIR"/*) [ "$status" -eq 0 ] || return 1 ;;
      *) [ "$status" -eq 2 ] || return 1 ;;
    esac
    printf '%s\n' "$output" | jq -e '.decision == "block" and (.reason | contains("Git is unavailable on PATH"))' \
      || { echo "$hook: $output"; return 1; }
    [ ! -s "$CALL_LOG" ] || return 1
    assert_no_tests || return 1
  done < <(both_hooks)
}

@test "Stop includes committed paths when scoping a dirty worktree" {
  local event='{"session_id":"s","last_assistant_message":"Done."}'
  mkdir -p "$project/.codex" "$project/pkg"
  printf '/.codex/\n' >> "$project/.git/info/exclude"
  printf '[pytest]\n' > "$project/pkg/pytest.ini"
  touch "$project/pkg/test_pkg.py"
  git -C "$project" add pkg
  git -C "$project" commit -qm package
  record_stop
  printf '# committed outside package\n' > "$project/tests/test_other.py"
  git -C "$project" add tests/test_other.py
  git -C "$project" commit -qm change
  printf '# dirty package\n' > "$project/pkg/test_pkg.py"
  invoke_stop "$CODEX_HOOKS_DIR/stop-verify.sh" "$project" "$event"
  assert_deferred 'changes span multiple project subtrees'
}

@test "Stop keeps a committed Unicode path in the committed range" {
  local event='{"session_id":"s","last_assistant_message":"Done."}'
  mkdir -p "$project/.codex"
  printf '/.codex/\n' >> "$project/.git/info/exclude"
  record_stop
  printf '# committed\n' > "$project/tests/test_ünï.py"
  git -C "$project" add .
  git -C "$project" commit -qm unicode
  printf '# dirty\n' > "$project/tests/test_changed.py"
  invoke_stop "$CODEX_HOOKS_DIR/stop-verify.sh" "$project" "$event"
  assert_calls "$(ruff_call "$project" ./tests/test_changed.py ./tests/test_ünï.py)"
}

@test "deferred tests pass with an unverified deferral receipt and write no structural pass" {
  local event='{"last_assistant_message":"Done."}' hook
  unset PROCESS_GATE_NO_RECEIPTS
  export PROCESS_GATE_STRUCTURAL_RECEIPTS=1
  printf '# lane edit\n' > "$project/tests/test_changed.py"
  while IFS= read -r hook; do
    : > "$CALL_LOG"
    rm -rf "$project/.git/trellis-local"
    seed_last_verified "$project"
    run bash -c 'cd "$1" && exec /bin/bash "$2"' _ "$project" "$hook" <<<"$event"
    [ "$status" -eq 0 ] || { echo "$hook: status=$status $output"; return 1; }
    [[ "$output" != *'"decision":"block"'* ]] || { echo "$hook: unexpected block: $output"; return 1; }
    [[ "$output" == *'tests deferred to the push gate, not run at Stop: pytest.'* ]] \
      || { echo "$hook: $output"; return 1; }
    jq -e '.checks_run == 0 and .unverified == "deferred to the push gate" and .deferred == ["pytest"]' \
      "$project/.git/trellis-local/last-verified.json" >/dev/null || { echo "$hook: bad record"; return 1; }
    assert_calls "$(ruff_call "$project" ./tests/test_changed.py)"
    assert_no_tests
  done < <(both_hooks)
}

@test "Stop runs Go vet only in the changed package when go.mod is unchanged, and never go test" {
  mkdir -p "$project/pkg/one" "$project/pkg/two"
  printf 'module example.invalid/stop\n' > "$project/go.mod"
  printf 'package one\n' > "$project/pkg/one/one.go"
  printf 'package two\n' > "$project/pkg/two/two.go"
  git -C "$project" add go.mod pkg
  git -C "$project" commit -qm go
  printf 'package one\n// changed\n' > "$project/pkg/one/one.go"
  invoke_stop "$CODEX_HOOKS_DIR/stop-verify.sh" "$project" '{}'
  assert_calls "$(jq -nc --arg cwd "$project" '[{tool:"go",cwd:$cwd,argv:["vet","./pkg/one"]}]')"
  assert_tests_deferred 'pytest, go test'
}

@test "a Go package that lost its last file is named as unchecked" {
  local hook
  mkdir -p "$project/pkg/one"
  printf 'module example.invalid/stop\n' > "$project/go.mod"
  printf 'package one\n' > "$project/pkg/one/one.go"
  git -C "$project" add go.mod pkg
  git -C "$project" commit -qm go
  rm "$project/pkg/one/one.go"
  inert go golangci-lint
  while IFS= read -r hook; do
    invoke_stop "$hook" "$project" '{}'
    assert_deferred 'Go vet and tests deferred to the gate (a changed Go package was removed' \
      || { echo "$hook"; return 1; }
  done < <(both_hooks)
}

@test "a symlinked Python file is named as unchecked while the other changed files run" {
  printf '# edit\n' > "$project/tests/test_changed.py"
  printf '# outside\n' > "$BATS_TEST_TMPDIR/test_target.py"
  ln -s "$BATS_TEST_TMPDIR/test_target.py" "$project/tests/test_linked.py"
  invoke_stop "$CODEX_HOOKS_DIR/stop-verify.sh" "$project" '{}'
  assert_calls "$(ruff_call "$project" ./tests/test_changed.py)"
  [[ "$output" == *'lint (ruff) deferred to the gate (a changed Python file cannot be passed to ruff)'* ]] || { echo "$output"; false; }
  assert_no_tests
}
