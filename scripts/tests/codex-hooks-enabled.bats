#!/usr/bin/env bats
# Narrow config-intent observation, not evidence of native runtime activation.
# Private fixtures and a CLI stub: never execute Codex or read live config.
REPO="$(cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
export TRELLIS_TEST_REAL_HOME="${HOME:-}"
# shellcheck source=helpers/trusted-stub-bin.bash
. "$BATS_TEST_DIRNAME/helpers/trusted-stub-bin.bash"

setup() {
  SANDBOX="$(mktemp -d "$BATS_TEST_TMPDIR/codex-config.XXXXXX")"
  export CODEX_HOME="$SANDBOX/codex"
  mkdir -p "$CODEX_HOME"
  # The codex stub must live in a trusted directory (see the helper): the
  # presence probe refuses a stub under the temp sandbox.
  TRUSTED_BIN="$(trusted_stub_bin_create)"
  printf '#!/usr/bin/env bash\nexit 99\n' > "$TRUSTED_BIN/codex"
  chmod 755 "$TRUSTED_BIN/codex"
  unset TRELLIS_ATTACH_CALLER_PATH
  export PATH="$TRUSTED_BIN:/usr/bin:/bin"
  # shellcheck disable=SC1090
  . "$REPO/scripts/lib/health-checks.sh"
  HARNESSES=(claude codex)
  pg_has_harness() { local t="$1" h; for h in "${HARNESSES[@]}"; do [ "$h" = "$t" ] && return 0; done; return 1; }
}

teardown() {
  [ -n "$SANDBOX" ] && rm -rf "$SANDBOX"
  trusted_stub_bin_remove "$TRUSTED_BIN"
}
_write_cfg() { printf '%s\n' "$@" > "$CODEX_HOME/config.toml"; }
_truthful() {
  [[ "$output" != *"hooks active"* && "$output" != *"NO-OP"* && "$output" != *"will NOT run"* && "$output" != *"fix: set"* ]] || false
}
_unknown() {
  [ "$status" -eq "$HC_INFO" ]
  [[ "$output" == *"unknown"* ]] || return 1
  [[ "$output" == *"native activation unverified"* ]] || return 1
  _truthful
}

@test "codex not selected -> OK n/a" {
  HARNESSES=(claude)
  run hc_codex_hooks_enabled
  [ "$status" -eq "$HC_OK" ]
  [[ "$output" == *"n/a"* ]] || false
}

@test "explicit true is configured intent only -> INFO" {
  _write_cfg '[features]' 'hooks = true'
  run hc_codex_hooks_enabled
  [ "$status" -eq "$HC_INFO" ]
  [[ "$output" == *"configured intent: [features] hooks = true"* ]] || false
  [[ "$output" == *"native activation unverified"* ]] || false
  _truthful
}

@test "unset and non-features declarations are unknown -> INFO" {
  _write_cfg '[features]' 'other = true' '[unrelated]' 'hooks = true'
  run hc_codex_hooks_enabled
  _unknown
  _write_cfg '[hooks.state]' 'hooks = true'
  run hc_codex_hooks_enabled
  _unknown
}

@test "explicit false is configured intent only -> WARN" {
  _write_cfg '[features]' 'hooks = false'
  run hc_codex_hooks_enabled
  [ "$status" -eq "$HC_WARN" ]
  [[ "$output" == *"configured intent: [features] hooks = false"* ]] || false
  [[ "$output" == *"native activation unverified"* ]] || false
  _truthful
}

@test "missing config is unknown, not certain failure -> INFO" {
  run hc_codex_hooks_enabled
  _unknown
  [[ "$output" == *"absent"* ]] || false
}

@test "malformed scalars and conflicting or repeated declarations are unknown" {
  local scalar
  for scalar in trueish 'true junk' 'false junk' '"true"' TRUE ''; do
    _write_cfg '[features]' "hooks = $scalar"
    run hc_codex_hooks_enabled
    _unknown
  done
  _write_cfg '[features]' 'hooks = true' 'hooks = false'
  run hc_codex_hooks_enabled
  _unknown
  _write_cfg '[features]' 'hooks = true' '[features]' 'hooks = true'
  run hc_codex_hooks_enabled
  _unknown
  _write_cfg '[features.extra]' 'hooks = true'
  run hc_codex_hooks_enabled
  _unknown
}

@test "ordinary inline comments are accepted on exact features table and scalar" {
  _write_cfg ' [features] # intent' ' hooks = true # enabled intent'
  run hc_codex_hooks_enabled
  [ "$status" -eq "$HC_INFO" ]
  [[ "$output" == *"configured intent: [features] hooks = true"* ]] || false
  _truthful
  _write_cfg '[features]' 'hooks = false # disabled intent'
  run hc_codex_hooks_enabled
  [ "$status" -eq "$HC_WARN" ]
  [[ "$output" == *"configured intent: [features] hooks = false"* ]] || false
  _truthful
}

@test "config read failure warns with unknown observation" {
  _write_cfg '[features]' 'hooks = true'
  chmod 000 "$CODEX_HOME/config.toml"
  run hc_codex_hooks_enabled
  [ "$status" -eq "$HC_WARN" ]
  [[ "$output" == *"unknown"* ]] || false
  [[ "$output" == *"read"* ]] || false
  _truthful
}

@test "codex resolves from TRELLIS_ATTACH_CALLER_PATH under a stripped PATH" {
  # Doctor runs under the launcher's stripped control PATH; the caller's
  # PATH arrives only as TRELLIS_ATTACH_CALLER_PATH. The stub codex lives
  # in $TRUSTED_BIN (setup puts it on the test PATH), so removing it from
  # PATH and naming the directory only as caller PATH must still find it:
  # the row then reports the absent config (INFO), not a missing CLI.
  PATH="/usr/bin:/bin:/usr/sbin:/sbin" TRELLIS_ATTACH_CALLER_PATH="$TRUSTED_BIN:/usr/bin:/bin" run hc_codex_hooks_enabled
  [ "$status" -eq "$HC_INFO" ] || { echo "status=$status $output"; return 1; }
  [[ "$output" == *"absent"* ]] || { echo "$output"; return 1; }
  [[ "$output" != *"cannot invoke"* ]] || { echo "$output"; return 1; }
  # Absent from both paths -> WARN cannot invoke.
  PATH="/usr/bin:/bin:/usr/sbin:/sbin" TRELLIS_ATTACH_CALLER_PATH="/nonexistent" run hc_codex_hooks_enabled
  [ "$status" -eq "$HC_WARN" ] || { echo "status=$status $output"; return 1; }
  [[ "$output" == *"cannot invoke"* ]] || { echo "$output"; return 1; }
}

@test "codex only in a temp or project directory reads as cannot invoke" {
  local temp_bin="$SANDBOX/bin" proj="$SANDBOX/repo"
  mkdir -p "$temp_bin" "$proj/node_modules/.bin"
  git -C "$proj" init -q
  printf '#!/bin/sh\nexit 99\n' > "$temp_bin/codex"
  printf '#!/bin/sh\nexit 99\n' > "$proj/node_modules/.bin/codex"
  chmod 755 "$temp_bin/codex" "$proj/node_modules/.bin/codex"
  PATH="/usr/bin:/bin" TRELLIS_ATTACH_CALLER_PATH="$temp_bin:/usr/bin:/bin" run hc_codex_hooks_enabled
  [ "$status" -eq "$HC_WARN" ] || { echo "temp: status=$status $output"; return 1; }
  [[ "$output" == *"cannot invoke"* ]] || { echo "$output"; return 1; }
  run bash -c '. "$1/scripts/lib/health-checks.sh"; HARNESSES=(claude codex); pg_has_harness() { local t="$1" h; for h in "${HARNESSES[@]}"; do [ "$h" = "$t" ] && return 0; done; return 1; }; cd "$2" || exit 9; PATH="/usr/bin:/bin" TRELLIS_ATTACH_CALLER_PATH="$3:/usr/bin:/bin" hc_codex_hooks_enabled' _ "$REPO" "$proj" "$proj/node_modules/.bin"
  [ "$status" -eq "$HC_WARN" ] || { echo "project: status=$status $output"; return 1; }
  [[ "$output" == *"cannot invoke"* ]] || { echo "$output"; return 1; }
}

@test "missing CLI warns only that CLI cannot be invoked" {
  _write_cfg '[features]' 'hooks = true'
  rm -f "$TRUSTED_BIN/codex"
  PATH="$TRUSTED_BIN:/usr/bin:/bin"
  run hc_codex_hooks_enabled
  [ "$status" -eq "$HC_WARN" ]
  [[ "$output" == *"cannot invoke"* ]] || false
  [[ "$output" == *"native activation unverified"* ]] || false
  _truthful
}
