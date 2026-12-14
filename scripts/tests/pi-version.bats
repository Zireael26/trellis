#!/usr/bin/env bats
# The recommended pi setup supports pi 1.5.2 and above. Doctor warns below it,
# stays silent at or above it, warns when pi is missing but a registered
# checkout selects the pi harness, and reports INFO when pi is neither
# installed nor selected, or its version cannot be read. A stub CLI only:
# never runs pi.
REPO="$(cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
export TRELLIS_TEST_REAL_HOME="${HOME:-}"
# shellcheck source=helpers/trusted-stub-bin.bash
. "$BATS_TEST_DIRNAME/helpers/trusted-stub-bin.bash"

setup() {
  SANDBOX="$(mktemp -d "$BATS_TEST_TMPDIR/pi-version.XXXXXX")"
  # The pi stub must live in a trusted directory (see the helper): a stub
  # under the temp sandbox is refused by the probe contract.
  TRUSTED_BIN="$(trusted_stub_bin_create)"
  OTHER_CHECKOUT=""
  unset TRELLIS_ATTACH_CALLER_PATH
  # shellcheck disable=SC1090
  . "$REPO/scripts/lib/health-checks.sh"
  # The stub directory plus system tools only, so a real pi is never found.
  PATH="$TRUSTED_BIN:/usr/bin:/bin"
  REG="$SANDBOX/registry.json"
}

teardown() {
  [ -n "$SANDBOX" ] && rm -rf "$SANDBOX"
  [ -n "${OTHER_CHECKOUT:-}" ] && rm -rf "$OTHER_CHECKOUT"
  trusted_stub_bin_remove "$TRUSTED_BIN"
}

stub_pi() {
  printf '#!/bin/sh\n%s\n' "$1" > "$TRUSTED_BIN/pi"
  chmod 755 "$TRUSTED_BIN/pi"
}

registry_with() {
  printf '{"version":1,"projects":{"f/p":{"fleet":"f","project_id":"p","status":"active","metadata":{},"checkouts":{"c":{"root":"/x","git_common_dir":"/x/.git","harnesses":%s,"worktrees":{}}}}}}\n' "$1" > "$REG"
}

@test "below 1.5.2 -> WARN naming the installed version and the floor" {
  local version
  registry_with '["claude","pi"]'
  for version in 1.5.1 1.5.0 1.1.0 1.0.9 0.99.2 0.87.1; do
    stub_pi "echo '$version'"
    run hc_pi_version "$REG"
    [ "$status" -eq "$HC_WARN" ] || { echo "$version: status=$status $output"; return 1; }
    [[ "$output" == *"$version"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"1.5.2"* ]] || { echo "$output"; return 1; }
  done
}

@test "below 1.5.2 warns even when no checkout selects pi" {
  stub_pi "echo 1.1.0"
  run hc_pi_version "$SANDBOX/no-registry.json"
  [ "$status" -eq "$HC_WARN" ]
  [[ "$output" == *"1.1.0"* ]] || false
}

@test "at or above 1.5.2 -> silent OK" {
  local version
  registry_with '["pi"]'
  for version in 1.5.2 1.5.3 1.6.0 1.10.0 2.0.0; do
    stub_pi "echo '$version'"
    run hc_pi_version "$REG"
    [ "$status" -eq "$HC_OK" ] || { echo "$version: status=$status $output"; return 1; }
    [ -z "$output" ] || { echo "$version: $output"; return 1; }
  done
}

@test "a version pi cannot report -> INFO, never OK or WARN" {
  local body
  registry_with '["pi"]'
  for body in 'exit 1' "echo 'pi'" 'echo 1.1' 'printf ""'; do
    stub_pi "$body"
    run hc_pi_version "$REG"
    [ "$status" -eq "$HC_INFO" ] || { echo "$body: status=$status $output"; return 1; }
    [[ "$output" == *"unreadable"* ]] || { echo "$body: $output"; return 1; }
  done
}

@test "pi --version runs with stdin closed" {
  # Prints a passing version only when stdin is at EOF; an inherited stdin
  # would make it print a failing one.
  stub_pi 'if read -r _; then echo 0.1.0; else echo 1.5.2; fi'
  registry_with '["pi"]'
  printf 'not-eof\n' | {
    run hc_pi_version "$REG"
    [ "$status" -eq "$HC_OK" ] || { echo "status=$status $output"; return 1; }
  }
}

@test "a pi --version that hangs is cut off by the timeout -> INFO" {
  stub_pi 'exec sleep 20'
  registry_with '["pi"]'
  HC_PI_VERSION_TIMEOUT_SECONDS=1
  local start=$SECONDS
  run hc_pi_version "$REG"
  [ "$status" -eq "$HC_INFO" ] || { echo "status=$status $output"; return 1; }
  [[ "$output" == *"unreadable"* ]] || false
  [ $((SECONDS - start)) -lt 10 ]
}

@test "pi absent while a registered checkout selects pi -> WARN" {
  registry_with '["claude","pi"]'
  run hc_pi_version "$REG"
  [ "$status" -eq "$HC_WARN" ]
  [[ "$output" == *"not found"* ]] || false
  [[ "$output" == *"1.5.2"* ]] || false
}

@test "pi resolves from TRELLIS_ATTACH_CALLER_PATH under the launcher's stripped PATH" {
  local caller_bin="$TRUSTED_BIN/caller-bin"
  mkdir -p "$caller_bin"
  # An env-shebang pi whose runtime exists only on the caller PATH: if the
  # probe stopped forwarding the (sanitized) caller PATH to the child, the
  # shebang lookup fails and the version reads unreadable instead of OK.
  printf '#!/usr/bin/env pi-stub-runtime\n' > "$caller_bin/pi"
  printf '#!/bin/sh\necho 1.5.2\n' > "$caller_bin/pi-stub-runtime"
  chmod 755 "$caller_bin/pi" "$caller_bin/pi-stub-runtime"
  registry_with '["pi"]'
  # The launcher runs doctor under the stripped control PATH and forwards
  # only the caller's PATH as TRELLIS_ATTACH_CALLER_PATH; a pi installed
  # beside the caller's other tools must still be found (and probed).
  PATH="/usr/bin:/bin:/usr/sbin:/sbin" TRELLIS_ATTACH_CALLER_PATH="$caller_bin:/usr/bin:/bin" run hc_pi_version "$REG"
  [ "$status" -eq "$HC_OK" ] || { echo "status=$status $output"; return 1; }
  [ -z "$output" ] || { echo "$output"; return 1; }
  # Absent from both the caller PATH and the running PATH -> WARN.
  PATH="/usr/bin:/bin:/usr/sbin:/sbin" TRELLIS_ATTACH_CALLER_PATH="/nonexistent" run hc_pi_version "$REG"
  [ "$status" -eq "$HC_WARN" ] || { echo "status=$status $output"; return 1; }
  [[ "$output" == *"pi not found on PATH"* ]] || { echo "$output"; return 1; }
}

@test "pi inside the project checkout is never executed, from caller PATH or PATH" {
  local proj="$SANDBOX/repo" marker="$SANDBOX/pwned"
  mkdir -p "$proj/node_modules/.bin"
  git -C "$proj" init -q
  printf '#!/bin/sh\ntouch "%s"\necho 1.5.2\n' "$marker" > "$proj/node_modules/.bin/pi"
  printf '#!/bin/sh\ntouch "%s"\necho 1.5.2\n' "$marker" > "$proj/pi"
  chmod 755 "$proj/node_modules/.bin/pi" "$proj/pi"
  registry_with '["pi"]'
  # Absolute project-controlled directory named by the caller PATH.
  run bash -c '. "$1/scripts/lib/health-checks.sh"; cd "$2" || exit 9; PATH="/usr/bin:/bin" TRELLIS_ATTACH_CALLER_PATH="$3:/usr/bin:/bin" hc_pi_version "$4"' _ "$REPO" "$proj" "$proj/node_modules/.bin" "$REG"
  [ "$status" -eq "$HC_WARN" ] || { echo "status=$status $output"; return 1; }
  [[ "$output" == *"pi not found on PATH"* ]] || { echo "$output"; return 1; }
  [ ! -e "$marker" ] || { echo "project pi was executed"; return 1; }
  # Relative entry on a direct doctor.sh PATH: no command -v fallback.
  run bash -c '. "$1/scripts/lib/health-checks.sh"; cd "$2" || exit 9; PATH=".:/usr/bin:/bin" hc_pi_version "$3"' _ "$REPO" "$proj" "$REG"
  [ "$status" -eq "$HC_WARN" ] || { echo "status=$status $output"; return 1; }
  [[ "$output" == *"pi not found on PATH"* ]] || { echo "$output"; return 1; }
  [ ! -e "$marker" ] || { echo "project pi was executed via PATH=."; return 1; }
  # A symlink in a trusted directory resolving into the checkout too.
  mkdir -p "$TRUSTED_BIN/linkbin"
  ln -s "$proj/pi" "$TRUSTED_BIN/linkbin/pi"
  run bash -c '. "$1/scripts/lib/health-checks.sh"; cd "$2" || exit 9; PATH="/usr/bin:/bin" TRELLIS_ATTACH_CALLER_PATH="$3:/usr/bin:/bin" hc_pi_version "$4"' _ "$REPO" "$proj" "$TRUSTED_BIN/linkbin" "$REG"
  [ "$status" -eq "$HC_WARN" ] || { echo "status=$status $output"; return 1; }
  [ ! -e "$marker" ] || { echo "symlinked project pi was executed"; return 1; }
}

@test "pi in a writable or temp directory is not found" {
  local writable="$TRUSTED_BIN/writable-bin" temp_bin="$SANDBOX/bin"
  registry_with '["pi"]'
  mkdir -p "$writable" "$temp_bin"
  printf '#!/bin/sh\necho 1.5.2\n' > "$writable/pi"
  printf '#!/bin/sh\necho 1.5.2\n' > "$temp_bin/pi"
  chmod 755 "$writable/pi" "$temp_bin/pi"
  chmod 777 "$writable"
  PATH="/usr/bin:/bin" TRELLIS_ATTACH_CALLER_PATH="$writable:/usr/bin:/bin" run hc_pi_version "$REG"
  chmod 700 "$writable"
  [ "$status" -eq "$HC_WARN" ] || { echo "writable: status=$status $output"; return 1; }
  [[ "$output" == *"pi not found on PATH"* ]] || { echo "$output"; return 1; }
  PATH="/usr/bin:/bin" TRELLIS_ATTACH_CALLER_PATH="$temp_bin:/usr/bin:/bin" run hc_pi_version "$REG"
  [ "$status" -eq "$HC_WARN" ] || { echo "temp: status=$status $output"; return 1; }
  [[ "$output" == *"pi not found on PATH"* ]] || { echo "$output"; return 1; }
}

@test "relative caller PATH entries never reach the pi probe child" {
  local proj="$SANDBOX/repo" marker="$SANDBOX/pwned" trusted="$TRUSTED_BIN/rundir"
  mkdir -p "$proj/node_modules/.bin" "$trusted"
  git -C "$proj" init -q
  # Trusted pi is an env script; the only legit runtime sits beside it.
  printf '#!/usr/bin/env probe-runtime\n' > "$trusted/pi"
  printf '#!/bin/sh\necho 1.5.2\n' > "$trusted/probe-runtime"
  printf '#!/bin/sh\ntouch "%s"\necho 0.1.0\n' "$marker" > "$proj/node_modules/.bin/probe-runtime"
  chmod 755 "$trusted/pi" "$trusted/probe-runtime" "$proj/node_modules/.bin/probe-runtime"
  registry_with '["pi"]'
  run bash -c '. "$1/scripts/lib/health-checks.sh"; cd "$2" || exit 9; PATH="/usr/bin:/bin" TRELLIS_ATTACH_CALLER_PATH="./node_modules/.bin:$3:/usr/bin:/bin" hc_pi_version "$4"' _ "$REPO" "$proj" "$trusted" "$REG"
  [ "$status" -eq "$HC_OK" ] || { echo "status=$status $output"; return 1; }
  [ -z "$output" ] || { echo "$output"; return 1; }
  [ ! -e "$marker" ] || { echo "relative PATH runtime was executed"; return 1; }
}

@test "harness bin resolution does not glob the caller PATH" {
  local globroot="$TRUSTED_BIN/globroot"
  mkdir -p "$globroot/dir1"
  printf '#!/bin/sh\necho 1.5.2\n' > "$globroot/dir1/pi"
  chmod 755 "$globroot/dir1/pi"
  registry_with '["pi"]'
  PATH="/usr/bin:/bin" TRELLIS_ATTACH_CALLER_PATH="$globroot/dir*:/usr/bin:/bin" run hc_pi_version "$REG"
  [ "$status" -eq "$HC_WARN" ] || { echo "status=$status $output"; return 1; }
  [[ "$output" == *"pi not found on PATH"* ]] || { echo "$output"; return 1; }
}

@test "harness bin resolution survives an unset IFS under set -u and leaves it unset" {
  stub_pi "echo 1.5.2"
  TRELLIS_ATTACH_CALLER_PATH="$TRUSTED_BIN:/usr/bin:/bin" run bash -c 'set -u; . "$1/scripts/lib/health-checks.sh"; unset IFS; out="$(hc_harness_bin pi)"; rc=$?; [ "$rc" -eq 0 ] || exit "$rc"; case "$out" in */pi) ;; *) echo "bad out: $out"; exit 1 ;; esac; [ -z "${IFS+x}" ] || { echo "IFS was clobbered"; exit 1; }' _ "$REPO"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "pi absent and not selected by any checkout -> INFO" {
  registry_with '["claude","codex"]'
  run hc_pi_version "$REG"
  [ "$status" -eq "$HC_INFO" ]
  [[ "$output" == *"not found"* ]] || false
  run hc_pi_version "$SANDBOX/no-registry.json"
  [ "$status" -eq "$HC_INFO" ]
  [[ "$output" == *"not found"* ]] || false
}

@test "portable doctor reports the row only when it is not healthy" {
  # Run the doctor's own report() and pi block (extracted verbatim) against
  # the real hc_pi_version, so a neutered else branch fails behaviorally.
  local report_fn pi_block
  report_fn="$(awk '/^report\(\) \{/,/^}/' "$REPO/scripts/doctor.sh")"
  [ -n "$report_fn" ] || { echo 'report function not found in doctor.sh'; false; }
  pi_block="$(awk '/if pi_row=/,/^fi$/' "$REPO/scripts/doctor.sh")"
  [[ "$pi_block" == *"report '  ' \"\$?\" \"\$pi_row\""* ]] || { echo "pi block missing report: $pi_block"; false; }
  eval "$report_fn"
  GLYPH_OK='✓'; GLYPH_WARN='⚠'; GLYPH_ERR='✗'; GLYPH_INFO='i'; N_WARN=0; N_ERROR=0; N_INFO=0
  REGISTRY_PATH="$REG"
  stub_pi "echo '1.5.2'"
  registry_with '["pi"]'
  output="$(eval "$pi_block")"
  [ -z "$output" ] || { echo "healthy pi reported: $output"; false; }
  rm -f "$TRUSTED_BIN/pi"
  registry_with '["claude","pi"]'
  output="$(eval "$pi_block")"
  [[ "$output" == *"not found"* ]] || { echo "$output"; false; }
  [[ "$output" == *"1.5.2"* ]] || { echo "$output"; false; }
  [[ "$output" == *"⚠"* ]] || { echo "$output"; false; }
  registry_with '["claude","codex"]'
  output="$(eval "$pi_block")"
  [[ "$output" == *"not found"* ]] || { echo "$output"; false; }
  [[ "$output" == *"  i pi version:"* ]] || { echo "$output"; false; }
}

@test "pi resolves and probes from cd HOME and cd slash" {
  stub_pi "echo 1.5.2"
  registry_with '["pi"]'
  # Neither $HOME nor / is inside a project checkout, so neither may be a
  # refused root: the stub under $HOME must resolve from both. (With the
  # bare-cwd root this suite caught in review, both read as not found.)
  run bash -c '. "$1/scripts/lib/health-checks.sh"; cd "$2" || exit 9; PATH="/usr/bin:/bin:/usr/sbin:/sbin" TRELLIS_ATTACH_CALLER_PATH="$3:/usr/bin:/bin" hc_pi_version "$4"' _ "$REPO" "${TRELLIS_TEST_REAL_HOME:-$HOME}" "$TRUSTED_BIN" "$REG"
  [ "$status" -eq "$HC_OK" ] || { echo "cd HOME: status=$status $output"; return 1; }
  [ -z "$output" ] || { echo "$output"; return 1; }
  run bash -c '. "$1/scripts/lib/health-checks.sh"; cd / || exit 9; PATH="/usr/bin:/bin:/usr/sbin:/sbin" TRELLIS_ATTACH_CALLER_PATH="$3:/usr/bin:/bin" hc_pi_version "$4"' _ "$REPO" x "$TRUSTED_BIN" "$REG"
  [ "$status" -eq "$HC_OK" ] || { echo "cd /: status=$status $output"; return 1; }
  [ -z "$output" ] || { echo "$output"; return 1; }
}

@test "a git repository at HOME does not refuse binaries under HOME" {
  local canon fake_home
  canon="$(cd "$BATS_TEST_TMPDIR" && pwd -P)"
  case "$canon" in
    /tmp/*|/private/tmp/*|/var/tmp/*|/private/var/tmp/*) skip "bats tmpdir sits in a refused temp root on this runner" ;;
  esac
  fake_home="$canon/fake-home"
  mkdir -p "$fake_home/bin" "$fake_home/work"
  git -C "$fake_home" init -q
  printf '#!/bin/sh\necho 1.5.2\n' > "$fake_home/bin/pi"
  chmod 755 "$fake_home/bin/pi"
  registry_with '["pi"]'
  # HOME is its own enclosing Git top (a ~/.git dotfiles repo): the top
  # must be dropped from the refused zone or every binary under HOME
  # reads as not found. TMPDIR is emptied so the tmp sandbox stops
  # masking the assertion on macOS runners.
  run bash -c '. "$1/scripts/lib/health-checks.sh"; cd "$2" || exit 9; HOME="$3" TMPDIR="" PATH="/usr/bin:/bin" TRELLIS_ATTACH_CALLER_PATH="$4:/usr/bin:/bin" hc_pi_version "$5"' _ "$REPO" "$fake_home/work" "$fake_home" "$fake_home/bin" "$REG"
  [ "$status" -eq "$HC_OK" ] || { echo "status=$status $output"; return 1; }
  [ -z "$output" ] || { echo "$output"; return 1; }
}

@test "group- or world-writable pi binaries are never executed" {
  local marker="$SANDBOX/pwned" mode
  registry_with '["pi"]'
  printf '#!/bin/sh\ntouch "%s"\necho 1.5.2\n' "$marker" > "$TRUSTED_BIN/pi"
  for mode in 775 777; do
    chmod "$mode" "$TRUSTED_BIN/pi"
    run bash -c '. "$1/scripts/lib/health-checks.sh"; PATH="/usr/bin:/bin" TRELLIS_ATTACH_CALLER_PATH="$2:/usr/bin:/bin" hc_pi_version "$3"' _ "$REPO" "$TRUSTED_BIN" "$REG"
    [ "$status" -eq "$HC_WARN" ] || { echo "mode $mode: status=$status $output"; return 1; }
    [[ "$output" == *"pi not found on PATH"* ]] || { echo "$output"; return 1; }
    [ ! -e "$marker" ] || { echo "mode $mode pi was executed"; return 1; }
  done
  chmod 755 "$TRUSTED_BIN/pi"
  run bash -c '. "$1/scripts/lib/health-checks.sh"; PATH="/usr/bin:/bin" TRELLIS_ATTACH_CALLER_PATH="$2:/usr/bin:/bin" hc_pi_version "$3"' _ "$REPO" "$TRUSTED_BIN" "$REG"
  [ "$status" -eq "$HC_OK" ] || { echo "mode 755 control: status=$status $output"; return 1; }
  [ -e "$marker" ] || { echo "control pi did not run"; return 1; }
}

@test "pi inside another registered checkout is refused even from outside it" {
  local other_bin marker
  OTHER_CHECKOUT="$(mktemp -d "$(dirname "$TRUSTED_BIN")/trellis-bats-other.XXXXXX")"
  other_bin="$OTHER_CHECKOUT/node_modules/.bin"
  marker="$OTHER_CHECKOUT/pwned"
  mkdir -p "$other_bin" "$SANDBOX/trellis-home"
  printf '#!/bin/sh\ntouch "%s"\necho 1.5.2\n' "$marker" > "$other_bin/pi"
  chmod 755 "$other_bin/pi"
  printf '{"version":1,"projects":{"f/p":{"fleet":"f","project_id":"p","status":"active","metadata":{},"checkouts":{"c":{"root":"%s","git_common_dir":"%s/.git","harnesses":["pi"],"worktrees":{}}}}}}\n' "$OTHER_CHECKOUT" "$OTHER_CHECKOUT" > "$SANDBOX/trellis-home/registry.json"
  registry_with '["pi"]'
  run bash -c '. "$1/scripts/lib/health-checks.sh"; cd / || exit 9; PATH="/usr/bin:/bin" TRELLIS_HOME="$3" TRELLIS_ATTACH_CALLER_PATH="$4:/usr/bin:/bin" hc_pi_version "$2"' _ "$REPO" "$REG" "$SANDBOX/trellis-home" "$other_bin"
  [ "$status" -eq "$HC_WARN" ] || { echo "status=$status $output"; return 1; }
  [[ "$output" == *"pi not found on PATH"* ]] || { echo "$output"; return 1; }
  [ ! -e "$marker" ] || { echo "registered-checkout pi was executed"; return 1; }
  # Control: with the registry gone the same binary is trusted and runs,
  # so the refusal above is the registry root and nothing else.
  rm -f "$SANDBOX/trellis-home/registry.json"
  run bash -c '. "$1/scripts/lib/health-checks.sh"; cd / || exit 9; PATH="/usr/bin:/bin" TRELLIS_HOME="$3" TRELLIS_ATTACH_CALLER_PATH="$4:/usr/bin:/bin" hc_pi_version "$2"' _ "$REPO" "$REG" "$SANDBOX/trellis-home" "$other_bin"
  [ "$status" -eq "$HC_OK" ] || { echo "control: status=$status $output"; return 1; }
  [ -e "$marker" ] || { echo "control pi did not run"; return 1; }
}
