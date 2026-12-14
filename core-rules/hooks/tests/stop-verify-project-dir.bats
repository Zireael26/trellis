#!/usr/bin/env bats
# Codex must not silently verify an inherited Claude checkout instead of the
# checkout named by its event. Real hooks, no live project state.
load helpers
bats_require_minimum_version 1.5.0

setup() {
  export HOME="$BATS_TEST_TMPDIR/home" TRELLIS_HOME="$BATS_TEST_TMPDIR/trellis"
  mkdir -p "$HOME" "$TRELLIS_HOME" "$BATS_TEST_TMPDIR/a" "$BATS_TEST_TMPDIR/b"
  A="$BATS_TEST_TMPDIR/a" B="$BATS_TEST_TMPDIR/b"
  local p
  for p in "$A" "$B"; do
    git -C "$p" init -q
    git -C "$p" -c user.name=test -c user.email=test@example.invalid commit --allow-empty -qm init
  done
  mkdir -p "$A/.codex" "$A/pkg"
  printf '/.codex/\n' >> "$A/.git/info/exclude"
  export CLAUDE_PROJECT_DIR="$A"
  export TRELLIS_ROOT="$(cd "$HOOKS_DIR/../.." && pwd -P)"
  unset CODEX_PROJECT_DIR
  export TRELLIS_ROOT="$HOOKS_DIR/../.."
  STOP="$CODEX_HOOKS_DIR/stop-verify.sh"
}

invoke_from() {
  local cwd="$1" hook="$2" input="$3"
  run bash -c 'cd "$1" && exec /bin/bash "$2"' _ "$cwd" "$hook" <<<"$input"
}

@test "both Stop adapters block an unavailable project directory" {
  export CODEX_PROJECT_DIR="$BATS_TEST_TMPDIR/missing-project"
  export CLAUDE_PROJECT_DIR="$CODEX_PROJECT_DIR"
  local leaf expected
  for leaf in "$HOOKS_DIR/stop-verify.sh" "$STOP"; do
    expected=0; [ "$leaf" != "$HOOKS_DIR/stop-verify.sh" ] || expected=2
    invoke_from "$A" "$leaf" '{}'
    [ "$status" -eq "$expected" ] || false
    printf '%s' "$output" | jq -e '.decision == "block" and (.reason | startswith("project directory:"))' >/dev/null
  done
}

@test "143-stop inherited Claude checkout cannot silently mask another Codex worktree" {
  local event
  event="$(jq -nc --arg cwd "$B" '{session_id:"mismatch",cwd:$cwd,last_assistant_message:"Done."}')"
  printf 'changed\n' > "$B/app.js"
  invoke_from "$B" "$STOP" "$event"
  [ "$status" -eq 0 ]
  printf '%s' "$output" | jq -e '.decision == "block" and (.reason | contains("project directory"))' >/dev/null
  # A Stop from the intended checkout is not held by the earlier mismatch. A
  # has no checks, so it may owe a receipt, never the mismatch block.
  event="$(jq -nc --arg cwd "$A/pkg" '{session_id:"mismatch",cwd:$cwd,last_assistant_message:"Done."}')"
  invoke_from "$A/pkg" "$STOP" "$event"
  [ "$status" -eq 0 ]
  [[ "$output" != *'project directory'* ]] || { echo "$output"; false; }
  [[ "$output" != *'"decision":"block"'* ]] || printf '%s' "$output" | jq -e '.reason | startswith("receipts:")' >/dev/null
}

@test "143-stop resolves a linked worktree without consuming the inherited checkout state" {
  local other="$BATS_TEST_TMPDIR/linked" event
  # Separate flags: the suite's Git fence parses worktree options one by one.
  git -C "$A" worktree add -q -b linked "$other"
  event="$(jq -nc --arg cwd "$other" '{session_id:"linked",cwd:$cwd,last_assistant_message:"Done."}')"
  printf 'linked change\n' > "$other/app.js"
  # A configured check that cannot run (an ESLint config, no node_modules)
  # keeps the receipts block this case observes; a repo with no checks passes
  # as unverified. Both files are excluded (info/exclude is shared).
  printf '{"name":"linked-fx","devDependencies":{"left-pad":"1.3.0"}}\n' > "$other/package.json"
  printf '{}\n' > "$other/.eslintrc.json"
  printf '/package.json\n/.eslintrc.json\n' >> "$A/.git/info/exclude"
  invoke_from "$other" "$STOP" "$event"
  [ "$status" -eq 0 ]
  printf '%s' "$output" | jq -e '.decision == "block" and (.reason | contains("receipts"))' >/dev/null
  [ -f "$other/.codex/.fail-counter" ]
  [ ! -f "$A/.codex/.fail-counter" ]
}

@test "143-stop explicit Codex project and a same-worktree subdirectory remain authoritative" {
  local event
  event="$(jq -nc --arg cwd "$A/pkg" '{session_id:"same",cwd:$cwd,last_assistant_message:"Done."}')"
  invoke_from "$A/pkg" "$STOP" "$event"
  [ "$status" -eq 0 ]; [[ "$output" != *'"decision":"block"'* ]] || false
  # Process cwd alone is not the event cwd and must not contradict the env.
  event='{"session_id":"no-event-cwd","last_assistant_message":"Done."}'
  invoke_from "$B" "$STOP" "$event"
  [ "$status" -eq 0 ]; [[ "$output" != *'"decision":"block"'* ]] || false
  export CODEX_PROJECT_DIR="$A"
  event="$(jq -nc --arg cwd "$B" '{session_id:"explicit",cwd:$cwd,last_assistant_message:"Done."}')"
  invoke_from "$B" "$STOP" "$event"
  [ "$status" -eq 0 ]; [[ "$output" != *'"decision":"block"'* ]] || false
}
