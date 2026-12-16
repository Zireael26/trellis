#!/usr/bin/env bats
# G2 (1.7.4): after adopt, report which harness registrations changed, the exact
# restart/reload step per harness (Claude /hooks or fresh session, Codex new
# session / codex resume, Pi /reload, antigravity /hooks and new process), and
# trust status, and surface reload/trust status in trellis doctor.
load release-store-common

setup() {
  export TRELLIS_ATTACH_POSTJOB=off
  SANDBOX="$(mktemp -d)"
  SANDBOX="$(cd "$SANDBOX" && pwd -P)"
  initialize_release_store_machine || return 1
}

g2_four_harness_release() {
  local version="$1" variant="$2" repo template
  repo="$(build_release_repo "$version" untagged)" || return 1
  mkdir -p "$repo/core-rules/templates" "$repo/core-rules/pi/extensions" "$repo/core-rules/hooks/rules" || return 1
  cp -R "$REPO_ROOT/core-rules/legacy-hooks" "$repo/core-rules/legacy-hooks" || return 1
  cp "$REPO_ROOT/core-rules/hooks/rules/destructive.json" "$REPO_ROOT/core-rules/hooks/rules/reread.json" \
    "$repo/core-rules/hooks/rules/" || return 1
  printf '{}\n' > "$repo/trellis.config.json" || return 1
  printf '// pi extension %s\n' "$version" > "$repo/core-rules/pi/extensions/trellis.ts" || return 1
  cp "$REPO_ROOT/scripts/trellis" "$REPO_ROOT/scripts/configure.sh" \
    "$REPO_ROOT/scripts/upgrade.sh" "$repo/scripts/" || return 1
  cp -R "$REPO_ROOT/core-rules/native" "$repo/core-rules/native" || return 1
  jq --arg version "$version" '.version = $version' \
    "$repo/core-rules/native/artifacts.json" > "$repo/core-rules/native/artifacts.next" || return 1
  mv "$repo/core-rules/native/artifacts.next" "$repo/core-rules/native/artifacts.json" || return 1

  cp "$REPO_ROOT/core-rules/templates/claude-settings.local.json" \
    "$REPO_ROOT/core-rules/templates/codex-hooks.local.json" \
    "$REPO_ROOT/core-rules/templates/agy-hooks.local.json" \
    "$repo/core-rules/templates/" || return 1

  if [ "$variant" = b ]; then
    template="$repo/core-rules/templates/claude-settings.local.json"
    jq '.effortLevel = "high"' "$template" > "$template.next" && mv "$template.next" "$template" || return 1
    template="$repo/core-rules/templates/codex-hooks.local.json"
    jq '(.hooks.PostToolUse[0].hooks[0]) as $h | .hooks.PostToolUse += [{matcher:"Write",hooks:[$h]}]' \
      "$template" > "$template.next" && mv "$template.next" "$template" || return 1
    template="$repo/core-rules/templates/agy-hooks.local.json"
    jq '(.trellis.PostToolUse[0].hooks[0]) as $h | .trellis.PostToolUse += [{matcher:"write_file",hooks:[$h]}]' \
      "$template" > "$template.next" && mv "$template.next" "$template" || return 1
  fi

  jq -n '{schema_version:3,harnesses:{
    claude:{links:[{source:"core-rules/CLAUDE.md",destination:".claude/rules/trellis.md"}],render:[{template:"core-rules/templates/claude-settings.local.json",destination:".claude/settings.local.json",merge:"explicit-json",mode:"0600",required:true}]},
    codex:{links:[{source:"core-rules/CLAUDE.md",destination:".agents/rules/trellis.md"}],render:[{template:"core-rules/templates/codex-hooks.local.json",destination:".codex/hooks.json",merge:"explicit-json",mode:"0600",required:true}]},
    pi:{links:[{source:"core-rules/pi/extensions/trellis.ts",destination:".pi/extensions/trellis.ts"}],render:[]},
    antigravity:{links:[],render:[{template:"core-rules/templates/agy-hooks.local.json",destination:".agents/hooks.json",merge:"explicit-json",mode:"0600",required:true}]},
    shared_agents:{links:[],render:[]},
    opencode:{links:[],render:[]}
  }}' > "$repo/core-rules/inheritance-manifest.json" || return 1
  git -C "$repo" add -A || return 1
  git -C "$repo" commit -qm "g2 four-harness fixture $version" || return 1
  git -C "$repo" tag -a "v$version" -m "g2 fixture $version" || return 1
  printf '%s\n' "$repo"
}

@test "adopt reports changed harness registrations, per-harness reload steps and trust status, and doctor surfaces them" {
  [ "$(uname -s):$(uname -m)" = Darwin:arm64 ] || skip 'Darwin native candidate fixture'
  local version_a=1.7.20 version_b=1.7.21 repo_a repo_b project payload_a payload_b

  repo_a="$(g2_four_harness_release "$version_a" a)" || return 1
  install_release "$version_a" "$repo_a" || return 1
  payload_a="$RELEASE_DIR/payload"
  repo_b="$(g2_four_harness_release "$version_b" b)" || return 1
  install_release "$version_b" "$repo_b" || return 1
  payload_b="$RELEASE_DIR/payload"

  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$REPO_ROOT/scripts/configure.sh" \
    --source "$repo_a" --home "$TRELLIS_HOME_FIX" --release "$version_a" \
    --launcher-template "$payload_a/scripts/trellis-launcher.sh"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }

  project="$SANDBOX/g2-project"
  make_portable_project "$project" g2-project
  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$ATTACH" \
    attach --home "$TRELLIS_HOME_FIX" --fleet personal --release "$version_a" \
    --harness claude --harness codex --harness pi --harness antigravity "$project"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }

  # Record explicit Codex project trust in sandbox HOME so adopt + doctor report it accurately.
  mkdir -p "$HOME/.codex"
  printf '[features]\nhooks = true\n\n[projects."%s"]\ntrust_level = "trusted"\n' "$project" > "$HOME/.codex/config.toml"

  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$REPO_ROOT/scripts/configure.sh" \
    --source "$repo_b" --home "$TRELLIS_HOME_FIX" --release "$version_b" \
    --launcher-template "$payload_b/scripts/trellis-launcher.sh"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }

  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$RELEASE" \
    adopt "$version_b" --project g2-project
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"adopted: personal/g2-project"* ]] || { echo "$output"; return 1; }

  # Must report every changed harness registration.
  [[ "$output" == *"harness-registrations changed (personal/g2-project):"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"claude (.claude/settings.local.json)"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"codex (.codex/hooks.json)"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"pi (.pi/extensions/trellis.ts)"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"antigravity (.agents/hooks.json)"* ]] || { echo "$output"; return 1; }

  # Must report exact reload/restart steps and trust status per harness.
  [[ "$output" == *"harness-reload (personal/g2-project): claude:"*"/hooks"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"harness-reload (personal/g2-project): codex:"*"codex resume"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"project-trust=trusted"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"hook-trust=unverified"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"harness-reload (personal/g2-project): pi:"*"/reload"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"harness-reload (personal/g2-project): antigravity:"*"/hooks"* ]] || { echo "$output"; return 1; }

  # No-op re-adopt of the same release must report no changed harness registrations.
  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$RELEASE" \
    adopt "$version_b" --project g2-project
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"harness-registrations changed (personal/g2-project): none"* ]] || { echo "$output"; return 1; }
  [[ "$output" != *"harness-reload (personal/g2-project):"* ]] || { echo "$output"; return 1; }

  # trellis doctor must surface reload/trust status and Pi's pre-settle mechanism.
  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$REPO_ROOT/scripts/doctor.sh" \
    --home "$TRELLIS_HOME_FIX" --project g2-project
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"harness-capability: pi hard Stop=unsupported (completion uses agent_before_settle refusal/continuation"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"harness-reload: claude"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"harness-reload: codex"*"codex resume"*"project-trust=trusted"*"hook-trust=unverified"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"harness-reload: pi"*"/reload"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"harness-reload: antigravity"*"/hooks"* ]] || { echo "$output"; return 1; }
}
