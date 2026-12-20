#!/usr/bin/env bats
# Offline guard for the shipped agent pins and foreman routes.

ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"

@test "shipped pi agents and foreman routes never pin free-tier or retired GPT models" {
  run python3 - "$ROOT/core-rules/pi/agents" "$ROOT/core-rules/skills/herdr-foreman/roles.json" <<'PY'
import json
import re
import sys
from pathlib import Path

agent_dir, roles_file = map(Path, sys.argv[1:])
for path in sorted(agent_dir.rglob("*")):
    if not path.is_file():
        continue
    text = path.read_text()
    assert "-free" not in text, f"{path}: dead free-tier reference"
    match = re.search(r"(?m)^model:\s*(\S+)", text)
    assert match, f"{path}: missing model pin"
    assert not match[1].startswith(("openai", "codex")) and "gpt-" not in match[1], (path, match[1])
for name, details in json.loads(roles_file.read_text())["agents"].items():
    model = details["model"]
    assert "-free" not in model, (name, model)
    if name.startswith("astra-63-"):
        assert model == "openai-codex/gpt-6.3-astra:" + name.removeprefix("astra-63-")
    else:
        assert not model.startswith(("openai", "codex")) and "gpt-" not in model, (name, model)
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "Google AI Ultra catalog and shipped pi security-reviewer pin their configured efforts" {
  run python3 - "$ROOT/core-rules/skills/herdr-foreman/roles.json" "$ROOT/core-rules/pi/agents" <<'PY'
import json
import re
import sys
from pathlib import Path

roles_path, agent_dir = map(Path, sys.argv[1:])
roles = json.loads(roles_path.read_text())["agents"]
assert roles["ultra-neon-high"]["model"] == "google-ai-ultra/gemini-4-neon:high", roles["ultra-neon-high"]
assert roles["ultra-neon-medium"]["model"] == "google-ai-ultra/gemini-4-neon:medium", roles["ultra-neon-medium"]
assert roles["ultra-carbon-medium"]["model"] == "google-ai-ultra/gemini-4-carbon:medium", roles["ultra-carbon-medium"]
assert roles["ultra-helium-low"]["model"] == "google-ai-ultra/gemini-helium:low", roles["ultra-helium-low"]
assert roles["ultra-flash-lite"]["model"] == "google-ai-ultra/gemini-3.5-flash-lite:medium", roles["ultra-flash-lite"]
assert roles["ember"]["model"] == "meta/muse-ember-1.1:max", roles["ember"]
assert roles["ember"]["effort"] == "max", roles["ember"]
for retired in ("sol-ro", "sol-rw", "terra-medium", "astra-ro"):
    assert not (agent_dir / f"{retired}.md").exists(), retired
sec_text = (agent_dir / "security-reviewer.md").read_text()
assert re.search(r"(?m)^model: google-ai-ultra/gemini-4-neon$", sec_text), "security-reviewer"
assert re.search(r"(?m)^thinking: high$", sec_text), "security-reviewer"
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}
