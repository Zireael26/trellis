#!/usr/bin/env bats
# `trellis recover --discard-orphan-owner WORKTREE_ID SURVIVING_CHECKOUT_PATH`
# retires the owner record of a worktree that was removed with
# `git worktree remove` while Trellis state was left alone (an out-of-band
# linked worktree removal). Detach refuses a self-consistent missing-root record as
# owner-root-missing (and tampered/corrupt ones as owner-record-invalid).
# Doctor names it and the retire command only when the record is valid and
# canonical; the retire archives the record and clears only its registry
# attachment ID. Present/still-listed roots, unsafe symlinks, conflicts, and
# malformed records are refused with the record, registry and archive untouched.
REPO_ROOT="$(CDPATH= cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
ATTACH="$REPO_ROOT/scripts/attach-project.sh"
DOCTOR="$REPO_ROOT/scripts/doctor.sh"
load helpers/release-fixture

setup_file() {
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
  mkdir -p "$BATS_FILE_TMPDIR/prototype"
  release_fixture_prototype_build "$(CDPATH= cd "$BATS_FILE_TMPDIR/prototype" && pwd -P)"
}

teardown_file() {
  [ ! -d "$BATS_FILE_TMPDIR/prototype" ] || chmod -R u+w "$BATS_FILE_TMPDIR/prototype"
}

setup() {
  ROOT="$BATS_TEST_TMPDIR/fixture"
  mkdir -p "$ROOT"
  ROOT="$(CDPATH= cd "$ROOT" && pwd -P)"
  release_fixture_prototype_clone "$BATS_FILE_TMPDIR/prototype" "$ROOT"
  export HOME="$ROOT/user" TRELLIS_HOME="$ROOT/trellis"
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 TRELLIS_ATTACH_POSTJOB=off
  PROJECT="$ROOT/surviving project"
  WT="$ROOT/removed worktree"
  mkdir -p "$PROJECT"
  git -C "$PROJECT" -c core.hooksPath=/dev/null init -q -b main
  printf '{"schema_version":1,"project_id":"orphan-fixture"}\n' > "$PROJECT/.trellis.json"
  git -C "$PROJECT" add .trellis.json
  git -C "$PROJECT" -c core.hooksPath=/dev/null -c user.name=fixture -c user.email=fixture@example.invalid commit -qm seed
  run "$ATTACH" attach --home "$TRELLIS_HOME" --fleet personal --release 9.9.9 --harness claude "$PROJECT"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  git -C "$PROJECT" worktree add -q -b removed "$WT"
  run "$ATTACH" attach --home "$TRELLIS_HOME" --fleet personal --release 9.9.9 --harness claude "$WT"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  source "$ATTACH"
  set +u
  IDENTITY="$(local_registry_identity_for_root "$PROJECT")"
  CHECKOUT="$(printf '%s\n' "$IDENTITY" | jq -r .checkout_id)"
  MAIN_OWNER="$TRELLIS_HOME/state/attachments/$CHECKOUT/$(printf '%s\n' "$IDENTITY" | jq -r .worktree_id).json"
  WT_ID="$(_attachment_hash_text "$WT")"
  WT_OWNER="$TRELLIS_HOME/state/attachments/$CHECKOUT/$WT_ID.json"
  [ -f "$WT_OWNER" ] || return 1
  [ "$(jq -r '.exclude.managed_by_attachment' "$WT_OWNER")" = false ] || return 1
  WT_SHA="$(_attachment_hash "$WT_OWNER")"
  WT_ATTACHMENT="$(jq -r '.attachment_id' "$WT_OWNER")"
  MAIN_SHA="$(_attachment_hash "$MAIN_OWNER")"
  EXCLUDE="$(printf '%s\n' "$IDENTITY" | jq -r .git_common_dir)/info/exclude"
  EXCLUDE_SHA="$(_attachment_hash "$EXCLUDE")"
}

teardown() {
  [ ! -d "${ROOT:-}" ] || chmod -R u+w "$ROOT"
}

# Out-of-band removal shape: Git removes the worktree; nothing touches Trellis state, so the
# owner record and the registry row's attachment ID both stay behind.
remove_worktree() {
  git -C "$PROJECT" worktree remove --force "$WT"
  [ ! -e "$WT" ]
}

registry_attachment() {
  jq -r --arg c "$CHECKOUT" --arg w "$WT_ID" \
    '.projects["personal/orphan-fixture"].checkouts[$c].worktrees[$w].attachment_id // "none"' "$TRELLIS_HOME/registry.json"
}

archive_for() {
  local entry
  for entry in "$TRELLIS_HOME/backups/stale-owner-records-"*/"$WT_ID.json"; do
    [ ! -f "$entry" ] || printf '%s\n' "$entry"
  done
}

run_retire() {
  run "$ATTACH" recover --home "$TRELLIS_HOME" --discard-orphan-owner "$WT_ID" "$PROJECT"
}

assert_refused_untouched() {
  local before registry_before
  before="$(_attachment_hash "$WT_OWNER")"
  registry_before="$(_attachment_hash "$TRELLIS_HOME/registry.json")"
  run_retire
  [ "$status" -ne 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"orphan owner retire refused: $1"* ]] || { echo "$output"; return 1; }
  [ "$(_attachment_hash "$WT_OWNER")" = "$before" ]
  [ "$(_attachment_hash "$TRELLIS_HOME/registry.json")" = "$registry_before" ]
  [ -z "$(archive_for)" ]
  [ "$(_attachment_hash "$MAIN_OWNER")" = "$MAIN_SHA" ]
  [ "$(_attachment_hash "$EXCLUDE")" = "$EXCLUDE_SHA" ]
}

@test "doctor names a removed worktree's owner record and the supported retire command" {
  remove_worktree
  run env -u TRELLIS_CONFIG HOME="$HOME" TRELLIS_HOME="$TRELLIS_HOME" bash "$DOCTOR"
  [[ "$output" == *"⚠ orphan-owner-record $WT_OWNER (worktree_root $WT missing)"* ]] || { echo "$output"; false; }
  [[ "$output" == *"retire it with: trellis recover --discard-orphan-owner $WT_ID $(printf '%q' "$PROJECT")"* ]] || { echo "$output"; false; }
}

@test "recover --discard-orphan-owner archives the record and clears only its registry attachment ID" {
  remove_worktree
  [ "$(registry_attachment)" = "$WT_ATTACHMENT" ]
  run_retire
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  archived="$(archive_for)"
  [ -n "$archived" ]
  [[ "$output" == "archived orphan owner record: $archived" ]] || { echo "$output"; false; }
  [ ! -e "$WT_OWNER" ]
  [ "$(_attachment_hash "$archived")" = "$WT_SHA" ]
  [ "$(_attachment_mode "$archived")" = 600 ]
  [ "$(registry_attachment)" = none ]
  [ "$(jq -r --arg c "$CHECKOUT" --arg w "$WT_ID" \
    '.projects["personal/orphan-fixture"].checkouts[$c].worktrees[$w].root' "$TRELLIS_HOME/registry.json")" = "$WT" ]
  [ "$(_attachment_hash "$MAIN_OWNER")" = "$MAIN_SHA" ]
  [ "$(_attachment_hash "$EXCLUDE")" = "$EXCLUDE_SHA" ]
  run env -u TRELLIS_CONFIG HOME="$HOME" TRELLIS_HOME="$TRELLIS_HOME" bash "$DOCTOR"
  [[ "$output" != *"orphan-owner-record $WT_OWNER"* ]] || { echo "$output"; false; }
}

# Attach retires the record itself (n9b): the same checks, archive and registry
# change as recover, and nothing left locked.
add_next_worktree() {
  NEXT="$ROOT/next worktree"
  git -C "$PROJECT" -c core.hooksPath=/dev/null worktree add -q -b next "$NEXT"
}

run_attach_next() {
  run "$ATTACH" attach --home "$TRELLIS_HOME" --fleet personal --release 9.9.9 --harness claude "$NEXT"
}

assert_retired_once() {
  local archived
  archived="$(archive_for)"
  [ -n "$archived" ] || { echo "$output"; return 1; }
  [[ "$output" == *"worktree $(printf %q "$WT") was removed; archived orphan owner record: $archived"* ]] || { echo "$output"; return 1; }
  [ "$(printf '%s\n' "$output" | grep -c 'archived orphan owner record')" -eq 1 ]
  [ ! -e "$WT_OWNER" ]
  [ "$(_attachment_hash "$archived")" = "$WT_SHA" ]
  [ "$(_attachment_mode "$archived")" = 600 ]
  [ "$(registry_attachment)" = none ]
  [ "$(_attachment_hash "$MAIN_OWNER")" = "$MAIN_SHA" ]
}

assert_attach_keeps() {
  local record="$1" before registry_before
  before="$(_attachment_hash "$record")"
  registry_before="$(_attachment_hash "$TRELLIS_HOME/registry.json")"
  run_attach_next
  [ "$status" -eq 3 ] || { echo "$2: $status $output"; return 1; }
  [[ "$output" == *"$3"* && "$output" != *archived* ]] || { echo "$2: $output"; return 1; }
  [ "$(_attachment_hash "$record")" = "$before" ]
  [ "$(_attachment_hash "$TRELLIS_HOME/registry.json")" = "$registry_before" ]
  [ ! -d "$TRELLIS_HOME/backups" ] || [ -z "$(find "$TRELLIS_HOME/backups" -name '*.json')" ]
}

@test "attach retires the record of a removed worktree and goes on" {
  remove_worktree
  add_next_worktree
  run_attach_next
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  assert_retired_once
  [ -z "$(find "$TRELLIS_HOME/state/locks" -type l)" ]
}

@test "the same path can be attached and removed twice in one day; both records are kept" {
  local arch_dir="$TRELLIS_HOME/backups/stale-owner-records-$(date +%Y%m%d)" second
  remove_worktree
  add_next_worktree
  run_attach_next
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  git -C "$PROJECT" -c core.hooksPath=/dev/null worktree add -q "$WT" removed
  run "$ATTACH" attach --home "$TRELLIS_HOME" --fleet personal --release 9.9.9 --harness claude "$WT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  second="$(jq -r '.attachment_id' "$WT_OWNER")"
  [ "$second" != "$WT_ATTACHMENT" ]
  remove_worktree
  run bash "$REPO_ROOT/scripts/seed-inheritance-symlinks.sh" --target "$PROJECT" --pre-add --quiet
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ ! -e "$WT_OWNER" ]
  [ "$(_attachment_hash "$arch_dir/$WT_ID.json")" = "$WT_SHA" ]
  [ "$(jq -r '.attachment_id' "$arch_dir/$WT_ID.$second.json")" = "$second" ]
}

@test "git worktree add retires it in the hook, though the seed listed it as a donor, and says so" {
  remove_worktree
  [ "$(registry_attachment)" = "$WT_ATTACHMENT" ]
  run git -C "$PROJECT" worktree add -b hooked "$ROOT/hooked worktree"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  assert_retired_once
  [ -L "$ROOT/hooked worktree/.trellis/runtime" ]
}

@test "the check before trellis worktree add retires it and gives the checkout lock back" {
  remove_worktree
  run bash "$REPO_ROOT/scripts/seed-inheritance-symlinks.sh" --target "$PROJECT" --pre-add --quiet
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  assert_retired_once
  [ -z "$(find "$TRELLIS_HOME/state/locks" -type l)" ]
}

@test "attach keeps the record and refuses when any check is not met" {
  local journal away away_owner
  add_next_worktree
  # Git still lists it: only the folder is gone.
  mv "$WT" "$ROOT/parked"
  assert_attach_keeps "$WT_OWNER" listed "no live worktree"
  mv "$ROOT/parked" "$WT"
  remove_worktree

  journal="$(_attachment_journal_path "$TRELLIS_HOME" "$WT_ATTACHMENT")"
  printf '{}\n' > "$journal"
  chmod 600 "$journal"
  assert_attach_keeps "$WT_OWNER" journal orphan-owner-record
  rm -f "$journal"

  _attachment_lock_acquire "$TRELLIS_HOME" "$CHECKOUT" "$WT_ID" "$WT_ATTACHMENT"
  assert_attach_keeps "$WT_OWNER" lock orphan-owner-record
  _attachment_lock_release

  # The parent folder is gone too, as on a disk that is not mounted.
  away="$ROOT/not mounted/worktree"
  away_owner="${WT_OWNER%/*}/$(_attachment_hash_text "$away").json"
  jq --arg r "$away" --arg id "$(_attachment_hash_text "$away")" \
    '.worktree_root = $r | .project_root = $r | .worktree_id = $id' "$WT_OWNER" > "$away_owner"
  chmod 600 "$away_owner"
  rm -f "$WT_OWNER"
  assert_attach_keeps "$away_owner" unmounted orphan-owner-record
}

@test "recover --discard-orphan-owner refuses while the recorded root exists" {
  assert_refused_untouched "recorded root $(printf %q "$WT") is present"
  # Pruned from Git but the directory kept: still present, still refused.
  mv "$WT" "$ROOT/parked"
  git -C "$PROJECT" worktree prune
  mv "$ROOT/parked" "$WT"
  assert_refused_untouched "recorded root $(printf %q "$WT") is present"
}

@test "recover --discard-orphan-owner refuses a malformed record" {
  remove_worktree
  jq 'del(.artifacts)' "$WT_OWNER" > "$ROOT/owner.next"
  chmod 600 "$ROOT/owner.next"
  mv "$ROOT/owner.next" "$WT_OWNER"
  assert_refused_untouched "invalid owner record; record kept at $(printf %q "$WT_OWNER")"
}

@test "detach refuses a consistent missing-root record as owner-root-missing and succeeds after retire" {
  local hooks_before
  hooks_before="$(git -C "$PROJECT" config --local --get core.hooksPath)"
  [ -n "$hooks_before" ]
  remove_worktree

  run "$ATTACH" detach --home "$TRELLIS_HOME" --all-worktrees "$PROJECT"
  [ "$status" -eq 3 ] || { echo "$output"; false; }
  [[ "$output" == *"refused (owner-root-missing): $WT_OWNER; its worktree root $WT no longer exists; run trellis doctor, then trellis recover --discard-orphan-owner $WT_ID <surviving checkout path>"* ]] || { echo "$output"; false; }
  [ -f "$WT_OWNER" ]
  [ "$(_attachment_hash "$MAIN_OWNER")" = "$MAIN_SHA" ]
  [ "$(_attachment_hash "$EXCLUDE")" = "$EXCLUDE_SHA" ]
  [ "$(git -C "$PROJECT" config --local --get core.hooksPath)" = "$hooks_before" ]

  run_retire
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(git -C "$PROJECT" config --local --get core.hooksPath)" = "$hooks_before" ]

  run "$ATTACH" detach --home "$TRELLIS_HOME" --all-worktrees "$PROJECT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "single-worktree detach succeeds on a healthy sibling when an unrelated non-manager worktree is missing" {
  local wt2="$ROOT/wt-healthy"
  git -C "$PROJECT" worktree add -q -b wt-healthy "$wt2"
  run "$ATTACH" attach --home "$TRELLIS_HOME" --fleet "$FLEET" --release "$REL" --harness claude "$wt2"
  [ "$status" -eq 0 ] || { echo "$output"; false; }

  # Delete the first linked worktree (WT) without detaching it -> orphan owner.
  remove_worktree

  # Detaching the OTHER healthy linked worktree (wt2) must succeed and skip the
  # unrelated orphan sibling, while leaving the orphan record and main intact.
  run "$ATTACH" detach --home "$TRELLIS_HOME" "$wt2"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"skipping unrelated orphan sibling owner $WT_OWNER"* ]] || { echo "$output"; false; }
  [ -f "$WT_OWNER" ]
  [ -f "$MAIN_OWNER" ]
}

@test "detach refuses tampered or corrupt missing-root records as owner-record-invalid, not owner-root-missing" {
  local backup="$ROOT/wt-owner.orig.json" sym_root sym_id sym_owner
  remove_worktree
  cp -p "$WT_OWNER" "$backup"

  # (a) project_root != worktree_root
  jq --arg p "$PROJECT" '.project_root = $p' "$backup" > "$WT_OWNER"
  chmod 600 "$WT_OWNER"
  run env ATTACHMENT_ACTION=detach bash -c 'source "$1"; _attachment_verify_detach_impl "$2" "$3"' _ "$ATTACH" "$TRELLIS_HOME" "$WT_OWNER"
  [ "$status" -eq 3 ] || { echo "case a: $output"; false; }
  [[ "$output" == *"refused (owner-record-invalid): $WT_OWNER"* ]] || { echo "case a: $output"; false; }
  [[ "$output" != *"owner-root-missing"* ]] || { echo "case a: $output"; false; }

  # (b) worktree_id hash mismatch (worktree_root + project_root changed to another missing path)
  jq --arg r "$ROOT/tampered-missing-root" '.worktree_root = $r | .project_root = $r' "$backup" > "$WT_OWNER"
  chmod 600 "$WT_OWNER"
  run env ATTACHMENT_ACTION=detach bash -c 'source "$1"; _attachment_verify_detach_impl "$2" "$3"' _ "$ATTACH" "$TRELLIS_HOME" "$WT_OWNER"
  [ "$status" -eq 3 ] || { echo "case b: $output"; false; }
  [[ "$output" == *"refused (owner-record-invalid): $WT_OWNER"* ]] || { echo "case b: $output"; false; }
  [[ "$output" != *"owner-root-missing"* ]] || { echo "case b: $output"; false; }

  # (c) .exclude.git_common_dir hash mismatch against checkout_id
  jq --arg c "$ROOT/fake-common/.git" '.exclude.git_common_dir = $c | .exclude.path = ($c + "/info/exclude")' "$backup" > "$WT_OWNER"
  chmod 600 "$WT_OWNER"
  run env ATTACHMENT_ACTION=detach bash -c 'source "$1"; _attachment_verify_detach_impl "$2" "$3"' _ "$ATTACH" "$TRELLIS_HOME" "$WT_OWNER"
  [ "$status" -eq 3 ] || { echo "case c: $output"; false; }
  [[ "$output" == *"refused (owner-record-invalid): $WT_OWNER"* ]] || { echo "case c: $output"; false; }
  [[ "$output" != *"owner-root-missing"* ]] || { echo "case c: $output"; false; }

  # (d) symlinked ancestor of missing root (even with matching worktree_id at canonical path)
  ln -s "$ROOT" "$ROOT/sym-ancestor"
  sym_root="$ROOT/sym-ancestor/missing-wt"
  sym_id="$(_attachment_hash_text "$sym_root")"
  sym_owner="$TRELLIS_HOME/state/attachments/$CHECKOUT/$sym_id.json"
  jq --arg r "$sym_root" --arg id "$sym_id" '.worktree_root = $r | .project_root = $r | .worktree_id = $id' "$backup" > "$sym_owner"
  chmod 600 "$sym_owner"
  run env ATTACHMENT_ACTION=detach bash -c 'source "$1"; _attachment_verify_detach_impl "$2" "$3"' _ "$ATTACH" "$TRELLIS_HOME" "$sym_owner"
  [ "$status" -eq 3 ] || { echo "case d: $output"; false; }
  [[ "$output" == *"refused (owner-record-invalid): $sym_owner"* ]] || { echo "case d: $output"; false; }
  [[ "$output" != *"owner-root-missing"* ]] || { echo "case d: $output"; false; }
  rm -f "$sym_owner" "$ROOT/sym-ancestor"

  # (e) direct call to _attachment_verify_detach_owner_artifacts on a schema-invalid missing-root record
  jq 'del(.artifacts)' "$backup" > "$WT_OWNER"
  chmod 600 "$WT_OWNER"
  run env ATTACHMENT_ACTION=detach bash -c 'source "$1"; _attachment_verify_detach_owner_artifacts "$2"' _ "$ATTACH" "$WT_OWNER"
  [ "$status" -eq 3 ] || { echo "case e: $output"; false; }
  [[ "$output" == *"refused (owner-record-invalid): $WT_OWNER"* ]] || { echo "case e: $output"; false; }
  [[ "$output" != *"owner-root-missing"* ]] || { echo "case e: $output"; false; }

  # (f) schema-valid missing-root record without .exclude must not advertise a retire command that retire refuses
  jq 'del(.exclude, .exclude_block_hash)' "$backup" > "$WT_OWNER"
  chmod 600 "$WT_OWNER"
  _attachment_owner_json_valid "$WT_OWNER"
  run env ATTACHMENT_ACTION=detach bash -c 'source "$1"; _attachment_verify_detach_impl "$2" "$3"' _ "$ATTACH" "$TRELLIS_HOME" "$WT_OWNER"
  [ "$status" -eq 3 ] || { echo "case f: $output"; false; }
  [[ "$output" == *"refused (owner-record-invalid): $WT_OWNER"* ]] || { echo "case f: $output"; false; }
  [[ "$output" != *"owner-root-missing"* ]] || { echo "case f: $output"; false; }
  [[ "$output" != *"discard-orphan-owner"* ]] || { echo "case f: $output"; false; }

  # (g) mislocated valid missing-root record (wrong filename or foreign home) must not get owner-root-missing
  local mislocated="$TRELLIS_HOME/state/attachments/$CHECKOUT/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.json"
  local foreign_dir="$ROOT/foreign-home/state/attachments/$CHECKOUT"
  local foreign_owner="$foreign_dir/$WT_ID.json"
  cp -p "$backup" "$mislocated"
  chmod 600 "$mislocated"
  run env ATTACHMENT_ACTION=detach bash -c 'source "$1"; _attachment_verify_detach_owner_artifacts "$2" "$3"' _ "$ATTACH" "$mislocated" "$TRELLIS_HOME"
  [ "$status" -eq 3 ] || { echo "case g1: $output"; false; }
  [[ "$output" == *"refused (owner-record-invalid): $mislocated"* ]] || { echo "case g1: $output"; false; }
  [[ "$output" != *"owner-root-missing"* ]] || { echo "case g1: $output"; false; }
  run env ATTACHMENT_ACTION=detach bash -c 'source "$1"; _attachment_verify_detach_owner_artifacts "$2"' _ "$ATTACH" "$mislocated"
  [ "$status" -eq 3 ] || { echo "case g2: $output"; false; }
  [[ "$output" == *"refused (owner-record-invalid): $mislocated"* ]] || { echo "case g2: $output"; false; }
  [[ "$output" != *"owner-root-missing"* ]] || { echo "case g2: $output"; false; }
  mkdir -p "$foreign_dir"
  cp -p "$backup" "$foreign_owner"
  chmod 600 "$foreign_owner"
  run env ATTACHMENT_ACTION=detach bash -c 'source "$1"; _attachment_verify_detach_owner_artifacts "$2" "$3"' _ "$ATTACH" "$foreign_owner" "$TRELLIS_HOME"
  [ "$status" -eq 3 ] || { echo "case g3: $output"; false; }
  [[ "$output" == *"refused (owner-record-invalid): $foreign_owner"* ]] || { echo "case g3: $output"; false; }
  [[ "$output" != *"owner-root-missing"* ]] || { echo "case g3: $output"; false; }
  rm -rf "$mislocated" "$ROOT/foreign-home"
}

@test "doctor withholds retire hint on corrupt, mislocated, wrong-mode, hash-mismatched, or multiline-escape missing-root records" {
  local backup="$ROOT/wt-owner.orig.json" mislocated="$TRELLIS_HOME/state/attachments/$CHECKOUT/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.json"
  local esc_id bare_repo bare_wt bare_common bare_checkout bare_missing bare_missing_id bare_owner
  remove_worktree
  cp -p "$WT_OWNER" "$backup"

  # Positive N3 check: --home is preserved in the advertised command when doctor is called with --home.
  run env -u TRELLIS_CONFIG HOME="$HOME" bash "$DOCTOR" --home "$TRELLIS_HOME"
  [[ "$output" == *"retire it with: trellis recover --home $(LC_ALL=C printf '%q' "$TRELLIS_HOME") --discard-orphan-owner $WT_ID $(LC_ALL=C printf '%q' "$PROJECT")"* ]] || { echo "home flag: $output"; false; }

  # Positive N3 check: bare entry listed first is skipped in favour of the non-bare existing worktree.
  bare_repo="$ROOT/bare.git"
  bare_wt="$ROOT/bare-wt"
  git -c core.hooksPath=/dev/null init -q --bare "$bare_repo"
  git --git-dir="$bare_repo" -c core.hooksPath=/dev/null worktree add -q --orphan -b main "$bare_wt"
  bare_common="$(CDPATH='' cd "$bare_repo" && pwd -P)"
  bare_checkout="$(_attachment_hash_text "$bare_common")"
  bare_missing="$ROOT/bare-removed"
  bare_missing_id="$(_attachment_hash_text "$bare_missing")"
  mkdir -p "$TRELLIS_HOME/state/attachments/$bare_checkout"
  chmod 700 "$TRELLIS_HOME/state/attachments/$bare_checkout"
  bare_owner="$TRELLIS_HOME/state/attachments/$bare_checkout/$bare_missing_id.json"
  jq --arg c "$bare_checkout" --arg w "$bare_missing_id" --arg r "$bare_missing" --arg common "$bare_common" \
    '.checkout_id = $c | .worktree_id = $w | .worktree_root = $r | .project_root = $r | .exclude.git_common_dir = $common | .exclude.path = ($common + "/info/exclude")' \
    "$backup" > "$bare_owner"
  chmod 600 "$bare_owner"
  run env -u TRELLIS_CONFIG HOME="$HOME" TRELLIS_HOME="$TRELLIS_HOME" bash "$DOCTOR"
  [[ "$output" == *"retire it with: trellis recover --discard-orphan-owner $bare_missing_id $(LC_ALL=C printf '%q' "$bare_wt")"* ]] || { echo "bare skip: $output"; false; }
  rm -rf "$bare_owner" "$TRELLIS_HOME/state/attachments/$bare_checkout"

  # (a) Multi-line .worktree_id with ANSI escape sequence: must NOT pass grep or print injected bytes.
  esc_id="${WT_ID}"$'\n\033[31mINJECTED'
  jq --arg id "$esc_id" '.worktree_id = $id' "$backup" > "$WT_OWNER"
  chmod 600 "$WT_OWNER"
  run env -u TRELLIS_CONFIG HOME="$HOME" TRELLIS_HOME="$TRELLIS_HOME" bash "$DOCTOR"
  [[ "$output" != *"retire it with:"* ]] || { echo "case a: $output"; false; }
  [[ "$output" != *"INJECTED"* ]] || { echo "case a: $output"; false; }
  [[ "$output" != *$'\033[31m'* ]] || { echo "case a: $output"; false; }

  # (b) Malformed schema (missing .artifacts)
  jq 'del(.artifacts)' "$backup" > "$WT_OWNER"
  chmod 600 "$WT_OWNER"
  run env -u TRELLIS_CONFIG HOME="$HOME" TRELLIS_HOME="$TRELLIS_HOME" bash "$DOCTOR"
  [[ "$output" != *"retire it with:"* ]] || { echo "case b: $output"; false; }

  # (c) Wrong mode (0644)
  cp -p "$backup" "$WT_OWNER"
  chmod 644 "$WT_OWNER"
  run env -u TRELLIS_CONFIG HOME="$HOME" TRELLIS_HOME="$TRELLIS_HOME" bash "$DOCTOR"
  [[ "$output" != *"retire it with:"* ]] || { echo "case c: $output"; false; }

  # (d) Mislocated file (valid JSON at wrong filename)
  rm -f "$WT_OWNER"
  cp -p "$backup" "$mislocated"
  chmod 600 "$mislocated"
  run env -u TRELLIS_CONFIG HOME="$HOME" TRELLIS_HOME="$TRELLIS_HOME" bash "$DOCTOR"
  [[ "$output" != *"retire it with:"* ]] || { echo "case d: $output"; false; }
  rm -f "$mislocated"

  # (e) project_root != worktree_root
  jq --arg p "$PROJECT" '.project_root = $p' "$backup" > "$WT_OWNER"
  chmod 600 "$WT_OWNER"
  run env -u TRELLIS_CONFIG HOME="$HOME" TRELLIS_HOME="$TRELLIS_HOME" bash "$DOCTOR"
  [[ "$output" != *"retire it with:"* ]] || { echo "case e: $output"; false; }

  # (f) worktree_id != sha256(worktree_root)
  jq --arg r "$ROOT/other-missing-wt" '.worktree_root = $r | .project_root = $r' "$backup" > "$WT_OWNER"
  chmod 600 "$WT_OWNER"
  run env -u TRELLIS_CONFIG HOME="$HOME" TRELLIS_HOME="$TRELLIS_HOME" bash "$DOCTOR"
  [[ "$output" != *"retire it with:"* ]] || { echo "case f: $output"; false; }
}

@test "recover --discard-orphan-owner refuses still-listed worktree, foreign checkout, mismatched project_id, multiline ID, and fleet conflict" {
  local other_repo="$ROOT/other-repo" manifest_backup="$ROOT/manifest.orig.json" owner_backup="$ROOT/wt-owner.orig.json"
  local reg_before

  # (a) N2: multi-line WORKTREE_ID rejected at CLI parsing with exit 2.
  run "$ATTACH" recover --home "$TRELLIS_HOME" --discard-orphan-owner "${WT_ID}"$'\n'"extra" "$PROJECT"
  [ "$status" -eq 2 ] || { echo "case a: $output"; false; }
  [[ "$output" == *"--discard-orphan-owner requires a 64-character lowercase hex WORKTREE_ID"* ]] || { echo "case a: $output"; false; }

  # (b) Still-listed worktree (rm -rf without git worktree prune -> verdict=live).
  rm -rf "$WT"
  [ ! -e "$WT" ]
  run env -u TRELLIS_CONFIG HOME="$HOME" TRELLIS_HOME="$TRELLIS_HOME" bash "$DOCTOR"
  [[ "$output" != *"orphan-owner-record $WT_OWNER"* ]] || { echo "still-listed doctor: $output"; false; }
  [[ "$output" != *"retire it with:"* ]] || { echo "still-listed doctor: $output"; false; }
  assert_refused_untouched "git does not report the worktree as removed (live); remount it if on an unmounted volume (or git worktree lock it), or run git worktree prune only if the worktree is truly gone"

  # Prune so subsequent gates reach binding/registry checks on a truly missing worktree.
  git -C "$PROJECT" worktree prune

  # (c) Foreign checkout (different git_common_dir -> different checkout_id).
  mkdir -p "$other_repo"
  git -C "$other_repo" -c core.hooksPath=/dev/null init -q -b main
  printf '{"schema_version":1,"project_id":"orphan-fixture"}\n' > "$other_repo/.trellis.json"
  reg_before="$(_attachment_hash "$TRELLIS_HOME/registry.json")"
  run "$ATTACH" recover --home "$TRELLIS_HOME" --discard-orphan-owner "$WT_ID" "$other_repo"
  [ "$status" -eq 3 ] || { echo "case c: $output"; false; }
  [[ "$output" == *"orphan owner retire refused: no owner record uses this worktree ID"* ]] || { echo "case c: $output"; false; }
  [ "$(_attachment_hash "$WT_OWNER")" = "$WT_SHA" ]
  [ "$(_attachment_hash "$TRELLIS_HOME/registry.json")" = "$reg_before" ]
  [ -z "$(archive_for)" ]

  # (d) Mismatched project_id in surviving checkout's .trellis.json.
  cp -p "$PROJECT/.trellis.json" "$manifest_backup"
  printf '{"schema_version":1,"project_id":"different-project"}\n' > "$PROJECT/.trellis.json"
  assert_refused_untouched "owner record does not bind to this checkout"
  mv "$manifest_backup" "$PROJECT/.trellis.json"

  # (e) N5: owner .fleet disagrees with registry binding for the same attachment_id.
  cp -p "$WT_OWNER" "$owner_backup"
  jq '.fleet = "work"' "$owner_backup" > "$WT_OWNER"
  chmod 600 "$WT_OWNER"
  assert_refused_untouched "registry binds attachment $WT_ATTACHMENT under a different fleet or project"
  mv "$owner_backup" "$WT_OWNER"
}

@test "recover --discard-orphan-owner refuses symlink tricks, in-flight journal or progress, held lock, archive no-clobber, and registry conflict" {
  local sym_root sym_id sym_owner reg_before owner_backup="$ROOT/wt-owner.orig.json"
  local jpath ppath
  jpath="$(_attachment_journal_path "$TRELLIS_HOME" "$WT_ATTACHMENT")"
  ppath="$(_attachment_progress_path "$TRELLIS_HOME" "$WT_ATTACHMENT")"
  local arch_dir="$TRELLIS_HOME/backups/stale-owner-records-$(date +%Y%m%d)"
  remove_worktree
  cp -p "$WT_OWNER" "$owner_backup"

  # (a) Broken symlink at worktree_root.
  ln -s "$ROOT/no-such-target" "$WT"
  assert_refused_untouched "recorded root $(printf %q "$WT") is present"
  rm -f "$WT"

  # (b) Symlinked ancestor of missing root.
  ln -s "$ROOT" "$ROOT/sym-ancestor"
  sym_root="$ROOT/sym-ancestor/missing-wt"
  sym_id="$(_attachment_hash_text "$sym_root")"
  sym_owner="$TRELLIS_HOME/state/attachments/$CHECKOUT/$sym_id.json"
  jq --arg r "$sym_root" --arg id "$sym_id" '.worktree_root = $r | .project_root = $r | .worktree_id = $id' "$owner_backup" > "$sym_owner"
  chmod 600 "$sym_owner"
  reg_before="$(_attachment_hash "$TRELLIS_HOME/registry.json")"
  run "$ATTACH" recover --home "$TRELLIS_HOME" --discard-orphan-owner "$sym_id" "$PROJECT"
  [ "$status" -eq 3 ] || { echo "case b: $output"; false; }
  [[ "$output" == *"orphan owner retire refused: recorded root has an unsafe ancestor"* ]] || { echo "case b: $output"; false; }
  [ -f "$sym_owner" ]
  [ "$(_attachment_hash "$TRELLIS_HOME/registry.json")" = "$reg_before" ]
  rm -f "$sym_owner" "$ROOT/sym-ancestor"

  # (c) Symlinked owner file.
  mv "$WT_OWNER" "$ROOT/real-owner.json"
  ln -s "$ROOT/real-owner.json" "$WT_OWNER"
  reg_before="$(_attachment_hash "$TRELLIS_HOME/registry.json")"
  run_retire
  [ "$status" -eq 3 ] || { echo "case c: $output"; false; }
  [[ "$output" == *"orphan owner retire refused: invalid owner record"* ]] || { echo "case c: $output"; false; }
  [ -L "$WT_OWNER" ]
  [ "$(_attachment_hash "$TRELLIS_HOME/registry.json")" = "$reg_before" ]
  [ -z "$(archive_for)" ]
  rm -f "$WT_OWNER"
  mv "$ROOT/real-owner.json" "$WT_OWNER"

  # (d) Symlinked backups dir.
  mkdir -p "$ROOT/fake-backups"
  rm -rf "$TRELLIS_HOME/backups"
  ln -s "$ROOT/fake-backups" "$TRELLIS_HOME/backups"
  assert_refused_untouched "unsafe archive directory"
  rm -f "$TRELLIS_HOME/backups"

  # (e) In-flight journal and progress log.
  mkdir -p "$(dirname "$jpath")" "$(dirname "$ppath")"
  chmod 700 "$(dirname "$jpath")" "$(dirname "$ppath")"
  printf '{}\n' > "$jpath"
  chmod 600 "$jpath"
  assert_refused_untouched "$(printf %q "$jpath") is in flight for this attachment"
  rm -f "$jpath"

  printf '{}\n' > "$ppath"
  chmod 600 "$ppath"
  assert_refused_untouched "$(printf %q "$ppath") is in flight for this attachment"
  rm -f "$ppath"

  # (f) Held worktree attachment lock (live current process holds lock during child run_retire).
  _attachment_lock_acquire "$TRELLIS_HOME" "$CHECKOUT" "$WT_ID" "$WT_ATTACHMENT"
  assert_refused_untouched "a worktree attachment lock is live or unsafe"
  _attachment_lock_release

  # (g) Archive no-clobber.
  mkdir -p "$TRELLIS_HOME/backups" "$arch_dir"
  chmod 700 "$TRELLIS_HOME/backups" "$arch_dir"
  printf '{}\n' > "$arch_dir/$WT_ID.json"
  chmod 600 "$arch_dir/$WT_ID.json"
  cp -p "$arch_dir/$WT_ID.json" "$arch_dir/$WT_ID.$WT_ATTACHMENT.json"
  reg_before="$(_attachment_hash "$TRELLIS_HOME/registry.json")"
  run_retire
  [ "$status" -eq 3 ] || { echo "case g: $output"; false; }
  [[ "$output" == *"orphan owner retire refused: archive destination already exists"* ]] || { echo "case g: $output"; false; }
  [ "$(_attachment_hash "$WT_OWNER")" = "$WT_SHA" ]
  [ "$(_attachment_hash "$TRELLIS_HOME/registry.json")" = "$reg_before" ]
  rm -f "$arch_dir/$WT_ID.json" "$arch_dir/$WT_ID.$WT_ATTACHMENT.json"

  # (h) Registry attachment_id conflict (different UUID bound on the row).
  jq --arg c "$CHECKOUT" --arg w "$WT_ID" \
    '.projects["personal/orphan-fixture"].checkouts[$c].worktrees[$w].attachment_id = "00000000-0000-4000-8000-000000000099"' \
    "$TRELLIS_HOME/registry.json" > "$ROOT/reg.next"
  chmod 600 "$ROOT/reg.next"
  mv "$ROOT/reg.next" "$TRELLIS_HOME/registry.json"
  reg_before="$(_attachment_hash "$TRELLIS_HOME/registry.json")"
  run_retire
  [ "$status" -eq 3 ] || { echo "case h: $output"; false; }
  [[ "$output" == *"attachment identity conflict"* ]] || { echo "case h: $output"; false; }
  [ "$(_attachment_hash "$WT_OWNER")" = "$WT_SHA" ]
  [ "$(_attachment_hash "$TRELLIS_HOME/registry.json")" = "$reg_before" ]
  [ -z "$(archive_for)" ]
}

@test "recover --discard-orphan-owner refuses when the orphan is the sole shared-state manager" {
  local wt_after_transfer reg_before exclude_after
  # Detaching the main checkout transfers shared exclude + git_hooks ownership to $WT.
  run "$ATTACH" detach --home "$TRELLIS_HOME" "$PROJECT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ ! -e "$MAIN_OWNER" ]
  [ "$(jq -r '.exclude.managed_by_attachment' "$WT_OWNER")" = true ]
  [ "$(jq -r '.git_hooks.enabled' "$WT_OWNER")" = true ]
  wt_after_transfer="$(_attachment_hash "$WT_OWNER")"
  exclude_after="$(_attachment_hash "$EXCLUDE")"

  remove_worktree
  reg_before="$(_attachment_hash "$TRELLIS_HOME/registry.json")"
  run_retire
  [ "$status" -eq 3 ] || { echo "$output"; false; }
  [[ "$output" == *"orphan owner retire refused: it manages the shared exclude block or dispatcher and no other committed owner verifies them"* ]] || { echo "$output"; false; }
  [ "$(_attachment_hash "$WT_OWNER")" = "$wt_after_transfer" ]
  [ "$(_attachment_hash "$TRELLIS_HOME/registry.json")" = "$reg_before" ]
  [ "$(_attachment_hash "$EXCLUDE")" = "$exclude_after" ]
  [ -z "$(archive_for)" ]
}

@test "case-variant worktree on an unmounted volume is still live: doctor withholds hint and retire refuses" {
  local case_id case_owner case_sha reg_before entry found_archive=''
  mkdir -p "$ROOT/Vol"
  if [ -d "$ROOT/vol" ]; then
    # Case-insensitive filesystem (e.g. APFS): operator typed lowercase volume
    # name at worktree add, while attach recorded on-disk canonical case.
    git -C "$PROJECT" worktree add -q -b case-wt "$ROOT/vol/wt"
    run "$ATTACH" attach --home "$TRELLIS_HOME" --fleet personal --release 9.9.9 --harness claude "$ROOT/Vol/wt"
    [ "$status" -eq 0 ] || { echo "attach: $output"; false; }
    case_id="$(_attachment_hash_text "$ROOT/Vol/wt")"
    case_owner="$TRELLIS_HOME/state/attachments/$CHECKOUT/$case_id.json"
    [ -f "$case_owner" ]
    # Mounted case-variant worktree must already classify as live, not not-a-worktree.
    [ "$(attachment_owner_orphan_reason "$case_owner")" = live ]
    # Simulate unmounting the volume.
    mv "$ROOT/Vol" "$ROOT/Vol.unmounted"
    git -C "$PROJECT" worktree list --porcelain | grep -Fx "worktree $ROOT/vol/wt"
  else
    # Case-sensitive fallback: exercise case-folded listing match directly.
    git -C "$PROJECT" worktree add -q -b case-wt "$ROOT/vol/wt"
    run "$ATTACH" attach --home "$TRELLIS_HOME" --fleet personal --release 9.9.9 --harness claude "$ROOT/vol/wt"
    [ "$status" -eq 0 ] || { echo "attach: $output"; false; }
    local orig_id orig_owner
    orig_id="$(_attachment_hash_text "$ROOT/vol/wt")"
    orig_owner="$TRELLIS_HOME/state/attachments/$CHECKOUT/$orig_id.json"
    case_id="$(_attachment_hash_text "$ROOT/Vol/wt")"
    case_owner="$TRELLIS_HOME/state/attachments/$CHECKOUT/$case_id.json"
    jq --arg r "$ROOT/Vol/wt" --arg id "$case_id" \
      '.worktree_root = $r | .project_root = $r | .worktree_id = $id' "$orig_owner" > "$case_owner"
    chmod 600 "$case_owner"
    rm -f "$orig_owner"
    mv "$ROOT/vol" "$ROOT/vol.unmounted"
  fi
  case_sha="$(_attachment_hash "$case_owner")"
  reg_before="$(_attachment_hash "$TRELLIS_HOME/registry.json")"

  [ "$(attachment_owner_orphan_reason "$case_owner")" = live ]

  run env -u TRELLIS_CONFIG HOME="$HOME" TRELLIS_HOME="$TRELLIS_HOME" bash "$DOCTOR"
  [[ "$output" != *"orphan-owner-record $case_owner"* ]] || { echo "doctor orphan: $output"; false; }
  [[ "$output" != *"$case_id"* ]] || { echo "doctor hint: $output"; false; }

  run "$ATTACH" recover --home "$TRELLIS_HOME" --discard-orphan-owner "$case_id" "$PROJECT"
  [ "$status" -eq 3 ] || { echo "retire: $output"; false; }
  [[ "$output" == *"orphan owner retire refused: git does not report the worktree as removed (live); remount it if on an unmounted volume (or git worktree lock it), or run git worktree prune only if the worktree is truly gone"* ]] || { echo "retire: $output"; false; }
  [ "$(_attachment_hash "$case_owner")" = "$case_sha" ]
  [ "$(_attachment_hash "$TRELLIS_HOME/registry.json")" = "$reg_before" ]
  for entry in "$TRELLIS_HOME/backups/stale-owner-records-"*/"$case_id.json"; do
    [ ! -f "$entry" ] || found_archive="$entry"
  done
  [ -z "$found_archive" ]
}

assert_unmounted_unicode_variant_live() {
  local branch="$1" disk_dir="$2" typed_dir="$3" unmounted_dir="$4"
  local var_id var_owner var_sha reg_before entry found_archive=''
  mkdir -p "$disk_dir"
  if [ -d "$typed_dir" ]; then
    # Case-/normalization-insensitive filesystem (e.g. APFS/HFS+): operator
    # typed one spelling at worktree add while attach recorded the on-disk one.
    git -C "$PROJECT" worktree add -q -b "$branch" "$typed_dir/wt"
    run "$ATTACH" attach --home "$TRELLIS_HOME" --fleet personal --release 9.9.9 --harness claude "$disk_dir/wt"
    [ "$status" -eq 0 ] || { echo "attach: $output"; return 1; }
    var_id="$(_attachment_hash_text "$disk_dir/wt")"
    var_owner="$TRELLIS_HOME/state/attachments/$CHECKOUT/$var_id.json"
    [ -f "$var_owner" ] || return 1
    [ "$(attachment_owner_orphan_reason "$var_owner")" = live ] || {
      echo "mounted verdict: $(attachment_owner_orphan_reason "$var_owner")"
      return 1
    }
    mv "$disk_dir" "$unmounted_dir"
    git -C "$PROJECT" worktree list --porcelain | grep -Fx "worktree $typed_dir/wt"
  else
    # Case-/normalization-sensitive fallback: exercise Unicode folding directly.
    git -C "$PROJECT" worktree add -q -b "$branch" "$typed_dir/wt"
    run "$ATTACH" attach --home "$TRELLIS_HOME" --fleet personal --release 9.9.9 --harness claude "$typed_dir/wt"
    [ "$status" -eq 0 ] || { echo "attach: $output"; return 1; }
    local orig_id orig_owner
    orig_id="$(_attachment_hash_text "$typed_dir/wt")"
    orig_owner="$TRELLIS_HOME/state/attachments/$CHECKOUT/$orig_id.json"
    var_id="$(_attachment_hash_text "$disk_dir/wt")"
    var_owner="$TRELLIS_HOME/state/attachments/$CHECKOUT/$var_id.json"
    jq --arg r "$disk_dir/wt" --arg id "$var_id" \
      '.worktree_root = $r | .project_root = $r | .worktree_id = $id' "$orig_owner" > "$var_owner"
    chmod 600 "$var_owner"
    rm -f "$orig_owner"
    mv "$typed_dir" "$unmounted_dir"
  fi
  var_sha="$(_attachment_hash "$var_owner")"
  reg_before="$(_attachment_hash "$TRELLIS_HOME/registry.json")"

  [ "$(attachment_owner_orphan_reason "$var_owner")" = live ] || {
    echo "unmounted verdict: $(attachment_owner_orphan_reason "$var_owner")"
    return 1
  }

  run env -u TRELLIS_CONFIG HOME="$HOME" TRELLIS_HOME="$TRELLIS_HOME" bash "$DOCTOR"
  [[ "$output" != *"orphan-owner-record $var_owner"* ]] || { echo "doctor orphan: $output"; return 1; }
  [[ "$output" != *"$var_id"* ]] || { echo "doctor hint: $output"; return 1; }

  run "$ATTACH" recover --home "$TRELLIS_HOME" --discard-orphan-owner "$var_id" "$PROJECT"
  [ "$status" -eq 3 ] || { echo "retire: $output"; return 1; }
  [[ "$output" == *"orphan owner retire refused: git does not report the worktree as removed (live); remount it if on an unmounted volume (or git worktree lock it), or run git worktree prune only if the worktree is truly gone"* ]] || { echo "retire: $output"; return 1; }
  [ "$(_attachment_hash "$var_owner")" = "$var_sha" ]
  [ "$(_attachment_hash "$TRELLIS_HOME/registry.json")" = "$reg_before" ]
  for entry in "$TRELLIS_HOME/backups/stale-owner-records-"*/"$var_id.json"; do
    [ ! -f "$entry" ] || found_archive="$entry"
  done
  [ -z "$found_archive" ]
  LAST_VARIANT_OWNER="$var_owner"
}

@test "non-ASCII case-variant worktree (Öl/öl) on an unmounted volume is still live: doctor withholds hint and retire refuses" {
  local disk_dir="$ROOT/"$'\xc3\x96l'
  local typed_dir="$ROOT/"$'\xc3\xb6l'
  local absent_owner="$ROOT/absent-unicode.json"
  assert_unmounted_unicode_variant_live unicode-case-wt "$disk_dir" "$typed_dir" "$ROOT/unicode-case.unmounted"

  # Negative control: an actually absent non-ASCII worktree not in git's list is still missing.
  jq --arg r "$ROOT/"$'\xc3\x96l'"/unrelated-gone" '.worktree_root = $r | .project_root = $r' \
    "$LAST_VARIANT_OWNER" > "$absent_owner"
  [ "$(attachment_owner_orphan_reason "$absent_owner")" = missing ]

  # Trusted python selection ignores caller PATH shims, TRELLIS_PYTHON overrides,
  # and exported bash functions; missing/old preloaded helpers fail closed.
  local fake_bin="$ROOT/fake-bin" marker="$ROOT/fake-py-ran" old_payload="$ROOT/old-payload"
  mkdir -p "$fake_bin" "$old_payload/scripts/lib"
  printf '#!/bin/sh\nprintf ran > "%s"\nprintf nomatch\\n\nexit 0\n' "$marker" > "$fake_bin/python3"
  chmod 700 "$fake_bin/python3"
  printf '#!/usr/bin/env bash\ntrellis_python() { return 1; }\n' > "$old_payload/scripts/lib/trellis-python.sh"

  run env PATH="$fake_bin:$PATH" TRELLIS_PYTHON="$fake_bin/python3" \
    TRELLIS_PYTHON_CANDIDATES="$fake_bin/python3" bash -c '
      source "$1"
      attachment_owner_orphan_reason "$2"
    ' _ "$ATTACH" "$LAST_VARIANT_OWNER"
  [ "$status" -eq 0 ] || { echo "trusted-python: $output"; false; }
  [ "$output" = live ] || { echo "trusted-python verdict: $output"; false; }
  [ ! -e "$marker" ] || { echo "caller PATH python3 shim ran"; false; }

  run env TRELLIS_LIBS_PRELOADED=1 TRELLIS_VERIFIED_PAYLOAD="$old_payload" FAKE_PY="$fake_bin/python3" \
    bash -c '
      builtin() { return 0; }
      trellis_python_trusted() { TRELLIS_PYTHON="$FAKE_PY"; export TRELLIS_PYTHON; return 0; }
      export -f builtin trellis_python_trusted
      exec /bin/bash -c '\''source "$1"; attachment_owner_orphan_reason "$2"'\'' _ "$1" "$2"
    ' _ "$REPO_ROOT/scripts/lib/attachment.sh" "$LAST_VARIANT_OWNER"
  [ "$status" -eq 0 ] || { echo "old-helper: $output"; false; }
  [[ "$output" == "undetermined "* ]] || { echo "old-helper verdict: $output"; false; }
  [ ! -e "$marker" ] || { echo "forged resolver ran fake python3"; false; }
}

@test "Unicode normalization-variant worktree (NFD/NFC café) on an unmounted volume is still live: doctor withholds hint and retire refuses" {
  local disk_dir="$ROOT/"$'cafe\xcc\x81'
  local typed_dir="$ROOT/"$'caf\xc3\xa9'
  local combo_owner="$ROOT/combo-unicode.json"
  assert_unmounted_unicode_variant_live unicode-norm-wt "$disk_dir" "$typed_dir" "$ROOT/unicode-norm.unmounted"

  # Combined case + normalization variant (uppercase NFC CAFÉ vs listed lowercase NFC/NFD café) also matches as live.
  jq --arg r "$ROOT/"$'CAF\xc3\x89'"/wt" '.worktree_root = $r | .project_root = $r' \
    "$LAST_VARIANT_OWNER" > "$combo_owner"
  [ "$(attachment_owner_orphan_reason "$combo_owner")" = live ]
}

@test "recover --discard-orphan-owner fails closed when no trusted python is available" {
  local disk_dir="$ROOT/"$'\xc3\x96l'
  local typed_dir="$ROOT/"$'\xc3\xb6l'
  local var_id var_owner var_sha reg_before entry found_archive=''
  assert_unmounted_unicode_variant_live unicode-no-py-wt "$disk_dir" "$typed_dir" "$ROOT/unicode-no-py.unmounted"
  var_owner="$LAST_VARIANT_OWNER"
  var_id="$(basename "$var_owner" .json)"
  var_sha="$(_attachment_hash "$var_owner")"
  reg_before="$(_attachment_hash "$TRELLIS_HOME/registry.json")"

  # Copy the dispatcher, attach engine, and lib into a sandboxed tree whose
  # trellis-python.sh reports no trusted interpreter available.
  local no_py="$ROOT/no-trusted-python" fake_bin="$ROOT/fake-bin" marker="$ROOT/fake-py-ran"
  mkdir -p "$no_py" "$fake_bin"
  cp "$REPO_ROOT/scripts/trellis" "$no_py/trellis"
  cp "$ATTACH" "$no_py/attach-project.sh"
  cp -R "$REPO_ROOT/scripts/lib" "$no_py/lib"
  chmod 755 "$no_py/trellis" "$no_py/attach-project.sh"
  rm -f "$no_py/lib/trellis-python.sh"
  printf '%s\n' 'trellis_python_trusted() { return 1; }' > "$no_py/lib/trellis-python.sh"

  # Even with a hostile PATH/TRELLIS_PYTHON/TRELLIS_PYTHON_CANDIDATES python3
  # shim that prints `nomatch` (trying to force a `missing` verdict) and an
  # exported trellis_python_trusted override, recover must fail closed as
  # undetermined, refuse, and archive nothing.
  local fake_override_py="$ROOT/fake-override-py" real_py="/opt/homebrew/bin/python3"
  [ -x "$real_py" ] || real_py="$(command -v python3)"
  cat > "$fake_bin/python3" <<EOF
#!/bin/sh
case "\$*" in
  *unicodedata*)
    printf ran > "$marker"
    printf 'nomatch\n'
    exit 0
    ;;
esac
exec "$real_py" "\$@"
EOF
  printf '#!/bin/sh\nprintf ran > "%s"\nprintf nomatch\\n\nexit 0\n' "$marker" > "$fake_override_py"
  chmod 700 "$fake_bin/python3" "$fake_override_py"

  run env PATH="$fake_bin:$PATH" TRELLIS_PYTHON="$fake_override_py" \
    TRELLIS_PYTHON_CANDIDATES="$fake_override_py" FAKE_PY="$fake_override_py" \
    bash -c '
      trellis_python_trusted() { TRELLIS_PYTHON="$FAKE_PY"; export TRELLIS_PYTHON; return 0; }
      export -f trellis_python_trusted
      exec "$1" recover --home "$2" --discard-orphan-owner "$3" "$4"
    ' _ "$no_py/trellis" "$TRELLIS_HOME" "$var_id" "$PROJECT"
  [ "$status" -eq 3 ] || { echo "fail-closed recover: $output"; false; }
  [[ "$output" == *"orphan owner retire refused: git does not report the worktree as removed (undetermined unicode path comparison unavailable)"* ]] || {
    echo "fail-closed recover output: $output"
    false
  }
  [ ! -e "$marker" ] || { echo "hostile python3 shim ran"; false; }
  [ -f "$var_owner" ]
  [ "$(_attachment_hash "$var_owner")" = "$var_sha" ]
  [ "$(_attachment_hash "$TRELLIS_HOME/registry.json")" = "$reg_before" ]
  for entry in "$TRELLIS_HOME/backups/stale-owner-records-"*/"$var_id.json"; do
    [ ! -f "$entry" ] || found_archive="$entry"
  done
  [ -z "$found_archive" ]
  [ "$(_attachment_hash "$MAIN_OWNER")" = "$MAIN_SHA" ]
  [ "$(_attachment_hash "$EXCLUDE")" = "$EXCLUDE_SHA" ]

  # Also check a bogus interpreter (exits 0 without emitting a sentinel) driven
  # through trellis recover --discard-orphan-owner: still fails closed.
  local bogus_py="$ROOT/bogus-py"
  printf '#!/bin/sh\nexit 0\n' > "$bogus_py"
  chmod 700 "$bogus_py"
  rm -f "$no_py/lib/trellis-python.sh"
  printf 'trellis_python_trusted() { TRELLIS_PYTHON=%q; export TRELLIS_PYTHON; return 0; }\n' "$bogus_py" > "$no_py/lib/trellis-python.sh"

  run "$no_py/trellis" recover --home "$TRELLIS_HOME" --discard-orphan-owner "$var_id" "$PROJECT"
  [ "$status" -eq 3 ] || { echo "bogus-py recover: $output"; false; }
  [[ "$output" == *"orphan owner retire refused: git does not report the worktree as removed (undetermined unicode path comparison unavailable)"* ]] || {
    echo "bogus-py recover output: $output"
    false
  }
  [ -f "$var_owner" ]
  [ "$(_attachment_hash "$var_owner")" = "$var_sha" ]
  [ "$(_attachment_hash "$TRELLIS_HOME/registry.json")" = "$reg_before" ]
  found_archive=''
  for entry in "$TRELLIS_HOME/backups/stale-owner-records-"*/"$var_id.json"; do
    [ ! -f "$entry" ] || found_archive="$entry"
  done
  [ -z "$found_archive" ]
}
