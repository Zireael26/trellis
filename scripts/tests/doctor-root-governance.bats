#!/usr/bin/env bats
# hc_root_governance (spec 087 W12, SC-13): the parent root grows only through
# a Root ledger row in core-rules/references/rule-governance.md that names the
# PR. Cases drive the doctor function against a fixture canonical tree.

REPO_ROOT="$(CDPATH= cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
HEALTH_CHECKS="$REPO_ROOT/scripts/lib/health-checks.sh"
DOCTOR="$REPO_ROOT/scripts/doctor.sh"

load helpers/release-fixture
load helpers/t25-portable

setup() {
  CANON="$BATS_TEST_TMPDIR/canon"
  mkdir -p "$CANON/core-rules/references"
}

teardown() {
  [ -z "${T25_SANDBOX:-}" ] || t25_teardown_sandbox
}

root_of() { # <bytes>
  head -c "$1" /dev/zero | tr '\0' 'x' > "$CANON/core-rules/AGENTS.md"
}

ledger() { # <row>...: table rows under the Root ledger heading
  {
    printf '# Rule governance\n\n## Promotion\n\n| 2026-01-01 | 99999 | #1 | not a ledger row |\n\n'
    printf '## Root ledger\n\n| Date | Root bytes | PR | Change |\n|---|---|---|---|\n'
    printf '%s\n' "$@"
  } > "$CANON/core-rules/references/rule-governance.md"
}

row() {
  run env -i HOME="$HOME" PATH=/usr/bin:/bin /bin/bash --noprofile --norc -c \
    '. "$1"; hc_root_governance "$2"' _ "$HEALTH_CHECKS" "$1"
}

@test "a root matching the newest ledger row passes" {
  root_of 6000
  ledger '| 2026-12-11 | 6000 | baseline | first |'
  row "$CANON"
  [ "$status" -eq 0 ] || { echo "$status $output"; false; }
  [[ "$output" == *"matching the newest ledger row"* ]] || { echo "$output"; false; }
}

@test "a root that grew past the ledger is an ERROR" {
  root_of 6001
  ledger '| 2026-12-11 | 6000 | baseline | first |'
  row "$CANON"
  [ "$status" -eq 1 ] || { echo "$status $output"; false; }
  [[ "$output" == *"6001 bytes, above the ledger's 6000"* ]] || { echo "$output"; false; }
}

@test "growth recorded in a row that names its PR passes" {
  root_of 6200
  ledger '| 2026-12-11 | 6000 | baseline | first |' \
    '| 2026-12-20 | 6,200 | #655 | promote a rule |'
  row "$CANON"
  [ "$status" -eq 0 ] || { echo "$status $output"; false; }
  ledger '| 2026-12-11 | 6000 | baseline | first |' \
    '| 2026-12-20 | 6200 | https://github.com/o/r/pull/655 | promote a rule |'
  row "$CANON"
  [ "$status" -eq 0 ] || { echo "$status $output"; false; }
}

@test "a growth row without a PR is an ERROR even when the root matches it" {
  root_of 6200
  ledger '| 2026-12-11 | 6000 | baseline | first |' \
    '| 2026-12-20 | 6200 | owner said ok | promote a rule |'
  row "$CANON"
  [ "$status" -eq 1 ] || { echo "$status $output"; false; }
  [[ "$output" == *"2026-12-20 (6200 bytes) raises the root without naming its PR"* ]] || { echo "$output"; false; }
}

@test "a shrink row needs no PR, and a root below the newest row warns" {
  root_of 5000
  ledger '| 2026-12-11 | 6000 | baseline | first |' \
    '| 2026-12-20 | 5500 | prune pass | shrink |'
  row "$CANON"
  [ "$status" -eq 2 ] || { echo "$status $output"; false; }
  [[ "$output" == *"5000 bytes, below the ledger's 5500"* ]] || { echo "$output"; false; }
}

@test "an annotated Root bytes cell is an ERROR, not a bigger number" {
  root_of 6200
  ledger '| 2026-12-11 | 6000 | baseline | first |' \
    '| 2026-12-20 | 6200 (was 6000) | #655 | promote a rule |'
  row "$CANON"
  [ "$status" -eq 1 ] || { echo "$status $output"; false; }
  [[ "$output" == *"2026-12-20 has a Root bytes cell that is not a single number"* ]] || { echo "$output"; false; }
  # A unit suffix and thousands separators are still one number.
  ledger '| 2026-12-11 | 6000 | baseline | first |' \
    '| 2026-12-20 | 6,200 bytes | #655 | promote a rule |'
  row "$CANON"
  [ "$status" -eq 0 ] || { echo "$status $output"; false; }
}

@test "a ledger with no rows is an ERROR" {
  root_of 6000
  ledger
  row "$CANON"
  [ "$status" -eq 1 ] || { echo "$status $output"; false; }
  [[ "$output" == *"no Root ledger rows"* ]] || { echo "$output"; false; }
}

@test "no ledger file skips the row" {
  root_of 6000
  row "$CANON"
  [ "$status" -eq 0 ] || { echo "$status $output"; false; }
  [[ "$output" == *"skipped"* ]] || { echo "$output"; false; }
}

@test "the shipped root matches its ledger" {
  row "$REPO_ROOT"
  [ "$status" -eq 0 ] || { echo "$status $output"; false; }
}

# --- end to end: portable trellis doctor on installed release payloads -------

# rules_release <version> <root bytes> <ledger row>...: install a sealed release
# that carries a parent root of the given size and a Root ledger.
rules_release() {
  local version="$1" bytes="$2" src
  shift 2
  src="$T25_SANDBOX/rules release $version"
  mkdir -p "$src"
  (cd "$T25_SANDBOX/release source" && tar --exclude=.git -cf - .) | (cd "$src" && tar -xf -)
  mkdir -p "$src/core-rules/references"
  head -c "$bytes" /dev/zero | tr '\0' 'x' > "$src/core-rules/AGENTS.md"
  {
    printf '# Rule governance\n\n## Root ledger\n\n| Date | Root bytes | PR | Change |\n|---|---|---|---|\n'
    printf '%s\n' "$@"
  } > "$src/core-rules/references/rule-governance.md"
  printf '%s\n' "$version" > "$src/core-rules/VERSION"
  release_fixture_install "$T25_USER_HOME" "$T25_TRELLIS_HOME" "$version" "$src"
}

use_active_release() {
  local cfg="$T25_TRELLIS_HOME/config.json"
  jq --arg r "$1" '.active_cli_release = $r' "$cfg" > "$cfg.tmp"
  mv "$cfg.tmp" "$cfg"
  chmod 600 "$cfg"
}

portable_doctor() {
  run t25_attachment_env env DOCKER_HOST=unix:///nonexistent/docker.sock \
    bash "$DOCTOR" --home "$T25_TRELLIS_HOME"
}

doctor_errors() {
  printf '%s\n' "$output" | sed -n 's/^✗ \([0-9][0-9]*\) error(s).*/\1/p'
}

@test "portable doctor counts an ERROR for an active release whose root grew past its ledger" {
  t25_setup_attachment_fixture
  rules_release 1.2.4 6100 '| 2026-12-11 | 6000 | baseline | first |' \
    '| 2026-12-20 | 6100 | #655 | promote a rule |'
  rules_release 1.2.5 6100 '| 2026-12-11 | 6000 | baseline | first |'

  use_active_release 1.2.4
  portable_doctor
  t25_contains "$output" '== Release parent rules =='
  t25_contains "$output" '✓ root-governance: core-rules/AGENTS.md is 6100 bytes, matching the newest ledger row'
  ledgered_errors="$(doctor_errors)"
  [ -n "$ledgered_errors" ] || { echo "no summary line: $output"; false; }

  use_active_release 1.2.5
  portable_doctor
  [ "$status" -ne 0 ] || { echo "expected nonzero doctor exit: $output"; false; }
  t25_contains "$output" 'release 1.2.5'
  t25_contains "$output" "✗ root-governance: core-rules/AGENTS.md is 6100 bytes, above the ledger's 6000"
  # The unledgered growth is the only difference between the two runs.
  [ "$(doctor_errors)" -eq $((ledgered_errors + 1)) ] || { echo "errors $(doctor_errors) vs $ledgered_errors: $output"; false; }
}

@test "portable doctor reports an ERROR for an adopted release whose root grew past its ledger" {
  t25_setup_attachment_fixture
  rules_release 1.2.5 6100 '| 2026-12-11 | 6000 | baseline | first |'
  T25_RELEASE=1.2.5
  # Like the other doctor suites, only the attachment itself matters here; the
  # post-attach readiness check cannot start inside the fixture.
  t25_attach >/dev/null 2>&1 || true
  portable_doctor
  t25_contains "$output" 't25-fixture-project'
  [ "$status" -ne 0 ] || { echo "expected nonzero doctor exit: $output"; false; }
  t25_contains "$output" 'release 1.2.5'
  t25_contains "$output" "✗ root-governance: core-rules/AGENTS.md is 6100 bytes, above the ledger's 6000"
}

@test "portable doctor warns on an active release root over the 6,500-byte ceiling" {
  t25_setup_attachment_fixture
  rules_release 1.2.4 7000 '| 2026-12-11 | 7000 | baseline | first |'
  use_active_release 1.2.4
  portable_doctor
  t25_contains "$output" '⚠ claudemd-budget: core-rules/AGENTS.md is 7000 bytes (budget: 6500)'
  t25_contains "$output" '✓ root-governance: core-rules/AGENTS.md is 7000 bytes, matching the newest ledger row'
}
