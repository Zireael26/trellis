#!/usr/bin/env bats
# Bulk selection and registry availability.
# Verbatim tests from release-store-original.txt (a2a8746e4).
load release-store-common
load helpers/release-fixture

setup_file() {
  # Bootstrap 0.0.0 once per file; every case gets its own physical copy.
  RELEASE_STORE_PROTOTYPE="$(cd "$BATS_FILE_TMPDIR" && pwd -P)/release-store-prototype"
  export RELEASE_STORE_PROTOTYPE
  release_store_prototype_build "$RELEASE_STORE_PROTOTYPE"
}

teardown_file() {
  [ -d "${RELEASE_STORE_PROTOTYPE:-}" ] || return 0
  find "$RELEASE_STORE_PROTOTYPE" -type d -exec chmod u+w {} + 2>/dev/null || true
  rm -rf "$RELEASE_STORE_PROTOTYPE"
}

setup() {
  # Match the original per-case machine; only part1 needs historical releases.
  export TRELLIS_ATTACH_POSTJOB=off
  GROUP_PLAN_CASE_LOCK_HELD=false
  SANDBOX="$(mktemp -d)"
  SANDBOX="$(cd "$SANDBOX" && pwd -P)"
  initialize_release_store_machine_from_prototype "$RELEASE_STORE_PROTOTYPE" || return 1
  RELEASE_PROCESS_PID_A=""
  RELEASE_PROCESS_PID_B=""
  RELEASE_PROCESS_STATUS=""
}

@test "partial bulk adoption updates available targets and reports unavailable selectors" {
  install_adoption_releases
  project="$SANDBOX/partial-available"
  make_portable_project "$project" partial-available
  attach_portable_project "$project" personal "$ADOPTION_VERSION_A"
  record_unavailable_root personal partial-unavailable "$SANDBOX/missing-checkout"

  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$RELEASE" \
    adopt "$ADOPTION_VERSION_B" --fleet personal
  [ "$status" -eq 0 ]
  [[ "$output" == *"unavailable adoption target remains explicit: personal/partial-unavailable"* ]] || { echo "$output"; false; }
  [[ "$output" == *"adopted: personal/partial-available"* ]] || { echo "$output"; false; }
  [ "$(readlink "$project/.trellis/runtime")" = "$ADOPTION_PAYLOAD_B" ]
  [ "$(jq -r '.release' "$(owner_for_root "$project")")" = "$ADOPTION_VERSION_B" ]
  [ "$(registry_release_for_root "$project")" = "$ADOPTION_VERSION_B" ]
}

@test "eligible failures outrank unavailable rows - managed anchor preflight dominates unavailable" {
  install_adoption_releases
  project="$SANDBOX/eligible-outrank"
  make_portable_project "$project" eligible-outrank
  attach_portable_project "$project" personal "$ADOPTION_VERSION_A"
  owner="$(owner_for_root "$project")"
  owner_before="$(cat "$owner")"
  managed="$(jq -r '.git_hooks.managed_hooks_path' "$owner")"
  # Make the eligible project's managed runtime state fail ownership/runtime
  # preflight without making its registry row unavailable. The unavailable
  # sibling remains report-only, so the eligible target's class 3 failure must
  # determine the command status. Corrupting the runtime anchor itself would
  # also fail preflight but would break the "runtime remains on A" invariant.
  [ -n "$managed" ]
  [ -f "$managed/release-payload" ]
  printf 'corrupted-payload\n' > "$managed/release-payload"
  chmod 600 "$managed/release-payload"
  record_unavailable_root personal unavailable-outrank "$SANDBOX/missing-unavailable-outrank"

  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$RELEASE" adopt "$ADOPTION_VERSION_B" --all
  [ "$status" -eq 3 ] || { echo "$output"; false; }
  [[ "$output" == *"attachment ownership/runtime preflight failed for personal/eligible-outrank"* ]] || { echo "$output"; false; }
  [[ "$output" == *"unavailable adoption target remains explicit: personal/unavailable-outrank"* ]] || { echo "$output"; false; }
  [ "$(grep -c "adopted:" <<<"$output")" -eq 0 ] || { echo "$output"; false; }
  [ "$(cat "$owner")" = "$owner_before" ]
  [ "$(readlink "$project/.trellis/runtime")" = "$ADOPTION_PAYLOAD_A" ]
  [ "$(registry_release_for_root "$project")" = "$ADOPTION_VERSION_A" ]
  [ "$(jq -r '.release' "$owner")" = "$ADOPTION_VERSION_A" ]
}

@test "bulk adoption commits a healthy target while an eligible sibling fails" {
  local failed healthy failed_owner failed_owner_before failed_managed healthy_owner
  install_adoption_releases

  # The failing project sorts first, proving a class-3 row does not suppress a
  # later eligible success. The final-state assertions also forbid batch-wide
  # rollback after the healthy row commits.
  failed="$SANDBOX/bulk-a-failed"
  make_portable_project "$failed" bulk-a-failed
  attach_portable_project "$failed" personal "$ADOPTION_VERSION_A"
  failed_owner="$(owner_for_root "$failed")"
  failed_owner_before="$(cat "$failed_owner")"
  failed_managed="$(jq -r '.git_hooks.managed_hooks_path' "$failed_owner")"
  [ -n "$failed_managed" ]
  [ -f "$failed_managed/release-payload" ]
  printf 'corrupted-payload\n' > "$failed_managed/release-payload"
  chmod 600 "$failed_managed/release-payload"

  healthy="$SANDBOX/bulk-z-healthy"
  make_portable_project "$healthy" bulk-z-healthy
  attach_portable_project "$healthy" personal "$ADOPTION_VERSION_A"
  healthy_owner="$(owner_for_root "$healthy")"

  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$RELEASE" \
    adopt "$ADOPTION_VERSION_B" --all

  [ "$status" -eq 3 ] || { echo "$output"; false; }
  [[ "$output" == *"attachment ownership/runtime preflight failed for personal/bulk-a-failed"* ]] ||
    { echo "$output"; false; }
  [[ "$output" == *"adopted: personal/bulk-z-healthy"* ]] || { echo "$output"; false; }
  [[ "$output" == *"attachment ownership/runtime preflight failed for personal/bulk-a-failed"*"adopted: personal/bulk-z-healthy"* ]] ||
    { echo "$output"; false; }
  [[ "$output" != *"adopted: personal/bulk-a-failed"* ]] || { echo "$output"; false; }

  [ "$(readlink "$healthy/.trellis/runtime")" = "$ADOPTION_PAYLOAD_B" ]
  [ "$(registry_release_for_root "$healthy")" = "$ADOPTION_VERSION_B" ]
  [ "$(jq -r '.release' "$healthy_owner")" = "$ADOPTION_VERSION_B" ]

  [ "$(readlink "$failed/.trellis/runtime")" = "$ADOPTION_PAYLOAD_A" ]
  [ "$(registry_release_for_root "$failed")" = "$ADOPTION_VERSION_A" ]
  [ "$(cat "$failed_owner")" = "$failed_owner_before" ]
}

@test "project-scoped unavailable rows stay report-only beside an eligible worktree" {
  local healthy failed managed owner owner_before
  install_adoption_releases

  healthy="$SANDBOX/project-mixed-healthy"
  make_portable_project "$healthy" project-mixed-healthy
  attach_portable_project "$healthy" personal "$ADOPTION_VERSION_A"
  record_unavailable_root personal project-mixed-healthy "$SANDBOX/missing-project-mixed-healthy"

  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$RELEASE" \
    adopt "$ADOPTION_VERSION_B" --project project-mixed-healthy

  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"unavailable adoption target remains explicit: personal/project-mixed-healthy"* ]] ||
    { echo "$output"; false; }
  [[ "$output" == *"adopted: personal/project-mixed-healthy"* ]] || { echo "$output"; false; }
  [ "$(readlink "$healthy/.trellis/runtime")" = "$ADOPTION_PAYLOAD_B" ]

  failed="$SANDBOX/project-mixed-failed"
  make_portable_project "$failed" project-mixed-failed
  attach_portable_project "$failed" personal "$ADOPTION_VERSION_A"
  owner="$(owner_for_root "$failed")"
  owner_before="$(cat "$owner")"
  managed="$(jq -r '.git_hooks.managed_hooks_path' "$owner")"
  printf 'corrupted-payload\n' > "$managed/release-payload"
  chmod 600 "$managed/release-payload"
  record_unavailable_root personal project-mixed-failed "$SANDBOX/missing-project-mixed-failed"

  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$RELEASE" \
    adopt "$ADOPTION_VERSION_B" --project project-mixed-failed

  [ "$status" -eq 3 ] || { echo "$output"; false; }
  [[ "$output" == *"unavailable adoption target remains explicit: personal/project-mixed-failed"* ]] ||
    { echo "$output"; false; }
  [[ "$output" == *"attachment ownership/runtime preflight failed for personal/project-mixed-failed"* ]] ||
    { echo "$output"; false; }
  [ "$(cat "$owner")" = "$owner_before" ]
  [ "$(readlink "$failed/.trellis/runtime")" = "$ADOPTION_PAYLOAD_A" ]
}

@test "a broken sibling row is refused while a healthy target adopts without rollback churn" {
  install_adoption_releases
  project="$SANDBOX/broken-sibling-healthy"
  make_portable_project "$project" broken-sibling-healthy
  attach_portable_project "$project" personal "$ADOPTION_VERSION_A"
  owner="$(owner_for_root "$project")"
  sibling="$(add_broken_registry_sibling personal broken-sibling "$ADOPTION_VERSION_A")"

  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$RELEASE" \
    adopt "$ADOPTION_VERSION_B" --fleet personal

  # Highest exit class: the broken row is a per-row state error, reported and
  # skipped, never adopted onto.
  [ "$status" -eq 4 ]
  [[ "$output" == *"adoption target failed local registry identity validation: personal/broken-sibling"* ]] || { echo "$output"; false; }
  [ "$(registry_release_for_root "$sibling")" = "$ADOPTION_VERSION_A" ]
  [ ! -e "$sibling/.trellis/runtime" ]

  # The healthy target committed and was never touched-then-restored. `adopted:`
  # is emitted only after update_group_registry succeeded; every rollback path
  # runs before that line and restores the anchor, the owner journal, and the
  # recorded release to version A. All three are on B.
  [[ "$output" == *"adopted: personal/broken-sibling-healthy"* ]] || { echo "$output"; false; }
  [ "$(readlink "$project/.trellis/runtime")" = "$ADOPTION_PAYLOAD_B" ]
  [ "$(jq -r '.release' "$owner")" = "$ADOPTION_VERSION_B" ]
  [ "$(jq -r '.status' "$owner")" = "committed" ]
  [ "$(registry_release_for_root "$project")" = "$ADOPTION_VERSION_B" ]
}

@test "bulk adoption skips a checkout inventory row instead of failing a healthy registry" {
  install_adoption_releases
  project="$SANDBOX/bulk-checkout-healthy"
  make_portable_project "$project" bulk-checkout-healthy
  attach_portable_project "$project" personal "$ADOPTION_VERSION_A"
  empty="$(add_empty_worktrees_checkout personal bulk-empty-checkout "$ADOPTION_VERSION_A")"
  [ -n "$empty" ]

  # A bulk selector sweeps the whole machine or the whole fleet. Handing the
  # inventory row to the explicit-target loop made `adopt --all` fail class 5 on
  # a registry with nothing wrong with it — one empty-worktrees checkout was
  # enough to block every adoption on the machine.
  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$RELEASE" adopt "$ADOPTION_VERSION_B" --all
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -qF 'skipping checkout inventory row with no registered worktree: personal/bulk-empty-checkout' <<<"$output"
  grep -qF 'adopted: personal/bulk-checkout-healthy' <<<"$output"
  [ "$(readlink "$project/.trellis/runtime")" = "$ADOPTION_PAYLOAD_B" ]
  [ ! -e "$empty/.trellis/runtime" ]

  # Explicitly naming the checkout-only project stays an honest refusal: there
  # is no worktree to adopt onto.
  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$RELEASE" \
    adopt "$ADOPTION_VERSION_B" --project bulk-empty-checkout
  [ "$status" -eq 5 ] || { echo "$output"; false; }
  grep -qF 'unavailable adoption target remains explicit: personal/bulk-empty-checkout' <<<"$output"
}

@test "a bulk selection of nothing but checkout inventory rows adopts nothing and exits 5" {
  install_adoption_releases
  empty="$(add_empty_worktrees_checkout personal only-empty-checkout "$ADOPTION_VERSION_A")"
  [ -n "$empty" ]

  # Skipping the inventory row is right; reporting SUCCESS for a run that
  # adopted nothing is not. The skip branch sets no status and the empty-groups
  # fallback (`${rc:-...}`) could never fire because `rc` is always set, so this
  # exited 0 over a selection with no adoptable target in it.
  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$RELEASE" adopt "$ADOPTION_VERSION_B" --all
  [ "$status" -eq 5 ] || { echo "$output"; false; }
  grep -qF 'skipping checkout inventory row with no registered worktree: personal/only-empty-checkout' <<<"$output"
  grep -qF 'no adoptable registered worktree matched the requested adoption selector' <<<"$output"
  [ "$(grep -cF 'adopted:' <<<"$output")" -eq 0 ]
  [ ! -e "$empty/.trellis/runtime" ]

  # Same verdict through the fleet selector, which shares the skip branch.
  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$RELEASE" adopt "$ADOPTION_VERSION_B" --fleet personal
  [ "$status" -eq 5 ] || { echo "$output"; false; }
  grep -qF 'no adoptable registered worktree matched the requested adoption selector' <<<"$output"
}

@test "a bulk unavailable checkout inventory row is reported without failing a healthy target" {
  install_adoption_releases
  project="$SANDBOX/bulk-checkout-guarded"
  make_portable_project "$project" bulk-checkout-guarded
  attach_portable_project "$project" personal "$ADOPTION_VERSION_A"
  empty="$(add_empty_worktrees_checkout personal bulk-unavailable-checkout "$ADOPTION_VERSION_A")"
  [ -n "$empty" ]
  # Present and correctly hashed, but not traversable: the row classifies
  # class-5 `unavailable`, exactly like the worktree case.
  chmod 600 "$empty"

  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$RELEASE" adopt "$ADOPTION_VERSION_B" --all
  chmod 700 "$empty"

  # Bulk unavailable rows are reported but do not contribute class 5; the
  # healthy target still adopts and the run succeeds.
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -qF 'unavailable checkout inventory row swept by the adoption selector: personal/bulk-unavailable-checkout' <<<"$output"
  # Per-row continuation: the healthy target still adopts.
  grep -qF 'adopted: personal/bulk-checkout-guarded' <<<"$output"
  [ "$(readlink "$project/.trellis/runtime")" = "$ADOPTION_PAYLOAD_B" ]
}

@test "adoption waits out a brief checkout-lock holder and names a lasting one" {
  install_adoption_releases
  project="$SANDBOX/lock-held-healthy"
  make_portable_project "$project" lock-held-healthy
  TRELLIS_ATTACH_POSTJOB=off attach_portable_project "$project" personal "$ADOPTION_VERSION_A"

  # The detached post-attach job takes the checkout lock for brief steps right
  # after every attach. An adopt landing in that window exited 3 with no
  # message, failing a healthy target. The holder lives until adopt has met
  # the held lock, then goes away the way the job does.
  sleep 300 &
  holder=$!
  stage_checkout_lock_holder "$project" "$holder"
  mkdir "$RELEASE_TEST_ADOPTION_BARRIER"
  : > "$RELEASE_TEST_ADOPTION_BARRIER/after-plan-validation.release"
  env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$RELEASE" adopt "$ADOPTION_VERSION_B" --all > "$SANDBOX/adopt.log" 2>&1 &
  RELEASE_PROCESS_PID_A=$!
  wait_for_release_barrier "$RELEASE_TEST_ADOPTION_BARRIER/checkout-lock-busy.ready" \
    "$RELEASE_PROCESS_PID_A" "$SANDBOX/adopt.log"
  kill "$holder"
  wait "$holder" 2>/dev/null || true
  wait_for_release_process "$RELEASE_PROCESS_PID_A"
  rm -rf "$RELEASE_TEST_ADOPTION_BARRIER"
  [ "$RELEASE_PROCESS_STATUS" -eq 0 ] || { cat "$SANDBOX/adopt.log"; false; }
  grep -qF 'adopted: personal/lock-held-healthy' "$SANDBOX/adopt.log"
  [ "$(readlink "$project/.trellis/runtime")" = "$ADOPTION_PAYLOAD_B" ]

  # The wait is bounded (300 s; the fixture shortens it to 2 s): a holder that
  # outlives it is refused by name, and the target keeps its release.
  sleep 30 &
  holder=$!
  stage_checkout_lock_holder "$project" "$holder"
  mkdir "$RELEASE_TEST_ADOPTION_BARRIER"
  : > "$RELEASE_TEST_ADOPTION_BARRIER/after-plan-validation.release"
  : > "$RELEASE_TEST_ADOPTION_BARRIER/short-lock-wait"
  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$RELEASE" adopt "$ADOPTION_VERSION_A" --all
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  rm -rf "$RELEASE_TEST_ADOPTION_BARRIER"
  [ "$status" -eq 3 ] || { echo "$output"; false; }
  grep -qF 'another Trellis operation still holds the checkout lock' <<<"$output"
  [ "$(readlink "$project/.trellis/runtime")" = "$ADOPTION_PAYLOAD_B" ]
}

@test "a project-scoped adoption still reports a drifted row outside the selection" {
  install_adoption_releases
  project="$SANDBOX/scoped-adopt-healthy"
  make_portable_project "$project" scoped-adopt-healthy
  attach_portable_project "$project" personal "$ADOPTION_VERSION_A"
  sibling="$(add_broken_registry_sibling personal scoped-adopt-broken "$ADOPTION_VERSION_A")"

  # The adoption selector decides what is ADOPTED, never what counts toward the
  # exit class: a scoped adopt over a healthy project used to succeed with
  # exit 0 over a registry it had just listed as corrupt.
  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$RELEASE" \
    adopt "$ADOPTION_VERSION_B" --project scoped-adopt-healthy
  [ "$status" -eq 4 ] || { echo "$output"; false; }
  grep -qF 'registry row outside the adoption selector failed local registry identity validation: personal/scoped-adopt-broken' <<<"$output"
  # Selection still limits PROCESSING: the healthy target adopted, the drifted
  # row was never touched.
  grep -qF 'adopted: personal/scoped-adopt-healthy' <<<"$output"
  [ "$(readlink "$project/.trellis/runtime")" = "$ADOPTION_PAYLOAD_B" ]
  [ "$(registry_release_for_root "$sibling")" = "$ADOPTION_VERSION_A" ]
}

@test "an unreadable registered root stays a class-5 unavailable row without failing healthy bulk adoption" {
  install_adoption_releases
  healthy="$SANDBOX/class5-healthy"
  blocked="$SANDBOX/class5-blocked"
  make_portable_project "$healthy" class5-healthy
  make_portable_project "$blocked" class5-blocked
  attach_portable_project "$healthy" personal "$ADOPTION_VERSION_A"
  attach_portable_project "$blocked" personal "$ADOPTION_VERSION_A"
  # Present and correctly hashed, but not traversable: canonicalizing the root
  # fails with the environment class (5). That must classify the row unavailable
  # — the class-5 word in the availability vocabulary — and never collapse into
  # identity_error, which is the class-4 word for registry corruption.
  chmod 600 "$blocked"

  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$RELEASE" \
    adopt "$ADOPTION_VERSION_B" --fleet personal
  chmod 700 "$blocked"

  [ "$status" -eq 0 ]
  [[ "$output" == *"unavailable adoption target remains explicit: personal/class5-blocked"* ]] || { echo "$output"; false; }
  [[ "$output" != *"identity validation: personal/class5-blocked"* ]] || { echo "$output"; false; }
  [[ "$output" == *"adopted: personal/class5-healthy"* ]] || { echo "$output"; false; }
  [ "$(readlink "$healthy/.trellis/runtime")" = "$ADOPTION_PAYLOAD_B" ]
  [ "$(registry_release_for_root "$healthy")" = "$ADOPTION_VERSION_B" ]
}

@test "a detached or excluded checkout inventory row is reported, not silently skipped" {
  install_adoption_releases
  empty="$(add_empty_worktrees_checkout personal status-empty-checkout "$ADOPTION_VERSION_A")"
  [ -n "$empty" ]
  registry="$TRELLIS_HOME_FIX/registry.json"

  # DETACHED. The row is reachable and correctly hashed, so its availability is
  # `available` and only its STATUS disqualifies it. The worktree branch refuses
  # exactly this triple — availability, status, exclusion — but the checkout
  # branch tested `status = unavailable` alone, so a detached empty checkout
  # swept by `--all` was announced as a benign skip carrying no class at all.
  jq '.projects["personal/status-empty-checkout"].status = "detached"' \
    "$registry" > "$registry.next"
  mv -f "$registry.next" "$registry"
  chmod 600 "$registry"

  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$RELEASE" adopt "$ADOPTION_VERSION_B" --all
  [ "$status" -eq 5 ] || { echo "$output"; false; }
  grep -qF 'unavailable checkout inventory row swept by the adoption selector: personal/status-empty-checkout' <<<"$output"
  [ "$(grep -cF 'skipping checkout inventory row' <<<"$output")" -eq 0 ]

  # EXCLUDED, active again: the other half of the same predicate, and the other
  # word the old guard could not see.
  jq '.projects["personal/status-empty-checkout"] |= (.status = "active" | .metadata.legacy.blacklisted = true)' \
    "$registry" > "$registry.next"
  mv -f "$registry.next" "$registry"
  chmod 600 "$registry"

  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$RELEASE" adopt "$ADOPTION_VERSION_B" --all
  [ "$status" -eq 5 ] || { echo "$output"; false; }
  grep -qF 'unavailable checkout inventory row swept by the adoption selector: personal/status-empty-checkout' <<<"$output"
  [ "$(grep -cF 'skipping checkout inventory row' <<<"$output")" -eq 0 ]
  [ ! -e "$empty/.trellis/runtime" ]
}

@test "multi-worktree adoption skips a detached sibling worktree and adopts attached siblings" {
  local main linked main_owner
  install_adoption_releases
  main="$SANDBOX/multi-detached-main"
  linked="$SANDBOX/multi-detached-linked"
  make_portable_project "$main" multi-detached
  git -C "$main" worktree add -q -b linked "$linked"
  attach_portable_project "$main" personal "$ADOPTION_VERSION_A"
  attach_portable_project "$linked" personal "$ADOPTION_VERSION_A"

  # Detaching one worktree clears only that worktree's attachment_id while
  # keeping the project active for the still-attached sibling; the directory
  # stays on disk and remains an available registry row.
  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$ATTACH" \
    detach --home "$TRELLIS_HOME_FIX" "$linked"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -d "$linked" ]
  [ ! -e "$linked/.trellis/runtime" ] && [ ! -L "$linked/.trellis/runtime" ] || false
  jq -e --arg main "$main" --arg linked "$linked" '
    .projects["personal/multi-detached"] as $p
    | $p.status == "active"
    and ([ $p.checkouts[].worktrees[] | select(.root == $main and (.attachment_id | type == "string")) ] | length == 1)
    and ([ $p.checkouts[].worktrees[] | select(.root == $linked and (has("attachment_id") | not)) ] | length == 1)
  ' "$TRELLIS_HOME_FIX/registry.json" >/dev/null

  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$RELEASE" \
    adopt "$ADOPTION_VERSION_B" --project multi-detached
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -qF "skipping detached worktree row: personal/multi-detached (root: $linked," <<<"$output"
  grep -qF 'adopted: personal/multi-detached' <<<"$output"
  main_owner="$(owner_for_root "$main")"
  [ "$(readlink "$main/.trellis/runtime")" = "$ADOPTION_PAYLOAD_B" ]
  [ "$(jq -r '.release' "$main_owner")" = "$ADOPTION_VERSION_B" ]
  [ "$(registry_release_for_root "$main")" = "$ADOPTION_VERSION_B" ]
  [ ! -e "$linked/.trellis/runtime" ] && [ ! -L "$linked/.trellis/runtime" ] || false
  ! owner_for_root "$linked"

  # Bulk `--all` follows the same contract on the active multi-worktree project.
  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$RELEASE" \
    adopt "$ADOPTION_VERSION_A" --all
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -qF "skipping detached worktree row: personal/multi-detached (root: $linked," <<<"$output"
  grep -qF 'adopted: personal/multi-detached' <<<"$output"
  [ "$(readlink "$main/.trellis/runtime")" = "$ADOPTION_PAYLOAD_A" ]
  [ "$(registry_release_for_root "$main")" = "$ADOPTION_VERSION_A" ]
  [ ! -e "$linked/.trellis/runtime" ] && [ ! -L "$linked/.trellis/runtime" ]
}

@test "adoption still fails closed on corrupt detached-looking rows and zero-adoptable projects" {
  local main linked registry linked_owner linked_backup
  install_adoption_releases
  main="$SANDBOX/corrupt-detached-main"
  linked="$SANDBOX/corrupt-detached-linked"
  make_portable_project "$main" corrupt-detached
  git -C "$main" worktree add -q -b linked "$linked"
  attach_portable_project "$main" personal "$ADOPTION_VERSION_A"
  attach_portable_project "$linked" personal "$ADOPTION_VERSION_A"
  registry="$TRELLIS_HOME_FIX/registry.json"
  cp "$registry" "$SANDBOX/registry.before.json"
  linked_owner="$(owner_for_root "$linked")"
  linked_backup="$SANDBOX/linked.owner.json"
  cp "$linked_owner" "$linked_backup"

  # 1) Orphan owner: registry attachment_id stripped while owner record remains.
  jq --arg linked "$linked" '
    .projects["personal/corrupt-detached"].checkouts |= with_entries(
      .value.worktrees |= with_entries(
        if .value.root == $linked then .value |= del(.attachment_id) else . end))
  ' "$SANDBOX/registry.before.json" > "$registry.next"
  mv -f "$registry.next" "$registry"
  chmod 600 "$registry"

  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$RELEASE" \
    adopt "$ADOPTION_VERSION_B" --project corrupt-detached
  [ "$status" -eq 4 ] || { echo "$output"; false; }
  grep -qF 'attachment ownership/runtime preflight failed for personal/corrupt-detached' <<<"$output"
  [ "$(grep -cF 'skipping detached worktree row:' <<<"$output")" -eq 0 ]
  [ "$(grep -cF 'adopted:' <<<"$output")" -eq 0 ]
  [ "$(readlink "$main/.trellis/runtime")" = "$ADOPTION_PAYLOAD_A" ]

  # 2) Missing owner on an attached row: attachment_id present, owner deleted.
  cp "$SANDBOX/registry.before.json" "$registry"
  chmod 600 "$registry"
  rm -f "$linked_owner"

  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$RELEASE" \
    adopt "$ADOPTION_VERSION_B" --project corrupt-detached
  [ "$status" -eq 5 ] || { echo "$output"; false; }
  grep -qF 'attachment ownership/runtime preflight failed for personal/corrupt-detached' <<<"$output"
  [ "$(grep -cF 'skipping detached worktree row:' <<<"$output")" -eq 0 ]
  [ "$(grep -cF 'adopted:' <<<"$output")" -eq 0 ]
  [ "$(readlink "$main/.trellis/runtime")" = "$ADOPTION_PAYLOAD_A" ]

  # 3) Zero adoptable worktrees remaining: both cleanly detached, even if
  # project status were still recorded active, must exit 5 and adopt nothing.
  cp "$linked_backup" "$linked_owner"
  chmod 600 "$linked_owner"
  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$ATTACH" \
    detach --home "$TRELLIS_HOME_FIX" "$linked"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$ATTACH" \
    detach --home "$TRELLIS_HOME_FIX" "$main"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  jq '.projects["personal/corrupt-detached"].status = "active"' \
    "$registry" > "$registry.next"
  mv -f "$registry.next" "$registry"
  chmod 600 "$registry"

  run env TRELLIS_HOME="$TRELLIS_HOME_FIX" bash "$RELEASE" \
    adopt "$ADOPTION_VERSION_B" --project corrupt-detached
  [ "$status" -eq 5 ] || { echo "$output"; false; }
  grep -qF 'skipping detached worktree row: personal/corrupt-detached' <<<"$output"
  grep -qF 'no adoptable registered worktree matched the requested adoption selector' <<<"$output"
  [ "$(grep -cF 'adopted:' <<<"$output")" -eq 0 ]
}

# Shared scaffold sections below; existing tests above remain unchanged.
# BEGIN LANE A0
# END LANE A0

# BEGIN LANE A1
# END LANE A1

# BEGIN LANE A2
# END LANE A2

# BEGIN LANE A3
# END LANE A3

# BEGIN LANE A4
# END LANE A4

# BEGIN LANE B1
# END LANE B1

# BEGIN LANE B2
# END LANE B2

# BEGIN LANE B3
# END LANE B3

# BEGIN LANE B4
# END LANE B4

# BEGIN LANE B5
# END LANE B5

# BEGIN LANE B6
# END LANE B6

# BEGIN LANE B7
# END LANE B7

# BEGIN LANE B8
# END LANE B8

# BEGIN LANE B9
# END LANE B9

# BEGIN LANE B10
# END LANE B10

# BEGIN LANE B11
# END LANE B11

# BEGIN LANE C0
# END LANE C0

# BEGIN LANE C1
# END LANE C1

# BEGIN LANE C2
# END LANE C2

# BEGIN LANE C3
# END LANE C3

# BEGIN LANE C4
# END LANE C4

# BEGIN LANE serial-tail
# END LANE serial-tail
