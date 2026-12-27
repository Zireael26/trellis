#!/usr/bin/env bats
# A4 (1.6.2): a native-bearing `release adopt` re-renders owned settings from
# the new release's templates. Attach at release A, adopt release B whose
# templates drop hooks.UserPromptSubmit (claude/codex), change a plain owned
# value (claude effortLevel) and add a second PostToolUse entry in every
# harness. The rendered .claude/settings.local.json, .codex/hooks.json and
# .agents/hooks.json must equal the contextually rendered B templates plus a
# user-owned key outside the owned set, and a second adopt must be a no-op.
load release-store-common
load helpers/trusted-stub-bin

# Before setup replaces HOME: a stub under the sandbox HOME is in a temp folder,
# where the trusted-directory rules refuse it.
export TRELLIS_TEST_REAL_HOME="${HOME:-}"
teardown() {
  trusted_stub_bin_remove "${A4_CLAUDE_BIN:-}"
  release_store_fixture_teardown
}

setup() {
  export TRELLIS_ATTACH_POSTJOB=off
  SANDBOX="$(mktemp -d)"
  SANDBOX="$(cd "$SANDBOX" && pwd -P)"
  initialize_release_store_machine || return 1
}

# Build one native-bearing fixture release. Variant "b" drops
# UserPromptSubmit (claude/codex), raises claude effortLevel, and adds a
# second PostToolUse block (matcher Write) in all three harnesses.
a4_migration_release() {
  local version="$1" variant="$2" repo harness template
  repo="$(build_release_repo "$version" untagged)" || return 1
  mkdir -p "$repo/core-rules/templates" || return 1
  cp -R "$REPO_ROOT/core-rules/legacy-hooks" "$repo/core-rules/legacy-hooks" || return 1
  printf '{}\n' > "$repo/trellis.config.json" || return 1
  cp "$REPO_ROOT/scripts/trellis" "$REPO_ROOT/scripts/configure.sh" \
    "$REPO_ROOT/scripts/upgrade.sh" "$REPO_ROOT/scripts/seed-inheritance-symlinks.sh" "$repo/scripts/" || return 1
  cp -R "$REPO_ROOT/core-rules/native" "$repo/core-rules/native" || return 1
  jq --arg version "$version" '.version = $version' \
    "$repo/core-rules/native/artifacts.json" > "$repo/core-rules/native/artifacts.next" || return 1
  mv "$repo/core-rules/native/artifacts.next" "$repo/core-rules/native/artifacts.json" || return 1

  jq -n '{hooks:{
    PreToolUse:[{hooks:[{type:"command",command:"__TRELLIS_LAUNCHER__",args:["hook","event","claude","PreToolUse"],timeout:30,onFailure:"block"}]}],
    PostToolUse:[{hooks:[{type:"command",command:"__TRELLIS_LAUNCHER__",args:["hook","event","claude","PostToolUse"],timeout:30,onFailure:"block"}]}],
    UserPromptSubmit:[{hooks:[{type:"command",command:"__TRELLIS_LAUNCHER__",args:["hook","event","claude","UserPromptSubmit"],timeout:30,onFailure:"block"}]}],
    SessionStart:[{hooks:[{type:"command",command:"__TRELLIS_LAUNCHER__",args:["hook","event","claude","SessionStart"],timeout:30,onFailure:"block"}]}],
    Stop:[{hooks:[{type:"command",command:"__TRELLIS_LAUNCHER__",args:["hook","event","claude","Stop"],timeout:30,onFailure:"block"}]}],
    WorktreeCreate:[{hooks:[{type:"command",command:"__TRELLIS_LAUNCHER__",args:["hook","event","claude","WorktreeCreate"],timeout:30,onFailure:"block"}]}]
  }, env:{TRELLIS_RENDER_GENERATION:"native"}, effortLevel:"medium"}' \
    > "$repo/core-rules/templates/claude-settings.local.json" || return 1
  jq -n '{hooks:{
    PreToolUse:[{hooks:[{type:"command",command:"__TRELLIS_LAUNCHER__",args:["hook","event","codex","PreToolUse"],timeout:30}]}],
    PostToolUse:[{hooks:[{type:"command",command:"__TRELLIS_LAUNCHER__",args:["hook","event","codex","PostToolUse"],timeout:30}]}],
    UserPromptSubmit:[{hooks:[{type:"command",command:"__TRELLIS_LAUNCHER__",args:["hook","event","codex","UserPromptSubmit"],timeout:30}]}],
    SessionStart:[{hooks:[{type:"command",command:"__TRELLIS_LAUNCHER__",args:["hook","event","codex","SessionStart"],timeout:30}]}],
    Stop:[{hooks:[{type:"command",command:"__TRELLIS_LAUNCHER__",args:["hook","event","codex","Stop"],timeout:30}]}]
  }}' > "$repo/core-rules/templates/codex-hooks.local.json" || return 1
  jq -n '{trellis:{
    SessionStart:[{type:"command",command:"__TRELLIS_SESSION_START__",timeout:30}],
    PreInvocation:[{type:"command",command:"__TRELLIS_PRE_INVOCATION__",timeout:30}],
    PreToolUse:[{matcher:"Bash",hooks:[{type:"command",command:"__TRELLIS_PRE_TOOL_USE__",timeout:30}]}],
    PostToolUse:[{matcher:"Edit",hooks:[{type:"command",command:"__TRELLIS_POST_TOOL_USE__",timeout:30}]}],
    Stop:[{type:"command",command:"__TRELLIS_STOP__",timeout:30}]
  }}' > "$repo/core-rules/templates/agy-hooks.local.json" || return 1

  if [ "$variant" = b ]; then
    template="$repo/core-rules/templates/claude-settings.local.json"
    jq '(.hooks.PostToolUse[0].hooks[0]) as $h
      | del(.hooks.UserPromptSubmit) | .effortLevel = "high"
      | .hooks.PostToolUse += [{matcher:"Write",hooks:[$h]}]' "$template" > "$template.next" || return 1
    mv "$template.next" "$template" || return 1
    template="$repo/core-rules/templates/codex-hooks.local.json"
    jq '(.hooks.PostToolUse[0].hooks[0]) as $h
      | del(.hooks.UserPromptSubmit)
      | .hooks.PostToolUse += [{matcher:"Write",hooks:[$h]}]' "$template" > "$template.next" || return 1
    mv "$template.next" "$template" || return 1
    template="$repo/core-rules/templates/agy-hooks.local.json"
    jq '(.trellis.PostToolUse[0].hooks[0]) as $h
      | .trellis.PostToolUse += [{matcher:"Write",hooks:[$h]}]' "$template" > "$template.next" || return 1
    mv "$template.next" "$template" || return 1
  fi

  jq -n '{schema_version:3,harnesses:{
    claude:{links:[{source:"core-rules/CLAUDE.md",destination:".claude/rules/trellis.md"}],render:[{template:"core-rules/templates/claude-settings.local.json",destination:".claude/settings.local.json",merge:"explicit-json",mode:"0600",required:true}]},
    codex:{links:[{source:"core-rules/CLAUDE.md",destination:".agents/rules/trellis.md"}],render:[{template:"core-rules/templates/codex-hooks.local.json",destination:".codex/hooks.json",merge:"explicit-json",mode:"0600",required:true}]},
    antigravity:{links:[{source:"core-rules/CLAUDE.md",destination:".agents/rules/trellis-agy.md"}],render:[{template:"core-rules/templates/agy-hooks.local.json",destination:".agents/hooks.json",merge:"explicit-json",mode:"0600",required:true}]},
    pi:{links:[],render:[]},
    shared_agents:{links:[],render:[]},
    opencode:{links:[],render:[]}
  }}' > "$repo/core-rules/inheritance-manifest.json" || return 1
  git -C "$repo" add -A || return 1
  git -C "$repo" commit -qm 'a4 native adoption fixture' || return 1
  git -C "$repo" tag -a "v$version" -m "a4 fixture $version" || return 1
  printf '%s\n' "$repo"
}

# Byte-for-byte: destination must equal the contextually rendered B template
# plus the user key that adoption preserved.
a4_assert_render_matches_template() {
  local template_rel="$1" destination="$2" tag="$3" raw expected
  raw="$SANDBOX/a4-expected-$tag.raw.json"
  expected="$SANDBOX/a4-expected-$tag.json"
  # Adopt looks for claude in the toolchain recorded at attach; so does this.
  env -i HOME="$HOME" TRELLIS_HOME="$TRELLIS_HOME_FIX" PATH=/usr/bin:/bin:/usr/sbin:/sbin \
    TRELLIS_ATTACH_CALLER_PATH="$(jq -r '.toolchain_path | join(":")' "$(owner_for_root "$A4_PROJECT")")" /bin/bash -c '
    . "$1/attachment.sh"
    context="$(attachment_contextual_render_context "$2")" || exit 1
    attachment_contextual_template_render "$3" "$4" "$context" "$5"
  ' _ "$REPO_ROOT/scripts/lib" "$TRELLIS_HOME_FIX" \
    "$A4_PAYLOAD_B/$template_rel" "$template_rel" "$A4_PROJECT" > "$raw" || return 1
  jq -S '.unrelated = "keep-me"' "$raw" > "$expected" || return 1
  cmp "$expected" "$destination" || { diff "$expected" "$destination" || true; return 1; }
}

@test "A4 native adoption re-renders settings from the new templates and a second adopt is a no-op" {
  [ "$(uname -s):$(uname -m)" = Darwin:arm64 ] || skip 'Darwin native candidate fixture'
  local version_a=1.7.10 version_b=1.7.11 repo_a repo_b project owner
  local claude_dest codex_dest agy_dest before after

  repo_a="$(a4_migration_release "$version_a" a)" || return 1
  install_release "$version_a" "$repo_a" || return 1
  A4_PAYLOAD_A="$RELEASE_DIR/payload"
  repo_b="$(a4_migration_release "$version_b" b)" || return 1
  install_release "$version_b" "$repo_b" || return 1
  A4_PAYLOAD_B="$RELEASE_DIR/payload"

  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$REPO_ROOT/scripts/configure.sh" \
    --source "$repo_a" --home "$TRELLIS_HOME_FIX" --release "$version_a" \
    --launcher-template "$A4_PAYLOAD_A/scripts/trellis-launcher.sh"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }

  A4_PROJECT="$SANDBOX/a4-project"
  make_portable_project "$A4_PROJECT" a4-project
  project="$A4_PROJECT"
  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$ATTACH" \
    attach --home "$TRELLIS_HOME_FIX" --fleet personal --release "$version_a" \
    --harness claude --harness codex --harness antigravity "$project"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }

  claude_dest="$project/.claude/settings.local.json"
  codex_dest="$project/.codex/hooks.json"
  agy_dest="$project/.agents/hooks.json"
  jq -e '.effortLevel == "medium" and (.hooks | has("UserPromptSubmit"))' "$claude_dest" >/dev/null || return 1
  jq -e '.hooks | has("UserPromptSubmit")' "$codex_dest" >/dev/null || return 1
  jq -e '.trellis.PostToolUse | length == 1' "$agy_dest" >/dev/null || return 1

  # A user-owned key outside the owned set in every rendered file.
  local dest
  for dest in "$claude_dest" "$codex_dest" "$agy_dest"; do
    jq '.unrelated = "keep-me"' "$dest" > "$dest.next" || return 1
    mv "$dest.next" "$dest" || return 1
    chmod 600 "$dest" || return 1
  done
  owner="$(owner_for_root "$project")" || return 1

  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$REPO_ROOT/scripts/configure.sh" \
    --source "$repo_b" --home "$TRELLIS_HOME_FIX" --release "$version_b" \
    --launcher-template "$A4_PAYLOAD_B/scripts/trellis-launcher.sh"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }

  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$RELEASE" \
    adopt "$version_b" --project a4-project
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"adopted: personal/a4-project"* ]] || { echo "$output"; return 1; }
  [ "$(readlink "$project/.trellis/runtime")" = "$A4_PAYLOAD_B" ]
  [ "$(jq -r '.release' "$owner")" = "$version_b" ]
  [ "$(registry_release_for_root "$project")" = "$version_b" ]

  # Template B won: dropped event and plain owned value, added entries.
  jq -e '.effortLevel == "high" and (.hooks | has("UserPromptSubmit") | not)
    and (.hooks.PostToolUse | length) == 2 and .hooks.PostToolUse[1].matcher == "Write"
    and .unrelated == "keep-me"' "$claude_dest" >/dev/null || { cat "$claude_dest"; return 1; }
  jq -e '(.hooks | has("UserPromptSubmit") | not)
    and (.hooks.PostToolUse | length) == 2 and .hooks.PostToolUse[1].matcher == "Write"
    and .unrelated == "keep-me"' "$codex_dest" >/dev/null || { cat "$codex_dest"; return 1; }
  jq -e '(.trellis.PostToolUse | length) == 2 and .trellis.PostToolUse[1].matcher == "Write"
    and .unrelated == "keep-me"' "$agy_dest" >/dev/null || { cat "$agy_dest"; return 1; }

  # Byte-for-byte against the contextually rendered B templates.
  a4_assert_render_matches_template "core-rules/templates/claude-settings.local.json" "$claude_dest" claude || return 1
  a4_assert_render_matches_template "core-rules/templates/codex-hooks.local.json" "$codex_dest" codex || return 1
  a4_assert_render_matches_template "core-rules/templates/agy-hooks.local.json" "$agy_dest" agy || return 1

  # The owner record now owns the B shape and hashes the published bytes.
  jq -e --arg version "$version_b" '.release == $version
    and any(.renders[]; .path == ".claude/settings.local.json"
      and any(.owned_keys[]; .path == ["effortLevel"] and .value == "high")
      and (.owned_keys | any(.path == ["hooks","UserPromptSubmit"]) | not))
    and all(.renders[]; .after_sha256 != null)' "$owner" >/dev/null || return 1
  local render selected
  while IFS= read -r render; do
    selected="$project/$(printf '%s\n' "$render" | jq -r '.path')"
    [ "$(printf '%s\n' "$render" | jq -r '.after_sha256')" = "$(shasum -a 256 "$selected" | awk '{print $1}')" ] || return 1
  done < <(jq -c '.renders[] | select(.path == ".claude/settings.local.json" or .path == ".codex/hooks.json" or .path == ".agents/hooks.json")' "$owner")

  strict_attachment_check "$project"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }

  # A second adopt of the same release changes no rendered byte and no owner.
  before="$(shasum -a 256 "$claude_dest" "$codex_dest" "$agy_dest" "$owner")"
  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$RELEASE" \
    adopt "$version_b" --project a4-project
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  after="$(shasum -a 256 "$claude_dest" "$codex_dest" "$agy_dest" "$owner")"
  [ "$before" = "$after" ] || { echo "$before"; echo "$after"; return 1; }

  # Detach still strips the (new) owned keys and keeps the user key.
  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" "$HOME/.local/bin/trellis" detach --home "$TRELLIS_HOME_FIX" "$project"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  jq -e '.unrelated == "keep-me" and (has("effortLevel") | not)' "$claude_dest" >/dev/null || { cat "$claude_dest"; return 1; }
}

# The Claude events whose hooks block when the hook itself fails.
a4_blocking() {
  jq -c '[.hooks | to_entries[] | select(any(.value[].hooks[]; .onFailure == "block")) | .key] | sort' "$1"
}

# a4_claude VERSION: a trusted stub claude; an empty VERSION answers nothing.
a4_claude() {
  [ -n "${A4_CLAUDE_BIN:-}" ] || A4_CLAUDE_BIN="$(trusted_stub_bin_create)"
  printf '#!/bin/sh\necho "%s"\n' "${1:+$1 (Claude Code)}" > "$A4_CLAUDE_BIN/claude"
  chmod 755 "$A4_CLAUDE_BIN/claude"
}

a4_install_and_configure() {
  local version="$1" repo
  repo="$(a4_migration_release "$version" a)" && install_release "$version" "$repo" || return 1
  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$REPO_ROOT/scripts/configure.sh" --source "$repo" \
    --home "$TRELLIS_HOME_FIX" --release "$version" --launcher-template "$RELEASE_DIR/payload/scripts/trellis-launcher.sh"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

# a4_attach_claude PROJECT VERSION TOOLCHAIN: only TOOLCHAIN can hold a claude.
a4_attach_claude() {
  make_portable_project "$1" "${1##*/}"
  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" PATH="$A4_SYSTEM_PATH" TRELLIS_ATTACH_CALLER_PATH="$3" bash "$ATTACH" \
    attach --home "$TRELLIS_HOME_FIX" --fleet personal --release "$2" --harness claude "$1"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

# release.sh and the hooks run with this PATH, which has no claude.
A4_SYSTEM_PATH=/usr/bin:/bin:/usr/sbin:/sbin
a4_adopt() {
  run env -u TRELLIS_ATTACH_CALLER_PATH TRELLIS_HOME="$TRELLIS_HOME_FIX" PATH="$A4_SYSTEM_PATH" \
    bash "$RELEASE" adopt "$@"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "adopt and a new worktree keep onFailure block when claude is only in the recorded toolchain" {
  [ "$(uname -s):$(uname -m)" = Darwin:arm64 ] || skip 'Darwin native candidate fixture'
  local a=1.7.12 b=1.7.13 project="$SANDBOX/on-failure" settings before wt
  a4_claude 2.1.300
  a4_install_and_configure "$a" || return 1
  a4_attach_claude "$project" "$a" "$A4_CLAUDE_BIN:$A4_SYSTEM_PATH" || return 1
  settings="$project/.claude/settings.local.json"
  before="$(a4_blocking "$settings")"
  [ "$before" != '[]' ] || { echo 'attach wrote no blocking hook'; return 1; }

  a4_install_and_configure "$b" || return 1
  a4_adopt "$b" --project on-failure || return 1
  [ "$(a4_blocking "$settings")" = "$before" ] || { a4_blocking "$settings"; return 1; }
  strict_attachment_check "$project"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }

  # The managed post-checkout hook attaches a new worktree without the caller's
  # PATH; it must read its donor's toolchain as adopt did.
  wt="$SANDBOX/new-worktree"
  run git -C "$project" worktree add -b new-worktree "$wt"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(a4_blocking "$wt/.claude/settings.local.json")" = "$before" ] || { echo "$output"; a4_blocking "$wt/.claude/settings.local.json"; return 1; }
  PATH="$A4_SYSTEM_PATH" strict_attachment_check "$wt"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  # The same reconcile, traced: the donor's render is the wanted one, so it is
  # reused and no full attach runs.
  wt="$SANDBOX/traced-worktree"
  git -C "$project" -c core.hooksPath=/dev/null worktree add -q -b traced-worktree "$wt"
  run /usr/bin/env -i HOME=/dev/null PATH="$A4_SYSTEM_PATH" TMPDIR="$SANDBOX" LC_ALL=C GIT_CONFIG_NOSYSTEM=1 \
    GIT_CONFIG_GLOBAL=/dev/null TRELLIS_FASTPATH_TRACE=1 TRELLIS_ATTACH_POSTJOB=off TRELLIS_HOME="$TRELLIS_HOME_FIX" \
    /bin/bash --noprofile --norc "$RELEASE_DIR/payload/scripts/seed-inheritance-symlinks.sh" --target "$wt"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"attached (donor fast path): $wt"* && "$output" != *'donor not reused'* ]] || { echo "$output"; return 1; }
  [ "$(a4_blocking "$wt/.claude/settings.local.json")" = "$before" ] || return 1
}

@test "one adopt decides onFailure per project, and doctor without claude accepts both forms" {
  [ "$(uname -s):$(uname -m)" = Darwin:arm64 ] || skip 'Darwin native candidate fixture'
  local a=1.7.14 b=1.7.15 with="$SANDBOX/with-claude" without="$SANDBOX/without-claude" project before
  a4_claude 2.1.300
  mkdir "$SANDBOX/tools"
  a4_install_and_configure "$a" || return 1
  a4_attach_claude "$with" "$a" "$A4_CLAUDE_BIN:$A4_SYSTEM_PATH" || return 1
  a4_attach_claude "$without" "$a" "$SANDBOX/tools:$A4_SYSTEM_PATH" || return 1
  before="$(a4_blocking "$with/.claude/settings.local.json")"
  [ "$before" != '[]' ] || { echo 'attach wrote no blocking hook'; return 1; }
  [ "$(a4_blocking "$without/.claude/settings.local.json")" = '[]' ] || return 1

  # A claude that answers nothing leaves the older form, and adopt says so.
  a4_install_and_configure "$b" || return 1
  a4_claude ''
  a4_adopt "$b" --project with-claude || return 1
  [[ "$output" == *"warning: the Claude Code recorded for $with gave no version"* ]] || { echo "$output"; return 1; }
  [ "$(a4_blocking "$with/.claude/settings.local.json")" = '[]' ] || return 1

  # The advice in that warning works, and one run serves both projects.
  a4_claude 2.1.300
  a4_adopt "$b" --fleet personal || return 1
  [[ "$output" != *'gave no version'* ]] || { echo "$output"; return 1; }
  [ "$(a4_blocking "$with/.claude/settings.local.json")" = "$before" ] || { a4_blocking "$with/.claude/settings.local.json"; return 1; }
  [ "$(a4_blocking "$without/.claude/settings.local.json")" = '[]' ] || { echo 'project without claude got the direct form'; return 1; }
  for project in "$with" "$without"; do
    PATH="$A4_SYSTEM_PATH" strict_attachment_check "$project"
    [ "$status" -eq 0 ] || { echo "$project: $output"; return 1; }
  done
  # The home under check is the one named, not the one in the environment.
  mkdir -m 700 "$SANDBOX/other-home"
  PATH="$A4_SYSTEM_PATH" STRICT_CHECK_ENV_HOME="$SANDBOX/other-home" strict_attachment_check "$with"
  [ "$status" -eq 0 ] || { echo "other home: $output"; return 1; }
}
