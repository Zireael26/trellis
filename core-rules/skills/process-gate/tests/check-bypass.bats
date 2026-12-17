#!/usr/bin/env bats
# Tests for check-bypass.sh — commit trailers, persistent git bypasses,
# and native hook registration.
#
# Approach: each test stands up a fresh fixture git repo (single empty commit
# on `main`) and adds only the config knob or harness surface under test.
# Other sections stay silent, so the exit code isolates the intended check.
#
# Exit codes follow pg_exit_code: 0=pass, 1=fail, 2=warn.
#   §3a (core.hooksPath disabled) -> fail (exit 1)
#   §3b (commit.gpgsign=false)    -> no finding (exit 0; removed)

setup() {
  # Owner records and replacements must preserve attach's private-file contract.
  umask 077
  SCRIPT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)/scripts/check-bypass.sh"
  # Interpreter under test. macOS hosts run these hooks under /bin/bash 3.2, so
  # default there rather than to whichever bash PATH resolves first (homebrew
  # 5.x on a dev box would let a 3.2-incompatible edit ship green). Override
  # with BASH_BIN=/path/to/bash to exercise another build.
  BASH_BIN="${BASH_BIN:-/bin/bash}"
  [ -x "$BASH_BIN" ] || BASH_BIN="bash"
  GLOBAL_CONFIG="$(mktemp "$BATS_TEST_TMPDIR/check-bypass-global.XXXXXX")"
  cat > "$GLOBAL_CONFIG" <<'EOF'
[user]
  email = test@example.com
  name = test
EOF
  export GIT_CONFIG_GLOBAL="$GLOBAL_CONFIG"
  export GIT_CONFIG_NOSYSTEM=1
  PROJECT_DIR="$(mktemp -d "$BATS_TEST_TMPDIR/check-bypass-project.XXXXXX")"
  (
    cd "$PROJECT_DIR" || exit 1
    git init -q -b main
    git -c commit.gpgsign=false commit --allow-empty -q -m "init"
  )
  export CLAUDE_PROJECT_DIR="$PROJECT_DIR"
  export TRELLIS_HOME="$BATS_TEST_TMPDIR/trellis-home"
  mkdir -p "$TRELLIS_HOME"
  unset CODEX_PROJECT_DIR
}

teardown() {
  if [ -n "${PROJECT_DIR:-}" ] && [ -d "$PROJECT_DIR" ]; then
    rm -rf "$PROJECT_DIR"
  fi
}

# Run check-bypass.sh against the fixture from inside it (so the default
# range resolves to `main..HEAD`, which is empty on a single-commit repo).
# The script is invoked through $BASH_BIN explicitly: letting its shebang
# resolve would hand execution back to `env bash` and skip the 3.2 check.
run_check() {
  run "$BASH_BIN" -c "cd '$PROJECT_DIR' && '$BASH_BIN' '$SCRIPT'"
}

# Add an empty commit carrying the given body, then run check-bypass.sh over
# just that commit (HEAD~1..HEAD) so commit-trailer detection is isolated.
commit_body_and_check() {
  local body="$1"
  (
    cd "$PROJECT_DIR" || exit 1
    git -c commit.gpgsign=false commit --allow-empty -q -m "chore: trailer test" -m "$body"
  )
  run "$BASH_BIN" -c "cd '$PROJECT_DIR' && '$BASH_BIN' '$SCRIPT' --range=HEAD~1..HEAD"
}

# --- §3a: core.hooksPath active-disable ---

@test "§3a: core.hooksPath=/dev/null -> fail with finding" {
  git -C "$PROJECT_DIR" config core.hooksPath /dev/null
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"core.hooksPath"* ]] || { echo "$output"; false; }
  [[ "$output" == *"actively set to disable hooks"* ]] || { echo "$output"; false; }
  [[ "$output" == *"/dev/null"* ]] || false
}

@test "§3a: core.hooksPath unset -> no finding from this check (exit 0)" {
  # Sanity: ensure key is not set in the fixture. `if`, not a leading `!`: a
  # negated command never trips `set -e`, so the bare form was inert and a
  # fixture that DID carry the key would have sailed past it.
  if git -C "$PROJECT_DIR" config --get core.hooksPath; then
    echo "fixture precondition violated: core.hooksPath is set"; false
  fi
  run_check
  [ "$status" -eq 0 ]
  [[ "$output" != *"actively set to disable hooks"* ]] || false
}

@test "§3a: core.hooksPath=/custom/path -> no finding (legitimate override)" {
  git -C "$PROJECT_DIR" config core.hooksPath /custom/path
  run_check
  [ "$status" -eq 0 ]
  [[ "$output" != *"actively set to disable hooks"* ]] || false
}

# --- §3b: commit.gpgsign=false warning removed -----------------------------

@test "§3b: commit.gpgsign=false -> no finding (exit 0)" {
  git -C "$PROJECT_DIR" config commit.gpgsign false
  run_check
  [ "$status" -eq 0 ]
  [[ "$output" != *"commit.gpgsign"* ]] || { echo "$output"; false; }
  [[ "$output" != *"actively disabled via persistent config"* ]] || false
}

@test "§3b: commit.gpgsign=true -> no finding (exit 0)" {
  git -C "$PROJECT_DIR" config commit.gpgsign true
  run_check
  [ "$status" -eq 0 ]
  [[ "$output" != *"actively disabled via persistent config"* ]] || false
}

@test "§3b: commit.gpgsign unset -> no finding (exit 0)" {
  if git -C "$PROJECT_DIR" config --get commit.gpgsign; then
    echo "fixture precondition violated: commit.gpgsign is set"; false
  fi
  run_check
  [ "$status" -eq 0 ]
  [[ "$output" != *"actively disabled via persistent config"* ]] || false
}

# --- §1a: PROCESS_GATE_SKIP=1 commit-trailer detection ---

@test "§1a: PROCESS_GATE_SKIP=1 trailer in range -> warn (exit 2) with finding" {
  commit_body_and_check "PROCESS_GATE_SKIP=1"
  [ "$status" -eq 2 ]
  [[ "$output" == *"PROCESS_GATE_SKIP=1"* ]] || { echo "$output"; false; }
  [[ "$output" == *"must be justified"* ]] || false
}

@test "§1a: no PROCESS_GATE_SKIP trailer -> no finding from this check (exit 0)" {
  commit_body_and_check "ordinary body with no override trailers"
  [ "$status" -eq 0 ]
  [[ "$output" != *"PROCESS_GATE_SKIP=1 found"* ]] || false
}

@test "§1 baseline: TRELLIS_ALLOW_MAIN_PUSH=1 trailer in range -> warn (exit 2)" {
  commit_body_and_check "TRELLIS_ALLOW_MAIN_PUSH=1"
  [ "$status" -eq 2 ]
  [[ "$output" == *"TRELLIS_ALLOW_MAIN_PUSH=1"* ]] || false
}

# --- §4: hooks registration across both settings files ---
#
# Portable attachment registers hooks in the machine-local settings.local.json
# and leaves the tracked settings.json free of them, so either file satisfies
# the check.

# Write a settings file into the fixture's .claude/ dir.
write_settings() {
  mkdir -p "$PROJECT_DIR/.claude"
  cat > "$PROJECT_DIR/.claude/$1" <<EOF
$2
EOF
}

# Owner records encode harnesses through artifacts/pre_existing, not a top-level
# harnesses key. Use the same canonical identity inputs as local-registry.sh;
# the fixture home is exported by setup, never the operator's ~/.trellis.
write_attachment_owner() {
  local root common checkout_id worktree_id payload
  root="$(cd "$PROJECT_DIR" && pwd -P)"
  payload="${PI_PAYLOAD:-$BATS_TEST_TMPDIR/fixture-payload}"
  mkdir -p "$payload" "$PROJECT_DIR/.trellis"
  payload="$(cd "$payload" && pwd -P)"
  if [ ! -e "$PROJECT_DIR/.trellis/runtime" ] && [ ! -L "$PROJECT_DIR/.trellis/runtime" ]; then
    ln -s "$payload" "$PROJECT_DIR/.trellis/runtime"
  fi
  common="$(git -C "$root" rev-parse --git-common-dir)"
  case "$common" in /*) ;; *) common="$root/$common" ;; esac
  common="$(cd "$common" && pwd -P)"
  checkout_id="$(python3 -I -c 'import hashlib,sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest())' "$common")"
  worktree_id="$(python3 -I -c 'import hashlib,sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest())' "$root")"
  OWNER_PATH="$TRELLIS_HOME/state/attachments/$checkout_id/$worktree_id.json"
  mkdir -p "$(dirname "$OWNER_PATH")"
  jq -n --arg root "$root" --arg checkout "$checkout_id" --arg worktree "$worktree_id" \
    --arg payload "$payload" --args '
    (if ($ARGS.positional | index("antigravity")) != null then {schema_version:2,harnesses:$ARGS.positional} else {schema_version:1} end) +
    {status:"committed",worktree_root:$root,
     checkout_id:$checkout,worktree_id:$worktree,pre_existing:[],
     artifacts:([{path:".trellis/runtime",kind:"symlink",target:$payload}] +
       [$ARGS.positional[] |
         if . == "pi" then
           {kind:"symlink",path:".pi/extensions/trellis.ts",target:"../../.trellis/runtime/core-rules/pi/extensions/trellis.ts"},
           {kind:"symlink",path:".pi/hooks/dispatch.sh",target:"../../.trellis/runtime/core-rules/pi/hooks/dispatch.sh"}
         elif . == "claude" then {kind:"file",path:".claude/settings.local.json"}
         elif . == "codex" then {kind:"file",path:".codex/hooks.json"}
         elif . == "antigravity" then
           {kind:"file",path:".agents/hooks.json"},
           {kind:"symlink",path:".agents/AGENTS.md",target:"../.trellis/runtime/core-rules/AGENTS.md"}
         else error("unsupported fixture harness") end])}
  ' "$@" > "$OWNER_PATH"
  record_hook_expectations
  chmod 600 "$OWNER_PATH"
}

# Record the attach-time hook baseline before tampering. The real owner records
# file SHA-256 and explicit-json renders with owned event values; fixture paths
# that do not exist yet have no baseline and must never authenticate commands.
record_hook_expectations() {
  python3 -I -c '
import base64, hashlib, json, os, sys
owner_path, root = sys.argv[1:]
with open(owner_path) as source:
    owner = json.load(source)
owner["renders"] = []
paths = [entry["path"] for entry in owner["artifacts"] if entry["kind"] == "file"]
if any(path.startswith(".claude/") for path in paths) and os.path.isfile(os.path.join(root, ".claude/settings.json")):
    with open(os.path.join(root, ".claude/settings.json")) as source:
        if "hooks" in json.load(source):
            paths.append(".claude/settings.json")
for path in paths:
    absolute = os.path.join(root, path)
    if not os.path.isfile(absolute):
        continue
    with open(absolute, "rb") as source:
        content = source.read()
    digest = hashlib.sha256(content).hexdigest()
    matches = [entry for entry in owner["artifacts"] if entry["path"] == path]
    if not matches:
        owner["artifacts"].append({"path":path, "kind":"file", "sha256":digest})
    else:
        matches[0]["sha256"] = digest
    settings = json.loads(content)
    root_key = "trellis" if path == ".agents/hooks.json" else "hooks"
    owner["renders"].append({"path":path, "merge":"explicit-json", "after_sha256":digest,
        "after_base64":base64.b64encode(content).decode(),
        "owned_keys":[{"path":[root_key, event], "value":groups} for event, groups in settings.get(root_key, {}).items()]})
with open(owner_path, "w") as destination:
    json.dump(owner, destination)
' "$OWNER_PATH" "$PROJECT_DIR"
}

@test "§4: hooks only in settings.local.json (attachment layout) -> pass (exit 0)" {
  write_settings settings.json '{ "permissions": { "allow": [] } }'
  write_settings settings.local.json '{
  "hooks": {
    "PreToolUse": [{ "matcher": "Edit", "hooks": [{ "type": "command", "command": "reread-guard" }] }]
  }
}'
  run_check
  [ "$status" -eq 0 ]
  [[ "$output" != *"Tier 1+2 hooks not registered"* ]] || { echo "$output"; false; }
}

@test "§4: hooks in neither settings file -> fail naming both (exit 1)" {
  write_settings settings.json '{ "permissions": { "allow": [] } }'
  write_settings settings.local.json '{ "permissions": { "deny": [] } }'
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"Tier 1+2 hooks not registered"* ]] || { echo "$output"; false; }
  [[ "$output" == *".claude/settings.json"* ]] || false
  [[ "$output" == *".claude/settings.local.json"* ]] || false
}

@test "§4: hooks in settings.json (legacy layout) -> pass (exit 0)" {
  write_settings settings.json '{
  "hooks": {
    "Stop": [{ "matcher": "", "hooks": [{ "type": "command", "command": "fixture-stop-hook" }] }]
  }
}'
  run_check
  [ "$status" -eq 0 ]
  [[ "$output" != *"Tier 1+2 hooks not registered"* ]] || { echo "$output"; false; }
}

@test "§4: empty hooks block in both -> fail (no registered event)" {
  write_settings settings.json '{ "hooks": {} }'
  write_settings settings.local.json '{ "hooks": {} }'
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"Tier 1+2 hooks not registered"* ]] || { echo "$output"; false; }
}

# The tampering shape the gate exists for: keep the event keys, strip the hook
# entries. An event key alone is not a registration.
@test "§4: event keys with no hook entries -> fail (exit 1)" {
  write_settings settings.json '{ "hooks": { "PreToolUse": [] } }'
  write_settings settings.local.json '{ "hooks": { "Stop": [], "PreToolUse": [] } }'
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"Tier 1+2 hooks not registered"* ]] || { echo "$output"; false; }
}

@test "§4: junk empty-name event key -> fail (exit 1)" {
  write_settings settings.json '{ "hooks": { "": [{ "hooks": [{ "type": "command", "command": "true" }] }] } }'
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"Tier 1+2 hooks not registered"* ]] || { echo "$output"; false; }
}

@test "§4: no settings file in an unattached project -> no finding (exit 0)" {
  [ ! -e "$PROJECT_DIR/.claude" ]
  [ ! -e "$PROJECT_DIR/.trellis.json" ]
  run_check
  [ "$status" -eq 0 ]
  [[ "$output" != *"Tier 1+2 hooks not registered"* ]] || false
}

# Deleting the settings pair fails when this worktree's owner declares Claude.
@test "§4: attached project with no settings file at all -> fail (exit 1)" {
  printf '{"schema_version":1,"project_id":"fixture"}\n' > "$PROJECT_DIR/.trellis.json"
  write_attachment_owner claude
  [ ! -e "$PROJECT_DIR/.claude" ]
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"Tier 1+2 hooks not registered"* ]] || { echo "$output"; false; }
  [[ "$output" == *"neither file exists"* ]] || false
}

# --- §4: Codex registration and per-harness tampering ---

write_codex_hooks() {
  mkdir -p "$PROJECT_DIR/.codex"
  printf '%s\n' "$1" > "$PROJECT_DIR/.codex/hooks.json"
}

# Use the attach template with its contextual markers resolved. This preserves
# the actual event/group/command shape without invoking attach or any hook.
registered_codex_fixture() {
  printf '{"schema_version":1,"project_id":"fixture"}\n' > "$PROJECT_DIR/.trellis.json"
  mkdir -p "$PROJECT_DIR/.codex/hooks"
  jq -S --arg home "'/fixture/home'" --arg trellis_home "'/fixture/trellis'" \
    --arg launcher "'/fixture/user-home/.local/bin/trellis'" '
    (.hooks.SessionStart[0].hooks[].command) |= (
      split("__TRELLIS_USER_HOME__") | join($home)
      | split("__TRELLIS_HOME__") | join($trellis_home)
      | split("__TRELLIS_LAUNCHER__") | join($launcher))
  ' "$(dirname "$SCRIPT")/../../../templates/codex-hooks.local.json" > "$PROJECT_DIR/.codex/hooks.json"
  write_attachment_owner codex
  run_check
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "§4: codex-only rendered hooks.json -> pass (exit 0)" {
  registered_codex_fixture
  [ ! -e "$PROJECT_DIR/.claude" ]
  [[ "$output" != *"Tier 1+2 hooks not registered"* ]] || false
}

@test "§4: codex-only empty hooks.json -> fail (exit 1)" {
  registered_codex_fixture
  write_codex_hooks '{ "hooks": {} }'
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *".codex/hooks.json: no \"hooks\" event with a command entry"* ]] || false
}

@test "§4: codex-only event keys stripped of command entries -> fail (exit 1)" {
  registered_codex_fixture
  write_codex_hooks '{ "hooks": { "PreToolUse": [], "Stop": [] } }'
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *".codex/hooks.json: no \"hooks\" event with a command entry"* ]] || false
}

@test "§4: codex-only event groups stripped of command entries -> fail (exit 1)" {
  registered_codex_fixture
  write_codex_hooks '{ "hooks": { "PreToolUse": [{ "matcher": "Bash", "hooks": [] }] } }'
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *".codex/hooks.json: no \"hooks\" event with a command entry"* ]] || false
}

@test "§4: codex-only empty or missing command string -> fail (exit 1)" {
  registered_codex_fixture
  for entry in '{"type":"command"}' '{"type":"command","command":""}' '{"type":"command","command":"   "}'; do
    write_codex_hooks "{\"hooks\":{\"Stop\":[{\"hooks\":[$entry]}]}}"
    run_check
    [ "$status" -eq 1 ]
    [[ "$output" == *".codex/hooks.json: no \"hooks\" event with a command entry"* ]] || false
  done
}

@test "§4: codex-only unrelated command cannot mask stripped hooks -> fail (exit 1)" {
  registered_codex_fixture
  write_codex_hooks '{ "hooks": { "Stop": [] }, "project": { "type": "command", "command": "unrelated" } }'
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *".codex/hooks.json: no \"hooks\" event with a command entry"* ]] || false
}

@test "§4: codex-only invalid hook shapes or malformed JSON -> fail (exit 1)" {
  registered_codex_fixture
  for json in '{"hooks":[]}' '{"hooks":null}' '{"hooks":false}' '{"hooks":'; do
    write_codex_hooks "$json"
    run_check
    [ "$status" -eq 1 ]
    [[ "$output" == *".codex/hooks.json: no \"hooks\" event with a command entry"* ]] || false
  done
}

@test "§4: codex-only hooks.json deleted with hook directory remaining -> fail (exit 1)" {
  registered_codex_fixture
  rm "$PROJECT_DIR/.codex/hooks.json"
  [ ! -e "$PROJECT_DIR/.claude" ]
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *".codex/hooks.json: file missing"* ]] || false
}

@test "§4: codex-only entire hook surface deleted but tracked -> fail (exit 1)" {
  registered_codex_fixture
  git -C "$PROJECT_DIR" add .codex/hooks.json
  rm -rf "$PROJECT_DIR/.codex"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *".codex/hooks.json: file missing"* ]] || false
}

@test "§4: staged deletion of committed Codex registration -> fail (exit 1)" {
  registered_codex_fixture
  git -C "$PROJECT_DIR" add .codex/hooks.json
  git -C "$PROJECT_DIR" -c commit.gpgsign=false commit -q -m "fixture: Codex registration"
  git -C "$PROJECT_DIR" rm -q .codex/hooks.json
  rm -rf "$PROJECT_DIR/.codex"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *".codex/hooks.json: file missing"* ]] || false
}

@test "§4: Codex owner ignores stray Claude skills and unowned Pi files -> pass (exit 0)" {
  registered_codex_fixture
  mkdir -p "$PROJECT_DIR/.claude/skills/process-gate" "$PROJECT_DIR/.pi/hooks" "$PROJECT_DIR/.pi/extensions"
  ln -s "$(dirname "$SCRIPT")/../../../pi/extensions/trellis.ts" "$PROJECT_DIR/.pi/extensions/trellis.ts"
  printf '%s\n' '# --- Trellis local attachment exclude block ---' \
    '/.claude/skills/process-gate' '/.codex/hooks.json' '/.pi/extensions/trellis.ts' \
    '# --- end Trellis local attachment exclude block ---' >> "$PROJECT_DIR/.git/info/exclude"
  run_check
  [ "$status" -eq 0 ]
  [[ "$output" != *"Tier 1+2 hooks not registered"* ]] || false
}

@test "§4: no hooks in any harness declared by the owner -> fail (exit 1)" {
  registered_codex_fixture
  write_attachment_owner claude codex
  rm -rf "$PROJECT_DIR/.codex"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *".claude/settings.json / .claude/settings.local.json: neither file exists"* ]] || false
  [[ "$output" == *".codex/hooks.json: file missing"* ]] || false
}

@test "§4: empty Claude settings cannot be masked by registered Codex hooks -> fail (exit 1)" {
  registered_codex_fixture
  for settings in settings.json settings.local.json; do
    write_settings "$settings" '{ "hooks": {} }'
    run_check
    [ "$status" -eq 1 ]
    [[ "$output" == *".claude/settings.json / .claude/settings.local.json: no \"hooks\" event with a command entry"* ]] || false
    rm "$PROJECT_DIR/.claude/$settings"
  done
}

@test "§4: empty Codex hooks cannot be masked by registered Claude hooks -> fail (exit 1)" {
  registered_codex_fixture
  write_settings settings.json '{ "hooks": { "Stop": [{ "hooks": [{ "type": "command", "command": "fixture-stop-hook" }] }] } }'
  run_check
  [ "$status" -eq 0 ]
  write_codex_hooks '{ "hooks": {} }'
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *".codex/hooks.json: no \"hooks\" event with a command entry"* ]] || false
}

@test "§4: deleted tracked Claude settings cannot be masked by Codex hooks -> fail (exit 1)" {
  registered_codex_fixture
  write_settings settings.json '{ "hooks": { "Stop": [{ "hooks": [{ "type": "command", "command": "fixture-stop-hook" }] }] } }'
  write_attachment_owner claude codex
  git -C "$PROJECT_DIR" add .claude/settings.json
  run_check
  [ "$status" -eq 0 ]
  rm "$PROJECT_DIR/.claude/settings.json"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *".claude/settings.json / .claude/settings.local.json: neither file exists"* ]] || false
}

@test "§4: ignored Claude registration in owner cannot be deleted behind Codex -> fail (exit 1)" {
  registered_codex_fixture
  write_settings settings.local.json '{ "hooks": { "Stop": [{ "hooks": [{ "type": "command", "command": "fixture-stop-hook" }] }] } }'
  write_attachment_owner claude codex
  printf '%s\n' '# --- Trellis local attachment exclude block ---' \
    '/.claude/settings.local.json' '/.codex/hooks.json' \
    '# --- end Trellis local attachment exclude block ---' >> "$PROJECT_DIR/.git/info/exclude"
  run_check
  [ "$status" -eq 0 ]
  rm -rf "$PROJECT_DIR/.claude"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *".claude/settings.json / .claude/settings.local.json: neither file exists"* ]] || false
}

@test "§4: ignored Codex registration declared by attach cannot be deleted behind Claude -> fail (exit 1)" {
  registered_codex_fixture
  write_settings settings.json '{ "hooks": { "Stop": [{ "hooks": [{ "type": "command", "command": "fixture-stop-hook" }] }] } }'
  printf '%s\n' '# --- Trellis local attachment exclude block ---' \
    '/.codex/hooks.json' '# --- end Trellis local attachment exclude block ---' >> "$PROJECT_DIR/.git/info/exclude"
  run_check
  [ "$status" -eq 0 ]
  rm -rf "$PROJECT_DIR/.codex"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *".codex/hooks.json: file missing"* ]] || false
}

# --- §4: local ownership versus manifest-only clones ---

@test "§4: owner-declared Claude with local settings hooks -> pass (exit 0)" {
  write_settings settings.json '{ "permissions": { "allow": [] } }'
  write_settings settings.local.json '{ "hooks": { "Stop": [{ "hooks": [{ "type": "command", "command": "fixture-stop-hook" }] }] } }'
  write_attachment_owner claude
  run_check
  [ "$status" -eq 0 ]
  [[ "$output" != *"not attached"* ]] || false
}

@test "§4: manifest-only checkout before attachment -> warn not attached (exit 2)" {
  printf '{"schema_version":1,"project_id":"fixture"}\n' > "$PROJECT_DIR/.trellis.json"
  run_check
  [ "$status" -eq 2 ]
  [[ "$output" == *"not attached in this checkout"* ]] || false
  [[ "$output" != *"Tier 1+2 hooks not registered"* ]] || false
}

@test "§4: tracked hook files and managed excludes do not attach a raw clone -> warn (exit 2)" {
  registered_codex_fixture
  rm "$OWNER_PATH" "$PROJECT_DIR/.trellis/runtime"
  git -C "$PROJECT_DIR" add .codex/hooks.json
  printf '%s\n' '# --- Trellis local attachment exclude block ---' \
    '/.codex/hooks.json' '# --- end Trellis local attachment exclude block ---' >> "$PROJECT_DIR/.git/info/exclude"
  run_check
  [ "$status" -eq 2 ]
  [[ "$output" == *"not attached in this checkout"* ]] || false
}

@test "§4: no manifest or local owner preserves legacy unattached behavior -> pass (exit 0)" {
  write_codex_hooks '{ "hooks": {} }'
  run_check
  [ "$status" -eq 0 ]
  [[ "$output" != *"not attached"* ]] || false
}

@test "§4: owner without a manifest still requires its Codex hooks -> pass then fail" {
  registered_codex_fixture
  rm "$PROJECT_DIR/.trellis.json"
  run_check
  [ "$status" -eq 0 ]
  rm "$PROJECT_DIR/.codex/hooks.json"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *".codex/hooks.json: file missing"* ]] || false
}

@test "§4: runtime anchor without an owner fails closed instead of warning (exit 1)" {
  printf '{"schema_version":1,"project_id":"fixture"}\n' > "$PROJECT_DIR/.trellis.json"
  run_check
  [ "$status" -eq 2 ]
  mkdir -p "$PROJECT_DIR/.trellis"
  ln -s "$BATS_TEST_TMPDIR/missing-runtime" "$PROJECT_DIR/.trellis/runtime"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"owner record unavailable or invalid"* ]] || false
}

@test "§4: malformed owner cannot downgrade attachment to a warning (exit 1)" {
  registered_codex_fixture
  printf '{"schema_version":' > "$OWNER_PATH"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"owner record unavailable or invalid"* ]] || false
}

@test "§4: wrong-root owner is rejected rather than borrowing its harness set (exit 1)" {
  registered_codex_fixture
  jq '.worktree_root = "/different/checkout"' "$OWNER_PATH" > "$OWNER_PATH.tmp"
  mv "$OWNER_PATH.tmp" "$OWNER_PATH"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"owner record unavailable or invalid"* ]] || false
}

@test "§4: sibling worktree does not inherit this worktree's owner -> warn (exit 2)" {
  registered_codex_fixture
  original_root="$PROJECT_DIR"
  sibling="$BATS_TEST_TMPDIR/sibling-worktree"
  git -C "$PROJECT_DIR" worktree add -q --detach "$sibling" HEAD
  PROJECT_DIR="$sibling"
  export CLAUDE_PROJECT_DIR="$PROJECT_DIR"
  printf '{"schema_version":1,"project_id":"fixture"}\n' > "$PROJECT_DIR/.trellis.json"
  run_check
  PROJECT_DIR="$original_root"
  [ "$status" -eq 2 ]
  [[ "$output" == *"not attached in this checkout"* ]] || false
}

@test "§4: unset TRELLIS_HOME reads owner from HOME/.trellis -> pass (exit 0)" {
  registered_codex_fixture
  export HOME="$BATS_TEST_TMPDIR/default-home"
  export TRELLIS_HOME="$HOME/.trellis"
  write_attachment_owner codex
  unset TRELLIS_HOME
  run_check
  [ "$status" -eq 0 ]
  [[ "$output" != *"not attached"* ]] || false
}

@test "§4: deferred Claude without a recorded baseline cannot authenticate arbitrary hooks" {
  registered_codex_fixture
  jq '.pre_existing = [{path:".claude/settings.local.json",kind:"file",reason:"project-authored-render",target:null}]' \
    "$OWNER_PATH" > "$OWNER_PATH.tmp"
  mv "$OWNER_PATH.tmp" "$OWNER_PATH"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *".claude/settings.json / .claude/settings.local.json: neither file exists"* ]] || false
  write_settings settings.local.json '{ "hooks": { "Stop": [{ "hooks": [{ "type": "command", "command": "fixture-stop-hook" }] }] } }'
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"Tier 1+2 hooks not registered"* ]] || false
}

@test "§4: legacy shared-agent owner without Pi still requires Codex hooks" {
  registered_codex_fixture
  jq '(.artifacts[] | select(.path == ".codex/hooks.json") | .path) = "AGENTS.md"' \
    "$OWNER_PATH" > "$OWNER_PATH.tmp"
  mv "$OWNER_PATH.tmp" "$OWNER_PATH"
  run_check
  [ "$status" -eq 0 ]
  rm "$PROJECT_DIR/.codex/hooks.json"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *".codex/hooks.json: file missing"* ]] || false
}

@test "§4: symlink alias of worktree root resolves to its canonical owner -> pass (exit 0)" {
  registered_codex_fixture
  alias_root="$BATS_TEST_TMPDIR/project-alias"
  ln -s "$PROJECT_DIR" "$alias_root"
  export CLAUDE_PROJECT_DIR="$alias_root"
  run_check
  [ "$status" -eq 0 ]
  [[ "$output" != *"not attached"* ]] || false
}

@test "§4: manifest-only warning cannot mask empty Claude settings -> fail (exit 1)" {
  printf '{"schema_version":1,"project_id":"fixture"}\n' > "$PROJECT_DIR/.trellis.json"
  write_settings settings.json '{ "hooks": {} }'
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"not attached in this checkout"* ]] || false
  [[ "$output" == *"Tier 1+2 hooks not registered"* ]] || false
}

# --- §4: Pi native artifacts, pinned to the local owner ---

registered_pi_fixture() {
  local source
  source="$(dirname "$SCRIPT")/../../../pi"
  PI_PAYLOAD="$BATS_TEST_TMPDIR/pi-payload"
  mkdir -p "$PI_PAYLOAD/core-rules/pi/extensions" "$PI_PAYLOAD/core-rules/pi/hooks" \
    "$PROJECT_DIR/.trellis" "$PROJECT_DIR/.pi/extensions" "$PROJECT_DIR/.pi/hooks"
  cp "$source/extensions/trellis.ts" "$PI_PAYLOAD/core-rules/pi/extensions/trellis.ts"
  cp "$source/hooks/dispatch.sh" "$PI_PAYLOAD/core-rules/pi/hooks/dispatch.sh"
  mkdir -p "$PI_PAYLOAD/core-rules/hooks/rules"
  cp "$source/../hooks/rules/"{destructive,reread}.json "$PI_PAYLOAD/core-rules/hooks/rules/"
  jq -n --argjson single "${PI_SINGLE_ENTRY:-false}" '{schema_version:2,harnesses:{pi:{links:
    ([{source:"core-rules/pi/extensions/trellis.ts",destination:".pi/extensions/trellis.ts"}] +
      if $single then [] else [{source:"core-rules/pi/hooks/dispatch.sh",destination:".pi/hooks/dispatch.sh"}] end),render:[]}}}' \
    > "$PI_PAYLOAD/core-rules/inheritance-manifest.json"
  # Symlink owners pin targets; their content baseline is the sealed release tree.
  python3 -I - "$PI_PAYLOAD" <<'PY'
import hashlib, json, pathlib, sys
payload = pathlib.Path(sys.argv[1])
tree = []
for path in payload.rglob("*"):
    if path.is_file():
        content = path.read_bytes()
        tree.append({"path":str(path.relative_to(payload)),
                     "mode":"100755" if path.stat().st_mode & 0o111 else "100644",
                     "oid":hashlib.sha1(("blob %d\0" % len(content)).encode() + content).hexdigest()})
(payload.parent / "release.json").write_text(json.dumps({"tree":tree}))
PY
  PI_PAYLOAD="$(cd "$PI_PAYLOAD" && pwd -P)"
  # A combined fixture may already have the JSON harness's runtime anchor.
  [ ! -L "$PROJECT_DIR/.trellis/runtime" ] || rm "$PROJECT_DIR/.trellis/runtime"
  ln -s "$PI_PAYLOAD" "$PROJECT_DIR/.trellis/runtime"
  ln -s '../../.trellis/runtime/core-rules/pi/extensions/trellis.ts' "$PROJECT_DIR/.pi/extensions/trellis.ts"
  ln -s '../../.trellis/runtime/core-rules/pi/hooks/dispatch.sh' "$PROJECT_DIR/.pi/hooks/dispatch.sh"
  write_attachment_owner pi "$@"
  if [ "${PI_SINGLE_ENTRY:-false}" = true ]; then
    rm "${PROJECT_DIR:?}/.pi/hooks/dispatch.sh"
    rmdir "$PROJECT_DIR/.pi/hooks"
    jq '.artifacts = ([.artifacts[] | select(.path != ".pi/hooks/dispatch.sh")] +
      [{path:".pi",kind:"parent"},{path:".pi/extensions",kind:"parent"}])' "$OWNER_PATH" > "$OWNER_PATH.tmp"
    mv "$OWNER_PATH.tmp" "$OWNER_PATH"
  fi
  jq '.artifacts += [{kind:"symlink",path:"AGENTS.md",target:".agents/rules/trellis.md"}]' \
    "$OWNER_PATH" > "$OWNER_PATH.tmp"
  mv "$OWNER_PATH.tmp" "$OWNER_PATH"
  run_check
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "T63: Pi sole manifest-linked trellis.ts with runtime rules passes without linked hooks" {
  PI_SINGLE_ENTRY=true registered_pi_fixture
  [ ! -e "$PROJECT_DIR/.pi/hooks" ]
  [ ! -e "$PI_PAYLOAD/core-rules/pi/extensions/hook-runtime.ts" ]
  [ "$(find "$PROJECT_DIR/.pi/extensions" -type l | wc -l | tr -d ' ')" -eq 1 ]
  run_check
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  if grep -qF 'not registered' <<< "$output"; then echo "$output"; false; fi
}

@test "T63: sole Pi entry cannot mask missing or changed runtime rules" {
  PI_SINGLE_ENTRY=true registered_pi_fixture
  for rule in destructive reread; do
    file="$PI_PAYLOAD/core-rules/hooks/rules/$rule.json"
    mv "$file" "$BATS_TEST_TMPDIR/rule-backup"
    run_check
    [ "$status" -eq 1 ] || { echo "$output"; false; }
    grep -qF ".trellis/runtime/core-rules/hooks/rules/$rule.json: native Pi hook artifact" <<< "$output"
    printf '{}\n' > "$file"
    run_check
    [ "$status" -eq 1 ] || { echo "$output"; false; }
    grep -qF 'payload content hash or mode mismatch' <<< "$output"
    mv "$BATS_TEST_TMPDIR/rule-backup" "$file"
  done
}

@test "T63: sole Pi extension remains required when its owner entry is removed" {
  PI_SINGLE_ENTRY=true registered_pi_fixture
  jq '.artifacts |= map(select(.path != ".pi/extensions/trellis.ts"))' "$OWNER_PATH" > "$OWNER_PATH.tmp"
  mv "$OWNER_PATH.tmp" "$OWNER_PATH"
  run_check
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  grep -qF '.pi/extensions/trellis.ts: native Pi hook artifact' <<< "$output"
}

@test "T63: pinned legacy dispatcher delivery retains its historical data contract" {
  registered_pi_fixture
  rm "${PI_PAYLOAD:?}/core-rules/hooks/rules/destructive.json" \
    "${PI_PAYLOAD:?}/core-rules/hooks/rules/reread.json"
  run_check
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "§4: Pi owner with both recorded native artifacts and no Codex JSON -> pass (exit 0)" {
  registered_pi_fixture
  [ ! -e "$PROJECT_DIR/.codex/hooks.json" ]
  [ ! -e "$PROJECT_DIR/.claude" ]
  [[ "$output" != *"not registered"* ]] || false
}

@test "§4: Pi extension missing -> fail (exit 1)" {
  registered_pi_fixture
  rm "$PROJECT_DIR/.pi/extensions/trellis.ts"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *".pi/extensions/trellis.ts: native Pi hook artifact"* ]] || false
}

@test "§4: Pi dispatcher missing -> fail (exit 1)" {
  registered_pi_fixture
  rm "$PROJECT_DIR/.pi/hooks/dispatch.sh"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *".pi/hooks/dispatch.sh: native Pi hook artifact"* ]] || false
}

@test "§4: Pi symlink artifacts replaced by regular copies -> fail (exit 1)" {
  registered_pi_fixture
  for path in .pi/extensions/trellis.ts .pi/hooks/dispatch.sh; do
    target="$(readlink "$PROJECT_DIR/$path")"
    cp "$PROJECT_DIR/$path" "$BATS_TEST_TMPDIR/pi-replacement"
    rm "$PROJECT_DIR/$path"
    cp "$BATS_TEST_TMPDIR/pi-replacement" "$PROJECT_DIR/$path"
    run_check
    [ "$status" -eq 1 ]
    [[ "$output" == *"$path: native Pi hook artifact"* ]] || false
    rm "$PROJECT_DIR/$path"
    ln -s "$target" "$PROJECT_DIR/$path"
  done
}

@test "§4: Pi artifacts emptied behind their recorded symlinks -> fail (exit 1)" {
  registered_pi_fixture
  for path in extensions/trellis.ts hooks/dispatch.sh; do
    cp "$PI_PAYLOAD/core-rules/pi/$path" "$BATS_TEST_TMPDIR/pi-backup"
    : > "$PI_PAYLOAD/core-rules/pi/$path"
    run_check
    [ "$status" -eq 1 ]
    [[ "$output" == *".pi/$path: native Pi hook artifact"* ]] || false
    cp "$BATS_TEST_TMPDIR/pi-backup" "$PI_PAYLOAD/core-rules/pi/$path"
  done
}

@test "§4: Pi owner with Codex JSON only and no native artifacts -> fail (exit 1)" {
  registered_codex_fixture
  registered_pi_fixture
  rm -rf "$PROJECT_DIR/.pi"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *".pi/extensions/trellis.ts: native Pi hook artifact"* ]] || false
  [[ "$output" == *".pi/hooks/dispatch.sh: native Pi hook artifact"* ]] || false
}

@test "§4: Pi symlink retargeted to identical content still differs from owner -> fail (exit 1)" {
  registered_pi_fixture
  cp "$PI_PAYLOAD/core-rules/pi/extensions/trellis.ts" "$BATS_TEST_TMPDIR/other-extension.ts"
  rm "$PROJECT_DIR/.pi/extensions/trellis.ts"
  ln -s "$BATS_TEST_TMPDIR/other-extension.ts" "$PROJECT_DIR/.pi/extensions/trellis.ts"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *".pi/extensions/trellis.ts: native Pi hook artifact"* ]] || false
}

@test "§4: Pi newline-suffixed link target is not the recorded target -> fail (exit 1)" {
  registered_pi_fixture
  cp "$PI_PAYLOAD/core-rules/pi/extensions/trellis.ts" "$PI_PAYLOAD/core-rules/pi/extensions/trellis.ts"$'\n'
  rm "$PROJECT_DIR/.pi/extensions/trellis.ts"
  ln -s '../../.trellis/runtime/core-rules/pi/extensions/trellis.ts'$'\n' "$PROJECT_DIR/.pi/extensions/trellis.ts"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *".pi/extensions/trellis.ts: native Pi hook artifact"* ]] || false
}

@test "§4: Pi broken symlink with unchanged recorded target -> fail (exit 1)" {
  registered_pi_fixture
  rm "$PI_PAYLOAD/core-rules/pi/hooks/dispatch.sh"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *".pi/hooks/dispatch.sh: native Pi hook artifact"* ]] || false
}

@test "§4: Pi files present but a native artifact absent from owner -> fail (exit 1)" {
  registered_pi_fixture
  jq '.artifacts |= map(select(.path != ".pi/extensions/trellis.ts"))' \
    "$OWNER_PATH" > "$OWNER_PATH.tmp"
  mv "$OWNER_PATH.tmp" "$OWNER_PATH"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *".pi/extensions/trellis.ts: native Pi hook artifact"* ]] || false
}

@test "§4: Pi regular-file artifacts use recorded content hashes, not hard-coded contents" {
  registered_pi_fixture
  for path in .pi/extensions/trellis.ts .pi/hooks/dispatch.sh; do
    cp "$PROJECT_DIR/$path" "$BATS_TEST_TMPDIR/pi-copy"
    rm "$PROJECT_DIR/$path"
    cp "$BATS_TEST_TMPDIR/pi-copy" "$PROJECT_DIR/$path"
    # Distinct but valid source bytes prove the recorded digest is authoritative.
    printf '\n\n' >> "$PROJECT_DIR/$path"
    digest="$(python3 -I -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$PROJECT_DIR/$path")"
    jq --arg path "$path" --arg digest "$digest" '
      .artifacts |= map(if .path == $path then {path:$path,kind:"file",sha256:$digest} else . end)
    ' "$OWNER_PATH" > "$OWNER_PATH.tmp"
    mv "$OWNER_PATH.tmp" "$OWNER_PATH"
  done
  run_check
  [ "$status" -eq 0 ]
  for path in .pi/extensions/trellis.ts .pi/hooks/dispatch.sh; do
    cp "$PROJECT_DIR/$path" "$BATS_TEST_TMPDIR/pi-copy"
    printf 'different file content\n' > "$PROJECT_DIR/$path"
    run_check
    [ "$status" -eq 1 ]
    [[ "$output" == *"$path: native Pi hook artifact"* ]] || false
    cp "$BATS_TEST_TMPDIR/pi-copy" "$PROJECT_DIR/$path"
  done
}

@test "§4: Pi deferred symlink entries in owner are honored and cannot be removed" {
  registered_pi_fixture
  jq '
    .pre_existing = [.artifacts[] | select(.path | startswith(".pi/")) | . + {reason:"pre-existing-symlink"}]
    | .artifacts |= map(select(.path | startswith(".pi/") | not))
  ' "$OWNER_PATH" > "$OWNER_PATH.tmp"
  mv "$OWNER_PATH.tmp" "$OWNER_PATH"
  run_check
  [ "$status" -eq 0 ]
  rm "$PROJECT_DIR/.pi/hooks/dispatch.sh"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *".pi/hooks/dispatch.sh: native Pi hook artifact"* ]] || false
}

@test "§4: Codex+Pi requires both registrations independently" {
  registered_codex_fixture
  registered_pi_fixture codex
  rm "$PROJECT_DIR/.codex/hooks.json"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *".codex/hooks.json: file missing"* ]] || false
}

@test "§4: unrelated command cannot mask stripped Claude hooks -> fail (exit 1)" {
  write_settings settings.json '{ "hooks": { "Stop": [] }, "project": { "type": "command", "command": "unrelated" } }'
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"Tier 1+2 hooks not registered"* ]] || false
}

# --- Round 1: authenticate the complete owner-recorded registration ---

registered_claude_fixture() {
  mkdir -p "$PROJECT_DIR/.claude"
  jq -S --arg home "'/fixture/home'" --arg trellis_home "'/fixture/trellis'" \
    --arg launcher "'/fixture/user-home/.local/bin/trellis'" '
    (.hooks.SessionStart[0].hooks[].command) |= (
      split("__TRELLIS_USER_HOME__") | join($home)
      | split("__TRELLIS_HOME__") | join($trellis_home)
      | split("__TRELLIS_LAUNCHER__") | join($launcher))
  ' "$(dirname "$SCRIPT")/../../../templates/claude-settings.local.json" > "$PROJECT_DIR/.claude/settings.local.json"
  write_attachment_owner claude
  run_check
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

# Change only the live file, never the recorded attachment baseline.
mutate_hook_file() {
  local relative="$1" filter="$2"
  jq "$filter" "$PROJECT_DIR/$relative" > "$PROJECT_DIR/$relative.tmp"
  mv "$PROJECT_DIR/$relative.tmp" "$PROJECT_DIR/$relative"
}

@test "R1: Codex one surviving real command cannot mask all stripped registrations" {
  registered_codex_fixture
  mutate_hook_file .codex/hooks.json '.hooks = {Stop:[{hooks:[.hooks.Stop[0].hooks[0]]}]}'
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"matching owner-recorded Trellis hooks"* ]] || false
}

@test "R1: Codex dummy event with true cannot mask stripped real events" {
  registered_codex_fixture
  write_codex_hooks '{"hooks":{"Stop":[],"PreToolUse":[],"X":[{"hooks":[{"type":"command","command":"true"}]}]}}'
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"matching owner-recorded Trellis hooks"* ]] || false
}

@test "R1: Codex command replacement in a real event fails against the recorded render" {
  registered_codex_fixture
  mutate_hook_file .codex/hooks.json '.hooks.PreToolUse[0].hooks[0].command = "true"'
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"matching owner-recorded Trellis hooks"* ]] || false
}

@test "R1: Codex missing one expected event fails despite all other commands" {
  registered_codex_fixture
  mutate_hook_file .codex/hooks.json 'del(.hooks.SessionStart)'
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"matching owner-recorded Trellis hooks"* ]] || false
}

@test "R1: Codex changed matcher fails with every recorded command still present" {
  registered_codex_fixture
  mutate_hook_file .codex/hooks.json '.hooks.PreToolUse[0].matcher = "NeverMatches"'
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"matching owner-recorded Trellis hooks"* ]] || false
}

@test "R1: hash-only owner authenticates Codex bytes and rejects command replacement" {
  registered_codex_fixture
  jq 'del(.renders)' "$OWNER_PATH" > "$OWNER_PATH.tmp"
  mv "$OWNER_PATH.tmp" "$OWNER_PATH"
  run_check
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  mutate_hook_file .codex/hooks.json '.hooks.Stop[0].hooks[0].command = "true"'
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"matching owner-recorded Trellis hooks"* ]] || false
}

@test "R1: identical Codex hooks behind a substituted file symlink fail" {
  registered_codex_fixture
  mv "$PROJECT_DIR/.codex/hooks.json" "$BATS_TEST_TMPDIR/copied-hooks.json"
  ln -s "$BATS_TEST_TMPDIR/copied-hooks.json" "$PROJECT_DIR/.codex/hooks.json"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"matching owner-recorded Trellis hooks"* ]] || false
}

@test "R1: identical Codex hooks behind a substituted parent symlink fail" {
  registered_codex_fixture
  mv "$PROJECT_DIR/.codex" "$BATS_TEST_TMPDIR/decoy-codex"
  ln -s "$BATS_TEST_TMPDIR/decoy-codex" "$PROJECT_DIR/.codex"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"matching owner-recorded Trellis hooks"* ]] || false
}

@test "R1: Claude full rendered registration passes in either settings file" {
  registered_claude_fixture
  mv "$PROJECT_DIR/.claude/settings.local.json" "$PROJECT_DIR/.claude/settings.json"
  run_check
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "R1: unrelated permission edits preserve the owner-recorded Claude hook keys" {
  registered_claude_fixture
  mutate_hook_file .claude/settings.local.json '.permissions.allow = ["Read"]'
  run_check
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "R1: Claude arbitrary valid command cannot authenticate a stripped registration" {
  registered_claude_fixture
  write_settings settings.local.json '{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"true"}]}]}}'
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"Tier 1+2 hooks not registered"* ]] || false
}

@test "R1: Claude missing expected event fails despite surviving real commands" {
  registered_claude_fixture
  mutate_hook_file .claude/settings.local.json 'del(.hooks.SessionStart)'
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"Tier 1+2 hooks not registered"* ]] || false
}

@test "R1: Claude replaced command fails despite every other real command" {
  registered_claude_fixture
  mutate_hook_file .claude/settings.local.json '.hooks.PreToolUse[0].hooks[0].command = "true"'
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"Tier 1+2 hooks not registered"* ]] || false
}

@test "R1: Claude other settings file with a dummy command cannot mask stripped owned hooks" {
  registered_claude_fixture
  write_settings settings.json '{"hooks":{"X":[{"hooks":[{"type":"command","command":"true"}]}]}}'
  mutate_hook_file .claude/settings.local.json '.hooks = {}'
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"Tier 1+2 hooks not registered"* ]] || false
}

@test "R1: every attached JSON harness fails closed when its expectation baseline is lost" {
  registered_claude_fixture
  registered_codex_fixture
  write_attachment_owner claude codex
  run_check
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  jq 'del(.renders) | .artifacts |= map(del(.sha256))' "$OWNER_PATH" > "$OWNER_PATH.tmp"
  mv "$OWNER_PATH.tmp" "$OWNER_PATH"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"Tier 1+2 hooks not registered"* ]] || false
  [[ "$output" == *"matching owner-recorded Trellis hooks"* ]] || false
}

@test "R1: full Claude hooks cannot mask a single lost owner-recorded Codex event" {
  registered_claude_fixture
  registered_codex_fixture
  write_attachment_owner claude codex
  run_check
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  mutate_hook_file .codex/hooks.json 'del(.hooks.PostToolUse)'
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"matching owner-recorded Trellis hooks"* ]] || false
}

@test "R1: deferred Claude with recorded render expectations cannot lose a command" {
  registered_claude_fixture
  jq '.pre_existing = [.artifacts[] | select(.path == ".claude/settings.local.json")
        | {path,kind:"file",target:null,reason:"project-authored-render"}]
      | .artifacts |= map(select(.path != ".claude/settings.local.json"))' \
    "$OWNER_PATH" > "$OWNER_PATH.tmp"
  mv "$OWNER_PATH.tmp" "$OWNER_PATH"
  run_check
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  mutate_hook_file .claude/settings.local.json '.hooks.Stop[0].hooks[0].command = "true"'
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"Tier 1+2 hooks not registered"* ]] || false
}

# --- Round 1: pin the runtime and resolve Pi leaves, not just readlink text ---

# A decoy with nonempty stubs and exactly the recorded leaf-link text. Pointing
# any Pi surface parent at it passed the old readlink-plus-nonempty check.
pi_decoy_fixture() {
  PI_DECOY="$BATS_TEST_TMPDIR/deep/decoy-project"
  PI_DECOY_PAYLOAD="$BATS_TEST_TMPDIR/decoy-payload"
  mkdir -p "$PI_DECOY/.pi/extensions" "$PI_DECOY/.pi/hooks" "$PI_DECOY/.trellis" \
    "$PI_DECOY_PAYLOAD/core-rules/pi/extensions" "$PI_DECOY_PAYLOAD/core-rules/pi/hooks"
  printf 'export default function () {}\n' > "$PI_DECOY_PAYLOAD/core-rules/pi/extensions/trellis.ts"
  printf '#!/bin/bash\nexit 0\n' > "$PI_DECOY_PAYLOAD/core-rules/pi/hooks/dispatch.sh"
  ln -s "$PI_DECOY_PAYLOAD" "$PI_DECOY/.trellis/runtime"
  ln -s '../../.trellis/runtime/core-rules/pi/extensions/trellis.ts' "$PI_DECOY/.pi/extensions/trellis.ts"
  ln -s '../../.trellis/runtime/core-rules/pi/hooks/dispatch.sh' "$PI_DECOY/.pi/hooks/dispatch.sh"
}

@test "R1: replaced runtime anchor cannot redirect unchanged Pi leaf links to stubs" {
  registered_pi_fixture
  pi_decoy_fixture
  rm "$PROJECT_DIR/.trellis/runtime"
  ln -s "$PI_DECOY_PAYLOAD" "$PROJECT_DIR/.trellis/runtime"
  [ -s "$PROJECT_DIR/.pi/extensions/trellis.ts" ]
  [ -s "$PROJECT_DIR/.pi/hooks/dispatch.sh" ]
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *".pi/extensions/trellis.ts: native Pi hook artifact"* ]] || false
  [[ "$output" == *".pi/hooks/dispatch.sh: native Pi hook artifact"* ]] || false
}

@test "R1: runtime anchor replaced by a nonempty directory fails its recorded kind" {
  registered_pi_fixture
  rm "$PROJECT_DIR/.trellis/runtime"
  mkdir -p "$PROJECT_DIR/.trellis/runtime"
  cp -R "$PI_PAYLOAD/core-rules" "$PROJECT_DIR/.trellis/runtime/"
  [ -s "$PROJECT_DIR/.pi/extensions/trellis.ts" ]
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *".pi/extensions/trellis.ts: native Pi hook artifact"* ]] || false
}

@test "R1: replaced pi parent cannot run decoys with unchanged recorded leaf links" {
  registered_pi_fixture
  pi_decoy_fixture
  mv "$PROJECT_DIR/.pi" "$BATS_TEST_TMPDIR/original-pi"
  ln -s "$PI_DECOY/.pi" "$PROJECT_DIR/.pi"
  for relative in extensions/trellis.ts hooks/dispatch.sh; do
    [ -s "$PROJECT_DIR/.pi/$relative" ]
    [ "$(readlink "$PROJECT_DIR/.pi/$relative")" = "../../.trellis/runtime/core-rules/pi/$relative" ]
  done
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *".pi/extensions/trellis.ts: native Pi hook artifact"* ]] || false
  [[ "$output" == *".pi/hooks/dispatch.sh: native Pi hook artifact"* ]] || false
}

@test "R1: each Pi leaf parent rejects a symlink to a decoy with the same link text" {
  registered_pi_fixture
  pi_decoy_fixture
  for relative in extensions/trellis.ts hooks/dispatch.sh; do
    parent="${relative%/*}"
    mv "$PROJECT_DIR/.pi/$parent" "$BATS_TEST_TMPDIR/original-parent"
    ln -s "$PI_DECOY/.pi/$parent" "$PROJECT_DIR/.pi/$parent"
    [ -s "$PROJECT_DIR/.pi/$relative" ]
    [ "$(readlink "$PROJECT_DIR/.pi/$relative")" = "../../.trellis/runtime/core-rules/pi/$relative" ]
    run_check
    [ "$status" -eq 1 ]
    [[ "$output" == *".pi/$relative: native Pi hook artifact"* ]] || false
    rm "$PROJECT_DIR/.pi/$parent"
    mv "$BATS_TEST_TMPDIR/original-parent" "$PROJECT_DIR/.pi/$parent"
  done
}

@test "R1: payload leaf redirection outside the recorded runtime fails despite nonempty follow" {
  registered_pi_fixture
  for relative in extensions/trellis.ts hooks/dispatch.sh; do
    mv "$PI_PAYLOAD/core-rules/pi/$relative" "$BATS_TEST_TMPDIR/external-payload-file"
    ln -s "$BATS_TEST_TMPDIR/external-payload-file" "$PI_PAYLOAD/core-rules/pi/$relative"
    [ -s "$PROJECT_DIR/.pi/$relative" ]
    run_check
    [ "$status" -eq 1 ]
    [[ "$output" == *".pi/$relative: native Pi hook artifact"* ]] || false
    rm "$PI_PAYLOAD/core-rules/pi/$relative"
    mv "$BATS_TEST_TMPDIR/external-payload-file" "$PI_PAYLOAD/core-rules/pi/$relative"
  done
}

@test "R1: payload leaf redirection to another file inside runtime also fails resolved identity" {
  registered_pi_fixture
  for relative in extensions/trellis.ts hooks/dispatch.sh; do
    mv "$PI_PAYLOAD/core-rules/pi/$relative" "$PI_PAYLOAD/other-file"
    ln -s "$PI_PAYLOAD/other-file" "$PI_PAYLOAD/core-rules/pi/$relative"
    [ -s "$PROJECT_DIR/.pi/$relative" ]
    run_check
    [ "$status" -eq 1 ]
    [[ "$output" == *".pi/$relative: native Pi hook artifact"* ]] || false
    rm "$PI_PAYLOAD/core-rules/pi/$relative"
    mv "$PI_PAYLOAD/other-file" "$PI_PAYLOAD/core-rules/pi/$relative"
  done
}

@test "R1: unchanged runtime link text cannot mask a replaced recorded payload directory" {
  registered_pi_fixture
  mv "$PI_PAYLOAD" "$BATS_TEST_TMPDIR/moved-payload"
  ln -s "$BATS_TEST_TMPDIR/moved-payload" "$PI_PAYLOAD"
  [ -s "$PROJECT_DIR/.pi/hooks/dispatch.sh" ]
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *".pi/hooks/dispatch.sh: native Pi hook artifact"* ]] || false
}

@test "R1: linked trellis surface parent cannot mask unchanged anchor and Pi leaves" {
  registered_pi_fixture
  mv "$PROJECT_DIR/.trellis" "$BATS_TEST_TMPDIR/moved-trellis"
  ln -s "$BATS_TEST_TMPDIR/moved-trellis" "$PROJECT_DIR/.trellis"
  [ -s "$PROJECT_DIR/.pi/hooks/dispatch.sh" ]
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *".pi/hooks/dispatch.sh: native Pi hook artifact"* ]] || false
}

@test "R1: Pi owner must record its runtime target rather than borrowing the live anchor" {
  registered_pi_fixture
  jq '(.artifacts[] | select(.path == ".trellis/runtime")) |= del(.target)' "$OWNER_PATH" > "$OWNER_PATH.tmp"
  mv "$OWNER_PATH.tmp" "$OWNER_PATH"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *".pi/extensions/trellis.ts: native Pi hook artifact"* ]] || false
}

# --- Round 1: git-toplevel identity and private owner reads ---

@test "R1: Claude and Codex project-dir subdirectories are refused, never not attached" {
  registered_codex_fixture
  mkdir -p "$PROJECT_DIR/subdirectory"
  rm "$PROJECT_DIR/.codex/hooks.json"
  for harness_env in CLAUDE_PROJECT_DIR CODEX_PROJECT_DIR; do
    export "$harness_env=$PROJECT_DIR/subdirectory"
    run_check
    [ "$status" -eq 1 ]
    [[ "$output" == *"project root must equal the Git worktree top level"* ]] || false
    [[ "$output" != *"not attached"* ]] || false
  done
}

@test "R1: local config redirecting project-dir is refused as not data" {
  registered_codex_fixture
  mkdir -p "$PROJECT_DIR/subdirectory" "$PROJECT_DIR/.claude/skills/process-gate-local"
  printf 'CLAUDE_PROJECT_DIR="%s/subdirectory"\n' "$PROJECT_DIR" \
    > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh"
  git -C "$PROJECT_DIR" add .claude/skills/process-gate-local/local.config.sh
  git -C "$PROJECT_DIR" -c commit.gpgsign=false commit -qm "redirecting config"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"process-gate local config is not data: .claude/skills/process-gate-local/local.config.sh:1: CLAUDE_PROJECT_DIR="* ]] || false
  [[ "$output" != *"not attached"* ]] || false
}

@test "R1: subdirectory PWD fallback canonicalizes to the real attached toplevel" {
  registered_codex_fixture
  mkdir -p "$PROJECT_DIR/subdirectory"
  unset CLAUDE_PROJECT_DIR CODEX_PROJECT_DIR
  run "$BASH_BIN" -c "cd '$PROJECT_DIR/subdirectory' && '$BASH_BIN' '$SCRIPT'"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  rm "$PROJECT_DIR/.codex/hooks.json"
  run "$BASH_BIN" -c "cd '$PROJECT_DIR/subdirectory' && '$BASH_BIN' '$SCRIPT'"
  [ "$status" -eq 1 ]
  [[ "$output" == *".codex/hooks.json: file missing"* ]] || false
  [[ "$output" != *"not attached"* ]] || false
}

@test "R1: missing HOME and TRELLIS_HOME cannot silently read phantom root attachment state" {
  registered_codex_fixture
  unset HOME TRELLIS_HOME
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"owner record unavailable or invalid"* ]] || false
  [[ "$output" != *"not attached"* ]] || false
}

@test "R1: non-private owner record fails rather than authenticating hook commands" {
  registered_codex_fixture
  chmod 644 "$OWNER_PATH"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"owner record unavailable or invalid"* ]] || false
}

@test "R1: symlinked owner record cannot authenticate even identical attachment contents" {
  registered_codex_fixture
  mv "$OWNER_PATH" "$OWNER_PATH.copy"
  ln -s "$OWNER_PATH.copy" "$OWNER_PATH"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"owner record unavailable or invalid"* ]] || false
}

# --- Round 4: managed Git hook authority survives package installs ---

managed_hooks_fixture() {
  registered_codex_fixture
  MANAGED_HOOKS="$TRELLIS_HOME/state/git-hooks/$(jq -r '.checkout_id' "$OWNER_PATH")"
  mkdir -p "$MANAGED_HOOKS" "$PROJECT_DIR/.husky/_"
  printf '{"scripts":{"prepare":"husky"}}\n' > "$PROJECT_DIR/package.json"
  jq --arg managed "$MANAGED_HOOKS" '
    .git_hooks = {enabled:true,managed_hooks_path:$managed}
  ' "$OWNER_PATH" > "$OWNER_PATH.tmp"
  mv "$OWNER_PATH.tmp" "$OWNER_PATH"
}

@test "R4: husky prepare reset fails with the exact managed restore command" {
  managed_hooks_fixture
  git -C "$PROJECT_DIR" config core.hooksPath .husky/_
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"core.hooksPath: local path does not match owner-recorded managed dispatcher"* ]] || false
  [[ "$output" == *"git config --replace-all core.hooksPath $MANAGED_HOOKS"* ]] || false
}

@test "R4: unset managed hooksPath fails even with package.json" {
  managed_hooks_fixture
  if git -C "$PROJECT_DIR" config --local --get core.hooksPath; then
    echo "fixture precondition violated: core.hooksPath is set"; false
  fi
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"core.hooksPath: local path does not match owner-recorded managed dispatcher"* ]] || false
  [[ "$output" == *"git config --replace-all core.hooksPath $MANAGED_HOOKS"* ]] || false
}

@test "R4: owner-recorded managed hooksPath requires doctor's literal path" {
  managed_hooks_fixture
  git -C "$PROJECT_DIR" config core.hooksPath "$MANAGED_HOOKS"
  run_check
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" != *"core.hooksPath:"* ]] || false
  ln -s "$MANAGED_HOOKS" "$PROJECT_DIR/.hooks-alias"
  git -C "$PROJECT_DIR" config core.hooksPath .hooks-alias
  run_check
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"restore with: git config --replace-all core.hooksPath $MANAGED_HOOKS"* ]] || false
}

@test "R4: git_hooks disabled in a truly unmanaged checkout preserves hooksPath behavior" {
  managed_hooks_fixture
  jq '.git_hooks.enabled = false' "$OWNER_PATH" > "$OWNER_PATH.tmp"
  mv "$OWNER_PATH.tmp" "$OWNER_PATH"
  rmdir "$MANAGED_HOOKS"
  for path in .husky/_ unset /custom/path /dev/null; do
    if [ "$path" = unset ]; then
      git -C "$PROJECT_DIR" config --local --unset-all core.hooksPath
    else
      git -C "$PROJECT_DIR" config core.hooksPath "$path"
    fi
    run_check
    if [ "$path" = /dev/null ]; then
      [ "$status" -eq 1 ]
      [[ "$output" == *"actively set to disable hooks"* ]] || false
    else
      [ "$status" -eq 0 ] || { echo "$output"; false; }
    fi
    [[ "$output" != *"owner-recorded managed dispatcher"* ]] || false
  done
}

# --- Round 5: linked worktrees share the checkout's managed hook authority ---

linked_managed_hooks_fixture() {
  managed_hooks_fixture
  MAIN_PROJECT_DIR="$PROJECT_DIR"
  MAIN_OWNER_PATH="$OWNER_PATH"
  git -C "$PROJECT_DIR" config core.hooksPath "$MANAGED_HOOKS"
  git -C "$PROJECT_DIR" worktree add -q --detach "$BATS_TEST_TMPDIR/linked-worktree" HEAD
  PROJECT_DIR="$BATS_TEST_TMPDIR/linked-worktree"
  export CLAUDE_PROJECT_DIR="$PROJECT_DIR"
  registered_codex_fixture
  jq '.git_hooks = {enabled:false}' "$OWNER_PATH" > "$OWNER_PATH.tmp"
  mv "$OWNER_PATH.tmp" "$OWNER_PATH"
  mkdir -p "$PROJECT_DIR/.husky/_"
  printf '{"scripts":{"prepare":"husky"}}\n' > "$PROJECT_DIR/package.json"
}

@test "R5: linked-worktree husky reset fails with the main owner's restore command" {
  linked_managed_hooks_fixture
  git -C "$PROJECT_DIR" config core.hooksPath .husky/_
  [ "$(git -C "$MAIN_PROJECT_DIR" config --local --get core.hooksPath)" = .husky/_ ]
  run_check
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"core.hooksPath: local path does not match owner-recorded managed dispatcher"* ]] || false
  [[ "$output" == *"git config --replace-all core.hooksPath $MANAGED_HOOKS"* ]] || false
}

@test "R5: linked-worktree managed hooksPath passes but its realpath alias fails" {
  linked_managed_hooks_fixture
  run_check
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" != *"core.hooksPath:"* ]] || false
  ln -s "$MANAGED_HOOKS" "$PROJECT_DIR/.hooks-alias"
  git -C "$PROJECT_DIR" config core.hooksPath .hooks-alias
  run_check
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"restore with: git config --replace-all core.hooksPath $MANAGED_HOOKS"* ]] || false
}

@test "R5: enabled sibling alone supplies its recorded managed path" {
  linked_managed_hooks_fixture
  rmdir "$MANAGED_HOOKS"
  MANAGED_HOOKS="$BATS_TEST_TMPDIR/owner-managed-hooks"
  mkdir "$MANAGED_HOOKS"
  jq --arg managed "$MANAGED_HOOKS" '.git_hooks.managed_hooks_path = $managed' \
    "$MAIN_OWNER_PATH" > "$MAIN_OWNER_PATH.tmp"
  mv "$MAIN_OWNER_PATH.tmp" "$MAIN_OWNER_PATH"
  git -C "$PROJECT_DIR" config core.hooksPath .husky/_
  run_check
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"git config --replace-all core.hooksPath $MANAGED_HOOKS"* ]] || false
}

@test "R5: managed directory alone rejects a linked-worktree husky reset" {
  linked_managed_hooks_fixture
  rm "$MAIN_OWNER_PATH"
  git -C "$PROJECT_DIR" config core.hooksPath .husky/_
  run_check
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"git config --replace-all core.hooksPath $MANAGED_HOOKS"* ]] || false
}

@test "R5: managed directory alone accepts the linked-worktree managed path" {
  linked_managed_hooks_fixture
  rm "$MAIN_OWNER_PATH"
  run_check
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" != *"core.hooksPath:"* ]] || false
}

# --- Round 3: every harness pins the runtime and the owner-recorded root ---

@test "R3: Claude-only owner rejects a retargeted runtime with unchanged hooks" {
  registered_claude_fixture
  mkdir -p "$BATS_TEST_TMPDIR/other-payload"
  rm "$PROJECT_DIR/.trellis/runtime"
  ln -s "$BATS_TEST_TMPDIR/other-payload" "$PROJECT_DIR/.trellis/runtime"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *".trellis/runtime: runtime anchor missing or does not match owner"* ]] || false
  [[ "$output" != *"Tier 1+2 hooks not registered"* ]] || false
}

@test "R3: Codex-only owner rejects a retargeted runtime with unchanged hooks" {
  registered_codex_fixture
  mkdir -p "$BATS_TEST_TMPDIR/other-payload"
  rm "$PROJECT_DIR/.trellis/runtime"
  ln -s "$BATS_TEST_TMPDIR/other-payload" "$PROJECT_DIR/.trellis/runtime"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *".trellis/runtime: runtime anchor missing or does not match owner"* ]] || false
  [[ "$output" != *"Tier 1+2 hooks not registered"* ]] || false
}

@test "R3: JSON harness owners reject missing and directory-replaced runtime anchors" {
  registered_claude_fixture
  registered_codex_fixture
  for harness in claude codex; do
    write_attachment_owner "$harness"
    target="$(readlink "$PROJECT_DIR/.trellis/runtime")"
    rm "$PROJECT_DIR/.trellis/runtime"
    run_check
    [ "$status" -eq 1 ]
    [[ "$output" == *".trellis/runtime: runtime anchor missing or does not match owner"* ]] || false
    mkdir "$PROJECT_DIR/.trellis/runtime"
    run_check
    [ "$status" -eq 1 ]
    [[ "$output" == *".trellis/runtime: runtime anchor missing or does not match owner"* ]] || false
    rmdir "$PROJECT_DIR/.trellis/runtime"
    ln -s "$target" "$PROJECT_DIR/.trellis/runtime"
  done
}

@test "R3: JSON harness owners reject redirected payloads despite unchanged runtime link text" {
  registered_claude_fixture
  registered_codex_fixture
  target="$(readlink "$PROJECT_DIR/.trellis/runtime")"
  for harness in claude codex; do
    write_attachment_owner "$harness"
    mv "$target" "$BATS_TEST_TMPDIR/moved-payload"
    ln -s "$BATS_TEST_TMPDIR/moved-payload" "$target"
    [ "$(readlink "$PROJECT_DIR/.trellis/runtime")" = "$target" ]
    run_check
    [ "$status" -eq 1 ]
    [[ "$output" == *".trellis/runtime: runtime anchor missing or does not match owner"* ]] || false
    rm "$target"
    mv "$BATS_TEST_TMPDIR/moved-payload" "$target"
  done
}

@test "R3: nested Git toplevel cannot hide an attached ancestor owner" {
  registered_codex_fixture
  nested="$PROJECT_DIR/subdirectory"
  mkdir "$nested"
  git -C "$nested" init -q -b main
  # Two commits so the gated range's base resolves in the nested repo and
  # config loads; the owner check is what must refuse. The spec 067 resolver
  # derives the range in the working directory, so the run starts there too.
  git -C "$nested" -c commit.gpgsign=false commit --allow-empty -qm one
  git -C "$nested" -c commit.gpgsign=false commit --allow-empty -qm two
  rm "$PROJECT_DIR/.codex/hooks.json"
  for harness_env in CLAUDE_PROJECT_DIR CODEX_PROJECT_DIR; do
    unset CLAUDE_PROJECT_DIR CODEX_PROJECT_DIR
    export "$harness_env=$nested"
    run "$BASH_BIN" -c "cd '$nested' && '$BASH_BIN' '$SCRIPT'"
    [ "$status" -eq 1 ]
    [[ "$output" == *"project root must equal the owner-recorded worktree path"* ]] || false
    [[ "$output" != *"not attached"* ]] || false
  done
  unset CLAUDE_PROJECT_DIR CODEX_PROJECT_DIR
  run "$BASH_BIN" -c "cd '$nested' && '$BASH_BIN' '$SCRIPT' --range=HEAD~1..HEAD"
  [ "$status" -eq 1 ]
  [[ "$output" == *"project root must equal the owner-recorded worktree path"* ]] || false
  [[ "$output" != *"not attached"* ]] || false
}

@test "R3: exported Git identity variables cannot hide the attached worktree" {
  registered_codex_fixture
  decoy="$BATS_TEST_TMPDIR/unattached-repo"
  mkdir "$decoy" "$PROJECT_DIR/subdirectory"
  git -C "$decoy" init -q -b main
  rm "$PROJECT_DIR/.codex/hooks.json" "$PROJECT_DIR/.trellis.json"
  export GIT_DIR="$decoy/.git" GIT_WORK_TREE="$PROJECT_DIR"
  export GIT_COMMON_DIR="$decoy/.git" GIT_INDEX_FILE="$decoy/.git/index"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *".codex/hooks.json: file missing"* ]] || false
  [[ "$output" != *"not attached"* ]] || false
  # The PWD fallback must also ignore the exported identity before discovery.
  unset CLAUDE_PROJECT_DIR CODEX_PROJECT_DIR
  export GIT_WORK_TREE="$decoy"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *".codex/hooks.json: file missing"* ]] || false
  # A plain subdirectory cannot become a toplevel through GIT_WORK_TREE.
  export CLAUDE_PROJECT_DIR="$PROJECT_DIR/subdirectory"
  export GIT_WORK_TREE="$CLAUDE_PROJECT_DIR"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"project root must equal the Git worktree top level"* ]] || false
  [[ "$output" != *"not attached"* ]] || false
}

@test "143-pg: reflog subject is not hook evidence and the limitation is visible" {
  printf '#!/bin/sh\nprintf ran > "%s"\n' "$BATS_TEST_TMPDIR/hook-ran" > "$PROJECT_DIR/.git/hooks/pre-commit"
  chmod +x "$PROJECT_DIR/.git/hooks/pre-commit"
  git -C "$PROJECT_DIR" -c commit.gpgsign=false commit --allow-empty -qm 'docs: explain no-verify'
  [ -f "$BATS_TEST_TMPDIR/hook-ran" ]
  run "$BASH_BIN" -c "cd '$PROJECT_DIR' && '$BASH_BIN' '$SCRIPT' --range=HEAD~1..HEAD"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"Bypass coverage: Git reflog does not record --no-verify"* ]] || false
  [[ "$output" == *"hook execution cannot be verified post-hoc"* ]] || false
  [[ "$output" != *"committed with --no-verify"* ]] || false
  mkdir "$PROJECT_DIR/.husky"
  printf '#!/bin/sh\nexit 0\n' > "$PROJECT_DIR/.husky/pre-push"
  run "$BASH_BIN" -c "cd '$PROJECT_DIR' && '$BASH_BIN' '$SCRIPT' --range=HEAD~1..HEAD"
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"short-circuit"* && "$output" == *"Bypass coverage:"* ]] || false
}

@test "143-pg-r2: leading no-ops cannot hide exit zero" {
  mkdir "$PROJECT_DIR/.husky"
  local hook="$PROJECT_DIR/.husky/pre-push" line
  for line in true ':'; do
    printf '#!/bin/sh\n%s\n# comment\n\nexit 0\npnpm test\n' "$line" > "$hook"
    run_check
    [ "$status" -eq 1 ] || { echo "missed $line then exit: $output"; false; }
    [[ "$output" == *"short-circuit"* ]] || false
  done
  printf '#!/bin/sh\ntrue\n : # no-op\necho check\n' > "$hook"
  run_check
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"Husky coverage:"* && "$output" == *"heuristic"* ]] || false
}

@test "143-pg-r2: large commit messages preserve both trailer warnings" {
  local message="$BATS_TEST_TMPDIR/large-commit-message"
  python3 -I - "$message" <<'PY'
import pathlib, sys
pathlib.Path(sys.argv[1]).write_text(
    'chore: trailer test\n\nTRELLIS_ALLOW_MAIN_PUSH=1\nPROCESS_GATE_SKIP=1\n' + 'padding line\n' * 300000)
PY
  git -C "$PROJECT_DIR" -c commit.gpgsign=false commit --allow-empty -q -F "$message"
  run "$BASH_BIN" -c "cd '$PROJECT_DIR' && '$BASH_BIN' '$SCRIPT' --range=HEAD~1..HEAD"
  [ "$status" -eq 2 ] || { echo "$output"; false; }
  [[ "$output" == *"TRELLIS_ALLOW_MAIN_PUSH=1 found"* && "$output" == *"PROCESS_GATE_SKIP=1 found"* ]] || false
}

@test "143-pg: symlinked husky directory is scanned and valid hooks still pass" {
  local outside="$BATS_TEST_TMPDIR/external-husky"
  mkdir "$outside"
  ln -s "$outside" "$PROJECT_DIR/.husky"
  printf '#!/bin/sh\necho check\n' > "$outside/pre-commit"
  run_check
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  printf '#!/bin/sh\nexit 0\n' > "$outside/pre-commit"
  run_check
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *".husky/pre-commit: short-circuit"* ]] || false
}

@test "143-pg: symlinked hook is scanned without rejecting a valid target" {
  mkdir "$PROJECT_DIR/.husky"
  local target="$BATS_TEST_TMPDIR/hook-target"
  printf '#!/bin/sh\necho check\n' > "$target"
  ln -s "$target" "$PROJECT_DIR/.husky/pre-push"
  run_check
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  printf '#!/bin/sh\nexit 0\n' > "$target"
  run_check
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *".husky/pre-push: short-circuit"* ]] || false
}

@test "143-pg: first effective hook command catches exit variants, not ordinary commands" {
  mkdir "$PROJECT_DIR/.husky"
  local hook="$PROJECT_DIR/.husky/pre-push" line
  for line in 'echo exit 0' 'exit 1' 'exit 0foo'; do
    printf '#!/bin/sh\n%s\n' "$line" > "$hook"
    run_check
    [ "$status" -eq 0 ] || { echo "unexpected rejection for $line: $output"; false; }
  done
  for line in '  exit 0' 'exit 0;' 'exit 0 # disabled'; do
    printf '#!/bin/sh\n  # a comment\n%s\necho check\n' "$line" > "$hook"
    run_check
    [ "$status" -eq 1 ] || { echo "missed $line: $output"; false; }
    [[ "$output" == *"short-circuit"* ]] || false
  done
  printf 'exit 0\necho check\n' > "$hook"
  run_check
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"short-circuit"* ]] || false
}

@test "143-pg: leading no-op is not a short circuit when checks follow" {
  mkdir "$PROJECT_DIR/.husky"
  local hook="$PROJECT_DIR/.husky/pre-push" line
  for line in '  true' ':'; do
    printf '#!/bin/sh\n%s\necho check\n' "$line" > "$hook"
    run_check
    [ "$status" -eq 0 ] || { echo "rejected harmless $line before a check: $output"; false; }
    printf '#!/bin/sh\n%s\n# no checks\n' "$line" > "$hook"
    run_check
    [ "$status" -eq 1 ] || { echo "missed standalone $line: $output"; false; }
  done
}

@test "143-pg: invalid sibling owner cannot hide managed hooks" {
  linked_managed_hooks_fixture
  rmdir "$MANAGED_HOOKS"
  git -C "$PROJECT_DIR" config core.hooksPath .husky/_
  # Valid disabled sibling is genuinely unmanaged and remains allowed.
  jq '.git_hooks.enabled = false' "$MAIN_OWNER_PATH" > "$MAIN_OWNER_PATH.tmp"
  mv "$MAIN_OWNER_PATH.tmp" "$MAIN_OWNER_PATH"
  run_check
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  cp "$MAIN_OWNER_PATH" "$BATS_TEST_TMPDIR/valid-sibling-owner"
  # A non-private enabled owner and a malformed record are not absence.
  jq '.git_hooks.enabled = true' "$MAIN_OWNER_PATH" > "$MAIN_OWNER_PATH.tmp"
  mv "$MAIN_OWNER_PATH.tmp" "$MAIN_OWNER_PATH"
  chmod 644 "$MAIN_OWNER_PATH"
  run_check
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"sibling"* && "$output" == *"invalid"* ]] || false
  chmod 600 "$MAIN_OWNER_PATH"
  printf '{broken\n' > "$MAIN_OWNER_PATH"
  run_check
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"sibling"* && "$output" == *"invalid"* ]] || false
  # Parseable JSON with only the managed-hook fields is not an owner record.
  jq -n --arg checkout "$(jq -r '.checkout_id' "$OWNER_PATH")" \
    '{schema_version:1,status:"committed",checkout_id:$checkout,git_hooks:{enabled:false}}' > "$MAIN_OWNER_PATH"
  run_check
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"sibling"* && "$output" == *"invalid"* ]] || false
  jq '.worktree_root = "/different/worktree"' "$BATS_TEST_TMPDIR/valid-sibling-owner" > "$MAIN_OWNER_PATH"
  run_check
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"sibling"* && "$output" == *"invalid"* ]] || false
  jq '.git_hooks = {}' "$BATS_TEST_TMPDIR/valid-sibling-owner" > "$MAIN_OWNER_PATH"
  run_check
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"sibling"* && "$output" == *"invalid"* ]] || false
}

@test "G4: antigravity hooks.json without effective mandatory guards fails check-bypass" {
  local payload="$BATS_TEST_TMPDIR/fixture-payload" target_arch adapter_sha adapter_size comp_sha comp_path
  case "$(uname -s):$(uname -m)" in
    Darwin:arm64) target_arch="aarch64-apple-darwin" ;;
    Linux:x86_64) target_arch="x86_64-unknown-linux-musl" ;;
    Linux:aarch64) target_arch="aarch64-unknown-linux-musl" ;;
    *) skip "unsupported test architecture" ;;
  esac
  mkdir -p "$PROJECT_DIR/.agents" "$payload/core-rules/native" "$payload/core-rules/templates"
  printf '# rules\n' > "$payload/core-rules/AGENTS.md"
  cp "$BATS_TEST_DIRNAME/../../../native/hook-adapter.sh" "$payload/core-rules/native/hook-adapter.sh"
  cp "$BATS_TEST_DIRNAME/../../../templates/agy-hooks.local.json" "$payload/core-rules/templates/agy-hooks.local.json"
  comp_sha="$(printf 'a%.0s' {1..64})"
  adapter_sha="$(shasum -a 256 "$payload/core-rules/native/hook-adapter.sh" | awk '{print $1}')"
  adapter_size="$(wc -c < "$payload/core-rules/native/hook-adapter.sh" | tr -d ' ')"
  jq -n --arg ver "1.7.4" --arg arch "$target_arch" --arg sha "$comp_sha" --argjson size 2048 \
    --arg asha "$adapter_sha" --argjson asize "$adapter_size" '{
      schema_version: 1,
      version: $ver,
      adapter: {path: "core-rules/native/hook-adapter.sh", sha256: $asha, size: $asize},
      assets: {($arch): {sha256: $sha, size: $size}}
    }' > "$payload/core-rules/native/artifacts.json"
  ln -s "../.trellis/runtime/core-rules/AGENTS.md" "$PROJECT_DIR/.agents/AGENTS.md"
  # 1. Inert no-op fallback hooks (like old code-11 render) must NOT count as enforcement.
  jq -n '{trellis:{
    SessionStart:[{type:"command",command:"/bin/sh -c '\''printf \"%s\\n\" \"{}\"'\''",timeout:30}],
    PreInvocation:[{type:"command",command:"/bin/sh -c '\''printf \"%s\\n\" \"{}\"'\''",timeout:30}],
    PreToolUse:[{matcher:"run_command",hooks:[{type:"command",command:"/bin/sh -c '\''printf \"%s\\n\" \"{}\"'\''",timeout:30}]}],
    PostToolUse:[{matcher:"run_command",hooks:[{type:"command",command:"/bin/sh -c '\''printf \"%s\\n\" \"{}\"'\''",timeout:130}]}],
    Stop:[{type:"command",command:"/bin/sh -c '\''printf \"%s\\n\" \"{}\"'\''",timeout:310}]
  }}' > "$PROJECT_DIR/.agents/hooks.json"
  write_attachment_owner antigravity
  run_check
  [ "$status" -eq 1 ] || { echo "inert antigravity hooks passed check-bypass: $output"; return 1; }

  # 2. Missing mandatory Stop guard (only SessionStart present) must also fail.
  jq -n '{trellis:{
    SessionStart:[{type:"command",command:"/bin/sh -c \"trellis-hooks event antigravity SessionStart\"",timeout:30}]
  }}' > "$PROJECT_DIR/.agents/hooks.json"
  record_hook_expectations
  run_check
  [ "$status" -eq 1 ] || { echo "antigravity hooks missing mandatory PreToolUse/Stop passed: $output"; return 1; }

  # 3. Effective canonical native PreToolUse + Stop commands pass.
  local canon_root
  canon_root="$(cd "$PROJECT_DIR" && pwd -P)"
  comp_path="$TRELLIS_HOME/bin/native/1.7.4/$target_arch/$comp_sha/trellis-hooks"
  _g4_agy_cmd() {
    python3 -I - "$payload/core-rules/native/hook-adapter.sh" "$HOME" "$TRELLIS_HOME" "$comp_path" "$1" "$canon_root" <<'PY'
import sys
adapter = "\n".join(l for l in open(sys.argv[1]).read().splitlines() if not l.lstrip().startswith("#"))
q = lambda v: "'" + v.replace("'", "'\\''") + "'"
u, h, comp, event, root = sys.argv[2:]
print(f"HOME={q(u)} TRELLIS_HOME={q(h)} {q('/bin/sh')} -c {q(adapter)} trellis-hooks {q(comp)} {q('antigravity')} {q(event)} {q(root)}")
PY
  }
  local c_ss c_pi c_pre c_post c_stop
  c_ss="$(_g4_agy_cmd SessionStart)"
  c_pi="$(_g4_agy_cmd PreInvocation)"
  c_pre="$(_g4_agy_cmd PreToolUse)"
  c_post="$(_g4_agy_cmd PostToolUse)"
  c_stop="$(_g4_agy_cmd Stop)"
  jq -n --arg ss "$c_ss" --arg pi "$c_pi" --arg pre "$c_pre" --arg post "$c_post" --arg stop "$c_stop" '{trellis:{
    SessionStart:[{type:"command",command:$ss,timeout:30}],
    PreInvocation:[{type:"command",command:$pi,timeout:30}],
    PreToolUse:[{matcher:"run_command|edit_file|write_file|multi_edit",hooks:[{type:"command",command:$pre,timeout:30}]}],
    PostToolUse:[{matcher:"run_command|edit_file|write_file|multi_edit|read_file|view_file",hooks:[{type:"command",command:$post,timeout:130}]}],
    Stop:[{type:"command",command:$stop,timeout:310}]
  }}' > "$PROJECT_DIR/.agents/hooks.json"
  record_hook_expectations
  run_check
  [ "$status" -eq 0 ] || { echo "valid antigravity hooks failed check-bypass: $output"; return 1; }
}

@test "I2: antigravity check-bypass rejects echo trellis-hooks, dead matcher, and non-canonical companion invocations" {
  local payload="$BATS_TEST_TMPDIR/fixture-payload" target_arch adapter_sha adapter_size comp_sha comp_size comp_path
  case "$(uname -s):$(uname -m)" in
    Darwin:arm64) target_arch="aarch64-apple-darwin" ;;
    Linux:x86_64) target_arch="x86_64-unknown-linux-musl" ;;
    Linux:aarch64) target_arch="aarch64-unknown-linux-musl" ;;
    *) skip "unsupported test architecture" ;;
  esac
  mkdir -p "$PROJECT_DIR/.agents" "$payload/core-rules/native" "$payload/core-rules/templates"
  printf '# rules\n' > "$payload/core-rules/AGENTS.md"
  cp "$BATS_TEST_DIRNAME/../../../native/hook-adapter.sh" "$payload/core-rules/native/hook-adapter.sh"
  cp "$BATS_TEST_DIRNAME/../../../templates/agy-hooks.local.json" "$payload/core-rules/templates/agy-hooks.local.json"
  comp_sha="$(printf '0%.0s' {1..64})"
  comp_size=1234
  adapter_sha="$(shasum -a 256 "$payload/core-rules/native/hook-adapter.sh" | awk '{print $1}')"
  adapter_size="$(wc -c < "$payload/core-rules/native/hook-adapter.sh" | tr -d ' ')"
  jq -n --arg ver "1.7.4" --arg arch "$target_arch" --arg sha "$comp_sha" --argjson size "$comp_size" \
    --arg asha "$adapter_sha" --argjson asize "$adapter_size" '{
      schema_version: 1,
      version: $ver,
      adapter: {path: "core-rules/native/hook-adapter.sh", sha256: $asha, size: $asize},
      assets: {($arch): {sha256: $sha, size: $size}}
    }' > "$payload/core-rules/native/artifacts.json"
  ln -s "../.trellis/runtime/core-rules/AGENTS.md" "$PROJECT_DIR/.agents/AGENTS.md"

  local agy_cmd_pre agy_cmd_stop agy_cmd_wrong_event agy_cmd_wrong_harness agy_cmd_wrong_root canon_root
  canon_root="$(cd "$PROJECT_DIR" && pwd -P)"
  comp_path="$TRELLIS_HOME/bin/native/1.7.4/$target_arch/$comp_sha/trellis-hooks"
  _mk_agy_cmd() {
    python3 -I - "$payload/core-rules/native/hook-adapter.sh" "$HOME" "$TRELLIS_HOME" "$comp_path" "$1" "$2" "$3" <<'PY'
import sys
adapter = "\n".join(l for l in open(sys.argv[1]).read().splitlines() if not l.lstrip().startswith("#"))
q = lambda v: "'" + v.replace("'", "'\\''") + "'"
u, h, comp, harness, event, root = sys.argv[2:]
print(f"HOME={q(u)} TRELLIS_HOME={q(h)} {q('/bin/sh')} -c {q(adapter)} trellis-hooks {q(comp)} {q(harness)} {q(event)} {q(root)}")
PY
  }
  agy_cmd_pre="$(_mk_agy_cmd antigravity PreToolUse "$canon_root")"
  agy_cmd_stop="$(_mk_agy_cmd antigravity Stop "$canon_root")"
  agy_cmd_wrong_event="$(_mk_agy_cmd antigravity SessionStart "$canon_root")"
  agy_cmd_wrong_harness="$(_mk_agy_cmd codex PreToolUse "$canon_root")"
  agy_cmd_wrong_root="$(_mk_agy_cmd antigravity PreToolUse /tmp/wrong-root)"

  # 1. Reviewer reproduction: `echo trellis-hooks` for both events with a PreToolUse matcher that never fires.
  jq -n '{trellis:{
    PreToolUse:[{matcher:"never_fires_tool",hooks:[{type:"command",command:"echo trellis-hooks",timeout:30}]}],
    Stop:[{type:"command",command:"echo trellis-hooks",timeout:310}]
  }}' > "$PROJECT_DIR/.agents/hooks.json"
  write_attachment_owner antigravity
  run_check
  [ "$status" -eq 1 ] || { echo "echo trellis-hooks with dead matcher passed check-bypass: $output"; return 1; }

  # 2. Canonical commands but PreToolUse matcher misses mandatory tools (e.g. only run_command).
  jq -n --arg pre "$agy_cmd_pre" --arg stop "$agy_cmd_stop" '{trellis:{
    PreToolUse:[{matcher:"run_command",hooks:[{type:"command",command:$pre,timeout:30}]}],
    Stop:[{type:"command",command:$stop,timeout:310}]
  }}' > "$PROJECT_DIR/.agents/hooks.json"
  record_hook_expectations
  run_check
  [ "$status" -eq 1 ] || { echo "incomplete PreToolUse matcher passed check-bypass: $output"; return 1; }

  # 3. Wrong event / harness / project root in PreToolUse command must fail even when recorded in owner state.
  for bad_cmd in "$agy_cmd_wrong_event" "$agy_cmd_wrong_harness" "$agy_cmd_wrong_root"; do
    jq -n --arg pre "$bad_cmd" --arg stop "$agy_cmd_stop" '{trellis:{
      PreToolUse:[{matcher:"run_command|edit_file|write_file|multi_edit",hooks:[{type:"command",command:$pre,timeout:30}]}],
      Stop:[{type:"command",command:$stop,timeout:310}]
    }}' > "$PROJECT_DIR/.agents/hooks.json"
    record_hook_expectations
    run_check
    [ "$status" -eq 1 ] || { echo "mismatched canonical command passed check-bypass: $output"; return 1; }
  done

  # 4. Canonical render for PreToolUse (covering all mandatory tools) + Stop passes.
  jq -n --arg pre "$agy_cmd_pre" --arg stop "$agy_cmd_stop" '{trellis:{
    PreToolUse:[{matcher:"run_command|edit_file|write_file|multi_edit",hooks:[{type:"command",command:$pre,timeout:30}]}],
    Stop:[{type:"command",command:$stop,timeout:310}]
  }}' > "$PROJECT_DIR/.agents/hooks.json"
  record_hook_expectations
  run_check
  [ "$status" -eq 0 ] || { echo "canonical antigravity render failed check-bypass: $output"; return 1; }

  # 5. File-only owner record (sha256 without renders[]) also enforces effective canonical check.
  jq '.renders = []' "$OWNER_PATH" > "$OWNER_PATH.tmp" && mv "$OWNER_PATH.tmp" "$OWNER_PATH"
  chmod 600 "$OWNER_PATH"
  run_check
  [ "$status" -eq 0 ] || { echo "canonical file-only antigravity record failed check-bypass: $output"; return 1; }

  jq -n '{trellis:{
    PreToolUse:[{matcher:"never_fires_tool",hooks:[{type:"command",command:"echo trellis-hooks",timeout:30}]}],
    Stop:[{type:"command",command:"echo trellis-hooks",timeout:310}]
  }}' > "$PROJECT_DIR/.agents/hooks.json"
  record_hook_expectations
  jq '.renders = []' "$OWNER_PATH" > "$OWNER_PATH.tmp" && mv "$OWNER_PATH.tmp" "$OWNER_PATH"
  chmod 600 "$OWNER_PATH"
  run_check
  [ "$status" -eq 1 ] || { echo "ineffective file-only antigravity record passed check-bypass: $output"; return 1; }
}

@test "1.8.1: antigravity check-bypass passes under managed pre-push HOME isolation while rejecting tampered HOME" {
  local payload="$BATS_TEST_TMPDIR/fixture-payload" target_arch adapter_sha adapter_size comp_sha comp_size comp_path
  local real_home="$BATS_TEST_TMPDIR/real-user-home" gate_home="$BATS_TEST_TMPDIR/gate-home"
  case "$(uname -s):$(uname -m)" in
    Darwin:arm64) target_arch="aarch64-apple-darwin" ;;
    Linux:x86_64) target_arch="x86_64-unknown-linux-musl" ;;
    Linux:aarch64) target_arch="aarch64-unknown-linux-musl" ;;
    *) skip "unsupported test architecture" ;;
  esac
  mkdir -p "$real_home" "$gate_home" "$PROJECT_DIR/.agents" "$payload/core-rules/native" "$payload/core-rules/templates"
  printf '# rules\n' > "$payload/core-rules/AGENTS.md"
  cp "$BATS_TEST_DIRNAME/../../../native/hook-adapter.sh" "$payload/core-rules/native/hook-adapter.sh"
  cp "$BATS_TEST_DIRNAME/../../../templates/agy-hooks.local.json" "$payload/core-rules/templates/agy-hooks.local.json"
  comp_sha="$(printf 'a%.0s' {1..64})"
  comp_size=2345
  adapter_sha="$(shasum -a 256 "$payload/core-rules/native/hook-adapter.sh" | awk '{print $1}')"
  adapter_size="$(wc -c < "$payload/core-rules/native/hook-adapter.sh" | tr -d ' ')"
  jq -n --arg ver "1.8.1" --arg arch "$target_arch" --arg sha "$comp_sha" --argjson size "$comp_size" \
    --arg asha "$adapter_sha" --argjson asize "$adapter_size" '{
      schema_version: 1,
      version: $ver,
      adapter: {path: "core-rules/native/hook-adapter.sh", sha256: $asha, size: $asize},
      assets: {($arch): {sha256: $sha, size: $size}}
    }' > "$payload/core-rules/native/artifacts.json"
  ln -s "../.trellis/runtime/core-rules/AGENTS.md" "$PROJECT_DIR/.agents/AGENTS.md"

  local canon_root agy_cmd_pre agy_cmd_stop agy_cmd_bad_home
  canon_root="$(cd "$PROJECT_DIR" && pwd -P)"
  comp_path="$TRELLIS_HOME/bin/native/1.8.1/$target_arch/$comp_sha/trellis-hooks"
  _mk_agy_cmd_home() {
    python3 -I - "$payload/core-rules/native/hook-adapter.sh" "$1" "$TRELLIS_HOME" "$comp_path" "$2" "$3" "$canon_root" <<'PY'
import sys
adapter = "\n".join(l for l in open(sys.argv[1]).read().splitlines() if not l.lstrip().startswith("#"))
q = lambda v: "'" + v.replace("'", "'\\''") + "'"
u, h, comp, harness, event, root = sys.argv[2:]
print(f"HOME={q(u)} TRELLIS_HOME={q(h)} {q('/bin/sh')} -c {q(adapter)} trellis-hooks {q(comp)} {q(harness)} {q(event)} {q(root)}")
PY
  }
  agy_cmd_pre="$(_mk_agy_cmd_home "$real_home" antigravity PreToolUse)"
  agy_cmd_stop="$(_mk_agy_cmd_home "$real_home" antigravity Stop)"
  agy_cmd_bad_home="$(_mk_agy_cmd_home "$gate_home" antigravity PreToolUse)"

  jq -n --arg pre "$agy_cmd_pre" --arg stop "$agy_cmd_stop" '{trellis:{
    PreToolUse:[{matcher:"run_command|edit_file|write_file|multi_edit",hooks:[{type:"command",command:$pre,timeout:30}]}],
    Stop:[{type:"command",command:$stop,timeout:310}]
  }}' > "$PROJECT_DIR/.agents/hooks.json"
  write_attachment_owner antigravity
  jq --arg th "$TRELLIS_HOME" --arg uh "$real_home" '.render_context = {trellis_home:$th, user_home:$uh}' "$OWNER_PATH" > "$OWNER_PATH.tmp" \
    && mv "$OWNER_PATH.tmp" "$OWNER_PATH" && chmod 600 "$OWNER_PATH"
  record_hook_expectations

  # Managed pre-push isolates HOME to $gate_home while TRELLIS_HOME stays real.
  run env HOME="$gate_home" TRELLIS_HOME="$TRELLIS_HOME" "$BASH_BIN" -c 'cd "$1" && "$3" "$2"' _ "$PROJECT_DIR" "$SCRIPT" "$BASH_BIN"
  [ "$status" -eq 0 ] || { echo "antigravity check-bypass failed under gate-home HOME isolation: $output"; return 1; }

  # Tampering .agents/hooks.json to substitute gate_home for render_context.user_home must fail.
  jq -n --arg pre "$agy_cmd_bad_home" --arg stop "$agy_cmd_stop" '{trellis:{
    PreToolUse:[{matcher:"run_command|edit_file|write_file|multi_edit",hooks:[{type:"command",command:$pre,timeout:30}]}],
    Stop:[{type:"command",command:$stop,timeout:310}]
  }}' > "$PROJECT_DIR/.agents/hooks.json"
  record_hook_expectations
  run env HOME="$gate_home" TRELLIS_HOME="$TRELLIS_HOME" "$BASH_BIN" -c 'cd "$1" && "$3" "$2"' _ "$PROJECT_DIR" "$SCRIPT" "$BASH_BIN"
  [ "$status" -eq 1 ] || { echo "tampered HOME in antigravity hooks passed check-bypass: $output"; return 1; }
}
