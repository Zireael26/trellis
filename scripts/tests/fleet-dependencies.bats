#!/usr/bin/env bats

ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
FIXTURE="$BATS_TEST_DIRNAME/fixtures/fleet-dependencies"
CLI="$ROOT/scripts/fleet-dependencies.mjs"
REGISTRY_LIB="$ROOT/scripts/lib/local-registry.sh"

load helpers/fixture-clone

fixture_paths() {
  FIXTURE_COPY="$SANDBOX/fixture source"
  TRELLIS_HOME="$SANDBOX/trellis home"
  PROJECT_ROOT="$SANDBOX/registered worktrees"
  PROJECT_A="$PROJECT_ROOT/repo a"
  PROJECT_B="$PROJECT_ROOT/repo b"
  UNAVAILABLE_ROOT="$SANDBOX/offline volume/repo offline"
}

build_fixture() {
  mkdir -p "$PROJECT_ROOT" "$TRELLIS_HOME"
  cp -R "$FIXTURE" "$FIXTURE_COPY"
  mv "$FIXTURE_COPY/repo-a" "$PROJECT_A"
  mv "$FIXTURE_COPY/repo-b" "$PROJECT_B"
  make_repo "$PROJECT_A" repo-a
  make_repo "$PROJECT_B" repo-b
  register_project personal repo-a "$PROJECT_A"
  register_project personal repo-b "$PROJECT_B"
  record_unavailable personal offline "$UNAVAILABLE_ROOT"
}

# Git and registry identities include absolute paths. Build once at the
# eventual path and give every case a private copy with fresh inodes.
setup_file() (
  set -e
  local base
  base="$(cd "$BATS_FILE_TMPDIR" && pwd -P)"
  SANDBOX="$base/slot/fleet dependency state"
  mkdir -p "$SANDBOX"
  fixture_paths
  build_fixture
  mv "$SANDBOX" "$base/prototype"
  rmdir "$base/slot"
)

setup() {
  fixture_slot=''
  local base
  base="$(cd "$BATS_FILE_TMPDIR" && pwd -P)"
  if mkdir "$base/slot" 2>/dev/null; then
    fixture_slot="$base/slot"
    SANDBOX="$fixture_slot/fleet dependency state"
    fixture_paths
    fixture_clone "$base/prototype" "$SANDBOX"
  else
    # Parallel Bats or a stranded slot. Never touch another case's tree.
    SANDBOX="$(cd "$BATS_TEST_TMPDIR" && pwd -P)/fleet dependency state"
    fixture_paths
    build_fixture
  fi
}

teardown() {
  [ -n "${fixture_slot:-}" ] || return 0
  mv "$fixture_slot" "$BATS_TEST_TMPDIR/used-slot"
}

make_repo() {
  local root="$1" project_id="$2"
  git -C "$root" init -q -b main
  git -C "$root" config user.email fleet-dependencies@example.invalid
  git -C "$root" config user.name 'Fleet Dependencies'
  printf '%s\n' '{"schema_version":1,"project_id":"'"$project_id"'"}' > "$root/.trellis.json"
  git -C "$root" add .
  git -C "$root" commit -q -m fixture
}

register_project() {
  local fleet="$1" project_id="$2" root="$3"
  run env TRELLIS_HOME="$TRELLIS_HOME" bash -c \
    '. "$1"; local_registry_register_worktree "$TRELLIS_HOME" "$2" "$3" "$4" "" "[]" "" "{}"' \
    _ "$REGISTRY_LIB" "$fleet" "$project_id" "$root"
  [ "$status" -eq 0 ]
}

record_unavailable() {
  local fleet="$1" project_id="$2" root="$3"
  run env TRELLIS_HOME="$TRELLIS_HOME" bash -c \
    '. "$1"; local_registry_record_unavailable_root "$TRELLIS_HOME" "$2" "$3" "$4" "{}"' \
    _ "$REGISTRY_LIB" "$fleet" "$project_id" "$root"
  [ "$status" -eq 0 ]
}
write_machine_config() {
  local default_fleet="${1:-personal}" discovery_root="$SANDBOX/discovery root"
  mkdir -p "$discovery_root"
  jq -n \
    --arg source "$ROOT" \
    --arg root "$discovery_root" \
    --arg fleet "$default_fleet" \
    '{
      schema_version: 1,
      source_root: $source,
      release_remote: "fixture://release",
      active_cli_release: "1.2.3",
      default_fleet: $fleet,
      fleets: {($fleet): {discovery_roots: [$root]}}
    }' > "$TRELLIS_HOME/config.json"
  chmod 600 "$TRELLIS_HOME/config.json"
}


run_check() {
  run env TRELLIS_HOME="$TRELLIS_HOME" node "$CLI" check \
    --baseline "$FIXTURE_COPY/baseline.json" \
    --home "$TRELLIS_HOME" \
    --fleet personal \
    --ref "${1:-worktree}" \
    --today 2026-07-21 \
    --json
}

@test "local registry worktrees with spaces satisfy the shared dependency baseline" {
  run_check

  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq '.findings | length')" -eq 0 ]
  [ "$(printf '%s' "$output" | jq '.projects | length')" -eq 2 ]
  [ "$(printf '%s' "$output" | jq -r '.projects[] | select(.name == "repo-a") | .root')" = "$PROJECT_A" ]
  [ "$(printf '%s' "$output" | jq -r '.projects[] | select(.name == "repo-b") | .root')" = "$PROJECT_B" ]
}

@test "unavailable local rows are retained in JSON and never become evaluation roots" {
  run_check

  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r '.unavailable[] | select(.project == "offline") | .root')" = "$UNAVAILABLE_ROOT" ]
  [ "$(printf '%s' "$output" | jq --arg root "$UNAVAILABLE_ROOT" '[.projects[].root] | index($root) == null')" = true ]
}

@test "peer compatibility accepts a matching alternative range from the recorded root" {
  jq '.peerDependencies.react = "^18.0.0 || ^19.0.0"' \
    "$PROJECT_A/package.json" > "$PROJECT_A/package-next.json"
  mv "$PROJECT_A/package-next.json" "$PROJECT_A/package.json"

  run_check

  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq '.findings | length')" -eq 0 ]
}

@test "all patched brace-expansion branches are checked independently" {
  sed -i.bak 's/brace-expansion@2.1.7/brace-expansion@2.1.6/' "$PROJECT_A/pnpm-lock.yaml"

  run_check

  [ "$status" -eq 1 ]
  printf '%s' "$output" | jq -e '.findings[] | select(.type == "security-floor" and .package == "brace-expansion" and .resolved == "2.1.6" and .minimum == "2.1.7")' >/dev/null
}

@test "pnpm reads application importers from the last document and floors from both documents" {
  mkdir -p "$PROJECT_A/apps/web"
  printf '%s\n' '{"dependencies":{"foo":"2.0.0"}}' > "$PROJECT_A/apps/web/package.json"
  cat > "$PROJECT_A/pnpm-lock.yaml" <<'YAML'
---
lockfileVersion: '9.0'
importers:
  .:
    configDependencies:
      foo:
        specifier: 9.0.0
        version: 9.0.0
packages:
  brace-expansion@1.1.20:
    resolution: {integrity: fixture}
---
lockfileVersion: '9.0'
importers:
  .:
    dependencies:
      foo:
        specifier: 2.0.0
        version: 2.0.0
    devDependencies:
      typescript:
        specifier: npm:@typescript/typescript6@6.0.2
        version: '@typescript/typescript6@6.0.2(peer@1.0.0)'
  apps/web:
    dependencies:
      foo:
        specifier: 2.0.0
        version: 2.1.0
packages:
  foo@2.0.0:
    resolution: {integrity: fixture}
  foo@2.1.0:
    resolution: {integrity: fixture}
snapshots:
  brace-expansion@2.1.6: {}
YAML

  run_check

  [ "$status" -eq 1 ] || { echo "$output"; false; }
  printf '%s\n' "$output" | jq -e '
    .incomplete == []
    and ([.findings[] | select(.type == "unresolved-direct-dependency")] == [])
    and ([.findings[] | select(.type == "version-drift") | [.workspace, .package, .resolved]] == [["apps/web", "foo", "2.1.0"]])
    and ([.findings[] | select(.type == "security-floor") | [.package, .resolved]] | sort) ==
      [["brace-expansion", "1.1.20"], ["brace-expansion", "2.1.6"]]
  ' >/dev/null || { echo "$output"; false; }
}

@test "npm uses nested app locks and each workspace installation path at the requested Git ref" {
  mkdir -p "$PROJECT_B/apps/local npm/packages/member" "$PROJECT_B/apps/unlocked"
  app="$PROJECT_B/apps/local npm"
  for dir in "$app" "$app/packages/member" "$PROJECT_B/apps/unlocked"; do
    printf '%s\n' '{"dependencies":{"foo":"2.0.0"}}' > "$dir/package.json"
  done
  cat > "$app/package-lock.json" <<'JSON'
{
  "lockfileVersion": 3,
  "packages": {
    "": {"dependencies": {"foo": "2.0.0"}, "workspaces": ["packages/*"]},
    "packages/member": {"dependencies": {"foo": "2.0.0"}},
    "node_modules/foo": {"version": "2.1.0"},
    "packages/member/node_modules/foo": {"version": "2.2.0"},
    "node_modules/parent/node_modules/foo": {"version": "9.0.0"},
    "node_modules/parent/node_modules/alias": {"name": "brace-expansion", "version": "1.1.20"}
  }
}
JSON
  git -C "$PROJECT_B" add apps
  git -C "$PROJECT_B" commit -qm nested-lock
  printf 'not JSON\n' > "$app/package-lock.json"

  run_check HEAD

  [ "$status" -eq 1 ] || { echo "$output"; false; }
  printf '%s\n' "$output" | jq -e '
    .incomplete == []
    and ([.findings[] | select(.type == "unresolved-direct-dependency") | .workspace] == ["apps/unlocked"])
    and ([.findings[] | select(.type == "version-drift") | [.workspace, .resolved]] | sort) ==
      [["apps/local npm", "2.1.0"], ["apps/local npm/packages/member", "2.2.0"]]
    and ([.findings[] | select(.type == "security-floor") | [.package, .resolved]] ==
      [["brace-expansion", "1.1.20"]])
  ' >/dev/null || { echo "$output"; false; }
}

@test "Bun resolves nested JSONC locks with scoped workspace and aliased package entries" {
  app="$PROJECT_B/apps/sandbox/snapshot/react"
  mkdir -p "$app/packages/member" "$app/packages/unresolved"
  for dir in "$app" "$app/packages/member" "$app/packages/unresolved"; do
    printf '%s\n' '{"packageManager":"bun@1.4.5","dependencies":{"foo":"2.0.0"}}' > "$dir/package.json"
  done
  cat > "$app/bun.lock" <<'JSONC'
{
  "lockfileVersion": 1,
  "configVersion": 1,
  "workspaces": {
    "": {"dependencies": {"foo": "2.0.0"}},
    "packages/member": {"name": "@scope/member", "dependencies": {"foo": "2.0.0"}},
    "packages/unresolved": {"name": "@scope/unresolved", "optionalDependencies": {"foo": "2.0.0"}, "unresolved": ["foo"]},
  },
  "packages": {
    "@scope/member": ["@scope/member@workspace:packages/member"],
    "@scope/unresolved": ["@scope/unresolved@workspace:packages/unresolved"],
    "foo": ["foo@2.1.0", "https://registry.example/fixture.tgz", {}, "sha512-fixture"],
    "@scope/member/foo": ["foo@2.2.0", "", {}, "sha512-fixture"],
    "parent/foo": ["foo@9.0.0", "", {}, "sha512-fixture"],
    "parent/alias": ["brace-expansion@2.1.6", "", { /* package metadata */ }, "sha512-fixture"], // trailing comment
  },
}
JSONC

  run_check

  [ "$status" -eq 1 ] || { echo "$output"; false; }
  printf '%s\n' "$output" | jq -e '
    .incomplete == []
    and ([.findings[] | select(.type == "version-drift") | [.workspace, .resolved]] | sort) ==
      [["apps/sandbox/snapshot/react", "2.1.0"], ["apps/sandbox/snapshot/react/packages/member", "2.2.0"]]
    and ([.findings[] | select(.type == "unresolved-direct-dependency") | .workspace] ==
      ["apps/sandbox/snapshot/react/packages/unresolved"])
    and ([.findings[] | select(.type == "security-floor") | [.package, .resolved]] ==
      [["brace-expansion", "2.1.6"]])
  ' >/dev/null || { echo "$output"; false; }
}

@test "invalid nested locks and truncated pnpm documents make their project incomplete" {
  app="$PROJECT_B/apps/invalid"
  mkdir -p "$app"
  printf '%s\n' '{}' > "$app/package.json"
  printf '%s\n' '{"lockfileVersion":3,"packages":[]}' > "$app/package-lock.json"
  run_check
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  printf '%s\n' "$output" | jq -e '
    ([.incomplete[] | select(.project == "repo-b") | .reason | contains("apps/invalid/package-lock.json")] == [true])
    and ([.projects[].name] == ["repo-a"])
  ' >/dev/null || { echo "$output"; false; }

  rm "$app/package-lock.json"
  # An empty table with a comma is invalid even in JSONC.
  printf '%s\n' '{"lockfileVersion":1,"workspaces":{"":{,}}}' > "$app/bun.lock"
  printf '\n---\nimporters:\n' >> "$PROJECT_A/pnpm-lock.yaml"
  run_check
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  printf '%s\n' "$output" | jq -e '
    .projects == []
    and ([.incomplete[] | select(.project == "repo-a") | .reason | contains("pnpm-lock.yaml")] == [true])
    and ([.incomplete[] | select(.project == "repo-b") | .reason | contains("apps/invalid/bun.lock")] == [true])
  ' >/dev/null || { echo "$output"; false; }
}

@test "expired exceptions fail even when dependency versions match" {
  jq '.exceptions = [{id:"expired",project:"repo-a",workspace:".",ecosystem:"npm",package:"foo",reason:"fixture",owner:"platform",replacement_condition:"remove fixture",expires_on:"2026-07-20"}]' \
    "$FIXTURE_COPY/baseline.json" > "$FIXTURE_COPY/baseline-expired.json"
  mv "$FIXTURE_COPY/baseline-expired.json" "$FIXTURE_COPY/baseline.json"

  run_check

  [ "$status" -eq 1 ]
  printf '%s' "$output" | jq -e '.findings[] | select(.type == "expired-exception" and .exception == "expired")' >/dev/null
}

@test "snapshot discovers shared direct dependencies from available local worktrees" {
  run env TRELLIS_HOME="$TRELLIS_HOME" node "$CLI" snapshot \
    --baseline "$FIXTURE_COPY/baseline.json" \
    --home "$TRELLIS_HOME" \
    --fleet personal \
    --ref worktree \
    --json

  [ "$status" -eq 0 ]
  printf '%s' "$output" | jq -e '.packages[] | select(.ecosystem == "npm" and .name == "foo")' >/dev/null
  printf '%s' "$output" | jq -e '.packages[] | select(.ecosystem == "pypi" and .name == "fastapi")' >/dev/null
}

@test "fleet selection never reads a same-machine worktree from another fleet" {
  work_project="$SANDBOX/work volume/work only"
  mkdir -p "$work_project"
  make_repo "$work_project" work-only
  register_project work work-only "$work_project"

  run_check

  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -c '[.projects[].fleet] | unique')" = '["personal"]' ]

  run env TRELLIS_HOME="$TRELLIS_HOME" node "$CLI" check \
    --baseline "$FIXTURE_COPY/baseline.json" \
    --home "$TRELLIS_HOME" \
    --fleet work \
    --ref worktree \
    --today 2026-07-21 \
    --json
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r '.projects[0].root')" = "$work_project" ]
}

@test "an explicitly unavailable selected project fails before fetch" {
  run env TRELLIS_HOME="$TRELLIS_HOME" node "$CLI" snapshot \
    --baseline "$FIXTURE_COPY/baseline.json" \
    --home "$TRELLIS_HOME" \
    --fleet personal \
    --project offline \
    --fetch \
    --ref origin/main

  [ "$status" -eq 1 ]
  [[ "$output" == *"project is not eligible for dependency evaluation in local fleet personal: offline"* ]] || { echo "$output"; false; }
  [[ "$output" == *"availability unavailable"* ]] || { echo "$output"; false; }
}

@test "a selected fleet must exist in validated local machine state" {
  write_machine_config personal

  run env TRELLIS_HOME="$TRELLIS_HOME" node "$CLI" snapshot \
    --baseline "$FIXTURE_COPY/baseline.json" \
    --home "$TRELLIS_HOME" \
    --fleet work \
    --ref worktree

  [ "$status" -eq 2 ]
  [[ "$output" == *"selected fleet is not configured locally: work"* ]] || { echo "$output"; false; }
}

@test "retired tracked registry options cannot re-enter the normal path" {
  run env TRELLIS_HOME="$TRELLIS_HOME" node "$CLI" check \
    --registry "$FIXTURE_COPY/registry.md"

  [ "$status" -eq 2 ]
  [[ "$output" == *"--registry is no longer supported"* ]] || { echo "$output"; false; }
}

@test "terminal ledger rows require evidence and risk dispositions require expiry metadata" {
  run node "$CLI" ledger-check --ledger "$FIXTURE_COPY/ledger-valid.json" --today 2026-07-21
  [ "$status" -eq 0 ]

  jq '.findings[0].evidence = [] | .findings[0].disposition = "accepted-risk"' \
    "$FIXTURE_COPY/ledger-valid.json" > "$FIXTURE_COPY/ledger-invalid.json"
  run node "$CLI" ledger-check --ledger "$FIXTURE_COPY/ledger-invalid.json" --today 2026-07-21
  [ "$status" -eq 1 ]
  [[ "$output" == *"terminal disposition requires evidence"* ]] || { echo "$output"; false; }
  [[ "$output" == *"accepted-risk requires owner"* ]] || { echo "$output"; false; }
}

@test "public validator source carries no maintainer-specific absolute path" {
  # `grep`, not `rg`: ripgrep is not on a stock ubuntu runner, and an absent
  # binary exits 127 — which is not 1, so the case failed for the one reason it
  # was never about. A literal `grep -F` answers exactly the same question with a
  # tool every host has.
  run grep -nF '/Users/'"abhishek" "$CLI"
  [ "$status" -eq 1 ] || { echo "$output"; false; }
}

@test "artifact-writing commands refuse to persist state derived from a drifted registry" {
  rm -rf "$PROJECT_B/.git"

  # `snapshot` and `ledger-sync` used to end in a hard exit 0, so a class-4
  # registry state error disappeared at exactly the point where the derived file
  # gets written. Refuse the write and carry the class.
  run env TRELLIS_HOME="$TRELLIS_HOME" node "$CLI" snapshot \
    --baseline "$FIXTURE_COPY/baseline.json" \
    --home "$TRELLIS_HOME" \
    --fleet personal \
    --ref worktree \
    --output "$SANDBOX/baseline-out.json"

  [ "$status" -eq 4 ]
  [[ "$output" == *"STATE-ERROR personal/repo-b"* ]] || { echo "$output"; false; }
  [[ "$output" == *"refusing to write a dependency baseline"* ]] || { echo "$output"; false; }
  [ ! -e "$SANDBOX/baseline-out.json" ]

  # --json suppressed the row report, so the refusal names the rows itself.
  run env TRELLIS_HOME="$TRELLIS_HOME" node "$CLI" ledger-sync \
    --baseline "$FIXTURE_COPY/baseline.json" \
    --ledger "$FIXTURE_COPY/ledger-valid.json" \
    --home "$TRELLIS_HOME" \
    --fleet personal \
    --ref worktree \
    --json \
    --output "$SANDBOX/ledger-out.json"

  [ "$status" -eq 4 ]
  [[ "$output" == *"STATE-ERROR personal/repo-b"* ]] || { echo "$output"; false; }
  [[ "$output" == *"refusing to write a remediation ledger"* ]] || { echo "$output"; false; }
  [ ! -e "$SANDBOX/ledger-out.json" ]
}

@test "an unregistered project selector stays a usage error and notes a drifted sibling" {
  rm -rf "$PROJECT_B/.git"

  run env TRELLIS_HOME="$TRELLIS_HOME" node "$CLI" check \
    --baseline "$FIXTURE_COPY/baseline.json" \
    --home "$TRELLIS_HOME" \
    --fleet personal \
    --project no-such-project \
    --ref worktree \
    --today 2026-07-21
  # Nothing was selected, so a sibling's state error is a note, not the class.
  [ "$status" -eq 2 ] || { echo "$output"; false; }
  [[ "$output" == *"INFO registry-state-outside-selection personal/repo-b"* ]] || { echo "$output"; false; }
  [[ "$output" == *"project is not registered in local fleet personal: no-such-project"* ]] || { echo "$output"; false; }
}

@test "a registry state error outside the selection is info and leaves a scoped exit class alone" {
  # repo-b's root stays present but stops resolving as a canonical Git worktree,
  # so its registry row lists as identity_error while repo-a stays healthy.
  rm -rf "$PROJECT_B/.git"

  run env TRELLIS_HOME="$TRELLIS_HOME" node "$CLI" check \
    --baseline "$FIXTURE_COPY/baseline.json" \
    --home "$TRELLIS_HOME" \
    --fleet personal \
    --project repo-a \
    --ref worktree \
    --today 2026-07-21
  # The selected project is healthy; the sibling row is reported, not counted.
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"INFO registry-state-outside-selection personal/repo-b"* ]] || { echo "$output"; false; }
  [[ "$output" != *"STATE-ERROR personal/repo-b"* ]] || { echo "$output"; false; }

  # The selected project's OWN row failing identity validation is still the
  # state class, not the ordinary ineligible-selection exit 1.
  run env TRELLIS_HOME="$TRELLIS_HOME" node "$CLI" check \
    --baseline "$FIXTURE_COPY/baseline.json" \
    --home "$TRELLIS_HOME" \
    --fleet personal \
    --project repo-b \
    --ref worktree \
    --today 2026-07-21
  [ "$status" -eq 4 ]
  [[ "$output" == *"availability identity_error"* ]] || { echo "$output"; false; }

  # A fleet-wide run selects every row, so the corrupt row carries class 4.
  run env TRELLIS_HOME="$TRELLIS_HOME" node "$CLI" check \
    --baseline "$FIXTURE_COPY/baseline.json" \
    --home "$TRELLIS_HOME" \
    --fleet personal \
    --ref worktree \
    --today 2026-07-21
  [ "$status" -eq 4 ]
  [[ "$output" == *"STATE-ERROR personal/repo-b"* ]] || { echo "$output"; false; }
}

@test "a JSON run names the rows that raised its exit class and notes the rest" {
  # `run --separate-stderr` keeps $output as pure stdout: the child
  # `registry.sh list` writes its own per-row diagnostics to stderr, which would
  # otherwise be merged into the JSON this test parses.
  bats_require_minimum_version 1.5.0
  rm -rf "$PROJECT_B/.git"

  # `state_errors` carries exactly the rows that raised the class; a scoped
  # run's out-of-selection rows are named in `info` instead.
  run --separate-stderr env TRELLIS_HOME="$TRELLIS_HOME" node "$CLI" check \
    --baseline "$FIXTURE_COPY/baseline.json" \
    --home "$TRELLIS_HOME" \
    --fleet personal \
    --project repo-a \
    --ref worktree \
    --json \
    --today 2026-07-21
  [ "$status" -eq 0 ] || { echo "$output"; echo "$stderr"; false; }
  printf '%s\n' "$output" | jq -e '
    (.state_errors | length) == 0
    and ([.info[] | select(.type == "registry-state-outside-selection") | [.project, .availability]] == [["repo-b", "identity_error"]])
  ' >/dev/null || { echo "$output"; false; }

  run --separate-stderr env TRELLIS_HOME="$TRELLIS_HOME" node "$CLI" check \
    --baseline "$FIXTURE_COPY/baseline.json" \
    --home "$TRELLIS_HOME" \
    --fleet personal \
    --ref worktree \
    --json \
    --today 2026-07-21
  [ "$status" -eq 4 ] || { echo "$output"; echo "$stderr"; false; }
  printf '%s\n' "$output" | jq -e '
    (.state_errors | length) == 1
    and .state_errors[0].project == "repo-b"
    and .state_errors[0].availability == "identity_error"
  ' >/dev/null || { echo "$output"; false; }

  # `apply --json` follows the same rule: it is the other machine-output path
  # that exits on `findingsExit`.
  run --separate-stderr env TRELLIS_HOME="$TRELLIS_HOME" node "$CLI" apply \
    --baseline "$FIXTURE_COPY/baseline.json" \
    --home "$TRELLIS_HOME" \
    --fleet personal \
    --project repo-a \
    --ref worktree \
    --json \
    --today 2026-07-21
  [ "$status" -eq 0 ] || { echo "$output"; echo "$stderr"; false; }
  printf '%s\n' "$output" | jq -e '
    (.state_errors | length) == 0
    and ([.info[] | select(.type == "registry-state-outside-selection") | .project] == ["repo-b"])
  ' >/dev/null || { echo "$output"; false; }
}

@test "a failed per-project fetch marks that project incomplete and the run continues" {
  bats_require_minimum_version 1.5.0
  git clone -q --bare "$PROJECT_A" "$SANDBOX/remote a.git"
  git -C "$PROJECT_A" remote add origin "$SANDBOX/remote a.git"
  # repo-b's remote has no main branch: the fetch fails for it alone.
  git init -q --bare "$SANDBOX/remote b.git"
  git -C "$PROJECT_B" remote add origin "$SANDBOX/remote b.git"

  run --separate-stderr env TRELLIS_HOME="$TRELLIS_HOME" node "$CLI" check \
    --baseline "$FIXTURE_COPY/baseline.json" \
    --home "$TRELLIS_HOME" \
    --fleet personal \
    --fetch \
    --ref origin/main \
    --today 2026-07-21 \
    --json

  # Incomplete is not clean, so the class stays 1, but the JSON is written.
  [ "$status" -eq 1 ] || { echo "$output"; echo "$stderr"; false; }
  printf '%s\n' "$output" | jq -e '
    (.incomplete | length) == 1
    and .incomplete[0].project == "repo-b"
    and (.incomplete[0].reason | test("fetch failed"))
    and ([.projects[].name] == ["repo-a"])
    and (.findings | length) == 0
  ' >/dev/null || { echo "$output"; false; }
}

@test "required lanes only cover evaluated projects and unregistered ones become info" {
  jq '(.packages[] | select(.name == "foo") | .lanes[0]) |= (.required = true | .projects = ["repo-a", "repo-b", "ghost"])' \
    "$FIXTURE_COPY/baseline.json" > "$FIXTURE_COPY/baseline-required.json"

  run env TRELLIS_HOME="$TRELLIS_HOME" node "$CLI" check \
    --baseline "$FIXTURE_COPY/baseline-required.json" \
    --home "$TRELLIS_HOME" \
    --fleet personal \
    --project repo-a \
    --ref worktree \
    --today 2026-07-21 \
    --json

  [ "$status" -eq 0 ] || { echo "$output"; false; }
  printf '%s\n' "$output" | jq -e '
    ([.findings[] | select(.type == "missing-required-dependency")] | length) == 0
    and ([.info[] | select(.type == "unregistered-baseline-project") | .project] == ["ghost"])
  ' >/dev/null || { echo "$output"; false; }
}

@test "node pins come from .node-version and .tool-versions and the lane skips trees without package.json" {
  rm "$PROJECT_A/.nvmrc" "$PROJECT_B/.nvmrc"
  printf '24.18.0\n' > "$PROJECT_A/.node-version"
  printf 'python 3.12.7\nnodejs 24.18.0\n' > "$PROJECT_B/.tool-versions"
  python_only="$PROJECT_ROOT/python only"
  mkdir -p "$python_only"
  cp "$PROJECT_A/pyproject.toml" "$PROJECT_A/uv.lock" "$python_only/"
  make_repo "$python_only" python-only
  register_project personal python-only "$python_only"
  jq '(.toolchains[] | select(.name == "node") | .lanes[0].projects) = ["*"]' \
    "$FIXTURE_COPY/baseline.json" > "$FIXTURE_COPY/baseline-node.json"

  run env TRELLIS_HOME="$TRELLIS_HOME" node "$CLI" check \
    --baseline "$FIXTURE_COPY/baseline-node.json" \
    --home "$TRELLIS_HOME" \
    --fleet personal \
    --ref worktree \
    --today 2026-07-21 \
    --json

  [ "$status" -eq 0 ] || { echo "$output"; false; }
  printf '%s\n' "$output" | jq -e '
    ([.findings[] | select(.toolchain == "node")] | length) == 0
    and (.projects[] | select(.name == "python-only") | .not_applicable_toolchains) == ["node"]
  ' >/dev/null || { echo "$output"; false; }

  # A pin that disagrees with the lane is still drift.
  printf 'nodejs 22.1.0\n' > "$PROJECT_B/.tool-versions"
  run env TRELLIS_HOME="$TRELLIS_HOME" node "$CLI" check \
    --baseline "$FIXTURE_COPY/baseline-node.json" \
    --home "$TRELLIS_HOME" \
    --fleet personal \
    --ref worktree \
    --today 2026-07-21 \
    --json
  [ "$status" -eq 1 ]
  printf '%s\n' "$output" | jq -e '.findings[] | select(.type == "toolchain-drift" and .project == "repo-b" and .current == "22.1.0")' >/dev/null
}

@test "worktrees of one clone at the same ref are evaluated once" {
  bats_require_minimum_version 1.5.0
  secondary="$PROJECT_ROOT/repo a second worktree"
  git -C "$PROJECT_A" worktree add -q -b side "$secondary"
  register_project personal repo-a "$secondary"
  jq '(.packages[] | select(.name == "foo") | .lanes[0].version) = "2.0.1"' \
    "$FIXTURE_COPY/baseline.json" > "$FIXTURE_COPY/baseline-drift.json"

  run --separate-stderr env TRELLIS_HOME="$TRELLIS_HOME" node "$CLI" check \
    --baseline "$FIXTURE_COPY/baseline-drift.json" \
    --home "$TRELLIS_HOME" \
    --fleet personal \
    --ref main \
    --today 2026-07-21 \
    --json

  [ "$status" -eq 1 ] || { echo "$output"; echo "$stderr"; false; }
  printf '%s\n' "$output" | jq -e '
    ([.projects[] | select(.name == "repo-a")] | length) == 1
    and ([.projects[] | select(.name == "repo-a") | .collapsed_rows[]] | length) == 1
    and ([.findings[] | select(.project == "repo-a" and .type == "version-drift" and .package == "foo")] | length) == 1
  ' >/dev/null || { echo "$output"; false; }
}

# Writes snapshot.json and its manifest.json the way a scheduled task
# materializes them: the manifest names the file, its fleet, digest and counts.
materialize_snapshot() {
  local dir="$1" fleet="${2:-personal}"
  mkdir -p "$dir"
  bash "$ROOT/scripts/registry.sh" list --home "$TRELLIS_HOME" --fleet "$fleet" --json > "$dir/snapshot.json" 2>/dev/null
  jq -n --arg fleet "$fleet" --arg sha "$(shasum -a 256 "$dir/snapshot.json" | cut -d' ' -f1)" \
    --slurpfile listing "$dir/snapshot.json" '
    ($listing[0].entries) as $rows | {
      schema_version: 1, status: "ready", fleet: $fleet, task: "dep-consistency",
      files: {snapshot: "snapshot.json"},
      snapshot: {
        sha256: $sha,
        entry_count: ($rows | length),
        identity_error_entry_count: ([$rows[] | select(.availability == "identity_error")] | length),
        unavailable_entry_count: ([$rows[] | select(.availability == "unavailable")] | length)
      }
    }' > "$dir/manifest.json"
}

run_snapshot_check() {
  run --separate-stderr env TRELLIS_HOME="$TRELLIS_HOME" node "$CLI" "${2:-check}" \
    --baseline "$FIXTURE_COPY/baseline.json" \
    --home "$TRELLIS_HOME" \
    --fleet personal \
    --snapshot "$1" \
    --ref worktree \
    --today 2026-07-21 \
    --json
}

@test "--snapshot evaluates a materialized registry listing instead of the live registry" {
  bats_require_minimum_version 1.5.0
  materialize_snapshot "$SANDBOX/task"
  # The live roster grows after materialization; the pinned run must not see it.
  late="$PROJECT_ROOT/late arrival"
  mkdir -p "$late"
  cp "$PROJECT_B/package.json" "$PROJECT_B/package-lock.json" "$late/"
  make_repo "$late" late-arrival
  register_project personal late-arrival "$late"

  run_snapshot_check "$SANDBOX/task/snapshot.json"

  [ "$status" -eq 0 ] || { echo "$output"; echo "$stderr"; false; }
  [ "$(printf '%s\n' "$output" | jq -c '[.projects[].name] | sort')" = '["repo-a","repo-b"]' ]
}

@test "--snapshot refuses a listing whose digest does not match its manifest" {
  bats_require_minimum_version 1.5.0
  materialize_snapshot "$SANDBOX/task"
  # Drop repo-b after materialization: a stale or edited listing.
  jq '.entries |= map(select(.project_id != "repo-b"))' "$SANDBOX/task/snapshot.json" > "$SANDBOX/edited.json"
  mv "$SANDBOX/edited.json" "$SANDBOX/task/snapshot.json"

  run_snapshot_check "$SANDBOX/task/snapshot.json"

  [ "$status" -eq 4 ] || { echo "$output"; echo "$stderr"; false; }
  [[ "$stderr" == *"does not match its manifest"* ]] || { echo "$stderr"; false; }
  [ -z "$output" ]
}

@test "--snapshot refuses a manifest for another fleet" {
  bats_require_minimum_version 1.5.0
  materialize_snapshot "$SANDBOX/task"
  jq '.fleet = "work"' "$SANDBOX/task/manifest.json" > "$SANDBOX/manifest.json"
  mv "$SANDBOX/manifest.json" "$SANDBOX/task/manifest.json"

  run_snapshot_check "$SANDBOX/task/snapshot.json"

  [ "$status" -eq 2 ] || { echo "$output"; echo "$stderr"; false; }
  [[ "$stderr" == *"is for fleet work, not the selected fleet personal"* ]] || { echo "$stderr"; false; }
  [ -z "$output" ]
}

@test "--snapshot refuses a manifest that is not ready or is missing" {
  bats_require_minimum_version 1.5.0
  materialize_snapshot "$SANDBOX/task"
  jq '.status = "planned"' "$SANDBOX/task/manifest.json" > "$SANDBOX/manifest.json"
  mv "$SANDBOX/manifest.json" "$SANDBOX/task/manifest.json"

  run_snapshot_check "$SANDBOX/task/snapshot.json"
  [ "$status" -eq 4 ] || { echo "$output"; echo "$stderr"; false; }
  [[ "$stderr" == *"is not ready (status planned)"* ]] || { echo "$stderr"; false; }

  rm "$SANDBOX/task/manifest.json"
  run_snapshot_check "$SANDBOX/task/snapshot.json"
  [ "$status" -eq 4 ] || { echo "$output"; echo "$stderr"; false; }
  [[ "$stderr" == *"has no sibling materialization manifest.json"* ]] || { echo "$stderr"; false; }
}

@test "--snapshot refuses identity rows its manifest did not record" {
  bats_require_minimum_version 1.5.0
  materialize_snapshot "$SANDBOX/task"
  jq '.snapshot.identity_error_entry_count = 1' "$SANDBOX/task/manifest.json" > "$SANDBOX/manifest.json"
  mv "$SANDBOX/manifest.json" "$SANDBOX/task/manifest.json"

  run_snapshot_check "$SANDBOX/task/snapshot.json"

  [ "$status" -eq 4 ] || { echo "$output"; echo "$stderr"; false; }
  [[ "$stderr" == *"identity_error_entry_count 0; its manifest records 1"* ]] || { echo "$stderr"; false; }
}

@test "--snapshot is refused by artifact-writing commands" {
  bats_require_minimum_version 1.5.0
  materialize_snapshot "$SANDBOX/task"

  run_snapshot_check "$SANDBOX/task/snapshot.json" snapshot
  [ "$status" -eq 2 ] || { echo "$output"; echo "$stderr"; false; }
  [[ "$stderr" == *"--snapshot is only accepted by check and apply"* ]] || { echo "$stderr"; false; }
  [ -z "$output" ]

  run --separate-stderr env TRELLIS_HOME="$TRELLIS_HOME" node "$CLI" ledger-sync \
    --baseline "$FIXTURE_COPY/baseline.json" \
    --ledger "$FIXTURE_COPY/ledger-valid.json" \
    --home "$TRELLIS_HOME" \
    --fleet personal \
    --snapshot "$SANDBOX/task/snapshot.json" \
    --ref worktree \
    --output "$SANDBOX/ledger-out.json"
  [ "$status" -eq 2 ] || { echo "$output"; echo "$stderr"; false; }
  [ ! -e "$SANDBOX/ledger-out.json" ]
}

@test "a direct dependency no lock resolves is unresolved, not resolved to its declared range" {
  rm "$PROJECT_B/package-lock.json" "$PROJECT_B/uv.lock"

  run_check

  [ "$status" -eq 1 ] || { echo "$output"; false; }
  printf '%s\n' "$output" | jq -e '
    ([.findings[] | select(.type == "unresolved-direct-dependency" and .project == "repo-b") | .package] | sort) == ["fastapi", "foo"]
    and ([.findings[] | select(.type == "version-drift")] | length) == 0
  ' >/dev/null || { echo "$output"; false; }
}

@test "a malformed nested package.json makes its project incomplete, not a silent warning" {
  mkdir -p "$PROJECT_B/apps/broken"
  printf '{"dependencies": {' > "$PROJECT_B/apps/broken/package.json"

  run_check

  [ "$status" -eq 1 ] || { echo "$output"; false; }
  printf '%s\n' "$output" | jq -e '
    (.incomplete | length) == 1
    and .incomplete[0].project == "repo-b"
    and (.incomplete[0].reason | contains("apps/broken/package.json"))
    and ([.projects[].name] == ["repo-a"])
  ' >/dev/null || { echo "$output"; false; }
}

@test "a malformed root manifest or lockfile makes its project incomplete instead of crashing" {
  bats_require_minimum_version 1.5.0
  for file in package.json package-lock.json uv.lock; do
    cp "$PROJECT_B/$file" "$SANDBOX/$file.orig"
    printf 'not a %s\n' "$file" > "$PROJECT_B/$file"

    run_check
    [ "$status" -eq 1 ] || { echo "$file: $output"; false; }
    printf '%s\n' "$output" | jq -e --arg file "$file" '
      (.incomplete | length) == 1
      and .incomplete[0].project == "repo-b"
      and (.incomplete[0].reason | contains($file))
    ' >/dev/null || { echo "$file: $output"; false; }

    cp "$SANDBOX/$file.orig" "$PROJECT_B/$file"
  done

  # pnpm-lock.yaml is line-parsed, so a file with no lockfileVersion header is malformed.
  printf 'importers:\n' > "$PROJECT_A/pnpm-lock.yaml"
  run --separate-stderr env TRELLIS_HOME="$TRELLIS_HOME" node "$CLI" check \
    --baseline "$FIXTURE_COPY/baseline.json" \
    --home "$TRELLIS_HOME" \
    --fleet personal \
    --ref worktree \
    --today 2026-07-21
  [ "$status" -eq 1 ] || { echo "$output"; echo "$stderr"; false; }
  [[ "$stderr" == *"INCOMPLETE personal/repo-a"*"pnpm-lock.yaml"* ]] || { echo "$stderr"; false; }
}

@test "an evaluated project missing a required dependency is reported" {
  # typescript is declared only by repo-a.
  jq '(.packages[] | select(.name == "typescript") | .lanes[0]) |= (.required = true | .projects = ["repo-a", "repo-b"])' \
    "$FIXTURE_COPY/baseline.json" > "$FIXTURE_COPY/baseline-required.json"

  run env TRELLIS_HOME="$TRELLIS_HOME" node "$CLI" check \
    --baseline "$FIXTURE_COPY/baseline-required.json" \
    --home "$TRELLIS_HOME" \
    --fleet personal \
    --ref worktree \
    --today 2026-07-21 \
    --json

  [ "$status" -eq 1 ] || { echo "$output"; false; }
  printf '%s\n' "$output" | jq -e '
    [.findings[] | select(.type == "missing-required-dependency") | [.project, .package]] == [["repo-b", "typescript"]]
  ' >/dev/null || { echo "$output"; false; }
}

@test "a required lane for every project checks each evaluated project not owned by another lane" {
  jq '(.packages[] | select(.name == "typescript") | .lanes[0]) |= (.required = true | .projects = ["*"])' \
    "$FIXTURE_COPY/baseline.json" > "$FIXTURE_COPY/baseline-required.json"

  run env TRELLIS_HOME="$TRELLIS_HOME" node "$CLI" check \
    --baseline "$FIXTURE_COPY/baseline-required.json" \
    --home "$TRELLIS_HOME" \
    --fleet personal \
    --ref worktree \
    --today 2026-07-21 \
    --json
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  printf '%s\n' "$output" | jq -e '
    [.findings[] | select(.type == "missing-required-dependency") | .project] == ["repo-b"]
  ' >/dev/null || { echo "$output"; false; }

  # A project another lane names explicitly is governed by that lane instead.
  jq '(.packages[] | select(.name == "typescript") | .lanes) += [{id: "legacy", version: "5.9.3", projects: ["repo-b"]}]' \
    "$FIXTURE_COPY/baseline-required.json" > "$FIXTURE_COPY/baseline-required-legacy.json"
  run env TRELLIS_HOME="$TRELLIS_HOME" node "$CLI" check \
    --baseline "$FIXTURE_COPY/baseline-required-legacy.json" \
    --home "$TRELLIS_HOME" \
    --fleet personal \
    --ref worktree \
    --today 2026-07-21 \
    --json
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "worktrees of one clone at different commits are evaluated separately" {
  bats_require_minimum_version 1.5.0
  secondary="$PROJECT_ROOT/repo a second worktree"
  git -C "$PROJECT_A" worktree add -q -b side "$secondary"
  printf 'side\n' > "$secondary/side.txt"
  git -C "$secondary" add side.txt
  git -C "$secondary" commit -q -m side
  register_project personal repo-a "$secondary"

  run --separate-stderr env TRELLIS_HOME="$TRELLIS_HOME" node "$CLI" check \
    --baseline "$FIXTURE_COPY/baseline.json" \
    --home "$TRELLIS_HOME" \
    --fleet personal \
    --ref HEAD \
    --today 2026-07-21 \
    --json

  [ "$status" -eq 0 ] || { echo "$output"; echo "$stderr"; false; }
  printf '%s\n' "$output" | jq -e --arg main "$(git -C "$PROJECT_A" rev-parse HEAD)" --arg side "$(git -C "$secondary" rev-parse HEAD)" '
    [.projects[] | select(.name == "repo-a")] as $rows
    | ($rows | length) == 2
    and ([$rows[].collapsed_rows[]] | length) == 0
    and ([$rows[].commit] | sort) == ([$main, $side] | sort)
  ' >/dev/null || { echo "$output"; false; }
}

@test "--ref worktree evaluates every registered worktree's own tree" {
  bats_require_minimum_version 1.5.0
  secondary="$PROJECT_ROOT/repo a second worktree"
  git -C "$PROJECT_A" worktree add -q -b side "$secondary"
  register_project personal repo-a "$secondary"

  run --separate-stderr env TRELLIS_HOME="$TRELLIS_HOME" node "$CLI" check \
    --baseline "$FIXTURE_COPY/baseline.json" \
    --home "$TRELLIS_HOME" \
    --fleet personal \
    --ref worktree \
    --today 2026-07-21 \
    --json

  [ "$status" -eq 0 ] || { echo "$output"; echo "$stderr"; false; }
  printf '%s\n' "$output" | jq -e --arg secondary "$secondary" '
    [.projects[] | select(.name == "repo-a")] as $rows
    | ($rows | length) == 2
    and ([$rows[].collapsed_rows[]] | length) == 0
    and ([$rows[].root] | index($secondary)) != null
  ' >/dev/null || { echo "$output"; false; }
}

@test "--fetch fetches the evaluated origin branch and refuses refs it cannot refresh" {
  bats_require_minimum_version 1.5.0
  git -C "$PROJECT_A" branch side
  git -C "$PROJECT_A" checkout -q side
  printf 'side\n' > "$PROJECT_A/side.txt"
  git -C "$PROJECT_A" add side.txt
  git -C "$PROJECT_A" commit -q -m side
  git -C "$PROJECT_A" checkout -q main
  git clone -q --bare "$PROJECT_A" "$SANDBOX/remote a.git"
  git -C "$PROJECT_A" remote add origin "$SANDBOX/remote a.git"

  run --separate-stderr env TRELLIS_HOME="$TRELLIS_HOME" node "$CLI" check \
    --baseline "$FIXTURE_COPY/baseline.json" \
    --home "$TRELLIS_HOME" \
    --fleet personal \
    --project repo-a \
    --fetch \
    --ref origin/side \
    --today 2026-07-21 \
    --json
  [ "$status" -eq 0 ] || { echo "$output"; echo "$stderr"; false; }
  [ "$(printf '%s\n' "$output" | jq -r '.projects[0].commit')" = "$(git -C "$PROJECT_A" rev-parse side)" ]

  # A local branch or bare SHA has no origin branch to refresh.
  run --separate-stderr env TRELLIS_HOME="$TRELLIS_HOME" node "$CLI" check \
    --baseline "$FIXTURE_COPY/baseline.json" \
    --home "$TRELLIS_HOME" \
    --fleet personal \
    --project repo-a \
    --fetch \
    --ref main \
    --today 2026-07-21 \
    --json
  [ "$status" -eq 2 ] || { echo "$output"; echo "$stderr"; false; }
  [[ "$stderr" == *"--fetch requires an origin/<branch> ref"* ]] || { echo "$stderr"; false; }
}

@test "--snapshot refuses symlinked files and an unidentified manifest" {
  bats_require_minimum_version 1.5.0
  materialize_snapshot "$SANDBOX/real"

  mkdir -p "$SANDBOX/linked-snapshot"
  cp "$SANDBOX/real/manifest.json" "$SANDBOX/linked-snapshot/manifest.json"
  ln -s "$SANDBOX/real/snapshot.json" "$SANDBOX/linked-snapshot/snapshot.json"
  run_snapshot_check "$SANDBOX/linked-snapshot/snapshot.json"
  [ "$status" -eq 4 ] || { echo "$output"; echo "$stderr"; false; }
  [[ "$stderr" == *"snapshot.json is a symlink"* ]] || { echo "$stderr"; false; }

  mkdir -p "$SANDBOX/linked-manifest"
  cp "$SANDBOX/real/snapshot.json" "$SANDBOX/linked-manifest/snapshot.json"
  ln -s "$SANDBOX/real/manifest.json" "$SANDBOX/linked-manifest/manifest.json"
  run_snapshot_check "$SANDBOX/linked-manifest/snapshot.json"
  [ "$status" -eq 4 ] || { echo "$output"; echo "$stderr"; false; }
  [[ "$stderr" == *"manifest.json is a symlink"* ]] || { echo "$stderr"; false; }

  jq '.schema_version = 2' "$SANDBOX/real/manifest.json" > "$SANDBOX/manifest.json"
  cp "$SANDBOX/manifest.json" "$SANDBOX/real/manifest.json"
  run_snapshot_check "$SANDBOX/real/snapshot.json"
  [ "$status" -eq 4 ] || { echo "$output"; echo "$stderr"; false; }
  [[ "$stderr" == *"schema_version 2"* ]] || { echo "$stderr"; false; }

  jq '.schema_version = 1 | del(.task)' "$SANDBOX/real/manifest.json" > "$SANDBOX/manifest.json"
  cp "$SANDBOX/manifest.json" "$SANDBOX/real/manifest.json"
  run_snapshot_check "$SANDBOX/real/snapshot.json"
  [ "$status" -eq 4 ] || { echo "$output"; echo "$stderr"; false; }
  [[ "$stderr" == *"names no task"* ]] || { echo "$stderr"; false; }
}
