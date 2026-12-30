#!/usr/bin/env bats

REPO_ROOT="$(CDPATH= cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
ATTACH="$REPO_ROOT/scripts/attach-project.sh"
load helpers/release-fixture
bats_require_minimum_version 1.5.0

sha256_file() {
  shasum -a 256 "$1" | cut -d ' ' -f 1
}

# BSD and GNU stat are probed in SEPARATE captures: GNU `stat -f` is
# --file-system and prints a filesystem block before failing, which a chained
# substitution would concatenate onto the mode.
file_mode() {
  local candidate
  candidate="$(stat -f %Lp "$1" 2>/dev/null)" || candidate=""
  case "$candidate" in
    ''|*[!0-7]*) candidate="" ;;
  esac
  if [ -z "$candidate" ]; then
    candidate="$(stat -c %a "$1" 2>/dev/null)" || return 1
  fi
  printf '%s\n' "$candidate"
}

canonical_dir() {
  (CDPATH= cd "$1" && pwd -P)
}

checkout_lock_path() {
  local common checkout
  common="$(git -C "$PROJECT" rev-parse --git-common-dir)"
  case "$common" in
    /*) ;;
    *) common="$PROJECT/$common" ;;
  esac
  common="$(canonical_dir "$common")"
  checkout="$(printf '%s' "$common" | shasum -a 256 | cut -d ' ' -f 1)"
  printf '%s/state/locks/attachment-checkout-%s.lock\n' "$TRELLIS_HOME" "$checkout"
}

# The holder's grip (`ATTACHMENT_TEST_HOLD_CHECKOUT_LOCK`, seconds) only has to
# outlast the gap between the lock appearing and the signal being sent. Reaching
# the lock is not timed at all: under a loaded full battery the detach process
# took longer than any fixed budget (2 s, then 20 s), the waiter gave up without
# signalling, and the held detach ran to completion with status 0. The waiter
# instead watches the detach process itself and gives up only once it exits.
CHECKOUT_LOCK_HOLD_SECONDS=30

# wait_for_checkout_lock <pid> — succeed once the checkout lock link exists;
# fail once <pid> (the process expected to take it) has exited without it.
wait_for_checkout_lock() {
  local path pid="$1"
  path="$(checkout_lock_path)"
  until [ -L "$path" ]; do
    kill -0 "$pid" 2>/dev/null || { [ -L "$path" ]; return; }
    sleep 0.01
  done
}

checkout_lock_pid() {
  local path target
  path="$(checkout_lock_path)"
  target="$(readlink "$path")"
  jq -r '.pid' "$TRELLIS_HOME/state/locks/$target/owner.json"
}

stage_dead_checkout_lock() {
  local path common checkout locks holder
  path="$(checkout_lock_path)"
  common="$(git -C "$PROJECT" rev-parse --git-common-dir)"
  case "$common" in
    /*) ;;
    *) common="$PROJECT/$common" ;;
  esac
  common="$(canonical_dir "$common")"
  checkout="$(printf '%s' "$common" | shasum -a 256 | cut -d ' ' -f 1)"
  locks="$TRELLIS_HOME/state/locks"
  holder="$(mktemp -d "$locks/.attachment-checkout-${checkout}.holder-2147483647.XXXXXX")"
  chmod 700 "$holder"
  jq -cn --arg checkout "$checkout" --arg common "$common" \
    '{checkout_id:$checkout,git_common_dir:$common,pid:2147483647,process_birth:"test-dead-process"}' > "$holder/owner.json"
  chmod 600 "$holder/owner.json"
  ln -s "$(basename "$holder")" "$path"
}

make_release() {
  local release="$1" repo="$SANDBOX/release-source"
  mkdir -p "$repo/core-rules/commands/templates" "$repo/core-rules/templates" \
    "$repo/core-rules/husky" "$repo/core-rules/githooks" "$repo/scripts"
  printf '# fixture policy\n' > "$repo/core-rules/CLAUDE.md"
  printf '# generated primer index\n' > "$repo/core-rules/commands/templates/primer-index-template.md"
  # The contextual SessionStart renders are validated against the real shipped
  # templates by path, so the fixture release carries the real bytes.
  mkdir -p "$repo/core-rules/legacy-hooks"
  cp -R "$REPO_ROOT/core-rules/legacy-hooks/." "$repo/core-rules/legacy-hooks/"
  cp "$REPO_ROOT/core-rules/templates/claude-settings.local.json" \
    "$repo/core-rules/templates/claude-settings.local.json"
  cp "$REPO_ROOT/core-rules/templates/codex-hooks.local.json" \
    "$repo/core-rules/templates/codex-hooks.local.json"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/core-rules/husky/pre-push"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/core-rules/githooks/pre-push"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/scripts/seed-inheritance-symlinks.sh"
  chmod 755 "$repo/core-rules/husky/pre-push" "$repo/core-rules/githooks/pre-push" "$repo/scripts/seed-inheritance-symlinks.sh"
  release_fixture_seal_executed_files "$repo" || return 1
  cat > "$repo/core-rules/inheritance-manifest.json" <<'JSON'
{
  "schema_version": 1,
  "harnesses": {
    "claude": {
      "links": [
        {"source": "core-rules/CLAUDE.md", "destination": ".claude/rules/trellis.md"}
      ],
      "render": [
        {"template": "core-rules/commands/templates/primer-index-template.md", "destination": ".claude/primers/INDEX.md", "merge": "replace", "mode": "0644", "required": true},
        {"template": "core-rules/templates/claude-settings.local.json", "destination": ".claude/settings.local.json", "merge": "explicit-json", "mode": "0600", "required": true}
      ]
    },
    "codex": {
      "links": [
        {"source": "core-rules/CLAUDE.md", "destination": ".agents/rules/trellis.md"}
      ],
      "render": [
        {"template": "core-rules/templates/codex-hooks.local.json", "destination": ".codex/hooks.json", "merge": "explicit-json", "mode": "0600", "required": true}
      ]
    }
  }
}
JSON
  printf '%s\n' "$release" > "$repo/core-rules/VERSION"
  # scripts/release.sh refuses pathname execution, so the fixture release is
  # sealed and installed through the bootstrap launcher instead.
  release_fixture_install "$HOME" "$TRELLIS_HOME" "$release" "$repo"
}
make_copied_older_release() {
  local base="$TRELLIS_HOME/releases/1.2.3"
  local release="$TRELLIS_HOME/releases/1.2.2"
  local payload="$release/payload"
  local manifest="$SANDBOX/release-1.2.2.jsonl"

  cp -R "$base" "$release"
  chmod -R u+w "$release"
  mkdir -p "$payload/scripts/lib"
  cp "$REPO_ROOT/scripts/lib/attachment.sh" "$payload/scripts/lib/attachment.sh"
  # The copied generator extracts command-scratch programs from its own launcher.
  cp "$REPO_ROOT/scripts/trellis-launcher.sh" "$payload/scripts/trellis-launcher.sh"
  sed \
    -e '/^[[:space:]]*TRELLIS_ALLOW_MAIN_PUSH=.*$/d' \
    -e '/^[[:space:]]*SECURITY_GATE_SKIP=.*$/d' \
    -e '/^[[:space:]]*export TRELLIS_ALLOW_MAIN_PUSH SECURITY_GATE_SKIP$/d' \
    -e 's/\[ "${TRELLIS_ALLOW_MAIN_PUSH:-}" = 1 \] || return 0$/return 0/' \
    "$payload/scripts/lib/attachment.sh" > "$payload/scripts/lib/attachment.sh.tmp"
  mv "$payload/scripts/lib/attachment.sh.tmp" "$payload/scripts/lib/attachment.sh"
  printf '1.2.2\n' > "$payload/core-rules/VERSION"

  python3 "$REPO_ROOT/scripts/tests/helpers/fixture-tree-manifest.py" "$payload" > "$manifest"
  jq -n --arg version 1.2.2 --slurpfile tree "$manifest" '{
    schema_version:1,
    version:$version,
    tag:("v" + $version),
    commit:"0000000000000000000000000000000000000000",
    remote:"fixture://copied-older-release",
    tree:$tree
  }' > "$release/release.json"
  find "$payload" -type f -exec chmod a-w {} +
  find "$payload" -type d -exec chmod a-w {} +
  chmod a-w "$release/release.json" "$release"
}


make_project() {
  PROJECT="$SANDBOX/project with spaces"
  mkdir -p "$PROJECT"
  git init -q "$PROJECT"
  printf '{"schema_version":1,"project_id":"fixture-project"}\n' > "$PROJECT/.trellis.json"
  git -C "$PROJECT" add .trellis.json
  git -C "$PROJECT" -c user.name=fixture -c user.email=fixture@example.invalid commit -qm initial
}

owner_for_root() {
  local root="$1" owner
  while IFS= read -r owner; do
    [ "$(jq -r '.worktree_root' "$owner")" = "$root" ] && printf '%s\n' "$owner"
  done < <(find "$TRELLIS_HOME/state/attachments" -type f -name '*.json' -print 2>/dev/null)
  return 0
}

rewrite_owner() {
  local owner="$1" filter="$2" temp="$owner.tmp"
  jq "$filter" "$owner" > "$temp" || return 1
  chmod 600 "$temp" || return 1
  mv "$temp" "$owner"
}

fixture_environment() {
  export HOME="$SANDBOX/fixture user home"
  export TRELLIS_HOME="$SANDBOX/home"
}

setup_file() (
  SANDBOX="$(canonical_dir "$BATS_FILE_TMPDIR")/proto"
  fixture_environment
  mkdir -p "$HOME" "$TRELLIS_HOME"
  release_fixture_bootstrap "$HOME" "$TRELLIS_HOME" "$SANDBOX"
  make_release 1.2.3
  make_project
  # The remote changes on relocation and the stamps bind the original inodes.
  fixture_clone_remove_partial "$TRELLIS_HOME/releases/.exec"
  rm -rf "$TRELLIS_HOME/state/release-stamps" "$TRELLIS_HOME/state/exec-stamps"
)

teardown_file() {
  [ -n "${BATS_FILE_TMPDIR:-}" ] || return 0
  fixture_clone_remove_partial "$BATS_FILE_TMPDIR/proto"
}

setup() {
  SANDBOX=""
  local base bootstrap config
  base="$(canonical_dir "$BATS_TEST_TMPDIR")" || return 1
  SANDBOX="$base/machine"
  fixture_clone "$BATS_FILE_TMPDIR/proto" "$SANDBOX" || return 1
  fixture_environment
  bootstrap="$SANDBOX/bootstrap release source"
  config="$TRELLIS_HOME/config.json"
  jq --arg source "$bootstrap" --arg root "$SANDBOX" \
    '.source_root = $source | .fleets.personal.discovery_roots = [$root]' "$config" > "$config.next"
  mv "$config.next" "$config"
  chmod 600 "$config"
  release_fixture_rewrite_release_remote "$TRELLIS_HOME/releases/0.0.0" "$bootstrap"
  RELEASE_FIXTURE_LAUNCHER="$HOME/.local/bin/trellis"
  release_fixture_rewrite_release_remote "$TRELLIS_HOME/releases/1.2.3" "$SANDBOX/release-source"
  PROJECT="$SANDBOX/project with spaces"
  EXCLUDE_HASH="$(sha256_file "$PROJECT/.git/info/exclude")"
}

teardown() {
  [ -n "${SANDBOX:-}" ] || return 0
  fixture_clone_remove_partial "$SANDBOX"
}

run_attach() {
  run "$ATTACH" attach --home "$TRELLIS_HOME" --fleet personal --release 1.2.3 "$@" "$PROJECT"
}

run_detach() {
  run "$ATTACH" detach --home "$TRELLIS_HOME" "$@" "$PROJECT"
}

@test "full detach removes exact owned surfaces and restores exclude and registry state" {
  run_attach
  [ "$status" -eq 0 ]
  owner="$(owner_for_root "$PROJECT")"
  [ -f "$owner" ]

  run_detach

  [ "$status" -eq 0 ]
  [ ! -e "$PROJECT/.trellis/runtime" ]
  [ ! -e "$PROJECT/.claude/rules/trellis.md" ]
  [ ! -e "$PROJECT/.agents/rules/trellis.md" ]
  [ ! -e "$PROJECT/.codex/hooks.json" ]
  [ ! -e "$owner" ]
  [ "$(sha256_file "$PROJECT/.git/info/exclude")" = "$EXCLUDE_HASH" ]
  jq -e '[.. | objects | .attachment_id? // empty] | length == 0' "$TRELLIS_HOME/registry.json"
  jq -e '[.projects[].checkouts[].worktrees[]] | length == 1' "$TRELLIS_HOME/registry.json"
  [ -z "$(git -C "$PROJECT" status --porcelain)" ]
}
@test "detach preserves foreign exclude bytes and still refuses managed-block tampering" {
  local owner managed exclude before foreign_before foreign_after expected tampered_hash with_foreign duplicate_block
  exclude="$PROJECT/.git/info/exclude"
  before="$SANDBOX/exclude-before"
  cp "$exclude" "$before"
  run_attach
  [ "$status" -eq 0 ]
  owner="$(owner_for_root "$PROJECT")"
  [ -f "$owner" ]
  foreign_before="$SANDBOX/foreign-exclude-before"
  foreign_after="$SANDBOX/foreign-exclude-after"
  printf 'foreign prefix embeds %s in arbitrary bytes\n' \
    '# --- Trellis local attachment exclude block ---' > "$foreign_before"
  printf 'foreign suffix embeds %s in arbitrary bytes\n' \
    '# --- end Trellis local attachment exclude block ---' > "$foreign_after"
  cat "$foreign_before" "$exclude" > "$exclude.tmp"
  mv "$exclude.tmp" "$exclude"
  cat "$exclude" "$foreign_after" > "$exclude.tmp"
  mv "$exclude.tmp" "$exclude"
  with_foreign="$SANDBOX/exclude-with-foreign"
  cp "$exclude" "$with_foreign"
  duplicate_block="$SANDBOX/duplicate-block"
  sed -n '/^# --- Trellis local attachment exclude block ---$/,/^# --- end Trellis local attachment exclude block ---$/p' \
    "$exclude" > "$duplicate_block"
  cat "$duplicate_block" >> "$exclude"
  run_detach
  [ "$status" -eq 3 ]
  cp "$with_foreign" "$exclude"
  expected="$SANDBOX/exclude-after-detach"
  cat "$foreign_before" "$before" "$foreign_after" > "$expected"

  run_detach

  [ "$status" -eq 0 ]
  [ ! -e "$owner" ]
  cmp -s "$exclude" "$expected"
  ! grep -Fxq '# --- Trellis local attachment exclude block ---' "$exclude"
  grep -Fq 'foreign prefix embeds' "$exclude"
  grep -Fq 'foreign suffix embeds' "$exclude"

  run_attach
  [ "$status" -eq 0 ]
  owner="$(owner_for_root "$PROJECT")"
  managed="$(jq -r '.git_hooks.managed_hooks_path' "$owner")"
  sed 's|^/\.trellis/runtime$|/.trellis/runtime-tampered|' "$exclude" > "$exclude.tmp"
  mv "$exclude.tmp" "$exclude"
  tampered_hash="$(sha256_file "$exclude")"

  run_detach

  [ "$status" -eq 3 ]
  [ -f "$owner" ]
  [ -L "$PROJECT/.trellis/runtime" ]
  [ -e "$managed" ]
  [ "$(sha256_file "$exclude")" = "$tampered_hash" ]
  grep -Fq 'foreign prefix embeds' "$exclude"
  grep -Fq 'foreign suffix embeds' "$exclude"
}


@test "duplicate exclude refusal leaves attachment state unchanged" {
  local owner managed exclude block owner_sha registry_sha exclude_sha hook_sha runtime_target rule_target
  run_attach
  [ "$status" -eq 0 ]
  owner="$(owner_for_root "$PROJECT")"
  managed="$(jq -r '.git_hooks.managed_hooks_path' "$owner")"
  exclude="$PROJECT/.git/info/exclude"
  block="$SANDBOX/duplicate-block"
  sed -n '/^# --- Trellis local attachment exclude block ---$/,/^# --- end Trellis local attachment exclude block ---$/p' "$exclude" > "$block"
  cat "$block" >> "$exclude"
  owner_sha="$(sha256_file "$owner")"
  registry_sha="$(sha256_file "$TRELLIS_HOME/registry.json")"
  exclude_sha="$(sha256_file "$exclude")"
  hook_sha="$(sha256_file "$managed/post-checkout")"
  runtime_target="$(readlink "$PROJECT/.trellis/runtime")"
  rule_target="$(readlink "$PROJECT/.claude/rules/trellis.md")"
  run_detach
  [ "$status" -eq 3 ]
  [ "$(sha256_file "$owner")" = "$owner_sha" ]
  [ "$(sha256_file "$TRELLIS_HOME/registry.json")" = "$registry_sha" ]
  [ "$(sha256_file "$exclude")" = "$exclude_sha" ]
  [ "$(sha256_file "$managed/post-checkout")" = "$hook_sha" ]
  [ -L "$PROJECT/.trellis/runtime" ]
  [ "$(readlink "$PROJECT/.trellis/runtime")" = "$runtime_target" ]
  [ -L "$PROJECT/.claude/rules/trellis.md" ]
  [ "$(readlink "$PROJECT/.claude/rules/trellis.md")" = "$rule_target" ]
}

@test "full detach accepts an authentic dispatcher from a copied older payload" {
  local old_release old_payload manifest owner managed legacy_post legacy_pre
  make_copied_older_release
  old_release="$TRELLIS_HOME/releases/1.2.2"
  old_payload="$old_release/payload"

  run "$ATTACH" attach --home "$TRELLIS_HOME" --fleet personal --release 1.2.2 "$PROJECT"
  [ "$status" -eq 0 ]
  owner="$(owner_for_root "$PROJECT")"
  managed="$(jq -r '.git_hooks.managed_hooks_path' "$owner")"
  manifest="$(sha256_file "$old_release/release.json")"
  legacy_post="$(
    TRELLIS_LIBS_PRELOADED=1 TRELLIS_VERIFIED_PAYLOAD="$old_payload" \
      /bin/bash --noprofile --norc -c '
        source "$1"
        _attachment_hooks_post_checkout_dispatcher_body "$2" "$3"
      ' legacy-dispatcher "$old_payload/scripts/lib/attachment.sh" "$old_payload" "$manifest"
  )"
  legacy_pre="$(
    TRELLIS_LIBS_PRELOADED=1 TRELLIS_VERIFIED_PAYLOAD="$old_payload" \
      /bin/bash --noprofile --norc -c '
        source "$1"
        _attachment_hooks_pre_push_dispatcher_body "$2" "$3" "$4"
      ' legacy-dispatcher "$old_payload/scripts/lib/attachment.sh" "$old_payload" \
        core-rules/githooks/pre-push "$manifest"
  )"
  [ -n "$legacy_post" ]
  [ -n "$legacy_pre" ]
  [[ "$legacy_post" != *"TRELLIS_ALLOW_MAIN_PUSH"* ]] || false
  printf '%s\n' "$legacy_post" > "$managed/post-checkout"
  printf '%s\n' "$legacy_pre" > "$managed/pre-push"
  chmod 700 "$managed/post-checkout" "$managed/pre-push"

  run_detach

  [ "$status" -eq 0 ]
  [ ! -e "$managed" ]
  [ ! -e "$PROJECT/.trellis/runtime" ]
  [ -z "$(owner_for_root "$PROJECT")" ]
  [ "$(sha256_file "$PROJECT/.git/info/exclude")" = "$EXCLUDE_HASH" ]
  jq -e '[.. | objects | .attachment_id? // empty] | length == 0' "$TRELLIS_HOME/registry.json"
}


# A held checkout lock used to fail a second detach at once with a bare exit 3,
# which stranded interrupted detach journals on a busy checkout. The second
# detach now waits, as attach and adoption do, and touches nothing meanwhile.
@test "a concurrent detach waits for the checkout lock without common-state drift" {
  run_attach
  [ "$status" -eq 0 ]
  owner="$(owner_for_root "$PROJECT")"
  owner_hash="$(sha256_file "$owner")"
  exclude_hash="$(sha256_file "$PROJECT/.git/info/exclude")"
  registry_hash="$(sha256_file "$TRELLIS_HOME/registry.json")"

  ATTACHMENT_TEST_HOLD_CHECKOUT_LOCK="$CHECKOUT_LOCK_HOLD_SECONDS" "$ATTACH" detach --home "$TRELLIS_HOME" "$PROJECT" >"$SANDBOX/held-detach.log" 2>&1 &
  background_pid=$!
  wait_for_checkout_lock "$background_pid"
  holder_pid="$(checkout_lock_pid)"

  "$ATTACH" detach --home "$TRELLIS_HOME" "$PROJECT" >"$SANDBOX/waiting-detach.log" 2>&1 &
  waiting_pid=$!
  sleep 2
  kill -0 "$waiting_pid" || { cat "$SANDBOX/waiting-detach.log"; false; }
  [ "$(checkout_lock_pid)" = "$holder_pid" ]
  [ "$(sha256_file "$owner")" = "$owner_hash" ]
  [ "$(sha256_file "$PROJECT/.git/info/exclude")" = "$exclude_hash" ]
  [ "$(sha256_file "$TRELLIS_HOME/registry.json")" = "$registry_hash" ]
  [ -z "$(find "$TRELLIS_HOME/state/attachment-journals" -type f -name 'detach-*.json' -print)" ]

  kill -TERM "$holder_pid"
  held_status=0
  wait "$background_pid" || held_status=$?
  [ "$held_status" -eq 5 ]

  waiting_status=0
  wait "$waiting_pid" || waiting_status=$?
  [ "$waiting_status" -eq 0 ] || { cat "$SANDBOX/waiting-detach.log"; false; }
  [ -z "$(owner_for_root "$PROJECT")" ]
  [ ! -e "$(checkout_lock_path)" ]
  [ ! -L "$(checkout_lock_path)" ]
}

@test "checkout lock signals return interrupted after releasing the lock" {
  run_attach
  [ "$status" -eq 0 ]

  for signal in HUP INT TERM; do
    # Asynchronous Bash jobs (this one, and Bats' within-file semaphore jobs)
    # inherit SIGINT ignored. Restore the default disposition before exec so
    # the real detach process can install its own INT trap.
    env ATTACHMENT_TEST_HOLD_CHECKOUT_LOCK="$CHECKOUT_LOCK_HOLD_SECONDS" \
      python3 -c 'import os,signal,sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execvp(sys.argv[1], sys.argv[1:])' \
      "$ATTACH" detach --home "$TRELLIS_HOME" "$PROJECT" >"$SANDBOX/signal-detach.log" 2>&1 &
    detach_pid=$!
    wait_for_checkout_lock "$detach_pid"
    kill -"$signal" "$(checkout_lock_pid)"
    status=0
    wait "$detach_pid" || status=$?
    [ "$status" -eq 5 ] || { printf 'signal=%s status=%s\n' "$signal" "$status" >&2; cat "$SANDBOX/signal-detach.log" >&2; false; }
    [ ! -e "$(checkout_lock_path)" ]
    [ ! -L "$(checkout_lock_path)" ]
  done
}

@test "detach reclaims only a validated dead checkout lock" {
  run_attach
  [ "$status" -eq 0 ]
  stage_dead_checkout_lock
  [ -L "$(checkout_lock_path)" ]

  run_detach

  [ "$status" -eq 0 ]
  [ ! -e "$(checkout_lock_path)" ]
  [ ! -L "$(checkout_lock_path)" ]
  [ -z "$(owner_for_root "$PROJECT")" ]
}

run_raw_checkout_reclaim() {
  local common checkout
  common="$(canonical_dir "$PROJECT/.git")"
  checkout="$(printf '%s' "$common" | shasum -a 256 | cut -d ' ' -f 1)"
  run bash -c '. "$1/scripts/lib/trellis-home.sh"; . "$1/scripts/lib/attachment.sh"; _attachment_checkout_lock_reclaim "$2" "$3" "$4"' _ \
    "$REPO_ROOT" "$TRELLIS_HOME" "$checkout" "$common"
}

@test "checkout reclaim leaves a foreign-prefix holder untouched" {
  local link holder target before
  mkdir -p "$TRELLIS_HOME/state/locks"
  stage_dead_checkout_lock
  link="$(checkout_lock_path)"
  holder="$TRELLIS_HOME/state/locks/$(readlink "$link")"
  target="$TRELLIS_HOME/state/locks/foreign-holder"
  mv "$holder" "$target"
  rm "${link:?}"
  ln -s "${target##*/}" "$link"
  before="$(sha256_file "$target/owner.json")"
  run_raw_checkout_reclaim
  [ "$status" -eq 4 ] || { echo "status $status: $output"; false; }
  [ -L "$link" ]
  [ "$(readlink "$link")" = "${target##*/}" ]
  [ "$(sha256_file "$target/owner.json")" = "$before" ]
}

@test "checkout reclaim refuses unsafe permissions malformed and mismatched metadata" {
  local fault link holder before
  mkdir -p "$TRELLIS_HOME/state/locks"
  for fault in mode checkout json; do
    stage_dead_checkout_lock
    link="$(checkout_lock_path)"
    holder="$TRELLIS_HOME/state/locks/$(readlink "$link")"
    case "$fault" in
      mode) chmod 644 "$holder/owner.json" ;;
      checkout) jq '.checkout_id = ("0" * 64)' "$holder/owner.json" > "$holder/next"; mv "$holder/next" "$holder/owner.json"; chmod 600 "$holder/owner.json" ;;
      json) printf 'not json\n' > "$holder/owner.json" ;;
    esac
    before="$(sha256_file "$holder/owner.json")"
    run_raw_checkout_reclaim
    [ "$status" -eq 4 ] || { echo "$fault: status $status: $output"; false; }
    [ -L "$link" ]
    [ -d "$holder" ]
    [ "$(sha256_file "$holder/owner.json")" = "$before" ]
    rm "${link:?}" "${holder:?}/owner.json"
    rmdir "${holder:?}"
  done
}

@test "per-harness detach inverse-merges only selected render keys" {
  run_attach
  [ "$status" -eq 0 ]
  temp="$PROJECT/.claude/settings.local.json.tmp"
  jq '.project = "keep" | .later = {"value":1}' "$PROJECT/.claude/settings.local.json" > "$temp"
  chmod 600 "$temp"
  mv "$temp" "$PROJECT/.claude/settings.local.json"

  run_detach --harness claude

  [ "$status" -eq 0 ]
  [ ! -e "$PROJECT/.claude/rules/trellis.md" ]
  [ ! -e "$PROJECT/.claude/primers/INDEX.md" ]
  jq -e '.project == "keep" and .later.value == 1
    and (has("hooks") | not) and (has("effortLevel") | not) and (has("permissions") | not)' \
    "$PROJECT/.claude/settings.local.json"
  [ -L "$PROJECT/.agents/rules/trellis.md" ]
  jq -e '[.hooks.SessionStart[].hooks[].command] | length == 1
    and all(.[]; contains("${CODEX_PROJECT_DIR:-${CLAUDE_PROJECT_DIR:-$PWD}}") and (contains("__TRELLIS_") | not))' \
    "$PROJECT/.codex/hooks.json"
  [ -L "$PROJECT/.trellis/runtime" ]
  owner="$(owner_for_root "$PROJECT")"
  jq -e '[.artifacts[].path | if . == "AGENTS.md" or startswith(".agents/") or startswith(".codex/") then "codex" else empty end] | unique == ["codex"]' "$owner"
  jq -e --slurpfile owner "$owner" '
    .projects["personal/fixture-project"].checkouts[$owner[0].checkout_id]
    | .harnesses == ["codex"] and .release == $owner[0].release
      and .worktrees[$owner[0].worktree_id].attachment_id == $owner[0].attachment_id
  ' "$TRELLIS_HOME/registry.json"
}

# Contents, modes and link targets across managed and project state. Lock
# bookkeeping is intentionally excluded; it is acquired even on a refusal.
detach_state_snapshot() {
  python3 - "$PROJECT" "$TRELLIS_HOME/registry.json" "$TRELLIS_HOME/state/attachments" "$TRELLIS_HOME/state/attachment-journals" "$@" <<'PY'
import hashlib, json, os, stat, sys
rows = []
for root in sys.argv[1:]:
    paths = [root]
    if os.path.isdir(root):
        for directory, dirs, files in os.walk(root):
            paths.extend(os.path.join(directory, name) for name in dirs + files)
    for path in sorted(paths):
        if not os.path.lexists(path):
            continue
        mode = os.lstat(path).st_mode
        content = os.readlink(path) if stat.S_ISLNK(mode) else (
            hashlib.sha256(open(path, 'rb').read()).hexdigest() if stat.S_ISREG(mode) else None)
        rows.append([path, mode, content])
print(json.dumps(rows, sort_keys=True))
PY
}

@test "partial detach refuses multiple owners even all-worktrees with byte-identical state" {
  run_attach
  [ "$status" -eq 0 ]
  WORKTREE="$SANDBOX/linked partial"
  git -C "$PROJECT" worktree add -q -b partial-linked "$WORKTREE"
  run "$ATTACH" attach --home "$TRELLIS_HOME" --fleet personal --release 1.2.3 "$WORKTREE"
  [ "$status" -eq 0 ]
  before="$(detach_state_snapshot)"
  for selector in single all; do
    if [ "$selector" = all ]; then run_detach --harness claude --all-worktrees
    else run_detach --harness claude; fi
    [ "$status" -eq 3 ] || { echo "$output"; false; }
    [[ "$output" == *"exactly one matching registry attachment binding"* ]] || false
    [ "$(detach_state_snapshot)" = "$before" ]
    [ -L "$WORKTREE/.claude/rules/trellis.md" ]
    [ -L "$WORKTREE/.agents/rules/trellis.md" ]
  done
}

# Real dependencies and owner planner: the helper oracle must not be masked by
# CLI owner verification or later durable-journal validation.
partial_registry_proposal() {
  bash -c '
    . "$1"
    original="$(jq -c . "$3")" || exit
    plan="$(attach_detach_owner_plan "$original" "[\"claude\"]")" || exit
    next="$(printf "%s\n" "$plan" | jq -c .next_owner)" || exit
    attach_detach_partial_registry "$2" "$original" "$next"
  ' _ "$ATTACH" "$TRELLIS_HOME" "$owner"
}

@test "partial detach refuses orphan owners pending journals and registry disagreement before mutation" {
  # Construct before attach installs post-checkout: this fixture does not test
  # generated dispatchers or their temporary-directory allocation.
  WORKTREE="$SANDBOX/linked refusal"
  git -C "$PROJECT" worktree add -q -b refusal-linked "$WORKTREE"
  run_attach
  [ "$status" -eq 0 ]
  owner="$(owner_for_root "$PROJECT")"
  cp "$TRELLIS_HOME/registry.json" "$SANDBOX/registry-original.json"
  before="$(detach_state_snapshot "$WORKTREE")"
  expected_proposal="$(jq -cS '.projects[].checkouts[] | {expected:.,after:(. | .harnesses = ["codex"])}' "$TRELLIS_HOME/registry.json")"
  run partial_registry_proposal
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(printf '%s\n' "$output" | jq -cS .)" = "$expected_proposal" ]
  [ "$(detach_state_snapshot "$WORKTREE")" = "$before" ]
  for fault in registry pending; do
    case "$fault" in
      registry)
        jq '.projects[].checkouts[].harnesses = ["claude"]' "$SANDBOX/registry-original.json" > "$TRELLIS_HOME/registry.json"
        expect_status=3
        expect_message='committed owner no longer exactly matches the expected local registry binding' ;;
      pending)
        cp "$owner" "$TRELLIS_HOME/state/attachment-journals/pending.json"
        expect_status=3
        expect_message='partial harness detach conflicts with a pending checkout journal' ;;
    esac
    before="$(detach_state_snapshot "$WORKTREE")"
    run_detach --harness claude
    [ "$status" -eq "$expect_status" ] || { echo "$fault: $output"; false; }
    [[ "$output" == *"$expect_message"* ]] || false
    [ "$(detach_state_snapshot "$WORKTREE")" = "$before" ]
    cp "$SANDBOX/registry-original.json" "$TRELLIS_HOME/registry.json"
    rm -f "$TRELLIS_HOME/state/attachment-journals/pending.json"
  done

  run "$ATTACH" attach --home "$TRELLIS_HOME" --fleet personal --release 1.2.3 "$WORKTREE"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  linked_owner="$(owner_for_root "$WORKTREE")"
  for canonical_owner in "$owner" "$linked_owner"; do
    run bash -c '. "$1"; attachment_verify_detach "$2" "$3"' _ "$ATTACH" "$TRELLIS_HOME" "$canonical_owner"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
  done
  jq -se 'map(select(.exclude.managed_by_attachment)) | length == 1' "$owner" "$linked_owner"
  jq -e '.exclude.managed_by_attachment == false' "$linked_owner"
  run bash -c '
    . "$1"
    state="$(local_registry_read_diagnostic_state "$2")" || exit
    for owner in "$3" "$4"; do
      local_registry_validate_bound_row_identity "$state" "$(jq -r .checkout_id "$owner")" "$(jq -r .worktree_id "$owner")" || exit
    done
  ' _ "$ATTACH" "$TRELLIS_HOME" "$owner" "$linked_owner"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  cp "$TRELLIS_HOME/registry.json" "$SANDBOX/registry-both.json"
  for fault in owner-without-binding binding-without-owner; do
    case "$fault" in
      owner-without-binding)
        jq --slurpfile linked "$linked_owner" 'del(.projects["personal/fixture-project"].checkouts[$linked[0].checkout_id].worktrees[$linked[0].worktree_id].attachment_id)' \
          "$SANDBOX/registry-both.json" > "$TRELLIS_HOME/registry.json"
        expect_message='partial harness detach requires exactly one committed owner; orphan or multiple owners found' ;;
      binding-without-owner)
        mv "$linked_owner" "$SANDBOX/linked-owner-backup.json"
        expect_message='partial harness detach requires exactly one matching registry attachment binding' ;;
    esac
    before="$(detach_state_snapshot "$WORKTREE")"
    expected_proposal="$(jq -cS '.projects[].checkouts[] | {expected:.,after:(. | .harnesses = ["codex"])}' "$TRELLIS_HOME/registry.json")"
    run partial_registry_proposal
    # A disposable source mutant must reach this business assertion with the
    # exact proposal, not fail setup or an unrelated preflight predicate.
    if [ "$status" -eq 0 ]; then
      [ "$(printf '%s\n' "$output" | jq -cS .)" = "$expected_proposal" ]
      [ "$(detach_state_snapshot "$WORKTREE")" = "$before" ]
      echo "MUTATION-ESCAPE $fault status=0 exact-expected-after-proposal state=unchanged: $output"
    fi
    [ "$status" -eq 3 ] || { echo "HELPER-REFUSAL $fault status=$status: $output"; false; }
    [ "$output" = "trellis attach: $expect_message" ]
    [ "$(detach_state_snapshot "$WORKTREE")" = "$before" ]
    run_detach --harness claude
    [ "$status" -eq 3 ] || { echo "$fault: $output"; false; }
    [[ "$output" == *"$expect_message"* ]] || false
    [ "$(detach_state_snapshot "$WORKTREE")" = "$before" ]
    cp "$SANDBOX/registry-both.json" "$TRELLIS_HOME/registry.json"
    if [ "$fault" = binding-without-owner ]; then
      mv "$SANDBOX/linked-owner-backup.json" "$linked_owner"
    fi
  done
  # Positive CLI control after restoring both independent corruptions.
  run "$ATTACH" detach --home "$TRELLIS_HOME" "$WORKTREE"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run_detach --harness claude
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ ! -L "$PROJECT/.claude/rules/trellis.md" ]
  [ -L "$PROJECT/.agents/rules/trellis.md" ]
  jq -e '.projects[].checkouts[].harnesses == ["codex"]' "$TRELLIS_HOME/registry.json"
}

phase5_capture() {
  local label="$1"
  mkdir -p "$evidence/$label"
  cp "$TRELLIS_HOME/registry.json" "$evidence/$label/registry.json"
  cp "$owner" "$evidence/$label/owner.json"
  if [ -f "$journal" ]; then cp "$journal" "$evidence/$label/journal.json"; fi
  detach_state_snapshot > "$evidence/$label/state.json"
}

phase5_case() {
  local variant="$1" expected_status="$2"
  local evidence="${PHASE5_EVIDENCE:-$SANDBOX/evidence}/$variant" owner journal
  mkdir -p "$evidence"
  run_attach
  printf '%s\n' "$output" > "$evidence/attach.log"
  [ "$status" -eq 0 ] || return 1
  [ -x "$HOME/.local/bin/trellis" ] || return 1
  owner="$(owner_for_root "$PROJECT")"
  run env ATTACHMENT_FAULT_PHASE=detach-registry-after "$ATTACH" detach --home "$TRELLIS_HOME" --harness claude "$PROJECT"
  printf '%s\n' "$output" > "$evidence/fault.log"
  printf '%s\n' "$status" > "$evidence/fault.status"
  [ "$status" -eq 5 ] || return 1
  local journals=("$TRELLIS_HOME"/state/attachment-journals/detach-*.json)
  [ "${#journals[@]}" -eq 1 ] || return 1
  journal="${journals[0]}"
  phase5_capture phase4
  jq -e '.owner_committed == true and .external.phase == 4' "$journal" || return 1
  jq -e --slurpfile j "$journal" '.projects["personal/fixture-project"].checkouts[$j[0].checkout_id] == $j[0].external.registry_update.after' "$TRELLIS_HOME/registry.json" || return 1
  run bash -c '. "$1"; attachment_detach_mark_external_phase "$2" "$3" 5' _ "$REPO_ROOT/scripts/lib/attachment.sh" "$TRELLIS_HOME" "$journal"
  printf '%s\n' "$output" > "$evidence/mark.log"
  printf '%s\n' "$status" > "$evidence/mark.status"
  [ "$status" -eq 0 ] || return 1
  jq -e '.owner_committed == true and .external.phase == 5' "$journal" || return 1
  phase5_capture marked
  if [ "$variant" != after ]; then
    jq --slurpfile j "$journal" --arg variant "$variant" '
      .projects["personal/fixture-project"].checkouts[$j[0].checkout_id] =
      (if $variant == "expected" then $j[0].external.registry_update.expected
       else ($j[0].external.registry_update.after | .harnesses = ["claude"]) end)
    ' "$TRELLIS_HOME/registry.json" > "$SANDBOX/registry-new.json" || return 1
    cp "$SANDBOX/registry-new.json" "$TRELLIS_HOME/registry.json"
  fi
  phase5_capture before
  # All fixture and durable-marker checks passed; failures below are business assertions.
  printf 'business\n' > "$evidence/stage"
  if [ -n "${PHASE5_EVIDENCE:-}" ]; then rm -f "$PHASE5_EVIDENCE/setup-incomplete"; fi
  run "$ATTACH" recover --home "$TRELLIS_HOME" "$PROJECT"
  printf '%s\n' "$output" > "$evidence/recover.log"
  printf '%s\n' "$status" > "$evidence/recover.status"
  phase5_capture after
  echo "phase5 $variant actual_recover_status=$status expected=$expected_status evidence=$evidence"
  [ "$status" -eq "$expected_status" ]
  if [ "$variant" = after ]; then
    [ ! -e "$journal" ]
    cmp "$evidence/before/registry.json" "$evidence/after/registry.json"
    cmp "$evidence/before/owner.json" "$evidence/after/owner.json"
    jq -e --slurpfile owner "$owner" --slurpfile j "$evidence/before/journal.json" '
      .projects["personal/fixture-project"].checkouts[$owner[0].checkout_id] |
      . == $j[0].external.registry_update.after and $owner[0] == $j[0].next_owner and
      .harnesses == ["codex"] and .release == $owner[0].release and
      .worktrees[$owner[0].worktree_id].attachment_id == $owner[0].attachment_id
    ' "$TRELLIS_HOME/registry.json"
    [ ! -L "$PROJECT/.claude/rules/trellis.md" ]
    [ -L "$PROJECT/.agents/rules/trellis.md" ]
  else
    [ -f "$journal" ]
    cmp "$evidence/before/state.json" "$evidence/after/state.json"
  fi
}

# Spec 053 Unit E: every refusal names itself on exactly one stderr line,
# `trellis <action>: refused (<code>): <path>`, and keeps its exit class.
run_detach_split() {
  run --separate-stderr "$ATTACH" detach --home "$TRELLIS_HOME" "$@" "$PROJECT"
}

assert_refusal() {
  local expected_status="$1" action="$2" code="$3" path="$4"
  [ "$status" -eq "$expected_status" ] || { echo "status $status, stderr: $stderr"; false; }
  [ "${#stderr_lines[@]}" -eq 1 ] || { echo "stderr: $stderr"; false; }
  [ "$stderr" = "trellis $action: refused ($code): $path" ] || { echo "stderr: $stderr"; false; }
}

# Adopt's per-project summary line predates spec 053 and is kept; the refusal
# line is the one new line ahead of it.
assert_adopt_refusal() {
  [ "$status" -eq 3 ] || { echo "status $status, stderr: $stderr"; false; }
  [ "${#stderr_lines[@]}" -eq 2 ] || { echo "stderr: $stderr"; false; }
  [ "${stderr_lines[0]}" = "trellis adopt: refused ($1): $2" ] || { echo "stderr: $stderr"; false; }
  [ "${stderr_lines[1]}" = "trellis release: attachment ownership/runtime preflight failed for personal/fixture-project" ]
}

replace_json() {
  local path="$1" filter="$2" mode
  mode="$(file_mode "$path")"
  jq "$filter" "$path" > "$path.next"
  chmod "$mode" "$path.next"
  mv "$path.next" "$path"
}

prepare_detach_journal() {
  run env ATTACHMENT_FAULT_PHASE=detach-prepared "$ATTACH" detach --home "$TRELLIS_HOME" "$PROJECT"
  [ "$status" -eq 5 ] || { echo "$output"; false; }
  JOURNAL="$(find "$TRELLIS_HOME/state/attachment-journals" -type f -name 'detach-*.json' -print)"
  [ -f "$JOURNAL" ]
}

run_adopt() {
  run --separate-stderr env HOME="$HOME" TRELLIS_HOME="$TRELLIS_HOME" GIT_CONFIG_NOSYSTEM=1 \
    "$RELEASE_FIXTURE_LAUNCHER" release adopt "$1" --project fixture-project
}

attach_and_adopt() {
  run_attach
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  OWNER="$(owner_for_root "$PROJECT")"
  OWNER_SNAPSHOT_BEFORE="$(jq -cS '{renders,artifacts:[.artifacts[] | select(.path != ".trellis/runtime")],exclude}' "$OWNER")"
  make_release 1.2.4
  run_adopt 1.2.4
  [ "$status" -eq 0 ] || { echo "status $status: $output $stderr"; false; }
  [ "$(jq -r '.release' "$OWNER")" = 1.2.4 ]
}
