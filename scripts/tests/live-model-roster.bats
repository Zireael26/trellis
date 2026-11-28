#!/usr/bin/env bats
# Offline guard for the shipped agent pins and foreman routes.

ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"

@test "shipped pi agents and foreman routes never pin free-tier models or retired Sol" {
  run python3 - "$ROOT/core-rules/pi/agents" "$ROOT/core-rules/skills/herdr-foreman/roles.json" <<'PY'
import json
import re
import sys
from pathlib import Path

agent_dir, roles_file = map(Path, sys.argv[1:])
retired = {"gpt-6-sol", "gpt-6.1-sol"}
for path in sorted(agent_dir.rglob("*")):
    if not path.is_file():
        continue
    text = path.read_text()
    assert "-free" not in text, f"{path}: dead free-tier reference"
    match = re.search(r"(?m)^model:\s*(\S+)", text)
    assert match, f"{path}: missing model pin"
    assert match[1].split(":", 1)[0].rsplit("/", 1)[-1] not in retired, path
for name, details in json.loads(roles_file.read_text())["agents"].items():
    model = details["model"]
    assert "-free" not in model and model.split(":", 1)[0].rsplit("/", 1)[-1] not in retired, (name, model)
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "Sol and Astra catalog and shipped pi agents pin GPT-6.2 at their existing efforts" {
  run python3 - "$ROOT/core-rules/skills/herdr-foreman/roles.json" "$ROOT/core-rules/pi/agents" <<'PY'
import json
import re
import sys
from pathlib import Path

roles_path, agent_dir = map(Path, sys.argv[1:])
roles = json.loads(roles_path.read_text())["agents"]
for agent, effort in (("sol-low", "low"), ("sol-medium", "medium"), ("sol", "high"), ("sol-xhigh", "xhigh")):
    assert roles[agent]["model"] == f"openai-codex/gpt-6.2-sol:{effort}", roles[agent]
assert "sol-max" not in roles
assert roles["astra"]["model"] == "openai-codex/gpt-6.2-astra:high", roles["astra"]
assert roles["astra-medium"]["model"] == "openai-codex/gpt-6.2-astra:medium", roles["astra-medium"]
for name in ("sol-ro", "sol-rw", "security-reviewer"):
    text = (agent_dir / f"{name}.md").read_text()
    assert re.search(r"(?m)^model: openai-codex/gpt-6\.2-sol$", text), name
astra_text = (agent_dir / "astra-ro.md").read_text()
assert re.search(r"(?m)^model: openai-codex/gpt-6\.2-astra$", astra_text), "astra-ro"
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}
