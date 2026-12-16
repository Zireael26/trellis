#!/usr/bin/env bats

# Managed git-hooks pass-through shims: Trellis owns post-checkout/pre-push in
# the managed dir, and every other executable project hook under
# previous-hooks-path keeps running through a deterministic shim.

REPO_ROOT="$(CDPATH='' cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"

setup() {
  ROOT="$(mktemp -d "${TMPDIR:-/tmp}/hook-passthrough-shims.XXXXXX")"
  ROOT="$(CDPATH='' cd "$ROOT" && pwd -P)"
  # shellcheck disable=SC1090
  source "$REPO_ROOT/scripts/attach-project.sh"
  set +u
  HOME_FIX="$ROOT/home"
  PROJECT="$ROOT/project"
  PREVIOUS="$PROJECT/.previous-hooks"
  CHECKOUT_ID="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
  MANAGED="$HOME_FIX/state/git-hooks/$CHECKOUT_ID"
  RELEASE="1.2.3"
  PAYLOAD="$HOME_FIX/releases/$RELEASE/payload"
  OWNER="$ROOT/owner.json"
  mkdir -p "$HOME_FIX" "$PROJECT"
  git init -q "$PROJECT"
  git -C "$PROJECT" config user.email fixture@example.invalid
  git -C "$PROJECT" config user.name Fixture
}

teardown() {
  chmod -R u+w "$ROOT" 2>/dev/null || true
  rm -rf "$ROOT"
}

make_previous_hooks() {
  mkdir -p "$PREVIOUS"
  cat > "$PREVIOUS/pre-commit" <<EOF
#!/bin/sh
record="$ROOT/record-pre-commit"
printf 'ARGC=%s\n' "\$#" > "\$record"
i=1
for arg in "\$@"; do
  printf 'ARG%s=%s\n' "\$i" "\$arg" >> "\$record"
  i=\$((i + 1))
done
printf 'PATH=%s\n' "\$PATH" >> "\$record"
printf 'HOME=%s\n' "\$HOME" >> "\$record"
printf 'TMPDIR=%s\n' "\${TMPDIR-__UNSET__}" >> "\$record"
printf 'TMP=%s\n' "\${TMP-__UNSET__}" >> "\$record"
printf 'TEMP=%s\n' "\${TEMP-__UNSET__}" >> "\$record"
printf 'LC_ALL=%s\n' "\${LC_ALL-__UNSET__}" >> "\$record"
printf 'ALLOW=%s\n' "\${TRELLIS_ALLOW_MAIN_PUSH-__UNSET__}" >> "\$record"
printf 'BASH_ENV=%s\n' "\${BASH_ENV-__UNSET__}" >> "\$record"
printf 'GIT_INDEX_FILE=%s\n' "\${GIT_INDEX_FILE-__UNSET__}" >> "\$record"
printf 'GIT_AUTHOR_NAME=%s\n' "\${GIT_AUTHOR_NAME-__UNSET__}" >> "\$record"
printf 'LEAK=%s\n' "\${LEAK-__UNSET__}" >> "\$record"
EOF
  chmod 700 "$PREVIOUS/pre-commit"
  cat > "$PREVIOUS/commit-msg" <<'SH'
#!/bin/sh
printf 'COMMIT_MSG_RAN\n'
SH
  chmod 700 "$PREVIOUS/commit-msg"
  # Trellis-owned names never get shims, even when the project has them.
  printf '#!/bin/sh\nexit 0\n' > "$PREVIOUS/pre-push"
  chmod 700 "$PREVIOUS/pre-push"
  # Executable but not a git hook name: must never get a shim.
  printf '#!/bin/sh\necho tool\n' > "$PREVIOUS/my-tool"
  chmod 700 "$PREVIOUS/my-tool"
  git -C "$PROJECT" config --local core.hooksPath .previous-hooks
}

write_shims_for_previous() {
  local name body
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    body="$(_attachment_hooks_passthrough_shim_body "$name")" || return 1
    printf '%s\n' "$body" > "$MANAGED/$name" || return 1
    chmod 700 "$MANAGED/$name" || return 1
  done <<<"$(_attachment_hooks_expected_passthrough_names "$PROJECT" ".previous-hooks")"
}

prepare_managed_with_shims() {
  local carrier carrier_oid manifest
  make_previous_hooks
  mkdir -p "$MANAGED" "$PAYLOAD/core-rules/githooks"
  chmod 700 "$HOME_FIX/state" "$HOME_FIX/state/git-hooks" "$MANAGED" 2>/dev/null || {
    mkdir -p "$HOME_FIX/state/git-hooks"
    chmod 700 "$HOME_FIX/state" "$HOME_FIX/state/git-hooks" "$MANAGED"
  }
  carrier="$PAYLOAD/core-rules/githooks/pre-push"
  printf '#!/bin/sh\nexit 0\n' > "$carrier"
  chmod 700 "$carrier"
  carrier_oid="$(git hash-object "$carrier")" || return 1
  jq -n --arg release "$RELEASE" --arg oid "$carrier_oid" \
    '{schema_version:1,version:$release,tag:("v" + $release),commit:"0000000000000000000000000000000000000000",remote:"fixture",tree:[{path:"core-rules/githooks/pre-push",mode:"100755",oid:$oid}]}' \
    > "${PAYLOAD%/payload}/release.json" || return 1
  manifest="$(_attachment_hooks_release_manifest_sha256 "$PAYLOAD")" || return 1
  printf '%s\n' "$(_attachment_hooks_post_checkout_dispatcher_body "$PAYLOAD" "$manifest")" > "$MANAGED/post-checkout" || return 1
  printf '%s\n' "$(_attachment_hooks_pre_push_dispatcher_body "$PAYLOAD" 'core-rules/githooks/pre-push' "$manifest")" > "$MANAGED/pre-push" || return 1
  printf '%s\n' ".previous-hooks" > "$MANAGED/previous-hooks-path" || return 1
  printf '%s\n' "$PAYLOAD" > "$MANAGED/release-payload" || return 1
  printf '%s\n' 'core-rules/githooks/pre-push' > "$MANAGED/pre-push-source" || return 1
  chmod 700 "$MANAGED/post-checkout" "$MANAGED/pre-push"
  chmod 600 "$MANAGED/previous-hooks-path" "$MANAGED/release-payload" "$MANAGED/pre-push-source"
  write_shims_for_previous || return 1
  git -C "$PROJECT" config --local core.hooksPath "$MANAGED"
  jq -n --arg checkout "$CHECKOUT_ID" --arg root "$PROJECT" --arg release "$RELEASE" \
    --arg managed "$MANAGED" \
    '{checkout_id:$checkout,worktree_root:$root,release:$release,
      git_hooks:{enabled:true,managed_hooks_path:$managed,previous_hooks_path:".previous-hooks",
        pre_push_source:"core-rules/githooks/pre-push"}}' > "$OWNER" || return 1
}

@test "shims are written only for real hook names" {
  make_previous_hooks
  names="$(_attachment_hooks_expected_passthrough_names "$PROJECT" ".previous-hooks")"
  [ "$names" = "$(printf 'commit-msg\npre-commit')" ] || {
    printf 'unexpected shim set:\n%s\n' "$names"
    false
  }
  # Absolute previous paths enumerate the same set.
  absolute="$(_attachment_hooks_expected_passthrough_names "$PROJECT" "$PREVIOUS")"
  [ "$absolute" = "$names" ]
  # Empty or missing previous dirs yield only the commit-msg check shim, which
  # every attached project gets.
  [ "$(_attachment_hooks_expected_passthrough_names "$PROJECT" "")" = commit-msg ]
  [ "$(_attachment_hooks_expected_passthrough_names "$PROJECT" ".no-such-dir")" = commit-msg ]
  [ -z "$(_attachment_hooks_expected_prior_names "$PROJECT" ".no-such-dir")" ]
  mkdir -p "$MANAGED"
  chmod 700 "$MANAGED"
  for core in post-checkout pre-push previous-hooks-path release-payload pre-push-source; do
    : > "$MANAGED/$core"
  done
  write_shims_for_previous
  [ -f "$MANAGED/pre-commit" ]
  [ -f "$MANAGED/commit-msg" ]
  [ ! -e "$MANAGED/my-tool" ]
  # The Trellis-owned pre-push dispatcher is left untouched: no shim overwrote it.
  [ "$(cat "$MANAGED/pre-push")" = "" ]
  _attachment_hooks_has_only_state_files "$MANAGED" || {
    echo "managed dir with shims rejected by allowlist"
    false
  }
}

@test "shim execs the previous hook with the caller env and argv" {
  make_previous_hooks
  mkdir -p "$MANAGED"
  chmod 700 "$MANAGED"
  printf '%s\n' ".previous-hooks" > "$MANAGED/previous-hooks-path"
  write_shims_for_previous
  run env -i PATH="/caller/bin:/usr/bin:/bin" HOME="$ROOT/caller-home" TMPDIR="$ROOT/caller-tmp" \
    TRELLIS_ALLOW_MAIN_PUSH=leaked BASH_ENV=/tmp/evil \
    bash -c 'cd "$1" && shift && exec "$@"' _ "$PROJECT" "$MANAGED/pre-commit" hello "world arg"
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }
  grep -Fx 'ARGC=2' "$ROOT/record-pre-commit" >/dev/null
  grep -Fx 'ARG1=hello' "$ROOT/record-pre-commit" >/dev/null
  grep -Fx 'ARG2=world arg' "$ROOT/record-pre-commit" >/dev/null
  grep -Fx "PATH=/caller/bin:/usr/bin:/bin" "$ROOT/record-pre-commit" >/dev/null
  grep -Fx "HOME=$ROOT/caller-home" "$ROOT/record-pre-commit" >/dev/null
  grep -Fx "TMPDIR=$ROOT/caller-tmp" "$ROOT/record-pre-commit" >/dev/null
  grep -Fx "TMP=$ROOT/caller-tmp" "$ROOT/record-pre-commit" >/dev/null
  grep -Fx "TEMP=$ROOT/caller-tmp" "$ROOT/record-pre-commit" >/dev/null
  grep -Fx 'LC_ALL=C' "$ROOT/record-pre-commit" >/dev/null
  grep -Fx 'ALLOW=__UNSET__' "$ROOT/record-pre-commit" >/dev/null
  grep -Fx 'BASH_ENV=__UNSET__' "$ROOT/record-pre-commit" >/dev/null
}

@test "shim forwards GIT_* but strips unrelated vars" {
  make_previous_hooks
  mkdir -p "$MANAGED"
  chmod 700 "$MANAGED"
  printf '%s\n' ".previous-hooks" > "$MANAGED/previous-hooks-path"
  write_shims_for_previous
  run env -i PATH="/caller/bin:/usr/bin:/bin" HOME="$ROOT/caller-home" TMPDIR="$ROOT/caller-tmp" \
    GIT_INDEX_FILE="/tmp/git index file" GIT_AUTHOR_NAME="Fixture Author" LEAK=1 \
    bash -c 'cd "$1" && shift && exec "$@"' _ "$PROJECT" "$MANAGED/pre-commit" hello
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }
  grep -Fx 'GIT_INDEX_FILE=/tmp/git index file' "$ROOT/record-pre-commit" >/dev/null
  grep -Fx 'GIT_AUTHOR_NAME=Fixture Author' "$ROOT/record-pre-commit" >/dev/null
  grep -Fx 'LEAK=__UNSET__' "$ROOT/record-pre-commit" >/dev/null
}

@test "shim recreation aborts when the managed dir identity changes" {
  prepare_managed_with_shims
  rm -f "$MANAGED/pre-commit"
  [ ! -e "$MANAGED/pre-commit" ]
  manifest="$(_attachment_hooks_release_manifest_sha256 "$PAYLOAD")"
  SHIM_PIN_MANAGED="$MANAGED"
  SHIM_PIN_MARKER="$ROOT/identity-marker"
  rm -f "$SHIM_PIN_MARKER"
  release_store_directory_identity() {
    local path="$1" real=""
    if [ ! -e "$SHIM_PIN_MARKER" ]; then
      : > "$SHIM_PIN_MARKER"
      [ -d "$path" ] && [ ! -L "$path" ] || return 1
      real="$(/usr/bin/stat -f '%d:%i' "$path" 2>/dev/null)" || real=""
      case "$real" in ''|*[!0-9:]*|*:*:*|:*|*:) real="" ;; esac
      if [ -z "$real" ]; then
        real="$(/usr/bin/stat -c '%d:%i' "$path" 2>/dev/null)" || return 1
      fi
      [ -n "$real" ] || return 1
      printf '%s\n' "$real"
    else
      printf '%s\n' "1:1"
    fi
  }
  run attach_hooks_recreate_missing_dispatchers "$MANAGED" ".previous-hooks" "$PAYLOAD" "core-rules/githooks/pre-push" "$manifest" "$PROJECT"
  [ "$status" -eq 3 ] || { printf '%s\n' "$output"; false; }
  [ ! -e "$MANAGED/pre-commit" ]
}

@test "missing or non-executable previous hook exits 0" {
  make_previous_hooks
  mkdir -p "$MANAGED"
  chmod 700 "$MANAGED"
  printf '%s\n' ".previous-hooks" > "$MANAGED/previous-hooks-path"
  body="$(_attachment_hooks_passthrough_shim_body sendemail-validate)"
  printf '%s\n' "$body" > "$MANAGED/sendemail-validate"
  chmod 700 "$MANAGED/sendemail-validate"
  run bash -c 'cd "$1" && "$2" some-arg' _ "$PROJECT" "$MANAGED/sendemail-validate"
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }
  write_shims_for_previous
  chmod 644 "$PREVIOUS/pre-commit"
  run bash -c 'cd "$1" && "$2"' _ "$PROJECT" "$MANAGED/pre-commit"
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }
  chmod 700 "$PREVIOUS/pre-commit"
}

@test "validators accept the shimmed dir and reject stale or tampered shims" {
  prepare_managed_with_shims
  owner="$(cat "$OWNER")"
  _attachment_hooks_state_owned_matches_data "$HOME_FIX" "$owner" || {
    echo "strict validator rejected the shimmed dir"
    false
  }
  _attachment_hooks_present_shims_match "$MANAGED"
  # A stale shim (valid bytes, hook gone from previous) fails strict validation.
  body="$(_attachment_hooks_passthrough_shim_body sendemail-validate)"
  printf '%s\n' "$body" > "$MANAGED/sendemail-validate"
  chmod 700 "$MANAGED/sendemail-validate"
  if _attachment_hooks_state_owned_matches_data "$HOME_FIX" "$owner"; then
    echo "strict validator accepted a stale shim"
    false
  fi
  rm -f "$MANAGED/sendemail-validate"
  _attachment_hooks_state_owned_matches_data "$HOME_FIX" "$owner"
  # A tampered shim fails even the lenient content check.
  printf '#!/bin/sh\nexit 1\n' > "$MANAGED/pre-commit"
  chmod 700 "$MANAGED/pre-commit"
  if _attachment_hooks_state_owned_matches_data "$HOME_FIX" "$owner" false; then
    echo "lenient validator accepted a tampered shim"
    false
  fi
}

@test "strict shim verification refuses an unreadable previous directory" {
  prepare_managed_with_shims
  owner="$(< "$OWNER")"
  rm -f "${MANAGED:?}/pre-commit" "${MANAGED:?}/commit-msg"
  chmod 311 "$PREVIOUS"
  run _attachment_hooks_state_owned_matches_data "$HOME_FIX" "$owner"
  rc="$status"
  chmod 700 "$PREVIOUS"
  [ "$rc" -eq 3 ] || { echo "unreadable hook directory was verified: $output"; false; }
  [[ "$output" == *"$PREVIOUS"* ]] || false
}

@test "shim recreation refuses an unreadable previous directory without removing hooks" {
  prepare_managed_with_shims
  manifest="$(_attachment_hooks_release_manifest_sha256 "$PAYLOAD")"
  chmod 311 "$PREVIOUS"
  run attach_hooks_recreate_missing_dispatchers "$MANAGED" ".previous-hooks" "$PAYLOAD" "core-rules/githooks/pre-push" "$manifest" "$PROJECT"
  rc="$status"
  chmod 700 "$PREVIOUS"
  [ "$rc" -eq 3 ] || { echo "unreadable hook directory was accepted: $output"; false; }
  [[ "$output" == *"$PREVIOUS"* ]] || false
  [ -f "$MANAGED/pre-commit" ]
  [ -f "$MANAGED/commit-msg" ]
}

@test "missing previous directory remains empty for recreation and strict verification" {
  prepare_managed_with_shims
  manifest="$(_attachment_hooks_release_manifest_sha256 "$PAYLOAD")"
  rm -f "${PREVIOUS:?}/pre-commit" "${PREVIOUS:?}/commit-msg" "${PREVIOUS:?}/pre-push" "${PREVIOUS:?}/my-tool"
  rmdir "$PREVIOUS"
  run attach_hooks_recreate_missing_dispatchers "$MANAGED" ".previous-hooks" "$PAYLOAD" "core-rules/githooks/pre-push" "$manifest" "$PROJECT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ ! -e "$MANAGED/pre-commit" ]
  owner="$(< "$OWNER")"
  run _attachment_hooks_state_owned_matches_data "$HOME_FIX" "$owner"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "readable empty previous directory remains empty for recreation and strict verification" {
  prepare_managed_with_shims
  manifest="$(_attachment_hooks_release_manifest_sha256 "$PAYLOAD")"
  rm -f "${PREVIOUS:?}/pre-commit" "${PREVIOUS:?}/commit-msg" "${PREVIOUS:?}/pre-push" "${PREVIOUS:?}/my-tool"
  run attach_hooks_recreate_missing_dispatchers "$MANAGED" ".previous-hooks" "$PAYLOAD" "core-rules/githooks/pre-push" "$manifest" "$PROJECT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ ! -e "$MANAGED/pre-commit" ]
  owner="$(< "$OWNER")"
  run _attachment_hooks_state_owned_matches_data "$HOME_FIX" "$owner"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

# The fixtures are the verbatim generators extracted from the two distinct
# released shim bodies. They do not use the implementation under test.
write_released_shims() {
  local version="$1" name
  shift
  for name in "$@"; do
    [ -e "$PREVIOUS/$name" ] || printf '#!/bin/sh\nexit 0\n' > "$PREVIOUS/$name"
    chmod 700 "$PREVIOUS/$name"
    (
      . "$REPO_ROOT/scripts/tests/fixtures/released-hook-shims/$version-generator.sh"
      _attachment_hooks_passthrough_shim_body "$name"
    ) > "$MANAGED/$name" || return 1
    chmod 700 "$MANAGED/$name"
  done
}

@test "strict verification accepts every exact released shim and rejects modified bytes" {
  local version name owner
  prepare_managed_with_shims
  owner="$(< "$OWNER")"
  for version in v135 v142; do
    # The allowlist names are safe shell words and include every supported hook.
    # shellcheck disable=SC2046
    write_released_shims "$version" $(_attachment_hooks_passthrough_names)
    # A released commit-msg shim predates the commit-msg check: strict
    # verification wants the check, so it is legacy, never current.
    run _attachment_hooks_state_owned_matches_data "$HOME_FIX" "$owner"
    [ "$status" -eq 3 ] || { echo "$version released commit-msg accepted: $output"; false; }
    printf '%s\n' "$(_attachment_hooks_passthrough_shim_body commit-msg)" > "$MANAGED/commit-msg"
    run _attachment_hooks_state_owned_matches_data "$HOME_FIX" "$owner"
    [ "$status" -eq 0 ] || { echo "$version strict verification: $output"; false; }
  done
  printf '# modified\n' >> "$MANAGED/pre-commit"
  run _attachment_hooks_state_owned_matches_data "$HOME_FIX" "$owner"
  [ "$status" -eq 3 ] || { echo "modified shim accepted: $output"; false; }
  run attach_hooks_remove "$HOME_FIX" "$owner"
  [ "$status" -eq 3 ] || { echo "modified shim removed: $output"; false; }
  [ -f "$MANAGED/pre-commit" ]
}

@test "relink recreation upgrades all twelve husky 9 shims and refuses modifications" {
  local version name owner manifest body
  local husky_names="applypatch-msg commit-msg post-applypatch post-commit post-merge post-rewrite pre-applypatch pre-auto-gc pre-commit pre-merge-commit pre-rebase prepare-commit-msg"
  prepare_managed_with_shims
  owner="$(< "$OWNER")"
  manifest="$(_attachment_hooks_release_manifest_sha256 "$PAYLOAD")"
  for version in v135 v142; do
    # shellcheck disable=SC2086
    write_released_shims "$version" $husky_names
    # Only the released commit-msg shim fails strict verification (no check).
    run _attachment_hooks_state_owned_matches_data "$HOME_FIX" "$owner"
    [ "$status" -eq 3 ] || { echo "$output"; false; }
    run attach_hooks_recreate_missing_dispatchers "$MANAGED" ".previous-hooks" "$PAYLOAD" "core-rules/githooks/pre-push" "$manifest" "$PROJECT"
    [ "$status" -eq 0 ] || { echo "$version recreation: $output"; false; }
    for name in $husky_names; do
      body=$(_attachment_hooks_passthrough_shim_body "$name")
      _attachment_hooks_file_matches "$MANAGED/$name" "$body" 700 || { echo "$name was not upgraded"; false; }
    done
  done
  write_released_shims v142 pre-commit
  printf '# modified\n' >> "$MANAGED/pre-commit"
  run attach_hooks_recreate_missing_dispatchers "$MANAGED" ".previous-hooks" "$PAYLOAD" "core-rules/githooks/pre-push" "$manifest" "$PROJECT"
  [ "$status" -eq 3 ] || { echo "modified shim was upgraded: $output"; false; }
  grep -Fx '# modified' "$MANAGED/pre-commit"
}

@test "detach accepts exact shims from both released template families" {
  local version owner
  for version in v135 v142; do
    prepare_managed_with_shims
    owner="$(< "$OWNER")"
    write_released_shims "$version" pre-commit commit-msg
    run attach_hooks_remove "$HOME_FIX" "$owner"
    [ "$status" -eq 0 ] || { echo "$version detach: $output"; false; }
    [ ! -e "$MANAGED" ]
  done
}

@test "detach removes the shims with the managed dir" {
  prepare_managed_with_shims
  owner="$(cat "$OWNER")"
  [ -f "$MANAGED/pre-commit" ]
  [ -f "$MANAGED/commit-msg" ]
  attach_hooks_remove "$HOME_FIX" "$owner"
  [ ! -e "$MANAGED/pre-commit" ]
  [ ! -e "$MANAGED/commit-msg" ]
  [ ! -e "$MANAGED" ]
  # Detach stays drift-tolerant: a deleted previous dir does not block it.
  prepare_managed_with_shims
  owner="$(cat "$OWNER")"
  rm -rf "$PREVIOUS"
  attach_hooks_remove "$HOME_FIX" "$owner"
  [ ! -e "$MANAGED" ]
}

# Spec 074 T68: with no previous hooks path recorded, the default hooks dir
# (<common dir>/hooks) is the predecessor.
make_default_hooks() {
  printf '#!/bin/sh\nprintf ran > "%s"\n' "$ROOT/default-ran" > "$PROJECT/.git/hooks/pre-commit"
  chmod 755 "$PROJECT/.git/hooks/pre-commit"
}

# prepare_managed_with_shims for a null previous, laid out as a release before
# T68 left it: dispatchers and sidecars, no default hooks dir shim.
prepare_managed_without_default_shims() {
  prepare_managed_with_shims
  rm -f "$MANAGED/pre-commit" "$MANAGED/commit-msg"
  git -C "$PROJECT" config --local --unset-all core.hooksPath
  rm -rf "$PREVIOUS"
  printf '\n' > "$MANAGED/previous-hooks-path"
  git -C "$PROJECT" config --local core.hooksPath "$MANAGED"
  jq '.git_hooks.previous_hooks_path = null' "$OWNER" > "$ROOT/owner.tmp" && mv "$ROOT/owner.tmp" "$OWNER"
  make_default_hooks
}

@test "with no previous, the default hooks dir supplies the names: regular executables only, shared by every worktree" {
  local linked="$ROOT/linked" outside="$ROOT/outside"
  make_default_hooks
  printf '#!/bin/sh\nexit 0\n' > "$outside"
  chmod 755 "$outside" "$PROJECT/.git/hooks/pre-commit.sample"
  ln -s "$outside" "$PROJECT/.git/hooks/post-commit"
  printf '#!/bin/sh\nexit 0\n' > "$PROJECT/.git/hooks/commit-msg"
  chmod 644 "$PROJECT/.git/hooks/commit-msg"
  printf '#!/bin/sh\nexit 0\n' > "$PROJECT/.git/hooks/my-tool"
  chmod 755 "$PROJECT/.git/hooks/my-tool"
  [ "$(_attachment_hooks_expected_prior_names "$PROJECT" "")" = pre-commit ]
  [ "$(_attachment_hooks_expected_passthrough_names "$PROJECT" "")" = "$(printf 'commit-msg\npre-commit')" ]
  git -C "$PROJECT" commit -q --allow-empty -m initial
  git -C "$PROJECT" worktree add -q "$linked"
  [ "$(_attachment_hooks_expected_prior_names "$linked" "")" = pre-commit ]
  # A symlinked hooks dir is never followed.
  mv "$PROJECT/.git/hooks" "$ROOT/real-hooks"
  ln -s "$ROOT/real-hooks" "$PROJECT/.git/hooks"
  [ -z "$(_attachment_hooks_expected_prior_names "$PROJECT" "")" ]
  [ "$(_attachment_hooks_expected_passthrough_names "$PROJECT" "")" = commit-msg ]
  # Outside a repository there is no default hooks dir to read.
  run _attachment_hooks_expected_passthrough_names "$ROOT/home" ""
  [ "$status" -ne 0 ]
}

@test "the default shim runs the common dir's hook, never a symlink, and exits 0 when it is gone" {
  make_default_hooks
  mkdir -p "$MANAGED"
  printf '%s\n' "$(_attachment_hooks_default_passthrough_shim_body pre-commit)" > "$MANAGED/pre-commit"
  chmod 700 "$MANAGED/pre-commit"
  ( cd "$PROJECT" && "$MANAGED/pre-commit" )
  [ "$(cat "$ROOT/default-ran")" = ran ]
  rm "$ROOT/default-ran"
  mv "$PROJECT/.git/hooks/pre-commit" "$ROOT/aside"
  ln -s "$ROOT/aside" "$PROJECT/.git/hooks/pre-commit"
  ( cd "$PROJECT" && "$MANAGED/pre-commit" )
  [ ! -e "$ROOT/default-ran" ]
  rm "$PROJECT/.git/hooks/pre-commit"
  ( cd "$PROJECT" && "$MANAGED/pre-commit" )
  [ ! -e "$ROOT/default-ran" ]
  # The recorded shim reads only previous-hooks-path; empty, it runs nothing.
  printf '\n' > "$MANAGED/previous-hooks-path"
  cp "$ROOT/aside" "$PROJECT/.git/hooks/pre-commit"
  printf '%s\n' "$(_attachment_hooks_passthrough_shim_body pre-commit)" > "$MANAGED/pre-commit"
  ( cd "$PROJECT" && "$MANAGED/pre-commit" )
  [ ! -e "$ROOT/default-ran" ]
}

@test "with no previous, strict verification wants the default shims a payload's library expects" {
  local old="$ROOT/old-payload"
  prepare_managed_without_default_shims
  owner="$(cat "$OWNER")"
  run _attachment_hooks_state_owned_matches_data "$HOME_FIX" "$owner"
  [ "$status" -eq 3 ]
  # A payload whose library lacks both capability markers predates default
  # shims and the commit-msg check: it expects none, and refuses one.
  mkdir -p "$old/scripts/lib"
  grep -vFx -e '# trellis-capability: default-hooks-dir-shims' -e '# trellis-capability: commit-msg-check' \
    "$REPO_ROOT/scripts/lib/attachment.sh" > "$old/scripts/lib/attachment.sh"
  _attachment_hooks_verify_passthrough_shims "$MANAGED" "$PROJECT" "" "$old"
  [ -z "$(_attachment_hooks_expected_passthrough_names "$PROJECT" "" "$old")" ]
  cp "$REPO_ROOT/scripts/lib/attachment.sh" "$old/scripts/lib/attachment.sh"
  [ "$(_attachment_hooks_expected_passthrough_names "$PROJECT" "" "$old")" = "$(printf 'commit-msg\npre-commit')" ]
  printf '%s\n' "$(_attachment_hooks_default_passthrough_shim_body commit-msg)" > "$MANAGED/commit-msg"
  chmod 700 "$MANAGED/commit-msg"
  # A recorded predecessor's shim never stands in for the default one.
  printf '%s\n' "$(_attachment_hooks_passthrough_shim_body pre-commit)" > "$MANAGED/pre-commit"
  chmod 700 "$MANAGED/pre-commit"
  run _attachment_hooks_state_owned_matches_data "$HOME_FIX" "$owner"
  [ "$status" -eq 3 ]
  # Detach's content check accepts either generated body, nothing else.
  _attachment_hooks_present_shims_match "$MANAGED"
  printf '%s\n' "$(_attachment_hooks_default_passthrough_shim_body pre-commit)" > "$MANAGED/pre-commit"
  _attachment_hooks_state_owned_matches_data "$HOME_FIX" "$owner"
  _attachment_hooks_present_shims_match "$MANAGED"
  grep -vFx -e '# trellis-capability: default-hooks-dir-shims' -e '# trellis-capability: commit-msg-check' \
    "$REPO_ROOT/scripts/lib/attachment.sh" > "$old/scripts/lib/attachment.sh"
  run _attachment_hooks_verify_passthrough_shims "$MANAGED" "$PROJECT" "" "$old"
  [ "$status" -eq 3 ]
  printf '#!/bin/sh\nexit 1\n' > "$MANAGED/pre-commit"
  run _attachment_hooks_present_shims_match "$MANAGED"
  [ "$status" -eq 3 ]
}

# Owner order (1.7.0): no AI attribution in any attached project's commits.
# The commit-msg shim runs core-rules/githooks/commit-msg first, then chains
# to the prior commit-msg, so husky or project hooks keep running.
commit_msg_file() {
  printf '%s\n' "$@" > "$ROOT/msg"
  printf '%s\n' "$ROOT/msg"
}

@test "the commit-msg shim runs the Trellis check before the prior commit-msg" {
  local msg
  make_previous_hooks
  mkdir -p "$MANAGED"
  printf '%s\n' ".previous-hooks" > "$MANAGED/previous-hooks-path"
  printf '%s\n' "$(_attachment_hooks_passthrough_shim_body commit-msg)" > "$MANAGED/commit-msg"
  chmod 700 "$MANAGED/commit-msg"
  msg="$(commit_msg_file 'fix: thing' '' 'Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>')"
  run bash -c 'cd "$1" && "$2" "$3"' _ "$PROJECT" "$MANAGED/commit-msg" "$msg"
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"[commit-msg] AI attribution found"* ]] || { echo "$output"; false; }
  [[ "$output" != *COMMIT_MSG_RAN* ]] || { echo "prior hook ran after a refusal: $output"; false; }
  msg="$(commit_msg_file 'not conventional')"
  run bash -c 'cd "$1" && "$2" "$3"' _ "$PROJECT" "$MANAGED/commit-msg" "$msg"
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"not a conventional commit"* ]] || { echo "$output"; false; }
  msg="$(commit_msg_file 'fix: thing' '' 'Co-authored-by: Alice <alice@example.invalid>')"
  run bash -c 'cd "$1" && "$2" "$3"' _ "$PROJECT" "$MANAGED/commit-msg" "$msg"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$output" = COMMIT_MSG_RAN ] || { echo "prior hook did not run: $output"; false; }
  # A failing prior hook still blocks, with its own status.
  printf '#!/bin/sh\nexit 4\n' > "$PREVIOUS/commit-msg"
  run bash -c 'cd "$1" && "$2" "$3"' _ "$PROJECT" "$MANAGED/commit-msg" "$msg"
  [ "$status" -eq 4 ] || { echo "$output"; false; }
  # Control: the pre-check (plain) shim lets the same attribution through.
  printf '#!/bin/sh\nexit 0\n' > "$PREVIOUS/commit-msg"
  printf '%s\n' "$(_attachment_hooks_passthrough_shim_body commit-msg plain)" > "$MANAGED/commit-msg"
  msg="$(commit_msg_file 'fix: thing' '' 'Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>')"
  run bash -c 'cd "$1" && "$2" "$3"' _ "$PROJECT" "$MANAGED/commit-msg" "$msg"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "the default commit-msg shim checks with no prior hook at all" {
  local msg
  mkdir -p "$MANAGED"
  printf '%s\n' "$(_attachment_hooks_default_passthrough_shim_body commit-msg)" > "$MANAGED/commit-msg"
  chmod 700 "$MANAGED/commit-msg"
  [ ! -e "$PROJECT/.git/hooks/commit-msg" ]
  msg="$(commit_msg_file 'feat: x' '' 'Generated with Claude Code')"
  run bash -c 'cd "$1" && "$2" "$3"' _ "$PROJECT" "$MANAGED/commit-msg" "$msg"
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  msg="$(commit_msg_file 'feat: x')"
  run bash -c 'cd "$1" && "$2" "$3"' _ "$PROJECT" "$MANAGED/commit-msg" "$msg"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "a pre-check commit-msg shim fails strict verification and attach recreation replaces it" {
  local owner manifest old="$ROOT/old-payload" plain
  prepare_managed_with_shims
  owner="$(< "$OWNER")"
  manifest="$(_attachment_hooks_release_manifest_sha256 "$PAYLOAD")"
  run _attachment_hooks_state_owned_matches_data "$HOME_FIX" "$owner"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  plain="$(_attachment_hooks_passthrough_shim_body commit-msg plain)"
  for variant in recorded released; do
    if [ "$variant" = recorded ]; then
      printf '%s\n' "$plain" > "$MANAGED/commit-msg"
    else
      (
        . "$REPO_ROOT/scripts/tests/fixtures/released-hook-shims/v142-generator.sh"
        _attachment_hooks_passthrough_shim_body commit-msg
      ) > "$MANAGED/commit-msg"
    fi
    chmod 700 "$MANAGED/commit-msg"
    run _attachment_hooks_state_owned_matches_data "$HOME_FIX" "$owner"
    [ "$status" -eq 3 ] || { echo "$variant: pre-check shim accepted: $output"; false; }
    # Detach's content check still accepts it, so detach never strands it.
    _attachment_hooks_present_shims_match "$MANAGED"
    run attach_hooks_recreate_missing_dispatchers "$MANAGED" ".previous-hooks" "$PAYLOAD" "core-rules/githooks/pre-push" "$manifest" "$PROJECT"
    [ "$status" -eq 0 ] || { echo "$variant recreation: $output"; false; }
    _attachment_hooks_file_matches "$MANAGED/commit-msg" "$(_attachment_hooks_passthrough_shim_body commit-msg)" 700
    _attachment_hooks_state_owned_matches_data "$HOME_FIX" "$owner"
  done
  # A modified commit-msg shim is foreign: recreation refuses it.
  printf '# modified\n' >> "$MANAGED/commit-msg"
  run attach_hooks_recreate_missing_dispatchers "$MANAGED" ".previous-hooks" "$PAYLOAD" "core-rules/githooks/pre-push" "$manifest" "$PROJECT"
  [ "$status" -eq "$TRELLIS_EX_CONFLICT" ] || { echo "$output"; false; }
  # A payload from before the check expects the plain shim, never the check.
  mkdir -p "$old/scripts/lib"
  grep -vFx '# trellis-capability: commit-msg-check' "$REPO_ROOT/scripts/lib/attachment.sh" > "$old/scripts/lib/attachment.sh"
  printf '%s\n' "$plain" > "$MANAGED/commit-msg"
  _attachment_hooks_verify_passthrough_shims "$MANAGED" "$PROJECT" ".previous-hooks" "$old"
  [ "$(_attachment_hooks_shim_body_for commit-msg .previous-hooks "$old")" = "$plain" ]
  printf '%s\n' "$(_attachment_hooks_passthrough_shim_body commit-msg)" > "$MANAGED/commit-msg"
  run _attachment_hooks_verify_passthrough_shims "$MANAGED" "$PROJECT" ".previous-hooks" "$old"
  [ "$status" -eq 3 ]
}

@test "the commit-msg check the shim embeds is core-rules/githooks/commit-msg byte for byte" {
  local embedded canonical
  embedded="$(_attachment_hooks_commit_msg_check_function | sed '1d;$d')"
  canonical="$(sed '1d' "$REPO_ROOT/core-rules/githooks/commit-msg")"
  [ "$embedded" = "$canonical" ] || { diff <(printf '%s\n' "$canonical") <(printf '%s\n' "$embedded"); false; }
  [ "$(_attachment_hooks_commit_msg_check_function | sed -n '1p;$p')" = "$(printf 'trellis_commit_msg_check() (\n)')" ]
  _attachment_hooks_passthrough_shim_body commit-msg | grep -Fxq 'trellis_commit_msg_check "$@"'
  _attachment_hooks_default_passthrough_shim_body commit-msg | grep -Fxq 'trellis_commit_msg_check "$@"'
  ! _attachment_hooks_passthrough_shim_body pre-commit | grep -Fq trellis_commit_msg_check
}

# L2 (u170-final review): the legacy commit-msg shim is replaced by one rename
# swap. A replacement that fails part way leaves the legacy hook in place,
# never a managed dir without commit-msg.
@test "a failed legacy commit-msg replacement never leaves the hook missing" {
  local owner manifest plain
  prepare_managed_with_shims
  owner="$(< "$OWNER")"
  manifest="$(_attachment_hooks_release_manifest_sha256 "$PAYLOAD")"
  plain="$(_attachment_hooks_passthrough_shim_body commit-msg plain)"
  printf '%s\n' "$plain" > "$MANAGED/commit-msg"
  chmod 700 "$MANAGED/commit-msg"
  release_store_rename_swap() { return 75; }
  attach_hooks_write_file() { return 75; }
  run attach_hooks_recreate_missing_dispatchers "$MANAGED" ".previous-hooks" "$PAYLOAD" "core-rules/githooks/pre-push" "$manifest" "$PROJECT"
  [ "$status" -ne 0 ] || { echo "$output"; false; }
  _attachment_hooks_file_matches "$MANAGED/commit-msg" "$plain" 700
  [ -z "$(find "$MANAGED" -name '.trellis-shim-upgrade.*')" ]
  unset -f release_store_rename_swap attach_hooks_write_file
  source "$REPO_ROOT/scripts/attach-project.sh"
  set +u
  run attach_hooks_recreate_missing_dispatchers "$MANAGED" ".previous-hooks" "$PAYLOAD" "core-rules/githooks/pre-push" "$manifest" "$PROJECT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  _attachment_hooks_file_matches "$MANAGED/commit-msg" "$(_attachment_hooks_passthrough_shim_body commit-msg)" 700
  _attachment_hooks_state_owned_matches_data "$HOME_FIX" "$owner"
}

@test "cross-release commit-msg check shim delegates to target payload and passes non-strict detach" {
  local other_payload other_recorded other_default current_recorded
  prepare_managed_with_shims
  other_payload="$HOME_FIX/prev-release/payload"
  mkdir -p "$other_payload/scripts/lib"
  sed 's/warning: header is/header is/' "$REPO_ROOT/scripts/lib/attachment.sh" > "$other_payload/scripts/lib/attachment.sh"
  chmod 644 "$other_payload/scripts/lib/attachment.sh"
  other_recorded="$(_attachment_hooks_shim_body_for commit-msg .previous-hooks "$other_payload")"
  other_default="$(_attachment_hooks_shim_body_for commit-msg "" "$other_payload")"
  current_recorded="$(_attachment_hooks_passthrough_shim_body commit-msg)"
  [ "$other_recorded" != "$current_recorded" ]
  printf '%s\n' "$other_recorded" | grep -Fq 'header is'
  printf '%s\n' "$other_default" | grep -Fq 'trellis-managed-passthrough-default: commit-msg'

  # Strict verification against other_payload accepts its commit-msg check shim and rejects the current release's.
  printf '%s\n' "$other_recorded" > "$MANAGED/commit-msg"
  chmod 700 "$MANAGED/commit-msg"
  _attachment_hooks_verify_passthrough_shims "$MANAGED" "$PROJECT" ".previous-hooks" "$other_payload"
  _attachment_hooks_present_shims_match "$MANAGED" "$other_payload"
  printf '%s\n' "$current_recorded" > "$MANAGED/commit-msg"
  chmod 700 "$MANAGED/commit-msg"
  run _attachment_hooks_verify_passthrough_shims "$MANAGED" "$PROJECT" ".previous-hooks" "$other_payload"
  [ "$status" -eq 3 ]
}
