#!/usr/bin/env bats
# Regression coverage for the v2 current-tree/history Gitleaks boundary.

setup() {
  TEST_ROOT="$(mktemp -d)"
  PROJECT="$TEST_ROOT/project"
  BIN="$TEST_ROOT/bin"
  mkdir -p "$PROJECT/src" "$PROJECT/tests/fixtures" "$BIN"
  printf '%s\n' 'const current = "secret";' > "$PROJECT/src/current.ts"
  printf '%s\n' 'const oldFixture = "fixture";' > "$PROJECT/tests/fixtures/client.ts"
  printf '%s\n' 'ignored.env' > "$PROJECT/.gitignore"
  printf '%s\n' 'IGNORED_SECRET=secret' > "$PROJECT/ignored.env"
  git -C "$PROJECT" init -q
  git -C "$PROJECT" add .gitignore src/current.ts tests/fixtures/client.ts

  cat > "$BIN/gitleaks" <<'SH'
#!/usr/bin/env bash
set -u
if [ "${1:-}" = "version" ]; then
  echo "8.30.1"
  exit 0
fi

report=""
source_dir=""
config_path=""
no_git=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --report-path) report="$2"; shift 2 ;;
    --source) source_dir="$2"; shift 2 ;;
    --config) config_path="$2"; shift 2 ;;
    --no-git) no_git=1; shift ;;
    *) shift ;;
  esac
done

if [ "$no_git" -eq 1 ]; then
  if [ -n "${GITLEAKS_NO_GIT_INVOCATION_LOG:-}" ]; then
    printf 'source=%s\npwd=%s\nconfig=%s\n' "$source_dir" "$PWD" "$config_path" > "$GITLEAKS_NO_GIT_INVOCATION_LOG"
  fi
  if [ -n "${GITLEAKS_NO_GIT_EFFECTIVE_CONFIG:-}" ] && [ -n "$config_path" ] && [ -f "$config_path" ]; then
    cp "$config_path" "$GITLEAKS_NO_GIT_EFFECTIVE_CONFIG"
  fi
  case "${GITLEAKS_MODE:-normal}" in
    relative-file)
      printf '%s\n' '[{"RuleID":"generic-api-key","Description":"relative secret","File":"docs/REVIEW.md","StartLine":5,"Commit":"","Fingerprint":"docs/REVIEW.md:generic-api-key:5"}]' > "$report"
      exit 1
      ;;
    error-current)
      printf '%s\n' 'current scanner diagnostic sentinel' >&2
      printf '%s\n' '[]' > "$report"
      exit 2
      ;;
    missing-current)
      exit 0
      ;;
    malformed-current)
      printf '%s\n' '{not-json' > "$report"
      exit 0
      ;;
    non-list-current)
      printf '%s\n' '{"results":[]}' > "$report"
      exit 0
      ;;
  esac
  if [ -n "${GITLEAKS_CURRENT_TREE_LOG:-}" ]; then
    (cd "$source_dir" && find . -type f | sort) > "$GITLEAKS_CURRENT_TREE_LOG"
  fi
  python3 - "$source_dir" "$report" <<'PY'
import json
import os
import sys

source, report = sys.argv[1:]
findings = [{
    "RuleID": "generic-api-key",
    "Description": "current secret",
    "File": os.path.join(source, "src/current.ts"),
    "StartLine": 12,
    "Commit": "",
    "Fingerprint": os.path.join(source, "src/current.ts:generic-api-key:12"),
}]
ignored = os.path.join(source, "ignored.env")
if os.path.exists(ignored):
    findings.append({
        "RuleID": "generic-api-key",
        "Description": "ignored secret",
        "File": ignored,
        "StartLine": 1,
        "Commit": "",
        "Fingerprint": f"{ignored}:generic-api-key:1",
    })
with open(report, "w") as fh:
    json.dump(findings, fh)
PY
else
  cat > "$report" <<'JSON'
[
  {"RuleID":"generic-api-key","Description":"current secret","File":"src/current.ts","StartLine":1,"Commit":"def456","Fingerprint":"def456:src/current.ts:generic-api-key:1"},
  {"RuleID":"generic-api-key","Description":"historical fixture","File":"tests/fixtures/client.ts","StartLine":7,"Commit":"abc123","Fingerprint":"abc123:tests/fixtures/client.ts:generic-api-key:7"}
]
JSON
fi

# Gitleaks uses 1 to mean findings were produced.
exit 1
SH
  chmod +x "$BIN/gitleaks"

  cat > "$BIN/semgrep" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then echo "1.157.0"; else echo '{"results":[]}'; fi
SH
  chmod +x "$BIN/semgrep"

  cat > "$BIN/osv-scanner" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then echo "osv-scanner version 2.3.8"; else echo '{"results":[]}'; fi
SH
  chmod +x "$BIN/osv-scanner"

  cat > "$BIN/llm" <<'SH'
#!/usr/bin/env bash
python3 -c '
import json, os, sys
rows = [json.loads(line) for line in sys.stdin if line.strip()]
log = os.environ.get("LLM_INPUT_LOG")
if log:
    with open(log, "w") as fh:
        json.dump(rows, fh)
for row in rows:
    print(json.dumps({
        "id": row["id"],
        "decision": "kept",
        "reason": "test decision",
        "exploit_steps": "test exploit",
        "suggested_fix": "test fix",
        "severity_override": "low",
    }))
'
SH
  chmod +x "$BIN/llm"

  cat > "$BIN/timeout" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = "--preserve-status" ] && shift
shift
exec "$@"
SH
  chmod +x "$BIN/timeout"

  SCRIPT_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
}

teardown() {
  rm -rf "$TEST_ROOT"
}

@test "gitleaks JSONL separates current and history while accepting exit 1 from both scans" {
  out="$TEST_ROOT/gitleaks.jsonl"

  run env PATH="$BIN:$PATH" bash "$SCRIPT_ROOT/scripts/lib/gitleaks.sh" "$PROJECT" "$out"
  [ "$status" -eq 0 ]

  run python3 -c '
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1]) if line.strip()]
current = [r for r in rows if r["bucket"] == "findings"]
history = [r for r in rows if r["bucket"] == "historical_findings"]
assert len(current) == 1, current
assert len(history) == 1, history
assert current[0]["file"] == "src/current.ts"
assert current[0]["line"] == 12
assert current[0]["fingerprint"] == "src/current.ts:generic-api-key:12"
assert history[0]["file"] == "tests/fixtures/client.ts"
assert history[0]["fingerprint"] == "abc123:tests/fixtures/client.ts:generic-api-key:7"
' "$out"
  [ "$status" -eq 0 ]
}

@test "gitignored files are absent from the materialized current tree and gating findings" {
  out="$TEST_ROOT/gitleaks.jsonl"
  current_tree_log="$TEST_ROOT/current-tree-files"

  run env PATH="$BIN:$PATH" GITLEAKS_CURRENT_TREE_LOG="$current_tree_log" \
    bash "$SCRIPT_ROOT/scripts/lib/gitleaks.sh" "$PROJECT" "$out"
  [ "$status" -eq 0 ]

  run grep -Fx './ignored.env' "$current_tree_log"
  [ "$status" -eq 1 ]

  run python3 -c '
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1]) if line.strip()]
assert not any(r["bucket"] == "findings" and r["file"] == "ignored.env" for r in rows), rows
' "$out"
  [ "$status" -eq 0 ]
}

@test "baseline v2 persists a triaged historical disposition by fingerprint" {
  audit_dir="$PROJECT/audits"
  mkdir -p "$audit_dir"
  baseline="$audit_dir/$(date +%Y-%m-%d)-baseline-project.json"
  cat > "$baseline" <<'JSON'
{
  "schema": "security-gate.baseline.v2",
  "findings": [],
  "historical_findings": [
    {
      "fingerprint": "abc123:tests/fixtures/client.ts:generic-api-key:7",
      "triage": "dropped",
      "triage_reason": "synthetic fixture"
    }
  ]
}
JSON

  llm_log="$TEST_ROOT/llm-input.json"
  run env PATH="$BIN:$PATH" LLM_PROVIDER=openai LLM_MODEL=openai-explicit LLM_INPUT_LOG="$llm_log" bash "$SCRIPT_ROOT/scripts/run-baseline.sh" "$PROJECT"
  [ "$status" -eq 0 ]

  run python3 -c '
import json, sys
doc = json.load(open(sys.argv[1]))
assert doc["schema"] == "security-gate.baseline.v2"
assert len(doc["findings"]) == 1
assert doc["findings"][0]["triage"] == "kept"
assert len(doc["historical_findings"]) == 1
historical = doc["historical_findings"][0]
assert historical["fingerprint"] == "abc123:tests/fixtures/client.ts:generic-api-key:7"
assert historical["triage"] == "dropped"
assert historical["triage_reason"] == "synthetic fixture"
assert historical["severity"] == "high"
assert doc["summary"]["historical"]["dropped"] == 1
' "$baseline"
  [ "$status" -eq 0 ]

  run python3 -c '
import json, sys
rows = json.load(open(sys.argv[1]))
assert len(rows) == 1, rows
assert rows[0]["bucket"] == "findings"
' "$llm_log"
  [ "$status" -eq 0 ]
}

@test "historical severity cannot be downgraded by triage" {
  llm_log="$TEST_ROOT/llm-input.json"
  run env PATH="$BIN:$PATH" LLM_PROVIDER=openai LLM_MODEL=openai-explicit LLM_INPUT_LOG="$llm_log" bash "$SCRIPT_ROOT/scripts/run-baseline.sh" "$PROJECT"
  [ "$status" -eq 0 ]

  baseline="$PROJECT/audits/$(date +%Y-%m-%d)-baseline-project.json"
  run python3 -c '
import json, sys
doc = json.load(open(sys.argv[1]))
assert doc["findings"][0]["severity"] == "low"
historical = doc["historical_findings"][0]
assert historical["triage"] == "kept"
assert historical["severity"] == "high"
assert doc["summary"]["historical"]["by_severity"]["high"] == 1
' "$baseline"
  [ "$status" -eq 0 ]
}

@test "gitleaks scanner errors preserve stderr and return indeterminate" {
  out="$TEST_ROOT/gitleaks.jsonl"

  run env PATH="$BIN:$PATH" GITLEAKS_MODE=error-current \
    bash "$SCRIPT_ROOT/scripts/lib/gitleaks.sh" "$PROJECT" "$out"
  [ "$status" -eq 2 ]
  [[ "$output" == *"current scanner diagnostic sentinel"* ]] || false
}

@test "gitleaks missing reports return indeterminate instead of an empty list" {
  out="$TEST_ROOT/gitleaks.jsonl"

  run env PATH="$BIN:$PATH" GITLEAKS_MODE=missing-current \
    bash "$SCRIPT_ROOT/scripts/lib/gitleaks.sh" "$PROJECT" "$out"
  [ "$status" -eq 2 ]
  [ ! -s "$out" ]
  [[ "$output" == *"current-tree report is missing"* ]] || false
}

@test "gitleaks malformed reports return indeterminate instead of an empty list" {
  out="$TEST_ROOT/gitleaks.jsonl"

  run env PATH="$BIN:$PATH" GITLEAKS_MODE=malformed-current \
    bash "$SCRIPT_ROOT/scripts/lib/gitleaks.sh" "$PROJECT" "$out"
  [ "$status" -eq 2 ]
  [ ! -s "$out" ]
  [[ "$output" == *"current-tree report is malformed"* ]] || false
}

@test "gitleaks non-list reports return indeterminate instead of an empty list" {
  out="$TEST_ROOT/gitleaks.jsonl"

  run env PATH="$BIN:$PATH" GITLEAKS_MODE=non-list-current \
    bash "$SCRIPT_ROOT/scripts/lib/gitleaks.sh" "$PROJECT" "$out"
  [ "$status" -eq 2 ]
  [ ! -s "$out" ]
  [[ "$output" == *"current-tree report must be a JSON list"* ]] || false
}

@test "local.config.sh openai provider with explicit model reaches llm child and audit provenance" {
  mkdir -p "$PROJECT/.claude/skills/security-gate-local"
  cat > "$PROJECT/.claude/skills/security-gate-local/local.config.sh" <<'SH'
LLM_PROVIDER="openai"
LLM_MODEL="openai-sentinel"
SH
  MODEL_LOG="$TEST_ROOT/model.log"
  INVOCATION_LOG="$TEST_ROOT/invocation.log"
  export MODEL_LOG INVOCATION_LOG
  cat > "$BIN/llm" <<'SH'
#!/usr/bin/env bash
MODEL=""
ARGS="$*"
echo "invoked:$ARGS" >> "$INVOCATION_LOG"
while [ "$#" -gt 0 ]; do
  case "$1" in
    -m) MODEL="$2"; printf '%s' "$MODEL" > "$MODEL_LOG"; shift 2 ;;
    *) shift ;;
  esac
done
python3 -c '
import json, os, sys
rows = [json.loads(line) for line in sys.stdin if line.strip()]
log = os.environ.get("LLM_INPUT_LOG")
if log:
    with open(log, "w") as fh:
        json.dump(rows, fh)
for row in rows:
    print(json.dumps({
        "id": row["id"],
        "decision": "kept",
        "reason": "test decision",
        "exploit_steps": "test exploit",
        "suggested_fix": "test fix",
        "severity_override": "low",
    }))
'
SH
  chmod +x "$BIN/llm"

  run env PATH="$BIN:$PATH" bash "$SCRIPT_ROOT/scripts/run-baseline.sh" "$PROJECT"
  [ "$status" -eq 0 ]

  run cat "$MODEL_LOG"
  [ "$status" -eq 0 ]
  [ "$output" = "openai-sentinel" ]

  baseline="$PROJECT/audits/$(date +%Y-%m-%d)-baseline-project.json"
  run python3 -c '
import json, sys
doc = json.load(open(sys.argv[1]))
assert doc["llm"]["provider"] == "openai", doc["llm"]
assert doc["llm"]["model"] == "openai-sentinel", doc["llm"]
' "$baseline"
  [ "$status" -eq 0 ]
}

@test "current-tree scan runs inside CURRENT_SOURCE with --source . and normalizes relative File paths" {
  out="$TEST_ROOT/gitleaks.jsonl"
  inv_log="$TEST_ROOT/no-git-invocation.log"
  printf '[allowlist]\ndescription = "custom"\n' > "$PROJECT/.gitleaks.toml"

  run env PATH="$BIN:$PATH" GITLEAKS_NO_GIT_INVOCATION_LOG="$inv_log" \
    bash "$SCRIPT_ROOT/scripts/lib/gitleaks.sh" "$PROJECT" "$out"
  [ "$status" -eq 0 ]

  run python3 - "$inv_log" "$PROJECT" <<'PY'
import os, sys
kv = dict(line.rstrip("\n").split("=", 1) for line in open(sys.argv[1]))
project = os.path.realpath(sys.argv[2])
assert kv["source"] == ".", kv
assert os.path.realpath(kv["pwd"]) != project, kv
assert os.path.basename(kv["pwd"]) == "current-tree", kv
assert kv["config"].startswith("/"), kv
assert os.path.realpath(kv["config"]) != os.path.realpath(os.path.join(project, ".gitleaks.toml")), kv
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }

  # Non-git directory invoked from a nested subdirectory: relative File from
  # `--source .` must resolve against CURRENT_SOURCE, never the caller's cwd.
  nongit="$TEST_ROOT/nongit"
  mkdir -p "$nongit/subdir" "$nongit/docs"
  printf 'x\n' > "$nongit/docs/REVIEW.md"
  out_nongit="$TEST_ROOT/nongit.jsonl"
  run env PATH="$BIN:$PATH" GITLEAKS_MODE=relative-file \
    bash -c 'cd "$1" && exec bash "$2" "$3" "$4"' _ \
    "$nongit/subdir" "$SCRIPT_ROOT/scripts/lib/gitleaks.sh" "$nongit" "$out_nongit"
  [ "$status" -eq 0 ]
  run python3 -c '
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1]) if line.strip()]
current = [r for r in rows if r["bucket"] == "findings"]
assert len(current) == 1 and current[0]["file"] == "docs/REVIEW.md", current
' "$out_nongit"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "gitleaks.sh injects the Trellis generic-api-key prose allowlist only when defaults are extended" {
  out="$TEST_ROOT/gitleaks.jsonl"
  eff="$TEST_ROOT/effective.toml"

  # 1. No project .gitleaks.toml -> extends defaults + Trellis allowlist.
  run env PATH="$BIN:$PATH" GITLEAKS_NO_GIT_EFFECTIVE_CONFIG="$eff" \
    bash "$SCRIPT_ROOT/scripts/lib/gitleaks.sh" "$PROJECT" "$out"
  [ "$status" -eq 0 ]
  [ -f "$eff" ]
  run python3 - "$eff" <<'PY'
import sys, tomllib
data = tomllib.load(open(sys.argv[1], "rb"))
assert data.get("extend", {}).get("useDefault") is True, data
allowlists = data.get("allowlists", [])
assert len(allowlists) == 1, data
al = allowlists[0]
assert "trellis" in al.get("description", "").lower(), al
assert al.get("targetRules") == ["generic-api-key"], al
assert al.get("regexTarget") == "secret", al
assert al.get("regexes") == ["^[a-z]+(?:/[a-z]+)+$"], al
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }

  # 2. Case-insensitive [Extend] UseDefault = true (no trailing newline) -> preserves project entry + appends Trellis allowlist.
  printf '[Extend]\nUseDefault = true\n\n[[allowlists]]\ndescription = "project rule"\npaths = ["^docs/ok\\\\.md$"]' \
    > "$PROJECT/.gitleaks.toml"
  cp "$PROJECT/.gitleaks.toml" "$TEST_ROOT/orig.toml"
  rm -f "$eff"
  run env PATH="$BIN:$PATH" GITLEAKS_NO_GIT_EFFECTIVE_CONFIG="$eff" \
    bash "$SCRIPT_ROOT/scripts/lib/gitleaks.sh" "$PROJECT" "$out"
  [ "$status" -eq 0 ]
  cmp -s "$TEST_ROOT/orig.toml" "$PROJECT/.gitleaks.toml"
  run python3 - "$eff" <<'PY'
import sys, tomllib
data = tomllib.load(open(sys.argv[1], "rb"))
allowlists = data.get("allowlists", [])
assert len(allowlists) == 2, data
assert allowlists[0]["description"] == "project rule", allowlists
assert "trellis" in allowlists[1].get("description", "").lower(), allowlists
assert allowlists[1].get("targetRules") == ["generic-api-key"], allowlists
assert allowlists[1].get("regexTarget") == "secret", allowlists
assert allowlists[1].get("regexes") == ["^[a-z]+(?:/[a-z]+)+$"], allowlists
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }

  # 3. Project config without useDefault = true -> untouched, no Trellis allowlist injected.
  printf '[extend]\nuseDefault = false\n' > "$PROJECT/.gitleaks.toml"
  rm -f "$eff"
  run env PATH="$BIN:$PATH" GITLEAKS_NO_GIT_EFFECTIVE_CONFIG="$eff" \
    bash "$SCRIPT_ROOT/scripts/lib/gitleaks.sh" "$PROJECT" "$out"
  [ "$status" -eq 0 ]
  run python3 - "$eff" <<'PY'
import sys, tomllib
data = tomllib.load(open(sys.argv[1], "rb"))
assert "allowlists" not in data, data
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "real gitleaks: --no-git matches anchored allowlist paths and ignores slash prose while catching real keys" {
  rm -f "$BIN/gitleaks"
  real="$(PATH="$PATH" command -v gitleaks)" || skip "gitleaks not installed"
  ln -s "$real" "$BIN/gitleaks"

  repo="$TEST_ROOT/real-repo"
  mkdir -p "$repo/docs" "$repo/services"
  api_key="$(printf '%s' Xk9fP2 qLm8Rt 4Vw7Zb 3Nc6Hd)"
  printf '%s\n' '- Canonical JSON rejects duplicate keys, floats/inexact decimals and NaN.' > "$repo/docs/REVIEW.md"
  printf 'package x\nconst api_key = "%s"\n' "$api_key" > "$repo/services/x.go"
  printf 'package x\nconst api_key = "%s"\n' "$api_key" > "$repo/services/real.go"
  cat > "$repo/.gitleaks.toml" <<'TOML'
[extend]
useDefault = true

[[allowlists]]
description = "anchored Go fixture"
paths = ['''^services/x\.go$''']
TOML
  git -C "$repo" init -q
  git -C "$repo" config user.email security-gate@trellis.test
  git -C "$repo" config user.name 'trellis test'
  git -C "$repo" add -A
  git -C "$repo" commit -qm seed

  out="$TEST_ROOT/real-gitleaks.jsonl"
  run env PATH="$BIN:$PATH" bash "$SCRIPT_ROOT/scripts/lib/gitleaks.sh" "$repo" "$out"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run python3 - "$out" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1]) if line.strip()]
current = [r for r in rows if r["bucket"] == "findings"]
assert [(r["file"], r["rule"]) for r in current] == [("services/real.go", "generic-api-key")], rows
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }

  # Without a project .gitleaks.toml, slash prose is still ignored and real keys are reported.
  git -C "$repo" rm -q .gitleaks.toml
  git -C "$repo" commit -qm "drop config"
  out_default="$TEST_ROOT/real-default.jsonl"
  run env PATH="$BIN:$PATH" bash "$SCRIPT_ROOT/scripts/lib/gitleaks.sh" "$repo" "$out_default"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run python3 - "$out_default" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1]) if line.strip()]
current = sorted((r["file"], r["rule"]) for r in rows if r["bucket"] == "findings")
assert current == [("services/real.go", "generic-api-key"), ("services/x.go", "generic-api-key")], rows
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}
