#!/usr/bin/env bats
# Real Git worktrees, private attachment records, no package manager or remote.
load helpers

sha256() {
  if command -v sha256sum >/dev/null; then sha256sum; else shasum -a 256; fi
}

sha_text() { printf '%s' "$1" | sha256 | cut -d' ' -f1; }

# Resolve the active hook through Git and run it from the worktree root.
# Git 2.34 has no "git hook run".
run_project_hook() (
  cd "$project" || exit 1
  hook="$(git rev-parse --git-path "hooks/$1")" || exit 1
  "$hook"
)

setup() {
  sandbox="$(cd "$BATS_TEST_TMPDIR" && pwd -P)"
  export HOME="$sandbox/home" TRELLIS_HOME="$sandbox/trellis-home"
  TRELLIS_ROOT="$(cd "$HOOKS_DIR/../.." && pwd -P)"
  export TRELLIS_ROOT
  mkdir -p "$HOME"
  project="$sandbox/project"
  git init -q "$project"
  git -C "$project" -c user.name=test -c user.email=test@example.invalid commit --allow-empty -qm 'test: fixture'
  checkout="$(sha_text "$project/.git")"
  managed="$TRELLIS_HOME/state/git-hooks/$checkout"
  mkdir -p "$managed" "$TRELLIS_HOME/state/attachments/$checkout" "$TRELLIS_HOME/state/attachment-status/$checkout"
  git -C "$project" config core.hooksPath "$managed"
  record_attachment "$project" true
}

# A passing post-attach verdict must not mask a later change in shared config.
record_attachment() {
  local wt owner verdict
  wt="$(sha_text "$1")"
  owner="$TRELLIS_HOME/state/attachments/$checkout/$wt.json"
  verdict="$TRELLIS_HOME/state/attachment-status/$checkout/$wt.json"
  jq -n --arg root "$1" --arg managed "$managed" --argjson enabled "$2" '
    {worktree_root:$root, attachment_id:"a", release:"1.11.1",
     git_hooks:(if $enabled then {enabled:true, managed_hooks_path:$managed, previous_hooks_path:".husky/_"}
                else {enabled:false} end)}' > "$owner"
  jq --arg co "$checkout" --arg wt "$wt" --arg sha "$(sha256 < "$owner" | cut -d' ' -f1)" '
    del(.git_hooks) + {schema_version:2, state:"ok", checkout_id:$co, worktree_id:$wt, owner_sha256:$sha}' \
    "$owner" > "$verdict"
  chmod 600 "$owner" "$verdict"
  seed_last_verified "$1"
}

# The relevant part of Husky prepare. Only the unprotected branch writes.
husky_prepare() {
  [ "${HUSKY:-}" = 0 ] || git -C "$1" config core.hooksPath .husky/_
}

run_stop() {
  local hook="$CODEX_HOOKS_DIR/stop-verify.sh"
  [ "$2" != claude ] || hook="$HOOKS_DIR/stop-verify.sh"
  run env CLAUDE_PROJECT_DIR="$1" CODEX_PROJECT_DIR="$1" TRELLIS_HARNESS="$2" \
    /bin/bash "$hook" <<< "$(jq -nc --arg sid "${3:-session-a}" '{session_id:$sid,stop_hook_active:false}')"
}

assert_husky_block() {
  echo "Stop rc=$status output=$output"
  [ "$status" -eq "$1" ]
  jq -e '.decision == "block" and (.reason | contains("core.hooksPath") and contains(".husky")
    and contains("push") and contains("trellis doctor --fix") and contains("HUSKY=0"))' <<< "$output"
}

assert_husky_notice() {
  echo "Stop rc=$status output=$output"
  [ "$status" -eq 0 ]
  jq -se 'length == 1 and (.[0] | .decision == null and
    ((.systemMessage // .additionalContext) | contains("push") and contains("owner") and contains("do not repair")))' <<< "$output"
}

@test "Husky prepare replaces the push hook on a clean checkout and Stop blocks without rewriting config" {
  mkdir -p "$project/.husky/_"
  printf '.husky/\n' >> "$project/.git/info/exclude"
  printf '#!/bin/sh\necho managed\n' > "$managed/pre-push"
  printf '#!/bin/sh\necho project\n' > "$project/.husky/_/pre-push"
  chmod +x "$managed/pre-push" "$project/.husky/_/pre-push"
  # Exercise the real Trellis passthrough shim with a project-owned hook.
  printf '.husky/_\n' > "$managed/previous-hooks-path"
  /bin/bash -c 'source "$TRELLIS_ROOT/scripts/lib/attachment.sh" && _attachment_hooks_passthrough_shim_body pre-commit' > "$managed/pre-commit"
  printf '#!/bin/sh\necho project-commit\n' > "$project/.husky/_/pre-commit"
  chmod +x "$managed/pre-commit" "$project/.husky/_/pre-commit"
  HUSKY=0 husky_prepare "$project"
  [ "$(run_project_hook pre-commit)" = project-commit ]
  [ "$(run_project_hook pre-push)" = managed ]
  run_stop "$project" claude
  [ "$status" -eq 0 ]
  HUSKY=1 husky_prepare "$project"
  [ -z "$(git -C "$project" status --porcelain)" ]
  [ "$(run_project_hook pre-push)" = project ]
  cp "$project/.git/config" "$sandbox/before"
  run_stop "$project" claude
  assert_husky_block 2
  cmp "$project/.git/config" "$sandbox/before"
  [ "$(run_project_hook pre-push)" = project ]
}

@test "a sibling reset skips post-checkout before merge setup and blocks linked Stop just once per harness" {
  printf '#!/bin/sh\ntouch .seeded\n' > "$managed/post-checkout"
  chmod +x "$managed/post-checkout"
  printf '.seeded\n' >> "$project/.git/info/exclude"
  linked="$sandbox/linked"
  git -C "$project" worktree add -q --detach "$linked" HEAD
  [ -f "$linked/.seeded" ]
  record_attachment "$linked" false
  HUSKY=1 husky_prepare "$project"
  git -C "$linked" worktree add -q --detach "$sandbox/merge" HEAD
  HUSKY=0 husky_prepare "$sandbox/merge"
  [ ! -e "$sandbox/merge/.seeded" ]
  [ "$(git -C "$linked" config --local core.hooksPath)" = .husky/_ ]
  # The enabled sibling also proves management if the dispatcher directory is missing.
  mv "$managed" "$sandbox/saved-hooks"
  for harness in codex pi antigravity claude; do
    run_stop "$linked" "$harness"
    if [ "$harness" = claude ]; then assert_husky_block 2; else assert_husky_block 0; fi
    run_stop "$linked" "$harness"
    assert_husky_notice
  done
  # Moving back to the main worktree in the same session is the same reset.
  run_stop "$project" pi
  assert_husky_notice
  [ "$(git -C "$project" config --local core.hooksPath)" = .husky/_ ]
}

check_lint_reset() {
  mkdir -p "$project/node_modules/.bin"
  printf 'node_modules/\n' >> "$project/.git/info/exclude"
  printf '{}\n' > "$project/biome.json"
  printf '#!/bin/sh\ngit config core.hooksPath .husky/_\nexit %s\n' "$1" > "$project/node_modules/.bin/biome"
  chmod +x "$project/node_modules/.bin/biome"
  run_stop "$project" codex
  [ "$(git -C "$project" config --local core.hooksPath)" = .husky/_ ]
  assert_husky_block 0
  seed_record_intact "$project"
  run_stop "$project" codex
  if [ "$1" = 0 ]; then
    assert_husky_notice
    run_stop "$project" codex
    assert_husky_notice
  else
    jq -e '.decision == "block" and (.reason | startswith("lint (biome)"))' <<< "$output"
  fi
}

@test "a successful project check that resets hooks cannot leave a passing Stop receipt" {
  check_lint_reset 0
}

@test "a failed project check cannot hide a reset behind an ordinary lint failure" {
  check_lint_reset 1
}

@test "Stop leaves an independently managed Husky project and a custom owner path alone" {
  git -C "$project" config core.hooksPath custom-hooks
  run_stop "$project" claude
  [ "$status" -eq 0 ]
  [ "$(git -C "$project" config --local core.hooksPath)" = custom-hooks ]
  record_attachment "$project" false
  rmdir "$managed"
  HUSKY=1 husky_prepare "$project"
  run_stop "$project" claude
  [ "$status" -eq 0 ]
  [ "$(git -C "$project" config --local core.hooksPath)" = .husky/_ ]
}

@test "a reset is session scoped across edits and re-arms after a healthy observation" {
  HUSKY=1 husky_prepare "$project"
  run_stop "$project" pi
  assert_husky_block 0
  echo change > "$project/notes.md"
  run_stop "$project" pi
  assert_husky_notice
  run_stop "$project" pi session-b
  assert_husky_block 0
  run_stop "$project" pi
  assert_husky_notice
  git -C "$project" config core.hooksPath "$managed"
  run_stop "$project" pi
  [ "$status" -eq 0 ] && [ -z "$output" ] || false
  HUSKY=1 husky_prepare "$project"
  run_stop "$project" pi
  assert_husky_block 0
}

@test "Pi asks for an owner report without telling the agent to repair the reset" {
  HUSKY=1 husky_prepare "$project"
  run_stop "$project" pi
  assert_husky_block 0
  cd "$TRELLIS_ROOT/core-rules/pi/tests"
  TMPDIR="$sandbox" node --experimental-strip-types --input-type=module - "$(jq -r .reason <<< "$output")" <<'JS'
import assert from 'node:assert/strict';
import { deliveredFixture } from './delivered-fixture.mjs';
import { mockDispatchExec } from './dispatch-test-transport.mjs';
const f = await deliveredFixture();
for (const reason of [process.argv[2], 'lint (biome): failed']) {
  f.pi.exec = mockDispatchExec(async () => ({ code: 1, stderr: '', stdout: JSON.stringify({
    schema_version: 1, capability_status: 'enforced', decision: 'deny', reason: 'stop-verify: ' + reason
  }) }));
  const result = await f.fire('agent_before_settle', { entries: [], outcome: 'completed', context: {canContinue: true} });
  assert.equal(result.continue, true);
  const text = result.entries.at(-1).content;
  if (reason === process.argv[2]) {
    assert.doesNotMatch(text, /resolve the failure/i);
    assert.match(text, /report .*owner/i);
    assert.match(text, /do not repair/i);
  } else assert.match(text, /resolve the failure/i);
}
JS
}

@test "a symlink alone does not establish management" {
  record_attachment "$project" false
  mv "$managed" "$sandbox/other"
  ln -s "$sandbox/other" "$managed"
  HUSKY=1 husky_prepare "$project"
  run_stop "$project" claude
  [ "$status" -eq 0 ] && [ -z "$output" ]
}

@test "classic Husky and trailing slashes also displace the dispatcher" {
  for path in .husky .husky/_/; do
    git -C "$project" config core.hooksPath "$path"
    run_stop "$project" codex "$path"
    assert_husky_block 0
  done
}

# Exercise only the path probe so no other Stop member needs a home or Git.
run_probe() {
  sed -n '/^_sv_husky_markers() {/,/^}/p; /^_sv_check_husky_reset() {/,/^}/p' "$HOOKS_DIR/lib/stop-verify-core.sh" > "$sandbox/probe.sh"
  run /bin/bash -c '
    source "$1/lib/deps.sh"
    source "$3/probe.sh"
    PROJECT_DIR="$2"
    __se_sdir="" __se_harness=codex __se_session_key=default
    _sv_check_husky_reset
  ' _ "$HOOKS_DIR" "$project" "$sandbox"
  [ "$status" -eq 0 ]
  [ -z "$output" ] || { echo "$output"; false; }
}

@test "no home means no attempt to look up a checkout under /.trellis" {
  unset HOME TRELLIS_HOME
  printf '#!/bin/sh\ntouch "%s/probed"\n' "$sandbox" > "$sandbox/git"
  chmod +x "$sandbox/git"
  PATH="$sandbox:$PATH" run_probe
  [ ! -e "$sandbox/probed" ]
}

@test "a vanished Git common directory does not leak a cd error into Stop output" {
  cat > "$sandbox/git" <<'SH'
#!/bin/sh
case "$*" in
  *core.hooksPath*) echo .husky/_ ;;
  *--git-common-dir*) echo "$PWD/vanished" ;;
esac
SH
  chmod +x "$sandbox/git"
  PATH="$sandbox:$PATH" run_probe
}

@test "the standalone probe can hash a real checkout without a missing helper" {
  HUSKY=1 husky_prepare "$project"
  run_probe
}

@test "a trailing slash in TRELLIS_HOME still re-arms after recovery" {
  export TRELLIS_HOME="$TRELLIS_HOME/"
  HUSKY=1 husky_prepare "$project"
  run_stop "$project" pi
  assert_husky_block 0
  git -C "$project" config core.hooksPath "$managed"
  run_stop "$project" pi
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  HUSKY=1 husky_prepare "$project"
  run_stop "$project" pi
  assert_husky_block 0
}

@test "a restored dispatcher clears past sessions of only its checkout" {
  local dir="$TRELLIS_HOME/state/stop-verify" other
  other="$(sha_text unrelated)"
  mkdir -p "$dir/husky-advised.claude.0000000000000001.$checkout" \
    "$dir/husky-advised.pi.default.$checkout" "$dir/husky-advised.pi.default.$other" \
    "$dir/husky-advised.invalid.default.$checkout" "$dir/husky-advised.codex.default.$checkout"
  touch "$dir/husky-advised.codex.default.$checkout/keep"
  ln -s "$managed" "$dir/husky-advised.antigravity.default.$checkout"
  run_stop "$project" codex new-session
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -e "$dir/husky-advised.claude.0000000000000001.$checkout" ]
  [ ! -e "$dir/husky-advised.pi.default.$checkout" ]
  [ -d "$dir/husky-advised.pi.default.$other" ]
  [ -d "$dir/husky-advised.invalid.default.$checkout" ]
  [ -f "$dir/husky-advised.codex.default.$checkout/keep" ]
  [ -L "$dir/husky-advised.antigravity.default.$checkout" ]
  [ -d "$managed" ]
}

@test "a dispatcher belonging to another checkout cannot clear its live markers" {
  local dir="$TRELLIS_HOME/state/stop-verify" other sid
  other="$(sha_text unrelated)"
  sid="$(sha_text session-a)"
  mkdir -p "$dir/husky-advised.codex.${sid:0:16}.$other" "$TRELLIS_HOME/state/git-hooks/$other"
  git -C "$project" config core.hooksPath "$TRELLIS_HOME/state/git-hooks/$other"
  run_stop "$project" codex
  [ "$status" -eq 0 ]
  [ -d "$dir/husky-advised.codex.${sid:0:16}.$other" ]
}

@test "concurrent Stops expire only old markers and retain both live sessions during a reset" {
  local dir="$TRELLIS_HOME/state/stop-verify" other first second pid1 pid2
  first="$(sha_text first)"
  second="$(sha_text second)"
  other="$(sha_text unrelated)"
  mkdir -p "$dir/husky-advised.pi.${first:0:16}.$checkout" "$dir/husky-advised.codex.default.$other" \
    "$dir/husky-advised.claude.default.$checkout" "$dir/keep"
  perl -e 'utime(time, time - 31*86400, @ARGV) == @ARGV or die' \
    "$dir/husky-advised.pi.${first:0:16}.$checkout" "$dir/husky-advised.codex.default.$other" "$dir/keep"
  perl -e 'utime(time, time - 29*86400, @ARGV) == @ARGV or die' "$dir/husky-advised.claude.default.$checkout"
  HUSKY=1 husky_prepare "$project"
  export CLAUDE_PROJECT_DIR="$project" CODEX_PROJECT_DIR="$project" TRELLIS_HARNESS=pi
  /bin/bash "$CODEX_HOOKS_DIR/stop-verify.sh" <<< '{"session_id":"first"}' > "$sandbox/first" & pid1=$!
  /bin/bash "$CODEX_HOOKS_DIR/stop-verify.sh" <<< '{"session_id":"second"}' > "$sandbox/second" & pid2=$!
  wait "$pid1"
  wait "$pid2"
  jq -se 'length == 2 and all(.decision == "block" and (.reason | contains("Husky")))' "$sandbox/first" "$sandbox/second"
  [ -d "$dir/husky-advised.pi.${first:0:16}.$checkout" ]
  [ -d "$dir/husky-advised.pi.${second:0:16}.$checkout" ]
  [ -d "$dir/husky-advised.claude.default.$checkout" ]
  [ ! -e "$dir/husky-advised.codex.default.$other" ]
  [ -d "$dir/keep" ]
  run_stop "$project" pi first
  assert_husky_notice
}
