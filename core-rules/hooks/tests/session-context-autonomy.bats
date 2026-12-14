#!/usr/bin/env bats
# Tests for the autonomy shim + session-context decisions injection.
#
# The L1-L5 slider is retired in 1.7.0: session-context no longer resolves or
# prints a level and injects the last 10 decisions-log entries always.
# lib/autonomy.sh remains only as a deprecated shim for 1.6.x CLIs (see the
# file header); these tests pin that contract. The reread warn budget and
# the native/Pi resolvers are separate units (T17/T18) with their own suites.

load helpers
bats_require_minimum_version 1.5.0

HOOK="$HOOKS_DIR/session-context.sh"
CODEX_HOOK="$CODEX_HOOKS_DIR/session-context.sh"
AUTONOMY_HELPER="$HOOKS_DIR/lib/autonomy.sh"
CODEX_AUTONOMY_HELPER="$(dirname "$HOOKS_DIR")/codex/hooks/lib/autonomy.sh"

setup() {
  # Never read the operator's ~/.trellis.
  export TRELLIS_HOME="$BATS_TEST_TMPDIR/trellis-home"
  setup_project_dir
  TRELLIS_FIXTURE="$(mktemp -d "$BATS_TEST_TMPDIR/trellis.XXXXXX")"
  mkdir -p "$TRELLIS_FIXTURE/core-rules/presets"
  export TRELLIS_ROOT="$TRELLIS_FIXTURE"
  unset CODEX_PROJECT_DIR
}

teardown() {
  teardown_project_dir
  rm -rf "$TRELLIS_FIXTURE"
  unset CODEX_PROJECT_DIR TRELLIS_ROOT
}

additional_context() {
  printf '%s' "$output" | jq -r '.hookSpecificOutput.additionalContext'
}

shim_globals() {
  local helper="$1"
  bash -c '
    source "$1"
    _se_resolve_autonomy "$2"
    printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\n" \
      "$AUTONOMY_LEVEL" "$AUTONOMY_NAME" "$AUTONOMY_REQUESTED_LEVEL" \
      "$AUTONOMY_CEILING" "$AUTONOMY_CLAMPED" "$AUTONOMY_LIMITING_PRESET" \
      "${AUTONOMY_ERROR:-}"
  ' bash "$helper" "$PROJECT_DIR"
}

@test "shim: Claude and Codex mirrors are byte identical and define the three probed functions" {
  run cmp -s "$AUTONOMY_HELPER" "$CODEX_AUTONOMY_HELPER"
  [ "$status" -eq 0 ]
  for helper in "$AUTONOMY_HELPER" "$CODEX_AUTONOMY_HELPER"; do
    run bash -c '
      source "$1"
      type _se_resolve_autonomy >/dev/null && \
      type _se_autonomy_frontmatter_value >/dev/null && \
      type _se_valid_autonomy_level >/dev/null
    ' _ "$helper"
    [ "$status" -eq 0 ]
  done
}

@test "shim: resolver reports the fixed level regardless of config, presets, and session file" {
  jq -n '{autonomy_default: 5}' > "$TRELLIS_FIXTURE/trellis.config.json"
  printf '%s\n' '---' 'autonomy_ceiling: 2' '---' > "$TRELLIS_FIXTURE/core-rules/presets/strict.md"
  jq -n '{schema_version: 1, project_id: "fixture-project", autonomy: 5, presets: ["strict"]}' \
    > "$PROJECT_DIR/.trellis.json"
  mkdir -p "$PROJECT_DIR/.claude"
  printf '5\n' > "$PROJECT_DIR/.claude/session-autonomy"
  chmod 000 "$PROJECT_DIR/.trellis.json"
  for helper in "$AUTONOMY_HELPER" "$CODEX_AUTONOMY_HELPER"; do
    run shim_globals "$helper"
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf '3\tStandard\t3\t5\t0\t\t')" ]
  done
  chmod 600 "$PROJECT_DIR/.trellis.json"
}

@test "shim: frontmatter and level helpers keep the 1.6.x show-config contract" {
  local preset="$TRELLIS_FIXTURE/core-rules/presets/legacy.md"
  printf '%s\n' '---' 'autonomy_ceiling: 2' 'autonomy_default: 4' '---' > "$preset"
  run bash -c '
    source "$1"
    _se_valid_autonomy_level 1 && _se_valid_autonomy_level 5 &&
    ! _se_valid_autonomy_level 0 && ! _se_valid_autonomy_level 6 &&
    ! _se_valid_autonomy_level x && ! _se_valid_autonomy_level "" &&
    [ "$(_se_autonomy_frontmatter_value "$2" autonomy_ceiling)" = 2 ] &&
    [ "$(_se_autonomy_frontmatter_value "$2" autonomy_default)" = 4 ] &&
    [ -z "$(_se_autonomy_frontmatter_value "$2" always_ask_add)" ] &&
    [ -z "$(_se_autonomy_frontmatter_value "$2/missing.md" autonomy_ceiling)" ]
  ' _ "$AUTONOMY_HELPER" "$preset"
  [ "$status" -eq 0 ]
}

@test "session-context: no autonomy section or level line on Claude or Codex" {
  jq -n '{autonomy_default: 5}' > "$TRELLIS_FIXTURE/trellis.config.json"
  jq -n '{schema_version: 1, project_id: "fixture-project", autonomy: 5}' \
    > "$PROJECT_DIR/.trellis.json"
  mkdir -p "$PROJECT_DIR/.claude"
  printf '5\n' > "$PROJECT_DIR/.claude/session-autonomy"
  export CODEX_PROJECT_DIR="$PROJECT_DIR"
  # The Codex twin's core lib is a mapped copy; at the declared runtime it
  # falls back to the Claude tree sibling.
  export TRELLIS_ROOT="$(cd "$HOOKS_DIR/../.." && pwd -P)"
  local hook
  for hook in "$HOOK" "$CODEX_HOOK"; do
    run bash "$hook" <<<'{"source":"startup"}'
    [ "$status" -eq 0 ]
    [ "$(additional_context | grep -c -- '--- Autonomy ---')" -eq 0 ] || { additional_context; false; }
    [ "$(additional_context | grep -c 'Level: L')" -eq 0 ] || { additional_context; false; }
  done
}

@test "session-context: runs without autonomy.sh in the lib dir (nothing sources the shim)" {
  local deploy="$BATS_TEST_TMPDIR/.codex/hooks"
  mkdir -p "$deploy/lib"
  cp "$CODEX_HOOKS_DIR/session-context.sh" "$deploy/"
  cp "$CODEX_HOOKS_DIR/lib/deps.sh" "$HOOKS_DIR/lib/session-context-core.sh" "$deploy/lib/"
  [ ! -e "$deploy/lib/autonomy.sh" ]
  export CODEX_PROJECT_DIR="$PROJECT_DIR"
  run bash "$deploy/session-context.sh" <<<'{"source":"startup"}'
  [ "$status" -eq 0 ]
  [[ "$output" == *'--- Task context'* ]] || { echo "$output"; false; }
}

@test "session-context: an unreadable project policy no longer blocks or warns" {
  jq -n '{schema_version: 1, project_id: "fixture-project", autonomy: 4}' \
    > "$PROJECT_DIR/.trellis.json"
  chmod 000 "$PROJECT_DIR/.trellis.json"
  run bash "$HOOK" <<<'{"source":"startup"}'
  [ "$status" -eq 0 ]
  [[ "$output" != *'Policy unavailable'* ]] || { echo "$output"; false; }
  chmod 600 "$PROJECT_DIR/.trellis.json"
}

@test "decisions: last ten entries are injected always, without any session file" {
  local i
  for i in $(seq 1 12); do
    printf -- '- 2026-05-20T12:00:%02dZ [scope] decision-%02d. Reasoning: r. Alternatives considered: a.\n' "$i" "$i"
  done > "$PROJECT_DIR/decisions-log.md"
  run bash "$HOOK" <<<'{"source":"startup"}'
  [ "$status" -eq 0 ]
  additional_context | grep -q 'Recent decisions'
  additional_context | grep -q 'decision-03'
  additional_context | grep -q 'decision-12'
  [ "$(additional_context | grep -c 'decision-')" -eq 10 ]
  [ "$(additional_context | grep -c 'Recent decisions (L4/L5)')" -eq 0 ]
}

@test "decisions: no recent-decisions block without a log" {
  run bash "$HOOK" <<<'{"source":"startup"}'
  [ "$status" -eq 0 ]
  [ "$(additional_context | grep -c 'Recent decisions')" -eq 0 ] || { additional_context; false; }
}
