#!/usr/bin/env bats
# Cross-family pi review route in lib/code-reviewer.sh and the hc SessionStart
# writer authority. The retired omp-review-route suite is deleted; these cases
# prove the ported deciding-artifact contract against ~/.trellis/state.

load helpers

assert_valid_findings() {
  if command -v jq >/dev/null 2>&1; then
    echo "$output" | jq -e 'type == "object" and (.findings | type == "array")' >/dev/null
  else
    [[ "$output" == *'{"findings":'* ]] || { echo "$output"; false; }
  fi
}

LIB="$HOOKS_DIR/lib/code-reviewer.sh"
SESSION_HOOK="$HOOKS_DIR/herdr-foreman-session.sh"

REVIEW_INPUT='diff --git a/fixture.txt b/fixture.txt
--- a/fixture.txt
+++ b/fixture.txt
@@ -0,0 +1 @@
+fixture reviewer input'

make_tombstone_claude() {
  local dir stub
  dir="$(mktemp -d "$BATS_TMPDIR/piclaude.XXXXXX")"
  stub="$dir/claude"
  {
    printf '#!/usr/bin/env bash\n'
    printf 'printf "CLAUDE_REACHED\\n" >> "%s"\n' "$TOMBSTONE"
    printf 'printf \x27{"findings":[]}\x27\\n'
  } >"$stub"
  chmod +x "$stub"
  printf '%s' "$dir"
}

make_pi_stub() {
  local dir out="$1"
  dir="$(mktemp -d "$BATS_TMPDIR/pistub.XXXXXX")"
  cat >"$dir/pi" <<EOF
#!/usr/bin/env bash
cat >/dev/null
{
  printf 'RAN_PI\n'
  printf 'ARGS'
  printf '\t%s' "\$@"
  printf '\n'
} >> "$out"
if [[ " \$* " != *" --mode json "* ]]; then
  printf '{"status":"error","findings":[]}\n'
  exit 0
fi
while [ "\$1" != "--model" ]; do shift || exit 1; done
export PI_TEST_MODEL="\$2"
EOF
  cat >>"$dir/pi" <<'EOF'
python3 -IB - <<'PY'
import json, os
who, model = os.environ["PI_TEST_MODEL"].split("/")
model, effort = model.split(":")
mode = os.getenv("PI_TEST_FAILURE")
msg = {"role":"assistant","provider":who, "model":model, "thinkingLevel":effort, "stopReason":"stop",
       "content":[{"type":"text","text":json.dumps({"findings":[]})}]}
if mode in ("provider","model","thinkingLevel","providerThinkingLevel","stopReason"):
    msg[mode] = "error"
if mode == "blank": msg["content"] = []
if mode == "status": msg["content"][0]["text"] = json.dumps({"status":"error","findings":[]})
for row in [{"type":"session"}, {"type":"turn_end", "message":msg},
            {"type":"agent_end", "willRetry":False}, {"type":"agent_settled","aborted":mode=="aborted"}]:
    print(json.dumps(row))
PY
EOF
  chmod +x "$dir/pi"
  printf '%s' "$dir"
}

make_session_resolver_stubs() {
  local dir
  dir="$(mktemp -d "$BATS_TMPDIR/resolverstubs.XXXXXX")"
  cat >"$dir/pi" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  cat >"$dir/hc" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = ls ]; then
  printf '{"terminals":[]}\n'
  exit 0
fi
exit 64
EOF
  chmod +x "$dir/pi" "$dir/hc"
  printf '%s' "$dir"
}

make_active_release_policy() {
  local home="$1" release="1.2.3"
  local policy="$home/.trellis/releases/$release/payload/core-rules/skills/herdr-foreman/roles.json"

  mkdir -p "$(dirname "$policy")"
  cp "$HOOKS_DIR/../skills/herdr-foreman/roles.json" "$policy"
  printf '{"active_cli_release":"%s"}\n' "$release" >"$home/.trellis/config.json"
  chmod 600 "$home/.trellis/config.json"
  printf '%s' "$policy"
}

make_usage_stub() {
  local dest="$1"
  cat >"$dest" <<'PY'
#!/usr/bin/env python3
import json
print(json.dumps({
    "reports": [
        {"provider": "google-ai-ultra", "limits": [
            {"id": "shared", "amount": {"remainingFraction": 0.9}},
            {"id": "carbon", "scope": {"modelId": "gemini-4-carbon"}, "status": "exhausted"},
        ]},
        {"provider": "xai-oauth", "limits": [{"id": "shared", "amount": {"remainingFraction": 0.9}}]},
        {"provider": "opencode-go", "limits": [{"id": "shared", "amount": {"remainingFraction": 0.9}}]},
        {"provider": "nous-portal", "limits": [{"id": "shared", "amount": {"remainingFraction": 0.9}}]},
        {"provider": "meta", "limits": [{"id": "shared", "amount": {"remainingFraction": 0.9}}]},
        {"provider": "opencode", "limits": [{"id": "shared", "amount": {"remainingFraction": 0.9}}]},
        {"provider": "opencode-go-2", "limits": [{"id": "shared", "amount": {"remainingFraction": 0.9}}]},
    ],
    "disabledCredentials": [],
}))
PY
}

make_active_release_resolver() {
  local home="$1" policy resolver
  policy="$(make_active_release_policy "$home")"
  resolver="$(dirname "$policy")/scripts/resolve-roles.py"
  mkdir -p "$(dirname "$resolver")"
  cp "$HOOKS_DIR/../skills/herdr-foreman/scripts/resolve-roles.py" "$resolver"
  make_usage_stub "$(dirname "$resolver")/usage_openusage.py"
  printf '%s' "$resolver"
}

make_deciding_reviewer_state() {
  local home="$1"
  local nonce="${2:-fixture-scope:fixture-pass}"
  local workspace="${3:-fixture-scope}"
  local pane="${4:-fixture-terminal}"
  local state="$home/.trellis/state/roles-resolved.json"
  local implementer="${5:-}"
  local resolver
  resolver="$(make_active_release_resolver "$home")"

  mkdir -p "$(dirname "$state")"
  python3 -B - "$resolver" "$home" "$nonce" "$workspace" "$pane" "$implementer" <<'PY'
import contextlib
import importlib.util
import io
import json
import os
import sys

resolver_path, home, nonce, workspace, pane, implementer = sys.argv[1:]
os.environ["HOME"] = home
os.environ["TRELLIS_HOME"] = os.path.join(home, ".trellis")
os.environ["HC_SCOPE"] = workspace
os.environ["HC_TERMINAL_ID"] = pane
os.environ["TRELLIS_RESOLUTION_NONCE"] = nonce

usage = {
    "reports": [
        {"provider": "anthropic", "limits": [{"id": "shared", "amount": {"remainingFraction": 0.9}}]},
        {"provider": "openai-codex", "limits": [{"id": "shared", "amount": {"remainingFraction": 0.9}}]},
        {"provider": "google-ai-ultra", "limits": [
            {"id": "shared", "amount": {"remainingFraction": 0.9}},
            {"id": "carbon", "scope": {"modelId": "gemini-4-carbon"}, "status": "exhausted"},
        ]},
        {"provider": "xai-oauth", "limits": [{"id": "shared", "amount": {"remainingFraction": 0.9}}]},
        {"provider": "opencode-go", "limits": [{"id": "shared", "amount": {"remainingFraction": 0.9}}]},
        {"provider": "nous-portal", "limits": [{"id": "shared", "amount": {"remainingFraction": 0.9}}]},
        {"provider": "meta", "limits": [{"id": "shared", "amount": {"remainingFraction": 0.9}}]},
        {"provider": "opencode", "limits": [{"id": "shared", "amount": {"remainingFraction": 0.9}}]},
        {"provider": "opencode-go-2", "limits": [{"id": "shared", "amount": {"remainingFraction": 0.9}}]},
    ],
    "disabledCredentials": [],
}

spec = importlib.util.spec_from_file_location("rr", resolver_path)
rr = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rr)
rr.load_usage = lambda ttl, fresh, usage_source="openusage": (usage, "fixture")
rr.auth_probe_passes = lambda candidate, cache: True
rr.live_probe_passes = lambda candidate, cache: True
if not implementer:
    with open(rr.ROLES, encoding="utf-8") as policy:
        roles, _ = rr.resolve(json.load(policy), usage)
    implementer = roles["implementer"]["chosen"]["agent"]
sys.argv = [resolver_path, "--implementer", implementer]
with contextlib.redirect_stdout(io.StringIO()):
    rr.main()
PY
  chmod 600 "$state"
  printf '%s' "$state"
}

assert_pi_reviewer_fail_closed() {
  local fake_home="$1"
  local workspace="${2:-fixture-scope}"
  local pane="${3:-fixture-terminal}"
  local expected_diagnostic="${4:-}"
  local marker stub_dir path_backup claude_dir
  marker="$(mktemp "$BATS_TMPDIR/failclosed.XXXXXX")"
  stub_dir="$(make_pi_stub "$marker")"
  path_backup="$PATH"
  claude_dir="$(make_tombstone_claude)"
  export PATH="$stub_dir:$claude_dir:$PATH"
  run env -u CODE_REVIEWER_CMD \
    HOME="$fake_home" TRELLIS_HOME="$fake_home/.trellis" \
    HC_SCOPE="$workspace" HC_TERMINAL_ID="$pane" \
    bash "$LIB" <<<"$REVIEW_INPUT"
  export PATH="$path_backup"
  [ "$status" -eq 0 ]
  [[ "${lines[${#lines[@]}-1]}" == '{"status":"degraded","findings":[]}' ]] || { echo "GOT:[$output]"; false; }
  [[ -z "$expected_diagnostic" || "$output" == *"$expected_diagnostic"* ]] || { echo "$output"; return 1; }
  grep -q RAN_PI "$marker" && { echo "pi should not have run"; false; }
  [ ! -s "$TOMBSTONE" ] || { cat "$TOMBSTONE"; false; }
  rm -rf "$stub_dir" "$claude_dir"
  rm -f "$marker"
}

setup_tombstone() {
  TOMBSTONE="$(mktemp "$BATS_TMPDIR/tomb.XXXXXX")"
  : >"$TOMBSTONE"
}

teardown_tombstone() {
  [ -n "${TOMBSTONE:-}" ] && rm -f "$TOMBSTONE"
}

@test "pi-review: CODE_REVIEWER_CMD wins before pi" {
  setup_tombstone
  OP_MARKER="$(mktemp "$BATS_TMPDIR/opmark.XXXXXX")"
  dir="$(mktemp -d "$BATS_TMPDIR/oprev.XXXXXX")"
  cat >"$dir/myreviewer" <<EOF
#!/usr/bin/env bash
cat
printf '%s\n' '{"findings":[{"severity":"important","file":"a","line":1,"msg":"from-operator"}]}'
printf "OPERATOR_RAN\n" >>"$OP_MARKER"
EOF
  chmod +x "$dir/myreviewer"

  PATH_BACKUP="$PATH"
  CLAUDE_DIR="$(make_tombstone_claude)"
  PI_MARKER="$(mktemp "$BATS_TMPDIR/nopi.XXXXXX")"
  PI_DIR="$(make_pi_stub "$PI_MARKER")"
  export PATH="$PI_DIR:$CLAUDE_DIR:$PATH"
  run env CODE_REVIEWER_CMD="$dir/myreviewer" \
    HC_SCOPE=fixture-scope HC_TERMINAL_ID=fixture-terminal \
    bash "$LIB" <<<"$REVIEW_INPUT"
  export PATH="$PATH_BACKUP"
  rm -rf "$dir" "$CLAUDE_DIR" "$PI_DIR"

  [ "$status" -eq 0 ]
  [[ "$output" == *'"from-operator"'* ]] || false
  grep -q OPERATOR_RAN "$OP_MARKER"
  rm -f "$OP_MARKER" "$PI_MARKER"
  [ ! -s "$TOMBSTONE" ] || { cat "$TOMBSTONE"; false; }
  teardown_tombstone
}

@test "pi-review: missing deciding artifact fails closed without invoking pi or claude" {
  setup_tombstone
  FAKE_HOME="$(mktemp -d "$BATS_TMPDIR/fakehome.XXXXXX")"
  MARKER="$(mktemp "$BATS_TMPDIR/piran.XXXXXX")"
  STUB_DIR="$(make_pi_stub "$MARKER")"

  PATH_BACKUP="$PATH"
  CLAUDE_DIR="$(make_tombstone_claude)"
  export PATH="$STUB_DIR:$CLAUDE_DIR:$PATH"
  run env -u CODE_REVIEWER_CMD \
    HOME="$FAKE_HOME" TRELLIS_HOME="$FAKE_HOME/.trellis" \
    HC_SCOPE=fixture-scope HC_TERMINAL_ID=fixture-terminal \
    bash "$LIB" <<<"$REVIEW_INPUT"
  export PATH="$PATH_BACKUP"

  [ "$status" -eq 0 ]
  [[ "${lines[${#lines[@]}-1]}" == '{"status":"degraded","findings":[]}' ]] || { echo "GOT:[$output]"; false; }
  grep -q RAN_PI "$MARKER" && { echo "pi should not have run"; false; }
  [ ! -s "$TOMBSTONE" ] || { cat "$TOMBSTONE"; false; }
  rm -rf "$FAKE_HOME" "$STUB_DIR" "$CLAUDE_DIR"
  rm -f "$MARKER"
  teardown_tombstone
}

@test "pi-review: healthy current hc artifact uses its resolved model and documented flags" {
  setup_tombstone
  FAKE_HOME="$(mktemp -d "$BATS_TMPDIR/fakehome.XXXXXX")"
  STATE="$(make_deciding_reviewer_state "$FAKE_HOME")"
  MODEL="$(python3 - "$STATE" <<'PY'
import json, sys
artifact = json.load(open(sys.argv[1], encoding="utf-8"))
assert artifact["roles"]["reviewer"]["chosen"] is not None
print(artifact["roles"]["reviewer"]["chosen"]["model"])
PY
)"
  MARKER="$(mktemp "$BATS_TMPDIR/piran.XXXXXX")"
  STUB_DIR="$(make_pi_stub "$MARKER")"

  PATH_BACKUP="$PATH"
  CLAUDE_DIR="$(make_tombstone_claude)"
  export PATH="$STUB_DIR:$CLAUDE_DIR:$PATH"
  run env -u CODE_REVIEWER_CMD \
    HOME="$FAKE_HOME" TRELLIS_HOME="$FAKE_HOME/.trellis" \
    HC_SCOPE=fixture-scope HC_TERMINAL_ID=fixture-terminal \
    bash "$LIB" <<<"$REVIEW_INPUT"
  export PATH="$PATH_BACKUP"

  [ "$status" -eq 0 ]
  assert_valid_findings
  [[ "$output" == '{"status":"completed","findings":[]}' ]] || false
  [[ "$MODEL" = openai-codex/gpt-6.3-astra:high ]] || false
  grep -q RAN_PI "$MARKER"
  grep -qF "$MODEL" "$MARKER"
  grep -q -- '--no-session' "$MARKER"
  grep -q -- '--no-tools' "$MARKER"
  grep -q -- '--no-extensions' "$MARKER"
  grep -q -- '--no-skills' "$MARKER"
  grep -q -- '--no-prompt-templates' "$MARKER"
  grep -q -- '--no-themes' "$MARKER"
  grep -q -- '--no-context-files' "$MARKER"
  grep -q -- '--no-approve' "$MARKER"
  grep -q -- '-p' "$MARKER"
  [ ! -s "$TOMBSTONE" ] || { cat "$TOMBSTONE"; false; }
  rm -rf "$FAKE_HOME" "$STUB_DIR" "$CLAUDE_DIR"
  rm -f "$MARKER"
  teardown_tombstone
}

@test "pi-review: exit zero with a failed verdict or changed provider, model or effort degrades" {
  local fake_home="$BATS_TEST_TMPDIR/home" marker="$BATS_TEST_TMPDIR/pi-ran" pi_dir mode
  make_deciding_reviewer_state "$fake_home" >/dev/null
  pi_dir="$(make_pi_stub "$marker")"
  for mode in status stopReason aborted blank provider model thinkingLevel providerThinkingLevel; do
    : >"$marker"
    run env -u CODE_REVIEWER_CMD HOME="$fake_home" TRELLIS_HOME="$fake_home/.trellis" \
      HC_SCOPE=fixture-scope HC_TERMINAL_ID=fixture-terminal PATH="$pi_dir:$PATH" \
      PI_TEST_FAILURE="$mode" bash "$LIB" <<<"$REVIEW_INPUT"
    grep -q RAN_PI "$marker"
    [[ "${lines[${#lines[@]}-1]}" == '{"status":"degraded","findings":[]}' ]] || { echo "$mode $output"; false; }
  done
  rm -rf "$pi_dir"
}

@test "review: a reported failure cannot be normalized into completed findings" {
  run bash -c 'source "$1"; normalize_findings "$2"' bash "$LIB" '{"status":"error","findings":[]}'
  [ "$status" -ne 0 ]
}

assert_review_stays_outside_hc() {
  local home="$BATS_TEST_TMPDIR/home" marker="$BATS_TEST_TMPDIR/pi-ran" pi_dir claude_dir
  setup_tombstone
  make_deciding_reviewer_state "$home" >/dev/null
  pi_dir="$(make_pi_stub "$marker")"
  claude_dir="$(make_tombstone_claude)"
  run env -u CODE_REVIEWER_CMD -u TRELLIS_REVIEW_IN_PROGRESS \
    -u HC_SCOPE -u HC_TERMINAL_ID -u HERDR_WORKSPACE_ID -u HERDR_PANE_ID -u HERDR_ENV \
    HOME="$home" TRELLIS_HOME="$home/.trellis" PATH="$pi_dir:$claude_dir:$PATH" \
    "$@" bash "$LIB" <<<"$REVIEW_INPUT"
  [ "$status" -eq 0 ]
  [ ! -s "$marker" ] || { echo "pi should not have run outside hc"; false; }
  # A wrong hc branch can fail closed before pi runs, so assert the actual non-hc rung.
  grep -q CLAUDE_REACHED "$TOMBSTONE" || { echo "outside-hc Claude rung not taken: $output"; false; }
  teardown_tombstone
}

@test "pi-review: never consumes a deciding artifact outside hc" {
  assert_review_stays_outside_hc
}

@test "pi-review: legacy HERDR variables do not enter the hc reviewer rung" {
  assert_review_stays_outside_hc HERDR_WORKSPACE_ID=fixture-scope HERDR_PANE_ID=fixture-terminal HERDR_ENV=1
}

assert_policy_consistent_model_refused() {
  local rejected="$1" diagnostic="$2"
  setup_tombstone
  FAKE_HOME="$(mktemp -d "$BATS_TMPDIR/fakehome.XXXXXX")"
  STATE="$(make_deciding_reviewer_state "$FAKE_HOME")"
  POLICY="$FAKE_HOME/.trellis/releases/1.2.3/payload/core-rules/skills/herdr-foreman/roles.json"
  python3 - "$STATE" "$POLICY" "$rejected" <<'PY'
import hashlib, json, sys
state_path, policy_path, rejected = sys.argv[1:]
with open(policy_path, encoding="utf-8") as source:
    policy = json.load(source)
with open(state_path, encoding="utf-8") as source:
    artifact = json.load(source)
reviewer_agent = artifact["roles"]["reviewer"]["chosen"]["agent"]
policy["agents"][reviewer_agent].update({
    "model": rejected,
    "effort": "xhigh",
})
with open(policy_path, "w", encoding="utf-8") as destination:
    json.dump(policy, destination)
with open(policy_path, "rb") as source:
    policy_bytes = source.read()
def rewrite_candidates(value):
    if isinstance(value, dict):
        if value.get("agent") == reviewer_agent and "model" in value:
            value["model"] = rejected
        for child in value.values():
            rewrite_candidates(child)
    elif isinstance(value, list):
        for child in value:
            rewrite_candidates(child)

rewrite_candidates(artifact["roles"])
artifact["roles_policy"] = {
    "roles_sha256": hashlib.sha256(policy_bytes).hexdigest(),
    "cache_ttl_seconds": policy["cache_ttl_seconds"],
}
with open(state_path, "w", encoding="utf-8") as destination:
    json.dump(artifact, destination)
PY
  chmod 600 "$STATE"
  assert_pi_reviewer_fail_closed "$FAKE_HOME" fixture-scope fixture-terminal "$diagnostic"
  rm -rf "$FAKE_HOME"
  teardown_tombstone
}

@test "pi-review: refuses a policy-consistent resolved Anthropic model" {
  assert_policy_consistent_model_refused "opencode-go/claude-opus-9:xhigh" "looks Anthropic"
}

@test "pi-review: refuses a policy-consistent retired model before invoking pi" {
  assert_policy_consistent_model_refused "opencode-go/gemini-retired:xhigh" "uses a retired pi route"
  assert_policy_consistent_model_refused "google-gemini-cli/gemini-4-neon:high" "uses a retired pi route"
  local retired_oauth="anti""gravity"
  assert_policy_consistent_model_refused "google-${retired_oauth}/gemini-4-neon:high" "uses a retired pi route"
  assert_policy_consistent_model_refused "agy/stale-alias:xhigh" "uses a retired pi route"
}

@test "pi-review: rejects a stale deciding artifact" {
  setup_tombstone
  FAKE_HOME="$(mktemp -d "$BATS_TMPDIR/fakehome.XXXXXX")"
  STATE="$(make_deciding_reviewer_state "$FAKE_HOME")"
  python3 - "$STATE" <<'PY'
import json, sys
path = sys.argv[1]
with open(path, encoding="utf-8") as source:
    artifact = json.load(source)
artifact["resolved_at"] = "2000-01-01T00:00:00+00:00"
with open(path, "w", encoding="utf-8") as destination:
    json.dump(artifact, destination)
PY
  chmod 600 "$STATE"
  assert_pi_reviewer_fail_closed "$FAKE_HOME"
  rm -rf "$FAKE_HOME"
  teardown_tombstone
}

@test "pi-review: canonical release lookup ignores a foreign high-TTL policy" {
  FAKE_HOME="$(mktemp -d "$BATS_TMPDIR/fakehome.XXXXXX")"
  ACTIVE_POLICY="$(make_active_release_policy "$FAKE_HOME")"
  ACTIVE_POLICY_REAL="$(python3 - "$ACTIVE_POLICY" <<'PY'
import os, sys
print(os.path.realpath(sys.argv[1]))
PY
)"
  FOREIGN_PROJECT="$(mktemp -d "$BATS_TMPDIR/foreignpolicy.XXXXXX")"
  FOREIGN_POLICY="$FOREIGN_PROJECT/.claude/skills/herdr-foreman/roles.json"
  mkdir -p "$(dirname "$FOREIGN_POLICY")"
  cp "$HOOKS_DIR/../skills/herdr-foreman/roles.json" "$FOREIGN_POLICY"
  python3 - "$FOREIGN_POLICY" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as source:
    policy = json.load(source)
policy["cache_ttl_seconds"] = 86400
with open(sys.argv[1], "w", encoding="utf-8") as destination:
    json.dump(policy, destination)
PY

  run env -u TRELLIS_ROOT -u CODEX_PROJECT_DIR \
    HOME="$FAKE_HOME" TRELLIS_HOME="$FAKE_HOME/.trellis" \
    CLAUDE_PROJECT_DIR="$FOREIGN_PROJECT" \
    bash -c 'source "$1"; reviewer_roles_config' -- "$LIB"

  [ "$status" -eq 0 ]
  [ "$output" = "$ACTIVE_POLICY_REAL" ]
  rm -rf "$FAKE_HOME" "$FOREIGN_PROJECT"
}

@test "pi-review: rejects a prefix-only cross-terminal artifact" {
  setup_tombstone
  FAKE_HOME="$(mktemp -d "$BATS_TMPDIR/fakehome.XXXXXX")"
  STATE="$(make_deciding_reviewer_state \
    "$FAKE_HOME" \
    "this-scope:fixture-pass" \
    "other-scope" \
    "other-terminal")"
  assert_pi_reviewer_fail_closed "$FAKE_HOME" "this-scope" "this-terminal"
  rm -rf "$FAKE_HOME"
  teardown_tombstone
}

@test "pi-review: a reused terminal id with a different HC_SCOPE is rejected" {
  # hc reuses addresses (t3) after `hc rm`; HC_SCOPE is what tells terminals apart.
  setup_tombstone
  FAKE_HOME="$(mktemp -d "$BATS_TMPDIR/fakehome.XXXXXX")"
  STATE="$(make_deciding_reviewer_state \
    "$FAKE_HOME" "old-scope:fixture-pass" "old-scope" "fixture-terminal")"
  assert_pi_reviewer_fail_closed "$FAKE_HOME" "new-scope" "fixture-terminal"
  rm -rf "$FAKE_HOME"
  teardown_tombstone
}

@test "pi-review: the same HC_SCOPE under a different terminal id is rejected" {
  setup_tombstone
  FAKE_HOME="$(mktemp -d "$BATS_TMPDIR/fakehome.XXXXXX")"
  STATE="$(make_deciding_reviewer_state \
    "$FAKE_HOME" "fixture-scope:fixture-pass" "fixture-scope" "t3")"
  assert_pi_reviewer_fail_closed "$FAKE_HOME" "fixture-scope" "t4"
  rm -rf "$FAKE_HOME"
  teardown_tombstone
}

@test "pi-review: an artifact in the old herdr workspace/pane format is rejected" {
  setup_tombstone
  FAKE_HOME="$(mktemp -d "$BATS_TMPDIR/fakehome.XXXXXX")"
  STATE="$(make_deciding_reviewer_state "$FAKE_HOME")"
  python3 - "$STATE" <<'PY'
import json, os, sys
path = sys.argv[1]
artifact = json.load(open(path))
scope = artifact["resolution_scope"]
scope["herdr_workspace_id"] = scope.pop("hc_scope")
scope["herdr_pane_id"] = scope.pop("hc_terminal_id")
with open(path, "w") as sink:
    json.dump(artifact, sink)
os.chmod(path, 0o600)
PY
  assert_pi_reviewer_fail_closed "$FAKE_HOME" "fixture-scope" "fixture-terminal"
  rm -rf "$FAKE_HOME"
  teardown_tombstone
}

@test "pi-review: rejects a non-private deciding artifact mode" {
  setup_tombstone
  FAKE_HOME="$(mktemp -d "$BATS_TMPDIR/fakehome.XXXXXX")"
  STATE="$(make_deciding_reviewer_state "$FAKE_HOME")"
  chmod 644 "$STATE"
  assert_pi_reviewer_fail_closed "$FAKE_HOME"
  rm -rf "$FAKE_HOME"
  teardown_tombstone
}

@test "pi-review: rejects an explicitly degraded reviewer" {
  setup_tombstone
  FAKE_HOME="$(mktemp -d "$BATS_TMPDIR/fakehome.XXXXXX")"
  STATE="$(make_deciding_reviewer_state "$FAKE_HOME")"
  python3 - "$STATE" <<'PY'
import json, sys
path = sys.argv[1]
with open(path, encoding="utf-8") as source:
    artifact = json.load(source)
reviewer = artifact["roles"]["reviewer"]
reviewer["chosen"] = None
reviewer["trail"] = []
artifact["degraded_roles"] = ["reviewer", "merge_reviewer", "refuter"]
artifact["degraded_verdict_roles"] = ["reviewer", "merge_reviewer", "refuter"]
with open(path, "w", encoding="utf-8") as destination:
    json.dump(artifact, destination)
PY
  chmod 600 "$STATE"
  assert_pi_reviewer_fail_closed "$FAKE_HOME"
  rm -rf "$FAKE_HOME"
  teardown_tombstone
}

# Lean C04: SessionStart neither runs the resolver nor adopts a cached roster.
# Even a deciding artifact the real resolver wrote earlier in this terminal carries
# no origin attestation, so the hook removes it and reports the roles undecided;
# no resolver copy, release or project, runs.
@test "session hook removes this terminal's cached ~/.trellis/state/roles-resolved.json without resolving or adopting" {
  FAKE_HOME="$(mktemp -d "$BATS_TMPDIR/fakehome.XXXXXX")"
  STATE="$(make_deciding_reviewer_state "$FAKE_HOME")"
  RELEASE_RESOLVER="$FAKE_HOME/.trellis/releases/1.2.3/payload/core-rules/skills/herdr-foreman/scripts/resolve-roles.py"
  RESOLVER_MARKER="$(mktemp "$BATS_TMPDIR/resolverran.XXXXXX")"
  printf 'open(%s, "a").write("release\\n")\nraise SystemExit(93)\n' "'$RESOLVER_MARKER'" >"$RELEASE_RESOLVER"
  POISON_PROJECT="$(mktemp -d "$BATS_TMPDIR/poisonproject.XXXXXX")"
  POISON_RESOLVER="$POISON_PROJECT/.claude/skills/herdr-foreman/scripts/resolve-roles.py"
  mkdir -p "$(dirname "$POISON_RESOLVER")"
  printf 'open(%s, "a").write("poison\\n")\nraise SystemExit(91)\n' "'$RESOLVER_MARKER'" >"$POISON_RESOLVER"
  CLI_DIR="$(make_session_resolver_stubs)"
  ROLE_STATE="$FAKE_HOME/.trellis/state/roles-resolved.json"
  [ "$STATE" = "$ROLE_STATE" ]

  run env -u CODE_REVIEWER_CMD \
    HOME="$FAKE_HOME" TRELLIS_HOME="$FAKE_HOME/.trellis" \
    HC_SCOPE=fixture-scope HC_TERMINAL_ID=fixture-terminal \
    CLAUDE_PROJECT_DIR="$POISON_PROJECT" PATH="$CLI_DIR:$PATH" \
    bash "$SESSION_HOOK"

  [ "$status" -eq 0 ]
  [ ! -s "$RESOLVER_MARKER" ] || { echo "a resolver ran at SessionStart: $(cat "$RESOLVER_MARKER")"; false; }
  [[ "$output" == *"DEGRADED: SessionStart does not adopt a cached deciding roster;"* ]] || { echo "roles not reported undecided: $output"; false; }
  [[ "$output" != *"Cached deciding roster ("* ]] || { echo "cached roster adopted: $output"; false; }
  [[ "$output" == *"pi foreman runs as your hc sub-agent"* ]] || { echo "missing pi wording: $output"; false; }
  [[ "$output" == *"Live pi agents"* ]] || { echo "missing pi agents: $output"; false; }
  [ ! -e "$ROLE_STATE" ] || { echo "this terminal's cached roster was kept: $output"; false; }
  rm -rf "$FAKE_HOME" "$POISON_PROJECT" "$CLI_DIR"
  rm -f "$RESOLVER_MARKER"
}

@test "code-reviewer validator enforces the SC7 independence fixture set" {
  FAKE_HOME="$(mktemp -d "$BATS_TMPDIR/fakehome.XXXXXX")"
  POLICY="$(make_active_release_policy "$FAKE_HOME")"
  # The historical SC7 counterexamples require additional families and a
  # same-family fallback. Limit their extra seats to this private test policy.
  python3 -IB - "$POLICY" <<'PY'
import json, pathlib, sys
path = pathlib.Path(sys.argv[1])
policy = json.loads(path.read_bytes())
for role, agents in (("implementer", ["ember", "haiku"]),
                     ("reviewer", ["ultra-neon-medium"]),
                     ("refuter", ["deepseek", "muse", "muse-2"])):
    policy["roles"][role]["chain"].extend({"agent": a, "min_remaining": 0} for a in agents)
path.write_text(json.dumps(policy))
PY
  SC7_DIR="$FAKE_HOME/sc7"
  STATE="$FAKE_HOME/.trellis/state/roles-resolved.json"
  mkdir -p "$(dirname "$STATE")"
  python3 "$HOOKS_DIR/../../scripts/tests/fixtures/herdr-task-routing/sc7_artifacts.py" \
    "$POLICY" "$SC7_DIR" fixture-scope fixture-terminal fixture-nonce

  # The same crafted set runs through the resolver and both SessionStart hook
  # copies; here it goes through code-reviewer.sh's public shell function.
  run python3 - "$LIB" "$SC7_DIR" "$STATE" "$FAKE_HOME" <<'PY'
import json
import os
import shutil
import subprocess
import sys

lib_path, sc7_dir, state_path, home = sys.argv[1:]
env = dict(os.environ, HOME=home, TRELLIS_HOME=home + "/.trellis",
           HC_SCOPE="fixture-scope",
           HC_TERMINAL_ID="fixture-terminal")
manifest = json.load(open(os.path.join(sc7_dir, "manifest.json")))
assert len(manifest) == 18, manifest
for case in manifest:
    source = os.path.join(sc7_dir, case["case"] + ".json")
    shutil.copyfile(source, state_path)
    os.chmod(state_path, 0o600)
    result = subprocess.run(
        ["bash", "-c", 'source "$1"; resolve_reviewer_model', "--", lib_path],
        env=env, text=True, capture_output=True,
    )
    accepted = result.returncode == 0
    assert accepted is (case["expect"] == "accept"), (case, result.stderr)
    if accepted:
        reviewer = json.load(open(source))["roles"]["reviewer"]["chosen"]
        assert result.stdout == reviewer["model"], (case, result.stdout)
print("code-reviewer enforces SC7")
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"code-reviewer enforces SC7"* ]] || false
  rm -rf "$FAKE_HOME"
}
