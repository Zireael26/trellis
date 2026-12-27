#!/usr/bin/env bats

REPO_ROOT="$(CDPATH= cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
ATTACH="$REPO_ROOT/scripts/attach-project.sh"
FIXTURES="$REPO_ROOT/scripts/tests/fixtures/local-fleets"
load helpers/release-fixture

sha256_file() {
  local output
  output="$(shasum -a 256 "$1")" || return 1
  case "$output" in \\*) output=${output:1} ;; esac
  printf '%s\n' "${output%% *}"
}

canonical_dir() {
  (CDPATH= cd "$1" && pwd -P)
}

# The BSD and GNU stat forms must be captured SEPARATELY: GNU `stat -f` is
# --file-system, so it prints a whole filesystem block on stdout before failing
# on the format operand, and a chained substitution hands that block back as the
# "identity". Shape-check the BSD result rather than trusting exit status alone.
fixture_dev_ino() {
  local path="$1" candidate
  candidate="$(/usr/bin/stat -f '%d:%i' "$path" 2>/dev/null)" || candidate=""
  case "$candidate" in
    *[!0-9:]*|*:*:*|:*|*:|'') candidate="" ;;
    *:*) ;;
    *) candidate="" ;;
  esac
  if [ -z "$candidate" ]; then
    candidate="$(/usr/bin/stat -c '%d:%i' "$path" 2>/dev/null)" || return 1
  fi
  printf '%s\n' "$candidate"
}

# GNU `stat -f` is --file-system and prints a filesystem block before failing on
# the format operand, so shape-check the BSD result before trusting it.
fixture_mode() {
  local path="$1" candidate
  candidate="$(/usr/bin/stat -f '%Lp' "$path" 2>/dev/null)" || candidate=""
  case "$candidate" in
    ''|*[!0-7]*) candidate="" ;;
  esac
  if [ -z "$candidate" ]; then
    candidate="$(/usr/bin/stat -c '%a' "$path" 2>/dev/null)" || return 1
  fi
  printf '%s\n' "$candidate"
}

# Retain a regression check for the retired release-store scratch namespace.
release_verify_scratch() {
  find "$TRELLIS_HOME/releases" -maxdepth 1 -name '.tmp.*.verify.*' -print 2>/dev/null
}

command_scratch() {
  find "$TRELLIS_HOME/state/scratch" -mindepth 1 -maxdepth 1 -name '.cmd.*' -print 2>/dev/null
}

ambient_verify_scratch() {
  find "${TMPDIR:-/tmp}" /tmp -maxdepth 1 -name 'trellis-release-verify.*' -print 2>/dev/null
}

release_tree_state() {
  local entry
  find "$TRELLIS_HOME/releases/1.2.3" | sort | while IFS= read -r entry; do
    if [ -f "$entry" ] && [ ! -L "$entry" ]; then
      printf '%s\t%s\t%s\n' "${entry#"$TRELLIS_HOME/"}" "$(fixture_mode "$entry")" "$(sha256_file "$entry")"
    else
      printf '%s\t%s\t-\n' "${entry#"$TRELLIS_HOME/"}" "$(fixture_mode "$entry")"
    fi
  done
}

bootstrap_release_admin() {
  local bootstrap="$SANDBOX/bootstrap release source ${TRELLIS_HOME##*/}" config user_home trellis_home
  mkdir -p "$HOME/.local/bin" "$TRELLIS_HOME" "$bootstrap/scripts"
  user_home="$(canonical_dir "$HOME")"
  trellis_home="$(canonical_dir "$TRELLIS_HOME")"
  HOME="$user_home"
  TRELLIS_HOME="$trellis_home"
  export HOME TRELLIS_HOME
  chmod 700 "$HOME" "$TRELLIS_HOME"
  cp "$REPO_ROOT/scripts/trellis-launcher.sh" "$HOME/.local/bin/trellis"
  chmod 755 "$HOME/.local/bin/trellis"
  cp "$REPO_ROOT/scripts/trellis" "$bootstrap/scripts/trellis"
  cp "$REPO_ROOT/scripts/release.sh" "$bootstrap/scripts/release.sh"
  cp "$REPO_ROOT/scripts/attach-project.sh" "$bootstrap/scripts/attach-project.sh"
  # The verified release bundle regenerates managed dispatchers with its own
  # launcher's scratch emitters, not the installed launcher under HOME.
  cp "$REPO_ROOT/scripts/trellis-launcher.sh" "$bootstrap/scripts/trellis-launcher.sh" || return 1
  cp -R "$REPO_ROOT/scripts/lib" "$bootstrap/scripts/lib"
  chmod 755 "$bootstrap/scripts/trellis" "$bootstrap/scripts/release.sh" "$bootstrap/scripts/trellis-launcher.sh" || return 1
  mkdir -p "$bootstrap/core-rules"
  printf '0.0.0\n' > "$bootstrap/core-rules/VERSION"
  (
    cd "$bootstrap" || exit 1
    git init -q
    git config user.email fixture@example.invalid
    git config user.name Fixture
    git config commit.gpgsign false
    git config tag.gpgSign false
    git add core-rules scripts
    git commit -qm bootstrap
    git tag -a v0.0.0 -m bootstrap
  )
  bootstrap="$(canonical_dir "$bootstrap")"
  TRELLIS_HOME="$TRELLIS_HOME" bash -c \
    '. "$1"; release_store_install "$2" "$3" "" >/dev/null' \
    attach-release-bootstrap "$REPO_ROOT/scripts/lib/release-store.sh" 0.0.0 "$bootstrap"
  config="$TRELLIS_HOME/config.json"
  jq -n --arg source "$bootstrap" --arg root "$SANDBOX" '{
    schema_version:1,
    source_root:$source,
    release_remote:"fixture://bootstrap",
    active_cli_release:"0.0.0",
    default_fleet:"personal",
    fleets:{personal:{discovery_roots:[$root]}}
  }' > "$config"
  chmod 600 "$config"
}

make_release() {
  local release="$1" growth="${2:-}" repo="$SANDBOX/release-source"
  mkdir -p "$repo/core-rules/husky" "$repo/core-rules/githooks" "$repo/scripts"
  printf '# fixture policy\n' > "$repo/core-rules/CLAUDE.md"
  cat > "$repo/core-rules/husky/pre-push" <<'SH'
#!/usr/bin/env bash
refs="$(cat)"
printf 'fixture husky carrier: %s\n' "$refs" >&2
status="$(git config --local --get trellis.fixture-carrier-status 2>/dev/null || printf 0)"
exit "$status"
SH
  cat > "$repo/core-rules/githooks/pre-push" <<'SH'
#!/usr/bin/env bash
refs="$(cat)"
printf 'fixture githooks carrier: %s\n' "$refs" >&2
status="$(git config --local --get trellis.fixture-carrier-status 2>/dev/null || printf 0)"
exit "$status"
SH
  cat > "$repo/scripts/seed-inheritance-symlinks.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod 755 "$repo/core-rules/husky/pre-push" "$repo/core-rules/githooks/pre-push" "$repo/scripts/seed-inheritance-symlinks.sh"
  # Post-checkout hash-checks every payload file its reconcile runs and refuses
  # a release that lacks one. The stub seed stays the reconcile; these copies
  # only satisfy that check.
  local path
  while IFS= read -r path; do
    [ "$path" != scripts/seed-inheritance-symlinks.sh ] || continue
    mkdir -p "$repo/${path%/*}"
    cp "$REPO_ROOT/$path" "$repo/$path"
  done < <(sed -n '/^  local -a paths=($/,/^  )$/p' "$REPO_ROOT/scripts/lib/attachment.sh" | sed '1d;$d;s/^ *//')
  # Pre-push runs the payload's deferred attachment checks before the carrier
  # and refuses a payload without them. This stub reports ok; the real checks
  # are covered by attach-postjob.bats.
  mkdir -p "$repo/scripts/lib"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/scripts/lib/attach-postjob.sh"
  chmod 755 "$repo/scripts/lib/attach-postjob.sh"
  cat > "$repo/core-rules/inheritance-manifest.json" <<'JSON'
{
  "schema_version": 1,
  "harnesses": {
    "claude": {
      "links": [
        {"source": "core-rules/CLAUDE.md", "destination": ".claude/rules/trellis.md"}
      ],
      "render": []
    },
    "codex": {
      "links": [
        {"source": "core-rules/CLAUDE.md", "destination": ".agents/rules/trellis.md"}
      ],
      "render": []
    }
  }
}
JSON
  if [ "$growth" = native-growth ]; then
    printf '# newly selected native leaf\n' > "$repo/core-rules/native-added.md"
    jq '.harnesses.codex.links += [{source:"core-rules/native-added.md",destination:".codex/hooks/native-added.md"}]' \
      "$repo/core-rules/inheritance-manifest.json" > "$repo/core-rules/manifest.next"
    mv "$repo/core-rules/manifest.next" "$repo/core-rules/inheritance-manifest.json"
  elif [ "$growth" = native-retired ]; then
    # The release retires the codex rules leaf, as 1.3.12 retired grok-ro/rw.
    printf '# newly selected native leaf\n' > "$repo/core-rules/native-added.md"
    jq '.harnesses.codex.links = [{source:"core-rules/native-added.md",destination:".codex/hooks/native-added.md"}]' \
      "$repo/core-rules/inheritance-manifest.json" > "$repo/core-rules/manifest.next"
    mv "$repo/core-rules/manifest.next" "$repo/core-rules/inheritance-manifest.json"
  fi
  printf '%s\n' "$release" > "$repo/core-rules/VERSION"
  (
    cd "$repo" || exit 1
    git init -q
    git config user.email fixture@example.invalid
    git config user.name Fixture
    git add core-rules scripts
    git commit -qm release
    git tag -a "v$release" -m release
  )
  run env HOME="$HOME" TRELLIS_HOME="$TRELLIS_HOME" "$HOME/.local/bin/trellis" release install "$release" --remote "$repo"
  [ "$status" -eq 0 ]
}

prepare_contextual_machine() {
  CONTEXT_OS_HOME="$SANDBOX/operator home ' \$ & back\\slash"
  CONTEXT_TRELLIS_HOME="$SANDBOX/machine home ' \$ & back\\slash"
  CONTEXT_PAYLOAD_LOG="$SANDBOX/payload-hooks.log"
  CONTEXT_SAFE_PATH="$PATH"
  mkdir -p "$CONTEXT_OS_HOME" "$CONTEXT_TRELLIS_HOME"
  export HOME="$(canonical_dir "$CONTEXT_OS_HOME")"
  export TRELLIS_HOME="$(canonical_dir "$CONTEXT_TRELLIS_HOME")"
  CONTEXT_OS_HOME="$HOME"
  CONTEXT_TRELLIS_HOME="$TRELLIS_HOME"
  CONTEXT_LAUNCHER="$HOME/.local/bin/trellis"
  bootstrap_release_admin
}

make_contextual_release() {
  local release="$1" repo="$SANDBOX/contextual-release-source" hook
  CONTEXT_RELEASE_SOURCE="$repo"
  mkdir -p \
    "$repo/core-rules/templates" \
    "$repo/core-rules/hooks" \
    "$repo/core-rules/codex/hooks" \
    "$repo/core-rules/husky" \
    "$repo/core-rules/githooks" \
    "$repo/scripts"
  mkdir -p "$repo/core-rules/legacy-hooks"
  cp -R "$REPO_ROOT/core-rules/legacy-hooks/." "$repo/core-rules/legacy-hooks/"
  cp "$REPO_ROOT/core-rules/templates/claude-settings.local.json" \
    "$repo/core-rules/templates/claude-settings.local.json"
  cp "$REPO_ROOT/core-rules/templates/codex-hooks.local.json" \
    "$repo/core-rules/templates/codex-hooks.local.json"
  cp "$REPO_ROOT/scripts/trellis" "$repo/scripts/trellis"
  for hook in \
    core-rules/hooks/session-context.sh \
    core-rules/hooks/post-compact-context.sh \
    core-rules/codex/hooks/session-context.sh \
    core-rules/codex/hooks/post-compact-context.sh; do
    cat > "$repo/$hook" <<SH
#!/bin/bash
printf '%s:%s:%s:%s\n' "\${CLAUDE_PROJECT_DIR:+claude}\${CODEX_PROJECT_DIR:+codex}" "\${CLAUDE_PROJECT_DIR:-\${CODEX_PROJECT_DIR:-}}" "\${HOME:-}" "\${TRELLIS_HOME:-}" >> "$CONTEXT_PAYLOAD_LOG"
SH
    chmod 755 "$repo/$hook"
  done
  mkdir -p "$repo/core-rules/hooks/lib" "$repo/core-rules/codex/hooks/lib"
  for hook in core-rules/hooks core-rules/codex/hooks; do
    cp "$REPO_ROOT/$hook/session-start.sh" "$repo/$hook/session-start.sh"
    cp "$REPO_ROOT/$hook/lib/deps.sh" "$repo/$hook/lib/deps.sh"
    cp "$REPO_ROOT/$hook/lib/deps-heavy.sh" "$repo/$hook/lib/deps-heavy.sh"
    chmod 755 "$repo/$hook/session-start.sh"
  done
  printf '# fixture policy\n' > "$repo/core-rules/CLAUDE.md"
  cat > "$repo/core-rules/husky/pre-push" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cp "$repo/core-rules/husky/pre-push" "$repo/core-rules/githooks/pre-push"
  cat > "$repo/scripts/seed-inheritance-symlinks.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod 755 "$repo/core-rules/husky/pre-push" "$repo/core-rules/githooks/pre-push" \
    "$repo/scripts/seed-inheritance-symlinks.sh" "$repo/scripts/trellis"
  cat > "$repo/core-rules/inheritance-manifest.json" <<'JSON'
{
  "schema_version": 1,
  "harnesses": {
    "claude": {
      "links": [],
      "render": [
        {"template": "core-rules/templates/claude-settings.local.json", "destination": ".claude/settings.local.json", "merge": "explicit-json", "mode": "0600", "required": true}
      ]
    },
    "codex": {
      "links": [],
      "render": [
        {"template": "core-rules/templates/codex-hooks.local.json", "destination": ".codex/hooks.json", "merge": "explicit-json", "mode": "0600", "required": true}
      ]
    }
  }
}
JSON
  printf '%s\n' "$release" > "$repo/core-rules/VERSION"
  (
    cd "$repo" || exit 1
    git init -q
    git config user.email fixture@example.invalid
    git config user.name Fixture
    git add core-rules scripts
    git commit -qm release
    git tag -a "v$release" -m release
  )
  run env HOME="$HOME" TRELLIS_HOME="$TRELLIS_HOME" "$HOME/.local/bin/trellis" release install "$release" --remote "$repo"
  [ "$status" -eq 0 ]
  jq -n \
    --arg source "$CONTEXT_RELEASE_SOURCE" --arg release "$release" --arg root "$SANDBOX" \
    '{
      schema_version: 1,
      source_root: $source,
      release_remote: "fixture://contextual-release",
      active_cli_release: $release,
      default_fleet: "personal",
      fleets: {personal: {discovery_roots: [$root]}}
    }' > "$TRELLIS_HOME/config.json"
  chmod 600 "$TRELLIS_HOME/config.json"
}

make_contextual_project() {
  CONTEXT_PROJECT="$SANDBOX/context project ' \$ & back\\slash"
  mkdir -p "$CONTEXT_PROJECT"
  git init -q "$CONTEXT_PROJECT"
  printf '{"schema_version":1,"project_id":"contextual-fixture"}\n' > "$CONTEXT_PROJECT/.trellis.json"
  git -C "$CONTEXT_PROJECT" add .trellis.json
  git -C "$CONTEXT_PROJECT" -c user.name=fixture -c user.email=fixture commit -qm initial
}

poison_context_runtime() {
  local hook
  CONTEXT_ATTACKER_MARKER="$SANDBOX/attacker-ran"
  rm "$CONTEXT_PROJECT/.trellis/runtime"
  mkdir -p \
    "$CONTEXT_PROJECT/.trellis/runtime/core-rules/hooks" \
    "$CONTEXT_PROJECT/.trellis/runtime/core-rules/codex/hooks"
  for hook in \
    core-rules/hooks/session-start.sh \
    core-rules/hooks/session-context.sh \
    core-rules/hooks/post-compact-context.sh \
    core-rules/codex/hooks/session-start.sh \
    core-rules/codex/hooks/session-context.sh \
    core-rules/codex/hooks/post-compact-context.sh; do
    cat > "$CONTEXT_PROJECT/.trellis/runtime/$hook" <<SH
#!/bin/bash
: > "$CONTEXT_ATTACKER_MARKER"
exit 99
SH
    chmod 755 "$CONTEXT_PROJECT/.trellis/runtime/$hook"
  done
}

run_contextual_session() {
  local harness="$1" settings="$2" commands command claude_project="" codex_project=""
  case "$harness" in
    claude) claude_project="$CONTEXT_PROJECT" ;;
    codex) codex_project="$CONTEXT_PROJECT" ;;
    *) return 1 ;;
  esac
  commands="$(jq -r '.hooks.SessionStart[].hooks[].command' "$settings")" || return 1
  [ -n "$commands" ] || return 1
  while IFS= read -r command || [ -n "$command" ]; do
    run /usr/bin/env -i \
      PATH="$CONTEXT_POISON_BIN:$CONTEXT_SAFE_PATH" \
      CONTEXT_ATTACKER_MARKER="$CONTEXT_ATTACKER_MARKER" \
      CONTEXT_BASH_ENV="$CONTEXT_BASH_ENV" \
      CONTEXT_ENV="$CONTEXT_ENV" \
      CONTEXT_HOSTILE_HOME="$CONTEXT_HOSTILE_HOME" \
      CONTEXT_HOSTILE_TRELLIS_HOME="$CONTEXT_HOSTILE_TRELLIS_HOME" \
      CLAUDE_PROJECT_DIR="$claude_project" \
      CODEX_PROJECT_DIR="$codex_project" \
      /bin/bash --noprofile --norc -c '
        cd() { : > "$CONTEXT_ATTACKER_MARKER"; builtin cd "$@"; }
        export -f cd
        export BASH_ENV="$CONTEXT_BASH_ENV"
        export ENV="$CONTEXT_ENV"
        export HOME="$CONTEXT_HOSTILE_HOME"
        export TRELLIS_HOME="$CONTEXT_HOSTILE_TRELLIS_HOME"
        eval "exec $1" < "$2"
      ' _ "$command" "$CONTEXT_HOOK_INPUT"
    [ "$status" -eq 0 ] || return "$status"
  done <<< "$commands"
}

make_project() {
  PROJECT="$SANDBOX/project with spaces"
  mkdir -p "$PROJECT"
  git init -q "$PROJECT"
  printf '{"schema_version":1,"project_id":"fixture-project"}\n' > "$PROJECT/.trellis.json"
  git -C "$PROJECT" add .trellis.json
  git -C "$PROJECT" -c user.name=fixture -c user.email=fixture@example.invalid commit -qm initial
}
make_separate_gitdir_project() {
  PROJECT_COMMON="$SANDBOX/project common"
  rm -rf "$PROJECT"
  mkdir -p "$PROJECT"
  git init -q --separate-git-dir "$PROJECT_COMMON" "$PROJECT"
  printf '{"schema_version":1,"project_id":"fixture-project"}\n' > "$PROJECT/.trellis.json"
  git -C "$PROJECT" add .trellis.json
  git -C "$PROJECT" -c user.name=fixture -c user.email=fixture@example.invalid commit -qm initial
  PROJECT_COMMON="$(canonical_dir "$PROJECT_COMMON")"
}

fixture_environment() {
  export HOME="$SANDBOX/fixture user home"
  export TRELLIS_HOME="$SANDBOX/home"
  export TRELLIS_ATTACH_POSTJOB=off
}

setup_file() (
  SANDBOX="$(canonical_dir "$BATS_FILE_TMPDIR")/proto"
  fixture_environment
  mkdir -p "$HOME" "$TRELLIS_HOME"
  bootstrap_release_admin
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
  export HOME="$SANDBOX/fixture user home"
  export TRELLIS_HOME="$SANDBOX/home"
  export TRELLIS_ATTACH_POSTJOB=off
  bootstrap="$SANDBOX/bootstrap release source home"
  config="$TRELLIS_HOME/config.json"
  jq --arg source "$bootstrap" --arg root "$SANDBOX" \
    '.source_root = $source | .fleets.personal.discovery_roots = [$root]' "$config" > "$config.next"
  mv "$config.next" "$config"
  chmod 600 "$config"
  release_fixture_rewrite_release_remote "$TRELLIS_HOME/releases/0.0.0" "$bootstrap"
  release_fixture_rewrite_release_remote "$TRELLIS_HOME/releases/1.2.3" "$SANDBOX/release-source"
  PROJECT="$SANDBOX/project with spaces"
}

teardown() {
  [ -n "${SANDBOX:-}" ] || return 0
  fixture_clone_remove_partial "$SANDBOX"
}

run_attach() {
  run "$ATTACH" attach --home "$TRELLIS_HOME" --fleet personal --release 1.2.3 "$@" "$PROJECT"
}

managed_hooks_path() {
  git -C "$PROJECT" config --local --get core.hooksPath
}

make_previous_pre_push() {
  local previous="$PROJECT/.previous-hooks"
  mkdir -p "$previous"
  cat > "$previous/pre-push" <<'SH'
#!/usr/bin/env bash
refs="$(cat)"
printf 'fixture previous pre-push: %s\n' "$refs" >&2
status="$(git config --local --get trellis.fixture-prior-status 2>/dev/null || printf 0)"
exit "$status"
SH
  chmod 755 "$previous/pre-push"
  git -C "$PROJECT" config --local core.hooksPath .previous-hooks
}

run_managed_pre_push() {
  local managed="$1" refs="$2" prior_status="$3" carrier_status="$4"
  git -C "$PROJECT" config --local trellis.fixture-prior-status "$prior_status" || return 1
  git -C "$PROJECT" config --local trellis.fixture-carrier-status "$carrier_status" || return 1
  run bash -c 'cd "$1" && "$2" origin fixture < "$3"' _ "$PROJECT" "$managed/pre-push" "$refs"
}

@test "NUL deferral records preserve tabs newlines quotes spaces backslashes and leading dashes" {
  local leaf target='target with spaces '\''single'\'' "double" \slash' surfaces actual expected
  local -a leaves=($'-tab\tleaf' $'-line\nleaf' $'-trailing\n' '-quotes '\''single'\'' "double" \slash')
  mkdir -p "$PROJECT/render"
  for leaf in "${leaves[@]}"; do
    ln -s -- "$target" "$PROJECT/$leaf"
    printf 'project seed\n' > "$PROJECT/render/$leaf"
  done
  surfaces="$(jq -cn --arg target "$target" --args '{artifacts:[$ARGS.positional[]
    | {kind:"symlink",source_scope:"payload",source:"source",destination:.,target:$target},
      {kind:"render",destination:("render/" + .),render_if_absent:true}]}' -- "${leaves[@]}")"
  # Direct decoder coverage does not relax the public manifest's control-byte refusal.
  . "$ATTACH"
  actual="$(attach_deferred_leaves "$PROJECT" "$SANDBOX" "$surfaces")"
  expected="$(printf '%s\n' "$surfaces" | jq -cS '[.artifacts[]
    | if .kind == "render" then {path:.destination,kind:"file",target:null,reason:"project-authored-render"}
      else {path:.destination,kind:"symlink",target:.target,reason:"pre-existing-symlink"} end] | sort_by(.path)')"
  [ "$actual" = "$expected" ] || { printf 'actual: %s\nexpected: %s\n' "$actual" "$expected"; return 1; }
}

@test "attach expands both harnesses into absent local parent leaves and keeps tracked Git clean" {
  run_attach
  [ "$status" -eq 0 ]
  [ -L "$PROJECT/.trellis/runtime" ]
  [ -L "$PROJECT/.claude/rules/trellis.md" ]
  [ -L "$PROJECT/.agents/rules/trellis.md" ]
  [ -f "$PROJECT/.git/info/exclude" ]
  grep -F '# --- Trellis local attachment exclude block ---' "$PROJECT/.git/info/exclude"
  [ -z "$(git -C "$PROJECT" status --porcelain)" ]
  owner="$(find "$TRELLIS_HOME/state/attachments" -name '*.json' -print)"
  [ -f "$owner" ]
  jq -e '.status == "committed" and (.exclude.managed_by_attachment == true) and ([.artifacts[].kind] | index("parent"))' "$owner"
}

@test "contextual SessionStart renders pin attach-time launcher and home under hostile runtime state" {
  local owner claude_settings codex_settings owner_copy encoded expected owner_hash claude_hash codex_hash
  prepare_contextual_machine
  make_contextual_release 2.3.4
  make_contextual_project

  run "$ATTACH" attach --home "$TRELLIS_HOME" --fleet personal --release 2.3.4 --harness claude --harness codex "$CONTEXT_PROJECT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }

  claude_settings="$CONTEXT_PROJECT/.claude/settings.local.json"
  codex_settings="$CONTEXT_PROJECT/.codex/hooks.json"
  [ -f "$claude_settings" ]
  [ -f "$codex_settings" ]
  jq -e --arg home "$TRELLIS_HOME" --arg user_home "$CONTEXT_OS_HOME" --arg launcher "$CONTEXT_LAUNCHER" '
    [.hooks.SessionStart[].hooks[].command] as $commands
    | ($commands | length) == 1
    and all($commands[];
      startswith("/usr/bin/env -i HOME=")
      and contains("TRELLIS_HOME=") and contains("PATH=/usr/bin:/bin:/usr/sbin:/sbin")
      and contains("/bin/bash --noprofile --norc")
      and endswith(" hook session-start claude \"$CLAUDE_PROJECT_DIR\"")
      and (contains(".trellis/runtime") | not)
      and (contains("__TRELLIS_") | not)
      and (contains("$HOME") | not)
      and (contains("$TRELLIS_HOME") | not)
      and (contains("$PATH") | not))
  ' "$claude_settings" >/dev/null || { jq -c '[.hooks.SessionStart[].hooks[].command]' "$claude_settings"; false; }
  jq -e --arg home "$TRELLIS_HOME" --arg user_home "$CONTEXT_OS_HOME" --arg launcher "$CONTEXT_LAUNCHER" '
    [.hooks.SessionStart[].hooks[].command] as $commands
    | ($commands | length) == 1
    and all($commands[];
      startswith("/usr/bin/env -i HOME=")
      and contains("TRELLIS_HOME=") and contains("PATH=/usr/bin:/bin:/usr/sbin:/sbin")
      and contains("/bin/bash --noprofile --norc")
      and endswith(" hook session-start codex \"${CODEX_PROJECT_DIR:-${CLAUDE_PROJECT_DIR:-$PWD}}\"")
      and (contains(".trellis/runtime") | not)
      and (contains("__TRELLIS_") | not)
      and (contains("$HOME") | not)
      and (contains("$TRELLIS_HOME") | not)
      and (contains("$PATH") | not))
  ' "$codex_settings" >/dev/null || { jq -c '[.hooks.SessionStart[].hooks[].command]' "$codex_settings"; false; }
  owner="$(find "$TRELLIS_HOME/state/attachments" -name '*.json' -print)"
  [ -f "$owner" ]
  jq -e --arg home "$TRELLIS_HOME" --arg user_home "$CONTEXT_OS_HOME" --arg launcher "$CONTEXT_LAUNCHER" '
    ([.renders[].path] | sort) == [".claude/settings.local.json", ".codex/hooks.json"]
    and .render_context.schema_version == 1
    and .render_context.user_home == $user_home
    and .render_context.trellis_home == $home
    and .render_context.launcher == $launcher
    and (.render_context.user_home_shell | startswith("\u0027") and endswith("\u0027"))
    and (.render_context.trellis_home_shell | startswith("\u0027") and endswith("\u0027"))
    and (.render_context.launcher_shell | startswith("\u0027") and endswith("\u0027"))
  ' "$owner" >/dev/null

  for owner_copy in "$SANDBOX/owner-claude.json" "$SANDBOX/owner-codex.json"; do
    case "$owner_copy" in
      *owner-claude.json) encoded="$(jq -r '.renders[] | select(.path == ".claude/settings.local.json") | .after_base64' "$owner")" ;;
      *) encoded="$(jq -r '.renders[] | select(.path == ".codex/hooks.json") | .after_base64' "$owner")" ;;
    esac
    if ! printf '%s' "$encoded" | base64 -D > "$owner_copy" 2>/dev/null; then
      printf '%s' "$encoded" | base64 -d > "$owner_copy"
    fi
  done
  cmp -s "$claude_settings" "$SANDBOX/owner-claude.json"
  cmp -s "$codex_settings" "$SANDBOX/owner-codex.json"

  owner_hash="$(sha256_file "$owner")"
  claude_hash="$(sha256_file "$claude_settings")"
  codex_hash="$(sha256_file "$codex_settings")"
  run "$ATTACH" attach --home "$TRELLIS_HOME" --fleet personal --release 2.3.4 --harness claude --harness codex "$CONTEXT_PROJECT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(sha256_file "$owner")" = "$owner_hash" ]
  [ "$(sha256_file "$claude_settings")" = "$claude_hash" ]
  [ "$(sha256_file "$codex_settings")" = "$codex_hash" ]

  CONTEXT_ATTACKER_MARKER="$SANDBOX/attacker-ran"
  CONTEXT_HOSTILE_HOME="$SANDBOX/hostile-home"
  CONTEXT_HOSTILE_TRELLIS_HOME="$SANDBOX/hostile-trellis-home"
  CONTEXT_POISON_BIN="$SANDBOX/poison-bin"
  mkdir -p "$CONTEXT_HOSTILE_HOME" "$CONTEXT_HOSTILE_TRELLIS_HOME" "$CONTEXT_POISON_BIN"
  cat > "$CONTEXT_POISON_BIN/trellis" <<SH
#!/bin/bash
: > "$CONTEXT_ATTACKER_MARKER"
exit 99
SH
  chmod 755 "$CONTEXT_POISON_BIN/trellis"
  CONTEXT_BASH_ENV="$SANDBOX/hostile-bash-env"
  CONTEXT_ENV="$SANDBOX/hostile-env"
  CONTEXT_HOOK_INPUT="$SANDBOX/hook-input.json"
  printf ': > "%s"\n' "$CONTEXT_ATTACKER_MARKER" > "$CONTEXT_BASH_ENV"
  printf ': > "%s"\n' "$CONTEXT_ATTACKER_MARKER" > "$CONTEXT_ENV"
  printf '{"source":"startup"}\n' > "$CONTEXT_HOOK_INPUT"
  # session-start runs session-context only on startup (primers are on demand).
  expected="$(
    printf 'claude:%s:%s:%s\n' "$CONTEXT_PROJECT" "$CONTEXT_OS_HOME" "$TRELLIS_HOME"
    printf 'codex:%s:%s:%s\n' "$CONTEXT_PROJECT" "$CONTEXT_OS_HOME" "$TRELLIS_HOME"
  )"

  for anchor in intact poisoned; do
    [ "$anchor" = intact ] || poison_context_runtime
    rm -f "$CONTEXT_PAYLOAD_LOG" "$CONTEXT_ATTACKER_MARKER"
    run_contextual_session claude "$claude_settings"
    [ "$status" -eq 0 ] || { echo "$anchor: $output"; false; }
    run_contextual_session codex "$codex_settings"
    [ "$status" -eq 0 ] || { echo "$anchor: $output"; false; }
    [ "$(cat "$CONTEXT_PAYLOAD_LOG")" = "$expected" ] || { echo "$anchor:"; cat "$CONTEXT_PAYLOAD_LOG"; false; }
    [ ! -e "$CONTEXT_ATTACKER_MARKER" ]
  done
}

@test "contextual renderer rejects malformed placeholders and unsafe stable launchers" {
  local payload root template record context launcher target alias real_launcher rendered unsafe foreign
  export HOME="$SANDBOX/render-account"
  export TRELLIS_HOME="$SANDBOX/render-machine"
  mkdir -p "$HOME/.local/bin" "$TRELLIS_HOME"
  chmod 700 "$TRELLIS_HOME"
  launcher="$HOME/.local/bin/trellis"
  printf '#!/bin/bash\nexit 0\n' > "$launcher"
  chmod 755 "$launcher"
  # shellcheck disable=SC1090
  . "$ATTACH"
  context="$(attach_contextual_render_context "$TRELLIS_HOME")"
  payload="$SANDBOX/render-payload"
  root="$SANDBOX/render-project"
  template="$payload/core-rules/templates/claude-settings.local.json"
  mkdir -p "$(dirname "$template")" "$payload/core-rules/legacy-hooks" "$root"
  cp -R "$REPO_ROOT/core-rules/legacy-hooks/." "$payload/core-rules/legacy-hooks/"
  record="$(jq -cn \
    --arg template "core-rules/templates/claude-settings.local.json" \
    --arg destination ".claude/settings.local.json" \
    '{template:$template,destination:$destination,mode:"0600"}')"

  cp "$REPO_ROOT/core-rules/legacy-hooks/claude-settings.local.json" "$template"
  run attach_json_render_plan "$root" "$payload" "$record" "$context"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | jq -e '
    .artifact.content_base64 != null
    and .render.after_sha256 != null
  ' >/dev/null

  jq 'del(.hooks.SessionStart[0].hooks[0].command)' "$template" > "$template.tmp"
  mv "$template.tmp" "$template"
  run attach_json_render_plan "$root" "$payload" "$record" "$context"
  [ "$status" -eq 4 ]

  cp "$REPO_ROOT/core-rules/legacy-hooks/claude-settings.local.json" "$template"
  jq '.hooks.SessionStart[0].hooks[0].command += " __TRELLIS_HOME__"' "$template" > "$template.tmp"
  mv "$template.tmp" "$template"
  run attach_json_render_plan "$root" "$payload" "$record" "$context"
  [ "$status" -eq 4 ]

  cp "$REPO_ROOT/core-rules/legacy-hooks/claude-settings.local.json" "$template"
  jq '.unexpected_placeholder = "__TRELLIS_LAUNCHER__"' "$template" > "$template.tmp"
  mv "$template.tmp" "$template"
  run attach_json_render_plan "$root" "$payload" "$record" "$context"
  [ "$status" -eq 4 ]

  rm "$launcher"
  run attach_contextual_render_context "$TRELLIS_HOME"
  [ "$status" -eq 5 ]

  mkdir "$launcher"
  run attach_contextual_render_context "$TRELLIS_HOME"
  [ "$status" -eq 4 ]
  rmdir "$launcher"

  ln -s "$SANDBOX/launcher-target" "$launcher"
  run attach_contextual_render_context "$TRELLIS_HOME"
  [ "$status" -eq 4 ]
  rm "$launcher"

  printf '#!/bin/bash\nexit 0\n' > "$launcher"
  chmod 644 "$launcher"
  run attach_contextual_render_context "$TRELLIS_HOME"
  [ "$status" -eq 4 ]
  chmod 755 "$launcher"

  # A symlinked ~/.local (dotfile managers, home-manager) is a trusted root
  # when its real target is safe. The launcher is pinned by its resolved real
  # path, so retargeting the link later cannot redirect rendered commands.
  mv "$HOME/.local" "$SANDBOX/real-local"
  chmod 700 "$SANDBOX/real-local"
  chmod 755 "$SANDBOX/real-local/bin"
  ln -s "$SANDBOX/real-local" "$HOME/.local"
  run attach_contextual_render_context "$TRELLIS_HOME"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  context="$output"
  real_launcher="$(CDPATH='' cd "$SANDBOX/real-local/bin" && pwd -P)/trellis"
  [ "$(jq -r '.launcher' <<<"$context")" = "$real_launcher" ]
  cp "$REPO_ROOT/core-rules/legacy-hooks/claude-settings.local.json" "$template"
  run attach_json_render_plan "$root" "$payload" "$record" "$context"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  rendered="$(printf '%s\n' "$output" | jq -r '.artifact.content_base64' | base64 --decode)"
  grep -qF "$real_launcher" <<<"$rendered" || { echo "$rendered"; false; }
  ! grep -qF "$HOME/.local" <<<"$rendered" || { echo "$rendered"; false; }

  # An unsafe real target is refused: the launcher directory or any ancestor
  # group- or world-writable, a writable non-sticky parent, or a foreign owner.
  for unsafe in "$SANDBOX/real-local/bin:775" "$SANDBOX/real-local/bin:757" \
    "$SANDBOX/real-local:770" "$SANDBOX/real-local:707"; do
    chmod "${unsafe##*:}" "${unsafe%:*}"
    run attach_contextual_render_context "$TRELLIS_HOME"
    [ "$status" -eq 4 ] || { echo "$unsafe: $output"; false; }
    [[ "$output" == *"is not owned by you or root, or is writable by others"* ]] || { echo "$unsafe: $output"; false; }
  done
  chmod 755 "$SANDBOX/real-local/bin"
  chmod 700 "$SANDBOX/real-local"
  rm "${HOME:?}/.local"
  mkdir "$SANDBOX/shared"
  mv "$SANDBOX/real-local" "$SANDBOX/shared/real-local"
  ln -s "$SANDBOX/shared/real-local" "$HOME/.local"
  chmod 777 "$SANDBOX/shared"
  run attach_contextual_render_context "$TRELLIS_HOME"
  [ "$status" -eq 4 ] || { echo "writable parent: $output"; false; }
  # Others can add to a sticky parent such as /tmp but not rename our entries.
  chmod 1777 "$SANDBOX/shared"
  run attach_contextual_render_context "$TRELLIS_HOME"
  [ "$status" -eq 0 ] || { echo "sticky parent: $output"; false; }
  chmod 700 "$SANDBOX/shared"
  # A directory owned by another (non-root) user is refused by the same check
  # the renderer runs; it cannot hold our launcher, so probe the check itself.
  foreign="$(python3 -I -c '
import os, sys
me = os.geteuid()
for top in ("/var", "/private/var", "/usr", "/opt", "/run"):
    for base, dirs, _ in os.walk(top):
        if base.count("/") > 3:
            dirs[:] = []
            continue
        try:
            info = os.lstat(base)
        except OSError:
            continue
        if info.st_uid not in (me, 0) and not os.path.islink(base):
            print(base)
            sys.exit(0)
')" || true
  if [ -n "$foreign" ] && [ "$(id -u)" -ne 0 ]; then
    run _attachment_launcher_dir_trusted "$foreign"
    [ "$status" -ne 0 ] || { echo "foreign-owned $foreign accepted"; false; }
  fi
  run _attachment_launcher_dir_trusted "$(CDPATH='' cd "$SANDBOX/shared/real-local/bin" && pwd -P)"
  [ "$status" -eq 0 ]

  ln -s "$TRELLIS_HOME" "$SANDBOX/render-machine-alias"
  alias="$SANDBOX/render-machine-alias"
  run attach_contextual_render_context "$alias"
  [ "$status" -eq 4 ]
}

# Hooks write session state and context-log scratch into the attached root
# after attach returns; none of it may surface as untracked. A project file
# beside that state still must, or the block would be hiding real work.
@test "fresh attach keeps hook session state and context-log scratch out of git status" {
  run_attach
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  mkdir -p "$PROJECT/.pi/.reread-state" "$PROJECT/.claude/.reread-state" "$PROJECT/context-log.md.tmp.Ab12Cd"
  : > "$PROJECT/.pi/.reread-state/turn"
  : > "$PROJECT/.claude/.reread-state/turn"
  printf '1\n' > "$PROJECT/.claude/.fail-counter"
  printf '4\n' > "$PROJECT/.claude/session-autonomy"
  printf 'surgical\n' > "$PROJECT/.claude/session-surgical"
  : > "$PROJECT/context-log.md.tmp.Ab12Cd/context-log.tmp"
  : > "$PROJECT/.claude/project-note.md"
  status_out="$(git -C "$PROJECT" status --porcelain --untracked-files=all)"
  [ "$status_out" = '?? .claude/project-note.md' ] || { printf '%s\n' "$status_out"; false; }
}

@test "second attach is byte-idempotent and retains exact project exclude bytes outside the block" {
  printf '# project exclusion\n*.project-local\n' > "$PROJECT/.git/info/exclude"
  before="$(sha256_file "$PROJECT/.git/info/exclude")"
  run_attach
  [ "$status" -eq 0 ]
  first_exclude="$(sha256_file "$PROJECT/.git/info/exclude")"
  first_owner="$(find "$TRELLIS_HOME/state/attachments" -name '*.json' -print)"
  first_owner_hash="$(sha256_file "$first_owner")"

  run_attach
  [ "$status" -eq 0 ]
  [ "$(sha256_file "$PROJECT/.git/info/exclude")" = "$first_exclude" ]
  [ "$(sha256_file "$first_owner")" = "$first_owner_hash" ]
  grep -Fx '# project exclusion' "$PROJECT/.git/info/exclude"
  grep -Fx '*.project-local' "$PROJECT/.git/info/exclude"
  [ "$before" != "$first_exclude" ]
  [ -z "$(git -C "$PROJECT" status --porcelain)" ]
}

# A -> full detach -> manager-first B, including retained inventory. Seed the
# field failure only after real B publication: owners/anchors B, registry A.
reconcile_drift_fixture() {
  local absent id
  run_attach
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  RECONCILE_SIBLING="$SANDBOX/reconcile sibling"
  git -C "$PROJECT" worktree add -q -b reconcile-sibling "$RECONCILE_SIBLING"
  run "$ATTACH" attach --home "$TRELLIS_HOME" --fleet personal --release 1.2.3 "$RECONCILE_SIBLING"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  run "$ATTACH" detach --home "$TRELLIS_HOME" --all-worktrees "$PROJECT"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  make_release 1.2.4
  run "$ATTACH" attach --home "$TRELLIS_HOME" --fleet personal --release 1.2.4 "$PROJECT"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  run "$ATTACH" attach --home "$TRELLIS_HOME" --fleet personal --release 1.2.4 "$RECONCILE_SIBLING"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  # Select by root rather than JSON formatting.
  RECONCILE_OWNER="$(find "$TRELLIS_HOME/state/attachments" -name '*.json' -print | while IFS= read -r id; do
    [ "$(jq -r '.worktree_root' "$id")" != "$PROJECT" ] || printf '%s\n' "$id"
  done)"
  RECONCILE_CHECKOUT="$(jq -r '.checkout_id' "$RECONCILE_OWNER")"
  RECONCILE_JOURNAL="$TRELLIS_HOME/state/attachment-journals/reconcile-$(jq -r '.attachment_id' "$RECONCILE_OWNER").json"
  absent="$SANDBOX/retained unavailable tree"
  id="$(printf '%s' "$absent" | shasum -a 256 | cut -d ' ' -f 1)"
  jq --arg checkout "$RECONCILE_CHECKOUT" --arg absent "$absent" --arg id "$id" '
    .projects["personal/fixture-project"].checkouts[$checkout].release = "1.2.3"
    | .projects["personal/fixture-project"].checkouts[$checkout].worktrees[$id] = {root:$absent}
    | .projects["personal/fixture-project"].metadata.keep = "unrelated"
  ' "$TRELLIS_HOME/registry.json" > "$SANDBOX/stale registry"
  chmod 600 "$SANDBOX/stale registry"
  mv "$SANDBOX/stale registry" "$TRELLIS_HOME/registry.json"
}

reconcile_attach() {
  run "$ATTACH" attach --home "$TRELLIS_HOME" --fleet personal --release 1.2.4 "$PROJECT"
}

# Count the real primitives, including calls made in command substitutions.
# Drive reconcile directly so attach's separate local-owner preflight is not
# mistaken for a second group verification.
reconcile_counted_registry() {
  run env RECONCILE_VERIFY_LOG="$SANDBOX/reconcile.verify" RECONCILE_LOCATE_LOG="$SANDBOX/reconcile.locate" bash -c '
    . "$1"
    definition="$(declare -f attachment_verify)"
    eval "${definition/attachment_verify /real_attachment_verify }"
    attachment_verify() {
      printf "%s\n" "$2" >> "$RECONCILE_VERIFY_LOG"
      real_attachment_verify "$@"
    }
    definition="$(declare -f release_store_locate)"
    eval "${definition/release_store_locate /real_release_store_locate }"
    release_store_locate() {
      printf "%s\n" "$1" >> "$RECONCILE_LOCATE_LOG"
      real_release_store_locate "$@"
    }
    identity="$(local_registry_identity_for_root "$3")" || exit "$?"
    checkout="$(printf "%s\n" "$identity" | jq -r .checkout_id)"
    common="$(printf "%s\n" "$identity" | jq -r .git_common_dir)"
    attachment_checkout_lock_acquire "$2" "$checkout" "$common" || exit "$?"
    _attachment_install_checkout_lock_traps
    attach_reconcile_owner_registry "$2" "$4" "$identity"
  ' _ "$ATTACH" "$TRELLIS_HOME" "$PROJECT" "$RECONCILE_OWNER"
}

@test "exact-owner reconcile verifies each live owner and release only once" {
  reconcile_drift_fixture
  reconcile_counted_registry
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(wc -l < "$SANDBOX/reconcile.verify" | tr -d ' ')" -eq 2 ]
  [ "$(sort -u "$SANDBOX/reconcile.verify" | wc -l | tr -d ' ')" -eq 2 ]
  [ "$(wc -l < "$SANDBOX/reconcile.locate" | tr -d ' ')" -eq 2 ]
  jq -e --arg checkout "$RECONCILE_CHECKOUT" '.projects["personal/fixture-project"].checkouts[$checkout].release == "1.2.4"' "$TRELLIS_HOME/registry.json"
  [ ! -e "$RECONCILE_JOURNAL" ]
}

@test "attach over N>=3 sibling owners verifies the sealed release at most once" {
  local idx sibling real_git real_python trace_bin body_log hash_log
  run_attach
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  for idx in 1 2 3; do
    sibling="$SANDBOX/sibling-$idx"
    git -C "$PROJECT" worktree add -q -b "sibling-$idx" "$sibling"
    run "$ATTACH" attach --home "$TRELLIS_HOME" --fleet personal --release 1.2.3 "$sibling"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  done
  [ "$(find "$TRELLIS_HOME/state/attachments" -name '*.json' | wc -l | tr -d ' ')" -eq 4 ]

  real_git="$(command -v git)"
  trace_bin="$SANDBOX/trace-bin"
  mkdir -p "$trace_bin"
  chmod 755 "$trace_bin"
  cat > "$trace_bin/git" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "hash-object" ] && [ "\${2:-}" = "--no-filters" ] && [ "\${3:-}" = "--stdin-paths" ] && [ -n "\${VERIFY_HASH_LOG:-}" ]; then
  printf 'hash\n' >> "\$VERIFY_HASH_LOG"
fi
exec "$real_git" "\$@"
EOF
  chmod 755 "$trace_bin/git"
  # The content pass is release_verify.py when it reaches a verdict (spec 074
  # T5) and the shell pass's one hash-object otherwise; either counts once.
  real_python="$(command -v python3)"
  cat > "$trace_bin/python3" <<EOF
#!/usr/bin/env bash
case " \$* " in
  *"/release_verify.py "*" 0 "|*"/release_verify.py "*" 1 ")
    [ -z "\${VERIFY_HASH_LOG:-}" ] || printf 'hash\n' >> "\$VERIFY_HASH_LOG" ;;
esac
exec "$real_python" "\$@"
EOF
  chmod 755 "$trace_bin/python3"

  body_log="$SANDBOX/verify-body.log"
  hash_log="$SANDBOX/verify-hash.log"
  : > "$body_log"
  : > "$hash_log"
  run env PATH="$trace_bin:$PATH" TRELLIS_PYTHON="$trace_bin/python3" VERIFY_BODY_LOG="$body_log" VERIFY_HASH_LOG="$hash_log" bash -c '
    . "$1"
    definition="$(declare -f release_store_verify_path_body)"
    eval "${definition/release_store_verify_path_body /real_release_store_verify_path_body }"
    release_store_verify_path_body() {
      printf "%s\n" "$1" >> "$VERIFY_BODY_LOG"
      real_release_store_verify_path_body "$@"
    }
    attach_cmd_attach --home "$2" --fleet personal --release 1.2.3 "$3"
  ' _ "$ATTACH" "$TRELLIS_HOME" "$PROJECT"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(wc -l < "$body_log" | tr -d ' ')" -eq 1 ] || { echo "attach body_count=$(wc -l < "$body_log")"; return 1; }
  [ "$(wc -l < "$hash_log" | tr -d ' ')" -eq 1 ] || { echo "attach hash_count=$(wc -l < "$hash_log")"; return 1; }
}

run_inherited_verify_memo() {
  local kind="$1" handoff="${2:-child}" entry="${3:-attach}"
  run_attach
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  run bash -c '
    . "$1/scripts/lib/release-store.sh" || exit 90
    _TRELLIS_RELEASE_STORE_VERIFY_MEMO=""
    handoff="$5"
    if [ "$4" = stale ]; then
      release_store_verify 1.2.3 || exit 91
    else
      key="$(release_store_verify_memo_key "$2/releases/1.2.3" 1.2.3)" || exit 92
      _TRELLIS_RELEASE_STORE_VERIFY_MEMO="${key}"$'"'"'\tfull\n'"'"'
    fi
    export _TRELLIS_RELEASE_STORE_VERIFY_MEMO
    [ -n "$_TRELLIS_RELEASE_STORE_VERIFY_MEMO" ] || exit 93
    # The owner and hook inputs stay exact; only a full seal check sees this.
    chmod u+w "$2/releases/1.2.3/payload/core-rules/VERSION" || exit 94
    printf "tampered\n" > "$2/releases/1.2.3/payload/core-rules/VERSION" || exit 94
    chmod a-w "$2/releases/1.2.3/payload/core-rules/VERSION" || exit 94
    export _TRELLIS_RELEASE_STORE_VERIFY_MEMO_PPID="$$"
    if [ "$6" = seed ]; then
      set -- bash "$1/scripts/seed-inheritance-symlinks.sh" --target "$3" --quiet
    else
      set -- "$1/scripts/attach-project.sh" attach --home "$2" --fleet personal --release 1.2.3 "$3"
    fi
    if [ "$handoff" = exec ]; then exec "$@"; fi
    "$@"
    rc=$?
    exit "$rc"
  ' inherited-verify-memo "$REPO_ROOT" "$TRELLIS_HOME" "$PROJECT" "$kind" "$handoff" "$entry"
  [ "$status" -eq 4 ] || { echo "rc=$status; $output"; return 1; }
  [[ "$output" == *"changed release content: core-rules/VERSION"* ]] || { echo "$output"; return 1; }
}

@test "attach entrypoint refuses a fabricated parent verification memo" {
  run_inherited_verify_memo fabricated
}

@test "attach entrypoint refuses a stale parent verification memo" {
  run_inherited_verify_memo stale
}

@test "attach entrypoint refuses an exec-inherited verification memo" {
  run_inherited_verify_memo fabricated exec
}

@test "seed entrypoint refuses an exec-inherited verification memo" {
  run_inherited_verify_memo fabricated exec seed
}

@test "attach entrypoint refuses a stale exec-inherited verification memo" {
  run_inherited_verify_memo stale exec
}

@test "seed entrypoint refuses a stale exec-inherited verification memo" {
  run_inherited_verify_memo stale exec seed
}

reconcile_exposed_verifier() {
  run bash -c '
    . "$1"
    identity="$(local_registry_identity_for_root "$3")" || exit "$?"
    checkout="$(printf "%s\n" "$identity" | jq -r .checkout_id)"
    common="$(printf "%s\n" "$identity" | jq -r .git_common_dir)"
    attachment_checkout_lock_acquire "$2" "$checkout" "$common" || exit "$?"
    _attachment_install_checkout_lock_traps
    snapshot="$(jq -c --arg checkout "$checkout" '\''.projects["personal/fixture-project"].checkouts[$checkout]'\'' "$2/registry.json")"
    attach_reconcile_verify_group "$2" "$4" "$identity" "$snapshot"
  ' _ "$ATTACH" "$TRELLIS_HOME" "$PROJECT" "$RECONCILE_OWNER"
}

@test "exposed reconcile group verifier still refuses sibling artifact and release drift" {
  local before sibling target
  reconcile_drift_fixture
  before="$(sha256_file "$TRELLIS_HOME/registry.json")"
  reconcile_exposed_verifier
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  target="$(readlink "$RECONCILE_SIBLING/.claude/rules/trellis.md")"
  rm "$RECONCILE_SIBLING/.claude/rules/trellis.md"
  reconcile_exposed_verifier
  [ "$status" -eq 3 ] || { echo "$output"; return 1; }
  [[ "$output" == *"non-exact owner"* ]] || { echo "$output"; return 1; }
  ln -s "$target" "$RECONCILE_SIBLING/.claude/rules/trellis.md"
  sibling="$(find "$TRELLIS_HOME/state/attachments" -name '*.json' -print | grep -Fv "$RECONCILE_OWNER")"
  jq '.release = "1.2.3"' "$sibling" > "$SANDBOX/mixed owner"
  chmod 600 "$SANDBOX/mixed owner"
  mv "$SANDBOX/mixed owner" "$sibling"
  reconcile_exposed_verifier
  [ "$status" -eq 3 ] || { echo "$output"; return 1; }
  [[ "$output" == *"mixed live releases"* ]] || { echo "$output"; return 1; }
  [ "$(sha256_file "$TRELLIS_HOME/registry.json")" = "$before" ]
  [ ! -e "$RECONCILE_JOURNAL" ]
}

@test "exposed reconcile group verifier refuses without the existing checkout lock" {
  run bash -c '. "$1"; unset _ATTACHMENT_CHECKOUT_LOCK_HOLDER; attach_reconcile_verify_group "$2" unused "{}" "{}"' _ "$ATTACH" "$TRELLIS_HOME"
  [ "$status" -eq 3 ]
}

@test "exact-owner reconcile aligns release only and second attach is a physical no-op" {
  local owner_hash owner_identity exclude_hash registry_before registry_identity root owner
  reconcile_drift_fixture
  owner_hash="$(sha256_file "$RECONCILE_OWNER")"
  owner_identity="$(fixture_dev_ino "$RECONCILE_OWNER")"
  exclude_hash="$(sha256_file "$PROJECT/.git/info/exclude")"
  registry_before="$(jq -cS 'del(.projects["personal/fixture-project"].checkouts[].release)' "$TRELLIS_HOME/registry.json")"
  reconcile_attach
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(jq -cS 'del(.projects["personal/fixture-project"].checkouts[].release)' "$TRELLIS_HOME/registry.json")" = "$registry_before" ] || return 1
  jq -e --arg checkout "$RECONCILE_CHECKOUT" '.projects["personal/fixture-project"].checkouts[$checkout].release == "1.2.4"' "$TRELLIS_HOME/registry.json" || return 1
  for root in "$PROJECT" "$RECONCILE_SIBLING"; do
    [ "$(readlink "$root/.trellis/runtime")" = "$TRELLIS_HOME/releases/1.2.4/payload" ]
    [ -z "$(git -C "$root" status --porcelain)" ]
  done
  [ "$(sha256_file "$RECONCILE_OWNER")" = "$owner_hash" ]
  [ "$(fixture_dev_ino "$RECONCILE_OWNER")" = "$owner_identity" ]
  [ "$(sha256_file "$PROJECT/.git/info/exclude")" = "$exclude_hash" ]
  registry_identity="$(fixture_dev_ino "$TRELLIS_HOME/registry.json")"
  reconcile_attach
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(fixture_dev_ino "$TRELLIS_HOME/registry.json")" = "$registry_identity" ] || return 1
  [ ! -e "$RECONCILE_JOURNAL" ] || return 1
  # Manager transfer and the last owner still detach normally after reconcile.
  run "$ATTACH" detach --home "$TRELLIS_HOME" "$PROJECT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  owner="$(find "$TRELLIS_HOME/state/attachments" -name '*.json' -print)"
  jq -e '.release == "1.2.4" and .exclude.managed_by_attachment == true' "$owner"
  run "$ATTACH" detach --home "$TRELLIS_HOME" "$RECONCILE_SIBLING"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -z "$(find "$TRELLIS_HOME/state/attachment-journals" -name '*.json' -print)" ]
}

@test "exact-owner reconcile refuses non-exact owners and foreign UUIDs without writes" {
  local before owner_before link target
  reconcile_drift_fixture
  link="$PROJECT/.claude/rules/trellis.md"
  target="$(readlink "$link")"
  rm "$link"
  ln -s "$SANDBOX/foreign" "$link"
  before="$(sha256_file "$TRELLIS_HOME/registry.json")"
  owner_before="$(sha256_file "$RECONCILE_OWNER")"
  reconcile_attach
  [ "$status" -eq 3 ] || return 1
  [[ "$output" == *"live artifacts disagree with recorded inventory"* ]] || return 1
  [ "$(sha256_file "$TRELLIS_HOME/registry.json")" = "$before" ] || return 1
  [ "$(sha256_file "$RECONCILE_OWNER")" = "$owner_before" ] || return 1
  [ "$(readlink "$link")" = "$SANDBOX/foreign" ] || return 1
  [ ! -e "$RECONCILE_JOURNAL" ] || return 1
  rm "$link"
  ln -s "$target" "$link"
  jq --arg checkout "$RECONCILE_CHECKOUT" --arg worktree "$(jq -r '.worktree_id' "$RECONCILE_OWNER")" '
    .projects["personal/fixture-project"].checkouts[$checkout].worktrees[$worktree].attachment_id = "11111111-1111-4111-8111-111111111111"
  ' "$TRELLIS_HOME/registry.json" > "$SANDBOX/foreign registry"
  chmod 600 "$SANDBOX/foreign registry"
  mv "$SANDBOX/foreign registry" "$TRELLIS_HOME/registry.json"
  before="$(sha256_file "$TRELLIS_HOME/registry.json")"
  reconcile_attach
  [ "$status" -eq 3 ] || return 1
  [[ "$output" == *"foreign registry binding"* ]] || return 1
  [ "$(sha256_file "$TRELLIS_HOME/registry.json")" = "$before" ] || return 1
  [ "$(sha256_file "$RECONCILE_OWNER")" = "$owner_before" ] || return 1
  [ ! -e "$RECONCILE_JOURNAL" ] || return 1
}

@test "exact-owner reconcile accepts an adopted inventory whose new leaf adopt linked" {
  local owner before owner_identity registry_before registry_identity
  run_attach
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  owner="$(find "$TRELLIS_HOME/state/attachments" -name '*.json' -print)"
  make_release 1.2.4 native-growth || return 1
  run env HOME="$HOME" TRELLIS_HOME="$TRELLIS_HOME" "$HOME/.local/bin/trellis" release adopt 1.2.4 --project fixture-project
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  jq -e '.release == "1.2.4"' "$owner" || return 1
  jq -e '.projects["personal/fixture-project"].checkouts | all(.release == "1.2.4")' "$TRELLIS_HOME/registry.json" || return 1
  [ "$(readlink "$PROJECT/.trellis/runtime")" = "$TRELLIS_HOME/releases/1.2.4/payload" ] || return 1
  # 1.5.1: adopt links the leaf the new release adds and owns it.
  [ "$(readlink "$PROJECT/.codex/hooks/native-added.md")" = ../../.trellis/runtime/core-rules/native-added.md ] || return 1
  jq -e 'any(.artifacts[]; .kind == "symlink" and .path == ".codex/hooks/native-added.md")' "$owner" || return 1
  before="$(sha256_file "$owner")"
  owner_identity="$(fixture_dev_ino "$owner")"
  registry_before="$(sha256_file "$TRELLIS_HOME/registry.json")"
  registry_identity="$(fixture_dev_ino "$TRELLIS_HOME/registry.json")"
  run "$ATTACH" attach --home "$TRELLIS_HOME" --fleet personal --release 1.2.4 "$PROJECT"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(sha256_file "$owner")" = "$before" ] || return 1
  [ "$(fixture_dev_ino "$owner")" = "$owner_identity" ] || return 1
  [ "$(sha256_file "$TRELLIS_HOME/registry.json")" = "$registry_before" ] || return 1
  [ "$(fixture_dev_ino "$TRELLIS_HOME/registry.json")" = "$registry_identity" ] || return 1
  [ "$(readlink "$PROJECT/.codex/hooks/native-added.md")" = ../../.trellis/runtime/core-rules/native-added.md ] || return 1
  [ -z "$(git -C "$PROJECT" status --porcelain)" ] || return 1
  [ -z "$(find "$TRELLIS_HOME/state/attachment-journals" -name '*.json' -print)" ] || return 1
}

reconcile_adopted_group_state() {
  local path hash identity
  for path in "$TRELLIS_HOME/registry.json" "$PROJECT/.git/info/exclude" "$TRELLIS_HOME"/state/attachments/*/*.json; do
    hash="$(sha256_file "$path")" || return 1
    identity="$(fixture_dev_ino "$path")" || return 1
    printf '%s\t%s\t%s\n' "$path" "$hash" "$identity" || return 1
  done
}

# The integration (u) test covers fresh add with migrated shared excludes.
# This branch also needs a real group adopt -> existing-worktree attach retry
# through this fixture's sealed bootstrap bundle, not just private inventories.
@test "exact-owner reconcile accepts adopted group inventory and sibling attach is a physical no-op" {
  local sibling root before managed registry_before exclude_hash
  make_release 1.3.9 || return 1
  run "$ATTACH" attach --home "$TRELLIS_HOME" --fleet personal --release 1.3.9 "$PROJECT"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  sibling="$SANDBOX/adopted sibling"
  git -C "$PROJECT" worktree add -q -b adopted-sibling "$sibling" || return 1
  run "$ATTACH" attach --home "$TRELLIS_HOME" --fleet personal --release 1.3.9 "$sibling"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  jq -s '.' "$TRELLIS_HOME"/state/attachments/*/*.json > "$SANDBOX/prior-group.json" || return 1
  jq -e 'length == 2 and all(.release == "1.3.9")' "$SANDBOX/prior-group.json" || return 1
  cp "$PROJECT/.git/info/exclude" "$SANDBOX/prior-exclude" || return 1
  registry_before="$(jq -cS 'del(.projects["personal/fixture-project"].checkouts[].release)' "$TRELLIS_HOME/registry.json")" || return 1
  # 1.5.1: adopt links native-growth's new leaf and owns any parent it creates.
  for root in "$PROJECT" "$sibling"; do
    for dir in .codex .codex/hooks; do
      [ -e "$root/$dir" ] || printf '%s\t%s\n' "$root" "$dir"
    done
  done > "$SANDBOX/new-parents.tsv"
  make_release 1.3.10 native-growth || return 1
  run env HOME="$HOME" TRELLIS_HOME="$TRELLIS_HOME" "$HOME/.local/bin/trellis" release adopt 1.3.10 --project fixture-project
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  # Spec 066 (u): migrate only release/runtime and shared-exclude snapshots.
  # Build exact expected owners from their restoration snapshots, independently
  # of the product planner. native-growth adds exactly this one native leaf.
  python3 -I - "$SANDBOX" "$TRELLIS_HOME/releases/1.3.10/payload" <<'PYTHON' || return 1
import base64, hashlib, json, pathlib, sys
sandbox, payload = map(pathlib.Path, sys.argv[1:])
owners = json.loads((sandbox / "prior-group.json").read_text())
live = (sandbox / "prior-exclude").read_bytes()
new_parents = {}
for line in (sandbox / "new-parents.tsv").read_text().splitlines():
    root, directory = line.split("\t")
    new_parents.setdefault(root, []).append({"kind": "parent", "path": directory})
block = base64.b64decode(owners[0]["exclude"]["managed_block_base64"], validate=True)
native_line = b"/.codex/hooks/native-added.md"
runtime_line = b"/.trellis/runtime"
block_lines = block.splitlines()
if (len(block_lines) < 3 or native_line in block_lines
        or block_lines.count(runtime_line) != 1 or live.count(block) != 1):
    sys.exit("prior exclude must contain one runtime line/block and no new native leaf")
for owner in owners:
    if (base64.b64decode(owner["exclude"]["managed_block_base64"], validate=True) != block
            or base64.b64decode(owner["exclude"]["after_base64"], validate=True) != live):
        sys.exit("prior owners must agree with the shared live exclude bytes")
sorted_body = sorted([*block_lines[1:-1], native_line])
new_block = b"\n".join([block_lines[0], *sorted_body, block_lines[-1]]) + b"\n"
candidate = live.replace(block, new_block, 1)
b64 = lambda data: base64.b64encode(data).decode()
sha = lambda data: hashlib.sha256(data).hexdigest()
for owner in owners:
    after = base64.b64decode(owner["exclude"]["before_base64"], validate=True)
    if owner["exclude"]["managed_by_attachment"]:
        if after and not after.endswith(b"\n"):
            after += b"\n"
        after += new_block
    owner["release"] = "1.3.10"
    for artifact in owner["artifacts"]:
        if artifact["path"] == ".trellis/runtime":
            artifact["target"] = str(payload)
    owner["exclude"].update(after_base64=b64(after), after_sha256=sha(after),
                            managed_block_base64=b64(new_block), managed_block_sha256=sha(new_block))
    owner["exclude_block_hash"] = sha(new_block)
    arts = owner["artifacts"]
    owner["artifacts"] = ([a for a in arts if a["kind"] == "parent"] + new_parents.get(owner["worktree_root"], [])
        + [a for a in arts if a["kind"] != "parent"]
        + [{"kind": "symlink", "path": ".codex/hooks/native-added.md",
            "target": "../../.trellis/runtime/core-rules/native-added.md"}])
(sandbox / "expected-group.json").write_text(json.dumps(owners))
(sandbox / "expected-exclude").write_bytes(candidate)
PYTHON
  run diff -u "$SANDBOX/expected-exclude" "$PROJECT/.git/info/exclude"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  exclude_hash="$(sha256_file "$PROJECT/.git/info/exclude")" || return 1
  jq -s -e --slurpfile expected "$SANDBOX/expected-group.json" --arg hash "$exclude_hash" '
    sort_by(.worktree_root) == ($expected[0] | sort_by(.worktree_root))
    and all(.[] | select(.exclude.managed_by_attachment == true);
      .exclude.after_sha256 == $hash)' "$TRELLIS_HOME"/state/attachments/*/*.json || return 1
  [ "$(jq -cS 'del(.projects["personal/fixture-project"].checkouts[].release)' "$TRELLIS_HOME/registry.json")" = "$registry_before" ] || return 1
  jq -e '.projects["personal/fixture-project"].checkouts | length == 1 and all(.release == "1.3.10" and .harnesses == ["claude","codex"] and (.worktrees | length == 2))' "$TRELLIS_HOME/registry.json" || return 1
  before="$(reconcile_adopted_group_state)" || return 1
  managed="$(git -C "$PROJECT" config --local --get core.hooksPath)" || return 1
  for root in "$PROJECT" "$sibling"; do
    [ "$(readlink "$root/.trellis/runtime")" = "$TRELLIS_HOME/releases/1.3.10/payload" ] || return 1
    [ "$(readlink "$root/.codex/hooks/native-added.md")" = ../../.trellis/runtime/core-rules/native-added.md ] || return 1
    run "$ATTACH" attach --home "$TRELLIS_HOME" --fleet personal --release 1.3.10 "$root"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(readlink "$root/.codex/hooks/native-added.md")" = ../../.trellis/runtime/core-rules/native-added.md ] || return 1
    [ "$(git -C "$root" config --local --get-all core.hooksPath)" = "$managed" ] || return 1
    [ -z "$(git -C "$root" status --porcelain)" ] || return 1
  done
  [ "$(reconcile_adopted_group_state)" = "$before" ] || return 1
  [ -z "$(find "$TRELLIS_HOME/state/attachment-journals" -name '*.json' -print)" ] || return 1
}

# Real sealed releases, but private owner copies: exercise the inventory reader
# independently of live ownership verification (covered by the next test).
reconcile_inventory_check() {
  run bash -c '. "$1"; attach_reconcile_owner_surfaces "$2" "$3" "$4" "$5"' _ \
    "$ATTACH" "$TRELLIS_HOME" "$1" "$2" "$3"
}

@test "exact-owner reconcile inventory checks keep selection targets and fresh plans strict" {
  # A failed status check on the left of && does not stop Bats; later
  # successful checks can hide an accepted inventory. Guard both assertions.
  local owner current before
  run_attach --harness codex
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  owner="$(find "$TRELLIS_HOME/state/attachments" -name '*.json' -print)"
  make_release 1.2.4 native-growth
  current="$TRELLIS_HOME/releases/1.2.4/payload"
  jq --arg payload "$current" '.release = "1.2.4" | .artifacts |= map(
    if .path == ".trellis/runtime" then .target = $payload else . end)' "$owner" > "$SANDBOX/adopted.inventory"
  before="$(sha256_file "$owner")"
  reconcile_inventory_check "$SANDBOX/adopted.inventory" '["codex"]' recorded
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  reconcile_inventory_check "$SANDBOX/adopted.inventory" '["codex"]' full
  [ "$status" -eq 3 ] || { echo "$output"; return 1; }
  [[ "$output" == *'new tree inventory disagrees with full current plan'* ]] || { echo "$output"; return 1; }
  # Adding a nonempty harness must not be accepted as a historical subset.
  reconcile_inventory_check "$SANDBOX/adopted.inventory" '["claude","codex"]' recorded
  [ "$status" -eq 3 ] || { echo "$output"; return 1; }
  [[ "$output" == *'bound registry selection has no complete current/historical inventory match'* ]] || { echo "$output"; return 1; }
  reconcile_inventory_check "$SANDBOX/adopted.inventory" '["claude"]' recorded
  [ "$status" -eq 3 ] || { echo "$output"; return 1; }
  [[ "$output" == *'recorded leaf/kind/target disagrees with bound registry selection'* ]] || { echo "$output"; return 1; }
  # Preserve paths/kinds and the current runtime: only target membership
  # can reject this otherwise complete historical inventory.
  jq '.artifacts |= map(if .path == ".agents/rules/trellis.md" then .target = "foreign" else . end)' \
    "$SANDBOX/adopted.inventory" > "$SANDBOX/foreign.inventory"
  reconcile_inventory_check "$SANDBOX/foreign.inventory" '["codex"]' recorded
  [ "$status" -eq 3 ] || { echo "$output"; return 1; }
  [[ "$output" == *'recorded leaf/kind/target disagrees with bound registry selection'* ]] || { echo "$output"; return 1; }
  jq '.artifacts |= map(select(.path != ".agents/rules/trellis.md"))' \
    "$SANDBOX/adopted.inventory" > "$SANDBOX/incomplete.inventory"
  reconcile_inventory_check "$SANDBOX/incomplete.inventory" '["codex"]' recorded
  [ "$status" -eq 3 ] || { echo "$output"; return 1; }
  [[ "$output" == *'bound registry selection has no complete current/historical inventory match'* ]] || { echo "$output"; return 1; }
  [ "$(sha256_file "$owner")" = "$before" ]
  # A substituted historical payload is never a completeness witness.
  chmod u+w "$TRELLIS_HOME/releases/1.2.3/payload/core-rules/CLAUDE.md"
  printf '# tampered historical source\n' >> "$TRELLIS_HOME/releases/1.2.3/payload/core-rules/CLAUDE.md"
  reconcile_inventory_check "$SANDBOX/adopted.inventory" '["codex"]' recorded
  [ "$status" -eq 3 ] || { echo "$output"; return 1; }
  [[ "$output" == *'bound registry selection has no complete current/historical inventory match'* ]] || { echo "$output"; return 1; }
}

@test "exact-owner reconcile accepts a leaf the adopted release retired only with an older witness" {
  local owner current before
  run_attach --harness codex
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  owner="$(find "$TRELLIS_HOME/state/attachments" -name '*.json' -print)"
  make_release 1.2.4 native-retired
  current="$TRELLIS_HOME/releases/1.2.4/payload"
  jq --arg payload "$current" '.release = "1.2.4" | .artifacts |= map(
    if .path == ".trellis/runtime" then .target = $payload else . end)' "$owner" > "$SANDBOX/adopted.inventory"
  before="$(sha256_file "$owner")"
  # .agents/rules/trellis.md is absent from 1.2.4; 1.2.3 witnesses it exactly.
  reconcile_inventory_check "$SANDBOX/adopted.inventory" '["codex"]' recorded
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  reconcile_inventory_check "$SANDBOX/adopted.inventory" '["codex"]' full
  [ "$status" -eq 3 ] || { echo "$output"; return 1; }
  [[ "$output" == *'new tree inventory disagrees with full current plan'* ]] || { echo "$output"; return 1; }
  # An adoption that retired the link records the witness minus exactly that leaf.
  jq '.artifacts |= map(select(.path != ".agents/rules/trellis.md"))' \
    "$SANDBOX/adopted.inventory" > "$SANDBOX/retired.inventory"
  reconcile_inventory_check "$SANDBOX/retired.inventory" '["codex"]' recorded
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  # The witness still pins the retired leaf's target and admits no foreign leaf.
  jq '.artifacts |= map(if .path == ".agents/rules/trellis.md" then .target = "foreign" else . end)' \
    "$SANDBOX/adopted.inventory" > "$SANDBOX/foreign.inventory"
  reconcile_inventory_check "$SANDBOX/foreign.inventory" '["codex"]' recorded
  [ "$status" -eq 3 ] || { echo "$output"; return 1; }
  [[ "$output" == *'recorded leaf/kind/target disagrees with bound registry selection'* ]] || { echo "$output"; return 1; }
  jq '.artifacts += [.artifacts[] | select(.path == ".agents/rules/trellis.md") | .path = ".agents/rules/foreign.md"]' \
    "$SANDBOX/adopted.inventory" > "$SANDBOX/extra.inventory"
  reconcile_inventory_check "$SANDBOX/extra.inventory" '["codex"]' recorded
  [ "$status" -eq 3 ] || { echo "$output"; return 1; }
  [[ "$output" == *'recorded leaf/kind/target disagrees with bound registry selection'* ]] || { echo "$output"; return 1; }
  [ "$(sha256_file "$owner")" = "$before" ]
  # Without a verified older witness a retired leaf is indistinguishable from a foreign one.
  chmod u+w "$TRELLIS_HOME/releases/1.2.3/payload/core-rules/CLAUDE.md"
  printf '# tampered historical source\n' >> "$TRELLIS_HOME/releases/1.2.3/payload/core-rules/CLAUDE.md"
  reconcile_inventory_check "$SANDBOX/adopted.inventory" '["codex"]' recorded
  [ "$status" -eq 3 ] || { echo "$output"; return 1; }
  [[ "$output" == *'recorded leaf/kind/target disagrees with bound registry selection'* ]] || { echo "$output"; return 1; }
}

@test "exact-owner reconcile refuses missing recorded live artifacts without writes" {
  local before owner_before
  reconcile_drift_fixture
  rm "$PROJECT/.claude/rules/trellis.md"
  before="$(sha256_file "$TRELLIS_HOME/registry.json")"
  owner_before="$(sha256_file "$RECONCILE_OWNER")"
  reconcile_attach
  [ "$status" -eq 3 ] || { echo "$output"; return 1; }
  [[ "$output" == *'live artifacts disagree with recorded inventory'* ]] || false
  [ "$(sha256_file "$TRELLIS_HOME/registry.json")" = "$before" ]
  [ "$(sha256_file "$RECONCILE_OWNER")" = "$owner_before" ]
  [ ! -e "$RECONCILE_JOURNAL" ]
}

@test "exact-owner reconcile refuses mixed live releases with a whole-group remedy" {
  local sibling before
  reconcile_drift_fixture
  sibling="$(find "$TRELLIS_HOME/state/attachments" -name '*.json' -print | grep -Fv "$RECONCILE_OWNER")"
  jq '.release = "1.2.3"' "$sibling" > "$SANDBOX/mixed owner"
  chmod 600 "$SANDBOX/mixed owner"
  mv "$SANDBOX/mixed owner" "$sibling"
  before="$(sha256_file "$TRELLIS_HOME/registry.json")"
  reconcile_attach
  [ "$status" -eq 3 ] || return 1
  [[ "$output" == *"mixed live releases"*"detach/attach the whole checkout group"* ]] || return 1
  [ "$(sha256_file "$TRELLIS_HOME/registry.json")" = "$before" ] || return 1
  [ ! -e "$RECONCILE_JOURNAL" ]
}

@test "exact-owner reconcile recovery rolls forward before and after registry publication" {
  local phase
  reconcile_drift_fixture
  for phase in reconcile-prepared reconcile-registry; do
    run env ATTACHMENT_FAULT_PHASE="$phase" "$ATTACH" attach --home "$TRELLIS_HOME" --release 1.2.4 "$PROJECT"
    [ "$status" -eq 5 ] || { echo "$output"; return 1; }
    jq -e '.status == "reconciling" and .expected.release == "1.2.3" and .after.release == "1.2.4"' "$RECONCILE_JOURNAL" || return 1
    run "$ATTACH" recover --home "$TRELLIS_HOME" "$PROJECT"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    jq -e --arg checkout "$RECONCILE_CHECKOUT" '.projects["personal/fixture-project"].checkouts[$checkout].release == "1.2.4"' "$TRELLIS_HOME/registry.json" || return 1
    [ ! -e "$RECONCILE_JOURNAL" ] || return 1
    # Restore drift only for the second fault, never as a recovery operation.
    if [ "$phase" = reconcile-prepared ]; then
      jq --arg checkout "$RECONCILE_CHECKOUT" '.projects["personal/fixture-project"].checkouts[$checkout].release = "1.2.3"' "$TRELLIS_HOME/registry.json" > "$SANDBOX/stale again"
      chmod 600 "$SANDBOX/stale again"
      mv "$SANDBOX/stale again" "$TRELLIS_HOME/registry.json"
    fi
  done
}

@test "exact-owner reconcile preserves an unrelated publication after planning" {
  reconcile_drift_fixture
  run bash -c '
    . "$1"
    definition="$(declare -f _attachment_write_json)"
    eval "${definition/_attachment_write_json /real_write_json }"
    _attachment_write_json() {
      real_write_json "$@" || return "$?"
      case "$1" in */reconcile-*.json)
        jq '\''.projects["personal/fixture-project"].metadata.concurrent = "survives"'\'' "$TRELLIS_HOME/registry.json" > "$TRELLIS_HOME/next.json"
        chmod 600 "$TRELLIS_HOME/next.json"
        mv "$TRELLIS_HOME/next.json" "$TRELLIS_HOME/registry.json" ;;
      esac
    }
    attach_cmd_attach --home "$2" --release 1.2.4 "$3"
  ' _ "$ATTACH" "$TRELLIS_HOME" "$PROJECT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  jq -e '.projects["personal/fixture-project"].metadata.concurrent == "survives"' "$TRELLIS_HOME/registry.json"
}

@test "exact-owner reconcile refuses a selected-checkout CAS race before publication" {
  reconcile_drift_fixture
  run bash -c '
    . "$1"
    definition="$(declare -f _attachment_write_json)"
    eval "${definition/_attachment_write_json /real_write_json }"
    _attachment_write_json() {
      real_write_json "$@" || return "$?"
      case "$1" in */reconcile-*.json)
        jq '\''.projects["personal/fixture-project"].checkouts[].harnesses = ["claude"]'\'' "$TRELLIS_HOME/registry.json" > "$TRELLIS_HOME/next.json"
        chmod 600 "$TRELLIS_HOME/next.json"
        mv "$TRELLIS_HOME/next.json" "$TRELLIS_HOME/registry.json" ;;
      esac
    }
    attach_cmd_attach --home "$2" --release 1.2.4 "$3"
  ' _ "$ATTACH" "$TRELLIS_HOME" "$PROJECT"
  [ "$status" -eq 3 ] || return 1
  [[ "$output" == *"checkout snapshot conflict before publication"* ]] || return 1
  jq -e --arg checkout "$RECONCILE_CHECKOUT" '.projects["personal/fixture-project"].checkouts[$checkout].release == "1.2.3"' "$TRELLIS_HOME/registry.json" || return 1
}

@test "exact-owner reconcile recovery refuses a tampered old-release journal" {
  local before
  reconcile_drift_fixture
  run env ATTACHMENT_FAULT_PHASE=reconcile-prepared "$ATTACH" attach --home "$TRELLIS_HOME" --release 1.2.4 "$PROJECT"
  [ "$status" -eq 5 ] || { echo "$output"; false; }
  jq '.owner.release = "1.2.3" | .after.release = "1.2.3"' "$RECONCILE_JOURNAL" > "$SANDBOX/tampered journal"
  chmod 600 "$SANDBOX/tampered journal"
  mv "$SANDBOX/tampered journal" "$RECONCILE_JOURNAL"
  before="$(sha256_file "$TRELLIS_HOME/registry.json")"
  run "$ATTACH" recover --home "$TRELLIS_HOME" "$PROJECT"
  [ "$status" -eq 3 ] || return 1
  [[ "$output" == *"stale or invalid reconcile journal"* ]] || return 1
  [ "$(sha256_file "$TRELLIS_HOME/registry.json")" = "$before" ] || return 1
  [ -f "$RECONCILE_JOURNAL" ]
}

@test "exact-owner reconcile does not normalize unrelated retired harness rows" {
  local before
  reconcile_drift_fixture
  jq --arg root "$SANDBOX/absent unrelated root" --arg id "$(printf '%s' "$SANDBOX/absent unrelated common" | shasum -a 256 | cut -d ' ' -f 1)" '
    .projects["personal/unrelated"] = {fleet:"personal",project_id:"unrelated",status:"unavailable",metadata:{},checkouts:{($id):{root:$root,git_common_dir:($root+"/common"),harnesses:["omp"],worktrees:{}}}}
  ' "$TRELLIS_HOME/registry.json" > "$SANDBOX/legacy registry"
  chmod 600 "$SANDBOX/legacy registry"
  mv "$SANDBOX/legacy registry" "$TRELLIS_HOME/registry.json"
  before="$(sha256_file "$TRELLIS_HOME/registry.json")"
  reconcile_attach
  [ "$status" -eq 4 ] || return 1
  [[ "$output" == *"registry failed schema-aware validation"* ]] || return 1
  [ "$(sha256_file "$TRELLIS_HOME/registry.json")" = "$before" ] || return 1
  [ ! -e "$RECONCILE_JOURNAL" ]
}

@test "exact-owner reconcile detects a false-success registry writer before rc0" {
  reconcile_drift_fixture
  run bash -c '
    . "$1"
    local_registry_write_locked_bound_rows() { return 0; }
    attach_cmd_attach --home "$2" --release 1.2.4 "$3"
  ' _ "$ATTACH" "$TRELLIS_HOME" "$PROJECT"
  [ "$status" -eq 3 ] || return 1
  [[ "$output" == *"registry postcondition failed"* ]] || return 1
  [ -f "$RECONCILE_JOURNAL" ] || return 1
}

@test "collision preflight leaves every destination and exclude byte untouched" {
  printf 'project-owned\n' > "$PROJECT/.claude"
  printf 'keep\n' > "$PROJECT/.git/info/exclude"
  exclude_before="$(sha256_file "$PROJECT/.git/info/exclude")"

  run_attach

  [ "$status" -eq 3 ]
  [ "$(sha256_file "$PROJECT/.git/info/exclude")" = "$exclude_before" ]
  [ ! -e "$PROJECT/.trellis/runtime" ]
  [ ! -d "$TRELLIS_HOME/state/attachment-journals" ] || [ -z "$(find "$TRELLIS_HOME/state/attachment-journals" -name '*.json' -print)" ]
}

@test "managed exclude preserves preexisting bytes and refuses duplicate malformed blocks" {
  printf 'alpha\n\n# final-without-newline' > "$PROJECT/.git/info/exclude"
  run_attach
  [ "$status" -eq 0 ]
  grep -F 'alpha' "$PROJECT/.git/info/exclude"
  grep -F '# final-without-newline' "$PROJECT/.git/info/exclude"

  OTHER="$SANDBOX/other"
  mkdir "$OTHER"
  git init -q "$OTHER"
  printf '{"schema_version":1,"project_id":"other"}\n' > "$OTHER/.trellis.json"
  printf '%s\n%s\n%s\n%s\n' '# --- Trellis local attachment exclude block ---' '/.trellis/' '# --- end Trellis local attachment exclude block ---' '# --- Trellis local attachment exclude block ---' > "$OTHER/.git/info/exclude"
  run "$ATTACH" attach --home "$TRELLIS_HOME" --fleet personal --release 1.2.3 "$OTHER"
  [ "$status" -eq 3 ]
}

@test "recover locates matching interrupted journal and restores exact exclude pre-state" {
  printf 'project-owned\n' > "$PROJECT/.git/info/exclude"
  ATTACHMENT_FAULT_PHASE=prepared run_attach
  [ "$status" -eq 5 ]
  journal="$(find "$TRELLIS_HOME/state/attachment-journals" -name '*.json' -print)"
  [ -f "$journal" ]
  grep -F '# --- Trellis local attachment exclude block ---' "$PROJECT/.git/info/exclude"

  run "$ATTACH" recover --home "$TRELLIS_HOME" "$PROJECT"
  [ "$status" -eq 0 ]
  [ "$(cat "$PROJECT/.git/info/exclude")" = 'project-owned' ]
  [ ! -e "$journal" ]
  [ ! -e "$PROJECT/.trellis/runtime" ]
}

registered_attachments() {
  jq '[.. | objects | select(has("attachment_id"))] | length' "$TRELLIS_HOME/registry.json"
}

@test "recover after a kill keeps its journal while another writer holds the destination" {
  local journal path stage
  printf 'project-owned\n' > "$PROJECT/.git/info/exclude"
  ATTACHMENT_FAULT_PHASE=prepared run_attach
  [ "$status" -eq 5 ]
  journal="$(find "$TRELLIS_HOME/state/attachment-journals" -name '*.json' -print)"
  # The kill came after the first artifact was staged and before it was
  # published; then another writer created that artifact's destination.
  . "$ATTACH"
  path="$(jq -r '.artifacts[0] | select(.kind == "parent") | .path' "$journal")"
  [ -n "$path" ] && [ "$path" = "${path##*/}" ] || false
  stage="$PROJECT/.$path.attachment-stage-$(jq -r '.attachment_id' "$journal").abc123"
  mkdir -m 700 "$stage"
  jq -cS --arg stage "$stage" --arg staged "$(fixture_dev_ino "$stage")" --arg parent "$(fixture_dev_ino "$PROJECT")" \
    '.pending = {artifact: .artifacts[0], staging_path: $stage, staging_identity: $staged,
      destination_identity: null, parent_identity: $parent}' "$journal" > "$journal.next"
  chmod 600 "$journal.next"
  mv "$journal.next" "$journal"
  mkdir "$PROJECT/$path"

  run "$ATTACH" recover --home "$TRELLIS_HOME" "$PROJECT"
  [ "$status" -eq 3 ] || { echo "$output"; return 1; }
  [ -d "$PROJECT/$path" ]
  # The exclude block and the registry row are still there, so the journal that
  # says how to undo them must be too.
  grep -qF '# --- Trellis local attachment exclude block ---' "$PROJECT/.git/info/exclude"
  [ "$(registered_attachments)" -eq 1 ]
  [ -f "$journal" ]

  rmdir "$PROJECT/$path"
  run "$ATTACH" recover --home "$TRELLIS_HOME" "$PROJECT"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(cat "$PROJECT/.git/info/exclude")" = 'project-owned' ]
  [ "$(registered_attachments)" -eq 0 ]
  [ ! -e "$journal" ]
  run_attach
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

# Attach while another writer acts on DESTINATION as the publisher reaches LABEL
# for it: "pending" comes before that artifact's stage exists, "staging_identity"
# after. The writer creates a folder with a file in it.
run_raced_attach() {
  run env RACE_LABEL="$1" RACE_DESTINATION="$PROJECT/$2" bash -c '
    . "$1"
    set +u
    program=$(_attachment_commit_program) || exit 99
    racing=${program/"    return None  # crash-test seam"/"    if label == \"pending\":
        checkpoint.stage = sys._getframe(1).f_locals[\"record\"][\"staging_path\"]
    if label == os.environ[\"RACE_LABEL\"]:
        parent, name = os.path.split(checkpoint.stage)
        destination = parent + \"/\" + name[1:name.index(\".attachment-stage-\")]
        if destination == os.environ[\"RACE_DESTINATION\"]:
            os.mkdir(destination)
            with open(destination + \"/note\", \"w\") as handle:
                handle.write(\"theirs\")
    return None"}
    [ "$racing" != "$program" ] || exit 99
    _attachment_commit_program() { printf "%s\n" "$racing"; }
    attach_cmd_attach --home "$2" --fleet personal --release 1.2.3 "$3"
  ' _ "$ATTACH" "$TRELLIS_HOME" "$PROJECT"
}

# A refused attach keeps the other writer's folder and the folders above it, and
# nothing else; with that folder gone, attach and detach work.
raced_attach_undoes_itself() {
  local label=$1 destination=$2 entry expected=""
  printf 'project-owned\n' > "$PROJECT/.git/info/exclude"
  run_raced_attach "$label" "$destination"
  [ "$status" -eq 3 ] || { echo "$label $destination: attach exited $status: $output"; return 1; }
  [ "$(cat "$PROJECT/$destination/note")" = theirs ] || { echo "$label $destination: the other folder changed"; return 1; }
  entry=$(find "$TRELLIS_HOME/state" -type f \( -path '*/attachment-journals/*' -o -path '*/attachment-progress/*' \) -print)
  [ -z "$entry" ] || { echo "$label $destination: left $entry"; return 1; }
  [ "$(cat "$PROJECT/.git/info/exclude")" = project-owned ] || { echo "$label $destination: exclude block left"; return 1; }
  [ "$(registered_attachments)" -eq 0 ] || { echo "$label $destination: registry row left"; return 1; }
  entry=$destination
  while [ "$entry" != . ]; do
    expected="$expected./$entry"$'\n'
    entry=$(dirname "$entry")
  done
  expected=$(printf '%s./%s/note\n./.trellis.json\n' "$expected" "$destination" | LC_ALL=C sort)
  entry=$(cd "$PROJECT" && find . -path ./.git -prune -o ! -path . -print | LC_ALL=C sort)
  [ "$entry" = "$expected" ] || { echo "$label $destination: project now holds $entry"; return 1; }

  rm "$PROJECT/$destination/note"
  rmdir "$PROJECT/$destination"
  run_attach
  [ "$status" -eq 0 ] || { echo "$label $destination: second attach exited $status: $output"; return 1; }
  run "$ATTACH" detach --home "$TRELLIS_HOME" "$PROJECT"
  [ "$status" -eq 0 ] || { echo "$label $destination: detach exited $status: $output"; return 1; }
}

@test "attach that loses a top-level path after staging it leaves nothing behind and can run again" {
  # The third artifact, so there is an applied prefix to undo as well.
  raced_attach_undoes_itself staging_identity .trellis
}

@test "attach that finds a top-level path taken before staging it leaves nothing behind and can run again" {
  raced_attach_undoes_itself pending .trellis
}

@test "attach that finds a path taken in a folder it just made keeps only that folder and can run again" {
  raced_attach_undoes_itself pending .trellis/runtime
}

@test "attach that loses a staged path in a folder it just made keeps only that folder and can run again" {
  raced_attach_undoes_itself staging_identity .claude/rules
}

@test "relink repairs a missing owned anchor but refuses wrong immutable release" {
  run_attach
  [ "$status" -eq 0 ]
  rm "$PROJECT/.trellis/runtime"
  run "$ATTACH" relink --home "$TRELLIS_HOME" "$PROJECT"
  [ "$status" -eq 0 ]
  [ -L "$PROJECT/.trellis/runtime" ]

  rm "$PROJECT/.trellis/runtime"
  ln -s "$SANDBOX/wrong-release" "$PROJECT/.trellis/runtime"
  run "$ATTACH" relink --home "$TRELLIS_HOME" "$PROJECT"
  [ "$status" -eq 4 ]
}

@test "relink rejects a root replacement at the pinned runtime anchor sink" {
  local expected real_python python_dir barrier continue_file output_file relink_pid relink_status original_project
  run_attach
  [ "$status" -eq 0 ]
  expected="$(readlink "$PROJECT/.trellis/runtime")"
  real_python="$(command -v python3)"
  [ -n "$real_python" ]
  python_dir="$SANDBOX/pinned-python"
  barrier="$SANDBOX/pinned-runtime-anchor-entered"
  continue_file="$SANDBOX/pinned-runtime-anchor-continue"
  output_file="$SANDBOX/pinned-runtime-anchor-output"
  original_project="$SANDBOX/original-project"
  mkdir -p "$python_dir"
  cat > "$python_dir/python3" <<'SH'
#!/bin/sh
if [ "$#" -eq 9 ] && [ "$1" = -I ] && [ "$2" = - ] && [ "$3" = "$T14_PINNED_RUNTIME_ROOT" ]; then
  : > "$T14_PINNED_RUNTIME_BARRIER"
  while [ ! -e "$T14_PINNED_RUNTIME_CONTINUE" ]; do
    /bin/sleep 0.01
  done
fi
exec "$T14_PINNED_RUNTIME_PYTHON" "$@"
SH
  chmod 755 "$python_dir/python3"

  T14_PINNED_RUNTIME_ROOT="$PROJECT" \
  T14_PINNED_RUNTIME_BARRIER="$barrier" \
    T14_PINNED_RUNTIME_CONTINUE="$continue_file" \
    T14_PINNED_RUNTIME_PYTHON="$real_python" \
    PATH="$python_dir:$PATH" \
    "$ATTACH" relink --home "$TRELLIS_HOME" "$PROJECT" > "$output_file" 2>&1 &
  relink_pid=$!
  for _ in $(seq 1 500); do
    [ -e "$barrier" ] && break
    /bin/sleep 0.01
  done
  if [ ! -e "$barrier" ]; then
    : > "$continue_file"
    wait "$relink_pid" || true
    cat "$output_file"
    false
  fi

  mv "$PROJECT" "$original_project"
  mkdir -p "$PROJECT/.trellis"
  ln -s "$expected" "$PROJECT/.trellis/runtime"
  : > "$continue_file"
  if wait "$relink_pid"; then
    relink_status=0
  else
    relink_status=$?
  fi

  [ "$relink_status" -eq 3 ]
  [ "$(readlink "$PROJECT/.trellis/runtime")" = "$expected" ]
  [[ "$(cat "$output_file")" == *"runtime anchor changed or its pinned identity no longer matches"* ]] || { cat "$output_file"; false; }
}

@test "relink rejects a Git identity replacement after checkout lock acquisition" {
  local common checkout lock real_git git_dir barrier continue_file output_file relink_pid relink_status original_project replacement_common
  run_attach
  [ "$status" -eq 0 ]
  common="$(git -C "$PROJECT" rev-parse --git-common-dir)"
  case "$common" in
    /*) ;;
    *) common="$PROJECT/$common" ;;
  esac
  common="$(canonical_dir "$common")"
  checkout="$(printf '%s' "$common" | shasum -a 256 | cut -d ' ' -f1)"
  lock="$TRELLIS_HOME/state/locks/attachment-checkout-$checkout.lock"
  real_git="$(command -v git)"
  [ -n "$real_git" ]
  git_dir="$SANDBOX/identity-git"
  barrier="$SANDBOX/fresh-identity-entered"
  replacement_common="$SANDBOX/replacement-common"
  continue_file="$SANDBOX/fresh-identity-continue"
  output_file="$SANDBOX/fresh-identity-output"
  original_project="$SANDBOX/original-project"
  mkdir -p "$git_dir"
  cat > "$git_dir/git" <<'SH'
#!/bin/sh
if [ -L "$T15_FRESH_IDENTITY_LOCK" ] && [ ! -e "$T15_FRESH_IDENTITY_BARRIER" ]; then
  : > "$T15_FRESH_IDENTITY_BARRIER"
  while [ ! -e "$T15_FRESH_IDENTITY_CONTINUE" ]; do
    /bin/sleep 0.01
  done
fi
exec "$T15_FRESH_IDENTITY_GIT" "$@"
SH
  chmod 755 "$git_dir/git"

  T15_FRESH_IDENTITY_LOCK="$lock" \
    T15_FRESH_IDENTITY_BARRIER="$barrier" \
    T15_FRESH_IDENTITY_CONTINUE="$continue_file" \
    T15_FRESH_IDENTITY_GIT="$real_git" \
    PATH="$git_dir:$PATH" \
    "$ATTACH" relink --home "$TRELLIS_HOME" "$PROJECT" > "$output_file" 2>&1 &
  relink_pid=$!
  for _ in $(seq 1 500); do
    [ -e "$barrier" ] && break
    /bin/sleep 0.01
  done
  if [ ! -e "$barrier" ]; then
    : > "$continue_file"
    wait "$relink_pid" || true
    cat "$output_file"
    false
  fi

  mv "$PROJECT" "$original_project"
  cp -R "$original_project" "$PROJECT"
  rm -rf "$PROJECT/.git"
  "$real_git" init -q --separate-git-dir "$replacement_common" "$PROJECT"
  cp "$original_project/.git/info/exclude" "$replacement_common/info/exclude"
  rm "$PROJECT/.trellis/runtime"
  : > "$continue_file"
  if wait "$relink_pid"; then
    relink_status=0
  else
    relink_status=$?
  fi

  [ "$relink_status" -eq 3 ] || { cat "$output_file"; false; }
  [ ! -e "$PROJECT/.trellis/runtime" ]
  [ ! -L "$PROJECT/.trellis/runtime" ]
  [[ "$(cat "$output_file")" == *"Git worktree identity changed while holding the checkout lock"* ]] || { cat "$output_file"; false; }
}

@test "recover rejects a journal byte change after checkout lock acquisition" {
  local journal journal_sha rewritten_sha common checkout lock real_git git_dir barrier continue_file output_file recover_pid recover_status rewritten
  ATTACHMENT_FAULT_PHASE=prepared run_attach
  [ "$status" -eq 5 ]
  journal="$(find "$TRELLIS_HOME/state/attachment-journals" -name '*.json' -print)"
  [ -f "$journal" ]
  journal_sha="$(sha256_file "$journal")"
  common="$(git -C "$PROJECT" rev-parse --git-common-dir)"
  case "$common" in
    /*) ;;
    *) common="$PROJECT/$common" ;;
  esac
  common="$(canonical_dir "$common")"
  checkout="$(printf '%s' "$common" | shasum -a 256 | cut -d ' ' -f1)"
  lock="$TRELLIS_HOME/state/locks/attachment-checkout-$checkout.lock"
  real_git="$(command -v git)"
  git_dir="$SANDBOX/journal-race-git"
  barrier="$SANDBOX/journal-race-entered"
  continue_file="$SANDBOX/journal-race-continue"
  output_file="$SANDBOX/journal-race-output"
  rewritten="$SANDBOX/journal-race-rewritten"
  mkdir -p "$git_dir"
  cat > "$git_dir/git" <<'SH'
#!/bin/sh
if [ -L "$T15_JOURNAL_LOCK" ] && [ ! -e "$T15_JOURNAL_BARRIER" ]; then
  : > "$T15_JOURNAL_BARRIER"
  while [ ! -e "$T15_JOURNAL_CONTINUE" ]; do
    /bin/sleep 0.01
  done
fi
exec "$T15_JOURNAL_GIT" "$@"
SH
  chmod 755 "$git_dir/git"

  T15_JOURNAL_LOCK="$lock" \
    T15_JOURNAL_BARRIER="$barrier" \
    T15_JOURNAL_CONTINUE="$continue_file" \
    T15_JOURNAL_GIT="$real_git" \
    PATH="$git_dir:$PATH" \
    "$ATTACH" recover --home "$TRELLIS_HOME" --expected-journal-sha256 "$journal_sha" "$PROJECT" > "$output_file" 2>&1 &
  recover_pid=$!
  for _ in $(seq 1 500); do
    [ -e "$barrier" ] && break
    /bin/sleep 0.01
  done
  if [ ! -e "$barrier" ]; then
    : > "$continue_file"
    wait "$recover_pid" || true
    cat "$output_file"
    false
  fi

  cp "$journal" "$rewritten"
  printf '\n' >> "$rewritten"
  chmod 600 "$rewritten"
  mv -f "$rewritten" "$journal"
  rewritten_sha="$(sha256_file "$journal")"
  : > "$continue_file"
  if wait "$recover_pid"; then
    recover_status=0
  else
    recover_status=$?
  fi

  [ "$recover_status" -eq 3 ] || { cat "$output_file"; false; }
  [ "$(sha256_file "$journal")" = "$rewritten_sha" ]
  [ -f "$journal" ]
  [[ "$(cat "$output_file")" == *"expected attachment journal changed while waiting for delegated recovery"* ]] || { cat "$output_file"; false; }
}

@test "relink rejects a symlinked ownership parent after checkout lock acquisition" {
  local owner owner_parent owner_sha256 owner_parent_dev_ino expected common checkout lock real_git git_dir barrier continue_file output_file relink_pid relink_status original_parent
  run_attach
  [ "$status" -eq 0 ]
  owner="$(find "$TRELLIS_HOME/state/attachments" -name '*.json' -print)"
  owner_parent="$(dirname "$owner")"
  owner_sha256="$(sha256_file "$owner")"
  owner_parent_dev_ino="$(fixture_dev_ino "$owner_parent")"
  expected="$(readlink "$PROJECT/.trellis/runtime")"
  common="$(git -C "$PROJECT" rev-parse --git-common-dir)"
  case "$common" in
    /*) ;;
    *) common="$PROJECT/$common" ;;
  esac
  common="$(canonical_dir "$common")"
  checkout="$(printf '%s' "$common" | shasum -a 256 | cut -d ' ' -f1)"
  lock="$TRELLIS_HOME/state/locks/attachment-checkout-$checkout.lock"
  real_git="$(command -v git)"
  git_dir="$SANDBOX/owner-parent-race-git"
  barrier="$SANDBOX/owner-parent-race-entered"
  continue_file="$SANDBOX/owner-parent-race-continue"
  output_file="$SANDBOX/owner-parent-race-output"
  original_parent="$SANDBOX/original-owner-parent"
  mkdir -p "$git_dir"
  cat > "$git_dir/git" <<'SH'
#!/bin/sh
if [ -L "$T15_OWNER_PARENT_LOCK" ] && [ ! -e "$T15_OWNER_PARENT_BARRIER" ]; then
  : > "$T15_OWNER_PARENT_BARRIER"
  while [ ! -e "$T15_OWNER_PARENT_CONTINUE" ]; do
    /bin/sleep 0.01
  done
fi
exec "$T15_OWNER_PARENT_GIT" "$@"
SH
  chmod 755 "$git_dir/git"

  T15_OWNER_PARENT_LOCK="$lock" \
    T15_OWNER_PARENT_BARRIER="$barrier" \
    T15_OWNER_PARENT_CONTINUE="$continue_file" \
    T15_OWNER_PARENT_GIT="$real_git" \
    PATH="$git_dir:$PATH" \
    "$ATTACH" relink --home "$TRELLIS_HOME" \
      --expected-owner-sha256 "$owner_sha256" \
      --expected-owner-parent-dev-ino "$owner_parent_dev_ino" \
      "$PROJECT" > "$output_file" 2>&1 &
  relink_pid=$!
  for _ in $(seq 1 500); do
    [ -e "$barrier" ] && break
    /bin/sleep 0.01
  done
  if [ ! -e "$barrier" ]; then
    : > "$continue_file"
    wait "$relink_pid" || true
    cat "$output_file"
    false
  fi

  mv "$owner_parent" "$original_parent"
  ln -s "$original_parent" "$owner_parent"
  : > "$continue_file"
  if wait "$relink_pid"; then
    relink_status=0
  else
    relink_status=$?
  fi

  [ "$relink_status" -eq 3 ] || { cat "$output_file"; false; }
  [ "$(readlink "$PROJECT/.trellis/runtime")" = "$expected" ]
  [[ "$(cat "$output_file")" == *"expected attachment owner changed while waiting for delegated repair"* ]] || { cat "$output_file"; false; }
  rm "$owner_parent"
  mv "$original_parent" "$owner_parent"
}

@test "relink rejects same-path root and common directory swaps after checkout lock acquisition" {
  local common checkout lock real_git git_dir barrier continue_file output_file relink_pid relink_status original_project original_common expected
  make_separate_gitdir_project
  run_attach
  [ "$status" -eq 0 ]
  common="$PROJECT_COMMON"
  checkout="$(printf '%s' "$common" | shasum -a 256 | cut -d ' ' -f1)"
  lock="$TRELLIS_HOME/state/locks/attachment-checkout-$checkout.lock"
  real_git="$(command -v git)"
  git_dir="$SANDBOX/root-common-race-git"
  barrier="$SANDBOX/root-common-race-entered"
  continue_file="$SANDBOX/root-common-race-continue"
  output_file="$SANDBOX/root-common-race-output"
  original_project="$SANDBOX/original-project"
  original_common="$SANDBOX/original-common"
  expected="$(readlink "$PROJECT/.trellis/runtime")"
  mkdir -p "$git_dir"
  cat > "$git_dir/git" <<'SH'
#!/bin/sh
if [ -L "$T15_ROOT_COMMON_LOCK" ] && [ ! -e "$T15_ROOT_COMMON_BARRIER" ]; then
  : > "$T15_ROOT_COMMON_BARRIER"
  while [ ! -e "$T15_ROOT_COMMON_CONTINUE" ]; do
    /bin/sleep 0.01
  done
fi
exec "$T15_ROOT_COMMON_GIT" "$@"
SH
  chmod 755 "$git_dir/git"

  T15_ROOT_COMMON_LOCK="$lock" \
    T15_ROOT_COMMON_BARRIER="$barrier" \
    T15_ROOT_COMMON_CONTINUE="$continue_file" \
    T15_ROOT_COMMON_GIT="$real_git" \
    PATH="$git_dir:$PATH" \
    "$ATTACH" relink --home "$TRELLIS_HOME" "$PROJECT" > "$output_file" 2>&1 &
  relink_pid=$!
  for _ in $(seq 1 500); do
    [ -e "$barrier" ] && break
    /bin/sleep 0.01
  done
  if [ ! -e "$barrier" ]; then
    : > "$continue_file"
    wait "$relink_pid" || true
    cat "$output_file"
    false
  fi

  mv "$PROJECT" "$original_project"
  cp -R "$original_project" "$PROJECT"
  rm "$PROJECT/.trellis/runtime"
  ln -s "$expected" "$PROJECT/.trellis/runtime"
  mv "$common" "$original_common"
  cp -R "$original_common" "$common"
  : > "$continue_file"
  if wait "$relink_pid"; then
    relink_status=0
  else
    relink_status=$?
  fi

  [ "$relink_status" -eq 3 ] || { cat "$output_file"; false; }
  [ "$(readlink "$PROJECT/.trellis/runtime")" = "$expected" ]
  [[ "$(cat "$output_file")" == *"Git worktree filesystem identity changed while holding the checkout lock"* ]] || { cat "$output_file"; false; }
}

@test "harness selector attaches only the requested native surface" {
  run_attach --harness codex
  [ "$status" -eq 0 ]
  [ -L "$PROJECT/.trellis/runtime" ]
  [ ! -e "$PROJECT/.claude" ]
  [ -L "$PROJECT/.agents/rules/trellis.md" ]
  [ -z "$(git -C "$PROJECT" status --porcelain)" ]
}

@test "fault rollback preserves a preexisting empty harness parent" {
  mkdir "$PROJECT/.claude"
  exclude_before="$(sha256_file "$PROJECT/.git/info/exclude")"
  ATTACHMENT_FAULT_PHASE=4 run_attach
  [ "$status" -eq 5 ]
  [ -d "$PROJECT/.claude" ]
  [ ! -e "$PROJECT/.claude/rules" ]
  [ ! -e "$PROJECT/.trellis/runtime" ]
  [ "$(sha256_file "$PROJECT/.git/info/exclude")" = "$exclude_before" ]
}

@test "owner-published recovery keeps excludes and registers the committed attachment" {
  ATTACHMENT_FAULT_PHASE=owner-published run_attach
  [ "$status" -eq 5 ]
  journal="$(find "$TRELLIS_HOME/state/attachment-journals" -name '*.json' -print)"
  owner="$(find "$TRELLIS_HOME/state/attachments" -name '*.json' -print)"
  [ -f "$journal" ]
  [ -f "$owner" ]
  [ -L "$PROJECT/.trellis/runtime" ]
  grep -F '# --- Trellis local attachment exclude block ---' "$PROJECT/.git/info/exclude"

  run "$ATTACH" recover --home "$TRELLIS_HOME" "$PROJECT"
  [ "$status" -eq 0 ]
  [ ! -e "$journal" ]
  [ -f "$owner" ]
  [ -L "$PROJECT/.trellis/runtime" ]
  attachment_id="$(jq -r '.attachment_id' "$owner")"
  jq -e --arg attachment_id "$attachment_id" 'any(.. | objects; .attachment_id? == $attachment_id)' "$TRELLIS_HOME/registry.json"
  [ -z "$(git -C "$PROJECT" status --porcelain)" ]
}

@test "relink refuses a modified owned leaf before recreating the anchor" {
  run_attach
  [ "$status" -eq 0 ]
  rm "$PROJECT/.trellis/runtime"
  rm "$PROJECT/.agents/rules/trellis.md"
  ln -s wrong-target "$PROJECT/.agents/rules/trellis.md"

  run "$ATTACH" relink --home "$TRELLIS_HOME" "$PROJECT"
  [ "$status" -eq 3 ]
  [ ! -e "$PROJECT/.trellis/runtime" ]
}

@test "linked worktrees reuse one exact committed common exclude block" {
  run_attach
  [ "$status" -eq 0 ]
  WORKTREE="$SANDBOX/linked worktree"
  git -C "$PROJECT" worktree add -q -b fixture-linked "$WORKTREE"

  run "$ATTACH" attach --home "$TRELLIS_HOME" --fleet personal --release 1.2.3 "$WORKTREE"
  [ "$status" -eq 0 ]
  [ -L "$WORKTREE/.trellis/runtime" ]
  [ -L "$WORKTREE/.agents/rules/trellis.md" ]
  [ "$(grep -c '^# --- Trellis local attachment exclude block ---$' "$PROJECT/.git/info/exclude")" -eq 1 ]
  [ "$(find "$TRELLIS_HOME/state/attachments" -name '*.json' -print | wc -l | tr -d ' ')" -eq 2 ]
  jq -s -e 'map(.exclude.managed_by_attachment) | sort == [false, true]' $(find "$TRELLIS_HOME/state/attachments" -name '*.json' -print)
  [ -z "$(git -C "$PROJECT" status --porcelain)" ]
  [ -z "$(git -C "$WORKTREE" status --porcelain)" ]
}

@test "idempotent attach rejects harness and environment override drift" {
  run_attach --harness codex
  [ "$status" -eq 0 ]

  run_attach --harness claude
  [ "$status" -eq 3 ]
  run env TRELLIS_RELEASE=1.2.4 "$ATTACH" attach --home "$TRELLIS_HOME" --harness codex "$PROJECT"
  [ "$status" -eq 3 ]
  run env TRELLIS_FLEET=work "$ATTACH" attach --home "$TRELLIS_HOME" --harness codex "$PROJECT"
  [ "$status" -eq 3 ]
  run_attach --harness codex
  [ "$status" -eq 0 ]
}

@test "exclude publish failure rolls back its prepared journal without project writes" {
  exclude_before="$(sha256_file "$PROJECT/.git/info/exclude")"
  # shellcheck disable=SC1090
  . "$ATTACH"
  attach_exclude_publish() {
    return "$TRELLIS_EX_CONFLICT"
  }

  run attach_cmd_attach --home "$TRELLIS_HOME" --fleet personal --release 1.2.3 "$PROJECT"
  [ "$status" -eq 3 ]
  [ "$(sha256_file "$PROJECT/.git/info/exclude")" = "$exclude_before" ]
  [ ! -e "$PROJECT/.trellis/runtime" ]
  [ -z "$(find "$TRELLIS_HOME/state/attachment-journals" -name '*.json' -print)" ]
  [ -z "$(find "$TRELLIS_HOME/state/attachments" -name '*.json' -print)" ]
}

@test "managed pre-push freezes the Husky carrier and is byte-idempotent" {
  mkdir "$PROJECT/.husky"

  run_attach

  [ "$status" -eq 0 ]
  managed="$(managed_hooks_path)"
  [ "$(cat "$managed/pre-push-source")" = "core-rules/husky/pre-push" ]
  [ -x "$managed/pre-push" ]
  [ -x "$managed/post-checkout" ]
  [ ! -e "$PROJECT/.husky/pre-push" ]
  before_pre_push="$(sha256_file "$managed/pre-push")"
  before_post_checkout="$(sha256_file "$managed/post-checkout")"
  before_source="$(sha256_file "$managed/pre-push-source")"

  run_attach

  [ "$status" -eq 0 ]
  [ "$(sha256_file "$managed/pre-push")" = "$before_pre_push" ]
  [ "$(sha256_file "$managed/post-checkout")" = "$before_post_checkout" ]
  [ "$(sha256_file "$managed/pre-push-source")" = "$before_source" ]
  [ "$(cat "$managed/pre-push-source")" = "core-rules/husky/pre-push" ]
}

@test "staged pre-push dispatcher fault leaves no private hook state and retries cleanly" {
  ATTACHMENT_FAULT_PHASE=hooks-staged run_attach

  [ "$status" -eq 5 ]
  owner="$(find "$TRELLIS_HOME/state/attachments" -name '*.json' -print)"
  managed="$(jq -r '.git_hooks.managed_hooks_path' "$owner")"
  [ ! -e "$managed" ]
  [ ! -L "$managed" ]
  [ ! -e "$PROJECT/.trellis/runtime" ]
  [ ! -L "$PROJECT/.trellis/runtime" ]

  ATTACHMENT_FAULT_PHASE=hooks-staged run_attach
  [ "$status" -eq 5 ]
  [ ! -e "$PROJECT/.trellis/runtime" ]
  [ ! -L "$PROJECT/.trellis/runtime" ]

  run_attach

  [ "$status" -eq 0 ]
  [ -x "$managed/pre-push" ]
  [ -f "$managed/pre-push-source" ]
  [ "$(readlink "$PROJECT/.trellis/runtime")" = "$TRELLIS_HOME/releases/1.2.3/payload" ]
}

@test "managed pre-push replays refs and preserves prior hook failure precedence" {
  make_previous_pre_push
  run_attach
  [ "$status" -eq 0 ]
  managed="$(managed_hooks_path)"
  refs="$SANDBOX/pre-push-refs"
  printf 'refs/heads/feature deadbeef refs/heads/main abcdef\n' > "$refs"

  run_managed_pre_push "$managed" "$refs" 23 31

  [ "$status" -eq 23 ]
  [[ "$output" == *"fixture previous pre-push: refs/heads/feature deadbeef refs/heads/main abcdef"* ]] || { echo "$output"; false; }
  [[ "$output" == *"fixture githooks carrier: refs/heads/feature deadbeef refs/heads/main abcdef"* ]] || { echo "$output"; false; }
}

@test "managed pre-push propagates carrier failure after a successful prior hook" {
  make_previous_pre_push
  run_attach
  [ "$status" -eq 0 ]
  managed="$(managed_hooks_path)"
  refs="$SANDBOX/pre-push-refs"
  printf 'refs/heads/feature deadbeef refs/heads/main abcdef\n' > "$refs"

  run_managed_pre_push "$managed" "$refs" 0 31

  [ "$status" -eq 31 ]
  [[ "$output" == *"fixture previous pre-push: refs/heads/feature deadbeef refs/heads/main abcdef"* ]] || { echo "$output"; false; }
  [[ "$output" == *"fixture githooks carrier: refs/heads/feature deadbeef refs/heads/main abcdef"* ]] || { echo "$output"; false; }
}

@test "managed pre-push rejects a repointed payload sidecar without runtime fallback" {
  run_attach
  [ "$status" -eq 0 ]
  managed="$(managed_hooks_path)"
  printf '%s\n' "$PROJECT/.trellis/runtime" > "$managed/release-payload"
  refs="$SANDBOX/pre-push-refs"
  printf 'refs/heads/feature deadbeef refs/heads/main abcdef\n' > "$refs"

  run_managed_pre_push "$managed" "$refs" 0 0

  [ "$status" -eq 1 ]
  [[ "$output" == *"trellis pre-push: managed immutable release carrier is unavailable"* ]] || { echo "$output"; false; }
  [[ "$output" != *"fixture githooks carrier:"* ]] || { echo "$output"; false; }
  [[ "$output" != *"fixture husky carrier:"* ]] || { echo "$output"; false; }
}

@test "managed pre-push refuses a tampered writable immutable carrier before execution" {
  run_attach
  [ "$status" -eq 0 ]
  managed="$(managed_hooks_path)"
  carrier="$TRELLIS_HOME/releases/1.2.3/payload/core-rules/githooks/pre-push"
  chmod u+w "$carrier"
  printf '#!/usr/bin/env bash\nprintf "tampered pre-push carrier\\n" >&2\nexit 0\n' > "$carrier"
  chmod 700 "$carrier"
  refs="$SANDBOX/pre-push-refs"
  printf 'refs/heads/feature deadbeef refs/heads/main abcdef\n' > "$refs"

  run_managed_pre_push "$managed" "$refs" 0 0

  [ "$status" -eq 1 ]
  [[ "$output" == *"trellis pre-push: managed immutable release carrier is unavailable"* ]] || { echo "$output"; false; }
  [[ "$output" != *"tampered pre-push carrier"* ]] || { echo "$output"; false; }
}

@test "managed post-checkout refuses a tampered writable immutable reconciler before execution" {
  run_attach
  [ "$status" -eq 0 ]
  managed="$(managed_hooks_path)"
  reconciler="$TRELLIS_HOME/releases/1.2.3/payload/scripts/seed-inheritance-symlinks.sh"
  chmod u+w "$reconciler"
  printf '#!/usr/bin/env bash\nprintf "tampered post-checkout reconciler\\n" >&2\nexit 0\n' > "$reconciler"
  chmod 700 "$reconciler"

  run bash -c 'cd "$1" && "$2" "$3" "$4" 1' _ "$PROJECT" "$managed/post-checkout" old new

  [ "$status" -eq 1 ]
  [[ "$output" == *"trellis post-checkout: attachment reconciliation failed"* ]] || { echo "$output"; false; }
  [[ "$output" != *"tampered post-checkout reconciler"* ]] || { echo "$output"; false; }
}

@test "managed dispatchers allocate private command scratch and clean it after execution" {
  local hook previous="$PROJECT/.previous-hooks" observed
  mkdir -p "$previous"
  git -C "$PROJECT" config --local core.hooksPath .previous-hooks
  git -C "$PROJECT" config --local trellis.fixture-scratch-root "$TRELLIS_HOME/state/scratch"
  for hook in post-checkout pre-push; do
    cat > "$previous/$hook" <<'SH'
#!/usr/bin/env bash
set -eu
root="$(git config --local trellis.fixture-scratch-root)"
set -- "$root"/.cmd.*
[ "$#" -eq 1 ] && [ -d "$1" ] && [ ! -L "$1" ]
mode="$(stat -f '%Lp' "$1" 2>/dev/null)" || mode="$(stat -c '%a' "$1")"
[ "$mode" = 700 ]
printf '%s\n' "scratch-observed:$1"
printf 'owned fixture probe\n' > "$1/probe"
SH
    chmod 755 "$previous/$hook"
  done
  run_attach
  [ "$status" -eq 0 ]
  managed="$(managed_hooks_path)"
  for hook in post-checkout pre-push; do
    run bash -c 'cd "$1" && "$2" old new 1 </dev/null' _ "$PROJECT" "$managed/$hook"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    observed="$(printf '%s\n' "$output" | sed -n 's/^scratch-observed://p')"
    [[ "$observed" == "$TRELLIS_HOME/state/scratch/.cmd."* ]] || { echo "$output"; false; }
    [ ! -e "$observed" ] && [ ! -L "$observed" ] || false
    [ -z "$(command_scratch)" ] || { command_scratch; false; }
    [ -z "$(release_verify_scratch)" ] || { release_verify_scratch; false; }
    [ -z "$(ambient_verify_scratch)" ] || { ambient_verify_scratch; false; }
  done
}

@test "managed post-checkout verifies its sealed release with a read-only store and no ambient temporary space" {
  run_attach
  [ "$status" -eq 0 ]
  managed="$(managed_hooks_path)"
  sealed="$(release_tree_state)"
  local restore_mode="$(fixture_mode "$TRELLIS_HOME/releases")"
  chmod a-w "$TRELLIS_HOME/releases"

  run env -u TMPDIR -u TMP -u TEMP bash -c 'cd "$1" && "$2" "$3" "$4" 1' _ "$PROJECT" "$managed/post-checkout" old new

  [ "$status" -eq 0 ] || { echo "$output"; false; }
  chmod "$restore_mode" "$TRELLIS_HOME/releases"
  [ "$(release_tree_state)" = "$sealed" ] || { diff <(printf '%s\n' "$sealed") <(release_tree_state); false; }
  [ -z "$(command_scratch)" ] || { command_scratch; false; }
  [ -z "$(release_verify_scratch)" ] || { release_verify_scratch; false; }
  [ -z "$(ambient_verify_scratch)" ] || { ambient_verify_scratch; false; }
}

@test "managed post-checkout leaves no verification scratch after a sealed content mismatch" {
  run_attach
  [ "$status" -eq 0 ]
  managed="$(managed_hooks_path)"
  reconciler="$TRELLIS_HOME/releases/1.2.3/payload/scripts/seed-inheritance-symlinks.sh"
  chmod u+w "$reconciler"
  printf '#!/usr/bin/env bash\nprintf "mismatch post-checkout reconciler\\n" >&2\nexit 0\n' > "$reconciler"
  chmod 500 "$reconciler"

  run env -u TMPDIR -u TMP -u TEMP bash -c 'cd "$1" && "$2" "$3" "$4" 1' _ "$PROJECT" "$managed/post-checkout" old new

  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"trellis post-checkout: attachment reconciliation failed"* ]] || { echo "$output"; false; }
  [[ "$output" != *"mismatch post-checkout reconciler"* ]] || { echo "$output"; false; }
  [ -z "$(command_scratch)" ] || { command_scratch; false; }
  [ -z "$(release_verify_scratch)" ] || { release_verify_scratch; false; }
  [ -z "$(ambient_verify_scratch)" ] || { ambient_verify_scratch; false; }
}

@test "managed post-checkout refuses unwritable command scratch without ambient fallback" {
  run_attach
  [ "$status" -eq 0 ]
  managed="$(managed_hooks_path)"
  scratch_root="$TRELLIS_HOME/state/scratch"
  mkdir -p "$scratch_root"
  chmod 700 "$scratch_root"
  restore_mode="$(fixture_mode "$scratch_root")"
  chmod a-w "$scratch_root"
  denied_mode="$(fixture_mode "$scratch_root")"

  run env -u TMPDIR -u TMP -u TEMP bash -c 'cd "$1" && "$2" "$3" "$4" 1' _ "$PROJECT" "$managed/post-checkout" old new
  hook_status="$status"
  hook_output="$output"
  after_mode="$(fixture_mode "$scratch_root")"
  chmod "$restore_mode" "$scratch_root"

  [ "$hook_status" -eq 1 ] || { echo "$hook_output"; false; }
  [[ "$hook_output" == *"trellis managed hook: could not create a private command scratch directory"* ]] || { echo "$hook_output"; false; }
  [ "$after_mode" = "$denied_mode" ] || { echo "$denied_mode -> $after_mode"; false; }
  [ -z "$(command_scratch)" ] || { command_scratch; false; }
  [ -z "$(release_verify_scratch)" ] || { release_verify_scratch; false; }
  [ -z "$(ambient_verify_scratch)" ] || { ambient_verify_scratch; false; }
}

@test "relink recreates a missing managed pre-push dispatcher atomically" {
  run_attach
  [ "$status" -eq 0 ]
  managed="$(managed_hooks_path)"
  rm -rf "$managed"

  run "$ATTACH" relink --home "$TRELLIS_HOME" "$PROJECT"

  [ "$status" -eq 0 ]
  [ -x "$managed/post-checkout" ]
  [ -x "$managed/pre-push" ]
  [ -f "$managed/previous-hooks-path" ]
  [ -f "$managed/release-payload" ]
  [ -f "$managed/pre-push-source" ]
  [ "$(managed_hooks_path)" = "$managed" ]
}
@test "relink recreates an isolated missing managed dispatcher without replacing exact state" {
  run_attach
  [ "$status" -eq 0 ]
  managed="$(managed_hooks_path)"
  post_checkout_hash="$(sha256_file "$managed/post-checkout")"
  source_hash="$(sha256_file "$managed/pre-push-source")"
  rm "$managed/pre-push"
  git -C "$PROJECT" config --local --unset-all core.hooksPath
  [ "$?" -eq 0 ]

  run "$ATTACH" relink --home "$TRELLIS_HOME" "$PROJECT"

  [ "$status" -eq 0 ]
  [ -x "$managed/pre-push" ]
  [ "$(sha256_file "$managed/post-checkout")" = "$post_checkout_hash" ]
  [ "$(sha256_file "$managed/pre-push-source")" = "$source_hash" ]
  [ "$(managed_hooks_path)" = "$managed" ]
}

@test "relink preserves a foreign dispatcher appearing after missing-state validation" {
  run_attach
  [ "$status" -eq 0 ]
  managed="$(managed_hooks_path)"
  rm "$managed/pre-push"
  # attach-project.sh declares its own `managed` locals, and dynamic scoping
  # would resolve the stub's read to whichever unset one is on the stack under
  # `set -u`.  The trigger path therefore lives in its own fixture variable.
  FOREIGN_DISPATCHER_HOOKS_PATH="$managed"

  # shellcheck disable=SC1090
  . "$ATTACH"
  release_store_directory_identity() {
    local path="$1" identity
    if [ "$path" = "$FOREIGN_DISPATCHER_HOOKS_PATH" ]; then
      printf 'foreign dispatcher\n' > "$FOREIGN_DISPATCHER_HOOKS_PATH/pre-push"
      chmod 700 "$FOREIGN_DISPATCHER_HOOKS_PATH/pre-push"
    fi
    [ -d "$path" ] && [ ! -L "$path" ] || return 1
    identity="$(fixture_dev_ino "$path")" || return 1
    printf '%s\n' "$identity"
  }

  run attach_cmd_relink --home "$TRELLIS_HOME" "$PROJECT"

  [ "$status" -eq 3 ]
  [ "$(cat "$managed/pre-push")" = "foreign dispatcher" ]
}


@test "recover installs managed pre-push state after owner publication interruption" {
  ATTACHMENT_FAULT_PHASE=owner-published run_attach

  [ "$status" -eq 5 ]
  owner="$(find "$TRELLIS_HOME/state/attachments" -name '*.json' -print)"
  managed="$(jq -r '.git_hooks.managed_hooks_path' "$owner")"
  [ ! -e "$managed/pre-push" ]

  run "$ATTACH" recover --home "$TRELLIS_HOME" "$PROJECT"

  [ "$status" -eq 0 ]
  [ -x "$managed/post-checkout" ]
  [ -x "$managed/pre-push" ]
  [ "$(cat "$managed/pre-push-source")" = "core-rules/githooks/pre-push" ]
}

# --- project-owned leaf deferral (F1/F2) and exclude-effectiveness (F3) ---

make_deferral_release() {
  local release="$1" repo="$SANDBOX/deferral-release-source"
  DEFERRAL_RELEASE="$release"
  mkdir -p "$repo/core-rules/commands/templates" "$repo/core-rules/husky" "$repo/core-rules/githooks" "$repo/scripts"
  printf '# fixture policy\n' > "$repo/core-rules/CLAUDE.md"
  printf '# generated primer index\n' > "$repo/core-rules/commands/templates/primer-index-template.md"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/core-rules/husky/pre-push"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/core-rules/githooks/pre-push"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/scripts/seed-inheritance-symlinks.sh"
  chmod 755 "$repo/core-rules/husky/pre-push" "$repo/core-rules/githooks/pre-push" "$repo/scripts/seed-inheritance-symlinks.sh"
  cat > "$repo/core-rules/inheritance-manifest.json" <<'JSON'
{
  "schema_version": 1,
  "harnesses": {
    "claude": {
      "links": [
        {"source": "core-rules/CLAUDE.md", "destination": ".claude/rules/trellis.md"}
      ],
      "render": [
        {"template": "core-rules/commands/templates/primer-index-template.md", "destination": ".claude/primers/INDEX.md", "merge": "replace", "mode": "0644", "required": true, "render_if_absent": true}
      ]
    },
    "codex": {
      "links": [
        {"project_target": "CLAUDE.md", "fallback_source": "core-rules/CLAUDE.md", "destination": "AGENTS.md"}
      ],
      "render": []
    }
  }
}
JSON
  printf '%s\n' "$release" > "$repo/core-rules/VERSION"
  (
    cd "$repo" || exit 1
    git init -q
    git config user.email fixture@example.invalid
    git config user.name Fixture
    git add core-rules scripts
    git commit -qm release
    git tag -a "v$release" -m release
  )
  run env HOME="$HOME" TRELLIS_HOME="$TRELLIS_HOME" "$HOME/.local/bin/trellis" release install "$release" --remote "$repo"
  [ "$status" -eq 0 ]
}

make_deferral_project() {
  PROJECT="$SANDBOX/deferral project"
  mkdir -p "$PROJECT"
  git init -q "$PROJECT"
  printf '{"schema_version":1,"project_id":"fixture-project"}\n' > "$PROJECT/.trellis.json"
  printf '# project policy\n' > "$PROJECT/CLAUDE.md"
  git -C "$PROJECT" add .trellis.json CLAUDE.md
}

commit_deferral_project() {
  git -C "$PROJECT" -c user.name=fixture -c user.email=fixture@example.invalid commit -qm initial
}

run_deferral_attach() {
  run "$ATTACH" attach --home "$TRELLIS_HOME" --fleet personal --release "$DEFERRAL_RELEASE" "$@" "$PROJECT"
}

make_deferral_owner_with_managed_agents_exclude() {
  make_deferral_release 3.4.5 || return 1
  make_deferral_project || return 1
  commit_deferral_project || return 1
  git -C "$PROJECT" checkout -q -b tracked-agents || return 1
  printf '# Project-owned codex guidance\n' > "$PROJECT/AGENTS.md"
  git -C "$PROJECT" add AGENTS.md || return 1
  git -C "$PROJECT" -c user.name=fixture -c user.email=fixture@example.invalid commit -qm 'track AGENTS.md' || return 1
  git -C "$PROJECT" checkout -q - >/dev/null || return 1
  run_deferral_attach --harness codex
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -Fxq '/AGENTS.md' "$PROJECT/.git/info/exclude"
}

deferral_owner() {
  find "$TRELLIS_HOME/state/attachments" -type f -name '*.json' -print | head -1
}

@test "attach defers a tracked project-authored primer INDEX and detach leaves it committed" {
  local owner
  make_deferral_release 3.4.5
  make_deferral_project
  mkdir -p "$PROJECT/.claude/primers"
  printf '# authored index\n- primer: one\n' > "$PROJECT/.claude/primers/INDEX.md"
  git -C "$PROJECT" add .claude/primers/INDEX.md
  commit_deferral_project

  run_deferral_attach --harness claude
  [ "$status" -eq 0 ] || { echo "$output"; false; }

  [ "$(cat "$PROJECT/.claude/primers/INDEX.md")" = '# authored index
- primer: one' ]
  owner="$(deferral_owner)"
  jq -e '
    ([.pre_existing[] | select(.path == ".claude/primers/INDEX.md")]
      == [{path:".claude/primers/INDEX.md",kind:"file",target:null,reason:"project-authored-render"}])
    and ([.artifacts[] | select(.path == ".claude/primers/INDEX.md")] | length) == 0
  ' "$owner" || { jq -c '{pre_existing,artifacts:[.artifacts[].path]}' "$owner"; false; }
  run grep -F '/.claude/primers/INDEX.md' "$PROJECT/.git/info/exclude"
  [ "$status" -ne 0 ]
  [ -z "$(git -C "$PROJECT" status --porcelain)" ]

  run "$ATTACH" detach --home "$TRELLIS_HOME" "$PROJECT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -f "$PROJECT/.claude/primers/INDEX.md" ]
  [ "$(cat "$PROJECT/.claude/primers/INDEX.md")" = '# authored index
- primer: one' ]
  [ -z "$(git -C "$PROJECT" status --porcelain)" ]
}

@test "attach renders an absent primer INDEX, excludes it, and detach removes it" {
  local owner
  make_deferral_release 3.4.5
  make_deferral_project
  commit_deferral_project

  run_deferral_attach --harness claude
  [ "$status" -eq 0 ] || { echo "$output"; false; }

  [ -f "$PROJECT/.claude/primers/INDEX.md" ]
  [ "$(cat "$PROJECT/.claude/primers/INDEX.md")" = '# generated primer index' ]
  owner="$(deferral_owner)"
  jq -e '
    (.pre_existing | length) == 0
    and ([.artifacts[] | select(.path == ".claude/primers/INDEX.md") | .kind] == ["file"])
  ' "$owner" || { jq -c '{pre_existing,artifacts:[.artifacts[].path]}' "$owner"; false; }
  grep -F '/.claude/primers/INDEX.md' "$PROJECT/.git/info/exclude"
  [ -z "$(git -C "$PROJECT" status --porcelain)" ]

  run "$ATTACH" detach --home "$TRELLIS_HOME" "$PROJECT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ ! -e "$PROJECT/.claude/primers/INDEX.md" ]
}

@test "attach accepts a committed AGENTS.md symlink identical to the planned leaf and detach preserves it" {
  local owner
  make_deferral_release 3.4.5
  make_deferral_project
  ln -s CLAUDE.md "$PROJECT/AGENTS.md"
  git -C "$PROJECT" add AGENTS.md
  commit_deferral_project

  run_deferral_attach --harness codex
  [ "$status" -eq 0 ] || { echo "$output"; false; }

  [ -L "$PROJECT/AGENTS.md" ]
  [ "$(readlink "$PROJECT/AGENTS.md")" = CLAUDE.md ]
  owner="$(deferral_owner)"
  jq -e '
    ([.pre_existing[] | select(.path == "AGENTS.md")]
      == [{path:"AGENTS.md",kind:"symlink",target:"CLAUDE.md",reason:"pre-existing-symlink"}])
    and ([.artifacts[] | select(.path == "AGENTS.md")] | length) == 0
  ' "$owner" || { jq -c '{pre_existing,artifacts:[.artifacts[].path]}' "$owner"; false; }
  run grep -F '/AGENTS.md' "$PROJECT/.git/info/exclude"
  [ "$status" -ne 0 ]
  [ -z "$(git -C "$PROJECT" status --porcelain)" ]

  run "$ATTACH" detach --home "$TRELLIS_HOME" "$PROJECT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -L "$PROJECT/AGENTS.md" ]
  [ "$(readlink "$PROJECT/AGENTS.md")" = CLAUDE.md ]
  [ -z "$(git -C "$PROJECT" status --porcelain)" ]
}

@test "attach refuses a committed AGENTS.md symlink pointing elsewhere and names the path" {
  make_deferral_release 3.4.5
  make_deferral_project
  printf '# readme\n' > "$PROJECT/README.md"
  ln -s README.md "$PROJECT/AGENTS.md"
  git -C "$PROJECT" add README.md AGENTS.md
  commit_deferral_project

  run_deferral_attach --harness codex

  [ "$status" -eq 3 ]
  [[ "$output" == *"attachment destination is project-owned: AGENTS.md"* ]] || { echo "$output"; false; }
  [ "$(readlink "$PROJECT/AGENTS.md")" = README.md ]
  [ -z "$(git -C "$PROJECT" status --porcelain)" ]
  [ ! -e "$PROJECT/.trellis/runtime" ]
}

@test "L2 tracked AGENTS takeover refreshes ownership and detach preserves project bytes" {
  local owner before exclude_hash
  make_deferral_release 3.4.5
  make_deferral_project
  commit_deferral_project
  run_deferral_attach --harness codex
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  owner="$(deferral_owner)"
  exclude_hash="$(sha256_file "$PROJECT/.git/info/exclude")"
  rm "$PROJECT/AGENTS.md"
  printf '# tracked project codex guidance\n' > "$PROJECT/AGENTS.md"
  git -C "$PROJECT" add -f AGENTS.md
  before="$(sha256_file "$PROJECT/AGENTS.md")"
  run "$ATTACH" attach --refresh-artifacts --home "$TRELLIS_HOME" "$PROJECT"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(sha256_file "$PROJECT/AGENTS.md")" = "$before" ]
  [ "$(sha256_file "$PROJECT/.git/info/exclude")" = "$exclude_hash" ]
  jq -e '
    any(.pre_existing[]; .path == "AGENTS.md" and .target == "CLAUDE.md" and .reason == "project-authored-file")
    and all(.artifacts[]; .path != "AGENTS.md")
  ' "$owner"
  run_deferral_attach --harness codex
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  run "$ATTACH" detach --home "$TRELLIS_HOME" "$PROJECT"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(sha256_file "$PROJECT/AGENTS.md")" = "$before" ]
}

@test "tracked AGENTS.md worktree reuses the exact committed exclude block" {
  local first_owner first_owner_hash exclude_hash block_hash block64 new_owner
  make_deferral_owner_with_managed_agents_exclude
  first_owner="$(deferral_owner)"
  first_owner_hash="$(sha256_file "$first_owner")"
  exclude_hash="$(sha256_file "$PROJECT/.git/info/exclude")"
  block_hash="$(jq -r '.exclude.managed_block_sha256' "$first_owner")"
  block64="$(jq -r '.exclude.managed_block_base64' "$first_owner")"
  WORKTREE="$SANDBOX/tracked AGENTS worktree"
  git -C "$PROJECT" -c core.hooksPath=/dev/null worktree add -q "$WORKTREE" tracked-agents

  run "$ATTACH" attach --home "$TRELLIS_HOME" --fleet personal --release "$DEFERRAL_RELEASE" --harness codex "$WORKTREE"
  [ "$status" -eq 0 ] || { echo "$output"; false; }

  [ "$(cat "$WORKTREE/AGENTS.md")" = '# Project-owned codex guidance' ]
  [ "$(sha256_file "$PROJECT/.git/info/exclude")" = "$exclude_hash" ]
  [ "$(sha256_file "$first_owner")" = "$first_owner_hash" ]
  [ "$(find "$TRELLIS_HOME/state/attachments" -type f -name '*.json' -print | wc -l | tr -d ' ')" -eq 2 ]
  jq -s -e --arg root "$WORKTREE" --arg hash "$block_hash" --arg block "$block64" '
    length == 2
    and any(.[]; .worktree_root == $root and .exclude.managed_by_attachment == false
      and .exclude.managed_block_sha256 == $hash and .exclude.managed_block_base64 == $block)
    and all(.[]; .exclude.managed_block_sha256 == $hash and .exclude.managed_block_base64 == $block)
  ' "$TRELLIS_HOME"/state/attachments/*/*.json
  [ -z "$(git -C "$WORKTREE" status --porcelain)" ]
}

@test "shared exclude reuse accepts the fixed state patterns and keeps literal artifact matching" {
  local repo="$SANDBOX/reuse compatible" expected="$SANDBOX/expected.block" existing="$SANDBOX/existing.block"
  git init -q "$repo"
  printf '# tracked\n' > "$repo/AGENTS.md"
  git -C "$repo" add AGENTS.md
  # block <file> <entry>...: a managed block with the planner's state patterns.
  block() {
    local file="$1"
    shift
    {
      printf '%s\n' '# --- Trellis local attachment exclude block ---'
      printf '%s\n' "$@" | sort -u
      printf '%s\n' '# --- end Trellis local attachment exclude block ---'
    } > "$file"
  }
  compatible() {
    bash -c '. "$1" >/dev/null || exit 90; attach_exclude_reuse_compatible "$2" "$3" "$4"' \
      _ "$ATTACH" "$expected" "$existing" "$repo"
  }
  local -a state=()
  local entry
  # A read loop, not mapfile: Bats also runs on macOS /bin/bash 3.2.
  while IFS= read -r entry; do
    state+=("$entry")
  done < <(bash -c '. "$1" >/dev/null || exit 90; printf "%s\n" "${SURFACE_PLAN_STATE_EXCLUDES[@]}"' _ "$ATTACH")
  [[ " ${state[*]} " == *'/.claude/.reread-state/ '* ]] || { printf '%s\n' "${state[@]}"; false; }

  # A linked worktree that defers the tracked AGENTS.md reuses the shared block.
  block "$expected" /.trellis/runtime "${state[@]}"
  block "$existing" /.trellis/runtime /AGENTS.md "${state[@]}"
  run compatible
  [ "$status" -eq 0 ] || { echo "$output"; false; }

  # An omitted entry must still be an exact tracked path.
  git -C "$repo" rm -q --cached AGENTS.md
  run compatible
  [ "$status" -ne 0 ]
  git -C "$repo" add AGENTS.md

  # Only the planner's own patterns may end in "/".
  block "$existing" /.trellis/runtime /AGENTS.md /vendor/ "${state[@]}"
  run compatible
  [ "$status" -ne 0 ]

  # A block from a planner older than the state patterns lacks entries this
  # attach needs, so it is not reused.
  block "$existing" /.trellis/runtime /AGENTS.md
  run compatible
  [ "$status" -ne 0 ]
}

@test "untracked deferred AGENTS.md does not account for an omitted shared exclude entry" {
  local first_owner first_owner_hash exclude_hash
  make_deferral_owner_with_managed_agents_exclude
  first_owner="$(deferral_owner)"
  first_owner_hash="$(sha256_file "$first_owner")"
  exclude_hash="$(sha256_file "$PROJECT/.git/info/exclude")"
  WORKTREE="$SANDBOX/untracked AGENTS worktree"
  git -C "$PROJECT" -c core.hooksPath=/dev/null worktree add -q --detach "$WORKTREE" HEAD
  printf '# Untracked project guidance\n' > "$WORKTREE/AGENTS.md"

  run "$ATTACH" attach --home "$TRELLIS_HOME" --fleet personal --release "$DEFERRAL_RELEASE" --harness codex "$WORKTREE"

  [ "$status" -eq 3 ]
  [[ "$output" == *"stale owned exclude plan"* ]] || { echo "$output"; false; }
  [[ "$output" == *"AGENTS.md"* ]] || { echo "$output"; false; }
  [ "$(sha256_file "$PROJECT/.git/info/exclude")" = "$exclude_hash" ]
  [ "$(sha256_file "$first_owner")" = "$first_owner_hash" ]
  [ "$(find "$TRELLIS_HOME/state/attachments" -type f -name '*.json' -print | wc -l | tr -d ' ')" -eq 1 ]
  [ ! -e "$WORKTREE/.trellis/runtime" ]
}

# The shape that made the codex harness unattachable for any project owning its
# own AGENTS.md: a tracked regular file at a symlink destination, with content
# of the project's own.  Deferral makes attachment succeed while the file stays
# exactly as committed — the whole point is that the project's file wins.
@test "attach defers a project-authored AGENTS.md regular file and detach preserves it byte for byte" {
  local owner before after
  make_deferral_release 3.4.5
  make_deferral_project
  printf '# AGENTS\n\nProject-authored codex directives.\n' > "$PROJECT/AGENTS.md"
  git -C "$PROJECT" add AGENTS.md
  commit_deferral_project
  before="$(shasum -a 256 "$PROJECT/AGENTS.md" | awk '{print $1}')"

  run_deferral_attach --harness codex
  [ "$status" -eq 0 ] || { echo "$output"; false; }

  [ -f "$PROJECT/AGENTS.md" ] && [ ! -L "$PROJECT/AGENTS.md" ] || false
  owner="$(deferral_owner)"
  jq -e '
    ([.pre_existing[] | select(.path == "AGENTS.md")]
      == [{path:"AGENTS.md",kind:"symlink",target:"CLAUDE.md",reason:"project-authored-file"}])
    and ([.artifacts[] | select(.path == "AGENTS.md")] | length) == 0
  ' "$owner" || { jq -c '{pre_existing,artifacts:[.artifacts[].path]}' "$owner"; false; }
  # A deferred leaf is never covered by the managed block, so the tracked file
  # stays tracked and the checkout stays clean.
  run grep -F '/AGENTS.md' "$PROJECT/.git/info/exclude"
  [ "$status" -ne 0 ]
  [ -z "$(git -C "$PROJECT" status --porcelain)" ]

  run "$ATTACH" detach --home "$TRELLIS_HOME" "$PROJECT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -f "$PROJECT/AGENTS.md" ] && [ ! -L "$PROJECT/AGENTS.md" ] || false
  after="$(shasum -a 256 "$PROJECT/AGENTS.md" | awk '{print $1}')"
  [ "$after" = "$before" ] || { echo "AGENTS.md changed: $before -> $after"; false; }
  [ -z "$(git -C "$PROJECT" status --porcelain)" ]
}

# A zero-byte destination is a leftover from an interrupted write, not authored
# content: deferring to it would leave codex pointed at nothing forever, so the
# named refusal stands.
@test "attach refuses an empty AGENTS.md at a symlink destination and names the path" {
  make_deferral_release 3.4.5
  make_deferral_project
  : > "$PROJECT/AGENTS.md"
  git -C "$PROJECT" add AGENTS.md
  commit_deferral_project

  run_deferral_attach --harness codex

  [ "$status" -eq 3 ]
  [[ "$output" == *"attachment destination is project-owned: AGENTS.md"* ]] || { echo "$output"; false; }
  [ ! -s "$PROJECT/AGENTS.md" ]
  [ -z "$(git -C "$PROJECT" status --porcelain)" ]
  [ ! -e "$PROJECT/.trellis/runtime" ]
}

# A byte-for-byte copy of the file the planned link resolves to is a dropping
# from some earlier materialization, not something the project wrote.  Freezing
# it would silently pin the project to today's content forever.
@test "attach refuses an AGENTS.md byte-identical to the project CLAUDE.md it would link to" {
  make_deferral_release 3.4.5
  make_deferral_project
  cp "$PROJECT/CLAUDE.md" "$PROJECT/AGENTS.md"
  git -C "$PROJECT" add AGENTS.md
  commit_deferral_project

  run_deferral_attach --harness codex

  [ "$status" -eq 3 ]
  [[ "$output" == *"attachment destination is project-owned: AGENTS.md"* ]] || { echo "$output"; false; }
  [ -z "$(git -C "$PROJECT" status --porcelain)" ]
  [ ! -e "$PROJECT/.trellis/runtime" ]
}

# Same rule against the OTHER canonical source.  This project has a CLAUDE.md
# so the plan targets it, but a copy of the payload fallback is just as much a
# dropping — which source it copies says nothing about intent.
@test "attach refuses an AGENTS.md byte-identical to the payload fallback source" {
  make_deferral_release 3.4.5
  make_deferral_project
  printf '# fixture policy\n' > "$PROJECT/AGENTS.md"
  git -C "$PROJECT" add AGENTS.md
  commit_deferral_project

  run_deferral_attach --harness codex

  [ "$status" -eq 3 ]
  [[ "$output" == *"attachment destination is project-owned: AGENTS.md"* ]] || { echo "$output"; false; }
  [ -z "$(git -C "$PROJECT" status --porcelain)" ]
  [ ! -e "$PROJECT/.trellis/runtime" ]
}

@test "attach refuses when a tracked gitignore negation defeats the managed exclude" {
  make_deferral_release 3.4.5
  make_deferral_project
  printf '.claude/**\n!.claude/primers/\n!.claude/primers/*\n' > "$PROJECT/.gitignore"
  git -C "$PROJECT" add .gitignore
  commit_deferral_project

  run_deferral_attach --harness claude

  [ "$status" -eq 3 ]
  [[ "$output" == *".gitignore:3:!.claude/primers/*"* ]] || { echo "$output"; false; }
  [[ "$output" == *".claude/primers/INDEX.md"* ]] || { echo "$output"; false; }
  [ ! -e "$PROJECT/.claude/primers/INDEX.md" ]
  [ ! -e "$PROJECT/.trellis/runtime" ]
  [ -z "$(git -C "$PROJECT" status --porcelain)" ]
}

# Same tracked negation as the refusal above, but the leaf now exists and is
# deferred.  Deferral runs first, so the F3 check never sees the path — and must
# not: the managed block is derived from the same post-deferral surface set, so
# no managed exclude is written for it and the negation has nothing to defeat.
# Refusing here would reject attachment over a file the project committed.
@test "attach defers a project-owned INDEX.md that a tracked negation re-includes" {
  local owner
  make_deferral_release 3.4.5
  make_deferral_project
  printf '.claude/**\n!.claude/primers/\n!.claude/primers/*\n' > "$PROJECT/.gitignore"
  mkdir -p "$PROJECT/.claude/primers"
  printf '# authored index\n' > "$PROJECT/.claude/primers/INDEX.md"
  git -C "$PROJECT" add .gitignore
  git -C "$PROJECT" add -f .claude/primers/INDEX.md
  commit_deferral_project
  [ -z "$(git -C "$PROJECT" status --porcelain)" ]

  run_deferral_attach --harness claude
  [ "$status" -eq 0 ] || { echo "$output"; false; }

  [ "$(cat "$PROJECT/.claude/primers/INDEX.md")" = '# authored index' ]
  owner="$(deferral_owner)"
  jq -e '
    ([.pre_existing[].path] == [".claude/primers/INDEX.md"])
    and ([.artifacts[] | select(.path == ".claude/primers/INDEX.md")] | length) == 0
  ' "$owner" || { jq -c '{pre_existing,artifacts:[.artifacts[].path]}' "$owner"; false; }
  # The deferred path is absent from the managed block, which is exactly why the
  # negation cannot make the checkout dirty.
  run grep -F '/.claude/primers/INDEX.md' "$PROJECT/.git/info/exclude"
  [ "$status" -ne 0 ]
  grep -F '/.claude/rules/trellis.md' "$PROJECT/.git/info/exclude"
  [ -z "$(git -C "$PROJECT" status --porcelain)" ]

  run "$ATTACH" detach --home "$TRELLIS_HOME" "$PROJECT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(cat "$PROJECT/.claude/primers/INDEX.md")" = '# authored index' ]
  [ -z "$(git -C "$PROJECT" status --porcelain)" ]
}

@test "an unreadable surface set fails the exclude-effectiveness check closed" {
  make_deferral_project
  commit_deferral_project

  # shellcheck disable=SC1090
  . "$ATTACH"
  jq() {
    case "$*" in
      *'".trellis/runtime"'*) return 1 ;;
    esac
    command jq "$@"
  }

  run attach_exclude_effective_preflight "$PROJECT" '{"artifacts":[{"destination":".claude/rules/trellis.md"}]}'

  [ "$status" -eq 4 ]
}

# --- spec 055 R2.4 / A2.3: attach refuses a control-only toolchain ------------

attach_with_caller_path() {
  run env "TRELLIS_ATTACH_CALLER_PATH=$1" \
    "$ATTACH" attach --home "$TRELLIS_HOME" --fleet personal --release 1.2.3 "$PROJECT"
}

@test "attach refuses every spelling of a control-only caller PATH and records nothing" {
  ln -s /usr/bin "$SANDBOX/usr-bin-link"
  for value in \
    '/usr/bin:/bin:/usr/sbin:/sbin' '/bin:/usr/bin' '/usr/bin::/bin:' '/usr/bin/../bin' \
    "$SANDBOX/usr-bin-link" ':::' '   '; do
    attach_with_caller_path "$value"
    [ "$status" -eq 5 ] || { printf 'value=[%s] status=%s\n%s\n' "$value" "$status" "$output"; false; }
    printf '%s\n' "$output" | grep -F "sanitized control PATH; run trellis attach $PROJECT from your shell" >/dev/null ||
      { printf 'value=[%s]\n%s\n' "$value" "$output"; false; }
    [ -z "$(find "$TRELLIS_HOME/state/attachments" -name '*.json' -print 2>/dev/null)" ] ||
      { printf 'value=[%s] recorded an owner\n' "$value"; false; }
  done
}

@test "attach refuses a caller PATH with a relative entry" {
  mkdir -p "$SANDBOX/real-bin"
  attach_with_caller_path "$SANDBOX/real-bin:relative-bin"
  [ "$status" -eq 5 ] || { printf 'status=%s\n%s\n' "$status" "$output"; false; }
  printf '%s\n' "$output" | grep -F "relative entry" >/dev/null || { printf '%s\n' "$output"; false; }
  [ -z "$(find "$TRELLIS_HOME/state/attachments" -name '*.json' -print 2>/dev/null)" ]
}

@test "attach records a real toolchain from the forwarded caller PATH" {
  mkdir -p "$SANDBOX/real-bin"
  real="$(canonical_dir "$SANDBOX/real-bin")"
  attach_with_caller_path "$real:/usr/bin:/bin"
  [ "$status" -eq 0 ] || { printf 'status=%s\n%s\n' "$status" "$output"; false; }
  owner="$(find "$TRELLIS_HOME/state/attachments" -name '*.json' -print)"
  jq -e --arg real "$real" --arg usr "$(canonical_dir /usr/bin)" --arg bin "$(canonical_dir /bin)" \
    '.toolchain_path == [$real,$usr,$bin]' "$owner" >/dev/null ||
    { jq -c '.toolchain_path' "$owner"; false; }
}

# --- spec 055 R2.6 / A2.5: attach --refresh-toolchain -------------------------

refresh_fixture() {
  mkdir -p "$SANDBOX/old-bin" "$SANDBOX/new-bin"
  OLD_BIN="$(canonical_dir "$SANDBOX/old-bin")"
  NEW_BIN="$(canonical_dir "$SANDBOX/new-bin")"
  attach_with_caller_path "$OLD_BIN:/usr/bin:/bin"
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; return 1; }
  REFRESH_OWNER="$(find "$TRELLIS_HOME/state/attachments" -name '*.json' -print)"
  REFRESH_MANAGED="$(managed_hooks_path)"
  # The record a non-attach route used to write: the sanitized control PATH.
  jq -cS '.toolchain_path = ["/usr/bin","/bin","/usr/sbin","/sbin"]' "$REFRESH_OWNER" > "$SANDBOX/owner.next"
  mv -f "$SANDBOX/owner.next" "$REFRESH_OWNER"
  chmod 600 "$REFRESH_OWNER"
  cp -p "$REFRESH_OWNER" "$SANDBOX/owner.before"
  git -C "$PROJECT" config --local --get-all core.hooksPath > "$SANDBOX/hooks.before"
}

run_refresh() {
  local caller="$1"
  shift
  run env "TRELLIS_ATTACH_CALLER_PATH=$caller" "$@" \
    "$ATTACH" attach --refresh-toolchain --home "$TRELLIS_HOME" "$PROJECT"
}

assert_refresh_changed_nothing() {
  cmp -s "$REFRESH_OWNER" "$SANDBOX/owner.before" || {
    printf 'owner record changed\n'; diff "$SANDBOX/owner.before" "$REFRESH_OWNER"; return 1
  }
  [ "$(fixture_mode "$REFRESH_OWNER")" = 600 ]
  [ -z "$(find "$(dirname "$REFRESH_OWNER")" -name '*.tmp.*' -print)" ] || { echo 'stray temp beside the owner'; return 1; }
}

@test "refresh-toolchain replaces only toolchain_path and the gate then runs" {
  refresh_fixture
  run_refresh "$NEW_BIN:/usr/bin:/bin"
  [ "$status" -eq 0 ] || { printf 'status=%s\n%s\n' "$status" "$output"; false; }
  jq -e --arg new "$NEW_BIN" --arg usr "$(canonical_dir /usr/bin)" --arg bin "$(canonical_dir /bin)" \
    '.toolchain_path == [$new,$usr,$bin]' "$REFRESH_OWNER" >/dev/null ||
    { jq -c '.toolchain_path' "$REFRESH_OWNER"; false; }
  # Every byte except the toolchain value is identical.
  jq -cS --slurpfile before "$SANDBOX/owner.before" '.toolchain_path = $before[0].toolchain_path' \
    "$REFRESH_OWNER" > "$SANDBOX/owner.rebuilt"
  cmp "$SANDBOX/owner.rebuilt" "$SANDBOX/owner.before"
  [ "$(fixture_mode "$REFRESH_OWNER")" = 600 ]
  printf '%s\n' 'refs/heads/x deadbeef refs/heads/x abcdef' > "$SANDBOX/refs"
  run_managed_pre_push "$REFRESH_MANAGED" "$SANDBOX/refs" 0 0
  [ "$status" -eq 0 ] || { printf 'status=%s\n%s\n' "$status" "$output"; false; }
}

@test "refresh-toolchain accepts a record that release adopt wrote with other spacing" {
  local form
  refresh_fixture
  for form in 'json.dumps(d, sort_keys=True)' 'json.dumps(d, indent=2, ensure_ascii=False)'; do
    python3 -I -c "import json, sys; d = json.load(open(sys.argv[1])); print($form)" "$SANDBOX/owner.before" > "$REFRESH_OWNER"
    run_refresh "$NEW_BIN:/usr/bin:/bin"
    [ "$status" -eq 0 ] || { printf '%s\n%s\n' "$form" "$output"; false; }
    jq -e --arg new "$NEW_BIN" '.toolchain_path[0] == $new' "$REFRESH_OWNER" >/dev/null
    jq -cS --slurpfile before "$SANDBOX/owner.before" '.toolchain_path = $before[0].toolchain_path' \
      "$REFRESH_OWNER" | cmp - "$SANDBOX/owner.before"
  done
}

@test "refresh-toolchain refuses a change outside toolchain_path and restores a spaced record" {
  local change
  refresh_fixture
  python3 -I -c 'import json, sys; print(json.dumps(json.load(open(sys.argv[1])), sort_keys=True))' \
    "$SANDBOX/owner.before" > "$SANDBOX/owner.spaced"
  cp "$SANDBOX/owner.spaced" "$SANDBOX/owner.before"
  for change in '.release = "9.9.9"' '.extra = 1' 'del(.fleet)'; do
    cat "$SANDBOX/owner.spaced" > "$REFRESH_OWNER"
    run env "TRELLIS_ATTACH_CALLER_PATH=$NEW_BIN:/usr/bin:/bin" CHANGE="$change" bash -c '
      . "$1" || exit 90
      _attachment_write_json() { printf "%s\n" "$2" | jq -cS "$CHANGE" > "$1"; }
      attach_refresh_toolchain "$2" "$3"
    ' refresh "$ATTACH" "$TRELLIS_HOME" "$PROJECT"
    [ "$status" -eq 4 ] || { printf '%s: %s\n%s\n' "$change" "$status" "$output"; false; }
    [[ "$output" == *'changed outside toolchain_path'* ]] || { echo "$output"; false; }
    assert_refresh_changed_nothing
  done
}

@test "refresh-toolchain refuses a local core.hooksPath other than the managed path and changes nothing" {
  refresh_fixture
  for value in .husky/_ "$SANDBOX/elsewhere"; do
    git -C "$PROJECT" config --local core.hooksPath "$value"
    run_refresh "$NEW_BIN:/usr/bin:/bin"
    [ "$status" -ne 0 ] || { printf 'value=%s accepted\n%s\n' "$value" "$output"; false; }
    printf '%s\n' "$output" | grep -F 'trellis doctor --fix' >/dev/null || { printf '%s\n' "$output"; false; }
    assert_refresh_changed_nothing
    [ "$(git -C "$PROJECT" config --local --get-all core.hooksPath)" = "$value" ]
  done
}

@test "refresh-toolchain refuses a duplicated core.hooksPath and changes nothing" {
  refresh_fixture
  git -C "$PROJECT" config --local --add core.hooksPath "$REFRESH_MANAGED"
  git -C "$PROJECT" config --local --get-all core.hooksPath > "$SANDBOX/hooks.dup"
  run_refresh "$NEW_BIN:/usr/bin:/bin"
  [ "$status" -ne 0 ] || { printf '%s\n' "$output"; false; }
  printf '%s\n' "$output" | grep -F 'trellis doctor --fix' >/dev/null || { printf '%s\n' "$output"; false; }
  assert_refresh_changed_nothing
  git -C "$PROJECT" config --local --get-all core.hooksPath | cmp - "$SANDBOX/hooks.dup"
}

@test "refresh-toolchain refuses a control-only caller PATH and changes nothing" {
  refresh_fixture
  for value in '/usr/bin:/bin:/usr/sbin:/sbin' ':::'; do
    run_refresh "$value"
    [ "$status" -eq 5 ] || { printf 'value=[%s] status=%s\n%s\n' "$value" "$status" "$output"; false; }
    printf '%s\n' "$output" | grep -F "sanitized control PATH; run trellis attach --refresh-toolchain $PROJECT from your shell" >/dev/null ||
      { printf '%s\n' "$output"; false; }
    assert_refresh_changed_nothing
  done
}

@test "refresh-toolchain refuses an unattached worktree and writes nothing" {
  refresh_fixture
  linked="$SANDBOX/unattached linked worktree"
  git -C "$PROJECT" worktree add --no-checkout -q -b refresh-unattached "$linked"
  git -C "$linked" read-tree -mu HEAD
  linked="$(canonical_dir "$linked")"
  run env "TRELLIS_ATTACH_CALLER_PATH=$NEW_BIN:/usr/bin:/bin" \
    "$ATTACH" attach --refresh-toolchain --home "$TRELLIS_HOME" "$linked"
  [ "$status" -ne 0 ] || { printf '%s\n' "$output"; false; }
  printf '%s\n' "$output" | grep -F "not attached: $linked" >/dev/null || { printf '%s\n' "$output"; false; }
  [ "$(find "$TRELLIS_HOME/state/attachments" -name '*.json' -print | wc -l | tr -d ' ')" -eq 1 ]
  assert_refresh_changed_nothing
  git -C "$PROJECT" worktree remove --force "$linked"
}

@test "refresh-toolchain restores the original record byte for byte on an injected post-write failure" {
  refresh_fixture
  run_refresh "$NEW_BIN:/usr/bin:/bin" ATTACHMENT_TEST_REFRESH_POST_CHECK_FAIL=1
  [ "$status" -ne 0 ] || { printf '%s\n' "$output"; false; }
  printf '%s\n' "$output" | grep -F 'post-check failure injected' >/dev/null || { printf '%s\n' "$output"; false; }
  printf '%s\n' "$output" | grep -F 'the original record was restored' >/dev/null || { printf '%s\n' "$output"; false; }
  assert_refresh_changed_nothing
}
