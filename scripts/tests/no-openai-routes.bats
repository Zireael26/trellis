#!/usr/bin/env bats
# SC-20 and SC-17 guard for the post-GPT routing, pi, reference, and usage-federation surfaces.

bats_require_minimum_version 1.5.0

REPO_ROOT="$(git -C "$BATS_TEST_DIRNAME/../.." rev-parse --show-toplevel)"

setup() {
  WORK="$BATS_TEST_TMPDIR/no-openai-routes"
  mkdir -p "$WORK"
}

@test "SC-20: live routing, pi, references, usage-federation and roster scripts carry no OpenAI, GPT, Sol, Terra or Astra routes" {
  run python3 -I -B - "$REPO_ROOT" "$WORK" <<'PY'
from pathlib import Path
import re
import subprocess
import sys

root = Path(sys.argv[1])
work = Path(sys.argv[2])

tokens = (
    "open" + "ai",
    "open" + "ai-codex",
    "g" + "pt",
    "g" + r"pt-[0-9][^\s]*",
    "s" + "ol",
    "t" + "erra",
    "a" + "stra",
)
pattern = re.compile(
    r"(?<![A-Za-z0-9_])(?:" + "|".join(tokens) + r")(?![A-Za-z0-9_])",
    re.IGNORECASE,
)
dated_history = re.compile(r"\b202[0-9]-[0-1][0-9]-[0-3][0-9]\b")

# Allowlist only explicitly reviewed dated history lines if any appear in scanned prose.
# The two retired-seat lines below carry the 2026-12-11 GPT-cancellation date.
ALLOWLISTED_DATED_PREFIXES = (
    "core-rules/skills/herdr-foreman/scripts/resolve-roles.py",
    "core-rules/skills/orchestrate/recipes/conductor.wf.js",
)
# The owner-approved 2026-12-14 concrete model roster lives in model-roster.md
# and intentionally names current and retired seats; live resolver/pi surfaces
# stay guarded here until roles.json is updated in its own lane.
EXCLUDED_PATHS = {
    "core-rules/references/model-roster.md",
}


def scan_tree(base: Path, rel_paths: list[str], allow_dated: tuple[str, ...] = ()) -> list[str]:
    hits: list[str] = []
    for rel in sorted(set(rel_paths)):
        if rel in EXCLUDED_PATHS:
            continue
        path = base / rel
        if not path.is_file():
            continue
        for lineno, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            if not pattern.search(line):
                continue
            if (
                rel in allow_dated
                and dated_history.search(line)
            ):
                continue
            hits.append(f"{rel}:{lineno}:{line}")
    return hits


tracked = subprocess.check_output(
    [
        "git", "-C", str(root), "ls-files", "--",
        "core-rules/skills/herdr-foreman",
        "core-rules/pi",
        "core-rules/references",
        "core-rules/usage-federation",
        "core-rules/skills/orchestrate",
        "core-rules/commands/red-team.md",
        "scripts/roster.py",
        "scripts/roster-digest.py",
        "scripts/lib/trellis.roster.schema.json",
        "AGENT_PI_SETUP.md",
    ],
    text=True,
).splitlines()
assert tracked, "git ls-files returned no SC-20 target files"

live_hits = scan_tree(root, tracked, ALLOWLISTED_DATED_PREFIXES)
assert not live_hits, "unexpected retired route hits:\n" + "\n".join(live_hits)

# Self-test the scanner: unallowlisted hits fail, dated history in an allowlisted doc passes.
sample_live = work / "live.md"
sample_hist = work / "history.md"
bad_word = "open" + "ai-codex"
sample_live.write_text(f"provider: {bad_word}\n", encoding="utf-8")
sample_hist.write_text(f"2026-12-11 retired {bad_word} from live routing.\n", encoding="utf-8")
assert len(scan_tree(work, ["live.md", "history.md"], ("history.md",))) == 1
assert scan_tree(work, ["history.md"], ("history.md",)) == []

# F13d: the Codex CLI harness surface (hooks and native crate) stays.
assert (root / "core-rules/codex/hooks/session-start.sh").is_file()
assert (root / "native/trellis-hooks/src/lib.rs").is_file()
print(f"scanned={len(tracked)} hits=0")
PY
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }
}

@test "SC-20: verdict chains are non-OpenAI and Neon-first, portable security fills from Opus or Neon by producer family, and gemini-4-carbon is capped at medium effort" {
  run python3 -I -B - "$REPO_ROOT" <<'PY'
import copy
import importlib.util
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])
skill = root / "core-rules/skills/herdr-foreman"
roles_cfg = json.loads((skill / "roles.json").read_text(encoding="utf-8"))
models_cfg = json.loads((skill / "models.json").read_text(encoding="utf-8"))
harnesses_cfg = json.loads((skill / "harnesses.json").read_text(encoding="utf-8"))

spec = importlib.util.spec_from_file_location("rr", skill / "scripts/resolve-roles.py")
rr = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rr)
rr.auth_probe_passes = lambda candidate, cache: True
rr.live_probe_passes = lambda candidate, cache: True

retired_family = "open" + "ai"
retired_prefix = "g" + "pt-"

for name, facts in roles_cfg["agents"].items():
    assert facts["family"] != retired_family, (name, facts)
    assert not facts["provider"].startswith(retired_family), (name, facts)
    assert retired_prefix not in facts["model"], (name, facts)

for model_id, facts in models_cfg["models"].items():
    assert facts["family"] != retired_family, (model_id, facts)
    assert retired_prefix not in model_id, model_id

# Owner order 2026-12-11: Muse Ember always runs at max effort.
assert roles_cfg["agents"]["ember"]["model"] == "meta/muse-ember-1.1:max", roles_cfg["agents"]["ember"]
assert roles_cfg["agents"]["ember"]["effort"] == "max", roles_cfg["agents"]["ember"]
assert models_cfg["seats"]["ember"]["effort"] == "max", models_cfg["seats"]["ember"]
assert models_cfg["models"]["muse-ember-1.1"]["efforts"] == ["max"], models_cfg["models"]["muse-ember-1.1"]
assert models_cfg["models"]["muse-ember-1.1"]["default_effort"] == "max", models_cfg["models"]["muse-ember-1.1"]
assert models_cfg["models"]["gemini-4-carbon"]["efforts"] == ["medium"]
assert dict(rr.EFFORT_CAPS)["gemini-4-carbon"] == frozenset({"medium"})

# Attempting to configure gemini-4-carbon above medium fails closed.
for bad_effort in ("high", "xhigh", "max"):
    bad_models = copy.deepcopy(models_cfg)
    bad_models["models"]["gemini-4-carbon"]["efforts"] = ["medium", bad_effort]
    bad_models["seats"]["ultra-carbon-medium"]["effort"] = bad_effort
    roster = {
        "schema_version": 1,
        "machine": {"label": "fixture", "verdict_host": True},
        "routes": {
            "ultra-carbon-medium": [{
                "harness": "pi",
                "provider": "google-ai-ultra",
                "native_model": "gemini-4-carbon",
                "confirmed": True,
            }],
        },
        "pools": {},
    }
    try:
        rr.hydrate_catalog(roles_cfg, models=bad_models, harnesses=harnesses_cfg, roster=roster)
    except rr.CatalogError as exc:
        assert "effort exceeds canonical cap" in str(exc), exc
    else:
        raise AssertionError(f"gemini-4-carbon unexpectedly resolved at {bad_effort}")

usage = json.loads((root / "scripts/tests/fixtures/herdr-task-routing/available.json").read_text(encoding="utf-8"))
# Every role is asserted for the default (discovery-derived), Gemini Carbon,
# Ember, Muse, DeepSeek, and Claude implementers. Owner standing order: the
# reviewer chain is Gemini Neon first, then Claude Opus; Muse/DeepSeek/Ember
# are third-family opinion only (refuter/scout seats) and never the reviewer
# of record. On the portable roster security is filtered only against the
# producer's family (it may share the reviewer's family), so it resolves to
# Opus whenever the implementer is not Claude-family (the Gemini Carbon
# default, Ember, Muse, DeepSeek) and to Neon when the implementer is
# Claude, with no machine-roster route needed. The refuter panel seats two
# independent families on the
# portable roster, so it reports DEGRADED (2/3) in every healthy case below.
assert [row["agent"] for row in roles_cfg["roles"]["reviewer"]["chain"]] == [
    "ultra-neon-high", "ultra-neon-medium", "opus"], roles_cfg["roles"]["reviewer"]["chain"]
EXPECTED = {
    "ultra-carbon-medium": ("opus", "opus", "opus", ["deepseek", "muse"], ["refuter"]),
    "ember": ("ultra-neon-high", "opus", "ultra-neon-high", ["deepseek", "opus"], ["refuter"]),
    "muse": ("ultra-neon-high", "opus", "ultra-neon-high", ["deepseek", "opus"], ["refuter"]),
    "deepseek": ("ultra-neon-high", "opus", "ultra-neon-high", ["muse", "opus"], ["refuter"]),
    "opus": ("ultra-neon-high", "ultra-neon-high", "ultra-neon-high", ["deepseek", "muse"], ["refuter"]),
    None: ("opus", "opus", "opus", ["deepseek", "muse"], ["refuter"]),
}
for implementer, (exp_reviewer, exp_security, exp_merge, exp_refuters, exp_degraded) in EXPECTED.items():
    resolved, degraded = rr.resolve(roles_cfg, usage, implementer=implementer, today="2026-12-11")
    for role_name, entry in resolved.items():
        chosen = entry["chosen"]
        assert chosen is not None, (implementer, role_name, "did not resolve")
        assert chosen["family"] != retired_family, (implementer, role_name, chosen)
        if chosen.get("model") and "gemini-4-carbon" in chosen["model"]:
            assert chosen["effort"] == "medium", (implementer, role_name, chosen)
    assert resolved["implementer"]["chosen"]["agent"] == "ultra-carbon-medium", implementer
    assert resolved["implementer"]["chosen"]["effort"] == "medium", implementer
    assert resolved["reviewer"]["chosen"]["agent"] == exp_reviewer, (implementer, "reviewer")
    assert resolved["reviewer"]["chosen"]["agent"] not in (
        "muse", "muse-2", "muse-3", "deepseek", "deepseek-2", "deepseek-3", "ember"), (implementer, "reviewer")
    assert "degraded" not in resolved["reviewer"]["chosen"], (implementer, "reviewer")
    security = resolved["security_reviewer"]["chosen"]
    assert security["agent"] == exp_security, (implementer, "security_reviewer")
    assert security["agent"] not in ("ember", "muse", "muse-2", "muse-3"), (implementer, security)
    assert "degraded" not in security, (implementer, "security_reviewer")
    assert "security_reviewer" not in degraded, (implementer, degraded)
    assert resolved["merge_reviewer"]["chosen"]["agent"] == exp_merge, (implementer, "merge_reviewer")
    assert [seat["agent"] for seat in resolved["refuter"]["seats"]] == exp_refuters, (implementer, "refuter")
    assert degraded == exp_degraded, (implementer, degraded)
    assert rr.family_collapse(roles_cfg, resolved, implementer) == [], implementer
print("chains-and-carbon-cap-ok")
PY
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }
}

@test "SC-20: reviewer resolves Ultra Neon then Claude, Claude DEGRADED only when Ultra is unavailable, and keeps OAuth Gemini routes refused" {
  run python3 -I -B - "$REPO_ROOT" "$WORK" <<'PY'
import copy
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys

root = Path(sys.argv[1])
work = Path(sys.argv[2])
skill = root / "core-rules/skills/herdr-foreman"
roles_cfg = json.loads((skill / "roles.json").read_text(encoding="utf-8"))
healthy = json.loads((root / "scripts/tests/fixtures/herdr-task-routing/available.json").read_text(encoding="utf-8"))

spec = importlib.util.spec_from_file_location("rr", skill / "scripts/resolve-roles.py")
rr = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rr)
rr.auth_probe_passes = lambda candidate, cache: True
rr.live_probe_passes = lambda candidate, cache: True

# Live quota: Claude implementer gets Gemini Neon bounded review, merge
# review, and portable security review (never Claude on Claude), so the
# security seat shares the reviewer's Neon family on the portable roster.
live_roles, live_degraded = rr.resolve(roles_cfg, healthy, implementer="opus", today="2026-12-11")
assert live_roles["reviewer"]["chosen"]["agent"] == "ultra-neon-high"
assert live_roles["reviewer"]["chosen"]["provider"] == "google-ai-ultra"
assert "degraded" not in live_roles["reviewer"]["chosen"]
assert live_roles["security_reviewer"]["chosen"]["agent"] == "ultra-neon-high"
assert live_roles["security_reviewer"]["chosen"]["provider"] == "google-ai-ultra"
assert "degraded" not in live_roles["security_reviewer"]["chosen"]
assert live_roles["merge_reviewer"]["chosen"]["agent"] == "ultra-neon-high"
assert "reviewer" not in live_degraded
assert "security_reviewer" not in live_degraded
assert "merge_reviewer" not in live_degraded

# Exhausted google-ai-ultra quota: reviewer and merge_reviewer fall back to
# Claude Opus and report DEGRADED; security_reviewer never seats Claude.
ultra_zero = copy.deepcopy(healthy)
ultra_zero["reports"] = [
    r for r in ultra_zero["reports"] if r["provider"] != "google-ai-ultra"
] + [{"provider": "google-ai-ultra", "limits": [{"id": "window", "status": "exhausted"}]}]
deg_roles, deg_list = rr.resolve(roles_cfg, ultra_zero, implementer="opus", today="2026-12-11")
for role_name in ("reviewer", "merge_reviewer"):
    chosen = deg_roles[role_name]["chosen"]
    assert chosen is not None and chosen["agent"] == "opus", (role_name, chosen)
    assert chosen.get("degraded") is True, (role_name, chosen)
    assert chosen.get("degraded_reason") == "same-family", (role_name, chosen)
    assert role_name in deg_list
assert deg_roles["security_reviewer"]["chosen"] is None
assert "security_reviewer" in deg_list

# Exhausted anthropic quota for the default Carbon implementer: the Opus
# security seat is quota-unavailable and Neon is the producer's family, so
# portable security DEGRADED is a quota outcome, not a topology one.
anthropic_zero = copy.deepcopy(healthy)
anthropic_zero["reports"] = [
    r for r in anthropic_zero["reports"] if r["provider"] != "anthropic"
] + [{"provider": "anthropic", "limits": [{"id": "window", "status": "exhausted"}]}]
quota_roles, quota_deg = rr.resolve(roles_cfg, anthropic_zero, implementer="ultra-carbon-medium", today="2026-12-11")
assert quota_roles["security_reviewer"]["chosen"] is None
assert "security_reviewer" in quota_deg
assert any(
    row["agent"] == "opus" and row["reason"].startswith("exhausted")
    for row in quota_roles["security_reviewer"]["refusals"]
), quota_roles["security_reviewer"]["refusals"]
assert any(
    row["agent"] == "ultra-neon-high" and row["reason"] == "same-family"
    for row in quota_roles["security_reviewer"]["refusals"]
), quota_roles["security_reviewer"]["refusals"]

# Unverified Ultra provider id mismatch: if OpenUsage reports Ultra under a
# different id, Ultra seats see no-report. Verdict roles must still resolve
# through the Opus seat or the marked DEGRADED route, and every unfilled
# role (foreman, hard_implementer, and portable security_reviewer for
# Claude work, whose Neon seat has no report) must be listed DEGRADED --
# never a silent seat. Google work keeps its Opus security seat.
mismatch = copy.deepcopy(healthy)
for report in mismatch["reports"]:
    if report["provider"] == "google-ai-ultra":
        report["provider"] = "google-ultra-renamed"
mm_google, mm_google_deg = rr.resolve(roles_cfg, mismatch, implementer="ultra-carbon-medium", today="2026-12-11")
assert mm_google["reviewer"]["chosen"]["agent"] == "opus", mm_google["reviewer"]
assert "degraded" not in mm_google["reviewer"]["chosen"], mm_google["reviewer"]
assert mm_google["security_reviewer"]["chosen"]["agent"] == "opus", mm_google["security_reviewer"]
assert "degraded" not in mm_google["security_reviewer"]["chosen"], mm_google["security_reviewer"]
assert "security_reviewer" not in mm_google_deg, mm_google_deg
assert mm_google["merge_reviewer"]["chosen"]["agent"] == "opus", mm_google["merge_reviewer"]
assert mm_google["foreman"]["chosen"] is None and "foreman" in mm_google_deg, mm_google_deg
assert mm_google["hard_implementer"]["chosen"] is None and "hard_implementer" in mm_google_deg, mm_google_deg
mm_claude, mm_claude_deg = rr.resolve(roles_cfg, mismatch, implementer="opus", today="2026-12-11")
assert mm_claude["reviewer"]["chosen"]["agent"] == "opus", mm_claude["reviewer"]
assert mm_claude["reviewer"]["chosen"].get("degraded") is True, mm_claude["reviewer"]
assert mm_claude["reviewer"]["chosen"].get("degraded_reason") == "same-family", mm_claude["reviewer"]
assert "reviewer" in mm_claude_deg, mm_claude_deg
assert mm_claude["security_reviewer"]["chosen"] is None and "security_reviewer" in mm_claude_deg, mm_claude_deg
assert mm_claude["merge_reviewer"]["chosen"]["agent"] == "opus", mm_claude["merge_reviewer"]
assert mm_claude["merge_reviewer"]["chosen"].get("degraded") is True, mm_claude["merge_reviewer"]
assert mm_claude["merge_reviewer"]["chosen"].get("degraded_reason") == "same-family", mm_claude["merge_reviewer"]
assert "merge_reviewer" in mm_claude_deg, mm_claude_deg

# Verify classifier receipt and human output surface DEGRADED for same-family fallback.
hydrated_cfg = rr.hydrate_catalog(roles_cfg)
receipt, code = rr.classify(
    hydrated_cfg,
    ultra_zero,
    "fixture",
    "bounded-review",
    producer_agent="opus",
    today="2026-12-11",
)
assert code == 0 and receipt["chosen_agent"] == "opus", (code, receipt)
assert receipt.get("degraded") is True and receipt.get("degraded_reason") == "same-family", receipt
usage_f = work / "ultra-zero.json"
usage_f.write_text(json.dumps(ultra_zero), encoding="utf-8")
cli_env = dict(os.environ, HOME=str(work), TRELLIS_HOME=str(work / "trellis"))
for key in ("HC_SCOPE", "HC_TERMINAL_ID", "TRELLIS_RESOLUTION_NONCE"):
    cli_env.pop(key, None)
cli_res = subprocess.run(
    [
        sys.executable, "-IB", str(skill / "scripts/resolve-roles.py"),
        "--roles", str(skill / "roles.json"),
        "--usage-file", str(usage_f),
        "--classify", "bounded-review",
        "--producer-agent", "opus",
        "--now", "2026-12-11T12:00:00Z",
    ],
    env=cli_env,
    text=True,
    capture_output=True,
)
assert cli_res.returncode == 0, (cli_res.returncode, cli_res.stdout, cli_res.stderr)
rendered = cli_res.stdout + cli_res.stderr
assert "DEGRADED:" in rendered and "same-family" in rendered, rendered

# retired_pi_route allows only google-ai-ultra for Gemini on pi and keeps refusing OAuth routes.
assert rr.retired_pi_route("pi", "google-ai-ultra", "gemini-4-neon") is False
for refused_provider in (
    "antigravity",
    "google-" + "antigravity",
    "google-gemini-cli",
    "google",
    "google-vertex",
    "agy",
):
    assert rr.retired_pi_route("pi", refused_provider, "gemini-4-neon") is True, refused_provider
print("degraded-and-fences-ok")
PY
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }
}

@test "SC-17 and SC-20: routing docs name both Google routes and native-vs-hc delegation with no pi Google AI ban" {
  run python3 -I -B - "$REPO_ROOT" <<'PY'
from pathlib import Path
import sys

root = Path(sys.argv[1])
delegation = (root / "core-rules/references/delegation.md").read_text(encoding="utf-8")
routing = (root / "core-rules/references/model-routing.md").read_text(encoding="utf-8")
skill = (root / "core-rules/skills/herdr-foreman/SKILL.md").read_text(encoding="utf-8")
openusage = (root / "core-rules/skills/herdr-foreman/scripts/usage_openusage.py").read_text(encoding="utf-8")

# SC-17: native subagents and worktrees for same-family helpers; hc for cross-family and laptop.
for label, text in (("delegation.md", delegation), ("herdr-foreman/SKILL.md", skill)):
    lower = text.casefold()
    assert "native subagents and worktrees" in lower, label
    assert "same-family helpers" in lower, label
    assert "cross-family" in lower and "laptop" in lower, label
    assert "pre-trusted worktrees" in lower and "path-claim file" in lower, label

# SC-20 / W17: both Google routes (agy CLI and pi google-ai-ultra) documented side by side.
for label, text in (
    ("delegation.md", delegation),
    ("model-routing.md", routing),
    ("herdr-foreman/SKILL.md", skill),
):
    assert "google-ai-ultra" in text, label
    assert "agy" in text, label
    assert "gemini-4-neon" in text, label
    assert "gemini-4-carbon" in text and "medium" in text, label
    assert "muse-ember-1.1:max" in text, label
    assert "muse-ember-1.1:high" not in text, label

# Old pi Gemini ban prose is gone.
banned_phrases = (
    "gemini never runs on pi",
    "standalone subscription",
    "the subscription sits outside roster discovery",
)
for label, text in (
    ("delegation.md", delegation),
    ("model-routing.md", routing),
    ("herdr-foreman/SKILL.md", skill),
    ("usage_openusage.py", openusage),
):
    lower = text.casefold()
    for phrase in banned_phrases:
        assert phrase not in lower, f"{label} still contains {phrase!r}"
print("prose-and-ban-removal-ok")
PY
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }
}
