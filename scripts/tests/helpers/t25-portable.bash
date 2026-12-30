#!/usr/bin/env bash
# Shared isolated fixture for Spec 036 T25 attachment and inert-contributor tests.
# Callers set REPO_ROOT before loading this helper.

t25_canonical_dir() {
  (CDPATH='' cd "$1" && pwd -P)
}

t25_sha256_file() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | cut -d ' ' -f 1
  else
    sha256sum "$1" | cut -d ' ' -f 1
  fi
}

t25_sha256_text() {
  if command -v shasum >/dev/null 2>&1; then
    printf '%s' "$1" | shasum -a 256 | cut -d ' ' -f 1
  else
    printf '%s' "$1" | sha256sum | cut -d ' ' -f 1
  fi
}

# GNU `stat -f` is --file-system, so it prints a whole filesystem block on
# stdout before failing on the format operand. Chained in one substitution that
# block concatenates with the GNU mode and every mode assertion reads garbage.
# Probe BSD first, shape-check the answer, and fall back in a SEPARATE capture.
t25_mode() {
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

t25_git() {
  HOME="$T25_USER_HOME" GIT_CONFIG_NOSYSTEM=1 git "$@"
}

t25_git_status() {
  t25_git -C "$1" status --porcelain=v1 --untracked-files=all
}

# One process per snapshot. Sort the complete byte paths like LC_ALL=C
# sort, and read every file afresh, including on successive rollback checks.
# A backslash, tab or newline in a name or link target is written escaped, so
# that a field cannot pass for the end of its row or column.
t25_snapshot_tree() {
  local root="$1" output="$2"
  if [ ! -e "$root" ] && [ ! -L "$root" ]; then
    printf 'absent\n' > "$output"
    return 0
  fi
  [ -d "$root" ] && [ ! -L "$root" ] || return 1

  python3 -I -B - "$root" > "$output" <<'PY'
import hashlib, os, stat, sys

def escaped(field):
    return field.replace(b"\\", b"\\\\").replace(b"\t", b"\\t").replace(b"\n", b"\\n")

os.chdir(sys.argv[1])
pending = [b"."]
rows = {}
while pending:
    path = pending.pop()
    mode = os.lstat(path).st_mode
    perms = b"%o" % stat.S_IMODE(mode)
    if stat.S_ISLNK(mode):
        row = (b"link", path, os.readlink(path))
    elif stat.S_ISREG(mode):
        digest = hashlib.sha256()
        with open(path, "rb") as stream:
            for block in iter(lambda: stream.read(65536), b""):
                digest.update(block)
        row = (b"file", path, perms, digest.hexdigest().encode())
    elif stat.S_ISDIR(mode):
        row = (b"directory", path, perms)
        pending.extend(os.path.join(path, name) for name in os.listdir(path))
    else:
        row = (b"other", path)
    rows[path] = b"\t".join(map(escaped, row)) + b"\n"
for path in sorted(rows):
    sys.stdout.buffer.write(rows[path])
PY
}

# Same snapshot with the named entries projected out, for the paths a rolled-back
# or inverted transaction is allowed to leave changed: the machine registry row,
# the hardened mode of the local exclude file, and the harness parent
# directories detach currently retains.  Every projected path is asserted
# separately by the caller.
t25_snapshot_tree_without() {
  local root="$1" output="$2" full="$2.full" skiplist="$2.skip"

  shift 2
  printf '%s\n' "$@" > "$skiplist"
  t25_snapshot_tree "$root" "$full" || return 1
  awk -F '\t' 'NR == FNR { skip[$0] = 1; next } !($2 in skip)' "$skiplist" "$full" > "$output"
}

t25_directory_is_empty() {
  [ -d "$1" ] && [ ! -L "$1" ] || return 1
  [ -z "$(ls -A "$1")" ]
}

t25_snapshot_optional_file() {
  local path="$1" output="$2"

  if [ ! -e "$path" ] && [ ! -L "$path" ]; then
    printf 'absent\n' > "$output"
    return 0
  fi
  [ -f "$path" ] && [ ! -L "$path" ] || return 1
  printf 'file\t%s\t%s\n' "$(t25_mode "$path")" "$(t25_sha256_file "$path")" > "$output"
}

t25_path_absent() {
  [ ! -e "$1" ] && [ ! -L "$1" ]
}

t25_checkout_id() {
  local root="$1" common

  common="$(t25_git -C "$root" rev-parse --git-common-dir)" || return 1
  case "$common" in
    /*) ;;
    *) common="$root/$common" ;;
  esac
  common="$(t25_canonical_dir "$common")" || return 1
  t25_sha256_text "$common"
}

t25_worktree_id() {
  t25_sha256_text "$(t25_canonical_dir "$1")"
}

t25_owner_path() {
  local root="$1"
  printf '%s/state/attachments/%s/%s.json\n' \
    "$T25_TRELLIS_HOME" "$(t25_checkout_id "$root")" "$(t25_worktree_id "$root")"
}

t25_journal_files() {
  find "$T25_TRELLIS_HOME/state/attachment-journals" -type f -name '*.json' -print 2>/dev/null
}

# Everything under this checkout's private attachment directory, whatever it is
# called and whatever type it is.  `t25_owner_path` names only the ONE filename
# a correct attach would have written; a rollback that left a differently named
# receipt, a temp file it failed to unlink, or a symlink would satisfy that check
# and still be a leak.  The directory is pre-created by `t25_warm_machine_state`
# because a refusing command creates it too, so this is where that warming is
# paid for: warming hides the directory, this asserts it stayed empty.
t25_attachment_dir_entries() {
  local directory
  directory="$T25_TRELLIS_HOME/state/attachments/$(t25_checkout_id "$1")" || return 1
  [ -d "$directory" ] || return 0
  find "$directory" -mindepth 1 -print 2>/dev/null
}

t25_attachment_state_absent() {
  t25_path_absent "$(t25_owner_path "$1")" || return 1
  [ -z "$(t25_attachment_dir_entries "$1")" ] || return 1
  [ -z "$(t25_journal_files)" ]
}

t25_attachment_env() (
  unset TRELLIS_ROOT TRELLIS_RELEASE TRELLIS_FLEET TRELLIS_CONFIG
  HOME="$T25_USER_HOME"
  TRELLIS_HOME="$T25_TRELLIS_HOME"
  GIT_CONFIG_NOSYSTEM=1
  export HOME TRELLIS_HOME GIT_CONFIG_NOSYSTEM
  "$@"
)

t25_inert_env() (
  unset TRELLIS_ROOT TRELLIS_RELEASE TRELLIS_FLEET TRELLIS_CONFIG
  HOME="$T25_USER_HOME"
  TRELLIS_HOME="$T25_TRELLIS_HOME"
  GIT_CONFIG_NOSYSTEM=1
  export HOME TRELLIS_HOME GIT_CONFIG_NOSYSTEM
  "$@"
)

# shellcheck disable=SC2120  # the version argument is optional by design; every
# caller so far takes the default.
t25_make_immutable_release() {
  local version="${1:-$T25_RELEASE}" repo="$T25_SANDBOX/release source"

  mkdir -p "$repo/scripts" "$repo/core-rules/templates" "$repo/core-rules/githooks" \
    "$repo/core-rules/codex/hooks" "$repo/core-rules/pi/hooks"
  cp "$REPO_ROOT/scripts/seed-inheritance-symlinks.sh" "$repo/scripts/seed-inheritance-symlinks.sh"
  chmod 755 "$repo/scripts/seed-inheritance-symlinks.sh"
  printf '# fixture policy\n' > "$repo/core-rules/CLAUDE.md"
  printf '%s\n' "$version" > "$repo/core-rules/VERSION"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/core-rules/githooks/pre-push"
  chmod 755 "$repo/core-rules/githooks/pre-push"
  # The contextual SessionStart renders are validated against the real shipped
  # templates by path, so the fixture release carries the real bytes.
  mkdir -p "$repo/core-rules/legacy-hooks"
  cp -R "$REPO_ROOT/core-rules/legacy-hooks/." "$repo/core-rules/legacy-hooks/"
  cp "$REPO_ROOT/core-rules/templates/claude-settings.local.json" \
    "$repo/core-rules/templates/claude-settings.local.json"
  cp "$REPO_ROOT/core-rules/templates/codex-hooks.local.json" \
    "$repo/core-rules/templates/codex-hooks.local.json"
  # Codex- and Pi-private hook sources, mirroring the `core-rules/codex/hooks`
  # and `core-rules/pi/hooks` planes the real manifest declares.  They exist so
  # each native harness owns a leaf that is NOT the shared `.agents` leaf.
  printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/core-rules/codex/hooks/fixture-hook.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/core-rules/pi/hooks/dispatch.sh"
  chmod 755 "$repo/core-rules/codex/hooks/fixture-hook.sh" "$repo/core-rules/pi/hooks/dispatch.sh"
  # FIXTURE-ONLY. The shipped manifest gives Pi no render at all, so there is no
  # release-owned `replace` destination outside `.claude`/`.agents` to exercise
  # the collision, drift-refusal and rollback paths with. This template is a
  # test input, NOT a claim that a native Pi CLI reads `.pi/fixture-policy.md`.
  printf '# fixture Pi policy\n' > "$repo/core-rules/templates/pi-fixture-policy.md"
  # Schema 2 fixes the harness key set at claude, shared_agents, codex, pi and an
  # OPTIONAL user (scripts/lib/surface-plan.sh `surface_plan_validate_manifest`).
  # `user` is omitted: its leaves are `destination_home` HOME-scoped, `--harness
  # user` is rejected for a project attach (`attach_normalize_harnesses`), and
  # every assertion in the suites that load this helper is project-relative, so
  # a `user` block would add destinations no project attach can ever plan.
  cat > "$repo/core-rules/inheritance-manifest.json" <<'JSON'
{
  "schema_version": 2,
  "harnesses": {
    "claude": {
      "links": [
        {"source": "core-rules/CLAUDE.md", "destination": ".claude/rules/trellis.md"}
      ],
      "render": [
        {"template": "core-rules/templates/claude-settings.local.json", "destination": ".claude/settings.local.json", "merge": "explicit-json", "mode": "0600", "required": true}
      ]
    },
    "shared_agents": {
      "links": [
        {"source": "core-rules/CLAUDE.md", "destination": ".agents/rules/trellis.md"}
      ],
      "render": []
    },
    "codex": {
      "links": [
        {"source": "core-rules/codex/hooks/fixture-hook.sh", "destination": ".codex/hooks/fixture-hook.sh", "executable": true}
      ],
      "render": [
        {"template": "core-rules/templates/codex-hooks.local.json", "destination": ".codex/hooks.json", "merge": "explicit-json", "mode": "0600", "required": true}
      ]
    },
    "pi": {
      "links": [
        {"source": "core-rules/pi/hooks/dispatch.sh", "destination": ".pi/hooks/dispatch.sh", "executable": true}
      ],
      "render": [
        {"template": "core-rules/templates/pi-fixture-policy.md", "destination": ".pi/fixture-policy.md", "merge": "replace", "mode": "0644", "required": true}
      ]
    }
  }
}
JSON

  release_fixture_install "$T25_USER_HOME" "$T25_TRELLIS_HOME" "$version" "$repo"
  T25_PAYLOAD="$T25_TRELLIS_HOME/releases/$version/payload"
  T25_MANIFEST="$T25_PAYLOAD/core-rules/inheritance-manifest.json"
}

t25_make_attachment_project() {
  T25_PROJECT="$T25_SANDBOX/project with spaces"
  mkdir -p \
    "$T25_PROJECT/.claude" \
    "$T25_PROJECT/.agents" \
    "$T25_PROJECT/.codex" \
    "$T25_PROJECT/.pi" \
    "$T25_PROJECT/.project-hooks"
  t25_git init -q "$T25_PROJECT"
  t25_git -C "$T25_PROJECT" config user.email fixture@example.invalid
  t25_git -C "$T25_PROJECT" config user.name 'T25 Fixture'
  t25_git -C "$T25_PROJECT" config commit.gpgsign false

  # The PROJECT manifest is versioned independently of the inheritance manifest
  # and production pins it: `local_registry_manifest_project_id` requires
  # `.schema_version == 1` and scripts/lib/trellis.project.schema.json declares
  # `"schema_version": {"const": 1}`.  A schema 2 `.trellis.json` is refused, so
  # this stays 1 even though the release manifest above is schema 2.
  printf '{"schema_version":1,"project_id":"t25-fixture-project"}\n' > "$T25_PROJECT/.trellis.json"
  printf 'fixture project\n' > "$T25_PROJECT/README.md"
  cat > "$T25_PROJECT/.gitignore" <<'EOF'
.trellis/
.claude/rules/
.agents/rules/
.claude/settings.local.json
.codex/hooks.json
EOF
  cat > "$T25_PROJECT/.claude/settings.local.json" <<'JSON'
{
  "project": {
    "claude": "keep"
  }
}
JSON
  cat > "$T25_PROJECT/.codex/hooks.json" <<'JSON'
{
  "project": {
    "codex": "keep"
  }
}
JSON
  printf 'claude native sibling\n' > "$T25_PROJECT/.claude/project-native.md"
  printf 'shared agents native sibling\n' > "$T25_PROJECT/.agents/project-native.md"
  printf 'codex config sibling\n' > "$T25_PROJECT/.codex/project-native.txt"
  printf 'pi native sibling\n' > "$T25_PROJECT/.pi/project-native.md"
  cat > "$T25_PROJECT/.project-hooks/post-checkout" <<'EOF'
#!/usr/bin/env bash
printf 'project post-checkout\n' >&2
EOF
  chmod 640 "$T25_PROJECT/.claude/settings.local.json" "$T25_PROJECT/.codex/hooks.json"
  chmod 640 "$T25_PROJECT/.claude/project-native.md" "$T25_PROJECT/.agents/project-native.md" \
    "$T25_PROJECT/.codex/project-native.txt" "$T25_PROJECT/.pi/project-native.md"
  chmod 700 "$T25_PROJECT/.project-hooks/post-checkout"

  t25_git -C "$T25_PROJECT" add .trellis.json README.md .gitignore \
    .claude/project-native.md .agents/project-native.md .codex/project-native.txt \
    .pi/project-native.md .project-hooks/post-checkout
  t25_git -C "$T25_PROJECT" -c core.hooksPath=/dev/null commit -qm 'fixture project'

  T25_EXCLUDE="$T25_PROJECT/.git/info/exclude"
  printf '# project-owned exclude sentinel\n*.project-local\n' > "$T25_EXCLUDE"
  chmod 640 "$T25_EXCLUDE"
  t25_git -C "$T25_PROJECT" config --local core.hooksPath .project-hooks
}

t25_setup_attachment_fixture() {
  T25_SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/trellis-t25.XXXXXX")"
  T25_SANDBOX="$(t25_canonical_dir "$T25_SANDBOX")"
  T25_USER_HOME="$T25_SANDBOX/isolated home"
  T25_TRELLIS_HOME="$T25_USER_HOME/.trellis"
  T25_RELEASE=1.2.3
  mkdir -p "$T25_USER_HOME" "$T25_TRELLIS_HOME"
  chmod 700 "$T25_USER_HOME" "$T25_TRELLIS_HOME"
  release_fixture_bootstrap "$T25_USER_HOME" "$T25_TRELLIS_HOME" "$T25_SANDBOX"
  # shellcheck disable=SC2034  # Out-parameter: the suites that source this helper read it.
  T25_LAUNCHER="$RELEASE_FIXTURE_LAUNCHER"
  t25_make_immutable_release
  t25_make_attachment_project
  t25_warm_machine_state
}

# Every attachment command prepares the private machine directories before it
# can refuse, so a baseline taken on a machine that has never run one would
# differ by empty directories alone.  Warming them keeps the byte comparisons
# about attachment state instead of about first-run directory creation.
#
# WHAT WARMING IS ALLOWED TO HIDE, AND WHY THE PER-CHECKOUT DIRECTORY IS IN THE
# LIST. Every path below — including `state/attachments/<checkout_id>` — was
# measured to be created by a command that then REFUSES without writing
# anything: dropping the per-checkout directory from this list turns the
# preflight-refusal tests red on "machine bytes changed", which is first-run
# directory creation and not a rollback leak. So it is scaffolding, and warming
# it is correct.
#
# But warming it does mean the sweeps cannot see the directory ITSELF appear,
# and a rolled-back attach's leak would live INSIDE it. That gap is closed on
# the assertion side rather than here: `t25_attachment_state_absent` requires
# the per-checkout directory to be empty, not merely to lack the one owner-row
# filename it used to name. A leaked owner row, a partial render receipt, or any
# other file an attach dropped in there now fails regardless of its name.
#
# Anything NOT in this list stays cold, so its first appearance is a diff.
t25_warm_machine_state() {
  local directory
  for directory in \
    "$T25_TRELLIS_HOME/locks" \
    "$T25_TRELLIS_HOME/state" \
    "$T25_TRELLIS_HOME/state/attachments" \
    "$T25_TRELLIS_HOME/state/attachments/$(t25_checkout_id "$T25_PROJECT")" \
    "$T25_TRELLIS_HOME/state/attachment-journals" \
    "$T25_TRELLIS_HOME/state/locks"; do
    mkdir -p "$directory"
    chmod 700 "$directory"
  done
}

t25_make_manifest_only_clone() {
  local origin="$T25_SANDBOX/manifest origin"

  mkdir -p "$origin"
  t25_git init -q "$origin"
  t25_git -C "$origin" config user.email fixture@example.invalid
  t25_git -C "$origin" config user.name 'T25 Fixture'
  t25_git -C "$origin" config commit.gpgsign false
  printf '{"schema_version":1,"project_id":"t25-inert-project"}\n' > "$origin/.trellis.json"
  printf 'manifest-only fixture\n' > "$origin/README.md"
  t25_git -C "$origin" add .trellis.json README.md
  t25_git -C "$origin" -c core.hooksPath=/dev/null commit -qm 'manifest-only project'

  T25_PROJECT="$T25_SANDBOX/fresh manifest clone"
  t25_git clone -q "$origin" "$T25_PROJECT"
  T25_PROJECT="$(t25_canonical_dir "$T25_PROJECT")"
}

t25_setup_inert_fixture() {
  T25_SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/trellis-t25-inert.XXXXXX")"
  T25_SANDBOX="$(t25_canonical_dir "$T25_SANDBOX")"
  T25_USER_HOME="$T25_SANDBOX/isolated home"
  T25_TRELLIS_HOME="$T25_USER_HOME/.trellis"
  mkdir -p "$T25_USER_HOME"
  chmod 700 "$T25_USER_HOME"
  t25_make_manifest_only_clone
}

# `--harness` selectors for the harnesses the INSTALLED release manifest declares,
# into the T25_HARNESS_FLAGS array (Bash 3.2 has no namerefs).
#
# Only claude, codex and pi are selectable: `surface_plan_normalize_harnesses`
# rejects anything else, `attach_normalize_harnesses` additionally refuses `user`
# for a project attach, and `shared_agents` has no selector at all — attach emits
# that plane implicitly whenever codex or pi is selected. Without Pi, emit no
# flags so schema 1 fixtures exercise attach's original claude+codex default.
# With Pi, explicitly select the declared claude/codex/pi harnesses.
t25_harness_flags() {
  local harness harnesses
  T25_HARNESS_FLAGS=()
  harnesses="$(jq -r '.harnesses | if has("pi") then keys_unsorted[] | select(. == "claude" or . == "codex" or . == "pi") else empty end' "$T25_MANIFEST")" || return 1
  while IFS= read -r harness; do
    [ -n "$harness" ] || continue
    T25_HARNESS_FLAGS+=(--harness "$harness")
  done <<EOF
$harnesses
EOF
}

t25_attach() {
  t25_harness_flags || return 1
  t25_attachment_env bash "$REPO_ROOT/scripts/attach-project.sh" attach \
    --home "$T25_TRELLIS_HOME" --fleet personal --release "$T25_RELEASE" \
    "${T25_HARNESS_FLAGS[@]+"${T25_HARNESS_FLAGS[@]}"}" "$T25_PROJECT"
}

t25_attach_with_fault() {
  local phase="$1"

  t25_harness_flags || return 1
  t25_attachment_env env ATTACHMENT_FAULT_PHASE="$phase" \
    bash "$REPO_ROOT/scripts/attach-project.sh" attach \
      --home "$T25_TRELLIS_HOME" --fleet personal --release "$T25_RELEASE" \
      "${T25_HARNESS_FLAGS[@]+"${T25_HARNESS_FLAGS[@]}"}" "$T25_PROJECT"
}

t25_detach() {
  t25_attachment_env bash "$REPO_ROOT/scripts/attach-project.sh" detach \
    --home "$T25_TRELLIS_HOME" "$T25_PROJECT"
}

t25_hooks_path() {
  t25_git -C "$1" config --local --get core.hooksPath
}

# core.hooksPath is unset on a raw clone, so the getter exits 1 without output.
t25_hooks_path_or_unset() {
  t25_hooks_path "$1" 2>/dev/null || printf '%s' ''
}

# `[[ ]]` is vacuous in a non-terminal bats statement on Bash 3.2, so substring
# assertions go through `case`, which fails the test under `set -e`.
t25_contains() {
  case "$1" in
    *"$2"*) return 0 ;;
  esac
  printf 'expected substring not found: %s\n' "$2" >&2
  return 1
}

t25_lacks() {
  case "$1" in
    *"$2"*)
      printf 'unexpected substring found: %s\n' "$2" >&2
      return 1
      ;;
  esac
  return 0
}

# Destinations the installed release manifest declares, one per line, sorted:
# `links` for the symlink surfaces, `render` for the rendered files.  Tests
# project the expected surface set from the manifest rather than restating it,
# so a manifest change moves the expectation with it.
t25_manifest_destinations() {
  local kind="${1:-all}"
  case "$kind" in
    links) jq -r '.harnesses[].links[].destination' "$T25_MANIFEST" | LC_ALL=C sort ;;
    render) jq -r '.harnesses[].render[].destination' "$T25_MANIFEST" | LC_ALL=C sort ;;
    *) return 1 ;;
  esac
}

t25_manifest_link_source() {
  jq -r --arg destination "$1" \
    '.harnesses[].links[] | select(.destination == $destination) | .source' "$T25_MANIFEST"
}

t25_manifest_render_mode() {
  jq -r --arg destination "$1" \
    '.harnesses[].render[] | select(.destination == $destination) | .mode' "$T25_MANIFEST"
}

# Absolute target of a symlink, resolving a relative link against its own
# directory the way the kernel does.
t25_resolve_link_target() {
  local path="$1" target directory

  target="$(readlink "$path")" || return 1
  case "$target" in
    /*) printf '%s\n' "$target"; return 0 ;;
  esac
  directory="$(t25_canonical_dir "$(dirname "$path")/$(dirname "$target")")" || return 1
  printf '%s/%s\n' "$directory" "$(basename "$target")"
}

t25_owner_artifact_paths() {
  jq -r --arg kind "$1" \
    '[.artifacts[] | select($kind == "any" or .kind == $kind) | .path] | sort | .[]' \
    "$(t25_owner_path "$T25_PROJECT")"
}

t25_owner_artifact_count() {
  jq -r '.artifacts | length' "$(t25_owner_path "$T25_PROJECT")"
}

t25_run_session_start() (
  local hook="$1" project="$2"

  cd "$project" || return 1
  printf '%s\n' '{"hook_event_name":"SessionStart","source":"startup"}' | \
    t25_inert_env bash "$hook"
)

t25_no_attachment_warning() {
  case "$1" in
    *"Trellis attachment"*|*"trellis attachment"*) return 1 ;;
  esac
  return 0
}

t25_teardown_sandbox() {
  if [ -n "${T25_SANDBOX:-}" ] && [ -d "$T25_SANDBOX" ]; then
    chmod -R u+w "$T25_SANDBOX" 2>/dev/null || true
    rm -rf "$T25_SANDBOX"
  fi
}
