#!/usr/bin/env bats
# Spec 087 W9/T39 (SC-10): doctor warns above 40 loaded definitions.

bats_require_minimum_version 1.5.0

REPO_ROOT="$(git -C "$BATS_TEST_DIRNAME/../.." rev-parse --show-toplevel)"

setup() {
  PROJ="$BATS_TEST_TMPDIR/project"
  mkdir -p "$PROJ/.claude/skills" "$PROJ/.claude/commands"
  export TRELLIS_HOME="$BATS_TEST_TMPDIR/trellis-home"
  mkdir -p "$TRELLIS_HOME"
}

hc_loaded() {
  run bash -c '. "$1"; hc_loaded_definitions "$2" ""' _ \
    "$REPO_ROOT/scripts/lib/health-checks.sh" "$PROJ"
}

@test "40 loaded definitions pass and 41 warn" {
  local i
  for i in $(seq 1 40); do mkdir -p "$PROJ/.claude/skills/skill-$i"; done
  hc_loaded
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"loaded definitions: 40"* ]] || { echo "$output"; false; }
  mkdir -p "$PROJ/.claude/skills/skill-41"
  hc_loaded
  [ "$status" -eq 2 ] || { echo "status=$status $output"; false; }
  [[ "$output" == *"loaded definitions: 41"* ]] || { echo "$output"; false; }
  [[ "$output" == *"over the 40 ceiling"* ]] || { echo "$output"; false; }
}

@test "dispatcher hooks in settings.local.json expand to member-table members" {
  local i
  for i in $(seq 1 20); do mkdir -p "$PROJ/.claude/skills/s$i"; done
  for i in $(seq 1 15); do : > "$PROJ/.claude/commands/c$i.md"; done
  # Attached-project shape: launcher dispatcher entries carry args
  # [hook, event, claude, <event>]; the member table expands PreToolUse
  # (matcher Bash|Skill|Edit) to 4 members and Stop to 5, SessionStart's
  # embedded `hook session-start` command to 1: 10 hook members total.
  # Counting only settings.json basenames would report 0 here and pass.
  cat > "$PROJ/.claude/settings.local.json" <<'JSON'
{"hooks":{
  "PreToolUse":[{"matcher":"Bash|Skill|Edit","hooks":[{"type":"command","command":"/opt/fakehome/.local/bin/trellis","args":["hook","event","claude","PreToolUse"]}]}],
  "Stop":[{"hooks":[{"type":"command","command":"/opt/fakehome/.local/bin/trellis","args":["hook","event","claude","Stop"]}]}],
  "SessionStart":[{"hooks":[{"type":"command","command":"/usr/bin/env -i HOME=/opt/fakehome PATH=/usr/bin:/bin /bin/bash /opt/fakehome/.local/bin/trellis hook session-start claude \"$CLAUDE_PROJECT_DIR\""}]}]
}}
JSON
  hc_loaded
  [ "$status" -eq 2 ] || { echo "status=$status $output"; false; }
  [[ "$output" == *"loaded definitions: 45 (skills 20 + commands 15 + hook members 10"* ]] || { echo "$output"; false; }
}

@test "skills, commands and hook members each count once by name" {
  local i
  for i in $(seq 1 20); do mkdir -p "$PROJ/.claude/skills/s$i" "$PROJ/.agents/skills/s$i"; done
  for i in $(seq 1 15); do : > "$PROJ/.claude/commands/c$i.md"; done
  cat > "$PROJ/.claude/settings.json" <<'JSON'
{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"/x/hook-a.sh"},{"type":"command","command":"/x/hook-a.sh"}]}]}}
JSON
  hc_loaded
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"loaded definitions: 36 (skills 20 + commands 15 + hook members 1"* ]] || { echo "$output"; false; }
}
