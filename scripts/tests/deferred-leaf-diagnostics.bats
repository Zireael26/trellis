#!/usr/bin/env bats
# A single attached checkout is the only possible donor. The team owns its
# guidance and primer index, while Trellis owns the runtime and rules links.
REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
load helpers/t14-worktree

setup_file() {
  t14_setup_sandbox
  export T14_SANDBOX T14_RELEASE T14_PROJECT
  export HOME="$T14_SANDBOX/account" TRELLIS_WORKTREE_ROOT="$T14_SANDBOX/work trees"
  mkdir "$HOME"
  cat > "$T14_SANDBOX/manifest.json" <<'JSON'
{
  "schema_version": 1,
  "harnesses": {
    "claude": {
      "links": [{"source":"core-rules/CLAUDE.md","destination":".claude/rules/trellis.md"}],
      "render": [{"template":"core-rules/CLAUDE.md","destination":".claude/primers/INDEX.md",
                  "merge":"replace","mode":"0644","required":true,"render_if_absent":true}]
    },
    "codex": {
      "links": [{"project_target":"CLAUDE.md","fallback_source":"core-rules/CLAUDE.md","destination":"AGENTS.md"}],
      "render": []
    }
  }
}
JSON
  t14_make_runtime_release "$T14_RELEASE" "$T14_SANDBOX/manifest.json"
  t14_make_project
  mkdir -p "$T14_PROJECT/.claude/primers"
  printf 'team primer\n' > "$T14_PROJECT/.claude/primers/INDEX.md"
  printf 'team instructions\n' > "$T14_PROJECT/AGENTS.md"
  printf 'team Claude instructions\n' > "$T14_PROJECT/CLAUDE.md"
  git -C "$T14_PROJECT" add -f AGENTS.md CLAUDE.md .claude/primers/INDEX.md
  git -C "$T14_PROJECT" commit -qm 'test: add project-owned files'
  t14_attach
  export OWNER
  OWNER="$(t14_owner_for_root "$T14_PROJECT")"
  jq -e '(.pre_existing | map(.path) | sort) == [".claude/primers/INDEX.md","AGENTS.md"]
    and any(.pre_existing[]; .path == "AGENTS.md" and .target == "CLAUDE.md")' "$OWNER" >/dev/null
}

teardown_file() { t14_teardown_sandbox; }

setup() {
  cd "$T14_PROJECT"
  git restore -- AGENTS.md CLAUDE.md .claude/primers/INDEX.md
}

check_surfaces() {
  local payload="$TRELLIS_HOME/releases/$T14_RELEASE/payload"
  source "$REPO_ROOT/scripts/lib/health-checks.sh"
  source "$REPO_ROOT/scripts/lib/surface-plan.sh"
  hc_portable_payload_surface_plan() { surface_plan_emit "$payload" claude codex; }
  run hc_portable_native_surfaces "$TRELLIS_HOME" "$OWNER" "$payload" '["claude","codex"]'
}

@test "doctor names every missing project-owned file" {
  rm AGENTS.md .claude/primers/INDEX.md
  check_surfaces
  [ "$status" -eq "$HC_ERROR" ]
  [[ "$output" == *"project-owned"* && "$output" == *".claude/primers/INDEX.md"* && "$output" == *"AGENTS.md"* ]] || false
}

@test "doctor accepts an untouched authored AGENTS.md after CLAUDE.md is deleted" {
  rm CLAUDE.md
  check_surfaces
  [ "$status" -eq "$HC_OK" ] || { echo "$output"; false; }
}

@test "reattach preserves the team's deletion of guidance and primer index" {
  rm AGENTS.md CLAUDE.md .claude/primers/INDEX.md
  run t14_attach
  [ "$status" -eq 0 ] && [[ "$output" == *"already attached"* ]] || { echo "$output"; false; }
  [ ! -e AGENTS.md ]
  [ ! -e CLAUDE.md ]
  [ ! -e .claude/primers/INDEX.md ]
}

@test "sync accepts deleted team guidance and an edited primer index" {
  rm AGENTS.md CLAUDE.md
  printf 'revised primer\n' > .claude/primers/INDEX.md
  run bash "$REPO_ROOT/scripts/sync-hooks.sh" --home "$TRELLIS_HOME" --fleet personal --yes fixture-project
  [ "$status" -eq 0 ] && [[ "$output" == *"in sync"* ]] || { echo "$output"; false; }
  [ ! -e AGENTS.md ]
  [ ! -e CLAUDE.md ]
  [ "$(cat .claude/primers/INDEX.md)" = 'revised primer' ]
}

@test "worktree sync accepts edited guidance and a deleted primer index" {
  printf 'revised agents\n' > AGENTS.md
  printf 'revised Claude\n' > CLAUDE.md
  rm .claude/primers/INDEX.md
  run bash "$REPO_ROOT/scripts/worktree.sh" sync
  [ "$status" -eq 0 ] && [[ "$output" == *"already attached"* ]] || { echo "$output"; false; }
  [ "$(cat AGENTS.md)" = 'revised agents' ]
  [ "$(cat CLAUDE.md)" = 'revised Claude' ]
  [ ! -e .claude/primers/INDEX.md ]
}

@test "verify-only accepts a deleted project-owned AGENTS.md" {
  rm AGENTS.md
  run bash "$REPO_ROOT/scripts/seed-inheritance-symlinks.sh" --target "$T14_PROJECT" --verify-only
  [ "$status" -eq 0 ] && [[ "$output" == *"attached worktree is current"* ]] || { echo "$output"; false; }
}

@test "worktree add uses the sole donor after team edits and removal of CLAUDE.md" {
  local target="$TRELLIS_WORKTREE_ROOT/fixture-project/sibling"
  rm CLAUDE.md
  printf 'edited guidance\n' > AGENTS.md
  printf 'edited primer\n' > .claude/primers/INDEX.md
  run bash "$REPO_ROOT/scripts/worktree.sh" add sibling
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -L "$target/.trellis/runtime" ]
  [ -d "$target/.trellis/runtime" ]
  jq -e '.status == "committed"' "$(t14_owner_for_root "$target")" >/dev/null
  [ ! -e CLAUDE.md ]
  [ "$(cat AGENTS.md)" = 'edited guidance' ]
  [ "$(cat .claude/primers/INDEX.md)" = 'edited primer' ]
}
