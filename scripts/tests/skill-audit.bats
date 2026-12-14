#!/usr/bin/env bats
# skill-audit.py fixtures (spec 087 T5): fake payload inventory plus Claude
# and Pi transcript rows inside and outside the 30-day window. Covers the
# bare-slash Pi shape (plain /dormant text), seeded-vs-unseeded commands,
# and per-harness hook membership by guard.

REPO_ROOT="$(CDPATH='' cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
SCRIPT="$REPO_ROOT/scripts/skill-audit.py"
NOW="2026-12-11T00:00:00Z"

setup() {
  SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/skill-audit.XXXXXX")"
  SANDBOX="$(CDPATH='' cd "$SANDBOX" && pwd -P)"
  ROOT="$SANDBOX/root"
  HOME_DIR="$SANDBOX/home"
  mkdir -p "$ROOT/core-rules/skills/alpha-skill" "$ROOT/core-rules/skills/beta-skill" \
    "$ROOT/core-rules/skills/gamma-skill" "$ROOT/core-rules/commands" \
    "$ROOT/core-rules/templates" "$ROOT/native/trellis-hooks/src" \
    "$ROOT/scripts/lib" \
    "$HOME_DIR/.claude/projects/-fixture" "$HOME_DIR/.pi/agent/sessions/-fixture-"
  printf 'HC_CANONICAL_COMMANDS="tidy"\nexport HC_CANONICAL_COMMANDS\n' > "$ROOT/scripts/lib/health-checks.sh"

  for s in alpha-skill beta-skill gamma-skill; do
    printf -- '---\nname: %s\ndescription: fixture\n---\n\n# %s\n' "$s" "$s" > "$ROOT/core-rules/skills/$s/SKILL.md"
  done
  printf '# tidy\n' > "$ROOT/core-rules/commands/tidy.md"
  printf '# dormant\n' > "$ROOT/core-rules/commands/dormant.md"
  printf '{"mcpServers": {"fixture-mcp": {"command": "true"}}}\n' > "$ROOT/core-rules/templates/claude-settings.json"
  cat > "$ROOT/native/trellis-hooks/src/event.rs" <<'RS'
fn table() {
    match (event, tool) {
        ("PreToolUse", Some("Bash")) if !pi => vec![member("stop-verify", Mandatory), member("ui-verify", NeverBlocks)],
        ("pre_action", Some("bash")) if pi => vec![member("pi-only", Mandatory)],
        ("UserPromptSubmit", _) if !pi && !agy => vec![member("turn-baseline", NeverBlocks)],
        ("Stop", _) if !pi => {
            let mut v = vec![member("spec-gate", Mandatory)];
            if matches!(harness, Harness::Codex | Harness::__AGY__) { v.push(member("save-context-log", NeverBlocks)); }
        }
        _ => vec![],
    }
}
#[cfg(test)]
mod tests { fn t() { let _ = member("test-only", Mandatory); } }
RS
  agy_token="$(printf 'Anti%s' gravity)"
  sed -i.bak "s/__AGY__/$agy_token/" "$ROOT/native/trellis-hooks/src/event.rs" && rm -f "$ROOT/native/trellis-hooks/src/event.rs.bak"
  printf '{"maintainer_name": "Fixture Owner"}\n' > "$ROOT/trellis.config.json"

  python3 - "$HOME_DIR" <<'PY'
import json, os, sys
home = sys.argv[1]
def put(path, rows):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        for r in rows:
            f.write((r if isinstance(r, str) else json.dumps(r)) + "\n")
def skill_call(ts, sid, skill):
    return {"type": "assistant", "timestamp": ts,
            "message": {"content": [{"type": "tool_use", "id": sid, "name": "Skill",
                                     "input": {"skill": skill}}]}}
put(f"{home}/.claude/projects/-fixture/s1.jsonl", [
    skill_call("2026-12-01T10:00:00Z", "t1", "alpha-skill"),
    skill_call("2026-12-01T10:01:00Z", "t1", "alpha-skill"),
    skill_call("2026-10-01T10:00:00Z", "t-old", "alpha-skill"),
    {"type": "user", "timestamp": "2026-12-02T10:00:00Z",
     "message": {"role": "user", "content": "<command-name>/tidy</command-name> please"}},
    "{not json",
])
put(f"{home}/.pi/agent/sessions/-fixture-/p1.jsonl", [
    {"type": "message", "timestamp": "2026-12-03T10:00:00Z",
     "message": {"role": "assistant", "content": [
         {"type": "toolCall", "id": "p1", "name": "Skill",
          "arguments": {"skill": "trellis:beta-skill"}}]}},
    {"type": "message", "timestamp": "2026-12-03T10:05:00Z",
     "message": {"role": "user", "content": "/dormant"}},
])
PY
}

teardown() {
  if [ -n "${SANDBOX:-}" ] && [ -d "$SANDBOX" ]; then rm -rf "$SANDBOX"; fi
}

@test "skill-audit inventories the payload and counts only in-window invocations" {
  run python3 "$SCRIPT" --root "$ROOT" --home "$HOME_DIR" --now "$NOW" --format json
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run python3 -c '
import json, sys
d = json.load(sys.stdin)
assert d["owner"] == "Fixture Owner", d
skills = {r["name"]: r["invocations_30d"] for r in d["skills"]}
assert skills == {"alpha-skill": 1, "beta-skill": 1, "gamma-skill": 0}, skills
commands = {r["name"]: r["invocations_30d"] for r in d["commands"]}
# dormant is counted from the bare-slash Pi row; a broken SLASH_RE
# (double-escaped) reads 0 here and fails.
assert commands == {"tidy": 1, "dormant": 1}, commands
assert [r["name"] for r in d["hook_members"]] == ["stop-verify", "ui-verify", "pi-only", "turn-baseline", "spec-gate", "save-context-log"], d["hook_members"]
assert all(r["invocations_30d"] is None for r in d["hook_members"]), d["hook_members"]
per_harness = {k: set(v) for k, v in d["hook_members_per_harness"].items()}
assert per_harness["claude"] == {"stop-verify", "ui-verify", "turn-baseline", "spec-gate"}, per_harness
assert per_harness["codex"] == {"stop-verify", "ui-verify", "turn-baseline", "spec-gate", "save-context-log"}, per_harness
assert per_harness["pi"] == {"pi-only"}, per_harness
assert per_harness["antigravity"] == {"stop-verify", "ui-verify", "spec-gate", "save-context-log"}, per_harness
assert d["commands_seeded"] == ["tidy"], d
assert d["commands_not_seeded"] == ["dormant"], d
assert [r["name"] for r in d["mcp_servers"]] == ["fixture-mcp"], d["mcp_servers"]
# Counting rule: context-loaded = skills + seeded commands + MCP only.
assert d["context_loaded_definitions"] == 3 + 1 + 1, d
assert d["loaded_definitions_with_hook_union"] == 5 + 6, d
assert d["all_category_union_definitions"] == 3 + 2 + 6 + 1, d
assert d["loaded_definitions"] == d["all_category_union_definitions"], d
assert set(d["zero_invocation_review_candidates"]) == {"gamma-skill"}, d
assert d["absent_harnesses"] == ["codex"], d
print("ok")
' <<<"$output"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "skill-audit text output names the owner and windows agree" {
  run python3 "$SCRIPT" --root "$ROOT" --home "$HOME_DIR" --now "$NOW"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"owner: Fixture Owner"* ]] || { echo "$output"; false; }
  [[ "$output" == *"context-loaded definitions: 5"* ]] || { echo "$output"; false; }
  [[ "$output" == *"all-category union definitions: 12"* ]] || { echo "$output"; false; }
  [[ "$output" == *"hook members per harness"*"pi 1"* ]] || { echo "$output"; false; }
  [[ "$output" == *"gamma-skill"* ]] || { echo "$output"; false; }
}

@test "skill-audit rejects a non-payload root and a bad window" {
  run python3 "$SCRIPT" --root "$SANDBOX" --home "$HOME_DIR" --now "$NOW"
  [ "$status" -eq 2 ]
  [[ "$output" == *"error:"* ]] || false

  run python3 "$SCRIPT" --root "$ROOT" --home "$HOME_DIR" --now "$NOW" --days 0
  [ "$status" -eq 2 ]
  [[ "$output" == *"error:"* ]] || false
}
