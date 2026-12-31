#!/usr/bin/env bats
# Tests for stop-verify's pass reuse and concurrent checks (spec 072 U8), on
# both Stop adapters. Every test drives counting fake tools:
# a reuse is proven by a call count that did NOT grow, a rerun by one that did.

load helpers
load t28-submodule-fixture
load ../../../scripts/tests/helpers/fixture-clone

setup_file() (
  export HOME="$BATS_FILE_TMPDIR/home" TRELLIS_HOME="$BATS_FILE_TMPDIR/trellis-home"
  mkdir -p "$HOME"
  setup_project_dir "$BATS_FILE_TMPDIR"
  mv "$PROJECT_DIR" "$BATS_FILE_TMPDIR/proto"
)

setup() {
  PROJECT_DIR=""
  # Never read or write the operator's ~/.trellis or HOME.
  export HOME="$BATS_TEST_TMPDIR/home"
  export TRELLIS_HOME="$BATS_TEST_TMPDIR/trellis-home"
  mkdir -p "$HOME"
  PROJECT_DIR="$BATS_TEST_TMPDIR/project"
  fixture_clone "$BATS_FILE_TMPDIR/proto" "$PROJECT_DIR"
  PROJECT_DIR="$(cd "$PROJECT_DIR" && pwd -P)"
  export CLAUDE_PROJECT_DIR="$PROJECT_DIR"
  export TRELLIS_ROOT="$(cd "$HOOKS_DIR/../.." && pwd -P)"
  # Fake tools live in an ignored directory inside the worktree: reuse binds
  # only programs whose whole closure it can see (the ignored digest covers
  # them). Their call log lives outside, so logging never changes the tree.
  FAKE_BIN="$PROJECT_DIR/.fakebin"
  FAKE_STATE="$BATS_TEST_TMPDIR/fake-state"
  mkdir -p "$FAKE_BIN" "$FAKE_STATE"
  printf '/.fakebin/\n' >> "$PROJECT_DIR/.git/info/exclude"
  # bats exports its own functions (bats_readlinkf); an exported function
  # refuses reuse, so the hooks must not inherit them.
  local f
  for f in $(declare -Fx | awk '{ print $3 }'); do export -fn "${f?}"; done
  # Runners export variables that refuse reuse by design (_se_env_moves_code):
  # the Git fence's GIT_CONFIG_GLOBAL, GIT_CONFIG_NOSYSTEM and
  # GIT_OPTIONAL_LOCKS, XDG_CONFIG_HOME and XDG_CACHE_HOME, COREPACK_*. Inherited,
  # they fail every reuse test and pass every refusal test for the wrong reason,
  # so the hooks run without those families; tests below prove each refuses.
  HOOK_ENV_UNSET=()
  for f in $(compgen -e); do
    case "$f" in
      (GIT_*|XDG_CONFIG_HOME|XDG_CACHE_HOME|LOCALAPPDATA|APPDATA|COREPACK_*|NODE_*|PYTHON*|VIRTUAL_ENV|\
       PYTEST_*|MYPY*|PERL*|RUBY*|GEM_*|TS_NODE_*|JAVA_*|_JAVA_*|JDK_*|LD_*|DYLD_*|CARGO_*|*RUSTFLAGS|\
       RUSTDOCFLAGS|RUSTC*|GO*|CLASSPATH|BASH_ENV|ENV|ZDOTDIR|[Nn][Pp][Mm]_[Cc][Oo][Nn][Ff][Ii][Gg]_*|\
       [Pp][Nn][Pp][Mm]_[Cc][Oo][Nn][Ff][Ii][Gg]_*)
        HOOK_ENV_UNSET+=(-u "$f") ;;
    esac
  done
}

teardown() {
  teardown_project_dir
}

# make_fake_tool <name> [version] [dir] — logs "<name> <args>" to calls,
# replays <name>.out, exits with <name>.exit (default 0) after <name>.sleep
# seconds. --version answers without logging. With <name>.meet naming a peer,
# it marks itself started, waits up to 60 seconds for the peer's mark, and
# leaves <name>.met only if the peer started while it was still running.
make_fake_tool() {
  # perl, not a shell script: reuse binds a #! node, python* or perl* program
  # and never parses shell.
  cat > "${3:-$FAKE_BIN}/$1" <<EOF
#!/usr/bin/perl
# version ${2:-1}
my (\$n, \$s) = ("$1", \$ENV{FAKE_STATE});
if (@ARGV && \$ARGV[0] eq "--version") { print "\$n ${2:-1}\n"; exit 0 }
if (grep { \$_ eq "--listFilesOnly" } @ARGV) { print "\$ENV{PWD}/app.ts\n"; exit 0 }
sub slurp { open(my \$f, "<", \$_[0]) or return undef; local \$/; my \$c = <\$f>; \$c }
open(my \$c, ">>", "\$s/calls") or die; print \$c "\$n @ARGV\n"; close \$c;
if (defined(my \$t = slurp("\$s/\$n.sleep"))) { select(undef, undef, undef, \$t) }
if (defined(my \$p = slurp("\$s/\$n.meet"))) {
  open(my \$m, ">", "\$s/\$n.started"); close \$m;
  for (1 .. 1200) {
    if (-e "\$s/\$p.started") { open(my \$k, ">", "\$s/\$n.met"); close \$k; last }
    select(undef, undef, undef, 0.05);
  }
}
if (defined(my \$o = slurp("\$s/\$n.out"))) { print \$o }
if (\$ENV{FAKE_DONE}) { open(my \$d, ">", "\$s/\$n.done"); close \$d }
my \$e = slurp("\$s/\$n.exit") // 0;
exit(\$e + 0);
EOF
  chmod +x "${3:-$FAKE_BIN}/$1"
}

# fake_script <path> <log name> <perl code> — a #!/usr/bin/perl program that
# logs "<log name> <args>" to calls, then runs <perl code>.
fake_script() {
  {
    printf '#!/usr/bin/perl\n'
    printf 'open(my $c, ">>", "$ENV{FAKE_STATE}/calls") or die; print $c "%s @ARGV\\n"; close $c;\n' "$2"
    printf '%s\n' "$3"
  } > "$1"
  chmod +x "$1"
}

calls() {
  [ -f "$FAKE_STATE/calls" ] || { printf 0; return; }
  awk -v p="$1 " 'index($0, p) == 1 { n++ } END { print n + 0 }' "$FAKE_STATE/calls"
}

# A Python project with ruff (argv form) and a dirty code file.
seed_ruff() {
  make_fake_tool ruff
  printf '' > "$PROJECT_DIR/ruff.toml"
  echo 'x = 1' > "$PROJECT_DIR/app.py"
}

# A package.json test script run through a fake npm (shell form).
seed_npm_test() {
  make_fake_tool npm
  cat > "$PROJECT_DIR/package.json" <<'EOF'
{"name":"fixture","scripts":{"test":"true"}}
EOF
  echo 'x = 1' > "$PROJECT_DIR/app.js"
}

# A Go package linted by golangci-lint, the last check Stop plans.
seed_go_lint() {
  make_fake_tool go
  make_fake_tool golangci-lint
  # A committed manifest: a changed one defers the Go checks.
  printf 'module example.invalid/fixture\n' > "$PROJECT_DIR/go.mod"
  git -C "$PROJECT_DIR" add go.mod
  git -C "$PROJECT_DIR" commit -qm go
  printf 'package fixture\n' > "$PROJECT_DIR/main.go"
}

hook_for() {
  if [ "$1" = codex ]; then printf '%s' "$CODEX_HOOKS_DIR/stop-verify.sh"; else printf '%s' "$HOOKS_DIR/stop-verify.sh"; fi
}

# run_stop <claude|codex> [VAR=value...] — an ordinary Stop: with no
# last-verified.json yet, one stands for a Stop at HEAD (seed_last_verified),
# so the uncommitted changes are what the Stop checks.
run_stop() {
  local hook; hook="$(hook_for "$1")"; shift
  seed_last_verified
  run env ${HOOK_ENV_UNSET[@]+"${HOOK_ENV_UNSET[@]}"} PATH="$FAKE_BIN:$PATH" CLAUDE_PROJECT_DIR="$PROJECT_DIR" \
    CODEX_PROJECT_DIR="$PROJECT_DIR" PROCESS_GATE_NO_RECEIPTS=1 \
    FAKE_STATE="$FAKE_STATE" "$@" bash "$hook" <<< '{}'
}

# point_record_off_history — rewrite last-verified.json so its HEAD is a commit
# that is not an ancestor of HEAD (as after a rebase or a reset): the commits
# since that record are then unknown.
point_record_off_history() {
  local lv orphan
  lv="$(find "$PROJECT_DIR/.git" -name last-verified.json -print -quit)"
  [ -n "$lv" ] || { echo 'no last-verified.json'; return 1; }
  orphan="$(git -C "$PROJECT_DIR" commit-tree -m orphan "$(git -C "$PROJECT_DIR" hash-object -t tree /dev/null)")"
  jq --arg o "$orphan" '.head = $o | .tree_fingerprint = ($o + " " + (.tree_fingerprint | split(" ")[1]))' "$lv" > "$lv.next"
  chmod 600 "$lv.next" && mv "$lv.next" "$lv"
}

run_stop_with_session() {
  local h="$1" sid="$2"
  seed_last_verified
  run env ${HOOK_ENV_UNSET[@]+"${HOOK_ENV_UNSET[@]}"} PATH="$FAKE_BIN:$PATH" CLAUDE_PROJECT_DIR="$PROJECT_DIR" \
    CODEX_PROJECT_DIR="$PROJECT_DIR" PROCESS_GATE_NO_RECEIPTS=1 FAKE_STATE="$FAKE_STATE" \
    bash "$(hook_for "$h")" <<<"{\"session_id\":\"$sid\"}"
}

reused() { printf '%s' "$output" | grep -q 'checks reused, not re-run'; }

receipt_files() {
  local f
  for f in "$TRELLIS_HOME/state/stop-receipts/"*; do
    [ ! -e "$f" ] || printf '%s\n' "${f##*/}"
  done
}

# Exercise the shared key assembler with either harness's deps and independently
# variable helper outputs. This isolates each ingredient from overlapping
# real-world inputs; the end-to-end reuse tests below cover actual helpers.
assert_key_ingredients() {
  local h="$1" hook source_file field fields
  hook="$(hook_for "$h")"
  source_file="$BATS_TEST_TMPDIR/stop-key-$h.bash"
  awk '/^_se_stop_key\(\) \{/ { found=1 } /^# _se_check_job / { exit } found { print }' "$HOOKS_DIR/lib/stop-verify-core.sh" > "$source_file"
  grep -q '^_se_stop_key() {' "$source_file" || { echo "$h: could not extract key function"; return 1; }
  fields='fingerprint cwd-physical cwd-logical check-id check-form check-dir check-command check2-id check2-form check2-dir check2-command tool-closure eslint-version env ignored stat-wrapper stat-core stat-deps stat-heavy stat-attachment stat-receipt stat-policy stat-pyenv stat-rustup'
  [ -z "${T28_KEY_FIELD:-}" ] || fields="$T28_KEY_FIELD"
  for field in $fields; do
    run env ${HOOK_ENV_UNSET[@]+"${HOOK_ENV_UNSET[@]}"} bash "$HOOKS_DIR/tests/t28-stop-key-fixture.bash" \
      "${hook%/*}/lib/deps.sh" "$source_file" "$PROJECT_DIR" "$BATS_TEST_TMPDIR/key-$h-$field" "$field"
    [ "$status" -eq 0 ] || { echo "$h $field: $output"; return 1; }
  done
}

@test "T28 Claude stop key binds every independently varied ingredient" { assert_key_ingredients claude; }
@test "T28 Codex stop key binds every independently varied ingredient" { assert_key_ingredients codex; }

assert_submodule_never_reuses() {
  local harness="$1" setting="$2" lib digest_status
  t28_seed_submodule "$PROJECT_DIR" "$setting"
  seed_ruff
  run_stop "$harness"; [ "$status" -eq 0 ] && [ "$(calls ruff)" -eq 1 ] || { echo "first pass: $output"; return 1; }
  run_stop "$harness"; [ "$status" -eq 0 ] && reused && [ "$(calls ruff)" -eq 1 ] || { echo "clean gitlink did not reuse: $output"; return 1; }
  t28_mutate_submodule "$PROJECT_DIR" "$setting"
  lib="$HOOKS_DIR/lib/deps.sh"; [ "$harness" = claude ] || lib="$CODEX_HOOKS_DIR/lib/deps.sh"
  run bash -c 'source "$1"; _se_ignored_digest "$2"' _ "$lib" "$PROJECT_DIR"
  digest_status="$status"
  run_stop "$harness"
  [ "$status" -eq 0 ] && ! reused && [ "$(calls ruff)" -eq 2 ] || { echo "$harness/$setting: changed gitlink reused: $output"; return 1; }
  [ "$digest_status" -ne 0 ] || { echo "$harness/$setting: ignored digest concealed changed gitlink"; return 1; }
}
@test "T28 submodule ignore dirty cannot reuse Claude pass" { assert_submodule_never_reuses claude dirty; }
@test "T28 submodule ignore all cannot reuse Claude pass" { assert_submodule_never_reuses claude all; }
@test "T28 submodule ignore all cannot reuse Claude pass after HEAD moves" { assert_submodule_never_reuses claude all-head; }
@test "T28 diff ignoreSubmodules cannot reuse Claude pass" { assert_submodule_never_reuses claude config; }
@test "T28 submodule ignore dirty cannot reuse Codex pass" { assert_submodule_never_reuses codex dirty; }
@test "T28 submodule ignore all cannot reuse Codex pass" { assert_submodule_never_reuses codex all; }
@test "T28 submodule ignore all cannot reuse Codex pass after HEAD moves" { assert_submodule_never_reuses codex all-head; }
@test "T28 diff ignoreSubmodules cannot reuse Codex pass" { assert_submodule_never_reuses codex config; }

assert_exec_mode_never_reuses() {
  local harness="$1"
  printf 'mode input\n' > "$PROJECT_DIR/mode-input"
  chmod 644 "$PROJECT_DIR/mode-input"
  git -C "$PROJECT_DIR" add mode-input && git -C "$PROJECT_DIR" commit -qm mode-input
  git -C "$PROJECT_DIR" config core.fileMode false
  seed_ruff
  run_stop "$harness"; [ "$status" -eq 0 ] && [ "$(calls ruff)" -eq 1 ]
  run_stop "$harness"; [ "$status" -eq 0 ] && reused && [ "$(calls ruff)" -eq 1 ]
  chmod 755 "$PROJECT_DIR/mode-input"
  run_stop "$harness"
  [ "$status" -eq 0 ] && ! reused && [ "$(calls ruff)" -eq 2 ] || { echo "$harness: hidden exec-bit change reused: $output"; return 1; }
}
@test "T28 core.fileMode false cannot hide Claude exec-bit changes" { assert_exec_mode_never_reuses claude; }
@test "T28 core.fileMode false cannot hide Codex exec-bit changes" { assert_exec_mode_never_reuses codex; }

@test "reuse fixture keeps its project under the private Bats temp" {
  local sandbox
  sandbox="$(cd "$BATS_TEST_TMPDIR" && pwd -P)"
  case "$PROJECT_DIR" in "$sandbox/"*) ;; *) echo "project escaped test temp: $PROJECT_DIR"; return 1 ;; esac
}

@test "an unchanged tree reuses the pass and says so (claude)" {
  seed_ruff
  run_stop claude
  [ "$status" -eq 0 ]
  [ "$(calls ruff)" -eq 1 ]
  [ -z "$output" ]
  run_stop claude
  [ "$status" -eq 0 ]
  [ "$(calls ruff)" -eq 1 ]
  printf '%s' "$output" | jq -e '.additionalContext | test("checks reused, not re-run: pass receipt [0-9a-f]{12}")' >/dev/null
}

@test "an unchanged tree reuses the pass and says so (codex)" {
  seed_ruff
  run_stop codex
  [ "$status" -eq 0 ]
  run_stop codex
  [ "$status" -eq 0 ]
  [ "$(calls ruff)" -eq 1 ]
  printf '%s' "$output" | jq -e '.systemMessage | test("checks reused, not re-run")' >/dev/null
}

# A deferral leaves part of the lane unchecked. Beside a successful,
# cache-eligible check it alone must stop a seeded pass receipt or structural
# record from being reused, and stop the run from writing either. A record
# whose HEAD left the history defers committed paths without changing the
# plan or its key.
assert_deferral_never_reuses_or_writes_pass() {
  local h="$1" evidence
  seed_ruff
  run_stop_with_session "$h" seed-a
  [ "$status" -eq 0 ] && [ "$(calls ruff)" -eq 1 ] || { echo "$h seed check: $output"; return 1; }
  printf '# changed after the seed\n' >> "$PROJECT_DIR/app.py"
  run_stop_with_session "$h" seed-b
  [ "$status" -eq 0 ] && [ "$(calls ruff)" -eq 2 ] || { echo "$h seed check: $output"; return 1; }
  run_stop_with_session "$h" seed-c
  [ "$status" -eq 0 ] && reused && [ "$(calls ruff)" -eq 2 ] || { echo "$h seed pass is not reusable: $output"; return 1; }
  evidence="$(find "$PROJECT_DIR/.git" -name last-verified.json -print -quit)"
  [ -n "$(receipt_files)" ] && [ -n "$evidence" ] || { echo "$h: no seeded pass or structural record"; return 1; }
  point_record_off_history
  run_stop_with_session "$h" unknown-turn
  [ "$status" -eq 0 ] && ! reused && [ "$(calls ruff)" -eq 3 ] || { echo "$h deferred Stop reused the seeded pass: $output"; return 1; }
  [[ "$output" == *'checks for committed paths deferred to the gate'* ]] || { echo "$output"; return 1; }
  # With the receipts gate on, the deferral passes on its own terms (option A,
  # 2026-12-08): it names the deferral and replaces the record with an
  # unverified deferred one.
  [ -f "$evidence" ] || { echo "$h: the seeded structural record is gone"; return 1; }
  run_stop_receipts() {
    run env ${HOOK_ENV_UNSET[@]+"${HOOK_ENV_UNSET[@]}"} PATH="$FAKE_BIN:$PATH" CLAUDE_PROJECT_DIR="$PROJECT_DIR" \
      CODEX_PROJECT_DIR="$PROJECT_DIR" FAKE_STATE="$FAKE_STATE" \
      bash "$(hook_for "$h")" <<<"{\"session_id\":\"$1\",\"last_assistant_message\":\"Done.\"}"
  }
  run_stop_receipts unknown-turn-3
  [ "$status" -eq 0 ] && [ "$(calls ruff)" -eq 4 ] || { echo "$h: $output; calls=$(calls ruff)"; return 1; }
  [[ "$output" == *'receipt recorded as unverified (deferred to the push gate)'* ]] \
    || { echo "$h deferred Stop accepted the seeded record: $output"; return 1; }
  jq -e '.checks_run == 0 and .unverified == "deferred to the push gate" and .deferred == ["checks for committed paths"]' "$evidence" >/dev/null \
    || { echo "$h: record after the deferral: $(cat "$evidence")"; return 1; }
  # In an empty store, the deferred Stop writes no pass receipt and no
  # verified record: only the unverified deferred one.
  rm -f "$TRELLIS_HOME/state/stop-receipts/"*
  printf '# changed again\n' >> "$PROJECT_DIR/app.py"
  point_record_off_history
  run_stop_receipts unknown-turn-2
  [ "$status" -eq 0 ] && [ "$(calls ruff)" -eq 5 ] || { echo "$h: $output; calls=$(calls ruff)"; return 1; }
  [ -z "$(receipt_files)" ] || { echo "$h deferred Stop wrote a pass receipt"; return 1; }
  jq -e '.checks_run == 0 and .unverified == "deferred to the push gate"' "$evidence" >/dev/null \
    || { echo "$h deferred Stop wrote a verified record: $(cat "$evidence" 2>/dev/null)"; return 1; }
}
@test "Claude deferral with a passing cache-eligible check neither reuses nor writes a pass" { assert_deferral_never_reuses_or_writes_pass claude; }
@test "Codex deferral with a passing cache-eligible check neither reuses nor writes a pass" { assert_deferral_never_reuses_or_writes_pass codex; }

# Every pytest layout Stop recognizes is a suite, whatever other manifest the
# package has: a standalone .pytest.ini, a tox.ini [pytest] section, a
# conftest or test-named files. Each is named, and the Stop writes and reuses
# no pass receipt and no structural record.
@test "every pytest layout is named and earns no reusable or structural pass (both adapters)" {
  local layout h expected runs=0
  seed_ruff
  for layout in .pytest.ini tox.ini conftest.py '東京/conftest.py' 'quote"dir/conftest.py' test_unit.py unit_test.py test_not_conftest.py; do
    rm -rf "$PROJECT_DIR/.pytest.ini" "$PROJECT_DIR/tox.ini" "$PROJECT_DIR/conftest.py" \
      "$PROJECT_DIR/東京" "$PROJECT_DIR/quote\"dir" "$PROJECT_DIR/test_unit.py" "$PROJECT_DIR/unit_test.py" "$PROJECT_DIR/test_not_conftest.py"
    case "$layout" in
      *.ini) printf '[pytest]\n' > "$PROJECT_DIR/$layout"; expected='pytest' ;;
      *conftest.py)
        mkdir -p "$(dirname "$PROJECT_DIR/$layout")"
        printf 'x = 1\n' > "$PROJECT_DIR/$layout"
        if [[ "$layout" == */conftest.py || "$layout" == conftest.py ]]; then
          expected='pytest'
        else
          expected='Python tests (runner unspecified)'
        fi
        ;;
      *) printf 'x = 1\n' > "$PROJECT_DIR/$layout"; expected='Python tests (runner unspecified)' ;;
    esac
    for h in claude codex; do
      run_stop "$h"
      runs=$((runs + 1))
      [ "$status" -eq 0 ] || { echo "$layout $h: $output"; return 1; }
      note | grep -qx "stop-verify: tests deferred to the push gate, not run at Stop: ${expected}." || { echo "$layout $h: $output"; return 1; }
      run_stop "$h"
      runs=$((runs + 1))
      ! reused || { echo "$layout $h reused a pass: $output"; return 1; }
      [ "$(calls ruff)" -eq "$runs" ] || { echo "$layout $h: ruff ran $(calls ruff) of $runs times"; return 1; }
      [ -z "$(receipt_files)" ] || { echo "$layout $h wrote a pass receipt"; return 1; }
      seed_record_intact || { echo "$layout $h wrote a structural record"; return 1; }
    done
  done
}

@test "an indented pytest TOML table with custom names is deferred by both adapters" {
  local h
  seed_ruff
  printf '  [tool.pytest.ini_options]\npython_files = ["custom_*.py"]\n' > "$PROJECT_DIR/pyproject.toml"
  printf 'def test_fixture():\n    pass\n' > "$PROJECT_DIR/custom_suite.py"
  for h in claude codex; do
    run_stop "$h"
    [ "$status" -eq 0 ] || { echo "$h: $output"; return 1; }
    note | grep -qx 'stop-verify: tests deferred to the push gate, not run at Stop: pytest.' || { echo "$h: $output"; return 1; }
    [ -z "$(receipt_files)" ] || { echo "$h wrote a pass receipt"; return 1; }
    seed_record_intact || { echo "$h wrote a structural record"; return 1; }
  done
}

# Keep ordinary system tools but exclude shasum from PATH: this reproduces an
# Arch-style host with sha256sum and no Perl shasum, including in the actual
# Stop wrapper rather than testing the digest helper in isolation.
stop_hash_path() {
  local bin="$BATS_TEST_TMPDIR/stop-hash-bin" path name
  mkdir -p "$bin"
  ln -s "$(command -v git)" "$bin/git"
  ln -s "$(command -v sha256sum)" "$bin/sha256sum"
  for path in /usr/bin/* /bin/* /usr/sbin/* /sbin/*; do
    [ -f "$path" ] && [ -x "$path" ] || continue
    name=${path##*/}
    case "$name" in shasum) continue ;; esac
    [ -e "$bin/$name" ] || ln -s "$path" "$bin/$name"
  done
  printf '%s' "$bin"
}
assert_hash_portable_reuse() {
  local h="$1" mode="$2" bin
  command -v sha256sum >/dev/null 2>&1 || skip 'sha256sum is not installed'
  seed_ruff
  bin=$(stop_hash_path)
  if [ "$mode" = malformed ]; then
    command -v shasum >/dev/null 2>&1 || skip 'shasum is not installed'
    rm -f "${bin:?}/sha256sum"
    printf '#!/bin/sh\nprintf "%%064d\\n" 0 | tr 0 g\n' > "$bin/sha256sum"
    chmod +x "$bin/sha256sum"
    ln -s "$(command -v shasum)" "$bin/shasum"
  else
    [ ! -e "$bin/shasum" ] || { echo 'fixture accidentally exposes shasum'; return 1; }
  fi
  run_stop "$h" PATH="$FAKE_BIN:$bin"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(calls ruff)" -eq 1 ] || { echo "first run: $output"; return 1; }
  run_stop "$h" PATH="$FAKE_BIN:$bin"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  reused || { echo "did not reuse: $output"; return 1; }
  [ "$(calls ruff)" -eq 1 ] || { echo 'the verifier ran twice'; return 1; }
}
@test "sha256sum without shasum still reuses checks (claude)" { assert_hash_portable_reuse claude only; }
@test "sha256sum without shasum still reuses checks (codex)" { assert_hash_portable_reuse codex only; }
@test "malformed sha256sum falls back to shasum for reuse (claude)" { assert_hash_portable_reuse claude malformed; }
@test "malformed sha256sum falls back to shasum for reuse (codex)" { assert_hash_portable_reuse codex malformed; }

assert_malformed_hash_never_reuses() {
  local h="$1" bin
  command -v sha256sum >/dev/null 2>&1 || skip 'sha256sum is not installed'
  seed_ruff
  bin=$(stop_hash_path)
  rm -f "${bin:?}/sha256sum"
  printf '#!/bin/sh\nprintf "gggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggg\\n"\n' > "$bin/sha256sum"
  chmod +x "$bin/sha256sum"
  [ ! -e "$bin/shasum" ]
  run_stop "$h" PATH="$FAKE_BIN:$bin"
  [ "$status" -eq 0 ]
  run_stop "$h" PATH="$FAKE_BIN:$bin"
  [ "$status" -eq 0 ]
  [ "$(calls ruff)" -eq 2 ] || { echo 'malformed digest incorrectly enabled reuse'; return 1; }
  [ -z "$(receipt_files)" ] || { echo 'malformed digest wrote a pass receipt'; return 1; }
}
@test "malformed sha256sum without shasum cannot reuse (claude)" { assert_malformed_hash_never_reuses claude; }
@test "malformed sha256sum without shasum cannot reuse (codex)" { assert_malformed_hash_never_reuses codex; }

assert_private_bridge_scratch() {
  local h="$1" dir="$BATS_TEST_TMPDIR/bridge-stop-work"
  mkdir "$dir"; printf 'keep\n' > "$dir/unrelated"
  seed_ruff
  cat > "$FAKE_BIN/ruff" <<EOF
#!/usr/bin/perl
if (@ARGV && \$ARGV[0] eq '--version') { print "ruff 1\\n"; exit 0 }
opendir(my \$d, q{$dir}) or die \$!;
my @names = readdir(\$d); closedir \$d;
open(my \$o, '>', q{$FAKE_STATE/bridge-temp}) or die \$!;
print \$o exists(\$ENV{TRELLIS_NATIVE_STOP_TMP_ROOT}) ? "leaked\\n" : "absent\\n";
print \$o scalar(grep { /^trellis-stop-flags\\./ } @names), "\\n";
close \$o;
EOF
  chmod +x "$FAKE_BIN/ruff"
  run_stop "$h" TRELLIS_NATIVE_STOP_TMP_ROOT="$dir"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(<"$FAKE_STATE/bridge-temp")" = $'absent\n1' ] || { echo 'scratch not used privately'; return 1; }
  [ "$(find "$dir" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" -eq 1 ] || { echo 'wrapper scratch was not removed'; return 1; }
  [ "$(<"$dir/unrelated")" = keep ] || { echo 'unrelated scratch was removed'; return 1; }
}
@test "native bridge scratch is private and cleaned (claude)" { assert_private_bridge_scratch claude; }
@test "native bridge scratch is private and cleaned (codex)" { assert_private_bridge_scratch codex; }

@test "Stop digest rejects malformed 64-byte output from either hash tool" {
  command -v sha256sum >/dev/null 2>&1 || skip 'sha256sum is not installed'
  local bin lib
  bin=$(stop_hash_path)
  rm -f "${bin:?}/sha256sum"
  printf '#!/bin/sh\nprintf "%%064d\\n" 0 | tr 0 g\n' > "$bin/sha256sum"
  chmod +x "$bin/sha256sum"
  for lib in "$HOOKS_DIR/lib/deps.sh" "$CODEX_HOOKS_DIR/lib/deps.sh"; do
    run env PATH="$bin" "$BASH" -c '. "$1"; _se_stop_sha256_text example' _ "$lib"
    [ "$status" -ne 0 ] || { echo "accepted non-hex sha256sum in $lib"; return 1; }
  done
  cp "$bin/sha256sum" "$bin/shasum"
  for lib in "$HOOKS_DIR/lib/deps.sh" "$CODEX_HOOKS_DIR/lib/deps.sh"; do
    run env PATH="$bin" "$BASH" -c '. "$1"; _se_stop_sha256_text example' _ "$lib"
    [ "$status" -ne 0 ] || { echo "accepted non-hex shasum in $lib"; return 1; }
  done
}

@test "Stop digest preserves exact multiline and trailing-newline bytes" {
  command -v sha256sum >/dev/null 2>&1 || skip 'sha256sum is not installed'
  command -v shasum >/dev/null 2>&1 || skip 'shasum is not installed'
  local text expected bin lib
  text=$'first line\nsecond line\n\n'
  expected=$(printf '%s' "$text" | shasum -a 256); expected=${expected%% *}
  bin=$(stop_hash_path)
  for lib in "$HOOKS_DIR/lib/deps.sh" "$CODEX_HOOKS_DIR/lib/deps.sh"; do
    run env PATH="$bin" "$BASH" -c '. "$1"; _se_stop_sha256_text "$2"' _ "$lib" "$text"
    [ "$status" -eq 0 ] && [ "$output" = "$expected" ] || { echo "sha256sum bytes: $output"; return 1; }
  done
  rm -f "${bin:?}/sha256sum"
  printf '#!/bin/sh\nprintf "bad\\n"\n' > "$bin/sha256sum"; chmod +x "$bin/sha256sum"
  ln -s "$(command -v shasum)" "$bin/shasum"
  for lib in "$HOOKS_DIR/lib/deps.sh" "$CODEX_HOOKS_DIR/lib/deps.sh"; do
    run env PATH="$bin" "$BASH" -c '. "$1"; _se_stop_sha256_text "$2"' _ "$lib" "$text"
    [ "$status" -eq 0 ] && [ "$output" = "$expected" ] || { echo "shasum fallback bytes: $output"; return 1; }
  done
}

@test "receipt store is private: directory 0700, receipt 0600, one per worktree and harness" {
  seed_ruff
  run_stop claude
  run_stop codex
  local dir="$TRELLIS_HOME/state/stop-receipts"
  [ "$(stat -c '%a' "$dir" 2>/dev/null || stat -f '%Lp' "$dir")" = 700 ]
  [ "$(receipt_files | wc -l | tr -d ' ')" -eq 2 ]
  local f
  for f in "$dir"/*.claude "$dir"/*.codex; do
    [ "$(stat -c '%a' "$f" 2>/dev/null || stat -f '%Lp' "$f")" = 600 ]
    head -1 "$f" | grep -Eq '^trellis-stop-pass v1 [0-9a-f]{64}$'
  done
}

@test "a changed tracked file forces a rerun" {
  seed_ruff
  git -C "$PROJECT_DIR" add app.py
  git -C "$PROJECT_DIR" commit -qm app
  echo 'x = 2' > "$PROJECT_DIR/app.py"
  run_stop claude
  [ "$(calls ruff)" -eq 1 ]
  echo 'x = 3' > "$PROJECT_DIR/app.py"
  run_stop claude
  [ "$status" -eq 0 ]
  [ "$(calls ruff)" -eq 2 ]
  run reused
  [ "$status" -eq 1 ]
}

@test "a new untracked file forces a rerun" {
  seed_ruff
  run_stop claude
  echo 'y = 1' > "$PROJECT_DIR/other.py"
  run_stop claude
  [ "$(calls ruff)" -eq 2 ]
}

@test "an index-only change forces a rerun" {
  seed_ruff
  git -C "$PROJECT_DIR" add app.py
  git -C "$PROJECT_DIR" commit -qm app
  echo 'x = 2' > "$PROJECT_DIR/app.py"
  run_stop claude
  [ "$(calls ruff)" -eq 1 ]
  # Same bytes on disk, now staged: only the index moved.
  git -C "$PROJECT_DIR" add app.py
  run_stop claude
  [ "$(calls ruff)" -eq 2 ]
}

@test "a HEAD change forces a rerun" {
  seed_ruff
  run_stop claude
  git -C "$PROJECT_DIR" commit -q --allow-empty -m moved
  run_stop claude
  [ "$(calls ruff)" -eq 2 ]
}

@test "a check-argv change forces a rerun" {
  seed_ruff
  make_fake_tool mypy
  make_fake_tool pytest
  touch "$PROJECT_DIR/test_changed.py"
  printf '[tool.mypy]\n' > "$PROJECT_DIR/pyproject.toml"
  printf '.venv/\n' > "$PROJECT_DIR/.gitignore"
  run_stop claude
  [ "$(calls mypy)" -eq 1 ]
  # An ignored project venv takes precedence: the tree fingerprint is
  # unchanged, the planned mypy command is not.
  mkdir -p "$PROJECT_DIR/.venv/bin"
  fake_script "$PROJECT_DIR/.venv/bin/mypy" venv-mypy ''
  run_stop claude
  [ "$status" -eq 0 ]
  [ "$(calls venv-mypy)" -eq 1 ]
  [ "$(calls ruff)" -eq 2 ]
}

@test "a tool-version change forces a rerun" {
  seed_ruff
  run_stop claude
  [ "$(calls ruff)" -eq 1 ]
  make_fake_tool ruff 2
  run_stop claude
  [ "$(calls ruff)" -eq 2 ]
}

@test "a steering environment change forces a rerun" {
  seed_ruff
  run_stop claude
  run_stop claude PROCESS_GATE_FORCE_ROOT=1
  [ "$(calls ruff)" -eq 2 ]
}

@test "a failure is never reused: it blocks again and writes no receipt" {
  seed_ruff
  printf 3 > "$FAKE_STATE/ruff.exit"
  printf 'boom' > "$FAKE_STATE/ruff.out"
  run_stop claude
  [ "$status" -eq 2 ]
  [ "$(printf '%s' "$output" | jq -r '.reason')" = "lint (ruff): boom" ]
  [ -z "$(receipt_files)" ]
  # Not a repeat on the same file set, which would escape (B-ESC).
  rm -f "$PROJECT_DIR/.claude/.fail-counter"
  run_stop claude
  [ "$status" -eq 2 ]
  [ "$(calls ruff)" -eq 2 ]
  [ -z "$(receipt_files)" ]
}

@test "a failure on the Codex adapter is never reused either" {
  seed_ruff
  printf 3 > "$FAKE_STATE/ruff.exit"
  run_stop codex
  [ "$(printf '%s' "$output" | jq -r '.decision')" = block ]
  rm -f "$PROJECT_DIR/.codex/.fail-counter"
  run_stop codex
  [ "$(printf '%s' "$output" | jq -r '.decision')" = block ]
  [ "$(calls ruff)" -eq 2 ]
  [ -z "$(receipt_files)" ]
}

# Interrupt the real wrapper only after its active check has started. An
# interrupted pass must not publish a reusable receipt; a subsequent complete
# check must run, earn one, and then actually be reused.
assert_interrupted_check_is_not_reused() {
  local h="$1" hook pid i rc started=0
  seed_ruff
  cat > "$FAKE_BIN/ruff" <<'EOF'
#!/usr/bin/perl
if (@ARGV && $ARGV[0] eq '--version') { print "ruff 1\n"; exit 0 }
open(my $c, '>>', "$ENV{FAKE_STATE}/calls") or die $!;
print $c "ruff @ARGV\n"; close $c;
unless (-e "$ENV{FAKE_STATE}/allow-finish") {
  open(my $s, '>', "$ENV{FAKE_STATE}/started") or die $!; close $s;
  while (1) { select(undef, undef, undef, 0.1) }
}
EOF
  chmod +x "$FAKE_BIN/ruff"
  hook="$(hook_for "$h")"
  printf 'changed after prompt\n' >> "$PROJECT_DIR/app.py"
  env ${HOOK_ENV_UNSET[@]+"${HOOK_ENV_UNSET[@]}"} PATH="$FAKE_BIN:$PATH" CLAUDE_PROJECT_DIR="$PROJECT_DIR" \
    CODEX_PROJECT_DIR="$PROJECT_DIR" PROCESS_GATE_NO_RECEIPTS=1 FAKE_STATE="$FAKE_STATE" \
    bash "$hook" <<< '{"session_id":"interrupted"}' > "$BATS_TEST_TMPDIR/interrupted-output" 2>&1 &
  pid=$!
  for (( i = 0; i < 300; i++ )); do
    if [ -e "$FAKE_STATE/started" ]; then started=1; break; fi
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
  done
  if [ "$started" -ne 1 ]; then
    kill -TERM "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    echo "$h: active check did not start"
    return 1
  fi
  kill -TERM "$pid" || { wait "$pid" 2>/dev/null || true; return 1; }
  if wait "$pid"; then rc=0; else rc=$?; fi
  [ "$rc" -eq 143 ] || { echo "$h: interrupted wrapper exit $rc"; return 1; }
  [ "$(calls ruff)" -eq 1 ] || { echo "$h: interrupted check did not run"; return 1; }
  [ -z "$(receipt_files)" ] || { echo "$h: interrupted check wrote a pass receipt"; return 1; }
  : > "$FAKE_STATE/allow-finish"
  run_stop_with_session "$h" retry-after-interrupt
  [ "$status" -eq 0 ] || { echo "$h: retry failed: $output"; return 1; }
  [ "$(calls ruff)" -eq 2 ] || { echo "$h: interrupted run was reused"; return 1; }
  run_stop_with_session "$h" reuse-after-interrupt
  [ "$status" -eq 0 ] && reused || { echo "$h: complete retry did not earn reuse: $output"; return 1; }
  [ "$(calls ruff)" -eq 2 ]
}

@test "T28 interrupted active Claude check cannot earn a reusable receipt" {
  assert_interrupted_check_is_not_reused claude
}

@test "T28 interrupted active Codex check cannot earn a reusable receipt" {
  assert_interrupted_check_is_not_reused codex
}

assert_unsafe_receipt_refused() {
  local harness="$1" defect="$2" dir="$TRELLIS_HOME/state/stop-receipts" file
  seed_ruff
  run_stop "$harness"; [ "$status" -eq 0 ] && [ "$(calls ruff)" -eq 1 ]
  run_stop "$harness"; [ "$status" -eq 0 ] && reused && [ "$(calls ruff)" -eq 1 ] || { echo "initial reuse failed: $output"; return 1; }
  file="$dir/$(receipt_files)"
  case "$defect" in
    hardlink) ln "$file" "$BATS_TEST_TMPDIR/receipt-link" ;;
    directory) chmod 755 "$dir" ;;
    *) return 1 ;;
  esac
  run_stop "$harness"
  [ "$status" -eq 0 ] && ! reused && [ "$(calls ruff)" -eq 2 ] || { echo "$harness/$defect: unsafe store reused: $output"; return 1; }
}
@test "T28 Claude refuses a hard-linked pass receipt" { assert_unsafe_receipt_refused claude hardlink; }
@test "T28 Codex refuses a hard-linked pass receipt" { assert_unsafe_receipt_refused codex hardlink; }
@test "T28 Claude refuses a permissive receipt directory" { assert_unsafe_receipt_refused claude directory; }
@test "T28 Codex refuses a permissive receipt directory" { assert_unsafe_receipt_refused codex directory; }

@test "a receipt with group/other bits, a symlinked receipt or a wrong key is ignored" {
  seed_ruff
  run_stop claude
  local f; f="$TRELLIS_HOME/state/stop-receipts/$(receipt_files)"
  chmod 644 "$f"
  run_stop claude
  [ "$(calls ruff)" -eq 2 ]
  # The rerun replaced it with a private receipt.
  run_stop claude
  [ "$(calls ruff)" -eq 2 ]
  cp "$f" "$BATS_TEST_TMPDIR/copy"
  rm "$f"
  ln -s "$BATS_TEST_TMPDIR/copy" "$f"
  run_stop claude
  [ "$(calls ruff)" -eq 3 ]
  run_stop claude
  [ "$(calls ruff)" -eq 3 ]
  # Rewrite in place (same inode, still 0600) with another key.
  { printf 'trellis-stop-pass v1 %064d\n' 0; tail -n +2 "$f"; } > "$BATS_TEST_TMPDIR/forged"
  cat "$BATS_TEST_TMPDIR/forged" > "$f"
  [ "$(stat -c '%a' "$f" 2>/dev/null || stat -f '%Lp' "$f")" = 600 ]
  run_stop claude
  [ "$(calls ruff)" -eq 4 ]
}

@test "the first planned failure blocks even when a later check fails sooner" {
  seed_ruff
  seed_go_lint
  printf 1 > "$FAKE_STATE/ruff.sleep"
  printf 1 > "$FAKE_STATE/ruff.exit"
  printf 'RUFF' > "$FAKE_STATE/ruff.out"
  printf 1 > "$FAKE_STATE/golangci-lint.exit"
  printf 'GOLANGCI' > "$FAKE_STATE/golangci-lint.out"
  run_stop claude
  [ "$status" -eq 2 ]
  # The deferred go test is named after the failure.
  [ "$(printf '%s' "$output" | jq -r '.reason')" = $'lint (ruff): RUFF\nstop-verify: tests deferred to the push gate, not run at Stop: go test.' ]
}

@test "a decisive failure stops the checks still running; none outlives the hook" {
  seed_ruff
  seed_go_lint
  printf 1 > "$FAKE_STATE/ruff.exit"
  printf 30 > "$FAKE_STATE/golangci-lint.sleep"
  local start=$SECONDS
  run_stop claude FAKE_DONE=1
  [ "$status" -eq 2 ]
  [ $((SECONDS - start)) -lt 20 ]
  printf '%s' "$output" | jq -e '.reason | startswith("lint (ruff)")' >/dev/null
  sleep 1
  [ ! -e "$FAKE_STATE/golangci-lint.done" ]
  run pgrep -f "$FAKE_BIN/golangci-lint"
  [ "$status" -eq 1 ]
}

# The job shells die at once on TERM, but a check may shut down slowly (a
# linter that forwards TERM and waits for its child). The hook returns only once every
# signalled check has exited, so nothing is left even with no grace period.
@test "a check that exits slowly on TERM is gone when the hook returns" {
  local harness
  seed_ruff
  seed_go_lint
  printf 1 > "$FAKE_STATE/ruff.exit"
  printf 30 > "$FAKE_STATE/golangci-lint.sleep"
  perl -0pi -e 's/^(my \(\$n, \$s\))/\$SIG{TERM} = sub { select(undef, undef, undef, 1.5); exit 143 };\n$1/m' "$FAKE_BIN/golangci-lint"
  grep -q 'SIG{TERM}' "$FAKE_BIN/golangci-lint"
  for harness in claude codex; do
    run_stop "$harness" FAKE_DONE=1
    if [ "$harness" = claude ]; then [ "$status" -eq 2 ]; else [ "$status" -eq 0 ]; fi
    printf '%s' "$output" | grep -q 'lint (ruff)' || { echo "$harness: $output"; false; }
    run pgrep -f "$FAKE_BIN/golangci-lint"
    [ "$status" -eq 1 ] || { echo "$harness: golangci-lint outlived the hook: $output"; false; }
    [ ! -e "$FAKE_STATE/golangci-lint.done" ]
  done
}

@test "independent checks run concurrently" {
  seed_ruff
  seed_go_lint
  printf golangci-lint > "$FAKE_STATE/ruff.meet"
  printf ruff > "$FAKE_STATE/golangci-lint.meet"
  run_stop claude
  [ "$status" -eq 0 ]
  [ "$(calls ruff)" -eq 1 ]
  [ "$(calls golangci-lint)" -eq 1 ]
  # Each saw the other start before it finished. One after the other, the
  # first would wait out its 60 seconds alone and leave no mark.
  [ -e "$FAKE_STATE/ruff.met" ]
  [ -e "$FAKE_STATE/golangci-lint.met" ]
}

@test "a stop_checks.fast value in .trellis.json is never named or run" {
  seed_npm_test
  make_fake_tool fasttest
  # Committed, on a fetched origin/main, and in the working tree: none of it
  # can add an agent-chosen command to Stop.
  printf '%s\n' '{"schema_version":1,"project_id":"fixture","stop_checks":{"fast":"fasttest"}}' > "$PROJECT_DIR/.trellis.json"
  # The host config names another project only; the repo cannot add one.
  write_host_fast fasttest /elsewhere/project
  git -C "$PROJECT_DIR" add .trellis.json
  git -C "$PROJECT_DIR" commit -qm manifest
  git init -q --bare "$BATS_TEST_TMPDIR/origin.git"
  git -C "$PROJECT_DIR" remote add origin "$BATS_TEST_TMPDIR/origin.git"
  git --git-dir="$BATS_TEST_TMPDIR/origin.git" fetch -q "$PROJECT_DIR" +HEAD:refs/heads/main
  git -C "$PROJECT_DIR" fetch -q origin
  run_stop claude
  [ "$status" -eq 0 ]
  [ "$(calls fasttest)" -eq 0 ]
  [ "$(calls npm)" -eq 0 ]
  note | grep -qx 'stop-verify: tests deferred to the push gate, not run at Stop: package test script.'
}

# write_host_fast <command> [root] [mode] — projects.<root>.stop_checks.fast in
# the sandbox TRELLIS_HOME config.json, inside a private 0700 directory.
write_host_fast() {
  write_host_config "$(jq -nc --arg r "${2:-$PROJECT_DIR}" --arg c "$1" '{projects: {($r): {stop_checks: {fast: $c}}}}')" "${3:-600}"
}

# write_host_config <json text> [mode]
write_host_config() {
  mkdir -p "$TRELLIS_HOME"
  chmod 700 "$TRELLIS_HOME"
  printf '%s\n' "$1" > "$TRELLIS_HOME/config.json"
  chmod "${2:-600}" "$TRELLIS_HOME/config.json"
}

note() {
  printf '%s' "$output" | jq -r '.additionalContext // .systemMessage // empty'
}

@test "a host stop_checks.fast is named as retired and never runs (both adapters)" {
  seed_npm_test
  make_fake_tool fasttest
  write_host_fast fasttest
  printf 4 > "$FAKE_STATE/fasttest.exit"
  run_stop claude
  [ "$status" -eq 0 ]
  note | grep -qx 'stop-verify: tests deferred to the push gate, not run at Stop: package test script.'
  note | grep -qxF 'stop-verify: stop_checks.fast (fasttest) is retired and never runs: the push gate runs only tracked commands, so cover it with PROCESS_GATE_TEST_CMD.'
  run_stop codex
  [ "$status" -eq 0 ]
  printf '%s' "$output" | jq -e '.decision == null' >/dev/null
  note | grep -qx 'stop-verify: tests deferred to the push gate, not run at Stop: package test script.'
  note | grep -qxF 'stop-verify: stop_checks.fast (fasttest) is retired and never runs: the push gate runs only tracked commands, so cover it with PROCESS_GATE_TEST_CMD.'
  [ "$(calls fasttest)" -eq 0 ]
  [ "$(calls npm)" -eq 0 ]
}

@test "the host entry is keyed by the main checkout: a linked worktree names it, another root's does not apply" {
  seed_npm_test
  make_fake_tool fasttest
  write_host_fast fasttest /elsewhere/project
  run_stop claude
  [ "$status" -eq 0 ]
  ! note | grep -q 'stop_checks.fast'
  write_host_fast fasttest
  git -C "$PROJECT_DIR" add package.json app.js
  git -C "$PROJECT_DIR" commit -qm seed
  local wt="$BATS_TEST_TMPDIR/linked"
  git -C "$PROJECT_DIR" worktree add -q "$wt"
  wt="$(cd "$wt" && pwd -P)"
  echo 'x = 2' > "$wt/app.js"
  run env ${HOOK_ENV_UNSET[@]+"${HOOK_ENV_UNSET[@]}"} PATH="$FAKE_BIN:$PATH" CLAUDE_PROJECT_DIR="$wt" PROCESS_GATE_NO_RECEIPTS=1 \
    FAKE_STATE="$FAKE_STATE" bash -c 'cd "$1" && bash "$2" <<< "{}"' _ "$wt" "$HOOKS_DIR/stop-verify.sh"
  [ "$status" -eq 0 ]
  note | grep -q 'stop_checks.fast (fasttest)'
  [ "$(calls fasttest)" -eq 0 ]
  [ "$(calls npm)" -eq 0 ]
}

@test "a host config that is loose, symlinked or in a writable directory is ignored and says so" {
  seed_npm_test
  make_fake_tool fasttest
  local case_ n=0
  for case_ in mode:644 mode:620 mode:700 dir:770 dir:702 symlink; do
    write_host_fast fasttest
    case "$case_" in
      mode:*) chmod "${case_#mode:}" "$TRELLIS_HOME/config.json" ;;
      dir:*) chmod "${case_#dir:}" "$TRELLIS_HOME" ;;
      symlink)
        mkdir -p "$BATS_TEST_TMPDIR/real" && chmod 700 "$BATS_TEST_TMPDIR/real"
        mv "$TRELLIS_HOME/config.json" "$BATS_TEST_TMPDIR/real/config.json"
        ln -s "$BATS_TEST_TMPDIR/real/config.json" "$TRELLIS_HOME/config.json" ;;
    esac
    n=$((n + 1))
    echo "x = $n" > "$PROJECT_DIR/app.js"
    run_stop claude
    [ "$status" -eq 0 ] || { echo "$case_: $output"; false; }
    [ "$(calls fasttest)" -eq 0 ] || { echo "$case_ ran the fast suite"; false; }
    [ "$(calls npm)" -eq 0 ] || { echo "$case_ ran the package test script"; false; }
    note | grep -q 'stop_checks.fast ignored: TRELLIS_HOME config.json must be a regular file you own with mode 0600 or stricter' \
      || { echo "$case_: $output"; false; }
    rm -f "$TRELLIS_HOME/config.json"
    chmod 700 "$TRELLIS_HOME"
  done
  write_host_fast fasttest
  chmod 644 "$TRELLIS_HOME/config.json"
  echo 'x = codex' > "$PROJECT_DIR/app.js"
  run_stop codex
  [ "$(calls fasttest)" -eq 0 ]
  note | grep -q 'stop_checks.fast ignored'
  ! note | grep -q 'stop_checks.fast (fasttest)'
}

@test "a host config owned by another uid is ignored; an inherited EUID changes nothing" {
  write_host_fast fasttest
  local lib uid
  uid="$(id -u)"
  for lib in "$HOOKS_DIR/lib/deps.sh" "$CODEX_HOOKS_DIR/lib/deps.sh"; do
    run bash -c '. "$1"; _se_stop_fast_config "$2" "$3"' _ "$lib" "$PROJECT_DIR" "$((uid + 1))"
    [ "$status" -eq 2 ] && [ -z "$output" ] || { echo "$lib foreign: $status $output"; false; }
    run bash -c '. "$1"; _se_stop_fast_config "$2" "$3"' _ "$lib" "$PROJECT_DIR" "$uid"
    [ "$status" -eq 0 ] && [ "$output" = fasttest ] || { echo "$lib own: $status $output"; false; }
  done
  # The hook passes no uid, so perl's $> decides. A spoofed EUID in the
  # environment (bash would honour it) neither grants nor revokes trust.
  seed_npm_test
  make_fake_tool fasttest
  run_stop claude EUID=0
  [ "$status" -eq 0 ]
  note | grep -q 'stop_checks.fast (fasttest)'
  echo 'x = 2' > "$PROJECT_DIR/app.js"
  run_stop codex EUID="$((uid + 1))"
  note | grep -q 'stop_checks.fast (fasttest)'
  [ "$(calls fasttest)" -eq 0 ]
  [ "$(calls npm)" -eq 0 ]
}

@test "a malformed host value or unreadable config is reported and still nothing runs" {
  seed_npm_test
  make_fake_tool fasttest
  local r="$PROJECT_DIR" cfg n=0
  for cfg in \
    "{\"projects\":{\"$r\":{\"stop_checks\":{\"fast\":3}}}}" \
    "{\"projects\":{\"$r\":{\"stop_checks\":{\"fast\":\"\"}}}}" \
    "{\"projects\":{\"$r\":{\"stop_checks\":{\"fast\":\"a\\nb\"}}}}" \
    "{\"projects\":{\"$r\":{\"stop_checks\":\"fasttest\"}}}" \
    "{\"projects\":[{\"stop_checks\":{\"fast\":\"fasttest\"}}]}" \
    "{stop_checks: not json"; do
    write_host_config "$cfg"
    n=$((n + 1))
    echo "x = $n" > "$PROJECT_DIR/app.js"
    run_stop claude
    [ "$status" -eq 0 ] || { echo "$cfg: $output"; false; }
    [ "$(calls fasttest)" -eq 0 ] || { echo "$cfg ran the fast suite"; false; }
    [ "$(calls npm)" -eq 0 ] || { echo "$cfg ran the package test script"; false; }
    note | grep -q 'stop_checks.fast in TRELLIS_HOME config.json is unreadable or malformed' || { echo "$cfg: $output"; false; }
  done
}

@test "a named fast command never runs and Stop writes no pass receipt (both adapters)" {
  seed_npm_test
  make_fake_tool fasttest
  write_host_fast fasttest
  run_stop claude
  run_stop claude
  run_stop codex
  run_stop codex
  [ "$status" -eq 0 ]
  [ "$(calls fasttest)" -eq 0 ]
  local out="$output"
  run grep -q 'checks reused, not re-run' <<< "$out"
  [ "$status" -eq 1 ]
  [ -z "$(receipt_files)" ]
}

@test "a change to a gitignored file or a new ignored directory forces a rerun" {
  seed_ruff
  printf '.env\nbuild/\n' > "$PROJECT_DIR/.gitignore"
  git -C "$PROJECT_DIR" add .gitignore
  git -C "$PROJECT_DIR" commit -qm ignore
  echo 'TOKEN=a' > "$PROJECT_DIR/.env"
  run_stop claude
  run_stop claude
  [ "$(calls ruff)" -eq 1 ]
  echo 'TOKEN=b' > "$PROJECT_DIR/.env"
  run_stop claude
  [ "$(calls ruff)" -eq 2 ]
  # Git lists no empty directory, so the new ignored directory holds a file.
  mkdir "$PROJECT_DIR/build"
  echo generated > "$PROJECT_DIR/build/out.py"
  run_stop claude
  [ "$(calls ruff)" -eq 3 ]
  # A file one level inside the ignored directory counts too.
  echo regenerated > "$PROJECT_DIR/build/out.py"
  run_stop claude
  [ "$(calls ruff)" -eq 4 ]
  run_stop claude
  [ "$(calls ruff)" -eq 4 ]
}

@test "a cache-named directory is an input: a change inside it forces a rerun (both adapters)" {
  seed_ruff
  printf '.ruff_cache/\n.mypy_cache/\n__pycache__/\n' > "$PROJECT_DIR/.gitignore"
  local h d
  for h in claude codex; do
    for d in .ruff_cache .mypy_cache __pycache__; do
      : > "$FAKE_STATE/calls"
      mkdir -p "$PROJECT_DIR/$d"
      printf 'ok\n' > "$PROJECT_DIR/$d/input"
      run_stop "$h"
      run_stop "$h"
      [ "$(calls ruff)" -eq 1 ] || { echo "$h $d: no reuse"; false; }
      printf 'bad\n' > "$PROJECT_DIR/$d/input"
      run_stop "$h"
      [ "$(calls ruff)" -eq 2 ] || { echo "$h $d: a cache input change was reused"; false; }
    done
  done
}

@test "a check that rewrites a cache earns no receipt until the cache settles" {
  seed_ruff
  printf '.ruff_cache/\n' > "$PROJECT_DIR/.gitignore"
  fake_script "$FAKE_BIN/ruff" ruff 'mkdir ".ruff_cache";
unless (-f "$ENV{FAKE_STATE}/settled") { my $r = int rand 1e9; open(my $f, ">", ".ruff_cache/run-$r") or die; print $f "$r\n" }'
  run_stop claude
  [ -z "$(receipt_files)" ]
  touch "$FAKE_STATE/settled"
  run_stop claude
  run_stop claude
  [ "$(calls ruff)" -eq 2 ]
  reused
}

@test "a .pytest_cache rewritten with the same content keeps reuse; new content does not" {
  seed_ruff
  printf '.pytest_cache/\n' > "$PROJECT_DIR/.gitignore"
  fake_script "$FAKE_BIN/ruff" ruff 'mkdir $_ for ".pytest_cache", ".pytest_cache/v", ".pytest_cache/v/cache";
open(my $f, ">", ".pytest_cache/v/cache/nodeids") or die; print $f "[]\n";'
  run_stop claude
  run_stop claude
  run_stop claude
  [ "$(calls ruff)" -eq 2 ]
  reused
  printf '{"t::x": true}\n' > "$PROJECT_DIR/.pytest_cache/v/cache/lastfailed"
  run_stop claude
  [ "$(calls ruff)" -eq 3 ]
}

# fake_reads_input <file> [perl code] — ruff passes only while the ignored
# input it reads holds "ok", like a test that loads configuration from it,
# then runs [perl code].
fake_reads_input() {
  fake_script "$FAKE_BIN/ruff" ruff "open(my \$f, '<', '$1') or exit 7; exit 7 unless <\$f> eq \"ok\\n\"; ${2:-}"
}

@test "an in-place edit deep inside an ignored directory forces a rerun (both adapters)" {
  local h
  for h in claude codex; do
    : > "$FAKE_STATE/calls"
    seed_ruff
    printf 'build/\n' > "$PROJECT_DIR/.gitignore"
    mkdir -p "$PROJECT_DIR/build/deep"
    printf 'ok\n' > "$PROJECT_DIR/build/deep/input"
    fake_reads_input "$PROJECT_DIR/build/deep/input"
    run_stop "$h"
    run_stop "$h"
    [ "$(calls ruff)" -eq 1 ]
    printf 'no\n' > "$PROJECT_DIR/build/deep/input"
    run_stop "$h"
    [ "$(calls ruff)" -eq 2 ]
    printf '%s' "$output" | jq -e '.decision == "block"' >/dev/null
    printf 'ok\n' > "$PROJECT_DIR/build/deep/input"
  done
}

@test "an ignored input changed while the checks run earns no receipt (both adapters)" {
  local h
  for h in claude codex; do
    : > "$FAKE_STATE/calls"
    rm -rf "$TRELLIS_HOME/state/stop-receipts"
    seed_ruff
    printf '.env\n' > "$PROJECT_DIR/.gitignore"
    printf 'ok\n' > "$PROJECT_DIR/.env"
    # The check consumes .env, then something rewrites it.
    fake_reads_input "$PROJECT_DIR/.env" "open(my \$w, '>', '$PROJECT_DIR/.env') or die; print \$w 'no';"
    run_stop "$h"
    [ "$status" -eq 0 ]
    [ -z "$(receipt_files)" ]
    run_stop "$h"
    [ "$(calls ruff)" -eq 2 ]
    run reused
    [ "$status" -eq 1 ]
  done
}

@test "an application environment variable change forces a rerun (both adapters)" {
  local h
  for h in claude codex; do
    : > "$FAKE_STATE/calls"
    seed_ruff
    run_stop "$h" FEATURE_SWITCH=ok
    run_stop "$h" FEATURE_SWITCH=ok
    [ "$(calls ruff)" -eq 1 ]
    run_stop "$h" FEATURE_SWITCH=bad
    [ "$(calls ruff)" -eq 2 ]
  done
}

@test "harness and agent variables are bound too: SSH_AUTH_SOCK, CLAUDE_CODE_*, CODEX_*, HC_* (both adapters)" {
  local h v
  for h in claude codex; do
    for v in SSH_AUTH_SOCK SSH_AGENT_PID CLAUDE_CODE_SESSION_ID CODEX_THREAD_ID HC_TERMINAL_ID CLAUDE_EFFORT; do
      : > "$FAKE_STATE/calls"
      seed_ruff
      run_stop "$h" "$v=ok"
      run_stop "$h" "$v=ok"
      [ "$(calls ruff)" -eq 1 ] || { echo "$h $v: no reuse"; false; }
      run_stop "$h" "$v=bad"
      [ "$(calls ruff)" -eq 2 ] || { echo "$h $v: a change was reused"; false; }
    done
  done
}

@test "a launcher outside the worktree that is not a package manager is never reused (both adapters)" {
  local h outside="$BATS_TEST_TMPDIR/outside-bin" impl="$BATS_TEST_TMPDIR/impl"
  mkdir -p "$outside"
  printf 'pass\n' > "$impl"
  # A stable launcher whose behavior lives in an implementation it cannot be
  # seen to depend on (a console script, a version-manager shim).
  cat > "$outside/ruff" <<EOF
#!/usr/bin/env bash
printf 'ruff %s\n' "\$*" >> "\$FAKE_STATE/calls"
[ "\$(cat "$impl")" = pass ] || exit 7
EOF
  chmod +x "$outside/ruff"
  printf '' > "$PROJECT_DIR/ruff.toml"
  echo 'x = 1' > "$PROJECT_DIR/app.py"
  for h in claude codex; do
    : > "$FAKE_STATE/calls"
    printf 'pass\n' > "$impl"
    run_stop "$h" PATH="$outside:$PATH"
    run_stop "$h" PATH="$outside:$PATH"
    [ "$status" -eq 0 ]
    [ "$(calls ruff)" -eq 2 ]
    printf 'fail\n' > "$impl"
    run_stop "$h" PATH="$outside:$PATH"
    [ "$(calls ruff)" -eq 3 ]
    printf '%s' "$output" | jq -e '.decision == "block"' >/dev/null
  done
  [ -z "$(receipt_files)" ]
}

# pnpm_shim <9|11> <shim> <target> <NODE_PATH> — a node_modules/.bin shim
# byte for byte as pnpm writes it (8 writes the 9 shape), running <target>
# (relative to the shim's directory) through node.
pnpm_shim() {
  local cyg tail=""
  if [ "$1" = 9 ]; then
    cyg='    *CYGWIN*) basedir=`cygpath -w "$basedir"`;;'
  else
    cyg='    *CYGWIN*|*MINGW*|*MSYS*)
        if command -v cygpath > /dev/null 2>&1; then
            basedir=`cygpath -w "$basedir"`
        fi
    ;;'
    tail="# cmd-shim-target=$(cd "$(dirname "$2")/$(dirname "$3")" && pwd -P)/${3##*/}"$'\n'
  fi
  {
    printf '%s\n' '#!/bin/sh' 'basedir=$(dirname "$(echo "$0" | sed -e '"'"'s,\\,/,g'"'"')")' '' \
      'case `uname` in' "$cyg" 'esac' '' 'if [ -z "$NODE_PATH" ]; then'
    printf '  export NODE_PATH="%s"\nelse\n  export NODE_PATH="%s:$NODE_PATH"\nfi\n' "$4" "$4"
    printf 'if [ -x "$basedir/node" ]; then\n  exec "$basedir/node"  "$basedir/%s" "$@"\nelse\n  exec node  "$basedir/%s" "$@"\nfi\n' "$3" "$3"
    printf '%s' "$tail"
  } > "$2"
  chmod +x "$2"
}

# seed_pnpm_tsc — a TypeScript project whose tsc is pnpm's shim layout, and a
# native interpreter first on PATH as $SHIM_NODE_BIN/node. Its fixture entry
# point returns the input inventory when Stop asks for it.
seed_pnpm_tsc() {
  export SHIM_NODE_BIN="$BATS_TEST_TMPDIR/nodebin"
  PNPM_PKG="$PROJECT_DIR/node_modules/.pnpm/typescript@5.0.0/node_modules"
  mkdir -p "$SHIM_NODE_BIN" "$PROJECT_DIR/node_modules/.bin" "$PNPM_PKG/typescript/bin"
  printf 'node_modules/\n' > "$PROJECT_DIR/.gitignore"
  printf '{}\n' > "$PROJECT_DIR/tsconfig.json"
  echo 'export const x = 1;' > "$PROJECT_DIR/app.ts"
  cat > "$PNPM_PKG/typescript/bin/tsc" <<'EOF'
#!/usr/bin/perl
use Cwd qw(abs_path);
my $entry = abs_path($0);
$entry =~ s{/node_modules/.*}{};
print "$entry/app.ts\n" if grep { $_ eq "--listFilesOnly" } @ARGV;
EOF
  cp /usr/bin/perl "$SHIM_NODE_BIN/node"
  PNPM_NP="$PNPM_PKG/typescript/node_modules:$PNPM_PKG:$PROJECT_DIR/node_modules/.pnpm/node_modules"
  make_fake_tool npx
}

@test "a real pnpm shim (pnpm 8 to 11) is bound whole: replacing node in place reruns" {
  local v h
  seed_pnpm_tsc
  for v in 9 11; do
    pnpm_shim "$v" "$PROJECT_DIR/node_modules/.bin/tsc" ../.pnpm/typescript@5.0.0/node_modules/typescript/bin/tsc "$PNPM_NP"
    for h in claude codex; do
      cp /usr/bin/perl "$SHIM_NODE_BIN/node.new" && mv "$SHIM_NODE_BIN/node.new" "$SHIM_NODE_BIN/node"
      run_stop "$h" PATH="$FAKE_BIN:$SHIM_NODE_BIN:$PATH"
      [ "$status" -eq 0 ]
      run_stop "$h" PATH="$FAKE_BIN:$SHIM_NODE_BIN:$PATH"
      [ "$status" -eq 0 ]
      reused || { echo "pnpm $v $h: the shim refused reuse: $output"; false; }
      # Same path, same bytes, a new file: what an in-place upgrade looks like.
      cp /usr/bin/perl "$SHIM_NODE_BIN/node.new" && mv "$SHIM_NODE_BIN/node.new" "$SHIM_NODE_BIN/node"
      run_stop "$h" PATH="$FAKE_BIN:$SHIM_NODE_BIN:$PATH"
      run reused
      [ "$status" -eq 1 ] || { echo "pnpm $v $h: a replaced node was reused"; false; }
    done
  done
  [ "$(calls npx)" -eq 0 ]
}

# never_reused <what> — two Stops per adapter, neither second one reused.
never_reused() {
  local h
  for h in claude codex; do
    run_stop "$h" PATH="$FAKE_BIN:$SHIM_NODE_BIN:$PATH"
    [ "$status" -eq 0 ] || { echo "$1 ($h) failed: $output"; return 1; }
    run_stop "$h" PATH="$FAKE_BIN:$SHIM_NODE_BIN:$PATH"
    [ "$status" -eq 0 ] || { echo "$1 ($h) failed: $output"; return 1; }
    if reused; then echo "$1 ($h) was reused"; return 1; fi
  done
}

# seed_bypass — seed_pnpm_tsc, the exact pnpm 9 shim as tsc (reused, as a
# control), and the outside inputs the bypass shapes below reach for.
seed_bypass() {
  seed_pnpm_tsc
  SHIM="$PROJECT_DIR/node_modules/.bin/tsc"
  SHIM_T=../.pnpm/typescript@5.0.0/node_modules/typescript/bin/tsc
  RUFF_IMPL=$(type -P true)
  export RUFF_LIB="$BATS_TEST_TMPDIR/lib.sh" RUFF_CMD=: RUFF_IMPL RUFF_DIR="$BATS_TEST_TMPDIR"
  printf ':\n' > "$RUFF_LIB"
  pnpm_shim 9 "$SHIM" "$SHIM_T" "$PNPM_NP"
  run_stop claude PATH="$FAKE_BIN:$SHIM_NODE_BIN:$PATH"
  run_stop claude PATH="$FAKE_BIN:$SHIM_NODE_BIN:$PATH"
  reused || { echo "the exact shim refused reuse: $output"; return 1; }
}

# shim_plus <line> — the exact shim with <line> before its exec block.
shim_plus() {
  pnpm_shim 9 "$SHIM" "$SHIM_T" "$PNPM_NP"
  LINE="$1" perl -0pi -e 's/^(if \[ -x )/$ENV{LINE}\n$1/m' "$SHIM"
  grep -qF "$1" "$SHIM"
}

@test "tree shell is never parsed: a shim with a sourced file, eval or a dynamic assignment is never reused" {
  local line
  seed_bypass
  for line in '. "$RUFF_LIB"' 'eval "$RUFF_CMD"' 'read -r x < "$RUFF_LIB"' 'printf -v x %s "$RUFF_CMD"'; do
    shim_plus "$line"
    never_reused "the shim plus $line"
  done
}

@test "tree shell is never parsed: a shell under a name no list knows is never reused" {
  seed_bypass
  ln -s /bin/sh "$SHIM_NODE_BIN/fakesh"
  printf '#!%s\nexit 0\n' "$SHIM_NODE_BIN/fakesh" > "$SHIM"
  never_reused 'an unlisted interpreter'
}

@test "tree shell is never parsed: a command word that is not a plain exec is never reused" {
  local body
  seed_bypass
  for body in '"$RUFF_IMPL" --version' '"exec" "$RUFF_IMPL"' 'ex\ec "$RUFF_IMPL"'; do
    printf '#!/bin/sh\n%s\n' "$body" > "$SHIM"
    never_reused "$body"
  done
}

@test "tree shell is never parsed: a cd before the exec, or the shim linked from another directory, is never reused" {
  seed_bypass
  shim_plus 'cd "$RUFF_DIR"'
  never_reused 'the shim plus a cd'
  mkdir -p "$PROJECT_DIR/node_modules/tools"
  rm "$SHIM"
  pnpm_shim 9 "$PROJECT_DIR/node_modules/tools/tsc" "$SHIM_T" "$PNPM_NP"
  ln -s ../tools/tsc "$SHIM"
  never_reused 'a shim linked from another directory'
}

@test "a pnpm shim is bound only through an absolute path in its own directory" {
  local lib
  seed_pnpm_tsc
  pnpm_shim 11 "$PROJECT_DIR/node_modules/.bin/tsc" ../.pnpm/typescript@5.0.0/node_modules/typescript/bin/tsc "$PNPM_NP"
  for lib in "$HOOKS_DIR/lib/deps.sh" "$CODEX_HOOKS_DIR/lib/deps.sh"; do
    run bash -c '. "$1"; shift; PATH="$SHIM_NODE_BIN:$PATH" _se_tool_closure "$@" | cut -f1' _ "$lib" "$PROJECT_DIR" "$PROJECT_DIR/node_modules/.bin/tsc"
    [ "$output" = tree ]
    run bash -c 'cd "$2" && . "$1" && PATH="$SHIM_NODE_BIN:$PATH" _se_tool_closure "$2" node_modules/.bin/tsc | cut -f1' _ "$lib" "$PROJECT_DIR"
    [ "$output" = interpreter ]
    # A NODE_PATH entry outside the worktree is not bound code.
    pnpm_shim 11 "$PROJECT_DIR/node_modules/.bin/tsc" ../.pnpm/typescript@5.0.0/node_modules/typescript/bin/tsc "$BATS_TEST_TMPDIR"
    run bash -c '. "$1"; shift; PATH="$SHIM_NODE_BIN:$PATH" _se_tool_closure "$@" | cut -f1' _ "$lib" "$PROJECT_DIR" "$PROJECT_DIR/node_modules/.bin/tsc"
    [ "$output" = interpreter ]
    pnpm_shim 11 "$PROJECT_DIR/node_modules/.bin/tsc" ../.pnpm/typescript@5.0.0/node_modules/typescript/bin/tsc "$PNPM_NP"
  done
}

@test "a pnpm shim reached by a path with a byte outside the plain set is never bound" {
  local lib top="$BATS_TEST_TMPDIR/proj"
  mkdir -p "$top/node_modules/.bin" "$top/node_modules/.pnpm/t@1/node_modules/t/bin" "$BATS_TEST_TMPDIR/nodebin"
  top=$(cd "$top" && pwd -P)
  cp "$(type -P true)" "$BATS_TEST_TMPDIR/nodebin/node"
  printf '#!/usr/bin/env node\n' > "$top/node_modules/.pnpm/t@1/node_modules/t/bin/t"
  pnpm_shim 11 "$top/node_modules/.bin/t" ../.pnpm/t@1/node_modules/t/bin/t "$top/node_modules/.pnpm/node_modules"
  # The shim turns \ into / when it computes $basedir; Perl would not.
  ln -s node_modules/.bin "$top/we\ird"
  for lib in "$HOOKS_DIR/lib/deps.sh" "$CODEX_HOOKS_DIR/lib/deps.sh"; do
    run bash -c '. "$1"; shift; PATH="$BATS_TEST_TMPDIR/nodebin:$PATH" _se_tool_closure "$@" | cut -f1' _ "$lib" "$top" "$top/node_modules/.bin/t"
    [ "$output" = tree ] || { echo "${lib#"$BATS_TEST_DIRNAME"/}: the plain path is not bound: $output"; false; }
    run bash -c '. "$1"; shift; PATH="$BATS_TEST_TMPDIR/nodebin:$PATH" _se_tool_closure "$@" | cut -f1' _ "$lib" "$top" "$top/we\ird/t"
    [ "$output" = interpreter ] || { echo "${lib#"$BATS_TEST_DIRNAME"/}: $output"; false; }
  done
}

@test "an environment variable that selects code refuses reuse; memory and warning NODE_OPTIONS keep it" {
  seed_ruff
  local module="$BATS_TEST_TMPDIR/preload.cjs" empty="$BATS_TEST_TMPDIR/empty.sh" h e n=0
  printf 'module.exports = {};\n' > "$module"
  : > "$empty"
  for h in claude codex; do
    : > "$FAKE_STATE/calls"
    run_stop "$h" NODE_OPTIONS="--max-old-space-size=4096 --no-warnings"
    run_stop "$h" NODE_OPTIONS="--max-old-space-size=4096 --no-warnings"
    [ "$status" -eq 0 ]
    [ "$(calls ruff)" -eq 1 ] || { echo "$h: memory and warning flags refused reuse"; false; }
  done
  # Each names code outside the key: the same text could select new bytes.
  : > "$FAKE_STATE/calls"
  for e in "NODE_OPTIONS=--require=$module" "NODE_OPTIONS=--max-old-space-size=4096 -r $module" \
           "NODE_OPTIONS=--import=$module" "NODE_PATH=$BATS_TEST_TMPDIR" "PYTHONPATH=$BATS_TEST_TMPDIR" \
           "RUBYOPT=-r$module" "PERL5LIB=$BATS_TEST_TMPDIR" "LD_PRELOAD=$module" "BASH_ENV=$empty"; do
    for h in claude codex; do
      run_stop "$h" "$e"
      run_stop "$h" "$e"
      [ "$status" -eq 0 ]
      n=$((n + 2))
      [ "$(calls ruff)" -eq "$n" ] || { echo "$h: reused with $e"; false; }
    done
  done
}

@test "the Cargo, Rust, Go and Git variable families refuse reuse, but for a short list that selects no code" {
  seed_ruff
  local e n=0
  # Paths to trusted caches or code, wrappers and flags: never reused.
  for e in "GOPATH=$BATS_TEST_TMPDIR" "GOCACHE=$BATS_TEST_TMPDIR" "GOMODCACHE=$BATS_TEST_TMPDIR" "GOWORK=off" \
           "GOTOOLCHAIN=local" "CARGO_HOME=$BATS_TEST_TMPDIR" "CARGO_TARGET_DIR=$BATS_TEST_TMPDIR" \
           "CARGO_ENCODED_RUSTFLAGS=-Cx" "RUSTDOCFLAGS=-Zx" "RUSTC_BOOTSTRAP=1" "GIT_SSH_COMMAND=ssh" "GIT_EDITOR=vim"; do
    run_stop claude "$e"
    run_stop claude "$e"
    [ "$status" -eq 0 ]
    n=$((n + 2))
    [ "$(calls ruff)" -eq "$n" ] || { echo "reused with $e"; false; }
  done
  # Display, targets and modes, bound by their text: reused.
  for e in CARGO_TERM_COLOR=always GOOS=darwin GOPROXY=direct GIT_EDITOR=true GOOGLE_CLOUD_PROJECT=x GIT_OPTIONAL_LOCKS=0; do
    run_stop claude "$e"
    run_stop claude "$e"
    [ "$status" -eq 0 ]
    n=$((n + 1))
    [ "$(calls ruff)" -eq "$n" ] || { echo "$e refused reuse"; false; }
  done
  # Stop clears Git's config routing before any check, as the gate does, so
  # it neither reaches a check nor changes the key: the last pass is reused.
  for e in "GIT_CONFIG_GLOBAL=$BATS_TEST_TMPDIR/gitconfig" GIT_CONFIG_NOSYSTEM=1; do
    run_stop claude "$e"
    run_stop claude "$e"
    [ "$status" -eq 0 ]
    [ "$(calls ruff)" -eq "$n" ] || { echo "$e reached the reuse key"; false; }
  done
}

# Stop runs no cargo command; go vet is the toolchain check it keeps.
@test "a Go check is never reused, even as a script the closure could bind" {
  make_fake_tool go
  printf 'module x\n' > "$PROJECT_DIR/go.mod"
  git -C "$PROJECT_DIR" add go.mod
  git -C "$PROJECT_DIR" commit -qm go
  printf 'package x\n' > "$PROJECT_DIR/main.go"
  run_stop claude
  run_stop claude
  [ "$status" -eq 0 ]
  [ "$(calls go)" -ge 2 ] || { echo "go: no check ran"; false; }
  run reused
  [ "$status" -eq 1 ] || { echo "go was reused"; false; }
  [ -z "$(receipt_files)" ]
}

@test "a native program that is not a listed interpreter is never reused" {
  seed_ruff
  cp "$(type -P true)" "$FAKE_BIN/ruff"
  run_stop claude
  run_stop claude
  [ "$status" -eq 0 ]
  run reused
  [ "$status" -eq 1 ] || { echo "a native ruff was reused"; false; }
  [ -z "$(receipt_files)" ]
}

@test "the environment is read raw: a name bash cannot list is bound, an exported function refuses reuse" {
  seed_ruff
  run_stop claude 'a.b=1'
  run_stop claude 'a.b=1'
  [ "$(calls ruff)" -eq 1 ]
  run_stop claude 'a.b=2'
  [ "$(calls ruff)" -eq 2 ] || { echo "a change to a.b was reused"; false; }
  # Any exported function, whatever its name, could stand in for a program
  # some check runs.
  helper() { :; }
  export -f helper
  run_stop claude
  run_stop claude
  export -fn helper
  [ "$status" -eq 0 ]
  run reused
  [ "$status" -eq 1 ] || { echo "reused with an exported function"; false; }
}

@test "a #! line is read whole: past 256 bytes, or with no newline in 4096, a hidden word refuses reuse" {
  local pad
  seed_ruff
  pad=$(printf '%300s' '')
  { printf '#!/usr/bin/perl%s-w\n' "$pad"; tail -n +2 "$FAKE_BIN/ruff"; } > "$FAKE_BIN/ruff.new"
  mv "$FAKE_BIN/ruff.new" "$FAKE_BIN/ruff" && chmod +x "$FAKE_BIN/ruff"
  run_stop claude
  run_stop claude
  [ "$status" -eq 0 ]
  [ "$(calls ruff)" -eq 2 ] || { echo "a word past 256 bytes of the #! line was reused"; false; }
  # No newline in 4096 bytes: the line cannot be read whole (macOS will not
  # even run it, Linux reads its first 256 bytes), so it binds nothing.
  pad=$(printf '%5000s' '')
  { printf '#!/usr/bin/perl%s\n' "$pad"; tail -n +2 "$FAKE_BIN/ruff"; } > "$FAKE_BIN/ruff.new"
  mv "$FAKE_BIN/ruff.new" "$FAKE_BIN/ruff" && chmod +x "$FAKE_BIN/ruff"
  local lib
  for lib in "$HOOKS_DIR/lib/deps.sh" "$CODEX_HOOKS_DIR/lib/deps.sh"; do
    run bash -c '. "$1"; shift; _se_tool_closure "$@" | cut -f1' _ "$lib" "$PROJECT_DIR" "$FAKE_BIN/ruff"
    [ "$output" = interpreter ] || { echo "${lib#"$BATS_TEST_DIRNAME"/}: a #! line with no newline in 4096 bytes is $output"; false; }
  done
}

@test "vitest's results cache is bound by file list and failed flags, not durations" {
  seed_ruff
  printf 'node_modules/\n' > "$PROJECT_DIR/.gitignore"
  local d="$PROJECT_DIR/node_modules/.vite/vitest/da39a3ee5e6b4b0d3255bfef95601890afd80709" h
  mkdir -p "$d"
  results() { printf '{"version":"4.1.10","results":[%s]}' "$1" > "$d/results.json"; }
  local a='[":a.test.ts",{"duration":10.5,"failed":false}]' b='[":b.test.ts",{"duration":3,"failed":false}]'
  for h in claude codex; do
    : > "$FAKE_STATE/calls"
    results "$a,$b"
    run_stop "$h"
    run_stop "$h"
    [ "$(calls ruff)" -eq 1 ] || { echo "$h: no reuse"; false; }
    # Durations and order only: kept.
    results '[":b.test.ts",{"duration":4.25,"failed":false}],[":a.test.ts",{"duration":99,"failed":false}]'
    run_stop "$h"
    [ "$(calls ruff)" -eq 1 ] || { echo "$h: a duration change refused reuse"; false; }
    results '[":a.test.ts",{"duration":10.5,"failed":true}],'"$b"
    run_stop "$h"
    [ "$(calls ruff)" -eq 2 ] || { echo "$h: a failed flag change was reused"; false; }
    results "$a"
    run_stop "$h"
    [ "$(calls ruff)" -eq 3 ] || { echo "$h: a removed entry was reused"; false; }
    results "$a,$b,"'[":c.test.ts",{"duration":1,"failed":false}]'
    run_stop "$h"
    [ "$(calls ruff)" -eq 4 ] || { echo "$h: an added entry was reused"; false; }
  done
  for bad in 'not json' '{"version":"4","results":{}}' '{"version":"4","results":[[":a",{"failed":"no"}]]}' \
             '{"version":"4","results":[[":a",{"failed":false,"retry":1}]]}'; do
    printf '%s' "$bad" > "$d/results.json"
    : > "$FAKE_STATE/calls"
    run_stop claude
    run_stop claude
    [ "$(calls ruff)" -eq 2 ] || { echo "unrecognised results.json was reused: $bad"; false; }
  done
}

@test "vitest's file list cannot be forged by a name holding a record separator" {
  seed_ruff
  printf 'node_modules/\n' > "$PROJECT_DIR/.gitignore"
  local d="$PROJECT_DIR/node_modules/.vite/vitest/hash" h
  mkdir -p "$d"
  for h in claude codex; do
    : > "$FAKE_STATE/calls"
    printf '%s' '{"version":"4","results":[[":a",{"duration":1,"failed":false}],[":b",{"duration":1,"failed":false}]]}' > "$d/results.json"
    run_stop "$h"
    run_stop "$h"
    [ "$(calls ruff)" -eq 1 ] || { echo "$h: no reuse"; false; }
    # One entry whose name spells the two records above, joined by a tab and
    # a newline: another file list, so another key.
    printf '%s' '{"version":"4","results":[[":a\t0\n:b",{"duration":1,"failed":false}]]}' > "$d/results.json"
    run_stop "$h"
    [ "$(calls ruff)" -eq 2 ] || { echo "$h: a one-entry list that serialises like two entries was reused"; false; }
  done
  # A number for a name or version is not what vitest writes: refused.
  for bad in '{"version":"4","results":[[1,{"failed":false}]]}' '{"version":4,"results":[[":a",{"failed":false}]]}'; do
    printf '%s' "$bad" > "$d/results.json"
    : > "$FAKE_STATE/calls"
    run_stop claude
    run_stop claude
    [ "$(calls ruff)" -eq 2 ] || { echo "unrecognised results.json was reused: $bad"; false; }
  done
}

@test "an ignored link into a release payload binds that release; elsewhere under TRELLIS_HOME it refuses reuse" {
  seed_ruff
  local rel="$TRELLIS_HOME/releases/1.0.0" case_
  mkdir -p "$rel/payload/core-rules" "$rel/other" "$TRELLIS_HOME/state/x" "$TRELLIS_HOME/releases/2.0.0/payload"
  printf '{"version":"1.0.0"}\n' > "$rel/release.json"
  printf '.trellis/\n' > "$PROJECT_DIR/.gitignore"
  git -C "$PROJECT_DIR" add .gitignore
  git -C "$PROJECT_DIR" commit -qm ignore
  mkdir -p "$PROJECT_DIR/.trellis"
  ln -s "$rel/payload" "$PROJECT_DIR/.trellis/runtime"
  run_stop claude
  run_stop claude
  [ "$(calls ruff)" -eq 1 ] || { echo "a payload link refused reuse"; false; }
  # Another release.json behind the same link text: another release.
  printf '{"version":"1.0.0","rebuilt":true}\n' > "$rel/release.json"
  run_stop claude
  [ "$(calls ruff)" -eq 2 ] || { echo "a changed release.json was reused"; false; }
  for case_ in "$rel/other" "$rel" "$TRELLIS_HOME/state/x" "$TRELLIS_HOME/releases/2.0.0/payload"; do
    rm "$PROJECT_DIR/.trellis/runtime"
    ln -s "$case_" "$PROJECT_DIR/.trellis/runtime"
    : > "$FAKE_STATE/calls"
    run_stop claude
    run_stop claude
    [ "$(calls ruff)" -eq 2 ] || { echo "${case_#$TRELLIS_HOME/} was reused"; false; }
  done
}

_r2_l2_probe_reuse() {
  local harness="$1"
  printf 'node_modules/\n' > "$PROJECT_DIR/.gitignore"
  printf 'export default [];\n' > "$PROJECT_DIR/eslint.config.js"
  printf 'export const value = 1;\n' > "$PROJECT_DIR/app.js"
  mkdir -p "$PROJECT_DIR/node_modules/.bin"
  cat > "$PROJECT_DIR/node_modules/.bin/eslint" <<'EOF'
#!/usr/bin/perl
if (@ARGV && $ARGV[0] eq "--version") {
  exit 9 if -e "$ENV{FAKE_STATE}/probe-fails";
  print "eslint 9\n"; exit 0;
}
open(my $calls, ">>", "$ENV{FAKE_STATE}/calls") or die;
print $calls "eslint @ARGV\n"; close $calls;
EOF
  chmod +x "$PROJECT_DIR/node_modules/.bin/eslint"
  # Prove this precise local-tool fixture is actually eligible for reuse.
  run_stop "$harness"; [ "$status" -eq 0 ]; [ "$(calls eslint)" -eq 1 ]
  run_stop "$harness"; [ "$status" -eq 0 ]; reused; [ "$(calls eslint)" -eq 1 ]
  # Only the external probe result changes. Without the refusal, the second
  # broken-probe Stop reuses the first one's receipt under the empty version.
  : > "$FAKE_STATE/probe-fails"
  run_stop "$harness"; [ "$status" -eq 0 ]; [ "$(calls eslint)" -eq 2 ]
  run_stop "$harness"; [ "$status" -eq 0 ]; [ "$(calls eslint)" -eq 3 ]
  [[ "$output" != *'checks reused'* ]] || false
  [[ "$output" == *'eslint version probe failed'* ]] || false
}

@test "R2 L2: Claude failed ESLint probes cannot reuse an otherwise reusable pass" {
  _r2_l2_probe_reuse claude
}

@test "R2 L2: Codex failed ESLint probes cannot reuse an otherwise reusable pass" {
  _r2_l2_probe_reuse codex
}

@test "tsc and eslint run from node_modules/.bin with the npx argv, and reuse" {
  local real_npx
  real_npx=$(command -v npx) || skip "npx is not installed"
  printf 'node_modules/\n' > "$PROJECT_DIR/.gitignore"
  printf '{}\n' > "$PROJECT_DIR/tsconfig.json"
  printf 'export default [];\n' > "$PROJECT_DIR/eslint.config.js"
  echo 'export const x = 1;' > "$PROJECT_DIR/app.ts"
  mkdir -p "$PROJECT_DIR/node_modules/.bin"
  make_fake_tool tsc 1 "$PROJECT_DIR/node_modules/.bin"
  make_fake_tool eslint 9 "$PROJECT_DIR/node_modules/.bin"
  # npx itself must not run: a wrapper logs any call before handing over.
  printf '#!/usr/bin/env bash\nprintf "npx %%s\\n" "$*" >> "$FAKE_STATE/calls"\nexec %q "$@"\n' "$real_npx" > "$FAKE_BIN/npx"
  chmod +x "$FAKE_BIN/npx"
  printf 'app.ts(1,1): error TS1005\n' > "$FAKE_STATE/tsc.out"
  printf 2 > "$FAKE_STATE/tsc.exit"
  run_stop claude
  [ "$status" -eq 2 ]
  local direct="$output"
  [ "$(calls npx)" -eq 0 ]
  local direct_calls; direct_calls=$(grep '^tsc ' "$FAKE_STATE/calls")
  # The npx form, run by hand: same argv reaches tsc, same output.
  : > "$FAKE_STATE/calls"
  run bash -c 'cd "$1" && PATH="$2:$PATH" FAKE_STATE="$3" "$4" --no-install tsc --noEmit' _ "$PROJECT_DIR" "$FAKE_BIN" "$FAKE_STATE" "$real_npx"
  [ "$status" -eq 2 ]
  [ "$(grep '^tsc ' "$FAKE_STATE/calls")" = "$direct_calls" ]
  # npx adds its own "npm notice run ..." lines; the tool's output is the same.
  local tool_out; tool_out=$(printf '%s\n' "$output" | grep -v '^npm notice ')
  [ "$(printf '%s' "$direct" | jq -r .reason)" = "typecheck (tsc): $tool_out" ] \
    || { echo "direct: $direct"; echo "npx: $output"; false; }
  # Passing, the direct form reuses; eslint got the same argv as under npx.
  rm "$FAKE_STATE/tsc.exit" "$FAKE_STATE/tsc.out"
  : > "$FAKE_STATE/calls"
  run_stop claude
  run_stop claude
  [ "$status" -eq 0 ]
  reused
  [ "$(grep -c '^eslint \. --quiet$' "$FAKE_STATE/calls")" -eq 1 ]
  [ "$(calls npx)" -eq 0 ]
}

@test "with no node_modules/.bin copy inside the worktree, tsc keeps the npx form and is never reused" {
  printf 'node_modules/\n' > "$PROJECT_DIR/.gitignore"
  printf '{}\n' > "$PROJECT_DIR/tsconfig.json"
  echo 'export const x = 1;' > "$PROJECT_DIR/app.ts"
  # Dependencies are installed, but no tsc under node_modules/.bin here.
  mkdir -p "$PROJECT_DIR/node_modules/left-pad"
  make_fake_tool npx
  run_stop claude
  run_stop claude
  [ "$status" -eq 0 ]
  [ "$(grep -c '^npx --no-install tsc --noEmit$' "$FAKE_STATE/calls")" -eq 2 ]
  [ -z "$(receipt_files)" ]
}

@test "an outside program without a #! line, or a tree script with an outside script interpreter, is never reused" {
  local h outside="$BATS_TEST_TMPDIR/outside-bin" impl="$BATS_TEST_TMPDIR/impl"
  mkdir -p "$outside"
  printf '' > "$PROJECT_DIR/ruff.toml"
  echo 'x = 1' > "$PROJECT_DIR/app.py"
  # Executable text with no #!: bash runs it itself (ENOEXEC fallback).
  cat > "$outside/ruff" <<EOF
printf 'ruff %s\n' "\$*" >> "\$FAKE_STATE/calls"
. "$impl"
EOF
  chmod +x "$outside/ruff"
  for h in claude codex; do
    : > "$FAKE_STATE/calls"
    printf 'return 0\n' > "$impl"
    run_stop "$h" PATH="$outside:$PATH"
    run_stop "$h" PATH="$outside:$PATH"
    [ "$status" -eq 0 ]
    [ "$(calls ruff)" -eq 2 ] || { echo "$h: a no-#! outside program was reused"; false; }
    printf 'return 7\n' > "$impl"
    run_stop "$h" PATH="$outside:$PATH"
    printf '%s' "$output" | jq -e '.decision == "block"' >/dev/null
  done
  # A tree program whose #! interpreter has a listed name but is a script
  # outside the worktree.
  rm "$outside/ruff"
  printf '#!/bin/sh\nexec /usr/bin/perl "$@"\n' > "$outside/perl"
  chmod +x "$outside/perl"
  fake_script "$FAKE_BIN/ruff" ruff ''
  perl -pi -e 's{^#!/usr/bin/perl$}{#!/usr/bin/env perl} if $. == 1' "$FAKE_BIN/ruff"
  : > "$FAKE_STATE/calls"
  run_stop claude PATH="$FAKE_BIN:$outside:$PATH"
  run_stop claude PATH="$FAKE_BIN:$outside:$PATH"
  [ "$status" -eq 0 ]
  [ "$(calls ruff)" -eq 2 ] || { echo "a script-interpreted tree program was reused"; false; }
  [ -z "$(receipt_files)" ]
}

@test "ignored symlinks: a chain or .. escape to an outside file, an outside text file, a dangling link or .git/ refuses reuse" {
  seed_ruff
  local out="$BATS_TEST_TMPDIR/outside" case_ n=0
  mkdir -p "$out"
  printf 'ok\n' > "$out/input"
  printf '.alias\n.up\n.text\n.dangle\n.gitlink\n' > "$PROJECT_DIR/.gitignore"
  git -C "$PROJECT_DIR" add .gitignore
  git -C "$PROJECT_DIR" commit -qm ignore
  for case_ in chain dotdot text dangle git; do
    rm -f "$PROJECT_DIR/bridge" "$PROJECT_DIR/.alias" "$PROJECT_DIR/.up" "$PROJECT_DIR/.text" "$PROJECT_DIR/.dangle" "$PROJECT_DIR/.gitlink"
    case "$case_" in
      # An untracked in-worktree bridge to an outside directory, and an
      # ignored link through it: lexically inside, physically outside.
      chain) ln -s "$out" "$PROJECT_DIR/bridge"; ln -s bridge/input "$PROJECT_DIR/.alias" ;;
      dotdot) ln -s "../${out##*/}/input" "$PROJECT_DIR/.up" ;;
      text) ln -s "$out/input" "$PROJECT_DIR/.text" ;;
      dangle) ln -s "$out/missing" "$PROJECT_DIR/.dangle" ;;
      git) ln -s .git/config "$PROJECT_DIR/.gitlink" ;;
    esac
    : > "$FAKE_STATE/calls"
    run_stop claude
    run_stop claude
    [ "$status" -eq 0 ] || { echo "$case_: $output"; false; }
    [ "$(calls ruff)" -eq 2 ] || { echo "$case_ was reused"; false; }
  done
}

@test "ignored symlinks: an outside native binary is bound by identity, an inside target by its physical path" {
  seed_ruff
  local bin="$BATS_TEST_TMPDIR/bin" h
  mkdir -p "$bin"
  cp "$(command -v ls)" "$bin/py1"
  cp "$(command -v cat)" "$bin/py2"
  printf 'one\n' > "$PROJECT_DIR/a.txt"
  printf 'two\n' > "$PROJECT_DIR/b.txt"
  printf '.venv/\n' > "$PROJECT_DIR/.gitignore"
  mkdir -p "$PROJECT_DIR/.venv/bin"
  ln -s "$bin/py1" "$PROJECT_DIR/.venv/bin/python"
  # An ignored link that reaches a worktree file through an outside hop.
  ln -s "$bin/hop" "$PROJECT_DIR/.venv/bin/data"
  for h in claude codex; do
    : > "$FAKE_STATE/calls"
    rm -f "$bin/hop"
    ln -s "$PROJECT_DIR/a.txt" "$bin/hop"
    run_stop "$h"
    run_stop "$h"
    [ "$(calls ruff)" -eq 1 ] || { echo "$h: a native interpreter or inside link refused reuse"; false; }
    # The binary behind the same link text is replaced in place.
    cp "$bin/py2" "$bin/py1.new" && mv "$bin/py1.new" "$bin/py1"
    run_stop "$h"
    [ "$(calls ruff)" -eq 2 ] || { echo "$h: a replaced native target was reused"; false; }
    cp "$(command -v ls)" "$bin/py1.new" && mv "$bin/py1.new" "$bin/py1"
    run_stop "$h"
    run_stop "$h"
    [ "$(calls ruff)" -eq 3 ]
    # Same link text, another unchanged worktree file behind the outside hop.
    rm "$bin/hop" && ln -s "$PROJECT_DIR/b.txt" "$bin/hop"
    run_stop "$h"
    [ "$(calls ruff)" -eq 4 ] || { echo "$h: a retargeted chain was reused"; false; }
  done
}

_r3_l8_mutation_during_check() {
  local harness="$1" receipt before after
  printf 'initial = 1;\n' > "$PROJECT_DIR/flag-later.py"
  git -C "$PROJECT_DIR" add flag-later.py
  git -C "$PROJECT_DIR" commit -qm tracked
  seed_ruff
  cat > "$FAKE_BIN/ruff" <<'EOF'
#!/usr/bin/perl
if (@ARGV && $ARGV[0] eq "--version") { print "ruff 1\n"; exit 0 }
open(my $calls, ">>", "$ENV{FAKE_STATE}/calls") or die;
print $calls "ruff @ARGV\n"; close $calls;
if (-e "$ENV{FAKE_STATE}/mutate-index") {
  system("git", "update-index", "--assume-unchanged", "flag-later.py") == 0 or die;
  open(my $f, ">>", "flag-later.py") or die; print $f "changed during check\n"; close $f;
}
EOF
  chmod +x "$FAKE_BIN/ruff"
  # Negative control: the exact fixture can earn and reuse a pass receipt.
  run_stop "$harness"; [ "$status" -eq 0 ]; [ "$(calls ruff)" -eq 1 ]
  run_stop "$harness"; [ "$status" -eq 0 ]; reused; [ "$(calls ruff)" -eq 1 ]
  receipt="$TRELLIS_HOME/state/stop-receipts/$(receipt_files | head -1)"
  before=$(shasum -a 256 "$receipt")
  # Force a new check; it hides another edited file with an index flag.
  : > "$FAKE_STATE/mutate-index"
  printf 'x = 2\n' > "$PROJECT_DIR/app.py"
  run_stop "$harness"; [ "$status" -eq 0 ]; [ "$(calls ruff)" -eq 2 ]
  after=$(shasum -a 256 "$receipt")
  [ "$after" = "$before" ] || { echo 'a hidden mid-check edit earned a new pass receipt'; false; }
}

@test "R3 L8: Claude index flag created by a check cannot earn a pass receipt" {
  _r3_l8_mutation_during_check claude
}

@test "R3 L8: Codex index flag created by a check cannot earn a pass receipt" {
  _r3_l8_mutation_during_check codex
}

@test "a tree that changes while the checks run earns no receipt" {
  seed_ruff
  # The fake rewrites a tracked-candidate file mid-run.
  fake_script "$FAKE_BIN/ruff" ruff 'open(my $f, ">", "generated.py") or die; print $f "z = ", int rand 1e9, "\n";'
  run_stop claude
  [ "$status" -eq 0 ]
  [ -z "$(receipt_files)" ]
}

# --- incremental fingerprint (stop-verify) ------------------------------------

fp() { bash -c '. "$1"; _se_tree_fingerprint "$2" "$3"' _ "$HOOKS_DIR/lib/deps.sh" "$PROJECT_DIR" "${1:-}"; }

@test "the cached fingerprint equals the uncached one and never hides a same-size edit" {
  local cache="$BATS_TEST_TMPDIR/fp-cache"
  echo 'aaaa' > "$PROJECT_DIR/a.txt"
  echo 'bbbb' > "$PROJECT_DIR/b.txt"
  # Back-date both files so they are old enough to be cached.
  touch -t 202001010000 "$PROJECT_DIR/a.txt" "$PROJECT_DIR/b.txt"
  sleep 3
  local plain cached
  plain=$(fp)
  cached=$(fp "$cache")
  [ "$plain" = "$cached" ]
  [ "$(grep -c $'\ta.txt$' "$cache")" -eq 1 ]
  [ "$(fp "$cache")" = "$plain" ]
  # Same size, same mtime: only ctime and content differ.
  echo 'cccc' > "$PROJECT_DIR/a.txt"
  touch -t 202001010000 "$PROJECT_DIR/a.txt"
  [ "$(fp "$cache")" = "$(fp)" ]
  [ "$(fp "$cache")" != "$plain" ]
}

@test "a matching cache entry is used, a cache with group/other bits is not" {
  local cache="$BATS_TEST_TMPDIR/fp-cache"
  echo 'aaaa' > "$PROJECT_DIR/a.txt"
  sleep 3
  local plain; plain=$(fp)
  fp "$cache" >/dev/null
  # Forge the cached blob id: a consulted cache now changes the hash.
  sed -i.bak $'s/\t[0-9a-f]*\ta.txt$/\t0000000000000000000000000000000000000000\ta.txt/' "$cache"
  rm -f "$cache.bak"
  [ "$(fp "$cache")" != "$plain" ]
  sed -i.bak $'s/\t[0-9a-f]*\ta.txt$/\t0000000000000000000000000000000000000000\ta.txt/' "$cache"
  rm -f "$cache.bak"
  chmod 644 "$cache"
  [ "$(fp "$cache")" = "$plain" ]
}

# --- round 4 ------------------------------------------------------------------

@test "a #! interpreter that is a script in the tree, named like a listed one, is never reused" {
  seed_ruff
  # A perl first on PATH, in the tree, that hands over to the real one.
  printf '#!/bin/sh\nexec /usr/bin/perl "$@"\n' > "$FAKE_BIN/perl"
  chmod +x "$FAKE_BIN/perl"
  perl -pi -e 's{^#!/usr/bin/perl$}{#!/usr/bin/env perl} if $. == 1' "$FAKE_BIN/ruff"
  run_stop claude
  run_stop claude
  [ "$status" -eq 0 ]
  [ "$(calls ruff)" -eq 2 ] || { echo "a script perl in the tree was reused"; false; }
}

@test "a pnpm shim whose \$basedir/node is a script is never reused" {
  seed_pnpm_tsc
  pnpm_shim 9 "$PROJECT_DIR/node_modules/.bin/tsc" ../.pnpm/typescript@5.0.0/node_modules/typescript/bin/tsc "$PNPM_NP"
  printf '#!/bin/sh\nexit 0\n' > "$PROJECT_DIR/node_modules/.bin/node"
  chmod +x "$PROJECT_DIR/node_modules/.bin/node"
  never_reused 'a script as $basedir/node'
}

@test "a symlink that leaves the worktree is never reused, untracked or tracked, nor one into left-out hook state" {
  local out="$BATS_TEST_TMPDIR/outside"
  seed_ruff
  mkdir -p "$out"
  printf 'x = 1\n' > "$out/target.py"
  ln -s "$out/target.py" "$PROJECT_DIR/linked.py"
  run_stop claude
  run_stop claude
  [ "$status" -eq 0 ]
  [ "$(calls ruff)" -eq 2 ] || { echo "an untracked link out of the worktree was reused"; false; }
  git -C "$PROJECT_DIR" add linked.py
  git -C "$PROJECT_DIR" commit -qm link
  run_stop claude
  run_stop claude
  [ "$(calls ruff)" -eq 4 ] || { echo "a tracked link out of the worktree was reused"; false; }
  git -C "$PROJECT_DIR" rm -q linked.py
  git -C "$PROJECT_DIR" commit -qm unlink
  mkdir -p "$PROJECT_DIR/.claude"
  # Hook state the hook itself leaves alone, so the link never dangles.
  printf '1\n' > "$PROJECT_DIR/.claude/session-surgical"
  ln -s .claude/session-surgical "$PROJECT_DIR/state-link"
  run_stop claude
  run_stop claude
  [ "$(calls ruff)" -eq 6 ] || { echo "a link into hook state the fingerprint leaves out was reused"; false; }
}

@test "a program path outside the plain bytes, or an empty or relative PATH entry, is never reused" {
  local p
  seed_ruff
  mkdir -p "$FAKE_BIN/we\ird"
  mv "$FAKE_BIN/ruff" "$FAKE_BIN/we\ird/ruff"
  run_stop claude PATH="$FAKE_BIN/we\ird:$PATH"
  run_stop claude PATH="$FAKE_BIN/we\ird:$PATH"
  [ "$status" -eq 0 ]
  [ "$(calls ruff)" -eq 2 ] || { echo "a program path with a backslash was reused"; false; }
  mv "$FAKE_BIN/we\ird/ruff" "$FAKE_BIN/ruff"
  for p in ":$FAKE_BIN:$PATH" "$FAKE_BIN::$PATH" "$FAKE_BIN:$PATH:" "bin:$FAKE_BIN:$PATH" "$FAKE_BIN/./x:$FAKE_BIN:$PATH"; do
    : > "$FAKE_STATE/calls"
    run env ${HOOK_ENV_UNSET[@]+"${HOOK_ENV_UNSET[@]}"} PATH="$p" CLAUDE_PROJECT_DIR="$PROJECT_DIR" PROCESS_GATE_NO_RECEIPTS=1 FAKE_STATE="$FAKE_STATE" \
      /bin/bash "$HOOKS_DIR/stop-verify.sh" <<< '{}'
    run env ${HOOK_ENV_UNSET[@]+"${HOOK_ENV_UNSET[@]}"} PATH="$p" CLAUDE_PROJECT_DIR="$PROJECT_DIR" PROCESS_GATE_NO_RECEIPTS=1 FAKE_STATE="$FAKE_STATE" \
      /bin/bash "$HOOKS_DIR/stop-verify.sh" <<< '{}'
    [ "$status" -eq 0 ]
    [ "$(calls ruff)" -eq 2 ] || { echo "reused with PATH=$p"; false; }
  done
}

@test "variables that relocate code or config refuse reuse, set even empty for the XDG homes; a short safe list keeps it" {
  local e n=0
  seed_ruff
  for e in XDG_CONFIG_HOME= XDG_CACHE_HOME=/x LOCALAPPDATA=/x COREPACK_HOME= COREPACK_ENV_FILE=/x \
           PYTHONPYCACHEPREFIX=/x PYTHONWARNINGS=ignore::x.W MYPY_CONFIG_FILE=/x MYPYPATH=/x PYTEST_ADDOPTS=-x \
           PYTEST_PLUGINS=x NODE_COMPILE_CACHE=/x NODE_EXTRA_CA_CERTS=/x ENV=/x ZDOTDIR=/x PERL_X=1 RUBYX=1 \
           TS_NODE_PROJECT=/x VIRTUAL_ENV=/x; do
    run_stop claude "$e"
    run_stop claude "$e"
    [ "$status" -eq 0 ]
    n=$((n + 2))
    [ "$(calls ruff)" -eq "$n" ] || { echo "reused with $e"; false; }
  done
  mkdir -p "$PROJECT_DIR/.venv"
  for e in NODE_ENV=test PYTHONUNBUFFERED=1 COREPACK_ENABLE_AUTO_PIN=0 "VIRTUAL_ENV=$PROJECT_DIR/.venv"; do
    run_stop claude "$e"
    run_stop claude "$e"
    n=$((n + 1))
    [ "$(calls ruff)" -eq "$n" ] || { echo "$e refused reuse"; false; }
  done
}

@test "an ignored path holding a tab or newline is never digested" {
  local lib
  printf 'build/\n' > "$PROJECT_DIR/.gitignore"
  mkdir -p "$PROJECT_DIR/build"
  printf 'x\n' > "$PROJECT_DIR/build/a"$'\t'"b"
  for lib in "$HOOKS_DIR/lib/deps.sh" "$CODEX_HOOKS_DIR/lib/deps.sh"; do
    run bash -c '. "$1"; _se_ignored_digest "$2"' _ "$lib" "$PROJECT_DIR"
    [ "$status" -ne 0 ] || { echo "${lib#"$BATS_TEST_DIRNAME"/}: digested a path with a tab"; false; }
  done
}

@test "a perl setting refuses reuse before any perl runs, even one that makes the policing perl report clean" {
  local lib="$BATS_TEST_TMPDIR/perl-lib"
  seed_ruff
  mkdir -p "$lib"
  # Loaded into every perl: one with a single directory argument (the
  # environment check) exits 1, which reads as "nothing relocates".
  printf '%s\n' 'package Ex;' 'sub import { CORE::exit(1) if $0 eq "-e" && @ARGV == 1 && -d $ARGV[0] }' '1;' > "$lib/Ex.pm"
  run_stop claude PERL5OPT="-I$lib -MEx"
  run_stop claude PERL5OPT="-I$lib -MEx"
  [ "$status" -eq 0 ]
  [ "$(calls ruff)" -eq 2 ] || { echo "reused under a PERL5OPT that silences the check"; false; }
}

@test "a directory matched by a hook-state glob refuses reuse; a file it matches is left out" {
  seed_ruff
  mkdir -p "$PROJECT_DIR/.claude"
  printf 'x\n' > "$PROJECT_DIR/.claude/.review-done-abc"
  run_stop claude
  run_stop claude
  [ "$(calls ruff)" -eq 1 ] || { echo "a hook-state file refused reuse"; false; }
  mkdir -p "$PROJECT_DIR/.claude/.review-done-dir"
  printf 'x\n' > "$PROJECT_DIR/.claude/.review-done-dir/input"
  run_stop claude
  run_stop claude
  [ "$(calls ruff)" -eq 3 ] || { echo "a directory under a hook-state glob was reused"; false; }
}

@test "a tracked file replaced by a symlink and not staged refuses reuse" {
  local out="$BATS_TEST_TMPDIR/outside"
  seed_ruff
  mkdir -p "$out"
  printf 'y = 1\n' > "$out/mod.py"
  printf 'y = 1\n' > "$PROJECT_DIR/mod.py"
  git -C "$PROJECT_DIR" add mod.py
  git -C "$PROJECT_DIR" commit -qm mod
  mv "$PROJECT_DIR/mod.py" "$BATS_TEST_TMPDIR/mod.py.old"
  ln -s "$out/mod.py" "$PROJECT_DIR/mod.py"
  run_stop claude
  run_stop claude
  [ "$status" -eq 0 ]
  [ "$(calls ruff)" -eq 2 ] || { echo "an unstaged file-to-symlink change was reused"; false; }
}

@test "a symlink among hook state refuses reuse, under a glob entry or a literal one" {
  local out="$BATS_TEST_TMPDIR/outside"
  seed_ruff
  mkdir -p "$out/dir" "$PROJECT_DIR/.claude"
  printf 'x\n' > "$out/file"
  ln -s "$out/dir" "$PROJECT_DIR/.claude/.review-done-link"
  run_stop claude
  run_stop claude
  [ "$status" -eq 0 ]
  [ "$(calls ruff)" -eq 2 ] || { echo "a symlink under a hook-state glob was reused"; false; }
  mv "$PROJECT_DIR/.claude/.review-done-link" "$BATS_TEST_TMPDIR/review-done-link.moved"
  ln -s "$out/file" "$PROJECT_DIR/.claude/session-surgical"
  run_stop claude
  run_stop claude
  [ "$(calls ruff)" -eq 4 ] || { echo "a symlink at a literal hook-state path was reused"; false; }
}

@test "a tree with a merge conflict refuses reuse" {
  seed_ruff
  printf 'a = 1\n' > "$PROJECT_DIR/c.py"
  git -C "$PROJECT_DIR" add c.py
  git -C "$PROJECT_DIR" commit -qm base
  git -C "$PROJECT_DIR" checkout -qb other
  printf 'a = 2\n' > "$PROJECT_DIR/c.py"
  git -C "$PROJECT_DIR" commit -qam other
  git -C "$PROJECT_DIR" checkout -q -
  printf 'a = 3\n' > "$PROJECT_DIR/c.py"
  git -C "$PROJECT_DIR" commit -qam main
  run git -C "$PROJECT_DIR" merge -q other
  [ "$status" -ne 0 ]
  git -C "$PROJECT_DIR" status --porcelain=v2 | grep -q '^u '
  run_stop claude
  run_stop claude
  [ "$(calls ruff)" -eq 2 ] || { echo "a conflicted tree was reused"; false; }
}

# --- N-TB: Stop compares HEAD and the tree with last-verified.json ----------
# The last recorded Stop decision is the only state; there is no prompt
# baseline. Each case runs on both adapters with the receipts gate on.

run_stop_gate() {
  local hook; hook="$(hook_for "$1")"; shift
  rm -f "$PROJECT_DIR/.claude/.fail-counter" "$PROJECT_DIR/.codex/.fail-counter"
  run env ${HOOK_ENV_UNSET[@]+"${HOOK_ENV_UNSET[@]}"} PATH="$FAKE_BIN:$PATH" CLAUDE_PROJECT_DIR="$PROJECT_DIR" \
    CODEX_PROJECT_DIR="$PROJECT_DIR" FAKE_STATE="$FAKE_STATE" "$@" bash "$hook" <<< '{"session_id":"ntb"}'
}

lv_record() { find "$PROJECT_DIR/.git" -name last-verified.json -print -quit; }

# A Python project whose ruff is the only check, committed, clean tree.
seed_committed_ruff() {
  seed_ruff
  git -C "$PROJECT_DIR" add ruff.toml app.py && git -C "$PROJECT_DIR" commit -qm ruff
}

assert_commit_then_clean_stop_runs_checks() {
  local h="$1"
  seed_committed_ruff
  [ -z "$(lv_record)" ] || { echo "$h: fixture already has a record"; return 1; }
  # No record: what was committed is unknown, so the Stop cannot pass it
  # silently; the file-scoped check goes to the push gate, named and recorded.
  run_stop_gate "$h"
  [ "$status" -eq 0 ] && [[ "$output" == *'checks for committed paths deferred to the gate'* ]] \
    || { echo "$h: no-record clean Stop: $output"; return 1; }
  jq -e '.unverified == "deferred to the push gate" and .tree_clean == true' "$(lv_record)" >/dev/null \
    || { echo "$h: no deferred record: $(cat "$(lv_record)" 2>/dev/null)"; return 1; }
  # A verified record exists after a dirty Stop; a committed code change then
  # leaves the tree clean and is checked from the record's HEAD.
  echo 'y = 2' > "$PROJECT_DIR/app.py"
  run_stop_gate "$h"
  [ "$status" -eq 0 ] && [ "$(calls ruff)" -eq 1 ] || { echo "$h: dirty Stop: $output"; return 1; }
  git -C "$PROJECT_DIR" commit -qam 'code'
  run_stop_gate "$h"
  [ "$status" -eq 0 ] && [ "$(calls ruff)" -eq 2 ] || { echo "$h: commit-then-clean Stop: $output; calls=$(calls ruff)"; return 1; }
  jq -e --arg head "$(git -C "$PROJECT_DIR" rev-parse HEAD)" '.head == $head and .checks_run > 0' "$(lv_record)" >/dev/null \
    || { echo "$h: record after the committed change: $(cat "$(lv_record)")"; return 1; }
}
@test "N-TB Claude commit-then-Stop on a clean tree runs the checks" { assert_commit_then_clean_stop_runs_checks claude; }
@test "N-TB Codex commit-then-Stop on a clean tree runs the checks" { assert_commit_then_clean_stop_runs_checks codex; }

assert_verified_dirty_tree_is_not_rerun() {
  local h="$1"
  seed_ruff
  # A Stop at HEAD came before: the dirty tree is what this Stop verifies.
  seed_last_verified
  run_stop_gate "$h"
  [ "$status" -eq 0 ] && [ "$(calls ruff)" -eq 1 ] || { echo "$h: first Stop: $output"; return 1; }
  jq -e '.checks_run > 0 and (has("unverified") | not) and .commands != []' "$(lv_record)" >/dev/null || { echo "$h: no verified record"; return 1; }
  run_stop_gate "$h"
  [ "$status" -eq 0 ] && [ "$(calls ruff)" -eq 1 ] || { echo "$h: read-only Stop reran: $output"; return 1; }
  # An edit made outside any turn is verified once, then reused.
  echo 'x = 3' > "$PROJECT_DIR/app.py"
  run_stop_gate "$h"
  [ "$status" -eq 0 ] && [ "$(calls ruff)" -eq 2 ] || { echo "$h: user edit not verified: $output"; return 1; }
  run_stop_gate "$h"
  [ "$status" -eq 0 ] && [ "$(calls ruff)" -eq 2 ] || { echo "$h: verified user edit reran: $output"; return 1; }
}
@test "N-TB Claude a read-only Stop on a verified dirty tree, and after a user edit, verifies once" { assert_verified_dirty_tree_is_not_rerun claude; }
@test "N-TB Codex a read-only Stop on a verified dirty tree, and after a user edit, verifies once" { assert_verified_dirty_tree_is_not_rerun codex; }

assert_escaped_tree_passes_read_only() {
  local h="$1"
  seed_ruff
  printf 'app.py:1:1: E999\n' > "$FAKE_STATE/ruff.out"
  printf '1' > "$FAKE_STATE/ruff.exit"
  run_stop_gate "$h"
  [ "$status" -eq 2 ] || [[ "$output" == *'"decision":"block"'* ]] || { echo "$h: first failure did not block: $output"; return 1; }
  # The counter decides the escape: keep it this time.
  run env ${HOOK_ENV_UNSET[@]+"${HOOK_ENV_UNSET[@]}"} PATH="$FAKE_BIN:$PATH" CLAUDE_PROJECT_DIR="$PROJECT_DIR" \
    CODEX_PROJECT_DIR="$PROJECT_DIR" FAKE_STATE="$FAKE_STATE" bash "$(hook_for "$h")" <<< '{"session_id":"ntb"}'
  [ "$status" -eq 0 ] && [[ "$output" == *'escaped after 2 blocks'* ]] || { echo "$h: no escape: $output"; return 1; }
  jq -e '.unverified == "escaped after 2 blocks"' "$(lv_record)" >/dev/null || { echo "$h: no escaped record"; return 1; }
  run_stop_gate "$h"
  [ "$status" -eq 0 ] && [ "$(calls ruff)" -eq 2 ] || { echo "$h: read-only Stop after the escape reran or blocked: $output; calls=$(calls ruff)"; return 1; }
  [[ "$output" == *'recorded this tree as unverified (escaped after 2 blocks'* ]] || { echo "$h: no unverified advisory: $output"; return 1; }
  jq -e '.unverified == "escaped after 2 blocks"' "$(lv_record)" >/dev/null || { echo "$h: the escape record was replaced"; return 1; }
}
@test "N-TB Claude a read-only Stop after an escape passes with the unverified advisory and keeps the record" { assert_escaped_tree_passes_read_only claude; }
@test "N-TB Codex a read-only Stop after an escape passes with the unverified advisory and keeps the record" { assert_escaped_tree_passes_read_only codex; }

assert_committed_range_classification() {
  local h="$1"
  seed_ruff
  run_stop_gate "$h"
  [ "$status" -eq 0 ] && [ "$(calls ruff)" -eq 1 ] || { echo "$h: seed: $output"; return 1; }
  git -C "$PROJECT_DIR" add ruff.toml app.py && git -C "$PROJECT_DIR" commit -qm ruff
  run_stop_gate "$h"
  [ "$status" -eq 0 ] && [ "$(calls ruff)" -eq 2 ] || { echo "$h: committed code was not checked: $output"; return 1; }
  # Doc-only commits since the record's HEAD keep the doc-only skip.
  printf '# notes\n' > "$PROJECT_DIR/NOTES.md"
  git -C "$PROJECT_DIR" add NOTES.md && git -C "$PROJECT_DIR" commit -qm notes
  run_stop_gate "$h"
  [ "$status" -eq 0 ] && [ "$(calls ruff)" -eq 2 ] && [[ "$output" != *deferred* ]] \
    || { echo "$h: doc-only commit ran or deferred checks: $output; calls=$(calls ruff)"; return 1; }
  # A record whose HEAD left the history: the commits since are unknown.
  point_record_off_history
  run_stop_gate "$h"
  [[ "$output" == *'checks for committed paths deferred to the gate'* ]] || { echo "$h: non-ancestor record skipped the checks: $output"; return 1; }
  jq -e '.unverified == "deferred to the push gate"' "$(lv_record)" >/dev/null || { echo "$h: record: $(cat "$(lv_record)")"; return 1; }
}
@test "N-TB Claude doc-only commits keep the doc skip; a non-ancestor record runs the checks" { assert_committed_range_classification claude; }
@test "N-TB Codex doc-only commits keep the doc skip; a non-ancestor record runs the checks" { assert_committed_range_classification codex; }

@test "N-TB hook state churn does not alter the fingerprint but a real rule edit does" {
  local before after path
  before="$(fp)"
  mkdir -p "$PROJECT_DIR/.claude/.reread-state" "$PROJECT_DIR/.pi/.reread-state"
  for path in .claude/.fail-counter .claude/.reread-state/turn \
    .claude/.review-done-123 .claude/session-surgical \
    .pi/.reread-state/turn; do
    printf 'first\n' > "$PROJECT_DIR/$path"
  done
  after="$(fp)"
  [ "$after" = "$before" ] || { echo "hook state changed fingerprint"; return 1; }
  printf 'second\n' > "$PROJECT_DIR/.claude/.reread-state/turn"
  [ "$(fp)" = "$before" ]
  printf 'real change\n' > "$PROJECT_DIR/.claude/rules.json"
  [ "$(fp)" != "$before" ]
}

assert_docs_only_ignores_mode_bits() {
  local h="$1" path visible
  printf '# before\n' > "$PROJECT_DIR/README.md"
  git -C "$PROJECT_DIR" add README.md && git -C "$PROJECT_DIR" commit -qm readme
  git -C "$PROJECT_DIR" config core.fileMode false
  while IFS= read -r -d '' path; do chmod 755 "$PROJECT_DIR/$path"; done < <(git -C "$PROJECT_DIR" ls-files -z)
  printf '# after\n' > "$PROJECT_DIR/README.md"
  mkdir -p "$PROJECT_DIR/.claude/.reread-state"
  printf 'state\n' > "$PROJECT_DIR/.claude/.reread-state/turn"
  visible="$(git -C "$PROJECT_DIR" status --porcelain --untracked-files=all -- . ':!.claude' ':!.fakebin')"
  [ "$visible" = ' M README.md' ] || { echo "fixture is not docs-only under Git config: $visible"; return 1; }
  make_fake_tool ruff
  printf '' > "$PROJECT_DIR/ruff.toml"
  printf '/ruff.toml\n' >> "$PROJECT_DIR/.git/info/exclude"
  run_stop_gate "$h"
  [ "$status" -eq 0 ] && [ "$(calls ruff)" -eq 0 ] || { echo "$h: docs-only Stop: $output; calls=$(calls ruff)"; return 1; }
  [[ "$output" != *'"decision"'* ]] || { echo "$h: docs-only Stop blocked: $output"; return 1; }
}
@test "N-TB Claude docs-only dirt with hook state churn respects core.fileMode false" { assert_docs_only_ignores_mode_bits claude; }
@test "N-TB Codex docs-only dirt with hook state churn respects core.fileMode false" { assert_docs_only_ignores_mode_bits codex; }

assert_no_record_hook_state_never_hides_committed_code() {
  local h="$1"
  seed_committed_ruff
  # Hook state is not a dirty tree: with no record the committed range stays
  # unknown and its checks are named and deferred, never passed silently.
  mkdir -p "$PROJECT_DIR/.codex/.reread-state" "$PROJECT_DIR/.claude/.reread-state"
  printf '1\n' > "$PROJECT_DIR/.codex/.reread-state/prior.epoch"
  printf '1\n' > "$PROJECT_DIR/.claude/.reread-state/prior.epoch"
  run_stop_gate "$h"
  [[ "$output" == *'checks for committed paths deferred to the gate'* ]] || { echo "$h: hook state hid the commits: $output"; return 1; }
  jq -e '.unverified == "deferred to the push gate"' "$(lv_record)" >/dev/null || { echo "$h: record: $(cat "$(lv_record)" 2>/dev/null)"; return 1; }
}
@test "N-TB Claude with no record, hook state never hides committed code" { assert_no_record_hook_state_never_hides_committed_code claude; }
@test "N-TB Codex with no record, hook state never hides committed code" { assert_no_record_hook_state_never_hides_committed_code codex; }

@test "N-TB with no record and no checks configured, a clean Stop passes with the no-checks record" {
  local h
  for h in claude codex; do
    rm -f "$(lv_record)"
    run_stop_gate "$h"
    [ "$status" -eq 0 ] && [[ "$output" == *'no typecheck/lint/test configured'* ]] || { echo "$h: $output"; return 1; }
    jq -e '.unverified == "no checks configured"' "$(lv_record)" >/dev/null || { echo "$h: record: $(cat "$(lv_record)" 2>/dev/null)"; return 1; }
  done
}

run_stop_harness_session() {
  local h="$1" sid="$2" hook
  if [ "$h" = claude ]; then hook="$HOOKS_DIR/stop-verify.sh"; else hook="$CODEX_HOOKS_DIR/stop-verify.sh"; fi
  seed_last_verified
  run env ${HOOK_ENV_UNSET[@]+"${HOOK_ENV_UNSET[@]}"} PATH="$FAKE_BIN:$PATH" CLAUDE_PROJECT_DIR="$PROJECT_DIR" \
    CODEX_PROJECT_DIR="$PROJECT_DIR" TRELLIS_HARNESS="$h" \
    FAKE_STATE="$FAKE_STATE" bash "$hook" <<< "{\"session_id\":\"${sid}\"}"
}

assert_g7_dirty_verified_reuse_dedup() {
  local h="$1"
  seed_ruff
  # Stop 1: runs ruff once, writes pass receipt and verified last-verified.json.
  run_stop_harness_session "$h" reuse-s1
  [ "$status" -eq 0 ] && [ "$(calls ruff)" -eq 1 ] || { echo "$h stop1: status=$status calls=$(calls ruff) $output"; return 1; }

  # Stop 2 (first reuse on same harness & session): reuses pass and emits notice once.
  run_stop_harness_session "$h" reuse-s1
  [ "$status" -eq 0 ] && [ "$(calls ruff)" -eq 1 ] || { echo "$h stop2: status=$status calls=$(calls ruff) $output"; return 1; }
  reused || { echo "$h stop2 missing first reuse notice: $output"; return 1; }

  # Stop 3 (repeat reuse on same harness, session & tree): still reuses, suppresses duplicate notice.
  run_stop_harness_session "$h" reuse-s1
  [ "$status" -eq 0 ] && [ "$(calls ruff)" -eq 1 ] || { echo "$h stop3: status=$status calls=$(calls ruff) $output"; return 1; }
  [ -z "$output" ] || { echo "$h stop3 expected silent duplicate reuse, got: $output"; return 1; }

  # Different session on same harness: sees its first reuse notice, then silence.
  run_stop_harness_session "$h" reuse-s2
  [ "$status" -eq 0 ] && [ "$(calls ruff)" -eq 1 ] || { echo "$h s2: status=$status calls=$(calls ruff) $output"; return 1; }
  reused || { echo "$h s2 missed first reuse notice: $output"; return 1; }
  run_stop_harness_session "$h" reuse-s2
  [ "$status" -eq 0 ] && [ "$(calls ruff)" -eq 1 ] || { echo "$h s2 repeat: status=$status calls=$(calls ruff) $output"; return 1; }
  [ -z "$output" ] || { echo "$h s2 repeat expected silent, got: $output"; return 1; }
}
@test "G7 Claude dirty verified pass-reuse notice deduplicates after first per session" { assert_g7_dirty_verified_reuse_dedup claude; }
@test "G7 Codex dirty verified pass-reuse notice deduplicates after first per session" { assert_g7_dirty_verified_reuse_dedup codex; }
@test "G7 Pi dirty verified pass-reuse notice deduplicates after first per session" { assert_g7_dirty_verified_reuse_dedup pi; }
@test "G7 antigravity dirty verified pass-reuse notice deduplicates after first per session" { assert_g7_dirty_verified_reuse_dedup antigravity; }
