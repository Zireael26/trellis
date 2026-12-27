#!/usr/bin/env bats
# Split from doctor-fix.bats: part 4 of 4.
load doctor-fix-common

@test "A4.4 (i): the restore helper unsets a null prior instead of writing an empty value" {
  local repo="$SANDBOX/restore-repo"
  git init -q "$repo"
  git -C "$repo" config --local core.hooksPath /managed/path
  run bash -c '. "$1/scripts/lib/health-checks.sh" && hc_hooks_path_restore "$2" "" false' _ "$REPO_ROOT" "$repo"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run git -C "$repo" config --local --get-all core.hooksPath
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  # A prior value is restored exactly.
  run bash -c '. "$1/scripts/lib/health-checks.sh" && hc_hooks_path_restore "$2" ".husky/_" true' _ "$REPO_ROOT" "$repo"
  [ "$status" -eq 0 ]
  [ "$(git -C "$repo" config --local --get-all core.hooksPath)" = ".husky/_" ]
}

@test "A4.4 (c'): --adopt-husky on a husky 9 layout records .husky/_, shims every passthrough name, and repairs" {
  local name
  adopt_husky_fixture
  run_portable_doctor_fix --fix --adopt-husky
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"husky adopted in"*"12 passthrough shim(s) created"* ]] || { echo "$output"; false; }
  [[ "$output" == *"core.hooksPath repaired in"*": .husky/_ -> "* ]] || { echo "$output"; false; }
  assert_adopted
  for name in $ADOPT_PASSTHROUGH; do
    [ "$(fixture_mode "$HF_MANAGED/$name")" = 700 ]
    cmp -s <(recorded_shim_body "$name") "$HF_MANAGED/$name" || { echo "shim $name differs from the recorded generator"; false; }
  done
  # No shim for a Trellis-owned name: those two stay the managed dispatchers.
  ! grep -q 'trellis-managed-passthrough' "$HF_MANAGED/pre-push"
  ! grep -q 'trellis-managed-passthrough' "$HF_MANAGED/post-checkout"
  [ "$(find "$HF_MANAGED" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" -eq $((12 + 5)) ]
  # husky's pre-commit still runs through the managed dir.
  ( cd "$PORTABLE_PROJECT" && env HOME="$PORTABLE_ACCOUNT_HOME" "$HF_MANAGED/pre-commit" </dev/null )
  [ "$(cat "$SANDBOX/husky-pre-commit-ran")" = ran ]
}

@test "A4.4 (c'): render verification holds when TMPDIR reaches its directory through a symlink" {
  # Inversion: the render check hands its mktemp scratch to the contextual
  # render as a project root without resolving it, so a symlinked TMPDIR
  # (/tmp and /var/folders on macOS) fails the canonical-root check.
  adopt_husky_fixture
  mkdir "$SANDBOX/real-tmp"
  ln -s "$SANDBOX/real-tmp" "$SANDBOX/link-tmp"
  TMPDIR="$SANDBOX/link-tmp" run_portable_doctor_fix --fix --adopt-husky
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" != *"native surfaces: committed render bytes"* ]] || { echo "$output"; false; }
  [[ "$output" == *"husky adopted in"*"12 passthrough shim(s) created"* ]] || { echo "$output"; false; }
  assert_adopted
}

@test "A4.4 (c's)(1): --adopt-husky refuses the enabled record and a linked record naming two releases" {
  local before config_before
  adopt_husky_fixture sibling
  jq -cS '.release = "1.2.4"' "$HF_SIBLING_OWNER" > "$SANDBOX/sibling.json"
  cat "$SANDBOX/sibling.json" > "$HF_SIBLING_OWNER"
  HF_SIBLING_SUM="$(shasum -a 256 < "$HF_SIBLING_OWNER")"
  before="$(adopt_snapshot)"; config_before="$(config_digest)"
  run_portable_doctor_fix --fix --adopt-husky
  assert_refused_unchanged "$config_before" 'trellis release adopt so every worktree of this checkout records one release'
  [[ "$output" == *"name more than one release"* ]] || { echo "$output"; false; }
  [ "$(adopt_snapshot)" = "$before" ]
}

@test "A4.4 (c's)(2): --adopt-husky refuses a missing recorded payload before any write" {
  local before config_before
  adopt_husky_fixture
  before="$(adopt_snapshot)"; config_before="$(config_digest)"
  # Renaming a directory needs write access to it as well as to its parent.
  chmod u+w "$PORTABLE_HOME/releases/1.2.3" "$PORTABLE_HOME/releases/1.2.3/payload"
  mv "$PORTABLE_HOME/releases/1.2.3/payload" "$SANDBOX/payload-aside"
  run_portable_doctor_fix --fix --adopt-husky
  assert_refused_unchanged "$config_before" 'trellis release install 1.2.3'
  [[ "$output" == *"the recorded release 1.2.3 payload is missing or its manifest does not verify"* ]] || { echo "$output"; false; }
  [ "$(adopt_snapshot)" = "$before" ]
}

@test "A4.4 (c's)(3): --adopt-husky refuses a passthrough-named file, symlink or directory in the managed dir" {
  local before config_before kind
  adopt_husky_fixture
  config_before="$(config_digest)"
  for kind in file symlink directory; do
    case "$kind" in
      file) printf 'foreign\n' > "$HF_MANAGED/pre-commit" ;;
      symlink) ln -s /dev/null "$HF_MANAGED/pre-commit" ;;
      directory) mkdir "$HF_MANAGED/pre-commit" ;;
    esac
    before="$(adopt_snapshot)"
    run_portable_doctor_fix --fix --adopt-husky
    assert_refused_unchanged "$config_before" 'inspect them; Trellis will not overwrite an entry it did not create'
    [[ "$output" == *"already holds passthrough-named entries: pre-commit"* ]] || { echo "$kind: $output"; false; }
    [ "$(adopt_snapshot)" = "$before" ] || { echo "$kind changed the set"; false; }
    mv "$HF_MANAGED/pre-commit" "$SANDBOX/aside-$kind"
  done
}

@test "A4.4 (c's)(4): --adopt-husky refuses when the active CLI release differs from the recorded one" {
  local before config_before
  adopt_husky_fixture
  # The seam: the machine config's active_cli_release selects the active CLI release.
  jq -c '.active_cli_release = "1.2.4"' "$PORTABLE_HOME/config.json" > "$SANDBOX/config.json"
  cat "$SANDBOX/config.json" > "$PORTABLE_HOME/config.json"
  before="$(adopt_snapshot)"; config_before="$(config_digest)"
  run_portable_doctor_fix --fix --adopt-husky
  assert_refused_unchanged "$config_before" 'trellis configure --release 1.2.3, or detach and attach'
  [[ "$output" == *"the active CLI release 1.2.4 differs from the recorded release 1.2.3"* ]] || { echo "$output"; false; }
  [ "$(adopt_snapshot)" = "$before" ]
}

@test "A4.4 (c''): a failure after the shims and records, before the sidecar, rolls the set back" {
  local before config_before
  adopt_husky_fixture
  before="$(adopt_snapshot)"; config_before="$(config_digest)"
  DOCTOR_FIX_FAULT_PHASE=adopt-husky-before-sidecar run_portable_doctor_fix --fix --adopt-husky
  assert_adopt_rolled_back "$before"
  assert_rolled_back_before_repair
  [ "$(config_digest)" = "$config_before" ]
}

@test "A4.4 (c''r): a failed R4.6 re-verification after adoption restores the config, then the set" {
  local before
  adopt_husky_fixture
  before="$(adopt_snapshot)"
  DOCTOR_FIX_FAULT_PHASE=hooks-path-reverify-fails run_portable_doctor_fix --fix --adopt-husky
  assert_adopt_rolled_back "$before"
  [[ "$output" == *"restored .husky/_"*"husky adoption rolled back"* ]] || { echo "$output"; false; }
  [ "$(git -C "$PORTABLE_PROJECT" config --local --get-all core.hooksPath)" = ".husky/_" ]
}

@test "A4.4 (c''h): a hook name husky adds before the post-check fails it and rolls the set back" {
  local before config_before
  adopt_husky_fixture
  before="$(adopt_snapshot)"; config_before="$(config_digest)"
  DOCTOR_FIX_FAULT_PHASE=adopt-husky-new-hook run_portable_doctor_fix --fix --adopt-husky
  [ -x "$PORTABLE_PROJECT/.husky/_/sendemail-validate" ]
  assert_adopt_rolled_back "$before"
  assert_rolled_back_before_repair
  [ ! -e "$HF_MANAGED/sendemail-validate" ]
  [ "$(config_digest)" = "$config_before" ]
}

# Spec 074 T68: an executable .git/hooks/pre-commit, shimmed as attach does
# with previous null.
default_hook_shimmed() {
  printf '#!/bin/sh\nexit 0\n' > "$PORTABLE_PROJECT/.git/hooks/pre-commit"
  chmod 755 "$PORTABLE_PROJECT/.git/hooks/pre-commit"
  bash --noprofile --norc -c '. "$1/scripts/lib/attachment.sh" >/dev/null 2>&1 && _attachment_hooks_default_passthrough_shim_body pre-commit' \
    _ "$PORTABLE_HOME/releases/1.2.3/payload" > "$HF_MANAGED/pre-commit"
  chmod 700 "$HF_MANAGED/pre-commit"
  strict_verifies "$HF_OWNER"
}

@test "A4.4 (c'd): --adopt-husky replaces a default hooks dir shim with husky's, and a rollback restores it" {
  local before config_before
  adopt_husky_fixture
  default_hook_shimmed
  before="$(adopt_snapshot)"; config_before="$(config_digest)"
  DOCTOR_FIX_FAULT_PHASE=adopt-husky-before-sidecar run_portable_doctor_fix --fix --adopt-husky
  [[ "$output" == *"husky adoption rolled back"* ]] || { echo "$output"; false; }
  assert_rolled_back_before_repair
  [ "$(adopt_snapshot)" = "$before" ] || { diff <(printf '%s\n' "$before") <(adopt_snapshot); false; }
  [ "$(config_digest)" = "$config_before" ]

  run_portable_doctor_fix --fix --adopt-husky
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"husky adopted in"*"12 passthrough shim(s) created"* ]] || { echo "$output"; false; }
  assert_adopted
  cmp -s <(recorded_shim_body pre-commit) "$HF_MANAGED/pre-commit"
  [ "$(find "$HF_MANAGED" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" -eq $((12 + 5)) ]
}

@test "A4.4 (c'''): --adopt-husky with a normally attached linked worktree writes only the enabled record and the sidecar" {
  adopt_husky_fixture sibling
  run_portable_doctor_fix --fix --adopt-husky
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"in the hooks-enabled owner record and the shared sidecar; 12 passthrough shim(s) created; 1 linked worktree record(s) unchanged"* ]] || { echo "$output"; false; }
  [[ "$output" == *"core.hooksPath repaired in"* ]] || { echo "$output"; false; }
  assert_adopted
}

@test "A4.4 (c''''): as (c'''), a failure after the enabled record, before the sidecar, rolls back; the linked record never changes" {
  local before config_before
  adopt_husky_fixture sibling
  before="$(adopt_snapshot)"; config_before="$(config_digest)"
  DOCTOR_FIX_FAULT_PHASE=adopt-husky-before-sidecar run_portable_doctor_fix --fix --adopt-husky
  assert_adopt_rolled_back "$before"
  assert_rolled_back_before_repair
  [ "$(config_digest)" = "$config_before" ]
}

# Attach records a linked worktree as {"enabled":false}. Its pushes read the
# same core.hooksPath as the hook-owning worktree's, so the drift is the same.
@test "HC-17: read-only doctor fails the linked worktree of a drifted checkout, not only the hook owner" {
  local root before
  adopt_husky_fixture sibling
  before="$(shasum -a 256 < "$PORTABLE_PROJECT/.git/config")"
  run_portable_doctor_fix --project portable-fixture
  [ "$status" -eq 3 ] || { echo "$status $output"; false; }
  for root in "$PORTABLE_PROJECT" "$HF_SIBLING"; do
    root="$(printf '%q' "$root")"
    [[ "$output" == *"✗ git hook authority: core.hooksPath is .husky/_ in $root; the Trellis managed dispatcher is $HF_MANAGED"*"likely cause: Husky prepare after a package install)"* ]] || { echo "$root: $output"; false; }
  done
  [[ "$output" != *"operator-owned"* ]] || { echo "$output"; false; }
  [ "$(shasum -a 256 < "$PORTABLE_PROJECT/.git/config")" = "$before" ]
}

# Rows are listed by worktree id, a hash of the path: the linked worktree can be
# checked before the hook owner's row makes the repair it is waiting for.
@test "HC-17: --fix judges a linked worktree after the hook owner's repair, whichever is listed first" {
  local base main i=0
  base="$(cd "$SANDBOX" && pwd -P)"
  main="$(printf '%s' "$base/portable project" | shasum -a 256)"
  while HF_SIBLING_NAME="sibling-$i"; [[ ! "$(printf '%s' "$base/$HF_SIBLING_NAME" | shasum -a 256)" < "$main" ]]; do i=$((i + 1)); done
  adopt_husky_fixture sibling
  run_portable_doctor_fix --fix --adopt-husky
  [ "$status" -eq 0 ] || { echo "$status $output"; false; }
  [[ "$output" != *"✗ git hook authority"* ]] || { echo "$output"; false; }
  # Each verdict stands on its own project's row, never after the last row.
  [ "$(printf '%s\n' "$output" | sed -n '/^personal\/portable-fixture (worktree)$/,/^== /p' | grep -c '✓ git hook authority')" -eq 2 ] || { echo "$output"; false; }
  [ "$(printf '%s\n' "$output" | awk '/^personal\/portable-fixture \(worktree\)$/ {n = 0} /git hook authority/ && ++n > 1 {bad = 1} END {print bad + 0}')" -eq 0 ] || { echo "$output"; false; }
  assert_adopted
}

@test "HC-17: --fix relinks a linked worktree that waits for the hook owner's repair, listed first" {
  local base main i=0
  base="$(cd "$SANDBOX" && pwd -P)"
  main="$(printf '%s' "$base/portable project" | shasum -a 256)"
  while HF_SIBLING_NAME="sibling-$i"; [[ ! "$(printf '%s' "$base/$HF_SIBLING_NAME" | shasum -a 256)" < "$main" ]]; do i=$((i + 1)); done
  adopt_husky_fixture sibling
  rm "$HF_SIBLING/.trellis/runtime"
  run_portable_doctor_fix --fix --adopt-husky
  [ "$status" -eq 0 ] || { echo "$status $output"; false; }
  [[ "$output" == *"safe repair delegated through trellis relink and passed strict post-repair verification"* ]] || { echo "$output"; false; }
  [ -L "$HF_SIBLING/.trellis/runtime" ]
  [ "$(git -C "$PORTABLE_PROJECT" config --local --get-all core.hooksPath)" = "$HF_MANAGED" ]
}

# Linux refuses one argument of 128 KiB or more; the listing order would then be
# used without a word. The jq stand-in applies that limit on every platform.
@test "HC-17: --fix puts the hook owner first however many hook owners the state holds" {
  local dir="$SANDBOX/rows/state/attachments" long i=0
  long="$(printf '%0200d' 0)"
  while [ "$i" -lt 330 ]; do
    mkdir -p "$dir/$long$i"
    printf '{"git_hooks":{"enabled":true}}' > "$dir/$long$i/$long.json"
    i=$((i + 1))
  done
  mkdir "$dir/c" "$SANDBOX/rows/bin"
  printf '{"git_hooks":{"enabled":true}}' > "$dir/c/owner.json"
  printf '{"entries":[{"checkout_id":"c","worktree_id":"linked"},{"checkout_id":"c","worktree_id":"owner"}]}' > "$SANDBOX/rows/snap.json"
  printf '#!/bin/bash\nfor a in "$@"; do [ "${#a}" -lt 131072 ] || exit 126; done\nexec "%s" "$@"\n' "$(command -v jq)" > "$SANDBOX/rows/bin/jq"
  chmod +x "$SANDBOX/rows/bin/jq"
  run env PATH="$SANDBOX/rows/bin:$PATH" DO_FIX=1 HOME_PATH="$SANDBOX/rows" SNAPSHOT="$SANDBOX/rows/snap.json" bash -c '
    . "$1/lib/trellis-home.sh"
    eval "$(sed -n "/^doctor_rows() {/,/^}/p" "$1/doctor.sh")"
    doctor_rows | jq -r .worktree_id' _ "$REPO_ROOT/scripts"
  [ "$status" -eq 0 ] || { echo "$status $output"; false; }
  [ "$output" = $'owner\nlinked' ] || { echo "$output"; false; }
}

@test "A4.4 (c''''s): R4.6 refuses two hooks-enabled records, or none, naming the detach-all remedy" {
  local before config_before
  adopt_husky_fixture sibling
  # Two enabled records: attach never writes this, so fabricate the sibling's.
  jq -cS --argjson hooks "$(jq -c '.git_hooks' "$HF_OWNER")" '.git_hooks = $hooks' "$HF_SIBLING_OWNER" > "$SANDBOX/two.json"
  cat "$SANDBOX/two.json" > "$HF_SIBLING_OWNER"
  HF_SIBLING_SUM="$(shasum -a 256 < "$HF_SIBLING_OWNER")"
  before="$(adopt_snapshot)"; config_before="$(config_digest)"
  run_portable_doctor_fix --fix
  assert_refused_unchanged "$config_before" 'detach every worktree of the checkout, then attach the owning worktree first'
  [[ "$output" == *"more than one worktree of this checkout has Trellis git hooks enabled ("*"sibling-wt)"* ]] || { echo "$output"; false; }
  [ "$(adopt_snapshot)" = "$before" ]

  # No enabled record. Doctor repairs only through a hooks-enabled record, so
  # drive the R4.6 worktree preflight directly, as (i) drives the restore helper.
  jq -cS '.git_hooks = {"enabled":false}' "$HF_OWNER" > "$SANDBOX/none.json"
  cat "$SANDBOX/none.json" > "$HF_OWNER"
  jq -cS '.git_hooks = {"enabled":false}' "$HF_SIBLING_OWNER" > "$SANDBOX/none.json"
  cat "$SANDBOX/none.json" > "$HF_SIBLING_OWNER"
  run bash -c 'for lib in trellis-home release-store local-registry surface-plan attachment health-checks; do . "$1/scripts/lib/$lib.sh" || exit 9; done
    _hc_hooks_path_worktrees_ok "$2" "$3" "$4" "$5"' _ "$REPO_ROOT" "$PORTABLE_HOME" "$PORTABLE_PROJECT" "$PORTABLE_CHECKOUT_ID" "$HF_MANAGED"
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"no worktree of this checkout has an owner record with Trellis git hooks enabled"*"remedy: detach every worktree of the checkout, then attach the owning worktree first"* ]] || { echo "$output"; false; }
  [ "$(config_digest)" = "$config_before" ]
}

@test "A4.4 (c''''s'): R4.6 refuses the one hooks-enabled record when it is not the exclude-owning worktree's" {
  local config_before
  adopt_husky_fixture sibling
  [ "$(jq -r '.exclude.managed_by_attachment' "$HF_SIBLING_OWNER")" = false ]
  # Move hooks-enabled to the linked worktree; the owning worktree is disabled.
  jq -cS --argjson hooks "$(jq -c '.git_hooks' "$HF_OWNER")" '.git_hooks = $hooks' "$HF_SIBLING_OWNER" > "$SANDBOX/moved.json"
  cat "$SANDBOX/moved.json" > "$HF_SIBLING_OWNER"
  jq -cS '.git_hooks = {"enabled":false}' "$HF_OWNER" > "$SANDBOX/moved.json"
  cat "$SANDBOX/moved.json" > "$HF_OWNER"
  config_before="$(config_digest)"
  run worktrees_ok
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"worktree $HF_SIBLING has Trellis git hooks enabled but its owner record is not bound to that worktree or does not own the shared exclude block"*"remedy: detach every worktree of the checkout, then attach the owning worktree first"* ]] || { echo "$output"; false; }
  [ "$(config_digest)" = "$config_before" ]
}

@test "A4.4: the R4.6 worktree preflight hashes worktree roots with sha256sum where shasum is unavailable" {
  local stub="$SANDBOX/sha-stub"
  hooks_fix_attach null
  mkdir -p "$stub"
  printf '#!/bin/sh\nexit 127\n' > "$stub/shasum"
  printf '#!/bin/sh\nexec "%s" -a 256 "$@"\n' "$(command -v shasum)" > "$stub/sha256sum"
  chmod +x "$stub/shasum" "$stub/sha256sum"
  PATH="$stub:$PATH" run worktrees_ok
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -z "$output" ]
}
