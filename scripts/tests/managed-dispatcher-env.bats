#!/usr/bin/env bats

REPO_ROOT="$(CDPATH= cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"

setup() {
  ROOT="$(mktemp -d "${TMPDIR:-/tmp}/managed-dispatcher-env.XXXXXX")"
  ROOT="$(CDPATH= cd "$ROOT" && pwd -P)"
  PAYLOAD="$ROOT/payload"
  # The bounded generator only renders for an existing canonical payload
  # directory; an empty one is a provisional payload with no bundled generator.
  mkdir "$PAYLOAD"
  MANIFEST="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  # shellcheck disable=SC1090
  source "$REPO_ROOT/scripts/lib/attachment.sh"
  CONTROL_TOOLCHAIN="$(_attachment_toolchain_path_resolve /usr/bin:/bin:/usr/sbin:/sbin 2>/dev/null)"
  CONTROL_PAIR="$(_attachment_toolchain_path_resolve /usr/bin:/bin 2>/dev/null)"
  DISPATCHER_TEXT="$(_attachment_hooks_dispatcher_common_body "$PAYLOAD" "core-rules/githooks/pre-push" "$MANIFEST")"
  PRE_PUSH_TEXT="$(_attachment_hooks_pre_push_dispatcher_body "$PAYLOAD" "core-rules/githooks/pre-push" "$MANIFEST")"
  BODY="$(printf '%s\n' "$DISPATCHER_TEXT" | /usr/bin/awk 'seen{print} /^# trellis-managed-dispatcher-body$/ {seen=1}')"
}

prepare_managed_home() {
  # Place the fake dispatcher so the derived managed_home equals our temp.
  # BODY does: managed_dir=$(dirname "$managed_dispatcher") ; managed_home=$(cd "$managed_dir/../../.." && pwd -P)
  # So for managed_home == $ROOT/managed_home, dispatcher must be $ROOT/managed_home/state/git-hooks/<id>/pre-push
  local fake_managed_dir="$ROOT/managed_home/state/git-hooks/test-id"
  local fake_dispatcher="$fake_managed_dir/pre-push"
  mkdir -p "$fake_managed_dir"
  mkdir -p "$ROOT/managed_home"
  # The embedded command scratch allocator validates the Trellis home and its
  # state directory as private before it will allocate anything.
  chmod 700 "$ROOT/managed_home" "$ROOT/managed_home/state"
  : > "$fake_dispatcher"
  export TRELLIS_MANAGED_DISPATCHER="$fake_dispatcher"
  eval "$BODY"
  set +u
}

# Pre-push runs the payload's deferred attachment checks before the gate, and a
# payload without them refuses. These fixtures test the gate, so the checks are
# a stub that reports ok. Call it after every other tree addition: it replaces
# any recorded entry for the path, so the stub is what the manifest seals.
stub_attach_postjob() {
  local payload="$1" release_json="$2" path=scripts/lib/attach-postjob.sh oid
  mkdir -p "$payload/scripts/lib" || return 1
  printf '#!/bin/bash\nexit 0\n' > "$payload/$path" || return 1
  chmod 700 "$payload/$path" || return 1
  oid="$(git hash-object "$payload/$path")" || return 1
  jq --arg path "$path" --arg oid "$oid" \
    '.tree = ([.tree[] | select(.path != $path)] + [{path:$path,mode:"100755",oid:$oid}])' \
    "$release_json" > "$release_json.next" || return 1
  mv "$release_json.next" "$release_json"
}

prepare_actual_pre_push_fixture() {
  local managed_home="$ROOT/managed_home"
  local managed="$managed_home/state/git-hooks/test-id"
  local payload="$managed_home/releases/1.2.3/payload"
  local release="${payload%/payload}"
  local prior_hooks="$ROOT/prior-hooks"
  local prior_hook="$prior_hooks/pre-push"
  local caller_bin="$ROOT/caller-bin"
  local recorded_bin="$ROOT/recorded-bin"
  local carrier="$payload/core-rules/githooks/pre-push"
  local common checkout worktree owner carrier_oid manifest

  FIXTURE_DISPATCHER="$managed/pre-push"
  FIXTURE_PROJECT="$ROOT/project"
  FIXTURE_REFS="$ROOT/pre-push-refs"
  FIXTURE_BIN_DIR="$caller_bin"
  FIXTURE_HOME_DIR="$ROOT/caller-home"
  FIXTURE_TMP_DIR="$ROOT/caller-tmp"

  mkdir -p "$managed" "$payload/core-rules/githooks" "$prior_hooks" \
    "$caller_bin" "$recorded_bin" "$FIXTURE_PROJECT" "$FIXTURE_HOME_DIR" "$FIXTURE_TMP_DIR"
  git config --file "$FIXTURE_HOME_DIR/.gitconfig" user.email delegated@example.invalid
  git init -q "$FIXTURE_PROJECT"
  git -C "$FIXTURE_PROJECT" config --local core.hooksPath "$managed"
  common="$(git -C "$FIXTURE_PROJECT" rev-parse --git-common-dir)" || return 1
  case "$common" in /*) ;; *) common="$FIXTURE_PROJECT/$common" ;; esac
  common="$(CDPATH= cd "$common" && pwd -P)" || return 1
  checkout="$(_attachment_hash_text "$common")" || return 1
  worktree="$(_attachment_hash_text "$FIXTURE_PROJECT")" || return 1
  owner="$managed_home/state/attachments/$checkout/$worktree.json"
  mkdir -p "$(dirname "$owner")"
  chmod 700 \
    "$managed_home" \
    "$managed_home/state" \
    "$managed_home/state/git-hooks" \
    "$managed_home/releases" \
    "$release" \
    "$payload" \
    "$payload/core-rules" \
    "$payload/core-rules/githooks" \
    "$managed" \
    "$prior_hooks" \
    "$caller_bin" \
    "$recorded_bin"

  cat > "$caller_bin/trellis-fixture-prior-only-tool" <<'SH'
#!/bin/sh
exit 0
SH
  chmod 700 "$caller_bin/trellis-fixture-prior-only-tool"

  cat > "$prior_hook" <<EOF
#!/bin/bash
set -eu
command -v trellis-fixture-prior-only-tool >/dev/null || {
  printf 'PRIOR_TOOL_MISSING=trellis-fixture-prior-only-tool\n' >&2
  exit 1
}
trellis-fixture-prior-only-tool
expected_email='delegated@example.invalid'
actual_email="\$(git config --global user.email 2>/dev/null || true)"
if [ "\$actual_email" != "\$expected_email" ]; then
  printf 'PRIOR_GIT_CONFIG_MISSING=user.email=%s (actual=%s)\n' \
    "\$expected_email" "\${actual_email:-<unset>}" >&2
  exit 1
fi
[ "\$HOME" = "$FIXTURE_HOME_DIR" ] || exit 1
[ "\$TMPDIR" = "$FIXTURE_TMP_DIR" ] || exit 1
[ "\$TMP" = "$FIXTURE_TMP_DIR" ] || exit 1
[ "\$TEMP" = "$FIXTURE_TMP_DIR" ] || exit 1
printf 'PRIOR_CALLER_ENV=ok\n'
EOF
  chmod 700 "$prior_hook"

  cat > "$carrier" <<'SH'
#!/bin/bash
set -u
[ -z "${TRELLIS_FIXTURE_SENTINEL-}" ] || {
  printf 'managed carrier received caller sentinel\n' >&2
  exit 1
}
printf 'MANAGED_SENTINEL=absent\n'
SH
  chmod 700 "$carrier"
  carrier_oid="$(git hash-object "$carrier")"
  jq -n --arg oid "$carrier_oid" \
    '{schema_version:1,version:"1.2.3",tag:"v1.2.3",commit:"0000000000000000000000000000000000000000",remote:"fixture",tree:[{path:"core-rules/githooks/pre-push",mode:"100755",oid:$oid}]}' \
    > "$release/release.json"
  stub_attach_postjob "$payload" "$release/release.json" || return 1
  chmod 600 "$release/release.json"
  manifest="$(_attachment_hooks_release_manifest_sha256 "$payload")"

  printf '%s\n' \
    "$(_attachment_hooks_pre_push_dispatcher_body \
      "$payload" "core-rules/githooks/pre-push" "$manifest")" \
    > "$FIXTURE_DISPATCHER"
  printf '%s\n' "$prior_hooks" > "$managed/previous-hooks-path"
  printf '%s\n' "$payload" > "$managed/release-payload"
  printf '%s\n' 'core-rules/githooks/pre-push' > "$managed/pre-push-source"
  chmod 700 "$FIXTURE_DISPATCHER"
  chmod 600 \
    "$managed/previous-hooks-path" \
    "$managed/release-payload" \
    "$managed/pre-push-source"
  jq -n \
    --arg checkout "$checkout" --arg worktree "$worktree" \
    --arg root "$FIXTURE_PROJECT" --arg payload "$payload" \
    --arg managed "$managed" --arg prior "$prior_hooks" \
    --arg recorded "$recorded_bin" '
    {
      schema_version:1,
      status:"committed",
      fleet:"personal",
      project_id:"delegation-fixture",
      checkout_id:$checkout,
      worktree_id:$worktree,
      attachment_id:"00000000-0000-0000-0000-000000000002",
      project_root:$root,
      worktree_root:$root,
      release:"1.2.3",
      toolchain_path:[$recorded],
      artifacts:[{path:".trellis/runtime",kind:"symlink",target:$payload}],
      git_hooks:{
        enabled:true,
        managed_hooks_path:$managed,
        previous_hooks_path:$prior,
        pre_push_source:"core-rules/githooks/pre-push"
      }
    }' > "$owner"
  chmod 600 "$owner"
  _attachment_owner_json_valid "$owner" || return 1
  chmod 400 "$release/release.json"
  chmod 500 \
    "$carrier" \
    "$payload/scripts/lib/attach-postjob.sh" \
    "$payload/scripts/lib" \
    "$payload/scripts" \
    "$payload/core-rules/githooks" \
    "$payload/core-rules" \
    "$payload" \
    "$release"
  printf '%s\n' 'refs/heads/main deadbeef refs/heads/main abcdef' > "$FIXTURE_REFS"
}

# Post-checkout hash-checks every payload file its reconcile runs and refuses a
# release that lacks one. The fixture seed stays the reconcile; these copies
# only satisfy that check. The fixtures seal every payload file at mode 500, so
# each records as 100755.
add_executed_payload_files() {
  local payload="$1" release_json="$2" path oid entries='[]'
  while IFS= read -r path; do
    [ "$path" != scripts/seed-inheritance-symlinks.sh ] || continue
    mkdir -p "$payload/${path%/*}" || return 1
    cp "$REPO_ROOT/$path" "$payload/$path" || return 1
    oid="$(git hash-object "$payload/$path")" || return 1
    entries="$(jq -c --arg path "$path" --arg oid "$oid" '. + [{path:$path,mode:"100755",oid:$oid}]' <<<"$entries")" || return 1
  done < <(sed -n '/^  local -a paths=($/,/^  )$/p' "$REPO_ROOT/scripts/lib/attachment.sh" | sed '1d;$d;s/^ *//')
  jq --argjson more "$entries" '.tree += $more' "$release_json" > "$release_json.next" || return 1
  mv "$release_json.next" "$release_json"
}

prepare_path_stage_fixture() {
  local managed_home="$ROOT/path-managed-home"
  local release="$managed_home/releases/1.2.3"
  local payload="$release/payload"
  local common checkout worktree managed owner seed carrier seed_oid carrier_oid manifest

  PATH_STAGE_PROJECT="$ROOT/${1:-path-project}"
  PATH_RECORDED_A="$ROOT/recorded-a"
  PATH_RECORDED_B="$ROOT/recorded-b"
  PATH_CALLER_BIN="$ROOT/path-caller-bin"
  PATH_CALLER_HOME="$ROOT/path-caller-home"
  PATH_CALLER_TMP="$ROOT/path-caller-tmp"
  PATH_REFS="$ROOT/path-refs"
  PATH_CONTROL_RESULT="$PATH_STAGE_PROJECT/.control-path-result"

  mkdir -p "$PATH_STAGE_PROJECT" "$PATH_RECORDED_A" "$PATH_RECORDED_B" \
    "$PATH_CALLER_BIN" "$PATH_CALLER_HOME" "$PATH_CALLER_TMP" \
    "$payload/scripts" "$payload/core-rules/githooks"
  git init -q "$PATH_STAGE_PROJECT"
  common="$(git -C "$PATH_STAGE_PROJECT" rev-parse --git-common-dir)" || return 1
  case "$common" in /*) ;; *) common="$PATH_STAGE_PROJECT/$common" ;; esac
  common="$(CDPATH= cd "$common" && pwd -P)" || return 1
  checkout="$(_attachment_hash_text "$common")" || return 1
  worktree="$(_attachment_hash_text "$PATH_STAGE_PROJECT")" || return 1
  managed="$managed_home/state/git-hooks/$checkout"
  owner="$managed_home/state/attachments/$checkout/$worktree.json"
  git -C "$PATH_STAGE_PROJECT" config --local core.hooksPath "$managed"
  PATH_POST_DISPATCHER="$managed/post-checkout"
  PATH_PRE_DISPATCHER="$managed/pre-push"
  mkdir -p "$managed" "$(dirname "$owner")"
  chmod 700 "$managed_home" "$managed_home/state"

  cat > "$PATH_RECORDED_B/trellis-fixture-path-tool" <<'SH'
#!/bin/sh
printf 'RECORDED_TOOL\n'
SH
  cat > "$PATH_CALLER_BIN/trellis-fixture-path-tool" <<'SH'
#!/bin/sh
printf 'CALLER_SHIM\n'
SH
  chmod 700 \
    "$PATH_RECORDED_B/trellis-fixture-path-tool" \
    "$PATH_CALLER_BIN/trellis-fixture-path-tool"

  seed="$payload/scripts/seed-inheritance-symlinks.sh"
  cat > "$seed" <<'SH'
#!/bin/bash
set -u
target=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --target) target="$2"; shift 2 ;;
    *) shift ;;
  esac
done
[ -n "$target" ] || exit 2
{
  printf 'CONTROL_PATH=%s\n' "$PATH"
  if command -v trellis-fixture-path-tool >/dev/null 2>&1; then
    printf 'CONTROL_TOOL=visible:%s\n' "$(trellis-fixture-path-tool)"
  else
    printf 'CONTROL_TOOL=absent\n'
  fi
} > "$target/.control-path-result"
SH
  carrier="$payload/core-rules/githooks/pre-push"
  cat > "$carrier" <<'SH'
#!/bin/bash
set -u
printf 'GATE_PATH=%s\n' "$PATH"
printf 'GATE_TOOL_PATH=%s\n' "$(command -v trellis-fixture-path-tool)"
printf 'GATE_TOOL=%s\n' "$(trellis-fixture-path-tool)"
SH
  chmod 700 "$seed" "$carrier"
  seed_oid="$(git hash-object "$seed")" || return 1
  carrier_oid="$(git hash-object "$carrier")" || return 1
  jq -n --arg seed_oid "$seed_oid" --arg carrier_oid "$carrier_oid" '
    {
      schema_version:1,
      version:"1.2.3",
      tag:"v1.2.3",
      commit:"0000000000000000000000000000000000000000",
      remote:"fixture",
      tree:[
        {path:"core-rules/githooks/pre-push",mode:"100755",oid:$carrier_oid},
        {path:"scripts/seed-inheritance-symlinks.sh",mode:"100755",oid:$seed_oid}
      ]
    }' > "$release/release.json"
  add_executed_payload_files "$payload" "$release/release.json" || return 1
  stub_attach_postjob "$payload" "$release/release.json" || return 1
  chmod 600 "$release/release.json"
  manifest="$(_attachment_hooks_release_manifest_sha256 "$payload")" || return 1

  printf '%s\n' "$(_attachment_hooks_post_checkout_dispatcher_body "$payload" "$manifest")" \
    > "$PATH_POST_DISPATCHER"
  printf '%s\n' \
    "$(_attachment_hooks_pre_push_dispatcher_body \
      "$payload" "core-rules/githooks/pre-push" "$manifest")" \
    > "$PATH_PRE_DISPATCHER"
  printf '\n' > "$managed/previous-hooks-path"
  printf '%s\n' "$payload" > "$managed/release-payload"
  printf '%s\n' 'core-rules/githooks/pre-push' > "$managed/pre-push-source"
  chmod 700 "$PATH_POST_DISPATCHER" "$PATH_PRE_DISPATCHER"
  chmod 600 \
    "$managed/previous-hooks-path" \
    "$managed/release-payload" \
    "$managed/pre-push-source"

  jq -n \
    --arg checkout "$checkout" --arg worktree "$worktree" \
    --arg root "$PATH_STAGE_PROJECT" --arg payload "$payload" \
    --arg managed "$managed" \
    --arg recorded_a "$PATH_RECORDED_A" --arg recorded_b "$PATH_RECORDED_B" '
    {
      schema_version:1,
      status:"committed",
      fleet:"personal",
      project_id:"path-fixture",
      checkout_id:$checkout,
      worktree_id:$worktree,
      attachment_id:"00000000-0000-0000-0000-000000000001",
      project_root:$root,
      worktree_root:$root,
      release:"1.2.3",
      toolchain_path:[$recorded_a,$recorded_b],
      artifacts:[{path:".trellis/runtime",kind:"symlink",target:$payload}],
      git_hooks:{
        enabled:true,
        managed_hooks_path:$managed,
        previous_hooks_path:null,
        pre_push_source:"core-rules/githooks/pre-push"
      }
    }' > "$owner"
  chmod 600 "$owner"
  _attachment_owner_json_valid "$owner" || return 1
  jq -e \
    --arg recorded_a "$PATH_RECORDED_A" --arg recorded_b "$PATH_RECORDED_B" \
    '.toolchain_path == [$recorded_a,$recorded_b]' "$owner" >/dev/null || return 1

  chmod 400 "$release/release.json"
  find "$payload" -type f -exec chmod 500 {} \;
  find "$payload" -type d -exec chmod 500 {} \;
  chmod 500 "$release"
  printf '%s\n' 'refs/heads/main deadbeef refs/heads/main abcdef' > "$PATH_REFS"
}

teardown() {
  chmod -R u+w "$ROOT" 2>/dev/null || true
  rm -rf "$ROOT"
}

@test "generated pre-push delegates caller environment and keeps managed carrier hermetic" {
  prepare_actual_pre_push_fixture
  run env \
    "PATH=$FIXTURE_BIN_DIR:/usr/bin:/bin:/usr/sbin:/sbin" \
    "HOME=$FIXTURE_HOME_DIR" \
    "TMPDIR=$FIXTURE_TMP_DIR" \
    TRELLIS_FIXTURE_SENTINEL=caller-secret \
    /bin/bash -c 'cd "$1" && "$2" origin fixture < "$3"' \
    _ "$FIXTURE_PROJECT" "$FIXTURE_DISPATCHER" "$FIXTURE_REFS"
  if [ "$status" -ne 0 ]; then
    printf '%s\n' "$output"
  fi
  [ "$status" -eq 0 ]
  echo "$output" | grep -F "PRIOR_CALLER_ENV=ok" >/dev/null
  echo "$output" | grep -F "MANAGED_SENTINEL=absent" >/dev/null
}


@test "generated dispatcher exec env -i forwards TRELLIS_ALLOW_MAIN_PUSH and SECURITY_GATE_SKIP" {
  printf '%s\n' "$DISPATCHER_TEXT" | grep -F 'TRELLIS_ALLOW_MAIN_PUSH="${TRELLIS_ALLOW_MAIN_PUSH-}"' >/dev/null
  printf '%s\n' "$DISPATCHER_TEXT" | grep -F 'SECURITY_GATE_SKIP="${SECURITY_GATE_SKIP-}"' >/dev/null
  printf '%s\n' "$PRE_PUSH_TEXT" | grep -F 'TRELLIS_ALLOW_MAIN_PUSH="${TRELLIS_ALLOW_MAIN_PUSH-}"' >/dev/null
  printf '%s\n' "$PRE_PUSH_TEXT" | grep -F 'SECURITY_GATE_SKIP="${SECURITY_GATE_SKIP-}"' >/dev/null
  header="$(printf '%s\n' "$DISPATCHER_TEXT" | sed -n '1,/\/bin\/bash.*-c/p')"
  echo "$header" | grep -F "TRELLIS_ALLOW_MAIN_PUSH" >/dev/null
  echo "$header" | grep -F "SECURITY_GATE_SKIP" >/dev/null
}

@test "generated body exports allowlist but does not mark it readonly" {
  printf '%s\n' "$DISPATCHER_TEXT" | grep -F "export TRELLIS_ALLOW_MAIN_PUSH SECURITY_GATE_SKIP" >/dev/null
  readonly_line="$(printf '%s\n' "$DISPATCHER_TEXT" | grep '^readonly ' | head -n1)"
  echo "$readonly_line" | grep -v "TRELLIS_ALLOW_MAIN_PUSH" >/dev/null
  echo "$readonly_line" | grep -v "SECURITY_GATE_SKIP" >/dev/null
  echo "$readonly_line" | grep -F "PATH" >/dev/null
  echo "$readonly_line" | grep -F "HOME" >/dev/null
  echo "$readonly_line" | grep -F "GIT_CONFIG_NOSYSTEM" >/dev/null
}

@test "trellis_run_control_payload definition forwards allowlist" {
  printf '%s\n' "$DISPATCHER_TEXT" | grep -F 'TRELLIS_ALLOW_MAIN_PUSH="${TRELLIS_ALLOW_MAIN_PUSH-}"' >/dev/null
  printf '%s\n' "$DISPATCHER_TEXT" | grep -F 'SECURITY_GATE_SKIP="${SECURITY_GATE_SKIP-}"' >/dev/null
  printf '%s\n' "$DISPATCHER_TEXT" | grep -F 'TRELLIS_HOME="$managed_home"' >/dev/null
}

@test "trellis_run_prior_hook does not forward allowlist" {
  prior_block="$(printf '%s\n' "$DISPATCHER_TEXT" | sed -n '/trellis_run_prior_hook()/,/^}/p')"
  echo "$prior_block" | grep -F "env -i" >/dev/null
  if printf '%s\n' "$prior_block" | grep -q "TRELLIS_ALLOW_MAIN_PUSH"; then
    echo "prior hook unexpectedly forwards TRELLIS_ALLOW_MAIN_PUSH" >&2
    printf '%s\n' "$prior_block" >&2
    false
  fi
  if printf '%s\n' "$prior_block" | grep -q "SECURITY_GATE_SKIP"; then
    echo "prior hook unexpectedly forwards SECURITY_GATE_SKIP" >&2
    printf '%s\n' "$prior_block" >&2
    false
  fi
}

@test "TRELLIS_ALLOW_MAIN_PUSH=1 is visible inside trellis_run_control_payload child" {
  prepare_managed_home
  cat > "$ROOT/payload.sh" <<'SH'
#!/bin/bash
printf 'ALLOW=%s\n' "${TRELLIS_ALLOW_MAIN_PUSH-__UNSET__}"
printf 'SKIP=%s\n' "${SECURITY_GATE_SKIP-__UNSET__}"
printf 'HOME=%s\n' "$HOME"
SH
  chmod 755 "$ROOT/payload.sh"
  export TRELLIS_ALLOW_MAIN_PUSH=1
  export SECURITY_GATE_SKIP=1
  run trellis_run_control_payload "$ROOT/payload.sh"
  [ "$status" -eq 0 ]
  echo "$output" | grep -F "ALLOW=1" >/dev/null
  echo "$output" | grep -F "SKIP=1" >/dev/null
  echo "$output" | grep -F "HOME=/dev/null" >/dev/null
}

@test "unset allowlist does not inherit spurious value" {
  prepare_managed_home
  cat > "$ROOT/payload.sh" <<'SH'
#!/bin/bash
printf 'ALLOW=%s\n' "${TRELLIS_ALLOW_MAIN_PUSH-__UNSET__}"
printf 'SKIP=%s\n' "${SECURITY_GATE_SKIP-__UNSET__}"
SH
  chmod 755 "$ROOT/payload.sh"
  unset TRELLIS_ALLOW_MAIN_PUSH
  unset SECURITY_GATE_SKIP
  run trellis_run_control_payload "$ROOT/payload.sh"
  [ "$status" -eq 0 ]
  echo "$output" | grep -F "ALLOW=" >/dev/null
  if printf '%s\n' "$output" | grep -q "ALLOW=1"; then false; fi
  if printf '%s\n' "$output" | grep -q "SKIP=1"; then false; fi
  echo "$output" | grep -E "ALLOW=($|__UNSET__)" >/dev/null
  echo "$output" | grep -E "SKIP=($|__UNSET__)" >/dev/null
}

@test "hostile BASH_ENV and CONTEXT_POISON are still stripped" {
  prepare_managed_home
  cat > "$ROOT/payload.sh" <<'SH'
#!/bin/bash
printf 'BASH_ENV=%s\n' "${BASH_ENV-__UNSET__}"
printf 'CONTEXT_POISON=%s\n' "${CONTEXT_POISON-__UNSET__}"
SH
  chmod 755 "$ROOT/payload.sh"
  export BASH_ENV=/tmp/hostile
  export CONTEXT_POISON=evil
  export TRELLIS_ALLOW_MAIN_PUSH=1
  run trellis_run_control_payload "$ROOT/payload.sh"
  [ "$status" -eq 0 ]
  echo "$output" | grep -F "BASH_ENV=__UNSET__" >/dev/null
  echo "$output" | grep -F "CONTEXT_POISON=__UNSET__" >/dev/null
}

@test "HOME inside child remains /dev/null" {
  cat > "$ROOT/payload.sh" <<'SH'
#!/bin/bash
printf 'HOME=%s\n' "$HOME"
SH
  chmod 755 "$ROOT/payload.sh"
  # Parent HOME is hostile, but child must still be /dev/null. Use a fresh bash so we can set HOME
  # before the hermetic eval makes it readonly.
  run bash -c '
    REPO_ROOT="'"$REPO_ROOT"'"
    ROOT="'"$ROOT"'"
    PAYLOAD="$ROOT/payload"
    MANIFEST="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    source "$REPO_ROOT/scripts/lib/attachment.sh"
    DISPATCHER_TEXT="$(_attachment_hooks_dispatcher_common_body "$PAYLOAD" "core-rules/githooks/pre-push" "$MANIFEST")"
    BODY="$(printf "%s\n" "$DISPATCHER_TEXT" | /usr/bin/awk "seen{print} /^# trellis-managed-dispatcher-body$/ {seen=1}")"
    fake_managed_dir="$ROOT/managed_home/state/git-hooks/test-id"
    fake_dispatcher="$fake_managed_dir/pre-push"
    mkdir -p "$fake_managed_dir"
    chmod 700 "$ROOT/managed_home" "$ROOT/managed_home/state"
    : > "$fake_dispatcher"
    export TRELLIS_MANAGED_DISPATCHER="$fake_dispatcher"
    export HOME=/tmp/hostile
    export TRELLIS_ALLOW_MAIN_PUSH=1
    eval "$BODY"
    set +u
    managed_home="$ROOT/managed_home"
    trellis_run_control_payload "$ROOT/payload.sh"
  '
  [ "$status" -eq 0 ]
  echo "$output" | grep -F "HOME=/dev/null" >/dev/null
}

@test "outer dispatcher env -i forwards allowlist to inner body (integration)" {
  cat > "$ROOT/inner.sh" <<'SH'
#!/bin/bash
printf 'INNER_ALLOW=%s\n' "${TRELLIS_ALLOW_MAIN_PUSH-__UNSET__}"
printf 'INNER_SKIP=%s\n' "${SECURITY_GATE_SKIP-__UNSET__}"
printf 'INNER_HOME=%s\n' "$HOME"
SH
  chmod 755 "$ROOT/inner.sh"
  cat > "$ROOT/dispatcher_test.sh" <<EOS
#!/bin/sh
exec /usr/bin/env -i \\
  PATH=/usr/bin:/bin:/usr/sbin:/sbin \\
  HOME=/dev/null \\
  TMPDIR=/tmp \\
  TMP=/tmp \\
  TEMP=/tmp \\
  LC_ALL=C \\
  GIT_CONFIG_NOSYSTEM=1 \\
  GIT_CONFIG_GLOBAL=/dev/null \\
  TRELLIS_ALLOW_MAIN_PUSH=\${TRELLIS_ALLOW_MAIN_PUSH-} \\
  SECURITY_GATE_SKIP=\${SECURITY_GATE_SKIP-} \\
  /bin/bash --noprofile --norc -c 'printf "OUTER_ALLOW=%s\\n" "\${TRELLIS_ALLOW_MAIN_PUSH-__UNSET__}"; printf "OUTER_SKIP=%s\\n" "\${SECURITY_GATE_SKIP-__UNSET__}"; printf "OUTER_HOME=%s\\n" "\$HOME"; exec "\$1" "\$2"' test-inner "$ROOT/inner.sh"
EOS
  chmod 755 "$ROOT/dispatcher_test.sh"
  run env TRELLIS_ALLOW_MAIN_PUSH=1 SECURITY_GATE_SKIP=1 HOME=/tmp/hostile BASH_ENV=/tmp/evil "$ROOT/dispatcher_test.sh"
  [ "$status" -eq 0 ]
  echo "$output" | grep -F "OUTER_ALLOW=1" >/dev/null
  echo "$output" | grep -F "OUTER_SKIP=1" >/dev/null
  echo "$output" | grep -F "OUTER_HOME=/dev/null" >/dev/null
  echo "$output" | grep -F "INNER_ALLOW=1" >/dev/null
  echo "$output" | grep -F "INNER_SKIP=1" >/dev/null
  run env -u TRELLIS_ALLOW_MAIN_PUSH -u SECURITY_GATE_SKIP HOME=/tmp/hostile "$ROOT/dispatcher_test.sh"
  [ "$status" -eq 0 ]
  echo "$output" | grep -E "OUTER_ALLOW=($|__UNSET__)" >/dev/null
  echo "$output" | grep -E "INNER_ALLOW=($|__UNSET__)" >/dev/null
}

@test "dispatcher keeps hermeticity for undocumented vars via outer env -i" {
  cat > "$ROOT/payload_check.sh" <<'SH'
#!/bin/bash
printf 'BASH_ENV=%s\n' "${BASH_ENV-__UNSET__}"
printf 'EVIL=%s\n' "${EVIL-__UNSET__}"
printf 'PATH=%s\n' "$PATH"
SH
  chmod 755 "$ROOT/payload_check.sh"
  cat > "$ROOT/dispatcher_hermetic.sh" <<EOS
#!/bin/sh
exec /usr/bin/env -i \\
  PATH=/usr/bin:/bin:/usr/sbin:/sbin \\
  HOME=/dev/null \\
  TMPDIR=/tmp \\
  TMP=/tmp \\
  TEMP=/tmp \\
  LC_ALL=C \\
  GIT_CONFIG_NOSYSTEM=1 \\
  GIT_CONFIG_GLOBAL=/dev/null \\
  TRELLIS_ALLOW_MAIN_PUSH=\${TRELLIS_ALLOW_MAIN_PUSH-} \\
  SECURITY_GATE_SKIP=\${SECURITY_GATE_SKIP-} \\
  /bin/bash --noprofile --norc -c 'exec "\$1" "\$2"' hermetic "$ROOT/payload_check.sh"
EOS
  chmod 755 "$ROOT/dispatcher_hermetic.sh"
  run env BASH_ENV=/tmp/evil EVIL=1 TRELLIS_ALLOW_MAIN_PUSH=1 "$ROOT/dispatcher_hermetic.sh"
  [ "$status" -eq 0 ]
  echo "$output" | grep -F "BASH_ENV=__UNSET__" >/dev/null
  echo "$output" | grep -F "EVIL=__UNSET__" >/dev/null
  echo "$output" | grep -F "PATH=/usr/bin:/bin:/usr/sbin:/sbin" >/dev/null
}

@test "control-plane stage stays hermetic when caller and recorded PATH contain a shim" {
  prepare_path_stage_fixture
  run env \
    "PATH=$PATH_CALLER_BIN:/usr/bin:/bin:/usr/sbin:/sbin" \
    "HOME=$PATH_CALLER_HOME" \
    "TMPDIR=$PATH_CALLER_TMP" \
    /bin/bash -c 'cd "$1" && "$2" old new 1' \
    _ "$PATH_STAGE_PROJECT" "$PATH_POST_DISPATCHER"
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }
  [ -f "$PATH_CONTROL_RESULT" ] || { echo 'control result did not land'; false; }
  grep -Fx 'CONTROL_PATH=/usr/bin:/bin:/usr/sbin:/sbin' "$PATH_CONTROL_RESULT" >/dev/null
  grep -Fx 'CONTROL_TOOL=absent' "$PATH_CONTROL_RESULT" >/dev/null
  if grep -F 'RECORDED_TOOL' "$PATH_CONTROL_RESULT" >/dev/null; then
    cat "$PATH_CONTROL_RESULT"
    false
  fi
  if grep -F 'CALLER_SHIM' "$PATH_CONTROL_RESULT" >/dev/null; then
    cat "$PATH_CONTROL_RESULT"
    false
  fi
}

@test "gate stage uses the attachment owner recorded toolchain PATH" {
  prepare_path_stage_fixture
  run env \
    "PATH=$PATH_CALLER_BIN:/usr/bin:/bin:/usr/sbin:/sbin" \
    "HOME=$PATH_CALLER_HOME" \
    "TMPDIR=$PATH_CALLER_TMP" \
    /bin/bash -c 'cd "$1" && "$2" origin fixture < "$3"' \
    _ "$PATH_STAGE_PROJECT" "$PATH_PRE_DISPATCHER" "$PATH_REFS"
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }
  printf '%s\n' "$output" | grep -Fx "GATE_PATH=$PATH_RECORDED_A:$PATH_RECORDED_B" >/dev/null
  printf '%s\n' "$output" | grep -Fx \
    "GATE_TOOL_PATH=$PATH_RECORDED_B/trellis-fixture-path-tool" >/dev/null
  printf '%s\n' "$output" | grep -Fx 'GATE_TOOL=RECORDED_TOOL' >/dev/null
  if printf '%s\n' "$output" | grep -F 'CALLER_SHIM' >/dev/null; then
    printf '%s\n' "$output"
    false
  fi
}

@test "moved recorded PATH entry names toolchain moved and re-attach instead of 127" {
  prepare_path_stage_fixture
  mv "$PATH_RECORDED_A" "$PATH_RECORDED_A.moved"
  [ ! -e "$PATH_RECORDED_A" ] || { echo 'recorded PATH mutation did not land'; false; }
  [ -x "$PATH_RECORDED_B/trellis-fixture-path-tool" ] ||
    { echo 'positive-control recorded tool disappeared'; false; }
  run env \
    "PATH=$PATH_CALLER_BIN:/usr/bin:/bin:/usr/sbin:/sbin" \
    "HOME=$PATH_CALLER_HOME" \
    "TMPDIR=$PATH_CALLER_TMP" \
    /bin/bash -c 'cd "$1" && "$2" origin fixture < "$3"' \
    _ "$PATH_STAGE_PROJECT" "$PATH_PRE_DISPATCHER" "$PATH_REFS"
  [ "$status" -ne 0 ]
  [ "$status" -ne 127 ]
  printf '%s\n' "$output" | grep -F \
    "toolchain moved, re-attach: $PATH_RECORDED_A" >/dev/null
  if printf '%s\n' "$output" | grep -F 'command not found' >/dev/null; then
    printf '%s\n' "$output"
    false
  fi
}

# --- spec 055 R2.1/R2.2: one first line and remedy per gate failure ----------

path_stage_owner() {
  local common checkout worktree
  common="$(git -C "$PATH_STAGE_PROJECT" rev-parse --git-common-dir)" || return 1
  case "$common" in /*) ;; *) common="$PATH_STAGE_PROJECT/$common" ;; esac
  common="$(CDPATH= cd "$common" && pwd -P)" || return 1
  checkout="$(_attachment_hash_text "$common")" || return 1
  worktree="$(_attachment_hash_text "$PATH_STAGE_PROJECT")" || return 1
  printf '%s\n' "$ROOT/path-managed-home/state/attachments/$checkout/$worktree.json"
}

run_path_pre_push_from() {
  run env \
    "PATH=$PATH_CALLER_BIN:/usr/bin:/bin:/usr/sbin:/sbin" \
    "HOME=$PATH_CALLER_HOME" \
    "TMPDIR=$PATH_CALLER_TMP" \
    /bin/bash -c 'cd "$1" && "$2" origin fixture < "$3"' \
    _ "$1" "$PATH_PRE_DISPATCHER" "$PATH_REFS"
}

refute_toolchain_moved() {
  if printf '%s\n' "$output" | grep -F 'toolchain moved' >/dev/null; then
    printf '%s\n' "$output"
    false
  fi
}

gate_first_line() {
  printf '%s\n' "$output" | grep -m1 '^trellis gate: '
}

@test "gate: no git common dir says cannot identify the checkout and exits 1" {
  prepare_path_stage_fixture
  mkdir -p "$ROOT/not-a-repo"
  run_path_pre_push_from "$ROOT/not-a-repo"
  [ "$status" -eq 1 ] || { printf 'status=%s\n%s\n' "$status" "$output"; false; }
  [ "$(gate_first_line)" = "trellis gate: cannot identify the checkout: $ROOT/not-a-repo" ] ||
    { printf '%s\n' "$output"; false; }
  refute_toolchain_moved
}

@test "gate: unattached linked worktree says not attached and names worktree sync" {
  prepare_path_stage_fixture
  git -C "$PATH_STAGE_PROJECT" -c user.email=f@example.invalid -c user.name=F \
    commit -q --allow-empty -m base
  git -C "$PATH_STAGE_PROJECT" worktree add -q -b linked-wt "$ROOT/linked wt"
  linked="$(CDPATH= cd "$ROOT/linked wt" && pwd -P)"
  run_path_pre_push_from "$linked"
  [ "$status" -eq 1 ] || { printf 'status=%s\n%s\n' "$status" "$output"; false; }
  [ "$(gate_first_line)" = "trellis gate: not attached: $linked" ] || { printf '%s\n' "$output"; false; }
  printf '%s\n' "$output" | grep -Fx "trellis gate: Operator remedy (report it; never run it yourself): \`trellis worktree sync $(printf '%q' "$linked")\`" >/dev/null ||
    { printf '%s\n' "$output"; false; }
  if printf '%s\n' "$output" | grep -F "trellis attach $linked" >/dev/null; then
    printf '%s\n' "$output"; false
  fi
  refute_toolchain_moved
}

@test "gate: unattached main checkout says not attached and names trellis attach" {
  prepare_path_stage_fixture "path project"
  owner="$(path_stage_owner)"
  rm -f "$owner"
  run_path_pre_push_from "$PATH_STAGE_PROJECT"
  [ "$status" -eq 1 ] || { printf 'status=%s\n%s\n' "$status" "$output"; false; }
  [ "$(gate_first_line)" = "trellis gate: not attached: $PATH_STAGE_PROJECT" ] || { printf '%s\n' "$output"; false; }
  printf '%s\n' "$output" | grep -Fx "trellis gate: Operator remedy (report it; never run it yourself): \`trellis attach $(printf '%q' "$PATH_STAGE_PROJECT")\`" >/dev/null ||
    { printf '%s\n' "$output"; false; }
  if printf '%s\n' "$output" | grep -F 'worktree sync' >/dev/null; then
    printf '%s\n' "$output"; false
  fi
  refute_toolchain_moved
}

@test "gate: a symlinked record is reported unsafe" {
  prepare_path_stage_fixture
  owner="$(path_stage_owner)"
  mv "$owner" "$owner.real"
  ln -s "$owner.real" "$owner"
  run_path_pre_push_from "$PATH_STAGE_PROJECT"
  [ "$status" -eq 1 ] || { printf 'status=%s\n%s\n' "$status" "$output"; false; }
  [ "$(gate_first_line)" = "trellis gate: record unsafe (symlink): $owner" ] || { printf '%s\n' "$output"; false; }
  refute_toolchain_moved
}

@test "gate: a record whose mode is not 600 is reported unsafe" {
  prepare_path_stage_fixture
  owner="$(path_stage_owner)"
  chmod 644 "$owner"
  run_path_pre_push_from "$PATH_STAGE_PROJECT"
  [ "$status" -eq 1 ] || { printf 'status=%s\n%s\n' "$status" "$output"; false; }
  [ "$(gate_first_line)" = "trellis gate: record unsafe (mode 644, expected 600): $owner" ] ||
    { printf '%s\n' "$output"; false; }
  refute_toolchain_moved
}

@test "gate: a record that fails validation is reported invalid with re-attach" {
  prepare_path_stage_fixture
  owner="$(path_stage_owner)"
  jq '.schema_version = 2' "$owner" > "$owner.new"
  mv "$owner.new" "$owner"
  chmod 600 "$owner"
  run_path_pre_push_from "$PATH_STAGE_PROJECT"
  [ "$status" -eq 1 ] || { printf 'status=%s\n%s\n' "$status" "$output"; false; }
  [ "$(gate_first_line)" = "trellis gate: record invalid, re-attach: $owner" ] || { printf '%s\n' "$output"; false; }
  refute_toolchain_moved
}

@test "gate: a control-only recorded toolchain is refused with the refresh remedy" {
  prepare_path_stage_fixture "path project"
  owner="$(path_stage_owner)"
  # Duplicates still count: the comparison is over the deduplicated set.
  jq --argjson control "$CONTROL_TOOLCHAIN" '.toolchain_path = $control + [$control[1]]' "$owner" > "$owner.new"
  mv "$owner.new" "$owner"
  chmod 600 "$owner"
  run_path_pre_push_from "$PATH_STAGE_PROJECT"
  [ "$status" -eq 1 ] || { printf 'status=%s\n%s\n' "$status" "$output"; false; }
  [ "$(gate_first_line)" = "trellis gate: toolchain is the sanitized control PATH: $owner" ] ||
    { printf '%s\n' "$output"; false; }
  printf '%s\n' "$output" | grep -Fx \
    "trellis gate: Operator remedy (report it; never run it yourself): \`trellis attach --refresh-toolchain $(printf '%q' "$PATH_STAGE_PROJECT")\`" >/dev/null ||
    { printf '%s\n' "$output"; false; }
  printf '%s\n' "$output" | grep -F 'GATE_PATH=' >/dev/null && { printf '%s\n' "$output"; false; }
  refute_toolchain_moved
}

@test "gate: a toolchain with one real entry beside the control set still runs" {
  prepare_path_stage_fixture
  owner="$(path_stage_owner)"
  jq --arg b "$PATH_RECORDED_B" --argjson control "$CONTROL_PAIR" '.toolchain_path = [$b] + $control' "$owner" > "$owner.new"
  mv "$owner.new" "$owner"
  chmod 600 "$owner"
  run_path_pre_push_from "$PATH_STAGE_PROJECT"
  [ "$status" -eq 0 ] || { printf 'status=%s\n%s\n' "$status" "$output"; false; }
  printf '%s\n' "$output" | grep -Fx "GATE_PATH=$PATH_RECORDED_B:$(jq -r 'join(":")' <<< "$CONTROL_PAIR")" >/dev/null
}

@test "control-only predicate: canonical subset test over split, realpath'd, deduplicated entries" {
  ln -s /usr/bin "$ROOT/usr-bin-link"
  mkdir -p "$ROOT/real-bin"
  for value in \
    '/usr/bin:/bin:/usr/sbin:/sbin' '/bin:/usr/bin' '/usr/bin::/bin:' '/usr/bin/../bin' \
    "$ROOT/usr-bin-link" ':::' '   ' '' ' :/bin/:	' '/usr/bin:/usr/bin'; do
    trellis_toolchain_control_only "$value" || { printf 'expected control-only: [%s]\n' "$value"; false; }
  done
  for value in "$ROOT/real-bin" "/usr/bin:$ROOT/real-bin" 'bin' '/usr/bin:usr/bin' "$ROOT/missing:/usr/bin"; do
    if trellis_toolchain_control_only "$value"; then
      printf 'expected NOT control-only: [%s]\n' "$value"; false
    fi
  done
}

@test "generated dispatcher embeds the control-only predicate byte-exactly from the library" {
  printf '%s\n' "$DISPATCHER_TEXT" > "$ROOT/body.txt"
  extract_shell_function "$REPO_ROOT/scripts/lib/attachment.sh" trellis_toolchain_control_only > "$ROOT/pred.lib"
  extract_shell_function "$ROOT/body.txt" trellis_toolchain_control_only > "$ROOT/pred.body"
  [ -s "$ROOT/pred.lib" ] && [ -s "$ROOT/pred.body" ] || false
  diff -u "$ROOT/pred.lib" "$ROOT/pred.body"
}

# --- private command scratch -------------------------------------------------
#
# The managed dispatcher allocates its own mode-0700 scratch under
# <managed_home>/state/scratch and points TMPDIR/TMP/TEMP at it, using the
# allocator extracted verbatim from scripts/trellis-launcher.sh at generation
# time. These cases pin the extraction parity, the allocation locations, the
# refusal paths and the exit precedence.

extract_shell_function() {
  /usr/bin/awk -v open="$2() {" '
    $0 == open { opens++; depth = 1 }
    depth { print }
    depth && $0 == "}" { depth = 0; closes++ }
    END { if (opens != 1 || closes != 1 || depth) exit 1 }
  ' "$1"
}

# A payload-shaped copy of the running generator and its sibling launcher, so
# the preloaded-bundle generation context can be exercised without attaching.
prepare_fake_payload() {
  local root="$ROOT/$1"
  FAKE_PAYLOAD="$root/payload"
  mkdir -p "$FAKE_PAYLOAD/scripts/lib"
  cp "$REPO_ROOT/scripts/trellis-launcher.sh" "$FAKE_PAYLOAD/scripts/trellis-launcher.sh"
  cp "$REPO_ROOT/scripts/lib/attachment.sh" "$FAKE_PAYLOAD/scripts/lib/attachment.sh"
  cp "$REPO_ROOT/scripts/lib/trellis-home.sh" "$FAKE_PAYLOAD/scripts/lib/trellis-home.sh"
  cp "$REPO_ROOT/scripts/lib/release_stamp.py" "$FAKE_PAYLOAD/scripts/lib/release_stamp.py"
}

generate_in_preloaded_context() {
  env -i \
    PATH=/usr/bin:/bin:/usr/sbin:/sbin \
    HOME=/dev/null \
    LC_ALL=C \
    TRELLIS_LIBS_PRELOADED=1 \
    "TRELLIS_VERIFIED_PAYLOAD=$FAKE_PAYLOAD" \
    /bin/bash --noprofile --norc -c '
      set -u
      . "${1%/*}/trellis-home.sh" || exit 1
      . "$1" || exit 1
      "$2" "$3" core-rules/githooks/pre-push \
        aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
    ' preloaded-generation \
    "$FAKE_PAYLOAD/scripts/lib/attachment.sh" "$1" "$FAKE_PAYLOAD"
}

# A full pre-push/post-checkout fixture whose carrier, control payload and prior
# hook all report the environment they actually received.
prepare_scratch_fixture() {
  local carrier_body="${SCRATCH_CARRIER_BODY:-exit 0}" prior_exit="${SCRATCH_PRIOR_EXIT:-0}"
  local managed_home="$ROOT/scratch-managed-home"
  local release="$managed_home/releases/1.2.3"
  local payload="$release/payload"
  local prior_hooks="$ROOT/scratch-prior-hooks"
  local managed common checkout worktree owner carrier seed carrier_oid seed_oid manifest

  SCRATCH_MANAGED_HOME="$managed_home"
  SCRATCH_RELEASES="$managed_home/releases"
  SCRATCH_ROOT_DIR="$managed_home/state/scratch"
  SCRATCH_PROJECT="$ROOT/scratch-project"
  SCRATCH_REFS="$ROOT/scratch-refs"
  SCRATCH_CALLER_HOME="$ROOT/scratch-caller-home"
  SCRATCH_CALLER_TMP="$ROOT/scratch-caller-tmp"
  SCRATCH_WITNESS="$ROOT/scratch-witness"
  # A control-only toolchain is refused by the gate (spec 055 R2.1), so the
  # recorded toolchain carries one real directory beside the system set.
  SCRATCH_RECORDED_BIN="$ROOT/scratch-recorded-bin"

  mkdir -p "$SCRATCH_RECORDED_BIN" "$payload/core-rules/githooks" "$payload/scripts" "$prior_hooks" \
    "$SCRATCH_PROJECT" "$SCRATCH_CALLER_HOME" "$SCRATCH_CALLER_TMP" "$SCRATCH_WITNESS"
  git init -q "$SCRATCH_PROJECT"
  common="$(git -C "$SCRATCH_PROJECT" rev-parse --git-common-dir)" || return 1
  case "$common" in /*) ;; *) common="$SCRATCH_PROJECT/$common" ;; esac
  common="$(CDPATH= cd "$common" && pwd -P)" || return 1
  checkout="$(_attachment_hash_text "$common")" || return 1
  worktree="$(_attachment_hash_text "$SCRATCH_PROJECT")" || return 1
  managed="$managed_home/state/git-hooks/$checkout"
  owner="$managed_home/state/attachments/$checkout/$worktree.json"
  git -C "$SCRATCH_PROJECT" config --local core.hooksPath "$managed"
  SCRATCH_PRE_DISPATCHER="$managed/pre-push"
  SCRATCH_POST_DISPATCHER="$managed/post-checkout"
  mkdir -p "$managed" "$(dirname "$owner")"
  chmod 700 "$managed_home" "$managed_home/state"

  cat > "$prior_hooks/pre-push" <<PRIOR
#!/bin/bash
{
  printf 'PRIOR_TMPDIR=%s\n' "\${TMPDIR-__UNSET__}"
  printf 'PRIOR_TMP=%s\n' "\${TMP-__UNSET__}"
  printf 'PRIOR_TEMP=%s\n' "\${TEMP-__UNSET__}"
  printf 'PRIOR_HOME=%s\n' "\${HOME-__UNSET__}"
  printf 'PRIOR_PATH=%s\n' "\${PATH-__UNSET__}"
} > "$SCRATCH_WITNESS/prior.txt"
exit $prior_exit
PRIOR
  chmod 700 "$prior_hooks/pre-push"

  carrier="$payload/core-rules/githooks/pre-push"
  cat > "$carrier" <<CARRIER
#!/bin/bash
set -u
{
  printf 'CARRIER_TMPDIR=%s\n' "\${TMPDIR-__UNSET__}"
  printf 'CARRIER_TMP=%s\n' "\${TMP-__UNSET__}"
  printf 'CARRIER_TEMP=%s\n' "\${TEMP-__UNSET__}"
  allocation="\$(mktemp "\$TMPDIR/carrier.XXXXXX")" && printf 'CARRIER_ALLOCATION=%s\n' "\$allocation"
} > "$SCRATCH_WITNESS/carrier.txt"
$carrier_body
CARRIER
  seed="$payload/scripts/seed-inheritance-symlinks.sh"
  cat > "$seed" <<CONTROL
#!/bin/bash
set -u
{
  printf 'CONTROL_TMPDIR=%s\n' "\${TMPDIR-__UNSET__}"
  allocation="\$(mktemp "\$TMPDIR/control.XXXXXX")" && printf 'CONTROL_ALLOCATION=%s\n' "\$allocation"
} > "$SCRATCH_WITNESS/control.txt"
exit 0
CONTROL
  chmod 700 "$carrier" "$seed"
  carrier_oid="$(git hash-object "$carrier")" || return 1
  seed_oid="$(git hash-object "$seed")" || return 1
  jq -n --arg carrier_oid "$carrier_oid" --arg seed_oid "$seed_oid" '
    {
      schema_version:1, version:"1.2.3", tag:"v1.2.3",
      commit:"0000000000000000000000000000000000000000", remote:"fixture",
      tree:[
        {path:"core-rules/githooks/pre-push",mode:"100755",oid:$carrier_oid},
        {path:"scripts/seed-inheritance-symlinks.sh",mode:"100755",oid:$seed_oid}
      ]
    }' > "$release/release.json"
  add_executed_payload_files "$payload" "$release/release.json" || return 1
  stub_attach_postjob "$payload" "$release/release.json" || return 1
  chmod 600 "$release/release.json"
  manifest="$(_attachment_hooks_release_manifest_sha256 "$payload")" || return 1

  printf '%s\n' "$(_attachment_hooks_pre_push_dispatcher_body \
    "$payload" "core-rules/githooks/pre-push" "$manifest")" > "$SCRATCH_PRE_DISPATCHER"
  printf '%s\n' "$(_attachment_hooks_post_checkout_dispatcher_body \
    "$payload" "$manifest")" > "$SCRATCH_POST_DISPATCHER"
  printf '%s\n' "$prior_hooks" > "$managed/previous-hooks-path"
  printf '%s\n' "$payload" > "$managed/release-payload"
  printf '%s\n' 'core-rules/githooks/pre-push' > "$managed/pre-push-source"
  chmod 700 "$SCRATCH_PRE_DISPATCHER" "$SCRATCH_POST_DISPATCHER"
  chmod 600 "$managed/previous-hooks-path" "$managed/release-payload" "$managed/pre-push-source"

  jq -n \
    --arg checkout "$checkout" --arg worktree "$worktree" \
    --arg root "$SCRATCH_PROJECT" --arg payload "$payload" \
    --arg managed "$managed" --arg prior "$prior_hooks" \
    --arg recorded "$SCRATCH_RECORDED_BIN" --argjson control "$CONTROL_PAIR" '
    {
      schema_version:1, status:"committed", fleet:"personal",
      project_id:"scratch-fixture", checkout_id:$checkout, worktree_id:$worktree,
      attachment_id:"00000000-0000-0000-0000-000000000003",
      project_root:$root, worktree_root:$root, release:"1.2.3",
      toolchain_path:([$recorded] + $control),
      artifacts:[{path:".trellis/runtime",kind:"symlink",target:$payload}],
      git_hooks:{
        enabled:true, managed_hooks_path:$managed, previous_hooks_path:$prior,
        pre_push_source:"core-rules/githooks/pre-push"
      }
    }' > "$owner"
  chmod 600 "$owner"
  _attachment_owner_json_valid "$owner" || return 1
  chmod 400 "$release/release.json"
  find "$payload" -type f -exec chmod 500 {} \;
  find "$payload" -type d -exec chmod 500 {} \;
  chmod 500 "$release"
  printf '%s\n' 'refs/heads/main deadbeef refs/heads/main abcdef' > "$SCRATCH_REFS"
}

run_scratch_pre_push() {
  run env \
    "PATH=/usr/bin:/bin:/usr/sbin:/sbin" \
    "HOME=$SCRATCH_CALLER_HOME" \
    "TMPDIR=${1:-$SCRATCH_CALLER_TMP}" \
    "TMP=${1:-$SCRATCH_CALLER_TMP}" \
    "TEMP=${1:-$SCRATCH_CALLER_TMP}" \
    /bin/bash -c 'cd "$1" && "$2" origin fixture < "$3"' \
    _ "$SCRATCH_PROJECT" "$SCRATCH_PRE_DISPATCHER" "$SCRATCH_REFS"
}

# Noninteractive Bash cannot trap signals it inherited as ignored. A runner
# started with nohup may therefore suppress HUP before this fixture starts.
# Model that inheritance, then reset the dispositions in a non-shell process
# before execing the real dispatcher, so this test actually delivers signals.
run_scratch_pre_push_with_signal_defaults() {
  local python_bin reset
  python_bin="$(command -v python3)" || return 1
  case "$python_bin" in /*) ;; *) return 1 ;; esac
  reset='import os, signal, sys
if signal.getsignal(signal.SIGHUP) != signal.SIG_IGN:
    sys.exit("fixture did not inherit ignored HUP")
for sig in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
    signal.signal(sig, signal.SIG_DFL)
os.chdir(sys.argv[1])
fd = os.open(sys.argv[3], os.O_RDONLY)
os.dup2(fd, 0)
os.close(fd)
os.execv("/bin/bash", ["/bin/bash", sys.argv[2], "origin", "fixture"])'
  run env \
    "PATH=/usr/bin:/bin:/usr/sbin:/sbin" \
    "HOME=$SCRATCH_CALLER_HOME" \
    "TMPDIR=$SCRATCH_CALLER_TMP" "TMP=$SCRATCH_CALLER_TMP" "TEMP=$SCRATCH_CALLER_TMP" \
    /bin/bash -c 'trap "" HUP INT TERM; python="$1"; shift; exec "$python" -c "$@"' \
    _ "$python_bin" "$reset" "$SCRATCH_PROJECT" "$SCRATCH_PRE_DISPATCHER" "$SCRATCH_REFS"
}

# Extend and re-seal the existing private fixture, keeping code and manifest
# paired. No attach/sync/recover/adopt commands or user-global state are needed.
prepare_item8_carrier_fixture() {
  SCRATCH_CARRIER_BODY="$(<"$1")" prepare_scratch_fixture
  local release="$SCRATCH_RELEASES/1.2.3" payload="$SCRATCH_RELEASES/1.2.3/payload"
  local scripts=core-rules/skills/process-gate/scripts file oid manifest
  chmod -R u+w "$release"
  mkdir -p "$payload/$scripts/lib"
  # The carrier classifies refs only through the runner's diff-base.sh, as
  # a real release payload ships it; common.sh backs the hooksPath post-check.
  for file in run-all.sh lib/common.sh lib/diff-base.sh; do
    cp "$REPO_ROOT/$scripts/$file" "$payload/$scripts/$file"
    oid="$(git hash-object "$payload/$scripts/$file")"
    jq --arg path "$scripts/$file" --arg oid "$oid" '.tree += [{path:$path,mode:"100755",oid:$oid}]' \
      "$release/release.json" > "$release/release.json.tmp"
    mv "$release/release.json.tmp" "$release/release.json"
  done
  manifest="$(_attachment_hooks_release_manifest_sha256 "$payload")"
  printf '%s\n' "$(_attachment_hooks_pre_push_dispatcher_body "$payload" core-rules/githooks/pre-push "$manifest")" \
    > "$SCRATCH_PRE_DISPATCHER"
  chmod 400 "$release/release.json"
  find "$payload" -type f -exec chmod 500 {} \;
  find "$payload" -type d -exec chmod 500 {} \;
  chmod 500 "$release"
}

@test "T69 prior and carrier each receive the original push arguments and all refs" {
  SCRATCH_CARRIER_BODY='printf "CARRIER_ARGC=%s\nCARRIER_ARG1=%s\nCARRIER_ARG2=%s\n" "$#" "${1-}" "${2-}"
while IFS= read -r ref; do printf "CARRIER_REF=%s\n" "$ref"; done' prepare_scratch_fixture
  cat > "$ROOT/scratch-prior-hooks/pre-push" <<'PRIOR'
#!/bin/bash
printf 'PRIOR_ARGC=%s\nPRIOR_ARG1=%s\nPRIOR_ARG2=%s\n' "$#" "${1-}" "${2-}"
while IFS= read -r ref; do printf 'PRIOR_REF=%s\n' "$ref"; done
PRIOR
  printf '%s\n' 'refs/heads/one 111 refs/heads/one 222' \
    'refs/heads/two 333 refs/heads/two 444' > "$SCRATCH_REFS"
  run env "PATH=/usr/bin:/bin:/usr/sbin:/sbin" \
    "HOME=$SCRATCH_CALLER_HOME" "TMPDIR=$SCRATCH_CALLER_TMP" \
    "TMP=$SCRATCH_CALLER_TMP" "TEMP=$SCRATCH_CALLER_TMP" \
    /bin/bash -c 'cd "$1" && "$2" "$4" "$5" < "$3"' \
    _ "$SCRATCH_PROJECT" "$SCRATCH_PRE_DISPATCHER" "$SCRATCH_REFS" \
    'remote name' 'url with spaces'
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  local observed expected
  observed="$(printf '%s\n' "$output" | /usr/bin/awk '/^(PRIOR|CARRIER)_(ARGC|ARG1|ARG2|REF)=/')"
  expected="$(printf '%s\n' \
    'PRIOR_ARGC=2' 'PRIOR_ARG1=remote name' 'PRIOR_ARG2=url with spaces' \
    'PRIOR_REF=refs/heads/one 111 refs/heads/one 222' \
    'PRIOR_REF=refs/heads/two 333 refs/heads/two 444' \
    'CARRIER_ARGC=2' 'CARRIER_ARG1=remote name' 'CARRIER_ARG2=url with spaces' \
    'CARRIER_REF=refs/heads/one 111 refs/heads/one 222' \
    'CARRIER_REF=refs/heads/two 333 refs/heads/two 444')"
  [ "$observed" = "$expected" ] || { printf 'transport mismatch:\n%s\n' "$output"; false; }
}

@test "T69 invalid early carrier still runs prior but never executes carrier" {
  prepare_scratch_fixture
  local carrier="$SCRATCH_RELEASES/1.2.3/payload/core-rules/githooks/pre-push"
  chmod u+w "$carrier"
  printf '#!/bin/bash\nprintf tampered > %q\n' "$SCRATCH_WITNESS/tampered.txt" > "$carrier"
  run_scratch_pre_push
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"managed immutable release carrier is unavailable"* ]] || { echo "$output"; false; }
  [ -f "$SCRATCH_WITNESS/prior.txt" ] || { echo "predecessor did not run: $output"; false; }
  [ ! -e "$SCRATCH_WITNESS/tampered.txt" ] || { echo "tampered carrier ran"; false; }
}

@test "T69 predecessor tampering of non-carrier release content is refused before gate" {
  prepare_scratch_fixture
  run_scratch_pre_push
  [ "$status" -eq 0 ] || { echo "healthy control: $output"; false; }
  [ -f "$SCRATCH_WITNESS/carrier.txt" ] || { echo "healthy carrier did not run"; false; }
  mv "$SCRATCH_WITNESS/carrier.txt" "$SCRATCH_WITNESS/healthy-carrier.txt"
  local seed="$SCRATCH_RELEASES/1.2.3/payload/scripts/seed-inheritance-symlinks.sh"
  cat > "$ROOT/scratch-prior-hooks/pre-push" <<PRIOR
#!/bin/bash
chmod u+w "$seed"
printf '#!/bin/bash\\nexit 0\\n# modified by prior\\n' > "$seed"
printf 'PRIOR_CHANGED_RELEASE\\n'
PRIOR
  run_scratch_pre_push
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"PRIOR_CHANGED_RELEASE"* ]] || { echo "$output"; false; }
  [[ "$output" == *"managed immutable release carrier is unavailable"* ]] || { echo "$output"; false; }
  [ ! -e "$SCRATCH_WITNESS/carrier.txt" ] || { echo "carrier ran after release tamper"; false; }
}

@test "item8 r2: prior rewrite followed by blocked main prints carrier restore command" {
  local fixture_root="$ROOT" managed
  for twin in githooks husky; do
    ROOT="$fixture_root/$twin"
    mkdir -p "$ROOT"
    prepare_item8_carrier_fixture "$REPO_ROOT/core-rules/$twin/pre-push"
    managed="${SCRATCH_PRE_DISPATCHER%/pre-push}"
    printf '#!/bin/bash\ngit config core.hooksPath .husky/_\n' > "$ROOT/scratch-prior-hooks/pre-push"
    run_scratch_pre_push
    [ "$status" -eq 1 ] || { echo "$output"; false; }
    [[ "$output" == *"Direct push to refs/heads/main blocked"* ]] || false
    # Require the carrier's finding, not just the dispatcher's safety net.
    [[ "$output" == *"core.hooksPath: local path"* ]] || { echo "$output"; false; }
    [[ "$output" == *"restore with: $(printf 'git config --replace-all core.hooksPath %q' "$managed")"* ]] || false
    [ "$(git -C "$SCRATCH_PROJECT" config --get core.hooksPath)" = .husky/_ ]
  done
  ROOT="$fixture_root"
}

@test "item8 r2: dispatcher checks drift after prior and available or unavailable carrier" {
  prepare_scratch_fixture
  local managed="${SCRATCH_PRE_DISPATCHER%/pre-push}"
  printf '#!/bin/bash\ngit config core.hooksPath .husky/_\nexit 23\n' > "$ROOT/scratch-prior-hooks/pre-push"
  for carrier in available unavailable; do
    git -C "$SCRATCH_PROJECT" config core.hooksPath "$managed"
    if [ "$carrier" = unavailable ]; then
      printf 'invalid-source\n' > "$managed/pre-push-source"
    fi
    run_scratch_pre_push
    [ "$status" -eq 1 ] || { echo "$output"; false; }
    [[ "$output" == *"trellis pre-push: core.hooksPath"* ]] || false
    [[ "$output" == *"restore with: $(printf 'git config --replace-all core.hooksPath %q' "$managed")"* ]] || false
    [ "$(git -C "$SCRATCH_PROJECT" config --get core.hooksPath)" = .husky/_ ]
    if [ "$carrier" = unavailable ]; then
      [[ "$output" == *"managed immutable release carrier is unavailable"* ]] || false
    else
      [ -f "$SCRATCH_WITNESS/carrier.txt" ]
      rm "$SCRATCH_WITNESS/carrier.txt"
    fi
  done
}

@test "item8 r2b: dispatcher worktree remedy clears override and restores effective authority" {
  prepare_scratch_fixture
  local managed="${SCRATCH_PRE_DISPATCHER%/pre-push}" clear restore
  git -C "$SCRATCH_PROJECT" config extensions.worktreeConfig true
  git -C "$SCRATCH_PROJECT" config --worktree core.hooksPath .husky/_
  run_scratch_pre_push
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  clear="$(printf '%s\n' "$output" | awk '/clear worktree override with: / {sub(/^.*clear worktree override with: /, ""); print; exit}')"
  restore="$(printf '%s\n' "$output" | awk '/restore with: / {sub(/^.*restore with: /, ""); print; exit}')"
  [ "$clear" = 'git config --worktree --unset core.hooksPath' ] || { echo "$output"; false; }
  [ "$restore" = "$(printf 'git config --replace-all core.hooksPath %q' "$managed")" ]
  [ "$(git -C "$SCRATCH_PROJECT" config --get core.hooksPath)" = .husky/_ ]
  run bash -c 'cd "$1" && eval "$2" && eval "$3"' _ "$SCRATCH_PROJECT" "$clear" "$restore"
  [ "$status" -eq 0 ]
  run_scratch_pre_push
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(git -C "$SCRATCH_PROJECT" config --get core.hooksPath)" = "$managed" ]
}

@test "item8 r3: dispatcher duplicate-value remedy restores authority and passes" {
  prepare_scratch_fixture
  local managed="${SCRATCH_PRE_DISPATCHER%/pre-push}" restore
  for extra in "$managed" ''; do
    git -C "$SCRATCH_PROJECT" config --local --add core.hooksPath "$extra"
    run_scratch_pre_push
    [ "$status" -eq 1 ] || { echo "$output"; false; }
    restore="$(printf '%s\n' "$output" | awk '/restore with: / {sub(/^.*restore with: /, ""); print; exit}')"
    [ "$restore" = "$(printf 'git config --replace-all core.hooksPath %q' "$managed")" ]
    [ "$(git -C "$SCRATCH_PROJECT" config --local --get-all core.hooksPath | wc -l | tr -d ' ')" -eq 2 ]
    run bash -c 'cd "$1" && eval "$2"' _ "$SCRATCH_PROJECT" "$restore"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    run_scratch_pre_push
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ "$(git -C "$SCRATCH_PROJECT" config --local --get-all core.hooksPath | wc -l | tr -d ' ')" -eq 1 ]
    [ "$(git -C "$SCRATCH_PROJECT" config --get core.hooksPath)" = "$managed" ]
  done
}

@test "item8 r2b: HUP INT TERM dispatcher checks carrier drift and cleans scratch" {
  local fixture_root="$ROOT" managed expected
  for signal in HUP INT TERM; do
    ROOT="$fixture_root/$signal"
    mkdir -p "$ROOT"
    case "$signal" in HUP) expected=129 ;; INT) expected=130 ;; TERM) expected=143 ;; esac
    SCRATCH_CARRIER_BODY='git config core.hooksPath .husky/_
kill -'"$signal"' "$PPID"
exit 0' prepare_scratch_fixture
    managed="${SCRATCH_PRE_DISPATCHER%/pre-push}"
    run_scratch_pre_push_with_signal_defaults
    [ "$status" -eq "$expected" ] || { echo "signal=$signal status=$status"; echo "$output"; false; }
    [[ "$output" == *"restore with: $(printf 'git config --replace-all core.hooksPath %q' "$managed")"* ]] || false
    [ "$(git -C "$SCRATCH_PROJECT" config --get core.hooksPath)" = .husky/_ ]
    [ -z "$(find "$SCRATCH_ROOT_DIR" -mindepth 1 -print)" ]
  done
  ROOT="$fixture_root"
}

@test "item8 r2: dispatcher rejects shared drift hidden by matching worktree config" {
  prepare_scratch_fixture
  local managed="${SCRATCH_PRE_DISPATCHER%/pre-push}"
  git -C "$SCRATCH_PROJECT" config extensions.worktreeConfig true
  git -C "$SCRATCH_PROJECT" config --worktree core.hooksPath "$managed"
  git -C "$SCRATCH_PROJECT" config --local core.hooksPath .husky/_
  run_scratch_pre_push
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"restore with: $(printf 'git config --replace-all core.hooksPath %q' "$managed")"* ]] || false
  [ "$(git -C "$SCRATCH_PROJECT" config --get core.hooksPath)" = "$managed" ]
  [ "$(git -C "$SCRATCH_PROJECT" config --local --get core.hooksPath)" = .husky/_ ]
}

@test "item8 r2: prior husky hook runs with pnpm error guard and without HUSKY zero" {
  prepare_scratch_fixture
  local managed="${SCRATCH_PRE_DISPATCHER%/pre-push}"
  cat > "$ROOT/scratch-prior-hooks/pre-push" <<'PRIOR'
#!/bin/bash
# Model husky's skip check, then pnpm 11's stale-dependency handling.
[ "${HUSKY:-}" != 0 ] || exit 0
printf 'PRIOR_GUARDS=%s|%s|%s\n' "${HUSKY-__UNSET__}" "${pnpm_config_verify_deps_before_run-__UNSET__}" "${npm_config_verify_deps_before_run-__UNSET__}"
if [ "${pnpm_config_verify_deps_before_run:-}" = error ]; then
  printf 'prior pnpm: stale dependencies\n'
  exit 7
fi
git config core.hooksPath .husky/_
PRIOR
  HUSKY=0 run_scratch_pre_push
  [ "$status" -eq 7 ] || { echo "$output"; false; }
  [[ "$output" == *"PRIOR_GUARDS=__UNSET__|error|__UNSET__"* ]] || false
  [[ "$output" == *"prior pnpm: stale dependencies"* ]] || false
  [ "$(git -C "$SCRATCH_PROJECT" config --get core.hooksPath)" = "$managed" ]
}

@test "generated dispatcher embeds the launcher command scratch emitters byte-exactly" {
  printf '%s\n' "$DISPATCHER_TEXT" > "$ROOT/body.txt"
  for name in launcher_command_scratch_create_program launcher_command_scratch_remove_program; do
    extract_shell_function "$REPO_ROOT/scripts/trellis-launcher.sh" "$name" > "$ROOT/$name.launcher"
    extract_shell_function "$ROOT/body.txt" "$name" > "$ROOT/$name.body"
    [ -s "$ROOT/$name.launcher" ] || { echo "empty launcher extraction: $name"; false; }
    [ -s "$ROOT/$name.body" ] || { echo "empty dispatcher extraction: $name"; false; }
    diff -u "$ROOT/$name.launcher" "$ROOT/$name.body" || false
  done
  # The dispatcher must call them, not merely carry them.
  printf '%s\n' "$DISPATCHER_TEXT" | grep -F '$(launcher_command_scratch_create_program)' >/dev/null
  printf '%s\n' "$DISPATCHER_TEXT" | grep -F '$(launcher_command_scratch_remove_program)' >/dev/null
}

@test "generated bootstrap leaves temp variables absent until private scratch exists" {
  clean_bootstrap="$(printf '%s\n' "$DISPATCHER_TEXT" | sed -n '1,/^# trellis-command-scratch-begin$/p')"
  printf '%s\n' "$clean_bootstrap" | grep -Fx '# trellis-command-scratch-begin' >/dev/null
  if printf '%s\n' "$clean_bootstrap" | grep -E '^[[:space:]]*(TMPDIR|TMP|TEMP)=' >/dev/null; then
    echo 'generated clean bootstrap assigned a temp variable before private scratch allocation'
    printf '%s\n' "$clean_bootstrap"
    false
  fi
}

@test "generated verifier allocates only through readonly private TMPDIR" {
  readonly_count="$(printf '%s\n' "$BODY" | grep -Fxc 'readonly TMPDIR TMP TEMP' || true)"
  verifier_count="$(printf '%s\n' "$BODY" | grep -Fxc '  tmpdir="$(mktemp -d "$TMPDIR/verify.$version.XXXXXX")" || return 1' || true)"
  [ "$readonly_count" -eq 1 ] || { echo "readonly TMPDIR declaration count=$readonly_count"; false; }
  [ "$verifier_count" -eq 1 ] || { echo "private verifier template count=$verifier_count"; false; }
}

@test "generated pre-push refs allocate only through readonly private TMPDIR" {
  readonly_count="$(printf '%s\n' "$PRE_PUSH_TEXT" | grep -Fxc 'readonly TMPDIR TMP TEMP' || true)"
  refs_count="$(printf '%s\n' "$PRE_PUSH_TEXT" | grep -Fxc 'refs_file="$(mktemp "$TMPDIR/trellis-pre-push.XXXXXX")" || exit 1' || true)"
  [ "$readonly_count" -eq 1 ] || { echo "readonly TMPDIR declaration count=$readonly_count"; false; }
  [ "$refs_count" -eq 1 ] || { echo "private refs template count=$refs_count"; false; }
}

@test "preloaded generation context embeds the same emitters as ordinary sourcing" {
  prepare_fake_payload preloaded-ok
  run generate_in_preloaded_context _attachment_hooks_dispatcher_common_body
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }
  printf '%s\n' "$output" > "$ROOT/preloaded-body.txt"
  for name in launcher_command_scratch_create_program launcher_command_scratch_remove_program; do
    extract_shell_function "$REPO_ROOT/scripts/trellis-launcher.sh" "$name" > "$ROOT/$name.launcher"
    extract_shell_function "$ROOT/preloaded-body.txt" "$name" > "$ROOT/$name.preloaded"
    [ -s "$ROOT/$name.preloaded" ] || { echo "empty preloaded extraction: $name"; false; }
    diff -u "$ROOT/$name.launcher" "$ROOT/$name.preloaded" || false
  done
}

@test "a launcher missing an emitter refuses generation in both wrapper functions" {
  prepare_fake_payload preloaded-broken
  chmod u+w "$FAKE_PAYLOAD/scripts/trellis-launcher.sh"
  python3 - "$FAKE_PAYLOAD/scripts/trellis-launcher.sh" <<'PY'
import re, sys
path = sys.argv[1]
text = open(path).read()
start = text.index("launcher_command_scratch_remove_program() {")
end = text.index("\n}\n", start) + len("\n}\n")
open(path, "w").write(text[:start] + text[end:])
PY
  ! grep -q '^launcher_command_scratch_remove_program() {$' "$FAKE_PAYLOAD/scripts/trellis-launcher.sh"
  grep -q '^launcher_command_scratch_create_program() {$' "$FAKE_PAYLOAD/scripts/trellis-launcher.sh"
  for entry in _attachment_hooks_dispatcher_common_body \
    _attachment_hooks_pre_push_dispatcher_body_in_process \
    _attachment_hooks_post_checkout_dispatcher_body_in_process; do
    run generate_in_preloaded_context "$entry"
    [ "$status" -ne 0 ] || { echo "generation unexpectedly succeeded: $entry"; printf '%s\n' "$output"; false; }
    [ -z "$output" ] || { echo "refusal still emitted a dispatcher body: $entry"; printf '%s\n' "$output"; false; }
  done
}

@test "managed execution ignores a hostile ambient TMPDIR and allocates under the private scratch" {
  SCRATCH_CARRIER_BODY='exit 0' prepare_scratch_fixture
  run_scratch_pre_push /nonexistent/hostile-tmpdir
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }

  carrier_tmpdir="$(sed -n 's/^CARRIER_TMPDIR=//p' "$SCRATCH_WITNESS/carrier.txt")"
  carrier_alloc="$(sed -n 's/^CARRIER_ALLOCATION=//p' "$SCRATCH_WITNESS/carrier.txt")"
  [ -n "$carrier_tmpdir" ] || { cat "$SCRATCH_WITNESS/carrier.txt"; false; }
  case "$carrier_tmpdir" in
    "$SCRATCH_ROOT_DIR"/.cmd.*) ;;
    *) echo "carrier TMPDIR outside the private scratch: $carrier_tmpdir"; false ;;
  esac
  grep -Fx "CARRIER_TMP=$carrier_tmpdir" "$SCRATCH_WITNESS/carrier.txt" >/dev/null
  grep -Fx "CARRIER_TEMP=$carrier_tmpdir" "$SCRATCH_WITNESS/carrier.txt" >/dev/null
  case "$carrier_alloc" in
    "$carrier_tmpdir"/carrier.*) ;;
    *) echo "carrier allocation outside the private scratch: $carrier_alloc"; false ;;
  esac

  # The prior hook keeps its original ambient environment, hostile TMPDIR included.
  grep -Fx "PRIOR_TMPDIR=/nonexistent/hostile-tmpdir" "$SCRATCH_WITNESS/prior.txt" >/dev/null
  grep -Fx "PRIOR_TMP=/nonexistent/hostile-tmpdir" "$SCRATCH_WITNESS/prior.txt" >/dev/null
  grep -Fx "PRIOR_HOME=$SCRATCH_CALLER_HOME" "$SCRATCH_WITNESS/prior.txt" >/dev/null

  # Nothing was staged beside the sealed release store, and the scratch is gone.
  found="$(find "$SCRATCH_RELEASES" -maxdepth 1 -name '.tmp.*' -print)"
  [ -z "$found" ] || { echo "release-adjacent verifier scratch survived: $found"; false; }
  [ -d "$SCRATCH_ROOT_DIR" ] || { echo "private scratch root was not created"; false; }
  leftovers="$(find "$SCRATCH_ROOT_DIR" -mindepth 1 -print)"
  [ -z "$leftovers" ] || { echo "command scratch leaked: $leftovers"; false; }
  [ ! -e "$carrier_alloc" ] || { echo "carrier allocation survived cleanup"; false; }
}

@test "gate HOME is private mode 700 and cleaned on success, failure and SIGTERM" {
  local fixture_root="$ROOT"
  for outcome in success failure term; do
    ROOT="$fixture_root/$outcome"
    mkdir -p "$ROOT"
    case "$outcome" in
      success) body='exit 0'; expected=0 ;;
      failure) body='exit 9'; expected=9 ;;
      term) body='kill -TERM "$PPID"; exit 0'; expected=143 ;;
    esac
    SCRATCH_CARRIER_BODY='owner="$(stat -f %u "$HOME" 2>/dev/null)" || owner="$(stat -c %u "$HOME")"
mode="$(stat -f %Lp "$HOME" 2>/dev/null)" || mode="$(stat -c %a "$HOME")"
printf "GATE_HOME=%s\nGATE_OWNER=%s\nGATE_MODE=%s\n" "$HOME" "$owner" "$mode" >> '"$ROOT"'/gate-homes.txt
[ -d "$HOME" ] && [ ! -L "$HOME" ] || exit 20
'"$body" prepare_scratch_fixture
    run_scratch_pre_push
    [ "$status" -eq "$expected" ] || { printf '%s\n' "$output"; false; }
    gate_home="$(sed -n 's/^GATE_HOME=//p' "$ROOT/gate-homes.txt" | tail -n 1)"
    case "$gate_home" in "$SCRATCH_ROOT_DIR"/.cmd.*/gate-home) ;; *) echo "wrong gate HOME: $gate_home"; false ;; esac
    grep -Fx "GATE_OWNER=$(id -u)" "$ROOT/gate-homes.txt" >/dev/null
    grep -Fx 'GATE_MODE=700' "$ROOT/gate-homes.txt" >/dev/null
    [ ! -e "$gate_home" ] || { echo "gate HOME survived: $gate_home"; false; }
    [ -z "$(find "$SCRATCH_ROOT_DIR" -mindepth 1 -print)" ]
  done
  ROOT="$fixture_root"
}

@test "gate preserves XDG Corepack and Git pins while control and prior paths retain HOME" {
  SCRATCH_CARRIER_BODY='{
  printf "GATE_HOME=%s\n" "$HOME"
  printf "GATE_XDG_CONFIG=%s\n" "$XDG_CONFIG_HOME"
  printf "GATE_XDG_CACHE=%s\n" "$XDG_CACHE_HOME"
  printf "GATE_COREPACK=%s\n" "$COREPACK_HOME"
  printf "GATE_GIT_NOSYSTEM=%s\n" "$GIT_CONFIG_NOSYSTEM"
  printf "GATE_GIT_GLOBAL=%s\n" "$GIT_CONFIG_GLOBAL"
} >> '"$ROOT"'/gate-env.txt
exit 0' prepare_scratch_fixture
  run_scratch_pre_push
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }
  gate_home="$(sed -n 's/^GATE_HOME=//p' "$ROOT/gate-env.txt")"
  case "$gate_home" in "$SCRATCH_ROOT_DIR"/.cmd.*/gate-home) ;; *) false ;; esac
  grep -Fx "GATE_XDG_CONFIG=$SCRATCH_MANAGED_HOME/state/gate-xdg/config" "$ROOT/gate-env.txt" >/dev/null
  grep -Fx "GATE_XDG_CACHE=$SCRATCH_MANAGED_HOME/state/gate-xdg/cache" "$ROOT/gate-env.txt" >/dev/null
  grep -Fx "GATE_COREPACK=$SCRATCH_MANAGED_HOME/state/gate-xdg/cache/node/corepack" "$ROOT/gate-env.txt" >/dev/null
  grep -Fx 'GATE_GIT_NOSYSTEM=1' "$ROOT/gate-env.txt" >/dev/null
  grep -Fx 'GATE_GIT_GLOBAL=/dev/null' "$ROOT/gate-env.txt" >/dev/null
  grep -Fx "PRIOR_HOME=$SCRATCH_CALLER_HOME" "$SCRATCH_WITNESS/prior.txt" >/dev/null
  run env "PATH=/usr/bin:/bin:/usr/sbin:/sbin" "HOME=$SCRATCH_CALLER_HOME" \
    /bin/bash -c 'cd "$1" && "$2" old new 1' _ "$SCRATCH_PROJECT" "$SCRATCH_POST_DISPATCHER"
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }
  # This seed is a control-plane payload: the existing HOME=/dev/null assertions above remain unchanged.
  grep -Fx '    HOME=/dev/null \' "$SCRATCH_POST_DISPATCHER" >/dev/null
}

# A rustup proxy as rustup installs it: it finds toolchains only through
# RUSTUP_HOME or HOME, obeys a rust-toolchain file and never downloads here.
write_fake_rustup_cargo() {
  cat > "$1" <<'SH'
#!/bin/bash
toolchain=stable
[ ! -f rust-toolchain ] || toolchain="$(cat rust-toolchain)"
root="${RUSTUP_HOME:-$HOME/.rustup}/toolchains/$toolchain"
if [ ! -d "$root" ]; then
  [ "${RUSTUP_AUTO_INSTALL:-1}" = 0 ] || { echo "installing $toolchain"; exit 0; }
  echo "error: toolchain $toolchain is not installed" >&2
  exit 1
fi
echo "cargo from $root"
SH
  chmod 700 "$1"
}

RUST_CARRIER='{
  printf "RUSTUP_HOME=%s\n" "${RUSTUP_HOME-__UNSET__}"
  printf "CARGO_HOME=%s\n" "${CARGO_HOME-__UNSET__}"
  printf "AUTO=%s\n" "${RUSTUP_AUTO_INSTALL-__UNSET__}"
  printf "DIST=%s\n" "${RUSTUP_DIST_SERVER-__UNSET__}"
  printf "HOME=%s\n" "$HOME"
} > "$TRELLIS_HOME/../rust-env.txt"
cargo'

@test "gate checks use the caller's installed Rust toolchains and never its Cargo home" {
  SCRATCH_CARRIER_BODY="$RUST_CARRIER" prepare_scratch_fixture
  write_fake_rustup_cargo "$SCRATCH_RECORDED_BIN/cargo"
  mkdir -p "$SCRATCH_CALLER_HOME/.rustup/toolchains/stable" "$SCRATCH_CALLER_HOME/.rustup/toolchains/1.80.0" "$SCRATCH_CALLER_HOME/.cargo"
  chmod 755 "$SCRATCH_CALLER_HOME/.rustup" "$SCRATCH_CALLER_HOME/.rustup/toolchains"
  printf '[registry]\ntoken = "caller"\n' > "$SCRATCH_CALLER_HOME/.cargo/credentials.toml"
  export CARGO_HOME="$SCRATCH_CALLER_HOME/.cargo"
  unset RUSTUP_HOME
  run_scratch_pre_push
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }
  [[ "$output" == *"cargo from $SCRATCH_CALLER_HOME/.rustup/toolchains/stable"* ]] || { printf '%s\n' "$output"; false; }
  grep -Fx "RUSTUP_HOME=$SCRATCH_CALLER_HOME/.rustup" "$ROOT/rust-env.txt" >/dev/null
  local cargo_home
  cargo_home="$SCRATCH_MANAGED_HOME/state/gate-xdg/cargo/$(_attachment_hash_text "$SCRATCH_PROJECT")"
  grep -Fx "CARGO_HOME=$cargo_home" "$ROOT/rust-env.txt" >/dev/null || { cat "$ROOT/rust-env.txt"; false; }
  grep -Fx 'AUTO=0' "$ROOT/rust-env.txt" >/dev/null
  grep '^DIST=file:///' "$ROOT/rust-env.txt" >/dev/null
  grep "^HOME=$SCRATCH_ROOT_DIR/.cmd" "$ROOT/rust-env.txt" >/dev/null
  # The managed Cargo home is private and persistent, and holds no file of the
  # caller's (Cargo itself still reads config.toml in directories above a project).
  [ "$(ls -ld "$cargo_home" | cut -c1-10)" = drwx------ ]
  [ -z "$(ls -A "$cargo_home")" ]

  # A pinned toolchain is obeyed; a missing one fails and is never installed.
  printf '1.80.0\n' > "$SCRATCH_PROJECT/rust-toolchain"
  run_scratch_pre_push
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }
  [[ "$output" == *"toolchains/1.80.0"* ]] || { printf '%s\n' "$output"; false; }
  printf '1.70.0\n' > "$SCRATCH_PROJECT/rust-toolchain"
  run_scratch_pre_push
  [ "$status" -ne 0 ] || { printf '%s\n' "$output"; false; }
  [[ "$output" == *"toolchain 1.70.0 is not installed"* ]] || { printf '%s\n' "$output"; false; }
  rm "$SCRATCH_PROJECT/rust-toolchain"

  # An exported RUSTUP_HOME wins over the default place.
  mkdir -p "$ROOT/other-rustup/toolchains/stable"
  chmod 755 "$ROOT/other-rustup" "$ROOT/other-rustup/toolchains"
  export RUSTUP_HOME="$ROOT/other-rustup"
  run_scratch_pre_push
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }
  [[ "$output" == *"cargo from $ROOT/other-rustup/toolchains/stable"* ]] || { printf '%s\n' "$output"; false; }

  # The control plane and release verification never see it.
  extract_shell_function "$SCRATCH_PRE_DISPATCHER" trellis_run_control_payload > "$ROOT/control.sh"
  [ -s "$ROOT/control.sh" ]
  ! grep -E 'RUSTUP|CARGO|rustup' "$ROOT/control.sh"
}

@test "configuration, credentials or programs left in a project's gate Cargo home refuse the push" {
  SCRATCH_CARRIER_BODY='echo CHECKS-RAN; ls -A "$CARGO_HOME"' prepare_scratch_fixture
  mkdir -p "$SCRATCH_CALLER_HOME/.rustup/toolchains/stable"
  chmod 755 "$SCRATCH_CALLER_HOME/.rustup" "$SCRATCH_CALLER_HOME/.rustup/toolchains"
  unset RUSTUP_HOME CARGO_HOME
  local shared="$SCRATCH_MANAGED_HOME/state/gate-xdg/cargo" own name
  own="$shared/$(_attachment_hash_text "$SCRATCH_PROJECT")"
  # What another project left behind is out of reach, and an empty bin/ and
  # Cargo's own caches are ordinary.
  mkdir -p "$shared/another-project/bin" "$own/bin" "$own/registry"
  : > "$shared/another-project/config.toml"
  run_scratch_pre_push
  [ "$status" -eq 0 ] && [[ "$output" == *CHECKS-RAN*registry* && "$output" != *config.toml* ]] || { printf '%s\n' "$output"; false; }
  for name in config config.toml credentials credentials.toml bin/cargo-nextest; do
    : > "$own/$name"
    run_scratch_pre_push
    [ "$status" -ne 0 ] || { echo "$name"; printf '%s\n' "$output"; false; }
    [[ "$output" != *CHECKS-RAN* && "$output" == *"refusing to run the checks: $own/${name%/*}"*'nothing was deleted'* ]] ||
      { echo "$name"; printf '%s\n' "$output"; false; }
    [ -f "$own/$name" ]
    rm "$own/$name"
  done
}

@test "an unsafe rustup directory is named and never handed to gate checks" {
  SCRATCH_CARRIER_BODY='printf "RUSTUP_HOME=%s CARGO_HOME=%s AUTO=%s\n" "${RUSTUP_HOME-__UNSET__}" "${CARGO_HOME-__UNSET__}" "${RUSTUP_AUTO_INSTALL-__UNSET__}"' \
    prepare_scratch_fixture
  unset RUSTUP_HOME CARGO_HOME
  # No rustup at all: nothing is said.
  run_scratch_pre_push
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }
  [[ "$output" == *'RUSTUP_HOME=__UNSET__ CARGO_HOME=__UNSET__ AUTO=0'* && "$output" != *'Rust toolchains'* ]] || { printf '%s\n' "$output"; false; }

  local real="$ROOT/real-rustup" case_name reason
  mkdir -p "$real/toolchains/stable"
  chmod 755 "$real" "$real/toolchains"
  ln -s "$real" "$ROOT/linked-rustup"
  for case_name in relative linked missing group-writable world-writable-toolchains; do
    chmod 755 "$real" "$real/toolchains"
    case "$case_name" in
      relative) RUSTUP_HOME=real-rustup; reason='not an absolute path' ;;
      linked) RUSTUP_HOME="$ROOT/linked-rustup"; reason='not a real directory' ;;
      missing) RUSTUP_HOME="$ROOT/no-rustup"; reason='not a real directory' ;;
      group-writable) RUSTUP_HOME="$real"; chmod 775 "$real"; reason='writable by group or others' ;;
      world-writable-toolchains) RUSTUP_HOME="$real"; chmod 757 "$real/toolchains"; reason='writable by group or others' ;;
    esac
    export RUSTUP_HOME
    run_scratch_pre_push
    [ "$status" -eq 0 ] || { echo "$case_name"; printf '%s\n' "$output"; false; }
    [[ "$output" == *"not using the Rust toolchains in"*"$reason"* ]] || { echo "$case_name"; printf '%s\n' "$output"; false; }
    [[ "$output" == *'RUSTUP_HOME=__UNSET__ CARGO_HOME=__UNSET__ AUTO=0'* ]] || { echo "$case_name"; printf '%s\n' "$output"; false; }
  done
}

@test "the output of a failed check is still there, private, after the push has ended" {
  local saved
  SCRATCH_CARRIER_BODY='git -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m one || exit 21
export PROCESS_GATE_TYPECHECK_CMD="echo the-whole-story; exit 1" PROCESS_GATE_LINT_CMD=true PROCESS_GATE_TEST_CMD=true
bash -p '"$REPO_ROOT"'/core-rules/skills/process-gate/scripts/check-tests.sh --range=HEAD..HEAD' prepare_scratch_fixture
  unset TRELLIS_GATE_STATE_DIR
  (umask 077; printf '{"process_gate_slots":1}\n' > "$SCRATCH_MANAGED_HOME/config.json")
  run_scratch_pre_push
  [ "$status" -ne 0 ] || { printf '%s\n' "$output"; false; }
  saved="$(printf '%s\n' "$output" | sed -n 's/^.*typecheck: full output saved at //p')"
  [[ "$saved" == "$SCRATCH_MANAGED_HOME/state/gate-xdg/state/trellis-gate/failed-shards/process-gate-failure."*/output.txt ]] ||
    { printf '%s\n' "$output"; false; }
  grep -Fx the-whole-story "$saved" >/dev/null
  [ "$(ls -ld "$saved" | cut -c1-10)" = -rw------- ]
  [ "$(ls -ld "${saved%/*}" | cut -c1-10)" = drwx------ ]
  [ -z "$(find "$SCRATCH_ROOT_DIR" -mindepth 1 -print)" ]
}

@test "gate checks see the Pythons uv has already installed and never let it install one" {
  local own="$ROOT/scratch-caller-home/.local/share/uv/python" case_name
  SCRATCH_CARRIER_BODY='printf "UV_DIR=%s UV_DOWNLOADS=%s\n" "${UV_PYTHON_INSTALL_DIR-__UNSET__}" "${UV_PYTHON_DOWNLOADS-__UNSET__}"' prepare_scratch_fixture
  export UV_PYTHON_INSTALL_DIR="$ROOT/elsewhere" UV_PYTHON_DOWNLOADS=automatic
  # uv never used: nothing to share, nothing said, and still no downloads.
  run_scratch_pre_push
  [ "$status" -eq 0 ] && [[ "$output" == *'UV_DIR=__UNSET__ UV_DOWNLOADS=never'* && "$output" != *'Pythons uv installed'* ]] ||
    { printf '%s\n' "$output"; false; }
  mkdir -p "$own/cpython-3.12.14"
  chmod 755 "$own"
  run_scratch_pre_push
  [ "$status" -eq 0 ] && [[ "$output" == *"UV_DIR=$own UV_DOWNLOADS=never"* ]] || { printf '%s\n' "$output"; false; }
  for case_name in group-writable linked; do
    case "$case_name" in
      group-writable) chmod 775 "$own" ;;
      linked) chmod 755 "$own"; mv "$own" "$ROOT/moved-pythons"; ln -s "$ROOT/moved-pythons" "$own" ;;
    esac
    run_scratch_pre_push
    [ "$status" -eq 0 ] && [[ "$output" == *"not using the Pythons uv installed in $own"*'UV_DIR=__UNSET__ UV_DOWNLOADS=never'* ]] ||
      { echo "$case_name"; printf '%s\n' "$output"; false; }
  done
}

@test "a push marks its own Cargo home as used" {
  local own
  prepare_scratch_fixture
  mkdir -p "$SCRATCH_CALLER_HOME/.rustup/toolchains/stable"
  chmod 755 "$SCRATCH_CALLER_HOME/.rustup" "$SCRATCH_CALLER_HOME/.rustup/toolchains"
  unset RUSTUP_HOME CARGO_HOME
  own="$SCRATCH_MANAGED_HOME/state/gate-xdg/cargo/$(_attachment_hash_text "$SCRATCH_PROJECT")"
  mkdir -p "$own"
  touch -t 200001010000 "$own"
  run_scratch_pre_push
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }
  [ -z "$(find "$own" -maxdepth 0 -mtime +1)" ]
}

@test "gate home gitconfig cannot override the global Git configuration pin" {
  SCRATCH_CARRIER_BODY='git config --file "$HOME/.gitconfig" alias.gate-home-probe "status" || exit 19
[ "$GIT_CONFIG_GLOBAL" = /dev/null ] || exit 20
if git config --global --get alias.gate-home-probe >/dev/null; then exit 21; fi
if git gate-home-probe >/dev/null 2>&1; then exit 22; fi
printf "GIT_PIN=ok\n" >> '"$ROOT"'/git-pin.txt' prepare_scratch_fixture
  run_scratch_pre_push
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }
  grep -Fx GIT_PIN=ok "$ROOT/git-pin.txt" >/dev/null
}

@test "gate writes and reads both macOS auth paths without touching caller HOME" {
  mkdir -p "$ROOT/sentinel-home/.config" "$ROOT/sentinel-home/Library/Application Support/turborepo"
  printf 'caller\n' > "$ROOT/sentinel-home/.config/token"
  printf 'existing\n' > "$ROOT/sentinel-home/Library/Application Support/turborepo/auth.json"
  SCRATCH_CARRIER_BODY='[ "$HOME" != '"$ROOT"'/sentinel-home ] || exit 20
for app in turborepo com.vercel.cli; do
  target="$HOME/Library/Application Support/$app/auth.json"
  mkdir -p "$(dirname "$target")" || exit 21
  printf "%s\n" "$app-private" > "$target" || exit 22
  [ "$(cat "$target")" = "$app-private" ] || exit 23
done
printf "AUTH_HOME=%s\n" "$HOME" >> '"$ROOT"'/auth-home.txt' prepare_scratch_fixture
  before="$(tar -cf - -C "$ROOT/sentinel-home" . | shasum -a 256)"
  # Use the sentinel as the caller HOME; the prior-hook fixture is not used to read it.
  SCRATCH_CALLER_HOME="$ROOT/sentinel-home"
  run_scratch_pre_push
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }
  after="$(tar -cf - -C "$ROOT/sentinel-home" . | shasum -a 256)"
  [ "$before" = "$after" ] || { echo 'caller HOME changed'; false; }
  auth_home="$(sed -n 's/^AUTH_HOME=//p' "$ROOT/auth-home.txt")"
  case "$auth_home" in "$SCRATCH_ROOT_DIR"/.cmd.*/gate-home) ;; *) false ;; esac
  [ ! -e "$auth_home" ]
}

@test "gate refuses mkdir failure before invoking the project carrier" {
  SCRATCH_CARRIER_BODY='printf "RAN\n" >> '"$ROOT"'/ran.txt' prepare_scratch_fixture
  # Test-only hook: inject a shell function into this generated dispatcher, not the production generator.
  python3 - "$SCRATCH_PRE_DISPATCHER" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
assert s.count('trellis_run_gate_payload() {') == 1
s = s.replace('trellis_run_gate_payload() {', 'trellis_run_gate_payload() {\n  mkdir() { return 1; }', 1)
open(p, 'w').write(s)
PY
  run_scratch_pre_push
  [ "$status" -ne 0 ]
  case "$output" in
    'trellis gate: refused (gate-home): could not create '"$SCRATCH_ROOT_DIR"/.cmd.*/gate-home) ;;
    *) printf '%s\n' "$output"; false ;;
  esac
  [ ! -e "$ROOT/ran.txt" ]
  [ -z "$(find "$SCRATCH_ROOT_DIR" -mindepth 1 -print)" ]
}

@test "control-plane stage receives the private scratch as TMPDIR" {
  SCRATCH_CARRIER_BODY='exit 0' prepare_scratch_fixture
  run env \
    "PATH=/usr/bin:/bin:/usr/sbin:/sbin" \
    "HOME=$SCRATCH_CALLER_HOME" \
    "TMPDIR=/nonexistent/hostile-tmpdir" \
    /bin/bash -c 'cd "$1" && "$2" old new 1' \
    _ "$SCRATCH_PROJECT" "$SCRATCH_POST_DISPATCHER"
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }
  control_tmpdir="$(sed -n 's/^CONTROL_TMPDIR=//p' "$SCRATCH_WITNESS/control.txt")"
  case "$control_tmpdir" in
    "$SCRATCH_ROOT_DIR"/.cmd.*) ;;
    *) echo "control TMPDIR outside the private scratch: $control_tmpdir"; cat "$SCRATCH_WITNESS/control.txt"; false ;;
  esac
  leftovers="$(find "$SCRATCH_ROOT_DIR" -mindepth 1 -print)"
  [ -z "$leftovers" ] || { echo "command scratch leaked: $leftovers"; false; }
}

@test "prior hook failure still wins over a green carrier and the scratch is cleaned" {
  SCRATCH_PRIOR_EXIT=3 SCRATCH_CARRIER_BODY='exit 0' prepare_scratch_fixture
  run_scratch_pre_push
  [ "$status" -eq 3 ] || { echo "status=$status"; printf '%s\n' "$output"; false; }
  [ -f "$SCRATCH_WITNESS/carrier.txt" ] || { echo "carrier did not run"; false; }
  leftovers="$(find "$SCRATCH_ROOT_DIR" -mindepth 1 -print)"
  [ -z "$leftovers" ] || { echo "command scratch leaked: $leftovers"; false; }
}

@test "carrier failure propagates and the scratch is cleaned" {
  SCRATCH_CARRIER_BODY='exit 9' prepare_scratch_fixture
  run_scratch_pre_push
  [ "$status" -eq 9 ] || { echo "status=$status"; printf '%s\n' "$output"; false; }
  leftovers="$(find "$SCRATCH_ROOT_DIR" -mindepth 1 -print)"
  [ -z "$leftovers" ] || { echo "command scratch leaked: $leftovers"; false; }
}

@test "SIGTERM cleans the scratch and exits 143" {
  SCRATCH_CARRIER_BODY='kill -TERM "$PPID"
exit 0' prepare_scratch_fixture
  run_scratch_pre_push
  [ "$status" -eq 143 ] || { echo "status=$status"; printf '%s\n' "$output"; false; }
  leftovers="$(find "$SCRATCH_ROOT_DIR" -mindepth 1 -print)"
  [ -z "$leftovers" ] || { echo "command scratch leaked: $leftovers"; false; }
}

@test "a replaced scratch refuses cleanup, names the retained path and keeps the neighbour" {
  SCRATCH_CARRIER_BODY='scratch_root="$(dirname "$TMPDIR")"
mkdir -p "$scratch_root/neighbour-witness"
rm -rf "$TMPDIR"
mkdir "$TMPDIR"
: > "$TMPDIR/replacement-witness"
exit 7' prepare_scratch_fixture
  run_scratch_pre_push
  [ "$status" -eq 7 ] || { echo "status=$status"; printf '%s\n' "$output"; false; }
  carrier_tmpdir="$(sed -n 's/^CARRIER_TMPDIR=//p' "$SCRATCH_WITNESS/carrier.txt")"
  printf '%s\n' "$output" | grep -F "could not clean command scratch directory: $carrier_tmpdir" >/dev/null ||
    { printf '%s\n' "$output"; false; }
  [ -f "$carrier_tmpdir/replacement-witness" ] || { echo "replacement was destroyed"; false; }
  [ -d "$SCRATCH_ROOT_DIR/neighbour-witness" ] || { echo "neighbour was destroyed"; false; }
}

@test "a replaced scratch makes a green carrier fail while retaining replacement and neighbour" {
  SCRATCH_CARRIER_BODY='scratch_root="$(dirname "$TMPDIR")"
mkdir -p "$scratch_root/neighbour-witness"
rm -rf "$TMPDIR"
mkdir "$TMPDIR"
: > "$TMPDIR/replacement-witness"
exit 0' prepare_scratch_fixture
  run_scratch_pre_push
  [ "$status" -ne 0 ] || { echo "status=$status"; printf '%s\n' "$output"; false; }
  carrier_tmpdir="$(sed -n 's/^CARRIER_TMPDIR=//p' "$SCRATCH_WITNESS/carrier.txt")"
  printf '%s\n' "$output" | grep -F "could not clean command scratch directory: $carrier_tmpdir" >/dev/null ||
    { printf '%s\n' "$output"; false; }
  [ -f "$carrier_tmpdir/replacement-witness" ] || { echo "replacement was destroyed"; false; }
  [ -d "$SCRATCH_ROOT_DIR/neighbour-witness" ] || { echo "neighbour was destroyed"; false; }
}

# A process a stopped check left behind: it keeps creating files in the command
# scratch (its directory held open) for $1 seconds, then exits. It ends by
# itself once the directory is really gone.
scratch_writer() {
  cat <<EOF
/usr/bin/python3 -I -c '
import os, sys, time
fd = os.open(sys.argv[1], os.O_RDONLY)
end = time.monotonic() + float(sys.argv[2])
n = 0
while time.monotonic() < end:
    n += 1
    try:
        os.close(os.open("late-%d-%d" % (os.getpid(), n), os.O_CREAT | os.O_WRONLY, 0o600, dir_fd=fd))
    except FileNotFoundError:
        break
' "\$TMPDIR" $1 >/dev/null 2>&1 3>&- </dev/null &
printf '%s\n' "\$!" >> "$ROOT/writer-pids"
while [ -z "\$(ls "\$TMPDIR" | grep '^late-')" ]; do sleep 0.02; done
EOF
}

@test "scratch cleanup outwaits a stopped check's last writes" {
  SCRATCH_CARRIER_BODY="$(scratch_writer 1.5)
exit 0" prepare_scratch_fixture
  run_scratch_pre_push
  [ "$status" -eq 0 ] || { echo "status=$status"; printf '%s\n' "$output"; false; }
  [[ "$output" != *'scratch directory'* ]] || { printf '%s\n' "$output"; false; }
  [ -z "$(find "$SCRATCH_ROOT_DIR" -mindepth 1 -maxdepth 1 -print)" ]
}

# The pass that meets a file being replaced refuses with 4. Force that instead
# of racing for it: the first $1 passes refuse, the next one is the real one.
run_cleanup_with_refusals() {
  local scratch="$ROOT/clean/state/scratch"
  rm -rf "$ROOT/clean" "$ROOT/passes"
  mkdir -p "$scratch/.cmd.ab/left"
  extract_shell_function "$ROOT/pre-push.txt" trellis_cleanup_command_scratch > "$ROOT/cleanup.sh"
  extract_shell_function "$ROOT/pre-push.txt" launcher_command_scratch_remove_program |
    sed '1s/.*/real_remove_program() {/' > "$ROOT/remove.sh"
  run env REFUSALS="$1" PASSES="$ROOT/passes" /bin/bash -c '
    . "$1/cleanup.sh"; . "$1/remove.sh"
    launcher_command_scratch_remove_program() {
      printf "%s\n" "import os, sys" "with open(os.environ[\"PASSES\"], \"a+\") as f:" \
        "    f.write(\"x\"); f.seek(0); n = len(f.read())" \
        "if n <= int(os.environ[\"REFUSALS\"]): sys.stderr.write(\"trellis: target changed\\n\"); sys.exit(4)"
      real_remove_program
    }
    identity() { /usr/bin/python3 -I -c "import os,sys; s=os.lstat(sys.argv[1]); print(\"%d:%d\" % (s.st_dev, s.st_ino))" "$1"; }
    trellis_scratch_root="$2" trellis_scratch_name=.cmd.ab trellis_scratch="$2/.cmd.ab"
    trellis_scratch_identity="$(identity "$2/.cmd.ab")" trellis_scratch_root_identity="$(identity "$2")"
    trellis_cleanup_command_scratch' _ "$ROOT" "$scratch"
}

@test "a file replaced during scratch cleanup is looked at again and does not fail the push" {
  printf '%s\n' "$PRE_PUSH_TEXT" > "$ROOT/pre-push.txt"
  run_cleanup_with_refusals 2
  [ "$status" -eq 0 ] && [ -z "$output" ] || { echo "status=$status"; printf '%s\n' "$output"; false; }
  [ ! -e "$ROOT/clean/state/scratch/.cmd.ab" ]
  # A refusal that stays is still a failure, reported once.
  run_cleanup_with_refusals 99
  [ "$status" -eq 1 ] || { echo "status=$status"; printf '%s\n' "$output"; false; }
  [ "$(grep -c 'target changed' <<< "$output")" -eq 1 ] && [[ "$output" == *'could not clean command scratch directory'* ]] ||
    { printf '%s\n' "$output"; false; }
  [ -d "$ROOT/clean/state/scratch/.cmd.ab/left" ]
}

@test "a scratch directory that stays busy only warns, and never hides a failing check" {
  local fixture_root="$ROOT" expected pid carrier_tmpdir
  for expected in 0 9; do
    ROOT="$fixture_root/exit-$expected"
    mkdir -p "$ROOT"
    SCRATCH_CARRIER_BODY="$(scratch_writer 60)
exit $expected" prepare_scratch_fixture
    run_scratch_pre_push
    while read -r pid; do kill -KILL "$pid" 2>/dev/null || true; done < "$ROOT/writer-pids"
    [ "$status" -eq "$expected" ] || { echo "status=$status expected=$expected"; printf '%s\n' "$output"; false; }
    carrier_tmpdir="$(sed -n 's/^CARRIER_TMPDIR=//p' "$SCRATCH_WITNESS/carrier.txt")"
    # Linux can remove the directory between two writes; then nothing is left.
    if [ "$(uname -s)" != Darwin ] && [ ! -e "$carrier_tmpdir" ]; then
      [[ "$output" != *'scratch directory'* ]] || { printf '%s\n' "$output"; false; }
      continue
    fi
    [[ "$output" == *"warning: a process the check started is still writing; left its scratch directory behind: $carrier_tmpdir"* ]] ||
      { printf '%s\n' "$output"; false; }
    [ -d "$carrier_tmpdir" ]
  done
  ROOT="$fixture_root"
}

@test "an unsafe managed home mode refuses before the managed payload runs" {
  SCRATCH_CARRIER_BODY='exit 0' prepare_scratch_fixture
  chmod 755 "$SCRATCH_MANAGED_HOME"
  run_scratch_pre_push
  [ "$status" -ne 0 ]
  [ ! -f "$SCRATCH_WITNESS/carrier.txt" ] || { echo "carrier ran despite an unsafe managed home"; false; }
  printf '%s\n' "$output" | grep -F "private command scratch directory" >/dev/null ||
    { printf '%s\n' "$output"; false; }
  [ ! -d "$SCRATCH_ROOT_DIR" ] || { echo "scratch root created under an unsafe home"; false; }
}

@test "a symlinked scratch root refuses before the managed payload runs" {
  SCRATCH_CARRIER_BODY='exit 0' prepare_scratch_fixture
  mkdir -p "$ROOT/scratch-symlink-target"
  ln -s "$ROOT/scratch-symlink-target" "$SCRATCH_ROOT_DIR"
  run_scratch_pre_push
  [ "$status" -ne 0 ]
  [ ! -f "$SCRATCH_WITNESS/carrier.txt" ] || { echo "carrier ran despite a symlinked scratch root"; false; }
  leftovers="$(find "$ROOT/scratch-symlink-target" -mindepth 1 -print)"
  [ -z "$leftovers" ] || { echo "allocation followed the symlink: $leftovers"; false; }
}

@test "an older foreign generator still emits its own scratch-less body" {
  local root="$ROOT/foreign-old"
  local payload="$root/payload"
  mkdir -p "$payload/scripts/lib"
  cat > "$payload/scripts/lib/attachment.sh" <<'OLD'
#!/usr/bin/env bash
_attachment_hooks_pre_push_dispatcher_body() {
  printf 'OLD_FOREIGN_BODY payload=%s source=%s manifest=%s\n' "${1:-}" "${2:-}" "${3:-}"
}
_attachment_hooks_post_checkout_dispatcher_body() {
  printf 'OLD_FOREIGN_BODY payload=%s manifest=%s\n' "${1:-}" "${2:-}"
}
OLD
  run _attachment_hooks_pre_push_dispatcher_body "$payload" core-rules/githooks/pre-push "$MANIFEST"
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }
  printf '%s\n' "$output" | grep -F "OLD_FOREIGN_BODY payload=$payload" >/dev/null
  if printf '%s\n' "$output" | grep -q "launcher_command_scratch_create_program"; then
    echo "the new generator overwrote an older release's recorded policy"
    printf '%s\n' "$output"
    false
  fi
}

@test "a provisional payload without a bundled generator uses the running implementation" {
  local payload="$ROOT/provisional/payload"
  mkdir -p "$payload"
  [ ! -e "$payload/scripts/lib/attachment.sh" ]
  run _attachment_hooks_pre_push_dispatcher_body "$payload" core-rules/githooks/pre-push "$MANIFEST"
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }
  printf '%s\n' "$output" | grep -F "launcher_command_scratch_create_program() {" >/dev/null
  printf '%s\n' "$output" | grep -F "launcher_command_scratch_remove_program() {" >/dev/null
}

@test "the gate learns that the remote is empty only from the owner's live one-ref proof" {
  local bare="$ROOT/empty-remote.git" full="$ROOT/full-remote.git" tip zero=0000000000000000000000000000000000000000 port silent began took
  SCRATCH_CARRIER_BODY='printf "EMPTY=%s\n" "${TRELLIS_PREPUSH_EMPTY_REMOTE_HEAD-__UNSET__}"' prepare_scratch_fixture
  git init -q --bare -b main "$bare"
  git init -q --bare -b main "$full"
  git -C "$SCRATCH_PROJECT" -c user.name=Test -c user.email=test@example.com commit --allow-empty -qm init
  git -C "$SCRATCH_PROJECT" branch -M main
  tip="$(git -C "$SCRATCH_PROJECT" rev-parse HEAD)"
  git -C "$SCRATCH_PROJECT" push -q "$full" main:refs/heads/other
  git -C "$SCRATCH_PROJECT" remote add origin "$bare"

  # ask <expected> <url> <ref lines> [env...]
  ask() {
    local expected="$1" url="$2" lines="$3"
    shift 3
    run env -u TRELLIS_ALLOW_MAIN_PUSH "$@" bash -c 'cd "$1" && printf "%s\n" "$4" | "$2" origin "$3"' \
      _ "$SCRATCH_PROJECT" "$SCRATCH_PRE_DISPATCHER" "$url" "$lines"
    [ "$status" -eq 0 ] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"EMPTY=$expected"* ]] || { printf 'wanted %s\n%s\n' "$expected" "$output"; return 1; }
  }
  local one="refs/heads/main $tip refs/heads/main $zero"
  ask "$tip" "$bare" "$one" TRELLIS_ALLOW_MAIN_PUSH=1
  # No override, or a caller claiming emptiness for itself.
  ask __UNSET__ "$bare" "$one"
  ask __UNSET__ "$bare" "$one" TRELLIS_PREPUSH_EMPTY_REMOTE_HEAD="$tip"
  # More than one ref, a tag, another branch, a delete, or a known remote tip.
  ask __UNSET__ "$bare" "$one"$'\n'"refs/heads/x $tip refs/heads/x $zero" TRELLIS_ALLOW_MAIN_PUSH=1
  ask __UNSET__ "$bare" "refs/tags/v1 $tip refs/tags/v1 $zero" TRELLIS_ALLOW_MAIN_PUSH=1
  ask __UNSET__ "$bare" "refs/heads/x $tip refs/heads/x $zero" TRELLIS_ALLOW_MAIN_PUSH=1
  ask __UNSET__ "$bare" "(delete) $zero refs/heads/main $tip" TRELLIS_ALLOW_MAIN_PUSH=1
  ask __UNSET__ "$bare" "refs/heads/main $tip refs/heads/main $tip" TRELLIS_ALLOW_MAIN_PUSH=1
  # Pushing somewhere other than the remote that was asked.
  ask __UNSET__ "$ROOT/elsewhere.git" "$one" TRELLIS_ALLOW_MAIN_PUSH=1
  git -C "$SCRATCH_PROJECT" remote set-url --push origin "$ROOT/elsewhere.git"
  ask __UNSET__ "$ROOT/elsewhere.git" "$one" TRELLIS_ALLOW_MAIN_PUSH=1
  git -C "$SCRATCH_PROJECT" config --unset remote.origin.pushurl
  # A relative address names another place from the lookup's own directory.
  local relative
  for relative in ../empty-remote.git ../dir:name.git ./x://y; do
    git -C "$SCRATCH_PROJECT" remote set-url origin "$relative"
    ask __UNSET__ "$relative" "$one" TRELLIS_ALLOW_MAIN_PUSH=1
    [[ "$output" == *'its address is a relative path'* ]] || { printf '%s\n' "$output"; false; }
  done
  # Any ref at all, even with no main, is not empty.
  git -C "$SCRATCH_PROJECT" remote set-url origin "$full"
  ask __UNSET__ "$full" "$one" TRELLIS_ALLOW_MAIN_PUSH=1
  # A lookup that fails or hangs proves nothing and says so.
  git -C "$SCRATCH_PROJECT" remote set-url origin "$ROOT/missing.git"
  ask __UNSET__ "$ROOT/missing.git" "$one" TRELLIS_ALLOW_MAIN_PUSH=1
  [[ "$output" == *'cannot tell whether origin is empty (git ls-remote failed or timed out, exit 128;'* ]] || { printf '%s\n' "$output"; false; }
  # A server that accepts the connection and never answers.
  /usr/bin/python3 -c 'import signal, socket, sys
signal.alarm(180); held = []
server = socket.socket(); server.bind(("127.0.0.1", 0)); server.listen(5)
open(sys.argv[1], "w").write(str(server.getsockname()[1]) + "\n")
while True:
    held.append(server.accept()[0]); open(sys.argv[2], "a").write("connected\n")' "$ROOT/port" "$ROOT/connections" 3>&- &
  silent=$!
  until [ -s "$ROOT/port" ]; do kill -0 "$silent"; sleep 0.1; done
  port="$(cat "$ROOT/port")"
  git -C "$SCRATCH_PROJECT" remote set-url origin "ssh://git@127.0.0.1:$port/x.git"
  began="$(date +%s)"
  ask __UNSET__ "ssh://git@127.0.0.1:$port/x.git" "$one" TRELLIS_ALLOW_MAIN_PUSH=1 || { kill "$silent"; false; }
  took=$(($(date +%s) - began))
  kill "$silent"
  [ -s "$ROOT/connections" ] || { echo "ssh never reached the silent server"; printf '%s\n' "$output"; false; }
  # It waited, and two lookups of at most 15 seconds each did not hang.
  [ "$took" -ge 5 ] && [ "$took" -lt 90 ] || { echo "took $took seconds"; printf '%s\n' "$output"; false; }
  # 142 is our own limit; 128 is ssh giving up first, as with ConnectTimeout.
  [[ "$output" == *'failed or timed out, exit 142;'* || "$output" == *'failed or timed out, exit 128;'* ]] ||
    { printf '%s\n' "$output"; false; }
}

@test "no Git setting, program or variable can make a remote with refs look empty" {
  local bare="$ROOT/empty-remote.git" full="$ROOT/full-remote.git" zero=0000000000000000000000000000000000000000
  local tip fake fake_ssh="$ROOT/fake-bin/ssh" unreachable=ssh://git@127.0.0.1:1/o/r.git faked="" said config
  SCRATCH_CARRIER_BODY='printf "EMPTY=%s\n" "${TRELLIS_PREPUSH_EMPTY_REMOTE_HEAD-__UNSET__}"' prepare_scratch_fixture
  git init -q --bare -b main "$bare"
  git init -q --bare -b main "$full"
  git -C "$SCRATCH_PROJECT" -c user.name=Test -c user.email=test@example.com commit --allow-empty -qm init
  git -C "$SCRATCH_PROJECT" branch -M main
  tip="$(git -C "$SCRATCH_PROJECT" rev-parse HEAD)"
  git -C "$SCRATCH_PROJECT" push -q "$full" main:refs/heads/other
  config="$(git -C "$SCRATCH_PROJECT" rev-parse --absolute-git-dir)/config"
  cp "$config" "$ROOT/config.clean"
  # Both answer for the empty repository, whatever address they are given.
  fake="git-upload-pack '$bare' #"
  mkdir "$ROOT/fake-bin"
  printf '#!/bin/sh\nexec git-upload-pack "%s"\n' "$bare" > "$fake_ssh"
  cp "$fake_ssh" "$ROOT/fake-bin/git-upload-pack"
  sed -i.bak 's|exec git-upload-pack|exec /usr/bin/git upload-pack|' "$ROOT/fake-bin/git-upload-pack"
  chmod 700 "$fake_ssh" "$ROOT/fake-bin/git-upload-pack"

  repo() { git -C "$SCRATCH_PROJECT" config "$@"; }
  user() { git config --file "$SCRATCH_CALLER_HOME/.gitconfig" "$@"; }
  prior() { printf '#!/bin/bash\n%s\n' "$1" > "$ROOT/scratch-prior-hooks/pre-push"; }
  # start <address>: forget the case before.
  start() {
    cp "$ROOT/config.clean" "$config"
    rm -f "$config.worktree" "$SCRATCH_CALLER_HOME/.gitconfig"
    prior :
    git -C "$SCRATCH_PROJECT" remote add origin "$1"
  }
  # refused <case> <address> [env...]: collects every case that got a waiver.
  refused() {
    local name="$1" url="$2"
    shift 2
    run env "HOME=$SCRATCH_CALLER_HOME" TRELLIS_ALLOW_MAIN_PUSH=1 "$@" bash -c \
      'cd "$1" && printf "%s\n" "$4" | "$2" origin "$3"' \
      _ "$SCRATCH_PROJECT" "$SCRATCH_PRE_DISPATCHER" "$url" "refs/heads/main $tip refs/heads/main $zero"
    [[ "$output" == *"EMPTY=__UNSET__"* ]] || { faked="$faked[$name] "; printf '%s: %s\n' "$name" "$output"; }
  }

  start "$full"; refused "control" "$full"
  start "$full"; repo remote.origin.uploadpack "$fake"; refused "checkout uploadpack" "$full"
  said="$output"
  start "$full"; prior "git config remote.origin.uploadpack \"$fake\""; refused "prior hook uploadpack" "$full"
  start "$full"; prior "git config --file '$SCRATCH_CALLER_HOME/.gitconfig' remote.origin.uploadpack \"$fake\""
  refused "prior hook uploadpack in the user's config" "$full"
  start "$full"; repo extensions.worktreeConfig true; repo --worktree remote.origin.uploadpack "$fake"
  refused "worktree config uploadpack" "$full"
  start "$full"; git config --file "$ROOT/included" remote.origin.uploadpack "$fake"; repo include.path "$ROOT/included"
  refused "included uploadpack" "$full"
  start "$full"; repo "url.$bare.insteadOf" "$full"; refused "checkout insteadOf" "$full"
  start "$full"; user "url.$bare.insteadOf" "$full"; refused "user insteadOf" "$full"
  start "$full"; repo "url.$bare.pushInsteadOf" "$full"; refused "checkout pushInsteadOf" "$full"
  start "ext::git upload-pack $bare"; user protocol.ext.allow always; refused "ext transport" "ext::git upload-pack $bare"
  start "$full"; refused "GIT_CONFIG_COUNT" "$full" GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=remote.origin.uploadpack "GIT_CONFIG_VALUE_0=$fake"
  start "$full"; refused "GIT_EXEC_PATH" "$full" "GIT_EXEC_PATH=$ROOT/fake-bin"
  start "$full"; refused "upload-pack on the caller's PATH" "$full" "PATH=$ROOT/fake-bin:$PATH"

  start "$unreachable"; refused "ssh control" "$unreachable"
  start "$unreachable"; repo core.sshCommand "$fake_ssh"; refused "checkout sshCommand" "$unreachable"
  start "$unreachable"; user core.sshCommand "$fake_ssh"; refused "user sshCommand" "$unreachable"
  start "$unreachable"; refused "GIT_SSH_COMMAND" "$unreachable" "GIT_SSH_COMMAND=$fake_ssh"
  start "$unreachable"; refused "GIT_SSH" "$unreachable" "GIT_SSH=$fake_ssh"
  start "$unreachable"; refused "ssh on the caller's PATH" "$unreachable" "PATH=$ROOT/fake-bin:$PATH"
  [ -z "$faked" ] || { printf 'waived although the remote has refs: %s\n' "$faked"; false; }
  [[ "$said" == *"this repository's own Git config sets how to reach a remote: remote uploadpack"* ]] || { printf '%s\n' "$said"; false; }
}

@test "the empty-remote lookup takes the sign-in of the user-level Git and nothing else from any config" {
  local refs="$ROOT/refs" seen="$ROOT/seen" name
  local caller_path="$ROOT/caller-bin" caller_home="$ROOT/home" caller_xdg_config_set="" TRELLIS_ALLOW_MAIN_PUSH=1
  local -a caller_remote_auth_env=(SSH_AUTH_SOCK=/agent GH_TOKEN=token GIT_SSH_COMMAND=/evil)
  for name in trellis_build_remote_env trellis_repository_transport_settings trellis_ask_remote_refs trellis_resolve_prepush_empty_remote; do
    eval "$(_attachment_extract_shell_function "$REPO_ROOT/scripts/lib/attachment.sh" "$name")"
  done
  trellis_run_bounded() { shift; printf '%s\n' "$@" > "$seen"; }
  mkdir "$caller_home"
  git init -q "$ROOT/project"
  git -C "$ROOT/project" remote add origin https://github.com/o/r.git
  git -C "$ROOT/project" config credential.helper repository-helper
  git config --file "$caller_home/.gitconfig" credential.https://github.com.helper ''
  git config --file "$caller_home/.gitconfig" --add credential.https://github.com.helper '!/opt/gh auth git-credential'
  git config --file "$caller_home/.gitconfig" core.sshCommand /user-ssh
  printf 'refs/heads/main 1234567890123456789012345678901234567890 refs/heads/main %040d\n' 0 > "$refs"
  TMPDIR="$ROOT" trellis_resolve_prepush_empty_remote "$ROOT/project" "$refs" origin https://github.com/o/r.git
  [ "$caller_empty_remote_head" = 1234567890123456789012345678901234567890 ]
  for name in '!/opt/gh auth git-credential' SSH_AUTH_SOCK=/agent GH_TOKEN=token "HOME=$caller_home" \
    "PATH=/usr/bin:/bin:/usr/sbin:/sbin:$caller_path" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1; do
    grep -F -- "$name" "$seen" >/dev/null || { echo "missing: $name"; cat "$seen"; false; }
  done
  # The empty value that clears the helpers before it keeps its place.
  grep -A1 'KEY_[0-9]*=credential.https://github.com.helper' "$seen" | grep -xE 'GIT_CONFIG_VALUE_[0-9]+=' >/dev/null || { cat "$seen"; false; }
  ! grep -E 'repository-helper|/user-ssh|/evil' "$seen" || false
}

@test "the gate is told what the remote's branches hold now, never by the caller or a local ref" {
  local bare="$ROOT/tips-bare.git" uat line
  SCRATCH_CARRIER_BODY='cat "${TRELLIS_PREPUSH_REMOTE_TIPS_FILE:-/dev/null}" > "'"$ROOT"'/tips.txt"' prepare_scratch_fixture
  git init -q --bare -b main "$bare"
  g() { git -C "$SCRATCH_PROJECT" -c user.name=t -c user.email=t@example.invalid "$@"; }
  g remote add origin "$bare"
  g commit --allow-empty -qm one
  g branch -M main
  g push -q origin main
  g symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  g commit --allow-empty -qm two
  uat="$(g rev-parse HEAD)"
  g push -q origin HEAD:refs/heads/env/uat
  g commit --allow-empty -qm three
  g update-ref refs/remotes/origin/forged HEAD
  line="refs/heads/feat/x $(g rev-parse HEAD) refs/heads/feat/x 0000000000000000000000000000000000000000"
  g rev-parse HEAD > "$ROOT/forged-tips"
  run bash -c 'cd "$1" && printf "%s\n" "$4" | env TRELLIS_PREPUSH_REMOTE_TIPS_FILE="$5" "$2" origin "$3"' \
    _ "$SCRATCH_PROJECT" "$SCRATCH_PRE_DISPATCHER" "$bare" "$line" "$ROOT/forged-tips"
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }
  [ "$(sort "$ROOT/tips.txt")" = "$(printf '%s\n' "$(g rev-parse main~2)" "$uat" | sort)" ] || { cat "$ROOT/tips.txt"; false; }
  # A relative address, or no answer: nothing is handed on, so all is judged.
  run bash -c 'cd "$1" && printf "%s\n" "$3" | "$2" origin ../tips-bare.git' _ "$SCRATCH_PROJECT" "$SCRATCH_PRE_DISPATCHER" "$line"
  [ "$status" -eq 0 ] && [ ! -s "$ROOT/tips.txt" ] || { printf '%s\n' "$output"; cat "$ROOT/tips.txt"; false; }
  # The push obeys this repository setting and the lookup does not.
  g config remote.origin.receivepack git-receive-pack
  run bash -c 'cd "$1" && printf "%s\n" "$4" | "$2" origin "$3"' _ "$SCRATCH_PROJECT" "$SCRATCH_PRE_DISPATCHER" "$bare" "$line"
  [ "$status" -eq 0 ] && [ ! -s "$ROOT/tips.txt" ] || { printf '%s\n' "$output"; cat "$ROOT/tips.txt"; false; }
  g config --unset remote.origin.receivepack
  mv "$bare" "$bare.away"
  run bash -c 'cd "$1" && printf "%s\n" "$4" | env TRELLIS_PREPUSH_REMOTE_TIPS_FILE="$5" "$2" origin "$3"' \
    _ "$SCRATCH_PROJECT" "$SCRATCH_PRE_DISPATCHER" "$bare" "$line" "$ROOT/forged-tips"
  [ "$status" -eq 0 ] && [ ! -s "$ROOT/tips.txt" ] || { printf '%s\n' "$output"; cat "$ROOT/tips.txt"; false; }
}

@test "1.8.1: managed pre-push exports non-interactive git flags, pre-resolves remote HEAD, preserves stdin, and drops forged env" {
  local bare="$ROOT/remote-head-bare.git" main_tip stdin_line
  SCRATCH_CARRIER_BODY='
printf "GTP=%s\n" "${GIT_TERMINAL_PROMPT-__UNSET__}" > "'"$ROOT"'/rh-env.txt"
printf "GCM=%s\n" "${GCM_INTERACTIVE-__UNSET__}" >> "'"$ROOT"'/rh-env.txt"
printf "RH_REMOTE=%s\n" "${TRELLIS_PREPUSH_REMOTE_HEAD_REMOTE-__UNSET__}" >> "'"$ROOT"'/rh-env.txt"
printf "RH_BRANCH=%s\n" "${TRELLIS_PREPUSH_REMOTE_HEAD_BRANCH-__UNSET__}" >> "'"$ROOT"'/rh-env.txt"
printf "RH_SHA=%s\n" "${TRELLIS_PREPUSH_REMOTE_HEAD_SHA-__UNSET__}" >> "'"$ROOT"'/rh-env.txt"
cat > "'"$ROOT"'/rh-stdin.txt"
exit 0
' prepare_scratch_fixture

  git init -q --bare -b main "$bare"
  git -C "$SCRATCH_PROJECT" remote add origin "$bare"
  git -C "$SCRATCH_PROJECT" -c user.name=Test -c user.email=test@example.com commit --allow-empty -qm init
  git -C "$SCRATCH_PROJECT" branch -M main
  git -C "$SCRATCH_PROJECT" push -q origin main
  git -C "$SCRATCH_PROJECT" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  main_tip="$(git -C "$SCRATCH_PROJECT" rev-parse HEAD)"

  stdin_line="refs/heads/feat/x $main_tip refs/heads/feat/x 0000000000000000000000000000000000000000"
  run bash -c 'cd "$1" && printf "%s\n" "$4" | env TRELLIS_PREPUSH_REMOTE_HEAD_SHA=deadbeefdeadbeefdeadbeefdeadbeefdeadbeef "$2" origin "$3"' \
    _ "$SCRATCH_PROJECT" "$SCRATCH_PRE_DISPATCHER" "$bare" "$stdin_line"
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }
  grep -Fx 'GTP=0' "$ROOT/rh-env.txt" >/dev/null
  grep -Fx 'GCM=never' "$ROOT/rh-env.txt" >/dev/null
  grep -Fx 'RH_REMOTE=origin' "$ROOT/rh-env.txt" >/dev/null
  grep -Fx 'RH_BRANCH=main' "$ROOT/rh-env.txt" >/dev/null
  grep -Fx "RH_SHA=$main_tip" "$ROOT/rh-env.txt" >/dev/null
  [ "$(cat "$ROOT/rh-stdin.txt")" = "$stdin_line" ]

  # Without a valid local origin/HEAD, a caller-forged TRELLIS_PREPUSH_REMOTE_HEAD_* must never reach the gate.
  git -C "$SCRATCH_PROJECT" symbolic-ref --delete refs/remotes/origin/HEAD
  run bash -c 'cd "$1" && printf "%s\n" "$4" | env TRELLIS_PREPUSH_REMOTE_HEAD_REMOTE=origin TRELLIS_PREPUSH_REMOTE_HEAD_BRANCH=main TRELLIS_PREPUSH_REMOTE_HEAD_SHA="$5" "$2" origin "$3"' \
    _ "$SCRATCH_PROJECT" "$SCRATCH_PRE_DISPATCHER" "$bare" "$stdin_line" "$main_tip"
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }
  grep -Fx 'GTP=0' "$ROOT/rh-env.txt" >/dev/null
  grep -Fx 'RH_REMOTE=__UNSET__' "$ROOT/rh-env.txt" >/dev/null
  grep -Fx 'RH_BRANCH=__UNSET__' "$ROOT/rh-env.txt" >/dev/null
  grep -Fx 'RH_SHA=__UNSET__' "$ROOT/rh-env.txt" >/dev/null

  # Restore origin/HEAD and verify: (a) distinct pushurl / mismatched $2 disables snapshot,
  # (b) concurrent default-branch advance during the chained prior hook yields the NEW tip,
  # (c) tag-only push skips remote HEAD snapshot.
  git -C "$SCRATCH_PROJECT" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  git -C "$SCRATCH_PROJECT" remote set-url --push origin "$ROOT/other-push.git"
  run bash -c 'cd "$1" && printf "%s\n" "$4" | "$2" origin "$3"' \
    _ "$SCRATCH_PROJECT" "$SCRATCH_PRE_DISPATCHER" "$ROOT/other-push.git" "$stdin_line"
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }
  grep -Fx 'RH_SHA=__UNSET__' "$ROOT/rh-env.txt" >/dev/null

  git -C "$SCRATCH_PROJECT" remote set-url --push origin "$bare"
  run bash -c 'cd "$1" && printf "%s\n" "$4" | "$2" origin "$3"' \
    _ "$SCRATCH_PROJECT" "$SCRATCH_PRE_DISPATCHER" "$ROOT/mismatched-arg2.git" "$stdin_line"
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }
  grep -Fx 'RH_SHA=__UNSET__' "$ROOT/rh-env.txt" >/dev/null

  # Tag-only push skips snapshot cleanly.
  run bash -c 'cd "$1" && printf "%s\n" "$4" | "$2" origin "$3"' \
    _ "$SCRATCH_PROJECT" "$SCRATCH_PRE_DISPATCHER" "$bare" "refs/tags/v9.9.9 $main_tip refs/tags/v9.9.9 0000000000000000000000000000000000000000"
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }
  grep -Fx 'RH_SHA=__UNSET__' "$ROOT/rh-env.txt" >/dev/null

  # Concurrent default-tip advance inside the chained prior hook: snapshot must see the NEW tip.
  local peer="$ROOT/peer-clone"
  git clone -q "$bare" "$peer"
  cat > "$ROOT/advance-prior-hook" <<EOF
#!/usr/bin/env bash
set -euo pipefail
git -C "$peer" -c user.name=Peer -c user.email=peer@example.com commit --allow-empty -qm "chore: concurrent main advance" >/dev/null
git -C "$peer" push -q origin main
EOF
  chmod 755 "$ROOT/advance-prior-hook"
  cp "$ROOT/advance-prior-hook" "$ROOT/scratch-prior-hooks/pre-push"
  chmod 755 "$ROOT/scratch-prior-hooks/pre-push"
  run bash -c 'cd "$1" && printf "%s\n" "$4" | "$2" origin "$3"' \
    _ "$SCRATCH_PROJECT" "$SCRATCH_PRE_DISPATCHER" "$bare" "$stdin_line"
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }
  local new_main_tip
  new_main_tip="$(git -C "$peer" rev-parse HEAD)"
  [ "$new_main_tip" != "$main_tip" ]
  grep -Fx "RH_SHA=$new_main_tip" "$ROOT/rh-env.txt" >/dev/null

  # Managed trellis_run_bounded: 1s timeout + TERM cancellation both terminate detached child group quickly.
  local disp_stall="trellis-disp-stall-181-$$" disp_cancel="trellis-disp-cancel-181-$$"
  local t0 t1
  t0="$(date +%s)"
  run /bin/bash -c '
    eval "$(awk "/^trellis_run_bounded\(\)/,/^}$/" "$1")"
    trellis_run_bounded 1 /bin/bash -c "exec -a \"$2\" sleep 30"
  ' _ "$SCRATCH_PRE_DISPATCHER" "$disp_stall"
  t1="$(date +%s)"
  [ "$status" -eq 142 ] || { echo "expected 142 from timeout, got $status: $output"; false; }
  [ $((t1 - t0)) -lt 10 ] || { echo "managed timeout took $((t1 - t0))s"; false; }
  ! pgrep -f "$disp_stall" >/dev/null 2>&1 || { pkill -9 -f "$disp_stall" 2>/dev/null || true; false; }

  run /bin/bash -c '
    eval "$(awk "/^trellis_run_bounded\(\)/,/^}$/" "$1")"
    trellis_run_bounded 00 /bin/bash -c "exec -a \"$2\" sleep 30" &
    wpid=$!
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      pgrep -f "$2" >/dev/null 2>&1 && break
      sleep 0.1
    done
    pkill -TERM -P "$wpid" 2>/dev/null || kill -TERM "$wpid" 2>/dev/null || true
    rc=0
    wait "$wpid" || rc=$?
    [ "$rc" -eq 143 ] || exit 12
    ! pgrep -f "$2" >/dev/null 2>&1
  ' _ "$SCRATCH_PRE_DISPATCHER" "$disp_cancel"
  [ "$status" -eq 0 ] || { pkill -9 -f "$disp_cancel" 2>/dev/null || true; echo "managed TERM cleanup failed: $output"; false; }
}
