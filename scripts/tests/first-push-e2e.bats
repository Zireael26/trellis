#!/usr/bin/env bats
# One owner's first push of main to an empty repository, from the generated
# managed pre-push hook to the refs on the remote: a real release payload, a
# real attachment record and a real `git push`. No row of the gate is stubbed.

REPO_ROOT="$(CDPATH='' cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
load helpers/release-fixture

teardown() {
  [ -n "${SANDBOX:-}" ] || return 0
  fixture_clone_remove_partial "$SANDBOX"
}

@test "the owner's first push to an empty repository succeeds, and a second direct push is refused" {
  local first
  SANDBOX="$(release_fixture_canonical_dir "$BATS_TEST_TMPDIR")/machine"
  mkdir "$SANDBOX"
  export HOME="$SANDBOX/user" TRELLIS_HOME="$SANDBOX/trellis" GIT_CONFIG_NOSYSTEM=1
  mkdir -p "$SANDBOX/release"
  release_fixture_bootstrap "$HOME" "$TRELLIS_HOME" "$SANDBOX"
  cp -R "$REPO_ROOT/core-rules" "$REPO_ROOT/scripts" "$REPO_ROOT/trellis.config.json" "$SANDBOX/release/"
  # A 9.9.9 fixture cannot carry the native manifest (see release-fixture.bash).
  rm -rf "$SANDBOX/release/core-rules/native"
  printf '9.9.9\n' > "$SANDBOX/release/core-rules/VERSION"
  release_fixture_install "$HOME" "$TRELLIS_HOME" 9.9.9 "$SANDBOX/release"
  git config --global user.name Fixture
  git config --global user.email fixture@example.invalid
  local project="$SANDBOX/project" remote="$SANDBOX/remote.git"
  git init -q --bare -b main "$remote"
  git init -q -b main "$project"
  printf '# Fixture\n' > "$project/README.md"
  git -C "$project" add README.md
  git -C "$project" commit -qm 'docs: add the readme'
  first="$(git -C "$project" rev-parse HEAD)"
  git -C "$project" remote add origin "$remote"
  # Attaching needs the manifest, but a first push may not carry gate config.
  printf '{"schema_version":1,"project_id":"first-push"}\n' > "$project/.trellis.json"
  run env TRELLIS_ATTACH_POSTJOB=off "$TRELLIS_HOME/releases/9.9.9/payload/scripts/attach-project.sh" attach \
    --home "$TRELLIS_HOME" --fleet personal --release 9.9.9 --harness claude "$project"
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }

  # Without the owner's override main stays closed, empty remote or not.
  run env -u TRELLIS_ALLOW_MAIN_PUSH git -C "$project" push origin main
  [ "$status" -ne 0 ] || { printf '%s\n' "$output"; false; }
  [[ "$output" == *"Direct push to refs/heads/main blocked by Trellis policy"* ]] || { printf '%s\n' "$output"; false; }
  [ -z "$(git -C "$remote" for-each-ref)" ]

  run env TRELLIS_ALLOW_MAIN_PUSH=1 git -C "$project" push origin main
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }
  [[ "$output" == *"open-PR rule waived: "*"this first push of $first can have no pull request"* ]] || { printf '%s\n' "$output"; false; }
  [[ "$output" == *"Review:            ➖ n/a — waived (first push to an empty repository)"* ]] || { printf '%s\n' "$output"; false; }
  # The attachment record is real: this row fails without a valid one.
  [[ "$output" == *"Bypass markers:    ✅ pass"* ]] || { printf '%s\n' "$output"; false; }
  [ "$(git -C "$remote" for-each-ref --format='%(refname) %(objectname)')" = "refs/heads/main $first" ]

  # The remote has refs now, so the same override no longer waives the PR.
  git -C "$project" commit -q --allow-empty -m 'docs: second change'
  run env TRELLIS_ALLOW_MAIN_PUSH=1 git -C "$project" push origin main
  [ "$status" -ne 0 ] || { printf '%s\n' "$output"; false; }
  [[ "$output" != *"open-PR rule waived"* ]] || { printf '%s\n' "$output"; false; }
  [[ "$output" == *"Review:            ❌ fail"*"Overall: BLOCKED"* ]] || { printf '%s\n' "$output"; false; }
  [ "$(git -C "$remote" rev-parse refs/heads/main)" = "$first" ]
}
