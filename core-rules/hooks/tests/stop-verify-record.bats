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
  if [ "$1" = codex ]; then printf '%s' "$CODEX_HOOKS_DIR/stop-verify.sh"; else printf '%s' "$HOOKS_DIR/stop-verify.sh"; fi
}

run_stop() {
  local hook; hook="$(hook_for "$1")"
  rm -f "$PROJECT_DIR/.claude/.fail-counter" "$PROJECT_DIR/.codex/.fail-counter"
  run env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE PATH="$FAKE_BIN:$PATH" CLAUDE_PROJECT_DIR="$PROJECT_DIR" \
    CODEX_PROJECT_DIR="$PROJECT_DIR" FAKE_STATE="$FAKE_STATE" bash "$hook" <<< '{"session_id":"record"}'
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
  marker="$PROJECT_DIR/.git/trellis-local/unverified-advised"
  [ -f "$marker" ] && [ ! -L "$marker" ] || { echo "$h stop2: missing marker beside last-verified.json"; return 1; }
  mode="$(stat -f '%Lp' "$marker" 2>/dev/null || stat -c '%a' "$marker" 2>/dev/null)"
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
  local h="$1" marker="$PROJECT_DIR/.git/trellis-local/unverified-advised"
  git -C "$PROJECT_DIR" rm -q ruff.toml good.py
  git -C "$PROJECT_DIR" commit -qm 'drop checks'
  run_stop "$h"
  jq -e '.unverified == "no checks configured"' "$(lv_file)" >/dev/null
  cp "$(lv_file)" "$FAKE_STATE/before"
  mkfifo -m 600 "$marker"

  # Use the portable process-group watchdog so a blocked reader cannot outlive the test.
  . "$HOOKS_DIR/lib/ui-verify-core.sh"
  run run_with_timeout 4 env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE \
    PATH="$FAKE_BIN:$PATH" CODEX_PROJECT_DIR="$PROJECT_DIR" FAKE_STATE="$FAKE_STATE" \
    bash "$(hook_for "$h")" <<< '{"session_id":"record"}'
  [ "$status" -eq 0 ] || { echo "$h watchdog status=$status $output"; return 1; }
  [[ "$output" == *'recorded this tree as unverified (no checks configured)'* ]] || return 1
  cmp "$FAKE_STATE/before" "$(lv_file)"
}
@test "C4 Claude treats a FIFO marker with no writer as absent" { assert_fifo_marker_advises claude; }
@test "C4 Codex treats a FIFO marker with no writer as absent" { assert_fifo_marker_advises codex; }
