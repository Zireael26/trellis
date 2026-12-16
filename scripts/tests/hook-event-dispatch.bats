#!/usr/bin/env bats
# Shared event-dispatch tests. Each lane edits only its BEGIN/END section.
load helpers/native-cargo

# BEGIN LANE A0 — T70 scaffold
@test "T70: shared test anchors and open-task receipt headings are complete" {
  run python3 -I - "$BATS_TEST_DIRNAME/../.." <<'PY'
from pathlib import Path
import re
import sys

root = Path(sys.argv[1]).resolve()
lanes = [*(f"A{i}" for i in range(5)), *(f"B{i}" for i in range(1, 12)),
         *(f"C{i}" for i in range(5)), "serial-tail"]
files = [root / "native/trellis-hooks/tests/events.rs",
         root / "scripts/tests/hook-event-dispatch.bats",
         *(root / f"scripts/tests/release-store-part{i}.bats" for i in range(1, 6))]
for path in files:
    text = path.read_text()
    for lane in lanes:
        positions = []
        for boundary in ("BEGIN", "END"):
            marker = rf"^(?://|#) {boundary} LANE {lane}(?: — [^\n]+)?$"
            matches = list(re.finditer(marker, text, re.M))
            assert len(matches) == 1, (path, lane, boundary)
            positions.append(matches[0].start())
        assert positions[0] < positions[1], (path, lane)
tasks = (root / "specs/074-fast-hooks/tasks.md").read_text()
receipts = (root / "specs/074-fast-hooks/evidence/mutation-receipts.md").read_text()
for task in re.findall(r"^- \[ \] \*\*(T\d+[ab]?) —", tasks, re.M):
    assert len(re.findall(rf"^## {task} —", receipts, re.M)) == 1, task
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}
# END LANE A0 — T70 scaffold

# BEGIN LANE A1
# The candidate binary, built from this checkout unless TRELLIS_A1_TEST_BIN
# names one. Every test that runs it builds first (incremental), so no test
# depends on another having run: a fresh recorded clone starts with no target.
a1_binary() {
  A1_BIN="${TRELLIS_A1_TEST_BIN:-${CARGO_TARGET_DIR:-$BATS_TEST_DIRNAME/../../native/trellis-hooks/target}/debug/trellis-hooks}"
  if [ -z "${TRELLIS_A1_TEST_BIN:-}" ]; then
    native_cargo_require
    run cargo +1.97.1 build --locked --offline --manifest-path "$BATS_TEST_DIRNAME/../../native/trellis-hooks/Cargo.toml"
    [ "$status" -eq 0 ] || { echo "candidate build failed: $output"; return 1; }
  fi
  [ -x "$A1_BIN" ] || { echo "missing $A1_BIN"; return 1; }
}

@test "A1: candidate event member plan is ordered and explicitly legacy-backed" {
  a1_binary || return 1
  local binary="$A1_BIN"
  run "$binary" event-members pi post_action edit
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  printf '%s' "$output" | python3 -I -c '
import json,sys
p=json.load(sys.stdin)
assert p["candidate_only"] is True
assert [m["name"] for m in p["members"]] == ["post-edit-verify", "slop-tripwire", "track-read"]
assert all(m["backend"] == "legacy" for m in p["members"])
assert p["members"][2]["condition"] == "unless_in_process_read_tracking"
'
}

@test "A1: unknown member plans and unported event routes never allow" {
  a1_binary || return 1
  local binary="$A1_BIN"
  run "$binary" event-members codex PreToolUse Skill
  [ "$status" -ne 0 ]
  run "$binary" event-members pi agent_before_settle
  [ "$status" -eq 0 ]
  printf '%s' "$output" | python3 -I -c '
import json,sys
p=json.load(sys.stdin)
assert [m["name"] for m in p["members"]] == ["stop-verify", "ui-verify", "stamp-turn"]
assert p["members"][-1]["condition"] == "after_acceptance"
'
  # T20b/T34: pi reaches native through the post_action and
  # agent_before_settle envelopes and the T34 lifecycle phases; a malformed
  # envelope refuses, and every other pi event (pre_action stays in the TS
  # extension) is refused outright.
  run bash -c 'printf "{}" | "$1" event pi post_action /nonexistent' bash "$binary"
  [ "$status" -eq 2 ]
  [[ "$output" == *"post_action batch is not exactly one closed response; refusing"* ]] || false
  run bash -c 'printf "{}" | "$1" event pi agent_before_settle /nonexistent' bash "$binary"
  [ "$status" -eq 2 ]
  [[ "$output" == *"agent_before_settle batch is not exactly one closed response; refusing"* ]] || false
  run bash -c 'printf "{}" | "$1" event pi pre_action /nonexistent' bash "$binary"
  [ "$status" -eq 12 ]
  [[ "$output" == *"unknown harness"* ]] || false
}
# END LANE A1

# BEGIN LANE A2
# END LANE A2

# BEGIN LANE A3
# END LANE A3

# BEGIN LANE A4
# END LANE A4

# BEGIN LANE B1
# END LANE B1

# BEGIN LANE B2
# END LANE B2

# BEGIN LANE B3
# END LANE B3

# BEGIN LANE B4
# END LANE B4

# BEGIN LANE B5
@test "B5 T51/T20b: native PR filtering, proven recorder exec and advisory" {
  native_cargo_require
  run cargo test --locked --offline \
    --manifest-path "$BATS_TEST_DIRNAME/../../native/trellis-hooks/Cargo.toml" \
    --test events b5::
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"14 passed; 0 failed; 0 ignored"* ]] || false
}
# END LANE B5

# BEGIN LANE B6
@test "B6 T50: parsed native post results preserve read credit and state identity" {
  native_cargo_require
  run cargo test --locked --offline \
    --manifest-path "$BATS_TEST_DIRNAME/../../native/trellis-hooks/Cargo.toml" \
    --test events b6::tracker
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"4 passed; 0 failed"* ]] || false
}

@test "B6 round 2: proof-bound linked-worktree and tracker identity regressions" {
  native_cargo_require
  run cargo test --locked --offline \
    --manifest-path "$BATS_TEST_DIRNAME/../../native/trellis-hooks/Cargo.toml" \
    --test events b6::review_
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"7 passed; 0 failed"* ]] || false
}
# END LANE B6

# BEGIN LANE B7
# END LANE B7

# BEGIN LANE B8
# END LANE B8

# BEGIN LANE B9
@test "T30: candidate Stop member plans preserve Codex context membership and order" {
  local binary harness
  a1_binary || return 1
  binary="$A1_BIN"
  for harness in claude codex; do
    run "$binary" event-members "$harness" Stop
    [ "$status" -eq 0 ] || { echo "$harness: $output"; return 1; }
    printf '%s' "$output" | python3 -I -c '
import json,sys
h=sys.argv[1]
p=json.load(sys.stdin)
# T14 amended (owner 2026-11-10): the attachment checks verdict gates Stop first.
expected=["attach-verdict"] + (["save-context-log"] if h == "codex" else []) + ["stop-verify","ui-verify","stamp-turn"]
assert p["candidate_only"] is True
assert [m["name"] for m in p["members"]] == expected
assert p["members"][-1]["condition"] == "always"
' "$harness" || { echo "$harness: incorrect Stop plan: $output"; return 1; }
  done
}

@test "T30: non-routed Stop coordinator preserves verdicts and finalization" {
  native_cargo_require
  run cargo +1.97.1 test --locked --offline \
    --manifest-path "$BATS_TEST_DIRNAME/../../native/trellis-hooks/Cargo.toml" \
    --test events b9_baseline::t30:: -- --test-threads=1
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *'test result: ok.'* && "$output" == *'0 failed'* ]] || false
}
# END LANE B9

# BEGIN LANE C1 T40
# T40: complete event membership, native payload coverage and unknown-coverage
# refusal, matched to the T34/T34b inventory (reports/150/lean-core.md).
t40_binary() {
  a1_binary || return 1
  T40_BIN="$A1_BIN"
}

@test "T40: every native registration in the production templates resolves to its inventory members" {
  t40_binary
  run python3 -I - "$T40_BIN" "$BATS_TEST_DIRNAME/../../core-rules/templates" <<'PY'
import json, subprocess, sys
binary, templates = sys.argv[1:]
CLAUDE_WRITE = ["post-edit-verify", "slop-tripwire"]
WRITE = ["post-edit-verify", "slop-tripwire", "track-read"]
# T14 amended (owner 2026-11-10): attach-verdict gates Stop first.
STOP = ["attach-verdict", "stop-verify", "ui-verify", "stamp-turn"]
expected = {
  ("claude", "PreToolUse", "Bash"): ["block-destructive", "pr-gate-shiftleft"],
  ("claude", "PreToolUse", "Skill"): ["skill-preload-guard"],
  ("claude", "PreToolUse", "Edit"): ["state-guard"], ("claude", "PreToolUse", "MultiEdit"): ["state-guard"],
  ("claude", "PreToolUse", "Write"): ["state-guard"],
  ("claude", "UserPromptExpansion", None): ["skill-slash-guard"],
  ("claude", "PostToolUse", "Bash"): ["hookspath-guard"],
  ("claude", "PostToolUse", "Write"): CLAUDE_WRITE, ("claude", "PostToolUse", "Edit"): CLAUDE_WRITE, ("claude", "PostToolUse", "MultiEdit"): CLAUDE_WRITE,
  ("claude", "PreCompact", None): ["save-context-log"],
  ("claude", "Stop", None): STOP,
  ("claude", "WorktreeCreate", None): ["trellis-worktree-create"], ("claude", "WorktreeRemove", None): ["trellis-worktree-remove"],
  ("codex", "PreToolUse", "Bash"): ["block-destructive", "pr-gate-shiftleft"],
  ("codex", "PreToolUse", "Edit"): ["reread-guard"], ("codex", "PreToolUse", "MultiEdit"): ["reread-guard"],
  ("codex", "PreToolUse", "Write"): ["reread-guard"], ("codex", "PreToolUse", "apply_patch"): ["reread-guard"],
  ("codex", "PreToolUse", "edit_file"): ["reread-guard"], ("codex", "PreToolUse", "write_file"): ["reread-guard"],
  ("codex", "PreToolUse", "multi_edit"): ["reread-guard"],
  ("codex", "PostToolUse", "Read"): ["track-read"], ("codex", "PostToolUse", "read_file"): ["track-read"],
  ("codex", "PostToolUse", "view_file"): ["track-read"], ("codex", "PostToolUse", "Bash"): ["hookspath-guard"],
  ("codex", "PostToolUse", "Write"): WRITE, ("codex", "PostToolUse", "Edit"): WRITE, ("codex", "PostToolUse", "MultiEdit"): WRITE,
  ("codex", "PostToolUse", "apply_patch"): WRITE, ("codex", "PostToolUse", "edit_file"): WRITE,
  ("codex", "PostToolUse", "write_file"): WRITE, ("codex", "PostToolUse", "multi_edit"): WRITE,
  ("codex", "Stop", None): ["attach-verdict", "save-context-log"] + STOP[1:],
}
seen = set()
for name in ("claude-settings.local.json", "codex-hooks.local.json", "claude-user-settings.json"):
    doc = json.load(open(f"{templates}/{name}"))
    for event, groups in doc["hooks"].items():
        for group in groups:
            for hook in group["hooks"]:
                if hook.get("command") != "__TRELLIS_LAUNCHER__":
                    continue
                harness = hook["args"][2]
                assert hook["args"] == ["hook", "event", harness, event], hook
                matcher = group.get("matcher")
                tools = [None] if matcher in (None, ".*") else matcher.split("|")
                for tool in tools:
                    key = (harness, event, tool)
                    assert key in expected, f"registered but not in the inventory: {key}"
                    out = subprocess.run([binary, "event-members", harness, event] + ([tool] if tool else []), capture_output=True, text=True)
                    assert out.returncode == 0, (key, out.stderr)
                    got = [m["name"] for m in json.loads(out.stdout)["members"]]
                    assert got == expected[key], (key, got)
                    seen.add(key)
missing = sorted(set(expected) - seen, key=str)
assert not missing, f"inventory rows with no registration: {missing}"
print(f"{len(seen)} registered (harness, event, tool) rows match the inventory")
PY
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "T40: native-only aliases and Pi routes have their inventory members" {
  t40_binary
  local row expected got
  while IFS='|' read -r row expected; do
    run bash -c '"$1" event-members $2' _ "$T40_BIN" "$row"
    [ "$status" -eq 0 ] || { echo "$row: $output"; return 1; }
    got="$(printf '%s' "$output" | jq -c '[.members[].name]')"
    [ "$got" = "$expected" ] || { echo "$row: $got, want $expected"; return 1; }
  done <<'ROWS'
codex PreToolUse apply_patch|["reread-guard"]
codex PostToolUse apply_patch|["post-edit-verify","slop-tripwire","track-read"]
pi post_action file_mutation|["post-edit-verify","slop-tripwire","track-read"]
pi post_action file_read|["track-read"]
pi post_action shell|["hookspath-guard"]
pi agent_before_settle|["stop-verify","ui-verify","stamp-turn"]
pi session_start|["session-context"]
pi session_compact|["task-context"]
pi agent_settled|["ui-verify"]
pi session_shutdown|[]
ROWS
}

@test "T40: a Codex-native apply_patch payload is covered, while unknown tools and unregistered events refuse" {
  t40_binary
  local home
  home="$(mktemp -d "$BATS_TEST_TMPDIR/home.XXXXXX")" && chmod 700 "$home" && home="$(cd "$home" && pwd -P)"
  t40_event() { printf '%s' "$3" | env -i HOME="$home" TRELLIS_HOME="$home" PATH=/usr/bin:/bin "$T40_BIN" event "$1" "$2" "$BATS_TEST_TMPDIR" 2>/dev/null; }
  # Covered: the refusal is the unproven call, never a coverage gap.
  run t40_event codex PreToolUse '{"tool_name":"apply_patch","tool_input":{"input":"*** Begin Patch\n*** Add File: a.ts\n+x\n*** End Patch\n"}}'
  [[ "$output" != *"no native coverage"* && "$output" == *refusing* ]] || { echo "$output"; return 1; }
  # Unknown tools and unregistered events refuse; nothing is ever allowed.
  run t40_event claude PreToolUse '{"tool_name":"NotebookEdit","tool_input":{}}'
  [ "$status" -eq 11 ] && [[ "$output" == *'"permissionDecision":"deny"'* && "$output" == *"no native coverage for tool NotebookEdit"* ]] || { echo "$status $output"; return 1; }
  for row in 'claude SubagentStop' 'claude SessionEnd' 'claude Notification' 'codex PreCompact' 'codex UserPromptExpansion'; do
    run t40_event ${row} '{}'
    [[ "$output" == *"no native coverage for event"* && "$output" == *'"decision":"block"'* ]] || { echo "$row: $status $output"; return 1; }
  done
  run t40_event pi pre_action '{}'
  [ "$status" -eq 12 ] && [[ "$output" == *"unknown harness"* ]]
}
# END LANE C1 T40

# BEGIN LANE B10
bats_require_minimum_version 1.5.0

b10_ui_fixture() {
  B10_ROOT="$BATS_TEST_DIRNAME/../.."
  B10_PROJECT="$BATS_TEST_TMPDIR/ui-project"
  B10_TOOLS="$BATS_TEST_TMPDIR/ui-tools"
  mkdir -p "$B10_PROJECT" "$B10_TOOLS"
  git -C "$B10_PROJECT" init -q
  printf '%s\n' 'export const View = () => null;' > "$B10_PROJECT/view.tsx"
  git -C "$B10_PROJECT" add view.tsx
  git -C "$B10_PROJECT" -c user.name=test -c user.email=test@example.com commit -qm init
  printf '%s\n' '// changed' >> "$B10_PROJECT/view.tsx"
  printf '%s\n' '#!/bin/sh' 'exit 0' > "$B10_TOOLS/curl"
  printf '%s\n' '#!/bin/sh' \
    'if [ "${1:-}" = "$B10_UI_CORE" ]; then printf "nested bash\\n" >> "$B10_UI_TRACE"; fi' \
    'exec /bin/bash "$@"' > "$B10_TOOLS/bash"
  chmod +x "$B10_TOOLS/curl" "$B10_TOOLS/bash"
}

b10_deploy_ui() {
  local harness="$1" source
  B10_HOOK_DIR="$BATS_TEST_TMPDIR/$harness/hooks"
  mkdir -p "$B10_HOOK_DIR/lib"
  if [ "$harness" = claude ]; then
    source="$B10_ROOT/core-rules/hooks"
  else
    source="$B10_ROOT/core-rules/codex/hooks"
  fi
  cp "$source/ui-verify.sh" "$B10_HOOK_DIR/ui-verify.sh"
  cp "$source/lib/deps.sh" "$B10_HOOK_DIR/lib/deps.sh"
  cp "$source/lib/deps-heavy.sh" "$B10_HOOK_DIR/lib/deps-heavy.sh"
  cp "$B10_ROOT/core-rules/hooks/lib/ui-verify-core.sh" "$B10_HOOK_DIR/lib/ui-verify-core.sh"
}

b10_run_ui() {
  local input="$1"
  run --separate-stderr env PATH="$B10_TOOLS:$PATH" \
    CLAUDE_PROJECT_DIR="$B10_PROJECT" CODEX_PROJECT_DIR="$B10_PROJECT" \
    TRELLIS_ROOT= TRELLIS_HARNESS=codex UI_SHOT_CMD="${B10_SHOT_CMD:-/usr/bin/true}" UI_VERIFY_TIMEOUT=2 \
    B10_UI_CORE="$B10_HOOK_DIR/lib/ui-verify-core.sh" B10_UI_TRACE="$B10_TRACE" \
    /bin/bash "$B10_HOOK_DIR/ui-verify.sh" <<< "$input"
  [ -z "$stderr" ] || { echo "unexpected UI core stderr: $stderr"; return 1; }
}

@test "B10 UI: both wrappers keep a real block without starting a nested bash core" {
  b10_ui_fixture
  local harness expected
  for harness in claude codex; do
    b10_deploy_ui "$harness"
    B10_TRACE="$BATS_TEST_TMPDIR/$harness.bash-trace"
    b10_run_ui '{"stop_hook_active":false}' || return 1
    if [ "$harness" = claude ]; then expected=2; else expected=0; fi
    [ "$status" -eq "$expected" ] || { echo "$harness status $status: $output / $stderr"; return 1; }
    printf '%s' "$output" | jq -e '.decision == "block" and (.reason | contains("screenshot produced no artifact"))' >/dev/null || return 1
    [ -d "$B10_PROJECT/.claude/screenshots" ] || return 1
    [ ! -e "$B10_TRACE" ] || { echo "$harness started a separate bash core"; return 1; }
  done
}

@test "B10 UI: both wrappers keep screenshot artifacts and harness-specific advice" {
  b10_ui_fixture
  printf '%s\n' '#!/bin/sh' 'printf captured > "$2"' > "$B10_TOOLS/shot"
  chmod +x "$B10_TOOLS/shot"
  B10_SHOT_CMD="$B10_TOOLS/shot"
  local harness context shot
  for harness in claude codex; do
    b10_deploy_ui "$harness"
    B10_TRACE="$BATS_TEST_TMPDIR/$harness.pass-trace"
    b10_run_ui '{"stop_hook_active":false}' || return 1
    [ "$status" -eq 0 ] || return 1
    if [ "$harness" = claude ]; then
      context=$(printf '%s' "$output" | jq -er '.additionalContext') || return 1
    else
      context=$(printf '%s' "$output" | jq -er '.systemMessage') || return 1
    fi
    case "$context" in 'ui-verify: screenshot saved to '*) ;; *) return 1 ;; esac
    shot=${context#ui-verify: screenshot saved to }
    [ -s "$shot" ] || return 1
    grep -qx captured "$shot" || return 1
    [ ! -e "$B10_TRACE" ] || return 1
  done
}

@test "B10 UI: reentrant Stop does not block even if the core is missing" {
  b10_ui_fixture
  local harness
  for harness in claude codex; do
    b10_deploy_ui "$harness"
    mv "$B10_HOOK_DIR/lib/ui-verify-core.sh" "$B10_HOOK_DIR/lib/missing-core"
    B10_TRACE="$BATS_TEST_TMPDIR/$harness.reentrant-trace"
    b10_run_ui '{"stop_hook_active":true}' || return 1
    [ "$status" -eq 0 ] || return 1
    [ -z "$output" ] || return 1
    [ ! -e "$B10_TRACE" ] || return 1
  done
}

@test "B10 UI: failed cores retain a block document but empty failures stay open" {
  b10_ui_fixture
  local harness expected
  for harness in claude codex; do
    b10_deploy_ui "$harness"
    B10_TRACE="$BATS_TEST_TMPDIR/$harness.failure-trace"
    printf '%s\n' \
      'ui_verify_decision() { printf "core block noise\\n" >&2; printf "%s\\n" '\''{"verdict":"block","reason":"critical UI failure","artifacts":[]}'\''; return 7; }' \
      'if [ "${BASH_SOURCE[0]}" = "$0" ]; then ui_verify_decision "$@"; fi' \
      > "$B10_HOOK_DIR/lib/ui-verify-core.sh"
    b10_run_ui '{"stop_hook_active":false}' || return 1
    if [ "$harness" = claude ]; then expected=2; else expected=0; fi
    [ "$status" -eq "$expected" ] || return 1
    printf '%s' "$output" | jq -e '.decision == "block" and (.reason | contains("critical UI failure"))' >/dev/null || return 1
    printf '%s\n' 'ui_verify_decision() { return 7; }' \
      'if [ "${BASH_SOURCE[0]}" = "$0" ]; then ui_verify_decision "$@"; fi' \
      > "$B10_HOOK_DIR/lib/ui-verify-core.sh"
    b10_run_ui '{"stop_hook_active":false}' || return 1
    [ "$status" -eq 0 ] || return 1
    [ -z "$output" ] || return 1
  done
}

@test "B10 UI: sourced core has null stdin, quiet stderr and executable-mode flags" {
  b10_ui_fixture
  local harness context
  for harness in claude codex; do
    b10_deploy_ui "$harness"
    B10_TRACE="$BATS_TEST_TMPDIR/$harness.source-contract-trace"
    cat > "$B10_HOOK_DIR/lib/ui-verify-core.sh" <<'CORE'
ui_verify_decision() {
  local reason="isolated source contract"
  if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    reason="core executed in a second Bash"
  elif [ ! /dev/fd/0 -ef /dev/null ]; then
    reason="core stdin is not /dev/null"
  else
    case "$-" in
      *e*u*|*u*e*) ;;
      *) reason="core executable-mode flags missing" ;;
    esac
    [[ -o pipefail ]] || reason="core executable-mode flags missing"
  fi
  printf '%s\n' 'core noise must not become a Claude block reason' >&2
  printf '{"verdict":"advisory","reason":"%s","artifacts":[]}\n' "$reason"
}
if [ "${BASH_SOURCE[0]}" = "$0" ]; then ui_verify_decision "$@"; fi
CORE
    b10_run_ui '{"stop_hook_active":false}' || return 1
    [ "$status" -eq 0 ] || return 1
    if [ "$harness" = claude ]; then
      context=$(printf '%s' "$output" | jq -er '.additionalContext') || return 1
    else
      context=$(printf '%s' "$output" | jq -er '.systemMessage') || return 1
    fi
    [ "$context" = 'isolated source contract' ] || { echo "$harness: $context"; return 1; }
    [ ! -e "$B10_TRACE" ] || return 1
  done
}

@test "B10 UI: a missing core blocks for each harness" {
  b10_ui_fixture
  local harness expected
  for harness in claude codex; do
    b10_deploy_ui "$harness"
    mv "$B10_HOOK_DIR/lib/ui-verify-core.sh" "$B10_HOOK_DIR/lib/missing-core"
    B10_TRACE="$BATS_TEST_TMPDIR/$harness.missing-trace"
    b10_run_ui '{"stop_hook_active":false}' || return 1
    if [ "$harness" = claude ]; then expected=2; else expected=0; fi
    [ "$status" -eq "$expected" ] || return 1
    printf '%s' "$output" | jq -e '.decision == "block" and (.reason | contains("core library missing"))' >/dev/null || return 1
    [ ! -e "$B10_TRACE" ] || return 1
  done
}
# END LANE B10

# BEGIN LANE B11
# END LANE B11

# BEGIN LANE C0
# END LANE C0

# BEGIN LANE C1
# END LANE C1

# BEGIN LANE C2
# END LANE C2

# BEGIN LANE C3
# END LANE C3

# BEGIN LANE C4
# END LANE C4

# BEGIN LANE serial-tail
@test "J4: legacy Codex fallback registration matches and dispatches edit_file, write_file, multi_edit, apply_patch, read_file, view_file" {
  local repo="$BATS_TEST_DIRNAME/../.."
  local proj="$BATS_TEST_TMPDIR/j4-proj" rendered="$BATS_TEST_TMPDIR/j4-codex.json"
  mkdir -p "$proj/.trellis"
  git -C "$proj" init -q
  git -C "$proj" -c user.name=t -c user.email=t@example.invalid commit --allow-empty -qm init
  ln -s "$repo" "$proj/.trellis/runtime"
  printf 'x = 1\n' > "$proj/target.py"

  # Render fallback Codex hooks via attachment_contextual_template_select (forced rc=10 native miss).
  local ctx
  ctx="$(jq -nc --arg u "$BATS_TEST_TMPDIR" --arg h "$BATS_TEST_TMPDIR/home" --arg l "$repo/scripts/trellis-launcher.sh" \
    '{user_home:$u,trellis_home:$h,launcher:$l}')"
  run --separate-stderr bash -c '
    . "$1/scripts/lib/attachment.sh"
    attachment_contextual_template_render_impl() {
      if [ "${_j4_miss:-1}" = 1 ]; then _j4_miss=0; return 10; fi
      cat "$1"
    }
    attachment_contextual_template_select "$1/core-rules/templates/codex-hooks.local.json" \
      core-rules/templates/codex-hooks.local.json "$2" "$3"
  ' _ "$repo" "$ctx" "$proj"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  printf '%s\n' "$output" > "$rendered"

  # Verify rendered fallback matchers cover all new tool aliases for PreToolUse and PostToolUse.
  python3 -I - "$rendered" <<'PY'
import json, re, sys
doc = json.load(open(sys.argv[1]))
hooks = doc["hooks"]
def matched_cmds(event, tool):
    out = []
    for grp in hooks.get(event, []):
        m = grp.get("matcher", "")
        if m and re.fullmatch(m, tool):
            out.extend(h["command"] for h in grp.get("hooks", []))
    return out
for tool in ("Edit", "MultiEdit", "Write", "apply_patch", "edit_file", "write_file", "multi_edit"):
    pre = matched_cmds("PreToolUse", tool)
    assert any("reread-guard.sh" in c for c in pre), f"PreToolUse {tool} missing reread-guard: {pre}"
    post = matched_cmds("PostToolUse", tool)
    assert any("post-edit-verify.sh" in c for c in post), f"PostToolUse {tool} missing post-edit-verify: {post}"
    assert any("slop-tripwire.sh" in c for c in post), f"PostToolUse {tool} missing slop-tripwire: {post}"
    assert any("track-read.sh" in c for c in post), f"PostToolUse {tool} missing track-read: {post}"
for tool in ("Read", "read_file", "view_file"):
    post = matched_cmds("PostToolUse", tool)
    assert any("track-read.sh" in c for c in post), f"PostToolUse {tool} missing track-read: {post}"
PY

  # Dispatch real edit_file (PreToolUse reread-guard) and read_file (PostToolUse track-read) through the rendered fallback commands!
  local pre_cmd track_cmd
  pre_cmd="$(jq -r '.hooks.PreToolUse[] | select(.matcher | test("edit_file")) | .hooks[] | select(.command | contains("reread-guard.sh")) | .command' "$rendered" | head -n1)"
  track_cmd="$(jq -r '.hooks.PostToolUse[] | select(.matcher | test("read_file")) | .hooks[] | select(.command | contains("track-read.sh")) | .command' "$rendered" | head -n1)"
  [ -n "$pre_cmd" ] && [ -n "$track_cmd" ] || { echo "missing rendered commands"; return 1; }

  local edit_ev read_ev
  edit_ev="$(jq -nc --arg cwd "$proj" --arg p "$proj/target.py" '{cwd:$cwd,session_id:"j4-s1",tool_name:"edit_file",tool_input:{file_path:$p}}')"
  read_ev="$(jq -nc --arg cwd "$proj" --arg p "$proj/target.py" '{cwd:$cwd,session_id:"j4-s1",tool_name:"read_file",tool_input:{file_path:$p},tool_response:{success:true}}')"

  # Exhaust warn budget (2 warns) then 3rd edit_file blocks via rendered legacy reread-guard.
  CODEX_PROJECT_DIR="$proj" /bin/sh -c "$pre_cmd" <<<"$edit_ev" >/dev/null 2>&1
  CODEX_PROJECT_DIR="$proj" /bin/sh -c "$pre_cmd" <<<"$edit_ev" >/dev/null 2>&1
  run env CODEX_PROJECT_DIR="$proj" /bin/sh -c "$pre_cmd" <<<"$edit_ev"
  [ "$status" -eq 2 ] || { echo "expected block on 3rd unread edit_file, got $status: $output"; return 1; }

  # Dispatch read_file via rendered legacy track-read -> next edit_file succeeds cleanly.
  run env CODEX_PROJECT_DIR="$proj" /bin/sh -c "$track_cmd" <<<"$read_ev"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  run env CODEX_PROJECT_DIR="$proj" /bin/sh -c "$pre_cmd" <<<"$edit_ev"
  [ "$status" -eq 0 ] || { echo "expected allow after read_file, got $status: $output"; return 1; }
}
# END LANE serial-tail
