#!/usr/bin/env bats
# N-TB fix round (review H1, M2): Stop reads a missing last-verified.json
# differently from an untrusted one, never lets uncommitted dirt stand in for
# commits made before the first record, and ignores hook state at Guard 2.
# Both Stop adapters, counting fake ruff.

load helpers

setup() {
  export HOME="$BATS_TEST_TMPDIR/home"
  export TRELLIS_HOME="$BATS_TEST_TMPDIR/trellis-home"
  mkdir -p "$HOME"
  setup_project_dir "$BATS_TEST_TMPDIR"
  PROJECT_DIR="$(cd "$PROJECT_DIR" && pwd -P)"
  export CLAUDE_PROJECT_DIR="$PROJECT_DIR"
  export TRELLIS_ROOT="$(cd "$HOOKS_DIR/../.." && pwd -P)"
  FAKE_BIN="$BATS_TEST_TMPDIR/fakebin"
  FAKE_STATE="$BATS_TEST_TMPDIR/fake-state"
  mkdir -p "$FAKE_BIN" "$FAKE_STATE"
  cat > "$FAKE_BIN/ruff" <<'EOF'
#!/usr/bin/perl
if (@ARGV && $ARGV[0] eq "--version") { print "ruff 1\n"; exit 0 }
open(my $c, ">>", "$ENV{FAKE_STATE}/calls") or die; print $c "ruff @ARGV\n"; close $c;
my $e = 0; if (open(my $x, "<", "$ENV{FAKE_STATE}/ruff.exit")) { $e = <$x> + 0 }
print "bad.py:1:1: E999\n" if $e; exit $e;
EOF
  chmod +x "$FAKE_BIN/ruff"
  printf '' > "$PROJECT_DIR/ruff.toml"
  printf 'x = 1\n' > "$PROJECT_DIR/good.py"
  printf '# readme\n' > "$PROJECT_DIR/README.md"
  git -C "$PROJECT_DIR" add ruff.toml good.py README.md
  git -C "$PROJECT_DIR" commit -qm base
}

teardown() {
  teardown_project_dir
}

hook_for() {
  if [ "$1" = claude ]; then printf '%s' "$HOOKS_DIR/stop-verify.sh"; else printf '%s' "$CODEX_HOOKS_DIR/stop-verify.sh"; fi
}

run_stop() {
  local h="$1" sid="${2:-record}" hook
  hook="$(hook_for "$h")"
  rm -f "$PROJECT_DIR/.claude/.fail-counter" "$PROJECT_DIR/.codex/.fail-counter" "$PROJECT_DIR/.pi/.fail-counter" "$PROJECT_DIR/.agents/.fail-counter"
  run env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE PATH="$FAKE_BIN:$PATH" CLAUDE_PROJECT_DIR="$PROJECT_DIR" \
    CODEX_PROJECT_DIR="$PROJECT_DIR" TRELLIS_HARNESS="$h" FAKE_STATE="$FAKE_STATE" bash "$hook" <<< "$(jq -nc --arg s "$sid" '{session_id:$s}')"
}

session_key_for() {
  bash -c 'source "$1/lib/deps.sh"; _se_state_key "" "$2"' _ "$HOOKS_DIR" "$1"
}

advised_marker() {
  printf '%s/.git/trellis-local/%s-advised.%s.%s' "$PROJECT_DIR" "$1" "$2" "$(session_key_for "${3:-record}")"
}

calls() { [ -f "$FAKE_STATE/calls" ] && grep -c '^ruff ' "$FAKE_STATE/calls" || printf 0; }
lv_file() { printf '%s/.git/trellis-local/last-verified.json' "$PROJECT_DIR"; }

commit_broken_code() {
  printf 'def broken(:\n' > "$PROJECT_DIR/bad.py"
  git -C "$PROJECT_DIR" add bad.py && git -C "$PROJECT_DIR" commit -qm broken
}

assert_dirty_docs_never_hide_commits() {
  local h="$1"
  commit_broken_code
  printf 'more\n' >> "$PROJECT_DIR/README.md"
  run_stop "$h"
  [[ "$output" == *'checks for committed paths deferred to the gate'* ]] || { echo "$h: silent pass: status=$status $output"; return 1; }
  jq -e '.unverified == "deferred to the push gate"' "$(lv_file)" >/dev/null || { echo "$h: record: $(cat "$(lv_file)" 2>/dev/null)"; return 1; }
}
@test "H1 Claude with no record, dirty docs never hide code committed before the first Stop" { assert_dirty_docs_never_hide_commits claude; }
@test "H1 Codex with no record, dirty docs never hide code committed before the first Stop" { assert_dirty_docs_never_hide_commits codex; }

assert_dirty_code_never_stamps_commits() {
  local h="$1"
  commit_broken_code
  printf 'y = 2\n' >> "$PROJECT_DIR/good.py"
  run_stop "$h"
  [ "$status" -eq 0 ] && [ "$(calls)" -ge 1 ] || { echo "$h: $status calls=$(calls) $output"; return 1; }
  jq -e '.checks_run == 0 and .unverified == "deferred to the push gate"' "$(lv_file)" >/dev/null \
    || { echo "$h: HEAD stamped: $(cat "$(lv_file)" 2>/dev/null)"; return 1; }
}
@test "H1 Claude with no record, a passing dirty code file never stamps committed code verified" { assert_dirty_code_never_stamps_commits claude; }
@test "H1 Codex with no record, a passing dirty code file never stamps committed code verified" { assert_dirty_code_never_stamps_commits codex; }

assert_corrupt_record_is_not_absent() {
  local h="$1"
  git -C "$PROJECT_DIR" rm -q ruff.toml good.py && git -C "$PROJECT_DIR" commit -qm 'drop checks'
  # Truly absent: no earlier configuration to lose; the no-checks pass.
  run_stop "$h"
  [ "$status" -eq 0 ] && [[ "$output" == *'no typecheck/lint/test configured'* ]] || { echo "$h absent: $status $output"; return 1; }
  # Corrupt: untrusted, so the commits are unknown and the pass is refused.
  printf 'not json\n' > "$(lv_file)"; chmod 600 "$(lv_file)"
  run_stop "$h"
  [[ "$output" == *'"decision":"block"'* ]] && [[ "$output" == *'could not be inspected'* ]] || { echo "$h corrupt: $status $output"; return 1; }
}
@test "H1 Claude a corrupt record is never read as absent" { assert_corrupt_record_is_not_absent claude; }
@test "H1 Codex a corrupt record is never read as absent" { assert_corrupt_record_is_not_absent codex; }

assert_hook_state_adds_no_deferral() {
  local h="$1"
  run_stop "$h"                                   # no record, clean: deferred record at HEAD
  printf 'z = 3\n' >> "$PROJECT_DIR/good.py"
  git -C "$PROJECT_DIR" commit -qam edit
  run_stop "$h"                                   # range good.py: ruff verifies HEAD, clean tree
  jq -e '.checks_run > 0' "$(lv_file)" >/dev/null || { echo "$h: no verified record: $output"; return 1; }
  mkdir -p "$PROJECT_DIR/.codex/.reread-state"
  printf '1\n' > "$PROJECT_DIR/.codex/.reread-state/turn"
  run_stop "$h"
  [ "$status" -eq 0 ] && [[ "$output" != *deferred* ]] || { echo "$h: hook state triggered: $output"; return 1; }
}
@test "M2 Claude hook state beside a verified clean tree adds no deferral advisory" { assert_hook_state_adds_no_deferral claude; }
@test "M2 Codex hook state beside a verified clean tree adds no deferral advisory" { assert_hook_state_adds_no_deferral codex; }

assert_repeat_same_tree_unverified_is_silent_after_first() {
  local h="$1" record marker mode
  # Stop 1: no prior record, clean tree with commits -> writes deferred unverified record.
  run_stop "$h"
  [ "$status" -eq 0 ]
  jq -e '.unverified == "deferred to the push gate"' "$(lv_file)" >/dev/null || { echo "$h stop1: $(cat "$(lv_file)" 2>/dev/null)"; return 1; }
  record="$(cat "$(lv_file)")"

  # Stop 2 (first TURN_STATE=same on this fingerprint): emits advisory once, persists owner-only marker.
  run_stop "$h"
  [ "$status" -eq 0 ]
  [[ "$output" == *'recorded this tree as unverified (deferred to the push gate)'* ]] || { echo "$h stop2: $output"; return 1; }
  [ "$(cat "$(lv_file)")" = "$record" ] || { echo "$h stop2: last-verified.json changed"; return 1; }
  marker="$(advised_marker unverified "$h" record)"
  [ -f "$marker" ] && [ ! -L "$marker" ] || { echo "$h stop2: missing marker beside last-verified.json"; return 1; }
  mode="$(stat -c '%a' "$marker" 2>/dev/null || stat -f '%Lp' "$marker" 2>/dev/null)"
  [ "$mode" = "600" ] || { echo "$h stop2: marker mode=$mode (expected 600)"; return 1; }

  # Stop 3 (repeat TURN_STATE=same on the SAME tree): passes quietly, keeping last-verified.json intact.
  run_stop "$h"
  [ "$status" -eq 0 ]
  [ -z "$output" ] || { echo "$h stop3 expected silent, got: $output"; return 1; }
  [ "$(cat "$(lv_file)")" = "$record" ] || { echo "$h stop3: last-verified.json changed"; return 1; }

  # Unsafe marker permissions (group-readable) are not trusted: advisory fires again and rewrites 0600.
  chmod 640 "$marker"
  run_stop "$h"
  [ "$status" -eq 0 ]
  [[ "$output" == *'recorded this tree as unverified (deferred to the push gate)'* ]] || { echo "$h unsafe mode: $output"; return 1; }

  # After a real tree change that records a new unverified fingerprint, the first repeat advises once again.
  printf 'x = 2\n' > "$PROJECT_DIR/good.py"
  git -C "$PROJECT_DIR" rm -q ruff.toml
  git -C "$PROJECT_DIR" commit -qam 'drop ruff'
  rm -rf "$PROJECT_DIR/.git/trellis-local"
  run_stop "$h"
  [ "$status" -eq 0 ]
  jq -e '.unverified == "no checks configured"' "$(lv_file)" >/dev/null || { echo "$h new fp: $(cat "$(lv_file)" 2>/dev/null)"; return 1; }
  run_stop "$h"
  [ "$status" -eq 0 ]
  [[ "$output" == *'recorded this tree as unverified (no checks configured)'* ]] || { echo "$h new fp repeat1: $output"; return 1; }
  run_stop "$h"
  [ "$status" -eq 0 ]
  [ -z "$output" ] || { echo "$h new fp repeat2 expected silent, got: $output"; return 1; }
}
@test "u173 Claude repeat same-tree Stop on unverified tree is silent after the first" { assert_repeat_same_tree_unverified_is_silent_after_first claude; }
@test "u173 Codex repeat same-tree Stop on unverified tree is silent after the first" { assert_repeat_same_tree_unverified_is_silent_after_first codex; }

assert_fifo_marker_advises() {
  local h="$1" marker
  marker="$(advised_marker unverified "$h" record)"
  git -C "$PROJECT_DIR" rm -q ruff.toml good.py
  git -C "$PROJECT_DIR" commit -qm 'drop checks'
  run_stop "$h"
  jq -e '.unverified == "no checks configured"' "$(lv_file)" >/dev/null
  cp "$(lv_file)" "$FAKE_STATE/before"
  mkfifo -m 600 "$marker"

  # Use the portable process-group watchdog so a blocked reader cannot outlive the test.
  # A read of a writerless FIFO never returns, so any bound catches it; 60 s keeps
  # a slow Stop on a busy host from being mistaken for one.
  . "$HOOKS_DIR/lib/ui-verify-core.sh"
  run run_with_timeout 60 env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE \
    PATH="$FAKE_BIN:$PATH" CODEX_PROJECT_DIR="$PROJECT_DIR" TRELLIS_HARNESS="$h" FAKE_STATE="$FAKE_STATE" \
    bash "$(hook_for "$h")" <<< '{"session_id":"record"}'
  [ "$status" -eq 0 ] || { echo "$h watchdog status=$status $output"; return 1; }
  [[ "$output" == *'recorded this tree as unverified (no checks configured)'* ]] || return 1
  cmp "$FAKE_STATE/before" "$(lv_file)"
}
@test "C4 Claude treats a FIFO marker with no writer as absent" { assert_fifo_marker_advises claude; }
@test "C4 Codex treats a FIFO marker with no writer as absent" { assert_fifo_marker_advises codex; }

# --- G1: Deferred push-gate receipt integrity across all four harnesses ---

assert_g1_isolated_deferred_write_failure_blocks() {
  local h="$1" deps="$CODEX_HOOKS_DIR/lib/deps.sh"
  [ "$h" != claude ] || deps="$HOOKS_DIR/lib/deps.sh"
  run env DOCKER_HOST=unix:///nonexistent/docker.sock bash -c '
    source "$1"
    _se_changed_files() { :; }
    _se_doc_path() { return 1; }
    _se_deferral_substantive() { return 0; }
    _se_last_verified_write_deferred() { echo "write rc=1" >&2; return 1; }
    _se_verification_advisory() { printf "%s\n" "$1"; }
    _sv_block() { printf "BLOCK:%s\n" "$1"; exit 99; }
    emit_block() { printf "ESCAPABLE_BLOCK:%s:%s\n" "$1" "$2"; exit 97; }
    rm() { :; }
    PROJECT_DIR="$2" STATE_FILE="" TURN_RANGE_FILES=main.py
    VERIFICATION_DEFERRED="stop-verify: pytest deferred to the gate (tests)."
    STOP_DEFERRED_NAMES=(pytest)
    __se_now="example fingerprint" __se_harness="$3" __se_defer_dir="" CHECKS_RUN=0
    eval "$(sed -n "/^_se_receipt_gate()/,/^}/p" "$4")"
    _se_receipt_gate
  ' _ "$deps" "$PROJECT_DIR" "$h" "$HOOKS_DIR/lib/stop-verify-core.sh"
  [ "$status" -eq 99 ] || { echo "$h: expected non-escapable block rc=99, got status=$status output=$output"; return 1; }
  [[ "$output" == *'BLOCK:receipts:'* ]] || { echo "$h: unexpected output: $output"; return 1; }
  [[ "$output" != *'receipt recorded as unverified (deferred to the push gate)'* ]] || { echo "$h: falsely claimed receipt: $output"; return 1; }
}
@test "G1 Claude isolated receipt gate blocks when deferred writer fails" { assert_g1_isolated_deferred_write_failure_blocks claude; }
@test "G1 Codex isolated receipt gate blocks when deferred writer fails" { assert_g1_isolated_deferred_write_failure_blocks codex; }
@test "G1 Pi isolated receipt gate blocks when deferred writer fails" { assert_g1_isolated_deferred_write_failure_blocks pi; }
@test "G1 antigravity isolated receipt gate blocks when deferred writer fails" { assert_g1_isolated_deferred_write_failure_blocks antigravity; }

assert_g1_unwritable_deferred_receipt_blocks_stop() {
  local h="$1" blocker="$2"
  if [ ! -f "$PROJECT_DIR/pytest.ini" ]; then
    printf '[pytest]\n' > "$PROJECT_DIR/pytest.ini"
    printf 'def test_ok(): pass\n' > "$PROJECT_DIR/test_ok.py"
    git -C "$PROJECT_DIR" add pytest.ini test_ok.py
    git -C "$PROJECT_DIR" commit -qm 'add pytest'
  fi
  rm -rf "$PROJECT_DIR/.git/trellis-local"
  case "$blocker" in
    file)
      printf 'blocker\n' > "$PROJECT_DIR/.git/trellis-local"
      ;;
    record-dir)
      mkdir -p "$PROJECT_DIR/.git/trellis-local/last-verified.json"
      chmod 700 "$PROJECT_DIR/.git/trellis-local"
      ;;
    record-symlink)
      mkdir -p "$PROJECT_DIR/.git/trellis-local"
      chmod 700 "$PROJECT_DIR/.git/trellis-local"
      ln -s "$BATS_TEST_TMPDIR/elsewhere.json" "$PROJECT_DIR/.git/trellis-local/last-verified.json"
      ;;
  esac
  run_stop "$h" "g1-$blocker"
  if [ "$h" = claude ]; then
    [ "$status" -eq 2 ] || { echo "$h/$blocker: expected exit 2, got $status $output"; return 1; }
  else
    [ "$status" -eq 0 ] || { echo "$h/$blocker: expected exit 0 with block JSON, got $status $output"; return 1; }
  fi
  printf '%s' "$output" | jq -e '.decision == "block" and (.reason | contains("deferred"))' >/dev/null \
    || { echo "$h/$blocker: expected block JSON, got: $output"; return 1; }
  [[ "$output" != *'receipt recorded as unverified (deferred to the push gate)'* ]] \
    || { echo "$h/$blocker: falsely claimed deferred receipt: $output"; return 1; }
  [ ! -e "$BATS_TEST_TMPDIR/elsewhere.json" ]
}
@test "G1 Claude Stop blocks when deferred receipt cannot be written (file/dir/symlink)" {
  assert_g1_unwritable_deferred_receipt_blocks_stop claude file
  assert_g1_unwritable_deferred_receipt_blocks_stop claude record-dir
  assert_g1_unwritable_deferred_receipt_blocks_stop claude record-symlink
}
@test "G1 Codex Stop blocks when deferred receipt cannot be written (file/dir/symlink)" {
  assert_g1_unwritable_deferred_receipt_blocks_stop codex file
  assert_g1_unwritable_deferred_receipt_blocks_stop codex record-dir
  assert_g1_unwritable_deferred_receipt_blocks_stop codex record-symlink
}
@test "G1 Pi Stop blocks when deferred receipt cannot be written (file/dir/symlink)" {
  assert_g1_unwritable_deferred_receipt_blocks_stop pi file
  assert_g1_unwritable_deferred_receipt_blocks_stop pi record-dir
  assert_g1_unwritable_deferred_receipt_blocks_stop pi record-symlink
}
@test "G1 antigravity Stop blocks when deferred receipt cannot be written (file/dir/symlink)" {
  assert_g1_unwritable_deferred_receipt_blocks_stop antigravity file
  assert_g1_unwritable_deferred_receipt_blocks_stop antigravity record-dir
  assert_g1_unwritable_deferred_receipt_blocks_stop antigravity record-symlink
}

assert_g1_no_checks_write_failure_does_not_claim_receipt() {
  local h="$1" unborn_dir="$BATS_TEST_TMPDIR/g1-nochecks-$h"
  rm -rf "$unborn_dir"
  mkdir -p "$unborn_dir"
  git -C "$unborn_dir" init -q
  printf 'x = 1\n' > "$unborn_dir/app.py"
  # Unborn HEAD with no checks configured and missing trellis-local enters the
  # no-checks branch; a read-only .git dir causes _se_last_verified_write to fail.
  chmod 500 "$unborn_dir/.git"
  run env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE PATH="$FAKE_BIN:$PATH" \
    CLAUDE_PROJECT_DIR="$unborn_dir" CODEX_PROJECT_DIR="$unborn_dir" TRELLIS_HARNESS="$h" \
    FAKE_STATE="$FAKE_STATE" bash "$(hook_for "$h")" <<< '{"session_id":"g1-nochecks"}'
  chmod 700 "$unborn_dir/.git"
  [ "$status" -eq 0 ] || { echo "$h: expected advisory exit 0, got $status $output"; return 1; }
  [[ "$output" == *'no receipt recorded'* ]] || { echo "$h: expected honest no receipt recorded: $output"; return 1; }
  [[ "$output" != *'receipt recorded as unverified'* ]] || { echo "$h: falsely claimed receipt: $output"; return 1; }
}
@test "G1 all harnesses no-checks Stop reports no receipt recorded when write fails" {
  local h
  for h in claude codex pi antigravity; do
    assert_g1_no_checks_write_failure_does_not_claim_receipt "$h"
  done
}

@test "G1 deps-heavy deferred and no-checks writers return non-zero on invalid inputs" {
  local tree deps
  for tree in hooks codex/hooks; do
    deps="$TRELLIS_ROOT/core-rules/$tree/lib/deps.sh"
    run bash -c 'source "$1" && _se_load_heavy && _se_last_verified_write_deferred "$2" "" claude "" true pytest' _ "$deps" "$PROJECT_DIR"
    [ "$status" -ne 0 ] || { echo "$tree: empty fp returned 0"; return 1; }
    run bash -c 'source "$1" && _se_load_heavy && _se_last_verified_write_deferred "$2" "abc def" claude "" true' _ "$deps" "$PROJECT_DIR"
    [ "$status" -ne 0 ] || { echo "$tree: empty deferred list returned 0"; return 1; }
    run bash -c 'source "$1" && _se_load_heavy && _se_last_verified_write_deferred "$2" "abc def" claude "" maybe pytest' _ "$deps" "$PROJECT_DIR"
    [ "$status" -ne 0 ] || { echo "$tree: invalid clean flag returned 0"; return 1; }
    run bash -c 'source "$1" && _se_load_heavy && _se_last_verified_write "$2" "" claude 0 "" ""' _ "$deps" "$PROJECT_DIR"
    [ "$status" -ne 0 ] || { echo "$tree: write empty fp returned 0"; return 1; }
  done
}

# --- G7: Scoped Stop advisories, accurate deferral wording, and pass-reuse dedup ---

@test "G7 unverified reminder is scoped by harness and session and states exact deferred check" {
  git -C "$PROJECT_DIR" remote add origin https://example.invalid/repo.git
  printf '[pytest]\n' > "$PROJECT_DIR/pytest.ini"
  printf 'def test_ok(): pass\n' > "$PROJECT_DIR/test_ok.py"
  git -C "$PROJECT_DIR" add pytest.ini test_ok.py
  git -C "$PROJECT_DIR" commit -qm 'clean deferred head'

  # Stop 1 (Codex, s1): records clean deferred receipt for pytest.
  run_stop codex s1
  [ "$status" -eq 0 ]
  jq -e '.unverified == "deferred to the push gate" and .tree_clean == true and (.deferred | index("pytest") != null)' "$(lv_file)" >/dev/null

  # Stop 2 (Codex, s1): first repeat emits reminder naming pytest & push gate (not "until a Stop verifies it").
  run_stop codex s1
  [ "$status" -eq 0 ]
  [[ "$output" == *'recorded this tree as unverified (deferred to the push gate)'* ]] || { echo "codex s1 stop2: $output"; return 1; }
  [[ "$output" == *'pytest'* ]] || { echo "codex s1 stop2 missing deferred check name: $output"; return 1; }
  [[ "$output" == *'push gate must run and pass'* ]] || { echo "codex s1 stop2 missing push gate wording: $output"; return 1; }
  [[ "$output" != *'refuses this head until a Stop verifies it'* ]] || { echo "codex s1 stop2 overstated refusal: $output"; return 1; }

  # Stop 3 (Codex, s1): suppressed.
  run_stop codex s1
  [ "$status" -eq 0 ]
  [ -z "$output" ] || { echo "codex s1 stop3 expected silent: $output"; return 1; }

  # Switching harness (same session s1): Claude, Pi, antigravity each get their first notice, then silence.
  local other
  for other in claude pi antigravity; do
    run_stop "$other" s1
    [ "$status" -eq 0 ]
    [[ "$output" == *'recorded this tree as unverified (deferred to the push gate)'* ]] || { echo "$other s1 missed first notice: $output"; return 1; }
    run_stop "$other" s1
    [ "$status" -eq 0 ]
    [ -z "$output" ] || { echo "$other s1 repeat not silent: $output"; return 1; }
  done

  # Switching session on Codex (s2): gets its first notice, then silence.
  run_stop codex s2
  [ "$status" -eq 0 ]
  [[ "$output" == *'recorded this tree as unverified (deferred to the push gate)'* ]] || { echo "codex s2 missed first notice: $output"; return 1; }
  run_stop codex s2
  [ "$status" -eq 0 ]
  [ -z "$output" ] || { echo "codex s2 repeat not silent: $output"; return 1; }

  # Dirty deferral: distinguishes dirty working tree from clean HEAD.
  printf 'x = 2\n' >> "$PROJECT_DIR/good.py"
  run_stop codex s1
  [ "$status" -eq 0 ]
  jq -e '.unverified == "deferred to the push gate" and .tree_clean == false' "$(lv_file)" >/dev/null
  run_stop codex s1
  [ "$status" -eq 0 ]
  [[ "$output" == *'Uncommitted changes remain'* ]] || { echo "dirty reminder did not distinguish dirty tree: $output"; return 1; }
  [[ "$output" == *'pytest'* ]] || { echo "dirty reminder missing pytest: $output"; return 1; }
  [[ "$output" != *'refuses this head until a Stop verifies it'* ]] || { echo "dirty reminder overstated refusal: $output"; return 1; }
  run_stop codex s1
  [ "$status" -eq 0 ]
  [ -z "$output" ] || { echo "dirty repeat not silent: $output"; return 1; }
}

@test "1.11.3: no-remote repeat reminder advises local checks for clean/dirty trees and refreshes when a remote is added" {
  printf 'def test_ok(): pass\n' > "$PROJECT_DIR/test_ok.py"
  git -C "$PROJECT_DIR" add test_ok.py
  git -C "$PROJECT_DIR" commit -qm 'clean bare python test head'

  # Stop 1: records clean deferred receipt with unspecified Python runner and no-remote advice.
  run_stop codex s1
  [ "$status" -eq 0 ]
  jq -e '.unverified == "deferred to the push gate" and .tree_clean == true and (.deferred | index("Python tests (runner unspecified)") != null)' "$(lv_file)" >/dev/null
  [[ "$output" == *'no Git remote is configured for this checkout'* ]] || { echo "stop1: $output"; return 1; }

  # Stop 2 (same tree, no remote): emits no-remote reminder once, then silences.
  run_stop codex s1
  [ "$status" -eq 0 ]
  [[ "$output" == *'No Git remote is configured for this checkout'* ]] || { echo "stop2: $output"; return 1; }
  [[ "$output" == *'Python tests (runner unspecified)'* ]] || { echo "stop2: $output"; return 1; }
  run_stop codex s1
  [ "$status" -eq 0 ]
  [ -z "$output" ] || { echo "stop3 expected silent: $output"; return 1; }

  # Adding a remote later on the SAME tree refreshes the reminder to push-gate wording.
  git -C "$PROJECT_DIR" remote add origin https://example.invalid/repo.git
  run_stop codex s1
  [ "$status" -eq 0 ]
  [[ "$output" == *'The push gate must run and pass'* ]] || { echo "remote added: $output"; return 1; }
  run_stop codex s1
  [ "$status" -eq 0 ]
  [ -z "$output" ] || { echo "remote added repeat expected silent: $output"; return 1; }

  # Removing remote and dirtying the tree produces dirty no-remote reminder.
  git -C "$PROJECT_DIR" remote remove origin
  printf 'x = 2\n' >> "$PROJECT_DIR/good.py"
  run_stop codex s1
  [ "$status" -eq 0 ]
  run_stop codex s1
  [ "$status" -eq 0 ]
  [[ "$output" == *'Uncommitted changes remain and no Git remote is configured'* ]] || { echo "dirty no-remote: $output"; return 1; }
}

# --- G3: Per-harness isolation over one shared last-verified.json ---

@test "G3: repeat unverified warning is scoped per harness and session over one shared last-verified.json" {
  local record h marker
  # Codex Stop 1 records one worktree-wide unverified last-verified.json.
  run_stop codex sess-1
  [ "$status" -eq 0 ]
  jq -e '.unverified == "deferred to the push gate"' "$(lv_file)" >/dev/null
  record="$(cat "$(lv_file)")"

  # Codex Stop 2 (same session): emits warning once; Stop 3: silent.
  run_stop codex sess-1
  [ "$status" -eq 0 ]
  [[ "$output" == *'recorded this tree as unverified (deferred to the push gate)'* ]] || { echo "codex repeat1: $output"; return 1; }
  marker="$(advised_marker unverified codex sess-1)"
  [ -f "$marker" ] && [ ! -L "$marker" ] || { echo "codex repeat1 missing marker: $marker"; return 1; }
  run_stop codex sess-1
  [ "$status" -eq 0 ] && [ -z "$output" ] || { echo "codex repeat2: $output"; return 1; }

  # Switching to Pi, Claude, or antigravity on the SAME unchanged tree must still
  # show each harness its own first warning, then pass silently without clobbering Codex.
  for h in pi claude antigravity; do
    run_stop "$h" sess-1
    [ "$status" -eq 0 ]
    [[ "$output" == *'recorded this tree as unverified (deferred to the push gate)'* ]] || { echo "$h first repeat missed warning: $output"; return 1; }
    marker="$(advised_marker unverified "$h" sess-1)"
    [ -f "$marker" ] && [ ! -L "$marker" ] || { echo "$h first repeat missing marker: $marker"; return 1; }
    run_stop "$h" sess-1
    [ "$status" -eq 0 ] && [ -z "$output" ] || { echo "$h second repeat not silent: $output"; return 1; }
    [ "$(cat "$(lv_file)")" = "$record" ] || { echo "$h mutated shared last-verified.json"; return 1; }
  done

  # Codex (original session) must STILL stay silent (other harnesses did not clobber it).
  run_stop codex sess-1
  [ "$status" -eq 0 ] && [ -z "$output" ] || { echo "codex clobbered by other harness: $output"; return 1; }

  # A new session on Codex must receive its own first warning, then pass silently.
  run_stop codex sess-2
  [ "$status" -eq 0 ]
  [[ "$output" == *'recorded this tree as unverified (deferred to the push gate)'* ]] || { echo "codex new session missed warning: $output"; return 1; }
  run_stop codex sess-2
  [ "$status" -eq 0 ] && [ -z "$output" ] || { echo "codex new session repeat not silent: $output"; return 1; }
}

@test "G3: .pi/.fail-counter beside a verified clean tree adds no deferral advisory" {
  local h hook
  run_stop pi
  printf 'z = 3\n' >> "$PROJECT_DIR/good.py"
  git -C "$PROJECT_DIR" commit -qam edit
  run_stop pi
  jq -e '.checks_run > 0' "$(lv_file)" >/dev/null || { echo "no verified record: $output"; return 1; }
  mkdir -p "$PROJECT_DIR/.pi"
  printf '123 1 1\n' > "$PROJECT_DIR/.pi/.fail-counter"
  for h in claude codex pi antigravity; do
    hook="$(hook_for "$h")"
    run env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE PATH="$FAKE_BIN:$PATH" CLAUDE_PROJECT_DIR="$PROJECT_DIR" \
      CODEX_PROJECT_DIR="$PROJECT_DIR" TRELLIS_HARNESS="$h" FAKE_STATE="$FAKE_STATE" bash "$hook" <<< '{"session_id":"record"}'
    [ "$status" -eq 0 ] && [ -z "$output" ] || { echo "$h saw .pi/.fail-counter as dirty: status=$status $output"; return 1; }
  done
}

# --- R1 H2: Failed deferred receipt write must not be escapable ---

assert_h2_failed_deferred_write_never_escapes() {
  local h="$1" deps="$CODEX_HOOKS_DIR/lib/deps.sh" state_sub=".codex"
  case "$h" in
    claude) deps="$HOOKS_DIR/lib/deps.sh"; state_sub=".claude" ;;
    pi) state_sub=".pi" ;;
    antigravity) state_sub=".agents" ;;
  esac
  # Dirty Python edit so the file set is non-empty and dirty escape would be ignored by push gate.
  printf 'x = 2\n' >> "$PROJECT_DIR/good.py"
  rm -rf "$PROJECT_DIR/.git/trellis-local"
  run env DOCKER_HOST=unix:///nonexistent/docker.sock bash -c '
    set -u
    source "$1"
    _se_load_heavy
    PROJECT_DIR="$2"
    cd "$PROJECT_DIR"
    __se_harness="$3"
    STATE_DIR="$PROJECT_DIR/$5"
    STATE_FILE="$STATE_DIR/.fail-counter"
    __se_sdir="" __se_defer_dir="" TURN_RANGE_FILES=""
    VERIFICATION_DEFERRED="stop-verify: pytest deferred to the gate (tests)."
    STOP_DEFERRED_NAMES=(pytest)
    CHECKS_RUN=0
    eval "$(sed -n "/^_se_changed_files()/,/^}/p" "$4")"
    eval "$(sed -n "/^_se_doc_path()/,/^}/p" "$4")"
    eval "$(sed -n "/^emit_block()/,/^}/p" "$4")"
    eval "$(sed -n "/^_se_deferral_substantive()/,/^}/p" "$4")"
    eval "$(sed -n "/^_se_receipt_gate()/,/^}/p" "$4")"
    _sv_advisory() { printf "ADVISORY:%s\n" "$1"; }
    _sv_block() { printf "BLOCK:%s\n" "$1"; exit 99; }
    _sv_infrastructure_block() { printf "INFRA_BLOCK:%s\n" "$1"; exit 98; }
    # Asymmetric writer failure: deferred writer fails, escape writer works.
    _se_last_verified_write_deferred() { return 1; }
    __se_now=$(_se_tree_fingerprint "$PROJECT_DIR" "")
    # Seed one prior verification block on the exact same dirty file set.
    fileset=$(_se_changed_files)
    fhash=$(printf "%s" "$fileset" | cksum | awk "{print \$1}")
    mkdir -p "$STATE_DIR"
    printf "%s 1 1\n" "$fhash" > "$STATE_FILE"
    _se_receipt_gate
  ' _ "$deps" "$PROJECT_DIR" "$h" "$HOOKS_DIR/lib/stop-verify-core.sh" "$state_sub"
  [ "$status" -eq 99 ] || [ "$status" -eq 98 ] || { echo "$h: escaped instead of blocking (status=$status): $output"; return 1; }
  [[ "$output" != *'escaped after'* ]] || { echo "$h: emitted escape message: $output"; return 1; }
  [ ! -e "$(lv_file)" ] || { echo "$h: wrote escaped record: $(cat "$(lv_file)")"; return 1; }
}
@test "R1 H2: failed deferred receipt write cannot trigger 2-block escape across all harnesses" {
  local h
  for h in claude codex pi antigravity; do
    assert_h2_failed_deferred_write_never_escapes "$h"
  done
}

# --- R1 H4: Unchanged-tree shortcut rejects unusable/malformed records ---

assert_h4_malformed_current_tree_record_replans() {
  local h="$1" fp head
  if [ ! -f "$PROJECT_DIR/pytest.ini" ]; then
    printf '[pytest]\n' > "$PROJECT_DIR/pytest.ini"
    printf 'def test_ok(): pass\n' > "$PROJECT_DIR/test_ok.py"
    git -C "$PROJECT_DIR" add pytest.ini test_ok.py
    git -C "$PROJECT_DIR" commit -qm 'add pytest for h4'
  fi
  head="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  fp="$(bash -c 'source "$1/lib/deps.sh"; _se_load_heavy; _se_tree_fingerprint "$2" ""' _ "$HOOKS_DIR" "$PROJECT_DIR")"
  mkdir -p "$PROJECT_DIR/.git/trellis-local"
  chmod 700 "$PROJECT_DIR/.git/trellis-local"

  # Astra H4 reproduction: private schema-1 record with current fingerprint and
  # unverified="deferred to the push gate" but missing head, checks_run, commands,
  # deferred names, and tree_clean.
  jq -nc --arg fp "$fp" '{schema_version: 1, tree_fingerprint: $fp, unverified: "deferred to the push gate"}' \
    > "$(lv_file)"
  chmod 600 "$(lv_file)"
  rm -f "$FAKE_STATE/calls"

  run_stop "$h" "h4-$h"
  [ "$status" -eq 0 ] || { echo "$h: unexpected status=$status output=$output"; return 1; }
  [[ "$output" != *'nothing changed since the last Stop'* ]] || { echo "$h: Stop took unchanged-tree shortcut on malformed record: $output"; return 1; }
  [[ "$output" == *'tests deferred to the push gate, not run at Stop: pytest'* ]] || { echo "$h: Stop did not replan deferred checks: $output"; return 1; }
  jq -e --arg head "$head" \
    '.schema_version == 1 and .head == $head and .checks_run == 0 and .commands == [] and .unverified == "deferred to the push gate" and .tree_clean == true and (.deferred | index("pytest") != null)' \
    "$(lv_file)" >/dev/null || { echo "$h: Stop did not replace malformed record: $(cat "$(lv_file)")"; return 1; }
  [ -f "$PROJECT_DIR/.git/trellis-local/deferred-heads/$head.json" ] || { echo "$h: missing clean-head obligation after replan"; return 1; }
}

@test "R1 H4: unchanged-tree shortcut rejects malformed deferred record and replans across all harnesses" {
  local h
  for h in claude codex pi antigravity; do
    assert_h4_malformed_current_tree_record_replans "$h"
  done
}

@test "R1 H4: _se_last_verified_read rejects invalid deferred, escaped, and typed shapes in both twins" {
  local tree deps fp head
  head="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  fp="$(bash -c 'source "$1/lib/deps.sh"; _se_load_heavy; _se_tree_fingerprint "$2" ""' _ "$HOOKS_DIR" "$PROJECT_DIR")"
  mkdir -p "$PROJECT_DIR/.git/trellis-local"
  chmod 700 "$PROJECT_DIR/.git/trellis-local"
  local bad_payloads=(
    "$(jq -nc --arg fp "$fp" '{schema_version:1,tree_fingerprint:$fp,unverified:"deferred to the push gate"}')"
    "$(jq -nc --arg fp "$fp" --arg h "$head" '{schema_version:1,head:$h,tree_fingerprint:$fp,checks_run:0,commands:[],unverified:"deferred to the push gate",deferred:[],tree_clean:true}')"
    "$(jq -nc --arg fp "$fp" '{schema_version:1,head:"0000000000000000000000000000000000000000",tree_fingerprint:$fp,checks_run:0,commands:[],unverified:"deferred to the push gate",deferred:["pytest"],tree_clean:true}')"
    "$(jq -nc --arg fp "$fp" --arg h "$head" '{schema_version:1,head:$h,tree_fingerprint:$fp,checks_run:0,commands:[],unverified:"deferred to the push gate",deferred:["pytest"],tree_clean:"true"}')"
    "$(jq -nc --arg fp "$fp" --arg h "$head" '{schema_version:"1",head:$h,tree_fingerprint:$fp,checks_run:0,commands:[],unverified:"deferred to the push gate",deferred:["pytest"],tree_clean:true}')"
    "$(jq -nc --arg fp "$fp" --arg h "$head" '{schema_version:1,head:$h,tree_fingerprint:$fp,checks_run:1,commands:[],unverified:"deferred to the push gate",deferred:["pytest"],tree_clean:true}')"
    "$(jq -nc --arg fp "$fp" --arg h "$head" '{schema_version:1,head:$h,tree_fingerprint:$fp,checks_run:0,commands:[],unverified:"deferred to the push gate",deferred:["bad\nname"],tree_clean:true}')"
    "$(jq -nc --arg fp "$fp" --arg h "$head" '{schema_version:1,head:$h,tree_fingerprint:$fp,checks_run:0,commands:[],unverified:"escaped after 2 blocks",tree_clean:true}')"
  )
  for tree in hooks codex/hooks; do
    deps="$TRELLIS_ROOT/core-rules/$tree/lib/deps.sh"
    local p
    for p in "${bad_payloads[@]}"; do
      printf '%s\n' "$p" > "$(lv_file)"
      chmod 600 "$(lv_file)"
      run bash -c 'source "$1" && _se_load_heavy && _se_last_verified_read "$2"' _ "$deps" "$PROJECT_DIR"
      [ "$status" -eq 1 ] || { echo "$tree accepted malformed record (rc=$status): $p -> $output"; return 1; }
    done
  done
}

# --- R1 H5: Screenshot filtering must not change verification scope ---

@test "R1 H5: staged change solely to tracked .claude/screenshots/helper.py invalidates fingerprint and reruns Stop" {
  mkdir -p "$PROJECT_DIR/.claude/screenshots"
  printf 'x = 1\n' > "$PROJECT_DIR/.claude/screenshots/helper.py"
  git -C "$PROJECT_DIR" add .claude/screenshots/helper.py
  git -C "$PROJECT_DIR" commit -qm 'track helper under .claude/screenshots'

  # Establish a clean verified Stop pass (Stop 1 runs ruff on committed good.py/helper.py or records baseline).
  local h fp_before fp_after calls_before
  for h in claude codex; do
    rm -rf "$PROJECT_DIR/.git/trellis-local" "$FAKE_STATE/calls"
    # Seed a prior verified stop at HEAD~1 so Stop 1 runs ruff and records verified HEAD.
    local prev
    prev="$(git -C "$PROJECT_DIR" rev-parse HEAD~1)"
    bash -c 'source "$1/lib/deps.sh"; _se_load_heavy; _se_last_verified_write "$2" "$3 0000000000000000000000000000000000000000000000000000000000000000" "$4" 1 "" "" "ruff"' \
      _ "$HOOKS_DIR" "$PROJECT_DIR" "$prev" "$h"
    run_stop "$h" "h5-$h"
    [ "$status" -eq 0 ] || { echo "$h pass stop failed: $output"; return 1; }
    jq -e '.checks_run > 0' "$(lv_file)" >/dev/null || { echo "$h did not write verified record: $(cat "$(lv_file)")"; return 1; }
    fp_before="$(jq -r .tree_fingerprint "$(lv_file)")"
    calls_before="$(calls)"

    # Stage a change solely to tracked .claude/screenshots/helper.py.
    printf 'x = 2\n' > "$PROJECT_DIR/.claude/screenshots/helper.py"
    git -C "$PROJECT_DIR" add .claude/screenshots/helper.py

    local deps="$CODEX_HOOKS_DIR/lib/deps.sh"
    [ "$h" != claude ] || deps="$HOOKS_DIR/lib/deps.sh"
    fp_after="$(bash -c 'source "$1"; _se_load_heavy; _se_tree_fingerprint "$2" ""' _ "$deps" "$PROJECT_DIR")"
    [ "$fp_after" != "$fp_before" ] || { echo "$h: staged tracked .claude/screenshots/helper.py disappeared from fingerprint"; return 1; }

    run_stop "$h" "h5-$h"
    [ "$status" -eq 0 ] || { echo "$h stop after staged edit failed: $output"; return 1; }
    [ "$(calls)" -gt "$calls_before" ] || { echo "$h: Stop reused old decision despite staged tracked .claude/screenshots/helper.py (calls=$(calls) before=$calls_before): $output"; return 1; }

    # Reset staged change for next harness.
    git -C "$PROJECT_DIR" checkout -q HEAD -- .claude/screenshots/helper.py
  done
}

# --- R2 H2/H3: Failed per-head persistence and legacy reconciliation ---

@test "R2 H2/H3: failed per-head write leaves no reusable last-verified.json and retry repairs before dirty Stop" {
  local head fp
  printf '[pytest]\n' > "$PROJECT_DIR/pytest.ini"
  printf 'def test_ok(): pass\n' > "$PROJECT_DIR/test_ok.py"
  git -C "$PROJECT_DIR" add pytest.ini test_ok.py
  git -C "$PROJECT_DIR" commit -qm 'add pytest for r2 h2/h3'
  head="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  # 1. Fail only the per-head writer in both twins: _se_last_verified_write_deferred
  # must fail AND must NOT write last-verified.json first (otherwise an unchanged
  # retry selects TURN_STATE=same without repairing the per-head record).
  local tree deps
  for tree in hooks codex/hooks; do
    deps="$TRELLIS_ROOT/core-rules/$tree/lib/deps.sh"
    rm -rf "$PROJECT_DIR/.git/trellis-local"
    run bash -c '
      set -u
      source "$1"
      _se_load_heavy
      _se_deferred_head_put() { return 1; }
      fp=$(_se_tree_fingerprint "$2" "")
      _se_last_verified_write_deferred "$2" "$fp" claude "" true pytest
    ' _ "$deps" "$PROJECT_DIR"
    [ "$status" -ne 0 ] || { echo "$tree: expected failure when _se_deferred_head_put fails"; return 1; }
    [ ! -e "$(lv_file)" ] || { echo "$tree: replaced last-verified.json despite failed per-head write: $(cat "$(lv_file)")"; return 1; }
  done

  # 2. Simulate upgrading with a valid legacy clean deferral in last-verified.json
  # and NO per-head deferred-heads/<head>.json file:
  # (a) When deferred-heads is unwritable (blocked by a regular file), unchanged
  #     retry MUST refuse (block) rather than silently passing via TURN_STATE=same.
  fp="$(bash -c 'source "$1/lib/deps.sh"; _se_load_heavy; _se_tree_fingerprint "$2" ""' _ "$HOOKS_DIR" "$PROJECT_DIR")"
  mkdir -p "$PROJECT_DIR/.git/trellis-local"
  chmod 700 "$PROJECT_DIR/.git/trellis-local"
  jq -nc --arg h "$head" --arg fp "$fp" \
    '{schema_version:1,head:$h,tree_fingerprint:$fp,stop_key:"",checks_run:0,commands:[],harness:"claude",verified_at:"2026-12-15T00:00:00Z",unverified:"deferred to the push gate",deferred:["pytest"],tree_clean:true}' \
    > "$(lv_file)"
  chmod 600 "$(lv_file)"
  : > "$PROJECT_DIR/.git/trellis-local/deferred-heads"

  run_stop claude "r2-legacy-fail"
  [ "$status" -ne 0 ] || { echo "expected block exit when legacy per-head repair fails, got status=$status: $output"; return 1; }
  printf '%s' "$output" | jq -e '.decision == "block"' >/dev/null \
    || { echo "expected block when legacy per-head repair fails, got: $output"; return 1; }

  # (b) Replacing a legacy clean deferral on a dirty Stop when repair fails MUST
  #     refuse AND preserve the legacy last-verified.json intact.
  printf 'x = 2\n' >> "$PROJECT_DIR/good.py"
  run_stop claude "r2-legacy-replace-fail"
  [ "$status" -ne 0 ] || { echo "expected block exit when replacing legacy clean deferral with failed repair, got status=$status: $output"; return 1; }
  printf '%s' "$output" | jq -e '.decision == "block"' >/dev/null \
    || { echo "expected block when replacing legacy clean deferral with failed repair, got: $output"; return 1; }
  jq -e '.tree_clean == true' "$(lv_file)" >/dev/null \
    || { echo "dirty Stop overwrote legacy clean last-verified.json despite repair failure: $(cat "$(lv_file)")"; return 1; }
  git -C "$PROJECT_DIR" checkout -q HEAD -- good.py

  # (c) Once deferred-heads is writable again, unchanged retry repairs deferred-heads/<head>.json.
  rm -f "$PROJECT_DIR/.git/trellis-local/deferred-heads"
  run_stop claude "r2-legacy-repair"
  [ "$status" -eq 0 ] || { echo "unexpected exit=$status: $output"; return 1; }
  [ -f "$PROJECT_DIR/.git/trellis-local/deferred-heads/$head.json" ] \
    || { echo "unchanged retry did not repair missing deferred-heads/$head.json: $output"; return 1; }

  # (d) And replacing a legacy clean deferral directly on a dirty Stop reconciles
  #     deferred-heads/<head>.json before replacing last-verified.json.
  rm -rf "$PROJECT_DIR/.git/trellis-local/deferred-heads"
  printf 'x = 3\n' >> "$PROJECT_DIR/good.py"
  run_stop claude "r2-legacy-dirty-reconcile"
  [ "$status" -eq 0 ] || { echo "unexpected exit=$status: $output"; return 1; }
  [ -f "$PROJECT_DIR/.git/trellis-local/deferred-heads/$head.json" ] \
    || { echo "dirty Stop did not reconcile legacy deferred-heads/$head.json before replacing last-verified.json"; return 1; }
  jq -e '.tree_clean == false' "$(lv_file)" >/dev/null \
    || { echo "expected dirty last-verified.json after dirty Stop: $(cat "$(lv_file)")"; return 1; }
  git -C "$PROJECT_DIR" checkout -q HEAD -- good.py
}

@test "R2 H3 companion: clean escape persists in escaped-heads before last-verified.json and survives dirty deferral" {
  local head fp
  head="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  fp="$(bash -c 'source "$1/lib/deps.sh"; _se_load_heavy; _se_tree_fingerprint "$2" ""' _ "$HOOKS_DIR" "$PROJECT_DIR")"

  # Clean escape writes escaped-heads/<head>.json and refuses if per-head write fails.
  rm -rf "$PROJECT_DIR/.git/trellis-local"
  mkdir -p "$PROJECT_DIR/.git/trellis-local"
  chmod 700 "$PROJECT_DIR/.git/trellis-local"
  : > "$PROJECT_DIR/.git/trellis-local/escaped-heads"
  run bash -c 'source "$1/lib/deps.sh"; _se_load_heavy; _se_last_verified_write_escaped "$2" "$3" claude "" true "typecheck failed"' \
    _ "$HOOKS_DIR" "$PROJECT_DIR" "$fp"
  [ "$status" -ne 0 ] || { echo "expected clean escape write to fail when escaped-heads is blocked"; return 1; }
  [ ! -e "$(lv_file)" ] || { echo "clean escape wrote last-verified.json despite failed escaped-heads write"; return 1; }

  rm -f "$PROJECT_DIR/.git/trellis-local/escaped-heads"
  run bash -c 'source "$1/lib/deps.sh"; _se_load_heavy; _se_last_verified_write_escaped "$2" "$3" claude "" true "typecheck failed"' \
    _ "$HOOKS_DIR" "$PROJECT_DIR" "$fp"
  [ "$status" -eq 0 ] || { echo "clean escape write failed: $output"; return 1; }
  [ -f "$PROJECT_DIR/.git/trellis-local/escaped-heads/$head.json" ] \
    || { echo "missing escaped-heads/$head.json"; return 1; }

  # A subsequent dirty deferral replaces last-verified.json but MUST keep escaped-heads/<head>.json.
  run bash -c 'source "$1/lib/deps.sh"; _se_load_heavy; _se_last_verified_write_deferred "$2" "$3" claude "" false pytest' \
    _ "$HOOKS_DIR" "$PROJECT_DIR" "$fp"
  [ "$status" -eq 0 ] || { echo "dirty deferral failed: $output"; return 1; }
  [ -f "$PROJECT_DIR/.git/trellis-local/escaped-heads/$head.json" ] \
    || { echo "dirty deferral erased escaped-heads/$head.json"; return 1; }

  # An ordinary clean deferral ALSO preserves escaped-heads/<head>.json.
  run bash -c 'source "$1/lib/deps.sh"; _se_load_heavy; _se_last_verified_write_deferred "$2" "$3" claude "" true pytest' \
    _ "$HOOKS_DIR" "$PROJECT_DIR" "$fp"
  [ "$status" -eq 0 ] || { echo "clean deferral failed: $output"; return 1; }
  [ -f "$PROJECT_DIR/.git/trellis-local/escaped-heads/$head.json" ] \
    || { echo "clean deferral erased escaped-heads/$head.json"; return 1; }
}

@test "R3 F5: dirty document does not hide escape for committed code while dirty-only on verified head stays local" {
  local head_a head_b fp_b fake_bin="$BATS_TEST_TMPDIR/r3-f5-bin"
  local codex_hooks="$HOOKS_DIR/../codex/hooks"
  mkdir -p "$fake_bin"
  # Create a stub mypy controlled by a flag file.
  cat > "$fake_bin/mypy" <<EOF
#!/usr/bin/env bash
if [ -f "$BATS_TEST_TMPDIR/mypy-fail" ]; then
  echo "good.py:1: error: bad type"
  exit 1
fi
exit 0
EOF
  chmod +x "$fake_bin/mypy"
  printf '[mypy]\n' > "$PROJECT_DIR/mypy.ini"
  git -C "$PROJECT_DIR" add mypy.ini
  git -C "$PROJECT_DIR" commit -q -m "add mypy config"
  head_a="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  # 1. Seed verified commit A (as in R2 H3).
  if [ -f "$PROJECT_DIR/pytest.ini" ]; then
    git -C "$PROJECT_DIR" rm -q pytest.ini
    git -C "$PROJECT_DIR" commit -q -m "drop pytest for mypy-only verification"
    head_a="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  fi
  local fp_a
  fp_a="$(bash -c 'source "$1/lib/deps.sh"; _se_load_heavy; _se_tree_fingerprint "$2" ""' _ "$HOOKS_DIR" "$PROJECT_DIR")"
  bash -c 'source "$1/lib/deps.sh"; _se_load_heavy; _se_last_verified_write "$2" "$3" claude 1 "" "k" "mypy"' \
    _ "$HOOKS_DIR" "$PROJECT_DIR" "$fp_a"
  jq -e --arg h "$head_a" '.head == $h and .checks_run > 0' "$(lv_file)" >/dev/null \
    || { echo "expected verified record on A: $(cat "$(lv_file)")"; return 1; }

  # 2. Commit a broken Python change as B and leave only notes.md dirty.
  printf 'x: int = "bad"\n' > "$PROJECT_DIR/good.py"
  git -C "$PROJECT_DIR" add good.py
  git -C "$PROJECT_DIR" commit -q -m "commit broken code B"
  head_b="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  printf 'unrelated note\n' > "$PROJECT_DIR/notes.md"
  : > "$BATS_TEST_TMPDIR/mypy-fail"

  # First Stop blocks; second Stop (keeping .fail-counter) escapes.
  PATH="$fake_bin:$PATH" run_stop claude "r3-f5-b1"
  [ "$status" -ne 0 ] || { echo "expected 1st Stop on B to block: $output"; return 1; }
  run env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE PATH="$fake_bin:$FAKE_BIN:$PATH" CLAUDE_PROJECT_DIR="$PROJECT_DIR" \
    TRELLIS_HARNESS=claude FAKE_STATE="$FAKE_STATE" bash "$HOOKS_DIR/stop-verify.sh" <<< '{"session_id":"r3-f5-b2"}'
  [ "$status" -eq 0 ] || { echo "expected 2nd Stop on B to escape: status=$status output=$output"; return 1; }

  jq -e --arg h "$head_b" '.head == $h and .unverified == "escaped after 2 blocks" and .tree_clean == false and .committed_code == true' "$(lv_file)" >/dev/null \
    || { echo "expected committed_code:true escape in last-verified.json: $(cat "$(lv_file)")"; return 1; }
  [ -f "$PROJECT_DIR/.git/trellis-local/escaped-heads/$head_b.json" ] \
    || { echo "missing escaped-heads/$head_b.json for committed-code escape"; return 1; }
  jq -e --arg h "$head_b" '.head == $h and .unverified == "escaped after 2 blocks" and .tree_clean == false and .committed_code == true' \
    "$PROJECT_DIR/.git/trellis-local/escaped-heads/$head_b.json" >/dev/null \
    || { echo "unexpected escaped-heads/$head_b.json: $(cat "$PROJECT_DIR/.git/trellis-local/escaped-heads/$head_b.json")"; return 1; }

  # 3. Both shell twins refuse committed-code escape if escaped-heads write fails,
  #    and reconcile a missing escaped-heads/<B>.json from last-verified.json.
  fp_b="$(bash -c 'source "$1/lib/deps.sh"; _se_load_heavy; _se_tree_fingerprint "$2" ""' _ "$HOOKS_DIR" "$PROJECT_DIR")"
  local lib_dir
  for lib_dir in "$HOOKS_DIR" "$codex_hooks"; do
    rm -rf "$PROJECT_DIR/.git/trellis-local/escaped-heads" "$(lv_file)"
    : > "$PROJECT_DIR/.git/trellis-local/escaped-heads"
    run bash -c 'source "$1/lib/deps.sh"; _se_load_heavy; SE_ESCAPED_COMMITTED=true _se_last_verified_write_escaped "$2" "$3" claude "" false "typecheck (mypy): failed"' \
      _ "$lib_dir" "$PROJECT_DIR" "$fp_b"
    [ "$status" -ne 0 ] || { echo "expected committed-code escape write to fail when escaped-heads is blocked ($lib_dir)"; return 1; }
    [ ! -e "$(lv_file)" ] || { echo "committed-code escape wrote last-verified.json despite failed escaped-heads write ($lib_dir)"; return 1; }

    rm -f "$PROJECT_DIR/.git/trellis-local/escaped-heads"
    run bash -c 'source "$1/lib/deps.sh"; _se_load_heavy; SE_ESCAPED_COMMITTED=true _se_last_verified_write_escaped "$2" "$3" claude "" false "typecheck (mypy): failed"' \
      _ "$lib_dir" "$PROJECT_DIR" "$fp_b"
    [ "$status" -eq 0 ] || { echo "committed-code escape write failed ($lib_dir): $output"; return 1; }
    [ -f "$PROJECT_DIR/.git/trellis-local/escaped-heads/$head_b.json" ] \
      || { echo "committed-code escape did not write escaped-heads/$head_b.json ($lib_dir)"; return 1; }

    rm -f "$PROJECT_DIR/.git/trellis-local/escaped-heads/$head_b.json"
    run bash -c 'source "$1/lib/deps.sh"; _se_load_heavy; _se_reconcile_lv_head_obligation "$2" "" ""' \
      _ "$lib_dir" "$PROJECT_DIR"
    [ "$status" -eq 0 ] || { echo "reconcile failed for $lib_dir: $output"; return 1; }
    [ -f "$PROJECT_DIR/.git/trellis-local/escaped-heads/$head_b.json" ] \
      || { echo "reconcile did not restore escaped-heads/$head_b.json for $lib_dir"; return 1; }
  done

  # 4. Dirty-only control on already-verified head A: uncommitted code failure escapes
  #    without committed_code:true and without writing escaped-heads/<A>.json.
  rm -f "$PROJECT_DIR/notes.md"
  git -C "$PROJECT_DIR" checkout -q "$head_a"
  fp_a="$(bash -c 'source "$1/lib/deps.sh"; _se_load_heavy; _se_tree_fingerprint "$2" ""' _ "$HOOKS_DIR" "$PROJECT_DIR")"
  bash -c 'source "$1/lib/deps.sh"; _se_load_heavy; _se_last_verified_write "$2" "$3" claude 1 "" "k" "mypy"' \
    _ "$HOOKS_DIR" "$PROJECT_DIR" "$fp_a"
  printf 'x: int = "dirty-only"\n' > "$PROJECT_DIR/good.py"
  : > "$BATS_TEST_TMPDIR/mypy-fail"
  PATH="$fake_bin:$PATH" run_stop claude "r3-f5-dirty-a1"
  [ "$status" -ne 0 ] || { echo "expected 1st dirty Stop on A to block"; return 1; }
  run env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE PATH="$fake_bin:$FAKE_BIN:$PATH" CLAUDE_PROJECT_DIR="$PROJECT_DIR" \
    TRELLIS_HARNESS=claude FAKE_STATE="$FAKE_STATE" bash "$HOOKS_DIR/stop-verify.sh" <<< '{"session_id":"r3-f5-dirty-a2"}'
  [ "$status" -eq 0 ] || { echo "expected 2nd dirty Stop on A to escape: $output"; return 1; }
  jq -e --arg h "$head_a" '.head == $h and .unverified == "escaped after 2 blocks" and .tree_clean == false and (has("committed_code") | not)' "$(lv_file)" >/dev/null \
    || { echo "dirty-only escape on verified A unexpectedly set committed_code: $(cat "$(lv_file)")"; return 1; }
  [ ! -e "$PROJECT_DIR/.git/trellis-local/escaped-heads/$head_a.json" ] \
    || { echo "dirty-only escape on verified A unexpectedly wrote escaped-heads/$head_a.json"; return 1; }
}

@test "R4 F7: per-head reconciliation does not hang on no-writer FIFO in either store or twin" {
  local head fp codex_hooks="$HOOKS_DIR/../codex/hooks" lib_dir target
  head="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  fp="$(bash -c 'source "$1/lib/deps.sh"; _se_load_heavy; _se_tree_fingerprint "$2" ""' _ "$HOOKS_DIR" "$PROJECT_DIR")"

  _run_bounded() {
    python3 -c '
import os, signal, subprocess, sys
p = subprocess.Popen(sys.argv[1:], start_new_session=True)
try:
    sys.exit(p.wait(timeout=20))
except subprocess.TimeoutExpired:
    os.killpg(p.pid, signal.SIGKILL)
    p.wait()
    sys.stderr.write("TIMED OUT (hung on FIFO)\n")
    sys.exit(124)
' "$@"
  }

  for lib_dir in "$HOOKS_DIR" "$codex_hooks"; do
    # 1. Clean deferral with no-writer FIFO at deferred-heads/<head>.json
    rm -rf "$PROJECT_DIR/.git/trellis-local"
    run bash -c 'source "$1/lib/deps.sh"; _se_load_heavy; _se_last_verified_write_deferred "$2" "$3" claude "" true pytest' \
      _ "$lib_dir" "$PROJECT_DIR" "$fp"
    [ "$status" -eq 0 ] || { echo "seed deferral failed ($lib_dir): $output"; return 1; }
    target="$PROJECT_DIR/.git/trellis-local/deferred-heads/$head.json"
    rm -f "$target"
    mkfifo -m 0600 "$target"

    run _run_bounded bash -c 'source "$1/lib/deps.sh"; _se_load_heavy; _se_reconcile_lv_head_obligation "$2" "" ""' \
      _ "$lib_dir" "$PROJECT_DIR"
    [ "$status" -eq 0 ] || { echo "deferred-heads FIFO reconcile failed ($lib_dir, status=$status): $output"; return 1; }
    [ -f "$target" ] && [ ! -p "$target" ] \
      || { echo "deferred-heads FIFO was not replaced with regular file ($lib_dir)"; return 1; }
    jq -e --arg h "$head" '.head == $h and .unverified == "deferred to the push gate"' "$target" >/dev/null \
      || { echo "repaired deferred-heads JSON invalid ($lib_dir): $(cat "$target")"; return 1; }

    # 2. Committed-code escape with no-writer FIFO at escaped-heads/<head>.json
    rm -rf "$PROJECT_DIR/.git/trellis-local"
    run bash -c 'source "$1/lib/deps.sh"; _se_load_heavy; SE_ESCAPED_COMMITTED=true _se_last_verified_write_escaped "$2" "$3" claude "" false "typecheck (mypy): failed"' \
      _ "$lib_dir" "$PROJECT_DIR" "$fp"
    [ "$status" -eq 0 ] || { echo "seed escape failed ($lib_dir): $output"; return 1; }
    target="$PROJECT_DIR/.git/trellis-local/escaped-heads/$head.json"
    rm -f "$target"
    mkfifo -m 0600 "$target"

    run _run_bounded bash -c 'source "$1/lib/deps.sh"; _se_load_heavy; _se_reconcile_lv_head_obligation "$2" "" ""' \
      _ "$lib_dir" "$PROJECT_DIR"
    [ "$status" -eq 0 ] || { echo "escaped-heads FIFO reconcile failed ($lib_dir, status=$status): $output"; return 1; }
    [ -f "$target" ] && [ ! -p "$target" ] \
      || { echo "escaped-heads FIFO was not replaced with regular file ($lib_dir)"; return 1; }
    jq -e --arg h "$head" '.head == $h and .unverified == "escaped after 2 blocks" and .committed_code == true' "$target" >/dev/null \
      || { echo "repaired escaped-heads JSON invalid ($lib_dir): $(cat "$target")"; return 1; }

    # 3. No-writer FIFO at last-verified.json itself must not hang reconciliation
    rm -f "$(lv_file)"
    mkfifo -m 0600 "$(lv_file)"
    run _run_bounded bash -c 'source "$1/lib/deps.sh"; _se_load_heavy; _se_reconcile_lv_head_obligation "$2" "" ""' \
      _ "$lib_dir" "$PROJECT_DIR"
    [ "$status" -eq 0 ] || { echo "last-verified.json FIFO reconcile failed ($lib_dir, status=$status): $output"; return 1; }
    rm -f "$(lv_file)"
  done

  # 4. End-to-end unchanged Stop retry with no-writer FIFO at deferred-heads/<head>.json
  rm -rf "$PROJECT_DIR/.git/trellis-local"
  run bash -c 'source "$1/lib/deps.sh"; _se_load_heavy; _se_last_verified_write_deferred "$2" "$3" claude "" true pytest' \
    _ "$HOOKS_DIR" "$PROJECT_DIR" "$fp"
  [ "$status" -eq 0 ] || { echo "seed e2e deferral failed: $output"; return 1; }
  target="$PROJECT_DIR/.git/trellis-local/deferred-heads/$head.json"
  rm -f "$target"
  mkfifo -m 0600 "$target"

  run _run_bounded env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE PATH="$FAKE_BIN:$PATH" CLAUDE_PROJECT_DIR="$PROJECT_DIR" \
    TRELLIS_HARNESS=claude FAKE_STATE="$FAKE_STATE" bash -c 'bash "$1/stop-verify.sh" <<< '\''{"session_id":"r4-f7-fifo"}'\''' _ "$HOOKS_DIR"
  [ "$status" -eq 0 ] || { echo "unchanged Stop retry hung or failed on deferred-heads FIFO (status=$status): $output"; return 1; }
  [ -f "$target" ] && [ ! -p "$target" ] \
    || { echo "unchanged Stop retry did not replace deferred-heads FIFO"; return 1; }
}
