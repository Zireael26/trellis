#!/usr/bin/env bats
# 1.5.1 perf: `release adopt` verifies each release once per adoption.
#
# release_store_locate is always captured with $(...), so the per-shell verify
# memo it records died with the capture and every payload_for/locate in one
# adoption re-ran the full release verify (eight full verifies of the same
# release per one-row adopt, ~67 of 95 s at large-checkout scale in bundle mode). The memo
# is the existing, documented one (release-store.sh): keyed on this shell's $$,
# the canonical release dir and sha256(release.json); the ACL refusal still
# runs on every call. These cases pin the count, and that a release changed
# after the first verify is still verified again and refused.

REPO_ROOT="$(CDPATH='' cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
# shellcheck source=helpers/release-fixture.bash
. "$REPO_ROOT/scripts/tests/helpers/release-fixture.bash"

setup_file() {
  RELEASE_FIXTURE_PROTOTYPE="$(release_fixture_canonical_dir "$BATS_FILE_TMPDIR")/prototype"
  mkdir -p "$RELEASE_FIXTURE_PROTOTYPE"
  RELEASE_FIXTURE_PROTOTYPE="$(release_fixture_canonical_dir "$RELEASE_FIXTURE_PROTOTYPE")"
  export RELEASE_FIXTURE_PROTOTYPE
  release_fixture_prototype_build "$RELEASE_FIXTURE_PROTOTYPE"
}

teardown_file() {
  chmod -R u+w "$RELEASE_FIXTURE_PROTOTYPE" 2>/dev/null || true
  rm -rf "$RELEASE_FIXTURE_PROTOTYPE"
}

setup() {
  export TRELLIS_ATTACH_POSTJOB=off
  SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/adopt-verify-once.XXXXXX")"
  SANDBOX="$(release_fixture_canonical_dir "$SANDBOX")"
  HOME="$SANDBOX/user"
  TRELLIS_HOME="$SANDBOX/trellis"
  PROJECT="$SANDBOX/project"
  export HOME TRELLIS_HOME
  release_fixture_prototype_clone "$RELEASE_FIXTURE_PROTOTYPE" "$SANDBOX"
  mkdir -p "$PROJECT"
  git -C "$PROJECT" init -q
  git -C "$PROJECT" config user.email fixture@example.invalid
  git -C "$PROJECT" config user.name Fixture
  git -C "$PROJECT" config commit.gpgsign false
  printf '{"schema_version":1,"project_id":"adopt-verify-once"}\n' > "$PROJECT/.trellis.json"
  git -C "$PROJECT" add .trellis.json
  git -C "$PROJECT" -c core.hooksPath=/dev/null commit -qm initial
  LAUNCHER="$HOME/.local/bin/trellis"
  PAYLOAD="$TRELLIS_HOME/releases/9.9.9/payload"
  BODY_LOG="$SANDBOX/verify-body.log"
  : > "$BODY_LOG"
}

teardown() {
  chmod -R u+w "$SANDBOX" 2>/dev/null || true
  rm -rf "$SANDBOX"
}

# Run `release adopt` from the installed payload's release.sh with the full
# release verify body counted. TRELLIS_RELEASE_BUNDLE_PRELOAD only defines the
# command; the entry gate still requires the installed payload path.
run_counted_adopt() {
  run env TRELLIS_RELEASE_CLEAN_ENV=1 TRELLIS_RELEASE_BUNDLE_PRELOAD=1 \
    TRELLIS_VERIFIED_PAYLOAD="$PAYLOAD" TRELLIS_VERIFIED_RELEASE_VERSION=9.9.9 \
    VERIFY_BODY_LOG="$BODY_LOG" PATH="/usr/bin:/bin:/usr/sbin:/sbin:$(dirname "$(command -v jq)")" \
    bash --noprofile --norc -c '
      . "$1/scripts/release.sh" || exit 90
      # The launcher bundle that runs `trellis release` carries no stamp program,
      # so there every locate is a full verify unless the memo answers.
      unset -f release_stamp_check
      definition="$(declare -f release_store_verify_path_body)" || exit 91
      eval "${definition/release_store_verify_path_body /real_release_store_verify_path_body }"
      release_store_verify_path_body() {
        printf "%s\n" "$1" >> "$VERIFY_BODY_LOG"
        real_release_store_verify_path_body "$@"
      }
      shift
      release_command_main "$@"
    ' _ "$PAYLOAD" adopt 9.9.9 --project adopt-verify-once
}

attach_project() {
  run "$LAUNCHER" attach --fleet personal "$PROJECT"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "release adopt runs the full release verify once for the one release it adopts" {
  attach_project
  run_counted_adopt
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  count="$(grep -c '/releases/9.9.9$' "$BODY_LOG" || true)"
  echo "# full verifies of 9.9.9 during adopt: $count" >&3
  [ "$count" -eq 1 ] || { cat "$BODY_LOG"; false; }
  [ "$(readlink "$PROJECT/.trellis/runtime")" = "$PAYLOAD" ] || false
}

@test "release adopt still refuses a release whose payload drifts after it was verified" {
  attach_project
  # A drifted payload file under the release refuses the adopt: the memo never
  # answers for a first verify, and the warm verify that fails is repeated by
  # the per-row call, which reports it.
  chmod u+w "$PAYLOAD/scripts" "$PAYLOAD/scripts/trellis"
  printf '# drift\n' >> "$PAYLOAD/scripts/trellis"
  run_counted_adopt
  [ "$status" -ne 0 ] || { echo "$output"; false; }
}

@test "adoption rechecks every render identity, mode, bytes, parent and owned value" {
  export TRELLIS_RELEASE_CLEAN_ENV=1 TRELLIS_RELEASE_BUNDLE_PRELOAD=1
  export TRELLIS_VERIFIED_PAYLOAD="$PAYLOAD" TRELLIS_VERIFIED_RELEASE_VERSION=9.9.9
  # Use the installed script and the real comparator, with physical paths.
  (
    . "$PAYLOAD/scripts/release.sh"
    root="$SANDBOX/root with spaces"
    mkdir -p "$root/settings"
    for leaf in source candidate settings/live; do
      printf '%s\n' '{"owned":true}' > "$root/$leaf"
      chmod 600 "$root/$leaf"
    done
    plan="$(jq -cn --arg root "$root" --arg sha "$(_attachment_hash "$root/source")" \
      --arg live "$(_attachment_fs_identity "$root/settings/live")" \
      --arg src "$(_attachment_fs_identity "$root/source")" \
      --arg dst "$(_attachment_fs_identity "$root/candidate")" '
      {row:{root:$root},renders:[{path:"settings/live",destination:($root+"/settings/live"),
        path_identity:$live,source:($root+"/source"),source_identity:$src,source_sha256:$sha,source_mode:"0600",
        candidate:($root+"/candidate"),candidate_identity:$dst,candidate_sha256:$sha,candidate_mode:"0600",
        render:{owned_keys:[{path:["owned"],value:true}]}}]}')"
    adoption_renders_match_source "$plan" || exit 1
    adoption_renders_match_source "$(jq '.renders[0].render.owned_keys[0].value = 1' <<< "$plan")" && exit 1
    chmod 644 "$root/source"
    adoption_renders_match_source "$plan" && exit 1
    chmod 600 "$root/source"
    mv "$root/settings" "$root/original"
    ln -s original "$root/settings"
    adoption_renders_match_source "$plan" && exit 1
    rm "$root/settings"
    mv "$root/original" "$root/settings"
    printf ' ' >> "$root/settings/live"
    adoption_renders_match_source "$plan" && exit 1
    cat "$root/source" > "$root/settings/live"
    adoption_renders_match_source "$plan" || exit 1
    mv "$root/candidate" "$root/saved"
    cp -p "$root/saved" "$root/candidate"
    adoption_renders_match_source "$plan" && exit 1
    python3() { echo called > "$SANDBOX/python"; return 1; }
    adoption_renders_match_source "$(jq '.renders = []' <<< "$plan")" || exit 1
    [ ! -e "$SANDBOX/python" ]
  )
}

@test "adoption joins each row batch, preserves order and refuses a missing or failed plan" {
  export TRELLIS_RELEASE_CLEAN_ENV=1 TRELLIS_RELEASE_BUNDLE_PRELOAD=1
  export TRELLIS_VERIFIED_PAYLOAD="$PAYLOAD" TRELLIS_VERIFIED_RELEASE_VERSION=9.9.9
  (
    . "$PAYLOAD/scripts/release.sh"
    work="$SANDBOX/stage"
    mkdir "$work"
    jq -cn 'range(1;5) | {fleet:"f",project_id:"project",id:.}' > "$work/rows"
    preflight_target() {
      # Let the second row complete before the first.
      if [ "$(jq .id <<< "$4")" = 1 ]; then sleep 0.1; fi
      jq -c --arg prefix "$6" '{row:.,prefix:$prefix}' <<< "$4"
    }
    adoption_check_rows prepare "$work/rows" "$TRELLIS_HOME" 9.9.9 "$PAYLOAD" "$work" "$work/plans" || exit 1
    jq -se 'map(.row.id) == [1,2,3,4] and (map(.prefix) | unique | length) == 4' "$work/plans" || exit 1
    plan_matches_old() {
      case "$(jq .row.id <<< "$2")" in
        1) return 3 ;;
        3) sleep 0.1; touch "$work/joined" ;;
        4) touch "$work/late" ;;
      esac
    }
    rc=0
    adoption_check_rows verify "$work/plans" "$TRELLIS_HOME" 9.9.9 "$PAYLOAD" "$work" "$work/plans" || rc=$?
    [ "$rc" = 3 ] && [ -f "$work/joined" ] && [ ! -e "$work/late" ] || exit 1
    plan_matches_old() {
      local id
      id="$(jq .row.id <<< "$2")"
      if [ "$id" = 1 ]; then sleep 0.1; fi
      echo "$id" >&2
      return 143
    }
    rc=0
    adoption_check_rows verify "$work/plans" "$TRELLIS_HOME" 9.9.9 "$PAYLOAD" "$work" "$work/plans" \
      2> "$work/errors" || rc=$?
    [ "$rc" = 5 ] && [ "$(cat "$work/errors")" = $'1\n2\n3' ] || exit 1
    preflight_target() { return 0; }
    rc=0
    adoption_check_rows prepare "$work/rows" "$TRELLIS_HOME" 9.9.9 "$PAYLOAD" "$work" "$work/empty" || rc=$?
    [ "$rc" = 4 ] && [ ! -s "$work/empty" ] || false
  )
}

@test "bulk adoption serializes registry lock acquisition through release, including failures" {
  export TRELLIS_RELEASE_CLEAN_ENV=1 TRELLIS_RELEASE_BUNDLE_PRELOAD=1
  export TRELLIS_VERIFIED_PAYLOAD="$PAYLOAD" TRELLIS_VERIFIED_RELEASE_VERSION=9.9.9
  (
    . "$PAYLOAD/scripts/release.sh"
    mkdir "$SANDBOX/queue"
    update_group_registry() (
      # Amplify both sides of the home lock pid window.
      mkdir "$SANDBOX/active" || return 1
      sleep 0.1
      trellis_home_prepare_home "$1" || return 1
      trellis_home_lock_acquire "$1" registry 0 || return 1
      sleep 0.1
      trellis_home_lock_release || return 1
      rmdir "$SANDBOX/active" || return 1
      return "$2"
    )
    adoption_commit_group "$TRELLIS_HOME" 4 9.9.9 "$SANDBOX/queue" &
    first=$!
    adoption_commit_group "$TRELLIS_HOME" 0 9.9.9 "$SANDBOX/queue" &
    second=$!
    a=0
    b=0
    wait "$first" || a=$?
    wait "$second" || b=$?
    [ "$a" = 4 ] && [ "$b" = 0 ] && [ ! -e "$SANDBOX/queue/writer" ] &&
      [ ! -e "$TRELLIS_HOME/locks/registry.lock" ]
  )
}

# Keep the real dispatcher, row batches, commit queue and rollback traps. Use
# two synthetic checkouts so the first wait is for the actual bulk worker.
bulk_signal_fixture() {
  export TRELLIS_RELEASE_CLEAN_ENV=1 TRELLIS_RELEASE_BUNDLE_PRELOAD=1
  export TRELLIS_VERIFIED_PAYLOAD="$PAYLOAD" TRELLIS_VERIFIED_RELEASE_VERSION=9.9.9
  . "$PAYLOAD/scripts/release.sh"
  mkdir "$SANDBOX/tmp"
  ln -s "$SANDBOX/tmp" "$SANDBOX/alias"
  export TMPDIR="$SANDBOX/alias/"
  release_home() { echo "$TRELLIS_HOME"; }
  release_store_locate() { echo "${PAYLOAD%/payload}"; }
  recover_adoptions() { :; }
  local_registry_list_json() {
    jq -cn '{entries:[("a","b") as $id | range(1;4) | {fleet:"f",project_id:$id,
      checkout_id:$id,worktree_id:.,kind:"worktree",availability:"available",
      status:"active",attachment_id:"attached"}]}'
  }
  adoption_checkout_lock_wait() { :; }
  _attachment_checkout_lock_release() { echo released >> "$SANDBOX/$checkout.log"; }
  preflight_target() { jq -c '{row:.,old_version:"1",renders:[]}' <<< "$4"; }
  plan_matches_old() { :; }
  apply_plan() { :; }
  apply_group_hooks() { :; }
  attachment_verify_adoption() { echo null; }
  rollback_group_hooks() { :; }
  rollback_plans() {
    [ -s "$1" ] && [ -d "$queue" ] && echo rolled-back >> "$SANDBOX/$checkout.log"
  }
  await_marker() {
    local i
    for ((i = 0; i < 500; i++)); do
      [ -s "$1" ] && return 0
      sleep 0.01
    done
    return 1
  }
  wait() {
    local result=0
    if [ "$1" != "${workers[0]:-}" ]; then builtin wait "$1"; return "$?"; fi
    await_marker "$SANDBOX/ready" || return 1
    kill -TERM "$1" || return 1
    echo "$1" > "$SANDBOX/signalled"
    builtin wait "$1" || result=$?
    # Take the observation at join, before the dispatcher removes scratch.
    if [ "${jobs[0]%/*}" = "$SANDBOX/tmp" ] && [ -d "${jobs[0]}" ] && [ -d "$queue" ]; then
      cp "$SANDBOX/a.log" "$SANDBOX/at-join"
    fi
    return "$result"
  }
}

@test "SIGTERM to a bulk worker during commit joins protected rollback before scratch removal" {
  (
    bulk_signal_fixture
    update_group_registry() {
      if [ "$checkout" = a ]; then
        # A separate shell reports its actual parent even on Bash 3.2,
        # where every Bash subshell shares the original shell's dollar PID.
        /bin/sh -c 'echo "$PPID"' > "$SANDBOX/ready"
        await_marker "$SANDBOX/signalled" || return 5
        [ -d "$queue/writer" ] && [ -s "$work/changed.jsonl" ] || return 5
      fi
      return 3
    }
    result=0
    adopt_registry 9.9.9 all '' '' || result=$?
    [ "$result" = 3 ] || exit 1
    cmp "$SANDBOX/ready" "$SANDBOX/signalled" || exit 1
    [ "$(cat "$SANDBOX/at-join")" = $'rolled-back\nreleased' ] || exit 1
    [ -z "$(ls -A "$SANDBOX/tmp")" ]
  )
}

@test "SIGTERM during row preflight drains children before journal removal and checkout unlock" {
  (
    bulk_signal_fixture
    mkdir -p "$TRELLIS_HOME/state/attachments/a"
    touch "$TRELLIS_HOME/state/attachments/a/"{1,2}.json
    preflight_target() {
      [ "$checkout" = a ] || return 3
      trap '[ -d "$work" ] && echo stopped >> "$SANDBOX/a.log"; exit 5' TERM
      echo ready > "$SANDBOX/row.$(jq .worktree_id <<< "$4")"
      if [ -s "$SANDBOX/row.1" ] && [ -s "$SANDBOX/row.2" ] && [ -s "$SANDBOX/row.3" ]; then
        echo ready > "$SANDBOX/ready"
      fi
      await_marker "$SANDBOX/never"
    }
    result=0
    adopt_registry 9.9.9 all '' '' || result=$?
    [ "$result" = 5 ] || exit 1
    [ "$(cat "$SANDBOX/at-join")" = $'stopped\nstopped\nstopped\nreleased' ] || exit 1
    [ ! -d "$TRELLIS_HOME/state/release-adoptions/a" ] || exit 1
    [ -z "$(ls -A "$SANDBOX/tmp")" ]
  )
}
