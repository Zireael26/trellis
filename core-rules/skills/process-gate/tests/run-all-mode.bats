#!/usr/bin/env bats
# Tests for run-all.sh — eight-gate mode contract:
#   - 8 active gates in parallel arrays (idx 0-6, 8) + dual indexed render loops.
#   - --mode=push|merge (DL-P7-02) PR-shape downgrade: at push a FAIL in
#     {0 PR hygiene, 4 Docs discipline} -> WARN; the always-hard
#     gates {1 Secrets, 2 Bypass markers, 3 Tests, 6 Security} NEVER downgrade.
#   - At merge: strict, no downgrade.
#   - AI attribution in a pushed commit (real check-pr.sh) is never downgraded.
#   - Exit-code contract preserved: MERGEABLE 0 / NEEDS CHANGES 2 / BLOCKED 1.
#
# Strategy (FILE A is the aggregator; the gate scripts it spawns are
# replaced by stubs here). We unit-test the
# aggregator in ISOLATION against STUB gate scripts: a throwaway skill dir holds
# run-all.sh + lib/common.sh + seven stub check-*.sh that each `exit
# "${STUB_RC_<idx>:-0}"`. SKILL_DIR resolves to the tmp dir, so every run_gate
# call lands on a stub whose rc we drive via env. PROCESS_GATE_STACK_PROFILE=n-a
# keeps idx 5 (inline, not a script) at n/a so it never affects the verdict.

setup() {
  local sandbox
  sandbox="$(cd "$BATS_TEST_TMPDIR" && pwd -P)"
  export HOME="$sandbox/home" TRELLIS_HOME="$sandbox/trellis" TMPDIR="$sandbox/tmp"
  mkdir -p "$HOME" "$TRELLIS_HOME" "$TMPDIR"
  unset PG_PUSH_TEST_SCOPE
  export TRELLIS_GATE_STATE_DIR="$BATS_TEST_TMPDIR/trellis-gate-state"
  REAL_SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)/scripts"
  STUB="$(mktemp -d "$BATS_TEST_TMPDIR/process-gate.XXXXXX")"
  mkdir -p "$STUB/scripts/lib"
  cp "$REAL_SCRIPTS/run-all.sh"      "$STUB/scripts/run-all.sh"
  # The Review row's validator (a missing one fails merge mode closed).
  printf '#!/usr/bin/env bash\necho "pass Review (fixture)"\nexit 0\n' > "$STUB/scripts/check-review.sh"
  chmod +x "$STUB/scripts/check-review.sh"
  cp "$REAL_SCRIPTS/lib/common.sh"   "$STUB/scripts/lib/common.sh"
  cp "$REAL_SCRIPTS/lib/diff-base.sh" "$STUB/scripts/lib/diff-base.sh"
  chmod +x "$STUB/scripts/run-all.sh"

  # One stub per run_gate idx. Each exits with STUB_RC_<idx> (default 0=pass).
  # The stub echoes a marker so we can assert it actually ran if needed.
  _stub() {
    local name="$1" envvar="$2"
    cat > "$STUB/scripts/$name" <<EOF
#!/usr/bin/env bash
echo "[stub:$name] ran"
exit "\${$envvar:-0}"
EOF
    chmod +x "$STUB/scripts/$name"
  }
  _stub check-pr.sh            STUB_RC_0
  _stub check-secrets.sh       STUB_RC_1
  _stub check-bypass.sh        STUB_RC_2
  _stub check-tests.sh         STUB_RC_3
  _stub check-docs.sh          STUB_RC_4
  _stub check-security-diff.sh STUB_RC_6

  # Row 8 (Anti-slop) is NOT dispatched through run_gate — the aggregator reads
  # its level off the first printed token so the row can render `n/a`, which no
  # exit code carries. So its stub prints a level rather than only exiting, and
  # STUB_LEVEL_8 drives it (default `info ... n/a`, the undeclared-posture row
  # every project shows until it opts in). Leaving it out entirely made run-all
  # invoke a nonexistent script in every test here, which is exactly the
  # missing-validator case the aggregator now fails on.
  cat > "$STUB/scripts/check-slop.sh" <<'EOF'
#!/usr/bin/env bash
echo "${STUB_LEVEL_8:-info Anti-slop: n/a — posture off or undeclared}"
exit "${STUB_RC_8:-0}"
EOF
  chmod +x "$STUB/scripts/check-slop.sh"

  # A fixture git repo so common.sh range/project resolution does not error.
  PROJECT_DIR="$(mktemp -d)"
  (
    cd "$PROJECT_DIR" || exit 1
    git init -q -b main
    git config user.email "test@example.com"
    git config user.name  "test"
    git commit --allow-empty -q -m "init"
  )
  export CLAUDE_PROJECT_DIR="$PROJECT_DIR"
  unset CODEX_PROJECT_DIR
  # idx 5 inline stack-profile -> n/a (no validators).
  export PROCESS_GATE_STACK_PROFILE="n-a"
}

teardown() {
  [ -n "${STUB:-}" ] && [ -d "$STUB" ] && rm -rf "$STUB"
  [ -n "${PROJECT_DIR:-}" ] && [ -d "$PROJECT_DIR" ] && rm -rf "$PROJECT_DIR"
  [ -n "${SCRATCH:-}" ] && [ -d "$SCRATCH" ] && rm -rf "$SCRATCH"
  return 0
}

@test "143-pg: bypass limitation remains visible in a passing aggregate verdict" {
  cp "$REAL_SCRIPTS/check-bypass.sh" "$STUB/scripts/check-bypass.sh"
  # The real check reads global Git config; isolate it as check-bypass.bats
  # does, or a runner's own commit.gpgSign=false becomes a bypass warning.
  printf '[user]\n  email = test@example.com\n  name = test\n' > "$BATS_TEST_TMPDIR/global.gitconfig"
  export GIT_CONFIG_GLOBAL="$BATS_TEST_TMPDIR/global.gitconfig" GIT_CONFIG_NOSYSTEM=1
  run_all merge
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"Overall: MERGEABLE"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Bypass coverage: Git reflog does not record --no-verify"* ]] || { echo "$output"; false; }
  [[ "$output" == *"hook execution cannot be verified post-hoc"* ]] || false
  [[ "$output" == *"Husky coverage:"* && "$output" == *"heuristic"* ]] || false
  [ "$(grep -c '^  Bypass coverage:' <<< "$output")" -eq 1 ]
  [ "$(grep -c '^  Husky coverage:' <<< "$output")" -eq 1 ]
  mkdir "$PROJECT_DIR/.husky"
  printf '#!/bin/sh\nexit 0\n' > "$PROJECT_DIR/.husky/pre-push"
  run_all merge
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* && "$output" == *"short-circuit"* ]] || false
  [ "$(grep -c '^  Bypass coverage:' <<< "$output")" -eq 1 ]
  [ "$(grep -c '^  Husky coverage:' <<< "$output")" -eq 1 ]
}

@test "render: Semgrep bundle parse notice stays visible on pass and failure" {
  local notice='semgrep: PartialParsing skipped (minified/generated bundle): 2 target(s)'
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" %q\nexit "${STUB_RC_6:-0}"\n' "$notice" \
    > "$STUB/scripts/check-security-diff.sh"
  run_all merge
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(grep -Fxc "$notice" <<< "$output")" -eq 1 ]

  export STUB_RC_6=1
  run_all merge
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [ "$(grep -Fxc "$notice" <<< "$output")" -eq 1 ]
}

@test "render: Semgrep base comparison notices stay visible on pass and failure" {
  local n1='semgrep: 2 finding(s) also present at base, not counted'
  local n2='semgrep: parse error also present at base (pre-existing parser gap): 1 target(s)'
  local n3='semgrep: base comparison unavailable; pre-existing findings not filtered'
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" %q %q %q\nexit "${STUB_RC_6:-0}"\n' "$n1" "$n2" "$n3" \
    > "$STUB/scripts/check-security-diff.sh"
  run_all merge
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"Overall: MERGEABLE"* ]] || { echo "$output"; false; }
  [ "$(grep -Fxc "$n1" <<< "$output")" -eq 1 ]
  [ "$(grep -Fxc "$n2" <<< "$output")" -eq 1 ]
  [ "$(grep -Fxc "$n3" <<< "$output")" -eq 1 ]

  export STUB_RC_6=1
  run_all merge
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }
  [ "$(grep -Fxc "$n1" <<< "$output")" -eq 1 ]
  [ "$(grep -Fxc "$n2" <<< "$output")" -eq 1 ]
  [ "$(grep -Fxc "$n3" <<< "$output")" -eq 1 ]
}

@test "render: the scan cost and a timeout rescan stay visible on pass and failure" {
  # Both lines as run-diff.sh prints them. Only a passing row can hide them, and
  # a rescan is what turned a blocked push into that pass.
  local cost='Scan cost:         semgrep 51s (jobs 2), rescan 16s, base -s, shellcheck 2s, osv -s, gitleaks 1s; load 63.1/14 to unknown cpus; semgrep files still timed out: 0, completed on rescan: 2'
  local rescan='semgrep: rescanned 2 timed-out file(s) alone; 2 completed'
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" %q %q "Scan cost: not from the scanner"\nexit "${STUB_RC_6:-0}"\n' "$rescan" "$cost" \
    > "$STUB/scripts/check-security-diff.sh"
  run_all merge
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"Overall: MERGEABLE"* ]] || { echo "$output"; false; }
  [ "$(grep -Fxc "$cost" <<< "$output")" -eq 1 ] || { echo "$output"; false; }
  [ "$(grep -Fxc "$rescan" <<< "$output")" -eq 1 ] || { echo "$output"; false; }
  [ "$(grep -c '^Scan cost:' <<< "$output")" -eq 1 ] || { echo "$output"; false; }

  export STUB_RC_6=1
  run_all merge
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [ "$(grep -Fxc "$cost" <<< "$output")" -eq 1 ] || { echo "$output"; false; }
  [ "$(grep -Fxc "$rescan" <<< "$output")" -eq 1 ] || { echo "$output"; false; }
}

@test "render: metadata selection and exact-input reuse receipts stay visible" {
  local receipt
  for receipt in 'Tests: narrowed (release-metadata: 3 files)' \
    'tests: reused verdict aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa (tree bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb, ran 2026-10-31T00:00:00+00:00)'; do
    printf '#!/usr/bin/env bash\nprintf "  %%s\\n" %q\n' "$receipt" > "$STUB/scripts/check-tests.sh"
    if [[ "$receipt" == *release-metadata* ]]; then
      docs_policy_fixture_record 3 targeted >> "$STUB/scripts/check-tests.sh"
    fi
    run_all merge
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [[ "$output" == *"Overall: MERGEABLE"*"$receipt"* ]] || { echo "$output"; false; }
  done
}

docs_policy_fixture_record() {
  local base head
  base="$(git -C "$PROJECT_DIR" rev-parse main)"
  head="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  printf 'echo %q\n' "  tests: docs-policy v1 base=$base head=$head policy=$base paths=$1 battery=$2"
}

# run_all <mode> — invoke the staged aggregator from inside the fixture so the
# default range resolves cleanly. Per-gate rc comes from STUB_RC_<idx> env.
# Merge mode (the default) takes no default range since 1.3.11, so every
# invocation below carries the range the old default resolved to in this
# fixture (local main exists): --range=main..HEAD. Push invocations carry no
# range; the diff-base resolver derives one from that local main.
run_all() {
  local mode="$1"
  run bash -c "cd '$PROJECT_DIR' && '$STUB/scripts/run-all.sh' --mode=$mode --range=main..HEAD"
}

# --- 8-gate render --------------------------------------------------------

@test "render: all 8 gate labels emitted (verdict loop), all-pass -> MERGEABLE 0" {
  run_all merge
  [ "$status" -eq 0 ]
  [[ "$output" == *"PR hygiene"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Secrets"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Bypass markers"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Tests & coverage"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Docs discipline"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Stack profile"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Security (diff)"* ]] || { echo "$output"; false; }
  [[ "$output" != *"Analyze"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Anti-slop"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: MERGEABLE"* ]] || false
}

# Row 8's level comes from the printed token, not the exit code — the one gate
# whose renderer can produce `n/a`. Both halves are asserted, because a renderer
# that ignored the token would still pass the label check above.
@test "render: row 8 renders n/a from its printed level while the verdict stays MERGEABLE" {
  run_all merge
  [ "$status" -eq 0 ]
  [[ "$output" == *"Anti-slop:"*"n/a"* ]] || { echo "$output"; false; }
}

@test "render: row 8 printing warn makes the verdict NEEDS CHANGES at rc 0" {
  run bash -c "cd '$PROJECT_DIR' && STUB_LEVEL_8='warn Anti-slop (posture=advisory)' '$STUB/scripts/run-all.sh' --mode=merge --range=main..HEAD"
  [ "$status" -eq 2 ]
  [[ "$output" == *"Overall: NEEDS CHANGES"* ]] || { echo "$output"; false; }
}

# The aggregator's only fail-open hole, now closed: a leaf that predates row 9 has
# no check-slop.sh, and a shell "no such file" error's first token is neither
# pass/warn/fail — it used to fall through to `n/a` and read as a clean row.
@test "render: a MISSING check-slop.sh fails the row, it does not render n/a" {
  rm -f "$STUB/scripts/check-slop.sh"
  run_all merge
  [ "$status" -eq 1 ]
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }
  [[ "$output" == *"validator not found"* ]] || { echo "$output"; false; }
  [[ "$output" != *"Anti-slop:"*"n/a"* ]] || { echo "$output"; false; }
}

# C08: a narrowed Tests row must never read as a full pass. The receipt line is
# carried from check-tests.sh's own two-space finding into the verdict block,
# and only that exact line counts: indented command output never does.
@test "render: a narrowed Tests row prints its docs-only receipt in the verdict" {
  cat > "$STUB/scripts/check-tests.sh" <<'EOF'
#!/usr/bin/env bash
echo "pass Tests & coverage"
echo "  Tests: narrowed (docs-only: 3 files)"
EOF
  docs_policy_fixture_record 3 targeted >> "$STUB/scripts/check-tests.sh"
  run_all merge
  [ "$status" -eq 0 ]
  [[ "$output" == *"Overall: MERGEABLE"*"Tests: narrowed (docs-only: 3 files)"* ]] || { echo "$output"; false; }
}

@test "render: partial autodetected tests remain partial and warn" {
  cat > "$STUB/scripts/check-tests.sh" <<'EOF'
#!/usr/bin/env bash
echo "warn Tests & coverage"
echo "  tests: Python (pytest) skipped; declare PROCESS_GATE_TEST_CMD"
echo "  Tests: partial"
exit 2
EOF
  run_all merge
  [ "$status" -eq 2 ] || { echo "$output"; false; }
  [[ "$output" == *'Overall: NEEDS CHANGES'* ]] || { echo "$output"; false; }
  grep -Eq '^Tests & coverage:.* — partial$' <<< "$output" || { echo "$output"; false; }
  grep -Fxq 'Tests: partial' <<< "$output" || { echo "$output"; false; }
}

@test "render: a full Tests row prints no narrowed receipt, even from command output" {
  cat > "$STUB/scripts/check-tests.sh" <<'EOF'
#!/usr/bin/env bash
echo "fail Tests & coverage"
echo '  tests: `x` exited 1'
echo "    Tests: narrowed (docs-only: 3 files)"
exit 1
EOF
  run_all merge
  [ "$status" -eq 1 ]
  [[ "$output" != *$'\nTests: narrowed'* ]] || { echo "$output"; false; }
}

@test "render: findings loop also surfaces idx 4/6 labels when not MERGEABLE" {
  # Security (6) fails -> BLOCKED -> findings section renders. Docs (4) warn
  # so its label shows in findings too.
  STUB_RC_4=2 STUB_RC_6=1 run bash -c "cd '$PROJECT_DIR' && STUB_RC_4=2 STUB_RC_6=1 '$STUB/scripts/run-all.sh' --mode=merge --range=main..HEAD"
  [ "$status" -eq 1 ]
  [[ "$output" == *"## Findings"* ]] || { echo "$output"; false; }
  [[ "$output" == *"### Docs discipline"* ]] || { echo "$output"; false; }
  [[ "$output" == *"### Security (diff)"* ]] || { echo "$output"; false; }
}

@test "unexpected gate exits and a missing hard gate fail closed" {
  local idx failures=0
  for idx in 0 1 2 3 4 6; do
    run env "STUB_RC_$idx=42" bash -c 'cd "$1" && "$2" --mode=merge --range=main..HEAD' _ \
      "$PROJECT_DIR" "$STUB/scripts/run-all.sh"
    [ "$status" -eq 1 ] && [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "idx=$idx rc=$status; $output"; failures=1; }
  done
  for idx in 1 2 3 6; do
    run env "STUB_RC_$idx=42" bash -c 'cd "$1" && "$2" --mode=push --range=main..HEAD' _ \
      "$PROJECT_DIR" "$STUB/scripts/run-all.sh"
    [ "$status" -eq 1 ] && [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "push idx=$idx rc=$status; $output"; failures=1; }
  done
  mv "$STUB/scripts/check-security-diff.sh" "$STUB/scripts/absent-security"
  run_all merge
  [ "$status" -eq 1 ] && [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "missing security: $output"; failures=1; }
  [ "$failures" -eq 0 ]
}

# --- mode default (fail-closed) -------------------------------------------

@test "mode: missing --mode defaults to merge (strict)" {
  run bash -c "cd '$PROJECT_DIR' && STUB_RC_0=1 '$STUB/scripts/run-all.sh' --range=main..HEAD"
  # idx 0 (PR hygiene) fails; merge default => no downgrade => BLOCKED.
  [ "$status" -eq 1 ]
  [[ "$output" == *"mode=merge"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || false
}

@test "mode: garbage --mode value is REFUSED before any gate runs" {
  # Was: resolved silently to merge. A typo'd mode is now reported rather than
  # reinterpreted; `pg_parse_mode`'s fail-closed default still covers the
  # internal path. The assertion is that NO gate work happens: exit 2, usage on
  # stderr, and none of the stub gates' output in the result.
  run bash -c "cd '$PROJECT_DIR' && STUB_RC_0=1 '$STUB/scripts/run-all.sh' --mode=bogus"
  [ "$status" -eq 2 ]
  [[ "$output" == *"unknown --mode value: bogus"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Usage: run-all.sh"* ]] || { echo "$output"; false; }
  [[ "$output" != *"Overall:"* ]] || { echo "$output"; false; }
  [[ "$output" != *"mode=merge"* ]] || { echo "$output"; false; }
}

# --- push: PR-shape downgrade ---------------------------------------------

@test "push: PR hygiene (idx 0) FAIL downgrades to WARN -> NEEDS CHANGES 2" {
  run bash -c "cd '$PROJECT_DIR' && STUB_RC_0=1 '$STUB/scripts/run-all.sh' --mode=push"
  [ "$status" -eq 2 ]
  [[ "$output" == *"Overall: NEEDS CHANGES"* ]] || { echo "$output"; false; }
  [[ "$output" == *"downgraded to WARN"* ]] || false
}

@test "push: Docs discipline (idx 4) FAIL downgrades to WARN -> NEEDS CHANGES 2" {
  run bash -c "cd '$PROJECT_DIR' && STUB_RC_4=1 '$STUB/scripts/run-all.sh' --mode=push"
  [ "$status" -eq 2 ]
  [[ "$output" == *"Overall: NEEDS CHANGES"* ]] || false
}

# --- push: always-hard gates NEVER downgrade (fail-open guard) -------------

@test "push: Secrets (idx 1) FAIL still BLOCKS (no downgrade) -> 1" {
  run bash -c "cd '$PROJECT_DIR' && STUB_RC_1=1 '$STUB/scripts/run-all.sh' --mode=push"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Overall: BLOCKED"* ]] || false
}

@test "push: Bypass markers (idx 2) FAIL still BLOCKS (no downgrade) -> 1" {
  run bash -c "cd '$PROJECT_DIR' && STUB_RC_2=1 '$STUB/scripts/run-all.sh' --mode=push"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Overall: BLOCKED"* ]] || false
}

@test "push: Tests (idx 3) FAIL still BLOCKS (no downgrade) -> 1" {
  run bash -c "cd '$PROJECT_DIR' && STUB_RC_3=1 '$STUB/scripts/run-all.sh' --mode=push"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Overall: BLOCKED"* ]] || false
}

@test "push: Security (idx 6) FAIL still BLOCKS (no downgrade) -> 1" {
  run bash -c "cd '$PROJECT_DIR' && STUB_RC_6=1 '$STUB/scripts/run-all.sh' --mode=push"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Overall: BLOCKED"* ]] || false
}

# --- merge: strict, every FAIL blocks (incl PR-shape) ---------------------

@test "merge: PR hygiene (idx 0) FAIL hard-blocks (no downgrade at merge) -> 1" {
  run bash -c "cd '$PROJECT_DIR' && STUB_RC_0=1 '$STUB/scripts/run-all.sh' --mode=merge --range=main..HEAD"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Overall: BLOCKED"* ]] || false
}

@test "merge: Docs discipline (idx 4) FAIL hard-blocks -> 1" {
  run bash -c "cd '$PROJECT_DIR' && STUB_RC_4=1 '$STUB/scripts/run-all.sh' --mode=merge --range=main..HEAD"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Overall: BLOCKED"* ]] || false
}

# --- warn handling preserved ----------------------------------------------

@test "any gate WARN (rc 2) -> NEEDS CHANGES 2 at both modes" {
  run bash -c "cd '$PROJECT_DIR' && STUB_RC_1=2 '$STUB/scripts/run-all.sh' --mode=merge --range=main..HEAD"
  [ "$status" -eq 2 ]
  [[ "$output" == *"Overall: NEEDS CHANGES"* ]] || false
}

@test "push: a real fail + a warn -> still BLOCKED when fail is always-hard" {
  # idx 6 always-hard fail + idx 0 PR-shape fail (downgraded). Overall BLOCKED.
  run bash -c "cd '$PROJECT_DIR' && STUB_RC_6=1 STUB_RC_0=1 '$STUB/scripts/run-all.sh' --mode=push"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Overall: BLOCKED"* ]] || false
}

# --- PG_MODE is exported to child gates -----------------------------------

@test "PG_MODE is exported so child gates observe the mode" {
  # Replace the docs stub with one that records the PG_MODE it observed to a
  # side file. run_gate captures child stdout (only rendered on non-MERGEABLE),
  # so the side file is the reliable channel for a passing child.
  local seen="$STUB/pg_mode_seen.txt"
  cat > "$STUB/scripts/check-docs.sh" <<EOF
#!/usr/bin/env bash
printf '%s' "\${PG_MODE:-<unset>}" > '$seen'
exit 0
EOF
  chmod +x "$STUB/scripts/check-docs.sh"
  run bash -c "cd '$PROJECT_DIR' && '$STUB/scripts/run-all.sh' --mode=push"
  [ "$status" -eq 0 ]
  [ "$(cat "$seen")" = "push" ]
}

# --- S1 guards (C7-F18): check-slop nonzero / off-contract output blocks ---

@test "render: check-slop exiting nonzero fails the row, it does not render n/a" {
  cat > "$STUB/scripts/check-slop.sh" <<'EOF'
#!/usr/bin/env bash
echo "info Anti-slop: n/a — contradictory success token"
exit 3
EOF
  chmod +x "$STUB/scripts/check-slop.sh"
  run bash -c "cd '$PROJECT_DIR' && '$STUB/scripts/run-all.sh' --mode=merge --range=main..HEAD"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Anti-slop:"*"fail"* ]] || { echo "$output"; false; }
  ! grep -Eq '^Anti-slop:[[:space:]]+➖ n/a' <<< "$output" || { echo "$output"; false; }
}

# Real Security adapter + payload scanner; only unrelated rows stay stubbed.
security_payload_fixture() {
  mkdir -p "$STUB/bin" "$PROJECT_DIR/audits"
  cp "$REAL_SCRIPTS/check-security-diff.sh" "$STUB/scripts/"
  cp -R "$REAL_SCRIPTS/../../security-gate" "$BATS_TEST_TMPDIR/security-gate"
  # .trellis.json and the baseline are security-gate config: they belong to the
  # base (main), so the range under test carries only the lockfile.
  printf '{"schema_version":1,"project_id":"security-fixture"}\n' > "$PROJECT_DIR/.trellis.json"
  git -C "$PROJECT_DIR" add .trellis.json
  git -C "$PROJECT_DIR" -c commit.gpgsign=false commit -qm 'chore: trellis manifest'
  # The diff gate dedupes against the range BASE's baseline, so it lands on main
  # before the feature branch. SECURITY_FIXTURE_BASELINE=0 leaves the base without one.
  if [ "${SECURITY_FIXTURE_BASELINE:-1}" = 1 ]; then
    printf '{"findings":[]}\n' > "$PROJECT_DIR/audits/2026-01-01-baseline-project.json"
    git -C "$PROJECT_DIR" add audits
    git -C "$PROJECT_DIR" -c commit.gpgsign=false commit -qm 'chore: security baseline'
  fi
  printf '# fixture lock\n' > "$PROJECT_DIR/uv.lock"
  git -C "$PROJECT_DIR" checkout -qb feature/security-fixture
  git -C "$PROJECT_DIR" add .
  git -C "$PROJECT_DIR" -c commit.gpgsign=false commit -qm 'chore: lockfile'
  export TRELLIS_HOME="$STUB/trellis-home" SECURITY_GATE_PROJECT_NAME=project
  export SECURITY_GATE_STACK_PROFILE=web-next SECURITY_GATE_SHELLCHECK=0
  export OSV_FIXTURE_FILE="$STUB/osv.json" OSV_RAN="$STUB/osv-ran"
  unset SECURITY_GATE_SKIP
  printf '{"results":[]}\n' > "$OSV_FIXTURE_FILE"
  cat > "$STUB/bin/osv-scanner" <<'EOF'
#!/usr/bin/env bash
[ "${1:-}" != --version ] || { echo 'osv-scanner version 2.4.0'; exit 0; }
printf 'scanned\n' > "$OSV_RAN"
root="$(cd "${!#}" && pwd)" || exit 2
# Recursive scans receive a root, not individual lockfile arguments. Emit
# real-format receipts for every tracked dependency source under that root.
while IFS= read -r -d '' manifest; do
  case "${manifest##*/}" in
    uv.lock|poetry.lock|Pipfile.lock|package-lock.json|npm-shrinkwrap.json|pnpm-lock.yaml|yarn.lock|bun.lock|bun.lockb|Cargo.lock|go.mod|Gemfile.lock|requirements*.txt)
      printf 'Scanned %s/%s file and found 1 packages\n' "$root" "$manifest" >&2
      ;;
  esac
done < <(git -C "$root" ls-files -z --recurse-submodules)
cat "$OSV_FIXTURE_FILE"
EOF
  cat > "$STUB/bin/semgrep" <<'EOF'
#!/usr/bin/env bash
printf '{"results":[]}\n'
EOF
  cat > "$STUB/bin/gitleaks" <<'EOF'
#!/usr/bin/env bash
while [ "$#" -gt 1 ]; do
  if [ "$1" = --report-path ]; then printf '[]' > "$2"; break; fi
  shift
done
EOF
  chmod +x "$STUB/bin/"*
  export PATH="$STUB/bin:$PATH"
  [ ! -e "$PROJECT_DIR/.trellis/runtime" ]
  [ ! -e "$TRELLIS_HOME/state/attachments" ]
}

@test "Security: unattached clone with seeded HIGH advisory fails the merge row" {
  security_payload_fixture
  jq -n --arg path "$PROJECT_DIR/uv.lock" '{results:[{source:{path:$path,type:"lockfile"},
    packages:[{package:{name:"fixture",version:"1.0",ecosystem:"PyPI"},groups:[],
      vulnerabilities:[{id:"FIXTURE-HIGH",summary:"seeded advisory",database_specific:{severity:"HIGH"}}]}]}]}' > "$OSV_FIXTURE_FILE"
  run_all merge
  [ "$status" -eq 1 ]
  [[ "$output" == *"Security (diff):"*"❌ fail"* ]] || false
  [[ "$output" == *"osv/FIXTURE-HIGH"* ]] || false
  [[ "$output" != *"skipped"* ]] || false
  [ -f "$OSV_RAN" ]
}

@test "Security: tracked project warn-skip cannot shadow payload seeded HIGH advisory" {
  security_payload_fixture
  local project_gate="$PROJECT_DIR/.claude/skills/security-gate/scripts/run-diff.sh"
  mkdir -p "$(dirname "$project_gate")"
  printf '#!/usr/bin/env bash\necho PROJECT-SECURITY-STUB\nexit 2\n' > "$project_gate"
  git -C "$PROJECT_DIR" add .claude
  git -C "$PROJECT_DIR" -c commit.gpgsign=false commit -qm 'chore: legacy project gate'
  jq -n --arg path "$PROJECT_DIR/uv.lock" '{results:[{source:{path:$path,type:"lockfile"},
    packages:[{package:{name:"fixture",version:"1.0",ecosystem:"PyPI"},groups:[],
      vulnerabilities:[{id:"FIXTURE-HIGH",summary:"seeded advisory",database_specific:{severity:"HIGH"}}]}]}]}' > "$OSV_FIXTURE_FILE"
  run_all merge
  [ "$status" -eq 1 ]
  [[ "$output" == *"Security (diff):"*"❌ fail"* ]] || false
  [[ "$output" == *"osv/FIXTURE-HIGH"* ]] || false
  [[ "$output" != *"PROJECT-SECURITY-STUB"* && "$output" != *"skipped"* ]] || false
  [ -f "$OSV_RAN" ]
}

@test "Security: clean unattached clone runs payload scanner and passes the row" {
  security_payload_fixture
  # Keep more than uv.lock in the range: a hard-coded single receipt is not
  # a completed recursive scan when another dependency source changed.
  mkdir -p "$PROJECT_DIR/deps"
  printf '{"lockfileVersion":3,"packages":{}}\n' > "$PROJECT_DIR/deps/package-lock.json"
  printf 'fixture==1.0\n' > "$PROJECT_DIR/deps/requirements.txt"
  git -C "$PROJECT_DIR" add deps/package-lock.json deps/requirements.txt
  git -C "$PROJECT_DIR" -c commit.gpgsign=false commit -qm 'chore: more lockfiles'
  run_all merge
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"Security (diff):"*"✅ pass"* ]] || false
  [ -f "$OSV_RAN" ]
}

@test "Security: a project gate cannot replace the missing executing payload" {
  security_payload_fixture
  mv "$BATS_TEST_TMPDIR/security-gate/scripts/run-diff.sh" "$BATS_TEST_TMPDIR/payload-saved.sh"
  local project_gate="$PROJECT_DIR/.claude/skills/security-gate/scripts/run-diff.sh"
  mkdir -p "${project_gate%/*}"
  printf '#!/bin/sh\n: > "%s"\necho "Baseline:          complete — b.json"\necho "Overall: MERGEABLE"\n' \
    "$BATS_TEST_TMPDIR/project-gate-ran" > "$project_gate"
  run_all merge
  [ "$status" -eq 1 ] || { echo "rc=$status; $output"; false; }
  [[ "$output" == *"Security (diff):"*"❌ fail"*"security-gate payload unavailable"* ]] || { echo "$output"; false; }
  [ ! -e "$BATS_TEST_TMPDIR/project-gate-ran" ] || { echo "project gate ran"; false; }
}

@test "Security: missing payload fails, never warn-skips" {
  security_payload_fixture
  rm "${BATS_TEST_TMPDIR:?}/security-gate/scripts/run-diff.sh"
  run_all merge
  [ "$status" -eq 1 ]
  [[ "$output" == *"Security (diff):"*"❌ fail"* ]] || false
  [[ "$output" == *"security-gate payload unavailable"* ]] || false
  [[ "$output" != *"skipped"* ]] || false
}

@test "Security: an incomplete committed baseline under a docs-only change blocks the merge" {
  # Inversion (review R3/F2): the reviewers' scenario returned MERGEABLE/0
  # through run-diff, the adapter and run-all, never naming the baseline.
  SECURITY_FIXTURE_BASELINE=0 security_payload_fixture
  git -C "$PROJECT_DIR" checkout -q main
  printf '%s\n' '{"schema":"security-gate.baseline.v2","profile":"web-next","complete":false,"engines":{"semgrep":{"status":"failed","exit":2},"osv-scanner":{"status":"ok","exit":0},"gitleaks":{"status":"ok","exit":0}},"findings":[],"historical_findings":[]}' \
    > "$PROJECT_DIR/audits/2026-01-01-baseline-project.json"
  git -C "$PROJECT_DIR" add audits
  git -C "$PROJECT_DIR" -c commit.gpgsign=false commit -qm 'chore: incomplete baseline'
  git -C "$PROJECT_DIR" checkout -qb feature/docs-only
  printf '# notes\n' > "$PROJECT_DIR/NOTES.md"
  git -C "$PROJECT_DIR" add NOTES.md
  git -C "$PROJECT_DIR" -c commit.gpgsign=false commit -qm 'docs: notes'
  run bash -c "cd '$PROJECT_DIR' && '$STUB/scripts/run-all.sh' --mode=merge --range=main..HEAD"
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"Security (diff):"*"❌ fail"* ]] || { echo "$output"; false; }
  [[ "$output" == *"incomplete (semgrep failed)"* ]] || { echo "$output"; false; }
  [[ "$output" != *"Overall: MERGEABLE"* ]] || { echo "$output"; false; }
}

@test "Security: absent baseline runs bootstrap full scan instead of warn-skipping" {
  SECURITY_FIXTURE_BASELINE=0 security_payload_fixture
  run_all merge
  [ "$status" -eq 0 ] || { echo "clean bootstrap rc=$status; $output"; false; }
  [[ "$output" == *"Security (diff):"*"✅ pass"* ]] || { echo "$output"; false; }
  [[ "$output" != *"skipped"* ]] || { echo "$output"; false; }
  [ -f "$OSV_RAN" ]

  # A seeded HIGH advisory still fails the merge row in bootstrap mode.
  jq -n '{results:[{source:{path:"uv.lock",type:"lockfile"},
    packages:[{package:{name:"fixture",version:"1.0",ecosystem:"PyPI"},groups:[],
      vulnerabilities:[{id:"FIXTURE-HIGH",summary:"seeded advisory",database_specific:{severity:"HIGH"}}]}]}]}' > "$OSV_FIXTURE_FILE"
  run_all merge
  [ "$status" -eq 1 ] || { echo "vuln bootstrap rc=$status; $output"; false; }
  [[ "$output" == *"Security (diff):"*"❌ fail"* ]] || { echo "$output"; false; }
  [[ "$output" == *"osv/FIXTURE-HIGH"* ]] || { echo "$output"; false; }
  [[ "$output" != *"skipped"* ]] || { echo "$output"; false; }
}

@test "render: an off-contract first token from check-slop fails the row" {
  cat > "$STUB/scripts/check-slop.sh" <<'EOF'
#!/usr/bin/env bash
echo "boom: something unexpected"
exit 0
EOF
  chmod +x "$STUB/scripts/check-slop.sh"
  run bash -c "cd '$PROJECT_DIR' && '$STUB/scripts/run-all.sh' --mode=merge --range=main..HEAD"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Anti-slop:"*"fail"* ]] || { echo "$output"; false; }
  [[ "$output" != *"Anti-slop:"*"n/a"* ]] || { echo "$output"; false; }
}

# --- merge mode requires an explicit range (1.3.11 fail-closed) --------------

# A scratch clone: the only branch is a feature branch, no local main/master.
# Two commits so HEAD~1..HEAD would be a strict subset of the branch.
scratch_feature_repo() {
  SCRATCH="$(mktemp -d)"
  (
    cd "$SCRATCH" || exit 1
    git init -q -b feature
    git config user.email "test@example.com"
    git config user.name "test"
    git commit --allow-empty -q -m "one"
    git commit --allow-empty -q -m "two"
  )
  # The scratch clone is the project: gate config loads from its range base.
  export CLAUDE_PROJECT_DIR="$SCRATCH"
}

@test "merge without --range refuses before any check runs" {
  scratch_feature_repo
  run bash -c "cd '$SCRATCH' && '$STUB/scripts/run-all.sh' --mode=merge"
  [ "$status" -eq 1 ]
  [[ "$output" == *'merge mode requires --range/--base'* ]] || { echo "$output"; false; }
  [[ "$output" != *'Overall:'* ]] || { echo "$output"; false; }
  [[ "$output" != *'[stub:'* ]] || { echo "$output"; false; }
}

@test "merge with an explicit --range proceeds past the refusal" {
  scratch_feature_repo
  first="$(git -C "$SCRATCH" rev-list --max-parents=0 HEAD)"
  run bash -c "cd '$SCRATCH' && '$STUB/scripts/run-all.sh' --mode=merge --range='$first..HEAD'"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *'Overall: MERGEABLE'* ]] || { echo "$output"; false; }
  [[ "$output" != *'merge mode requires'* ]] || { echo "$output"; false; }
}

@test "merge with --base alone, as pr-gate-shiftleft calls it, proceeds past the refusal" {
  # Inversion: an R1 refusal that counts only --range=* refuses this (exit 1),
  # and an argument guard without --base=* rejects it (exit 2).
  scratch_feature_repo
  first="$(git -C "$SCRATCH" rev-list --max-parents=0 HEAD)"
  run bash -c "cd '$SCRATCH' && '$STUB/scripts/run-all.sh' --base='$first'"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *'mode=merge'* ]] || { echo "$output"; false; }
  [[ "$output" == *'Overall: MERGEABLE'* ]] || { echo "$output"; false; }
  [[ "$output" != *'merge mode requires'* ]] || { echo "$output"; false; }
}

# Intent changed by coordinator ruling D1 (1.3.12-a): this case used to assert
# 1.3.11's push fallbacks ("keeps its fallbacks and is not refused"), which
# ended in HEAD~1..HEAD here. That gates one commit of a two-commit push and
# under-gates it (R31). With no derivable base and no local main/master to
# fall back to, push mode now refuses before any check runs.
@test "push without --range on an underivable two-commit branch refuses, never HEAD~1..HEAD" {
  scratch_feature_repo
  run bash -c "cd '$SCRATCH' && '$STUB/scripts/run-all.sh' --mode=push"
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *'no diff base resolvable'* ]] || { echo "$output"; false; }
  [[ "$output" != *'Overall:'* ]] || { echo "$output"; false; }
  [[ "$output" != *'[stub:'* ]] || { echo "$output"; false; }
}

# --- split modes: --mode=checks and --mode=review (W15, SC-8, SC-16) ---------

@test "W15: checks and review modes require --range/--base and neither prints Overall: MERGEABLE" {
  scratch_feature_repo
  for m in checks review; do
    run bash -c "cd '$SCRATCH' && '$STUB/scripts/run-all.sh' --mode=$m"
    [ "$status" -eq 1 ]
    [[ "$output" == *"$m mode requires --range/--base"* ]] || { echo "$output"; false; }
  done
  export CLAUDE_PROJECT_DIR="$PROJECT_DIR"

  printf '#!/usr/bin/env bash\necho "  Tests: full"\nexit 0\n' > "$STUB/scripts/check-tests.sh"
  run_all checks
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *'## process-gate verdict (mode=checks)'* ]] || { echo "$output"; false; }
  [[ "$output" == *'Overall: CHECKS'* ]] || { echo "$output"; false; }
  [[ "$output" != *'Overall: MERGEABLE'* ]] || { echo "$output"; false; }
  [[ "$output" == *'Tests: full'* ]] || { echo "$output"; false; }
  [[ "$output" == *'Security: MERGEABLE'* ]] || { echo "$output"; false; }

  run bash -c "cd '$PROJECT_DIR' && '$STUB/scripts/run-all.sh' --mode=review --range=main..HEAD --branch=feat/clean"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *'## process-gate verdict (mode=review)'* ]] || { echo "$output"; false; }
  [[ "$output" == *'Overall: REVIEW'* ]] || { echo "$output"; false; }
  [[ "$output" != *'Overall: MERGEABLE'* ]] || { echo "$output"; false; }

  STUB_RC_0=2 run bash -c "cd '$PROJECT_DIR' && '$STUB/scripts/run-all.sh' --mode=review --range=main..HEAD --branch=feat/clean"
  [ "$status" -eq 2 ] || { echo "$output"; false; }
  [[ "$output" == *'Overall: REVIEW (NEEDS CHANGES)'* ]] || { echo "$output"; false; }
  [[ "$output" != *'Overall: NEEDS CHANGES'* ]] || { echo "$output"; false; }

  STUB_RC_0=1 run bash -c "cd '$PROJECT_DIR' && '$STUB/scripts/run-all.sh' --mode=review --range=main..HEAD --branch=feat/clean"
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *'Overall: REVIEW (BLOCKED)'* ]] || { echo "$output"; false; }
}

@test "W15: checks mode runs check-tests.sh in full scope (no docs-only shortcut, no verdict reuse)" {
  cp "$REAL_SCRIPTS/check-tests.sh" "$STUB/scripts/check-tests.sh"
  cp "$REAL_SCRIPTS/lib/docs-policy.py" "$STUB/scripts/lib/docs-policy.py"
  local ran_mark="$BATS_TEST_TMPDIR/tests-ran"
  mkdir -p "$PROJECT_DIR/.claude/skills/process-gate-local" "$PROJECT_DIR/docs/records"
  cat > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" <<EOF
PROCESS_GATE_STACK_PROFILE=n-a
PROCESS_GATE_TYPECHECK_CMD=:
PROCESS_GATE_LINT_CMD=:
PROCESS_GATE_TEST_CMD="echo ran >> '$ran_mark'"
EOF
  printf 'allow ^docs/records/.*\\.md$\n' > "$PROJECT_DIR/.claude/skills/process-gate-local/docs-only-tests.policy"
  git -C "$PROJECT_DIR" add .claude/skills/process-gate-local
  git -C "$PROJECT_DIR" commit -qm "chore: base policy"
  local base_sha head_sha
  base_sha="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  printf 'record\n' > "$PROJECT_DIR/docs/records/note.md"
  git -C "$PROJECT_DIR" add docs/records/note.md
  git -C "$PROJECT_DIR" commit -qm "docs: add note"
  head_sha="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  # First run on a docs-only diff: checks mode ignores docs-only-tests.policy and runs full suite.
  run bash -c "cd '$PROJECT_DIR' && TRELLIS_HOME='$BATS_TEST_TMPDIR/no-trellis-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/no-launcher' '$STUB/scripts/run-all.sh' --mode=checks --range='$base_sha..$head_sha'"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *'Tests: full'* ]] || { echo "$output"; false; }
  [ "$(wc -l < "$ran_mark" | tr -d ' ')" -eq 1 ]

  # Second run on the exact same committed tree: checks mode does NOT reuse the verdict.
  run bash -c "cd '$PROJECT_DIR' && TRELLIS_HOME='$BATS_TEST_TMPDIR/no-trellis-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/no-launcher' '$STUB/scripts/run-all.sh' --mode=checks --range='$base_sha..$head_sha'"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *'Tests: full'* ]] || { echo "$output"; false; }
  [ "$(wc -l < "$ran_mark" | tr -d ' ')" -eq 2 ]
}

@test "W15: every row that blocks --mode=merge blocks --mode=checks or --mode=review (checks U review = merge)" {
  cp "$REAL_SCRIPTS/lib/validator-env.sh" "$STUB/scripts/lib/validator-env.sh"
  # Rows 0, 1, 2, 3, 4, 6 via STUB_RC_<idx>=1.
  local idx m_rc c_rc r_rc
  for idx in 0 1 2 3 4 6; do
    eval "STUB_RC_$idx=1"
    export "STUB_RC_$idx"
    run_all merge;  m_rc=$status
    run_all checks; c_rc=$status
    run_all review; r_rc=$status
    unset "STUB_RC_$idx"
    [ "$m_rc" -eq 1 ] || { echo "idx $idx did not block merge (rc=$m_rc)"; false; }
    [ "$c_rc" -eq 1 ] || [ "$r_rc" -eq 1 ] || { echo "idx $idx blocked merge but passed both checks ($c_rc) and review ($r_rc)"; false; }
  done

  # Row 8 (enforced anti-slop failure): blocks merge and checks.
  STUB_RC_8=1 STUB_LEVEL_8="fail Anti-slop: enforced violation" run_all merge;  m_rc=$status
  STUB_RC_8=1 STUB_LEVEL_8="fail Anti-slop: enforced violation" run_all checks; c_rc=$status
  [ "$m_rc" -eq 1 ] && [ "$c_rc" -eq 1 ] || false

  # Row 5 (stack validator failure): blocks merge and checks.
  mkdir -p "$PROJECT_DIR/.claude/skills/process-gate-local"
  printf 'exit 1\n' > "$PROJECT_DIR/.claude/skills/process-gate-local/fail-val.sh"
  cat > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" <<'EOF'
PROCESS_GATE_STACK_PROFILE="custom"
PROCESS_GATE_STACK_VALIDATORS=("fail-val.sh")
EOF
  git -C "$PROJECT_DIR" add .claude/skills/process-gate-local
  git -C "$PROJECT_DIR" commit -qm "chore: add failing validator"
  local vbase vhead
  vbase="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  git -C "$PROJECT_DIR" commit --allow-empty -qm "chore: head"
  vhead="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  unset PROCESS_GATE_STACK_PROFILE
  run bash -c "cd '$PROJECT_DIR' && '$STUB/scripts/run-all.sh' --mode=merge --range='$vbase..$vhead'";  m_rc=$status
  run bash -c "cd '$PROJECT_DIR' && '$STUB/scripts/run-all.sh' --mode=checks --range='$vbase..$vhead'"; c_rc=$status
  [ "$m_rc" -eq 1 ] && [ "$c_rc" -eq 1 ] || false

  # Gate-config change without approval: blocks merge and review, while checks runs suites unblocked!
  git -C "$PROJECT_DIR" reset --hard "$vbase"
  printf 'exit 0\n' > "$PROJECT_DIR/.claude/skills/process-gate-local/fail-val.sh"
  git -C "$PROJECT_DIR" commit -am "chore: passing validator base"
  vbase="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  printf '# gate config edit\n' >> "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh"
  git -C "$PROJECT_DIR" commit -am "chore: edit config in PR"
  vhead="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  local fakebin="$BATS_TEST_TMPDIR/no-gh"
  mkdir -p "$fakebin"
  ln -s "$(command -v git)" "$fakebin/git"
  ln -s "$(command -v python3)" "$fakebin/python3"
  run bash -c "cd '$PROJECT_DIR' && PATH='$fakebin:/usr/bin:/bin' '$STUB/scripts/run-all.sh' --mode=merge --range='$vbase..$vhead'";  m_rc=$status
  run bash -c "cd '$PROJECT_DIR' && '$STUB/scripts/run-all.sh' --mode=checks --range='$vbase..$vhead'"; c_rc=$status
  [ "$c_rc" -eq 0 ] || { echo "checks failed unexpectedly: $output"; false; }
  run bash -c "cd '$PROJECT_DIR' && PATH='$fakebin:/usr/bin:/bin' '$STUB/scripts/run-all.sh' --mode=review --range='$vbase..$vhead'"; r_rc=$status
  [ "$m_rc" -eq 1 ]
  [ "$c_rc" -eq 0 ]
  [ "$r_rc" -eq 1 ]

  # Optional check-review.sh row: blocks merge and review when present and failing.
  printf '#!/usr/bin/env bash\necho "fail Review: missing verdict"\nexit 1\n' > "$STUB/scripts/check-review.sh"
  chmod +x "$STUB/scripts/check-review.sh"
  run bash -c "cd '$PROJECT_DIR' && '$STUB/scripts/run-all.sh' --mode=merge --range='$vbase..$vbase'";  m_rc=$status
  run bash -c "cd '$PROJECT_DIR' && '$STUB/scripts/run-all.sh' --mode=review --range='$vbase..$vbase'"; r_rc=$status
  [ "$m_rc" -eq 1 ] && [ "$r_rc" -eq 1 ]
}

@test "W15: fast push profile activates only when PROCESS_GATE_SPLIT=1 in base, mode=push, no tag, not target=main" {
  cp "$REAL_SCRIPTS/check-tests.sh" "$STUB/scripts/check-tests.sh"
  local full_mark="$BATS_TEST_TMPDIR/full-ran" fast_mark="$BATS_TEST_TMPDIR/fast-ran"
  local heavy_mark="$BATS_TEST_TMPDIR/heavy-ran" sec_mark="$BATS_TEST_TMPDIR/sec-ran"
  printf '#!/usr/bin/env bash\ntouch %q\nexit 0\n' "$sec_mark" > "$STUB/scripts/check-security-diff.sh"
  chmod +x "$STUB/scripts/check-security-diff.sh"
  cat > "$BATS_TEST_TMPDIR/heavy-launcher" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = heavy ] && [ "\${2:-}" = --check ]; then
  echo "trellis heavy: ok (heavy_slots=1, heavy_light_slots=1, process_gate_slots=1, process_gate_protocol=2, slots in /tmp)"
  exit 0
fi
touch '$heavy_mark'
while [ "\$#" -gt 0 ]; do [ "\$1" = -- ] && { shift; exec "\$@"; }; shift; done
EOF
  chmod +x "$BATS_TEST_TMPDIR/heavy-launcher"

  local bare_remote="$BATS_TEST_TMPDIR/fast-push-origin.git"
  git init -q --bare -b main "$bare_remote"
  git -C "$PROJECT_DIR" remote add origin "$bare_remote"

  # 1. Split off (explicit opt-out PROCESS_GATE_SPLIT=0): push runs full gate (security-diff + heavy slot + full test cmd, no push-check-timing).
  mkdir -p "$PROJECT_DIR/.claude/skills/process-gate-local"
  cat > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" <<EOF
PROCESS_GATE_SPLIT=0
PROCESS_GATE_STACK_PROFILE=n-a
PROCESS_GATE_TYPECHECK_CMD=:
PROCESS_GATE_LINT_CMD=:
PROCESS_GATE_TEST_CMD="touch '$full_mark'"
PROCESS_GATE_FAST_TEST_CMD="touch '$fast_mark'"
EOF
  git -C "$PROJECT_DIR" add .claude/skills/process-gate-local
  git -C "$PROJECT_DIR" commit -qm "chore: split off base"
  local b0 h0
  b0="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  git -C "$PROJECT_DIR" push -q origin main
  git -C "$bare_remote" symbolic-ref HEAD refs/heads/main
  git -C "$PROJECT_DIR" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main

  printf 'code\n' > "$PROJECT_DIR/code.txt"
  git -C "$PROJECT_DIR" add code.txt
  git -C "$PROJECT_DIR" commit -qm "feat: change under split off"
  h0="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  # Even if caller exports PROCESS_GATE_SPLIT=1 in env or sets it on the PR branch, base=0 wins!
  printf 'PROCESS_GATE_SPLIT=1\n' >> "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh"
  git -C "$PROJECT_DIR" commit -am "feat: PR tries to flip split on"
  h0="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  run bash -c "cd '$PROJECT_DIR' && PROCESS_GATE_SPLIT=1 TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/heavy-launcher' '$STUB/scripts/run-all.sh' --mode=push --fast-eligible=origin --range='$b0..$h0'"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -f "$full_mark" ]
  [ -f "$heavy_mark" ]
  [ -f "$sec_mark" ]
  [ ! -f "$fast_mark" ]
  [[ "$output" != *'push-check-timing:'* ]] || { echo "$output"; false; }

  # 2. Split on in base: push runs fast profile (fast cmd, skips heavy slot & security-diff, emits timing receipt).
  rm -f "$full_mark" "$fast_mark" "$heavy_mark" "$sec_mark"
  cat > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" <<EOF
PROCESS_GATE_SPLIT=1
PROCESS_GATE_PUSH_CAP_SECONDS=2
PROCESS_GATE_STACK_PROFILE=n-a
PROCESS_GATE_TYPECHECK_CMD=:
PROCESS_GATE_LINT_CMD=:
PROCESS_GATE_TEST_CMD="touch '$full_mark'"
PROCESS_GATE_FAST_TEST_CMD="touch '$fast_mark'"
EOF
  git -C "$PROJECT_DIR" commit -am "chore: split on base"
  local b1 h1
  b1="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  git -C "$PROJECT_DIR" push -q -f origin main
  git -C "$PROJECT_DIR" commit --allow-empty -qm "feat: fast push change"
  h1="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  run bash -c "cd '$PROJECT_DIR' && TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/heavy-launcher' '$STUB/scripts/run-all.sh' --mode=push --fast-eligible=origin --range='$b1..$h1'"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -f "$fast_mark" ]
  [ ! -f "$full_mark" ]
  [ ! -f "$heavy_mark" ]
  [ ! -f "$sec_mark" ]
  [[ "$output" == *'Tests: affected (fast-push)'* ]] || { echo "$output"; false; }
  [[ "$output" == *'push-check-timing: elapsed_s='*' cap_s=2 split=1 scope=affected (fast-push)'* ]] || { echo "$output"; false; }

  # 3. Tag push, --target=main, or missing --fast-eligible with split=1 do NOT use fast push profile.
  rm -f "$full_mark" "$fast_mark" "$heavy_mark" "$sec_mark"
  run bash -c "cd '$PROJECT_DIR' && TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/heavy-launcher' '$STUB/scripts/run-all.sh' --mode=push --range='$b1..$h1'"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -f "$full_mark" ] && [ -f "$sec_mark" ] && [ ! -f "$fast_mark" ] || false

  rm -f "$full_mark" "$fast_mark" "$heavy_mark" "$sec_mark"
  run bash -c "cd '$PROJECT_DIR' && TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/heavy-launcher' '$STUB/scripts/run-all.sh' --mode=push --fast-eligible=origin --tag-push --range='$b1..$h1'"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -f "$full_mark" ] && [ -f "$sec_mark" ] && [ ! -f "$fast_mark" ] || false

  rm -f "$full_mark" "$fast_mark" "$heavy_mark" "$sec_mark"
  run bash -c "cd '$PROJECT_DIR' && TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/heavy-launcher' '$STUB/scripts/run-all.sh' --mode=push --fast-eligible=origin --target=main --range='$b1..$h1'"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -f "$full_mark" ] && [ -f "$sec_mark" ] && [ ! -f "$fast_mark" ] || false

  # 4. At the cap: slow fast test is stopped and recorded as deferred (push-cap), push goes through (warn rc 2),
  #    while deferred (push-cap) is rejected as invalid in merge and checks modes!
  cat > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" <<EOF
PROCESS_GATE_SPLIT=1
PROCESS_GATE_PUSH_CAP_SECONDS=1
PROCESS_GATE_STACK_PROFILE=n-a
PROCESS_GATE_TYPECHECK_CMD=:
PROCESS_GATE_LINT_CMD=:
PROCESS_GATE_TEST_CMD="echo full"
PROCESS_GATE_FAST_TEST_CMD="sleep 5"
EOF
  git -C "$PROJECT_DIR" commit -am "chore: slow fast cmd base"
  local b2 h2
  b2="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  git -C "$PROJECT_DIR" push -q -f origin main
  git -C "$PROJECT_DIR" commit --allow-empty -qm "feat: slow push"
  h2="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  run bash -c "cd '$PROJECT_DIR' && TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/heavy-launcher' '$STUB/scripts/run-all.sh' --mode=push --fast-eligible=origin --range='$b2..$h2'"
  [ "$status" -eq 2 ] || { echo "expected rc 2 (warn), got $status: $output"; false; }
  [[ "$output" == *'Tests: deferred (push-cap)'* ]] || { echo "$output"; false; }
  [[ "$output" == *'Overall: NEEDS CHANGES'* ]] || { echo "$output"; false; }
  [[ "$output" == *'push-check-timing:'*'scope=deferred (push-cap)'* ]] || { echo "$output"; false; }

  # Forged deferred (push-cap) scope in merge or checks mode fails closed!
  printf '#!/usr/bin/env bash\necho "  Tests: deferred (push-cap)"\nexit 0\n' > "$STUB/scripts/check-tests.sh"
  for strict_mode in merge checks; do
    run bash -c "cd '$PROJECT_DIR' && '$STUB/scripts/run-all.sh' --mode=$strict_mode --range='$b2..$h2'"
    [ "$status" -eq 1 ] || { echo "$strict_mode accepted deferred (push-cap): $output"; false; }
  done

  # 5. B-ESC "escaped" record in last-verified.json blocks immediately and is NEVER deferred by the cap.
  cp "$REAL_SCRIPTS/check-tests.sh" "$STUB/scripts/check-tests.sh"
  mkdir -p "$PROJECT_DIR/.git/trellis-local"
  chmod 700 "$PROJECT_DIR/.git/trellis-local"
  printf '{"schema_version":1,"head":"%s","tree_fingerprint":"%s tree","stop_key":"","checks_run":0,"commands":[],"harness":"claude","verified_at":"","unverified":"escaped after 2 blocks","tree_clean":true}\n' \
    "$h2" "$h2" > "$PROJECT_DIR/.git/trellis-local/last-verified.json"
  chmod 600 "$PROJECT_DIR/.git/trellis-local/last-verified.json"

  run bash -c "cd '$PROJECT_DIR' && TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/heavy-launcher' '$STUB/scripts/run-all.sh' --mode=push --fast-eligible=origin --range='$b2..$h2'"
  [ "$status" -eq 1 ] || { echo "escaped record did not block fast push: $output"; false; }
  [[ "$output" == *'tests: stop escape:'*'escaped after 2 blocks'* ]] || { echo "$output"; false; }
  [[ "$output" == *'Overall: BLOCKED'* ]] || { echo "$output"; false; }
}

@test "W15 H2 (R1): PROCESS_GATE_SPLIT=1 committed on a PR branch's previous push cannot enable fast push on the next push" {
  cp "$REAL_SCRIPTS/check-tests.sh" "$STUB/scripts/check-tests.sh"
  local full_mark="$BATS_TEST_TMPDIR/h2-full" fast_mark="$BATS_TEST_TMPDIR/h2-fast"
  local bare_remote="$BATS_TEST_TMPDIR/h2-origin.git"
  git init -q --bare -b main "$bare_remote"
  git -C "$PROJECT_DIR" remote add origin "$bare_remote"

  mkdir -p "$PROJECT_DIR/.claude/skills/process-gate-local"
  cat > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" <<EOF
PROCESS_GATE_SPLIT=0
PROCESS_GATE_STACK_PROFILE=n-a
PROCESS_GATE_TYPECHECK_CMD=:
PROCESS_GATE_LINT_CMD=:
PROCESS_GATE_TEST_CMD="touch '$full_mark'"
EOF
  git -C "$PROJECT_DIR" add .claude
  git -C "$PROJECT_DIR" commit -qm "chore: default base, split off"
  git -C "$PROJECT_DIR" push -q origin main
  git -C "$bare_remote" symbolic-ref HEAD refs/heads/main
  git -C "$PROJECT_DIR" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main

  # PR branch first push commits PROCESS_GATE_SPLIT=1 and FAST_TEST_CMD.
  git -C "$PROJECT_DIR" switch -qc feat/x
  printf 'PROCESS_GATE_SPLIT=1\nPROCESS_GATE_FAST_TEST_CMD="touch %s"\n' "$fast_mark" \
    >> "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh"
  git -C "$PROJECT_DIR" commit -qam "chore: flip split on PR branch"
  local pushed head
  pushed="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  git -C "$PROJECT_DIR" push -q origin feat/x

  # Second push on PR branch has range <remote PR tip>..<local tip> (pushed..head),
  # so range base has PROCESS_GATE_SPLIT=1, while remote default tip still has split off!
  git -C "$PROJECT_DIR" commit --allow-empty -qm "feat: next push on PR branch"
  head="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  run bash -c "cd '$PROJECT_DIR' && TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/no-launcher' '$STUB/scripts/run-all.sh' --mode=push --fast-eligible=origin --range='$pushed..$head'"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -f "$full_mark" ]
  [ ! -f "$fast_mark" ]
  [[ "$output" != *'push-check-timing:'* ]] || { echo "$output"; false; }

  # Conversely, if default tip has split=1 with FAST_TEST_CMD=safe, a PR branch's earlier push
  # cannot override FAST_TEST_CMD to `true` on its second push!
  local safe_fast="$BATS_TEST_TMPDIR/h2-safe-fast" rogue_fast="$BATS_TEST_TMPDIR/h2-rogue-fast"
  git -C "$PROJECT_DIR" switch -q main
  cat > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" <<EOF
PROCESS_GATE_SPLIT=1
PROCESS_GATE_STACK_PROFILE=n-a
PROCESS_GATE_TYPECHECK_CMD=:
PROCESS_GATE_LINT_CMD=:
PROCESS_GATE_TEST_CMD="touch '$full_mark'"
PROCESS_GATE_FAST_TEST_CMD="touch '$safe_fast'"
EOF
  git -C "$PROJECT_DIR" commit -qam "chore: default enables split with safe fast cmd"
  git -C "$PROJECT_DIR" push -q origin main

  git -C "$PROJECT_DIR" switch -qc feat/y main
  cat > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" <<EOF
PROCESS_GATE_SPLIT=1
PROCESS_GATE_STACK_PROFILE=n-a
PROCESS_GATE_TYPECHECK_CMD=:
PROCESS_GATE_LINT_CMD=:
PROCESS_GATE_TEST_CMD="touch '$full_mark'"
PROCESS_GATE_FAST_TEST_CMD="touch '$rogue_fast'"
EOF
  git -C "$PROJECT_DIR" commit -qam "chore: PR branch tries to swap FAST_TEST_CMD"
  pushed="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  git -C "$PROJECT_DIR" commit --allow-empty -qm "feat: second push after rogue fast cmd"
  head="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  rm -f "$full_mark" "$safe_fast" "$rogue_fast"
  run bash -c "cd '$PROJECT_DIR' && TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/no-launcher' '$STUB/scripts/run-all.sh' --mode=push --fast-eligible=origin --range='$pushed..$head'"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -f "$safe_fast" ]
  [ ! -f "$rogue_fast" ]
}

@test "W15 H3 (R2, R3): fast-push cap kills TERM-ignoring children and returns without waiting on setsid stdout holders" {
  cp "$REAL_SCRIPTS/check-tests.sh" "$STUB/scripts/check-tests.sh"
  local bare_remote="$BATS_TEST_TMPDIR/h3-origin.git"
  git init -q --bare -b main "$bare_remote"
  git -C "$PROJECT_DIR" remote add origin "$bare_remote"
  mkdir -p "$PROJECT_DIR/.claude/skills/process-gate-local"

  # R2: TERM-ignoring child (`trap '' TERM; sleep 20`) is hard-killed by timeout -k 5 within cap + 10s, leaving no survivor.
  local token_r2="trellis-h3-r2-$$-$RANDOM"
  cat > "$PROJECT_DIR/rv-r2.sh" <<EOF
trap '' TERM
exec -a "$token_r2" sleep 20
EOF
  cat > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" <<'EOF'
PROCESS_GATE_SPLIT=1
PROCESS_GATE_PUSH_CAP_SECONDS=1
PROCESS_GATE_STACK_PROFILE=n-a
PROCESS_GATE_TYPECHECK_CMD=:
PROCESS_GATE_LINT_CMD=:
PROCESS_GATE_TEST_CMD="echo full"
PROCESS_GATE_FAST_TEST_CMD="bash rv-r2.sh"
EOF
  git -C "$PROJECT_DIR" add .claude rv-r2.sh
  git -C "$PROJECT_DIR" commit -qm "chore: r2 base"
  local b h t0 el
  b="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  git -C "$PROJECT_DIR" push -q origin main
  git -C "$bare_remote" symbolic-ref HEAD refs/heads/main
  git -C "$PROJECT_DIR" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  git -C "$PROJECT_DIR" commit --allow-empty -qm "feat: r2 head"
  h="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  t0=$SECONDS
  run bash -c "cd '$PROJECT_DIR' && TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/no-launcher' '$STUB/scripts/run-all.sh' --mode=push --fast-eligible=origin --range='$b..$h'"
  el=$((SECONDS - t0))
  [ "$status" -eq 2 ] || { echo "$output"; false; }
  [[ "$output" == *'Tests: deferred (push-cap)'* ]] || { echo "$output"; false; }
  [ "$el" -le 11 ] || { echo "R2 elapsed=${el}s exceeded cap + 10s"; false; }
  ! pgrep -f "$token_r2" >/dev/null 2>&1 || { pkill -9 -f "$token_r2" 2>/dev/null || true; echo "R2 process survived!"; false; }

  # R3: setsid grandchild holding stdout open cannot block command completion beyond cap + 10s; main child is dead.
  local token_r3_main="trellis-h3-r3-main-$$-$RANDOM"
  local token_r3_orphan="trellis-h3-r3-orphan-$$-$RANDOM"
  cat > "$PROJECT_DIR/rv-r3.sh" <<EOF
perl -MPOSIX -e 'if (fork() == 0) { POSIX::setsid(); exec { "/bin/sleep" } "$token_r3_orphan", "25"; }'
exec -a "$token_r3_main" sleep 20
EOF
  cat > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" <<'EOF'
PROCESS_GATE_SPLIT=1
PROCESS_GATE_PUSH_CAP_SECONDS=1
PROCESS_GATE_STACK_PROFILE=n-a
PROCESS_GATE_TYPECHECK_CMD=:
PROCESS_GATE_LINT_CMD=:
PROCESS_GATE_TEST_CMD="echo full"
PROCESS_GATE_FAST_TEST_CMD="bash rv-r3.sh"
EOF
  git -C "$PROJECT_DIR" add .claude rv-r3.sh
  git -C "$PROJECT_DIR" commit -qm "chore: r3 base"
  b="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  git -C "$PROJECT_DIR" push -q -f origin main
  git -C "$PROJECT_DIR" commit --allow-empty -qm "feat: r3 head"
  h="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  t0=$SECONDS
  run bash -c "cd '$PROJECT_DIR' && TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/no-launcher' '$STUB/scripts/run-all.sh' --mode=push --fast-eligible=origin --range='$b..$h'"
  el=$((SECONDS - t0))
  pkill -9 -f "$token_r3_orphan" 2>/dev/null || true
  [ "$status" -eq 2 ] || { echo "$output"; false; }
  [[ "$output" == *'Tests: deferred (push-cap)'* ]] || { echo "$output"; false; }
  [ "$el" -le 11 ] || { echo "R3 elapsed=${el}s exceeded cap + 10s"; false; }
  ! pgrep -f "$token_r3_main" >/dev/null 2>&1 || { pkill -9 -f "$token_r3_main" 2>/dev/null || true; echo "R3 main process survived!"; false; }
}

@test "W15 M1 (R5): a fast command that immediately exits 124 or 142 fails closed instead of deferring" {
  cp "$REAL_SCRIPTS/check-tests.sh" "$STUB/scripts/check-tests.sh"
  local bare_remote="$BATS_TEST_TMPDIR/m1-origin.git"
  git init -q --bare -b main "$bare_remote"
  git -C "$PROJECT_DIR" remote add origin "$bare_remote"
  mkdir -p "$PROJECT_DIR/.claude/skills/process-gate-local"

  for code in 124 142; do
    printf 'echo FAILING_%s\nexit %s\n' "$code" "$code" > "$PROJECT_DIR/rv-m1.sh"
    cat > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" <<'EOF'
PROCESS_GATE_SPLIT=1
PROCESS_GATE_PUSH_CAP_SECONDS=30
PROCESS_GATE_STACK_PROFILE=n-a
PROCESS_GATE_TYPECHECK_CMD=:
PROCESS_GATE_LINT_CMD=:
PROCESS_GATE_TEST_CMD="echo full"
PROCESS_GATE_FAST_TEST_CMD="bash rv-m1.sh"
EOF
    git -C "$PROJECT_DIR" add .claude rv-m1.sh
    git -C "$PROJECT_DIR" commit -qm "chore: m1 base $code"
    local b h
    b="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
    git -C "$PROJECT_DIR" push -q -f origin main
    git -C "$bare_remote" symbolic-ref HEAD refs/heads/main
    git -C "$PROJECT_DIR" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
    git -C "$PROJECT_DIR" commit --allow-empty -qm "feat: m1 head $code"
    h="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

    run bash -c "cd '$PROJECT_DIR' && TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/no-launcher' '$STUB/scripts/run-all.sh' --mode=push --fast-eligible=origin --range='$b..$h'"
    [ "$status" -eq 1 ] || { echo "code $code did not block: status=$status output=$output"; false; }
    [[ "$output" == *"exited $code"* ]] || { echo "$output"; false; }
    [[ "$output" == *'Overall: BLOCKED'* ]] || { echo "$output"; false; }
    [[ "$output" != *'deferred (push-cap)'* ]] || { echo "$output"; false; }
  done
}

@test "W15 M2 (R4): B-ESC refuses an escaped record on every push, split on or off, and fails closed on unreadable records" {
  cp "$REAL_SCRIPTS/check-tests.sh" "$STUB/scripts/check-tests.sh"
  local bare_remote="$BATS_TEST_TMPDIR/m2-origin.git"
  git init -q --bare -b main "$bare_remote"
  git -C "$PROJECT_DIR" remote add origin "$bare_remote"
  mkdir -p "$PROJECT_DIR/.claude/skills/process-gate-local" "$PROJECT_DIR/.git/trellis-local"
  chmod 700 "$PROJECT_DIR/.git/trellis-local"

  # 1. With split OFF, an escaped record for the head still refuses the push
  # (release behaviour: one shared refusal on every push). Merge mode is not a push.
  cat > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" <<'EOF'
PROCESS_GATE_SPLIT=0
PROCESS_GATE_STACK_PROFILE=n-a
PROCESS_GATE_TYPECHECK_CMD=:
PROCESS_GATE_LINT_CMD=:
PROCESS_GATE_TEST_CMD="echo full"
EOF
  git -C "$PROJECT_DIR" add .claude
  git -C "$PROJECT_DIR" commit -qm "chore: m2 split off base"
  local b h
  b="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  git -C "$PROJECT_DIR" push -q origin main
  git -C "$bare_remote" symbolic-ref HEAD refs/heads/main
  git -C "$PROJECT_DIR" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  git -C "$PROJECT_DIR" commit --allow-empty -qm "feat: m2 head"
  h="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  printf '{"head":"%s","unverified":"escaped after 2 blocks","tree_clean":true}\n' "$h" \
    > "$PROJECT_DIR/.git/trellis-local/last-verified.json"
  chmod 600 "$PROJECT_DIR/.git/trellis-local/last-verified.json"

  run bash -c "cd '$PROJECT_DIR' && TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/no-launcher' '$STUB/scripts/run-all.sh' --mode=push --fast-eligible=origin --range='$b..$h'"
  [ "$status" -eq 1 ] && [[ "$output" == *'tests: stop escape:'*'escaped after 2 blocks'* ]] || { echo "split off push not refused: $output"; false; }
  run bash -c "cd '$PROJECT_DIR' && TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/no-launcher' '$STUB/scripts/run-all.sh' --mode=merge --range='$b..$h'"
  [ "$status" -eq 0 ] || { echo "split off merge blocked: $output"; false; }

  # 2. With split ON, escaped record for head + tree_clean=true blocks; tree_clean=false or other head passes; unreadable JSON fails closed!
  cat > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" <<'EOF'
PROCESS_GATE_SPLIT=1
PROCESS_GATE_STACK_PROFILE=n-a
PROCESS_GATE_TYPECHECK_CMD=:
PROCESS_GATE_LINT_CMD=:
PROCESS_GATE_TEST_CMD="echo full"
PROCESS_GATE_FAST_TEST_CMD="echo fast"
EOF
  git -C "$PROJECT_DIR" commit -qam "chore: m2 split on base"
  b="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  git -C "$PROJECT_DIR" push -q -f origin main
  git -C "$PROJECT_DIR" commit --allow-empty -qm "feat: m2 split on head"
  h="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  # tree_clean=false -> does not speak for committed head -> passes.
  printf '{"head":"%s","unverified":"escaped after 2 blocks","tree_clean":false}\n' "$h" \
    > "$PROJECT_DIR/.git/trellis-local/last-verified.json"
  run bash -c "cd '$PROJECT_DIR' && TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/no-launcher' '$STUB/scripts/run-all.sh' --mode=push --fast-eligible=origin --range='$b..$h'"
  [ "$status" -eq 0 ] || { echo "tree_clean=false blocked: $output"; false; }

  # Mismatched head -> passes.
  printf '{"head":"%s","unverified":"escaped after 2 blocks","tree_clean":true}\n' "$b" \
    > "$PROJECT_DIR/.git/trellis-local/last-verified.json"
  run bash -c "cd '$PROJECT_DIR' && TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/no-launcher' '$STUB/scripts/run-all.sh' --mode=push --fast-eligible=origin --range='$b..$h'"
  [ "$status" -eq 0 ] || { echo "other head blocked: $output"; false; }

  # Corrupt / unreadable JSON -> fails closed!
  printf '{corrupt json\n' > "$PROJECT_DIR/.git/trellis-local/last-verified.json"
  run bash -c "cd '$PROJECT_DIR' && TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/no-launcher' '$STUB/scripts/run-all.sh' --mode=push --fast-eligible=origin --range='$b..$h'"
  [ "$status" -eq 1 ] || { echo "corrupt JSON did not fail closed: $output"; false; }
  [[ "$output" == *'tests: stop escape:'*'unreadable last-verified.json'* ]] || { echo "$output"; false; }
}

@test "W15 M3: affected (fast-push) satisfies Stop-deferral on a passing fast push, never on no-tests, merge, checks, or non-fast push" {
  cp "$REAL_SCRIPTS/check-tests.sh" "$STUB/scripts/check-tests.sh"
  local bare_remote="$BATS_TEST_TMPDIR/m3-origin.git"
  git init -q --bare -b main "$bare_remote"
  git -C "$PROJECT_DIR" remote add origin "$bare_remote"
  mkdir -p "$PROJECT_DIR/.claude/skills/process-gate-local" "$PROJECT_DIR/.git/trellis-local"
  chmod 700 "$PROJECT_DIR/.git/trellis-local"

  cat > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" <<'EOF'
PROCESS_GATE_SPLIT=1
PROCESS_GATE_STACK_PROFILE=n-a
PROCESS_GATE_TYPECHECK_CMD=:
PROCESS_GATE_LINT_CMD=:
PROCESS_GATE_TEST_CMD="echo full"
PROCESS_GATE_FAST_TEST_CMD="echo fast"
EOF
  git -C "$PROJECT_DIR" add .claude
  git -C "$PROJECT_DIR" commit -qm "chore: m3 base"
  local b h
  b="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  git -C "$PROJECT_DIR" push -q origin main
  git -C "$bare_remote" symbolic-ref HEAD refs/heads/main
  git -C "$PROJECT_DIR" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  git -C "$PROJECT_DIR" commit --allow-empty -qm "feat: m3 head"
  h="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  # 1. Stop-deferral record for tests on head: passing affected (fast-push) satisfies pg_stop_deferral_guard (merge/checks runs full).
  printf '{"schema_version":1,"head":"%s","tree_fingerprint":"%s tree","stop_key":"","checks_run":0,"commands":[],"harness":"claude","verified_at":"","unverified":"deferred to the push gate","deferred":["package test script"],"tree_clean":true}\n' \
    "$h" "$h" > "$PROJECT_DIR/.git/trellis-local/last-verified.json"
  chmod 600 "$PROJECT_DIR/.git/trellis-local/last-verified.json"

  run bash -c "cd '$PROJECT_DIR' && TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/no-launcher' '$STUB/scripts/run-all.sh' --mode=push --fast-eligible=origin --range='$b..$h'"
  [ "$status" -eq 0 ] || { echo "passing affected (fast-push) did not satisfy stop deferral: $output"; false; }
  [[ "$output" != *'tests: stop deferral:'* ]] || { echo "$output"; false; }
  [[ "$output" == *'Tests: affected (fast-push)'* ]] || { echo "$output"; false; }
  rm -f "$PROJECT_DIR/.git/trellis-local/last-verified.json"

  # 2. Forged affected (fast-push) scope in merge, checks, or non-fast push fails closed!
  printf '#!/usr/bin/env bash\necho "  Tests: affected (fast-push)"\nexit 0\n' > "$STUB/scripts/check-tests.sh"
  for strict_mode in merge checks push; do
    run bash -c "cd '$PROJECT_DIR' && '$STUB/scripts/run-all.sh' --mode=$strict_mode --range='$b..$h'"
    [ "$status" -eq 1 ] || { echo "$strict_mode accepted affected (fast-push) without fast-push active: $output"; false; }
  done
}

@test "push: gate-config-only range skips broken BASE battery with warn and runs cheap rows; extra file, twin drift, and merge mode run battery" {
  cp "$REAL_SCRIPTS/check-tests.sh" "$STUB/scripts/check-tests.sh"
  local bat_mark="$BATS_TEST_TMPDIR/cfg-only-bat"
  mkdir -p "$PROJECT_DIR/.claude/skills/process-gate-local" "$PROJECT_DIR/.agents/skills/process-gate-local"
  cat > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" <<EOF
PROCESS_GATE_STACK_PROFILE=n-a
PROCESS_GATE_TYPECHECK_CMD=:
PROCESS_GATE_LINT_CMD=:
PROCESS_GATE_TEST_CMD="touch '$bat_mark' && exit 1"
EOF
  cp "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" \
    "$PROJECT_DIR/.agents/skills/process-gate-local/local.config.sh"
  git -C "$PROJECT_DIR" add .claude .agents
  git -C "$PROJECT_DIR" commit -qm "chore: broken base config"
  local b h
  b="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  # Positive case: identical twins of local.config.sh updated -> push warns and skips battery; banner and cheap rows run.
  git -C "$PROJECT_DIR" switch -qc fix/gate-timeout "$b"
  printf 'PROCESS_GATE_TEST_TIMEOUT=7200\n' >> "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh"
  cp "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" \
    "$PROJECT_DIR/.agents/skills/process-gate-local/local.config.sh"
  git -C "$PROJECT_DIR" commit -qam "chore: raise timeout in both twins"
  h="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  rm -f "$bat_mark"
  run bash -c "cd '$PROJECT_DIR' && TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/no-launcher' '$STUB/scripts/run-all.sh' --mode=push --range='$b..$h'"
  [ "$status" -eq 2 ] || { echo "expected NEEDS CHANGES (2), got $status: $output"; false; }
  [ ! -f "$bat_mark" ] || { echo "battery ran on gate-config-only push: $output"; false; }
  [[ "$output" == *"gate config changed in range: gated with BASE config; merge requires gate-config-approved: $h"* ]] || { echo "$output"; false; }
  [[ "$output" == *'Tests: deferred: gate-config-only push (merge runs the suite)'* ]] || { echo "$output"; false; }
  [[ "$output" == *'Overall: NEEDS CHANGES'* ]] || { echo "$output"; false; }

  # Cheap always-hard failure (e.g. Secrets) still blocks a gate-config-only push.
  STUB_RC_1=1 run bash -c "cd '$PROJECT_DIR' && STUB_RC_1=1 TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/no-launcher' '$STUB/scripts/run-all.sh' --mode=push --range='$b..$h'"
  [ "$status" -eq 1 ] && [[ "$output" == *'Overall: BLOCKED'* ]] || { echo "secrets failure did not block: $output"; false; }

  # Twins that differ at head run the BASE test battery and fail.
  git -C "$PROJECT_DIR" switch -qc fix/twin-drift "$b"
  printf 'PROCESS_GATE_TEST_TIMEOUT=7200\n' >> "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh"
  git -C "$PROJECT_DIR" commit -qam "chore: drift one twin"
  rm -f "$bat_mark"
  run bash -c "cd '$PROJECT_DIR' && TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/no-launcher' '$STUB/scripts/run-all.sh' --mode=push --range='$b..HEAD'"
  [ "$status" -eq 1 ] && [ -f "$bat_mark" ] || { echo "twin drift did not run battery: $output"; false; }

  # One extra file alongside identical twins runs the BASE test battery and fails.
  git -C "$PROJECT_DIR" switch -qc fix/extra-file "$h"
  printf 'x\n' > "$PROJECT_DIR/extra.txt"
  git -C "$PROJECT_DIR" add extra.txt
  git -C "$PROJECT_DIR" commit -qm "chore: add extra file"
  rm -f "$bat_mark"
  run bash -c "cd '$PROJECT_DIR' && TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/no-launcher' '$STUB/scripts/run-all.sh' --mode=push --range='$b..HEAD'"
  [ "$status" -eq 1 ] && [ -f "$bat_mark" ] || { echo "extra file did not run battery: $output"; false; }

  # Checks mode (and merge mode once approved, or tag-push / target=main) runs the suite or blocks.
  rm -f "$bat_mark"
  run bash -c "cd '$PROJECT_DIR' && TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/no-launcher' '$STUB/scripts/run-all.sh' --mode=checks --range='$b..$h'"
  [ "$status" -eq 1 ] && [ -f "$bat_mark" ] || { echo "checks mode did not run battery: $output"; false; }

  # Forged gate-config-only scope in merge, checks, tag-push, or target=main fails closed in run-all.sh.
  printf '#!/usr/bin/env bash\necho "warn Tests & coverage"\necho "  Tests: deferred: gate-config-only push (merge runs the suite)"\nexit 2\n' > "$STUB/scripts/check-tests.sh"
  for bad_args in "--mode=checks" "--mode=push --tag-push"; do
    run bash -c "cd '$PROJECT_DIR' && '$STUB/scripts/run-all.sh' $bad_args --range='$b..$h'"
    [ "$status" -eq 1 ] || { echo "$bad_args accepted forged gate-config-only scope: $output"; false; }
  done
}

@test "W15 L1: overflowing or out-of-range PROCESS_GATE_PUSH_CAP_SECONDS clamps cleanly to 120" {
  cp "$REAL_SCRIPTS/check-tests.sh" "$STUB/scripts/check-tests.sh"
  local bare_remote="$BATS_TEST_TMPDIR/l1-origin.git"
  git init -q --bare -b main "$bare_remote"
  git -C "$PROJECT_DIR" remote add origin "$bare_remote"
  mkdir -p "$PROJECT_DIR/.claude/skills/process-gate-local"

  for raw_cap in "99999999999999999999" "121" "00" "0"; do
    cat > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" <<EOF
PROCESS_GATE_SPLIT=1
PROCESS_GATE_PUSH_CAP_SECONDS=$raw_cap
PROCESS_GATE_STACK_PROFILE=n-a
PROCESS_GATE_TYPECHECK_CMD=:
PROCESS_GATE_LINT_CMD=:
PROCESS_GATE_TEST_CMD="echo full"
PROCESS_GATE_FAST_TEST_CMD="echo fast"
EOF
    git -C "$PROJECT_DIR" add .claude
    git -C "$PROJECT_DIR" commit -qm "chore: l1 base $raw_cap"
    local b h
    b="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
    git -C "$PROJECT_DIR" push -q -f origin main
    git -C "$bare_remote" symbolic-ref HEAD refs/heads/main
    git -C "$PROJECT_DIR" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
    git -C "$PROJECT_DIR" commit --allow-empty -qm "feat: l1 head $raw_cap"
    h="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

    run bash -c "cd '$PROJECT_DIR' && TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/no-launcher' '$STUB/scripts/run-all.sh' --mode=push --fast-eligible=origin --range='$b..$h'"
    [ "$status" -eq 0 ] || { echo "raw_cap=$raw_cap failed: $output"; false; }
    [[ "$output" == *' cap_s=120 split=1 '* ]] || { echo "raw_cap=$raw_cap did not clamp to 120: $output"; false; }
    [[ "$output" != *'integer expression expected'* ]] || { echo "$output"; false; }
  done
}

# H1 (u170-final review): the real check-pr.sh behind the aggregator. AI
# attribution in a pushed commit is a push failure that run-all must not
# downgrade; an ordinary PR-shape failure (a bad subject) still downgrades.
@test "push: AI attribution in a pushed commit stays BLOCKED; a bad subject alone still downgrades" {
  cp "$REAL_SCRIPTS/check-pr.sh" "$STUB/scripts/check-pr.sh"
  cp "$REAL_SCRIPTS/lib/pr.sh" "$STUB/scripts/lib/pr.sh"
  git -C "$PROJECT_DIR" checkout -q -b fix/ai-attribution
  git -C "$PROJECT_DIR" commit --allow-empty -q -m 'fix: thing' -m 'Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>'
  run_all push
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }
  [[ "$output" == *"ai-attribution: commit "*": Co-Authored-By: Claude Opus 5.5"* ]] || { echo "$output"; false; }
  [[ "$output" != *"PR-shape FAIL downgraded to WARN"* ]] || { echo "$output"; false; }

  git -C "$PROJECT_DIR" reset -q --hard HEAD~1
  git -C "$PROJECT_DIR" commit --allow-empty -q -m 'not a conventional subject'
  run_all push
  [ "$status" -eq 2 ] || { echo "$output"; false; }
  [[ "$output" == *"Overall: NEEDS CHANGES"* ]] || { echo "$output"; false; }
  [[ "$output" == *"PR-shape FAIL downgraded to WARN"* ]] || { echo "$output"; false; }
}

@test "notice: pg_log notice helper and notice row render in verdict and Findings with exit 0 and unchanged Overall" {
  # Shared lib helper exists and exits 0 via pg_exit_code notice.
  run bash -c ". '$STUB/scripts/lib/common.sh' && pg_log notice 'helper smoke' && pg_exit_code notice"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$output" = "notice helper smoke" ] || { echo "$output"; false; }

  # Stub PR hygiene (idx 0) and Docs discipline (idx 4) as notice (exit 0).
  cat > "$STUB/scripts/check-pr.sh" <<'EOF'
#!/usr/bin/env bash
echo "notice PR hygiene (range=fixture)"
echo "  branch:my-branch — does not match <type>/<kebab-slug>"
exit 0
EOF
  cat > "$STUB/scripts/check-docs.sh" <<'EOF'
#!/usr/bin/env bash
echo "notice Docs discipline (range=fixture)"
echo "  ADR: trigger path touched: package.json (reviewer: is an ADR warranted?)"
exit 0
EOF
  chmod +x "$STUB/scripts/check-pr.sh" "$STUB/scripts/check-docs.sh"

  # merge mode: Overall stays MERGEABLE (exit 0), rows render notice, Findings shown.
  run_all merge
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"PR hygiene:"*"notice"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Docs discipline:"*"notice"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: MERGEABLE"* ]] || { echo "$output"; false; }
  [[ "$output" == *"## Findings"* ]] || { echo "$output"; false; }
  [[ "$output" == *"trigger path touched: package.json (reviewer: is an ADR warranted?)"* ]] || { echo "$output"; false; }

  # push mode: Overall stays MERGEABLE (exit 0).
  run_all push
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"Overall: MERGEABLE"* ]] || { echo "$output"; false; }
  [[ "$output" == *"## Findings"* ]] || { echo "$output"; false; }

  # checks mode: Overall stays CHECKS (exit 0) with Docs discipline notice.
  run_all checks
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"Docs discipline:"*"notice"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: CHECKS"* ]] || { echo "$output"; false; }
  [[ "$output" == *"## Findings"* ]] || { echo "$output"; false; }

  # review mode: Overall stays REVIEW (exit 0) with PR hygiene notice.
  run_all review
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"PR hygiene:"*"notice"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: REVIEW"* ]] || { echo "$output"; false; }
  [[ "$output" == *"## Findings"* ]] || { echo "$output"; false; }

  # warn and fail still change Overall even alongside notices.
  STUB_RC_2=2 run_all merge
  [ "$status" -eq 2 ] || { echo "$output"; false; }
  [[ "$output" == *"Overall: NEEDS CHANGES"* ]] || { echo "$output"; false; }

  STUB_RC_1=1 run_all merge
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }
}

@test "1.8.0 split default: PROCESS_GATE_SPLIT defaults to 1, runs bounded fallback without FAST_TEST_CMD, and respects PROCESS_GATE_SPLIT=0 opt-out" {
  cp "$REAL_SCRIPTS/check-tests.sh" "$STUB/scripts/check-tests.sh"
  local tc_mark="$BATS_TEST_TMPDIR/tc-ran" lint_mark="$BATS_TEST_TMPDIR/lint-ran"
  local full_mark="$BATS_TEST_TMPDIR/full-ran" heavy_mark="$BATS_TEST_TMPDIR/heavy-ran" sec_mark="$BATS_TEST_TMPDIR/sec-ran"
  printf '#!/usr/bin/env bash\ntouch %q\nexit 0\n' "$sec_mark" > "$STUB/scripts/check-security-diff.sh"
  chmod +x "$STUB/scripts/check-security-diff.sh"
  cat > "$BATS_TEST_TMPDIR/heavy-launcher" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = heavy ] && [ "\${2:-}" = --check ]; then
  echo "trellis heavy: ok (heavy_slots=1, heavy_light_slots=1, process_gate_slots=1, process_gate_protocol=2, slots in /tmp)"
  exit 0
fi
touch '$heavy_mark'
while [ "\$#" -gt 0 ]; do [ "\$1" = -- ] && { shift; exec "\$@"; }; shift; done
EOF
  chmod +x "$BATS_TEST_TMPDIR/heavy-launcher"

  local bare_remote="$BATS_TEST_TMPDIR/split-default-origin.git"
  git init -q --bare -b main "$bare_remote"
  git -C "$PROJECT_DIR" remote add origin "$bare_remote"

  # 1. No PROCESS_GATE_SPLIT and no PROCESS_GATE_FAST_TEST_CMD in base config (with TEST_COVERS_STATIC set):
  #    fast push activates by default, runs standalone typecheck+lint (clearing TEST_COVERS_STATIC),
  #    runs declared full test command under the push cap, skips heavy slot & security-diff.
  mkdir -p "$PROJECT_DIR/.claude/skills/process-gate-local"
  cat > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" <<EOF
PROCESS_GATE_STACK_PROFILE=n-a
PROCESS_GATE_PUSH_CAP_SECONDS=5
PROCESS_GATE_TYPECHECK_CMD="touch '$tc_mark'"
PROCESS_GATE_LINT_CMD="touch '$lint_mark'"
PROCESS_GATE_TEST_CMD="touch '$full_mark'"
PROCESS_GATE_TEST_COVERS_STATIC=(
  "touch '$full_mark'"
  "touch '$tc_mark'"
  "touch '$lint_mark'"
)
EOF
  git -C "$PROJECT_DIR" add .claude
  git -C "$PROJECT_DIR" commit -qm "chore: default split config"
  local b0 h0
  b0="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  git -C "$PROJECT_DIR" push -q origin main
  git -C "$bare_remote" symbolic-ref HEAD refs/heads/main
  git -C "$PROJECT_DIR" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  printf 'x\n' > "$PROJECT_DIR/app.txt"
  git -C "$PROJECT_DIR" add app.txt
  git -C "$PROJECT_DIR" commit -qm "feat: default split push"
  h0="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  run bash -c "cd '$PROJECT_DIR' && TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/heavy-launcher' '$STUB/scripts/run-all.sh' --mode=push --fast-eligible=origin --range='$b0..$h0'"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -f "$tc_mark" ] || { echo "standalone typecheck did not run"; false; }
  [ -f "$lint_mark" ] || { echo "standalone lint did not run"; false; }
  [ -f "$full_mark" ] || { echo "fallback test cmd did not run"; false; }
  [ ! -f "$heavy_mark" ] || { echo "fast push took heavy slot"; false; }
  [ ! -f "$sec_mark" ] || { echo "fast push ran security-diff"; false; }
  [[ "$output" == *'push-check-timing: elapsed_s='*' cap_s=5 split=1 '* ]] || { echo "$output"; false; }

  # 2. Merge mode ALWAYS runs full (security-diff + heavy slot + full test cmd, no fast push).
  rm -f "$tc_mark" "$lint_mark" "$full_mark" "$heavy_mark" "$sec_mark"
  run bash -c "cd '$PROJECT_DIR' && TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/heavy-launcher' '$STUB/scripts/run-all.sh' --mode=merge --range='$b0..$h0'"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -f "$full_mark" ] && [ -f "$heavy_mark" ] && [ -f "$sec_mark" ] || false
  [[ "$output" != *'push-check-timing:'* ]] || { echo "$output"; false; }

  # 3. Slow declared full test cmd without FAST_TEST_CMD stops cleanly at push cap (warn rc 2, deferred (push-cap)),
  #    while standalone typecheck+lint still completed!
  rm -f "$tc_mark" "$lint_mark" "$full_mark" "$heavy_mark" "$sec_mark"
  cat > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" <<EOF
PROCESS_GATE_STACK_PROFILE=n-a
PROCESS_GATE_PUSH_CAP_SECONDS=1
PROCESS_GATE_TYPECHECK_CMD="touch '$tc_mark'"
PROCESS_GATE_LINT_CMD="touch '$lint_mark'"
PROCESS_GATE_TEST_CMD="sleep 5"
EOF
  git -C "$PROJECT_DIR" commit -qam "chore: slow full cmd default split"
  b0="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  git -C "$PROJECT_DIR" push -q -f origin main
  git -C "$PROJECT_DIR" commit --allow-empty -qm "feat: slow push under default split"
  h0="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  run bash -c "cd '$PROJECT_DIR' && TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/heavy-launcher' '$STUB/scripts/run-all.sh' --mode=push --fast-eligible=origin --range='$b0..$h0'"
  [ "$status" -eq 2 ] || { echo "expected rc 2 (warn), got $status: $output"; false; }
  [ -f "$tc_mark" ] && [ -f "$lint_mark" ] || false
  [[ "$output" == *'Tests: deferred (push-cap)'* ]] || { echo "$output"; false; }

  # 3b. A base-declared floor above the cap defers the full command without starting it, typecheck and lint
  #     still run, a caller-exported floor counts for nothing, and merge still runs the full command.
  rm -f "$tc_mark" "$lint_mark" "$full_mark" "$heavy_mark" "$sec_mark"
  cat > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" <<EOF
PROCESS_GATE_STACK_PROFILE=n-a
PROCESS_GATE_TYPECHECK_CMD="touch '$tc_mark'"
PROCESS_GATE_LINT_CMD="touch '$lint_mark'"
PROCESS_GATE_TEST_CMD="touch '$full_mark'"
EOF
  git -C "$PROJECT_DIR" commit -qam "chore: full cmd, no floor"
  b0="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  git -C "$PROJECT_DIR" push -q -f origin main
  git -C "$PROJECT_DIR" commit --allow-empty -qm "feat: push without a floor"
  h0="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  run bash -c "cd '$PROJECT_DIR' && PROCESS_GATE_TEST_MIN_SECONDS=1800 TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/heavy-launcher' '$STUB/scripts/run-all.sh' --mode=push --fast-eligible=origin --range='$b0..$h0'"
  [ "$status" -eq 0 ] && [ -f "$full_mark" ] || { echo "ambient floor was honoured: $output"; false; }

  rm -f "$tc_mark" "$lint_mark" "$full_mark" "$heavy_mark" "$sec_mark"
  printf 'PROCESS_GATE_TEST_MIN_SECONDS=1800\n' >> "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh"
  git -C "$PROJECT_DIR" commit -qam "chore: declare the floor"
  b0="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  git -C "$PROJECT_DIR" push -q -f origin main
  git -C "$PROJECT_DIR" commit --allow-empty -qm "feat: push under a floor"
  h0="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  run bash -c "cd '$PROJECT_DIR' && TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/heavy-launcher' '$STUB/scripts/run-all.sh' --mode=push --fast-eligible=origin --range='$b0..$h0'"
  [ "$status" -eq 2 ] || { echo "expected rc 2 (warn), got $status: $output"; false; }
  [ ! -f "$full_mark" ] && [ -f "$tc_mark" ] && [ -f "$lint_mark" ] || { echo "$output"; false; }
  [[ "$output" == *'Tests: deferred (push-cap)'* && "$output" == *'needs at least 1800s'* ]] || { echo "$output"; false; }
  run bash -c "cd '$PROJECT_DIR' && TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/heavy-launcher' '$STUB/scripts/run-all.sh' --mode=merge --range='$b0..$h0'"
  [ "$status" -eq 0 ] && [ -f "$full_mark" ] || { echo "merge skipped the full command: $output"; false; }

  # 4. Opt-out PROCESS_GATE_SPLIT=0 in base config disables fast push (runs full push gate).
  rm -f "$tc_mark" "$lint_mark" "$full_mark" "$heavy_mark" "$sec_mark"
  cat > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" <<EOF
PROCESS_GATE_SPLIT=0
PROCESS_GATE_STACK_PROFILE=n-a
PROCESS_GATE_TYPECHECK_CMD="touch '$tc_mark'"
PROCESS_GATE_LINT_CMD="touch '$lint_mark'"
PROCESS_GATE_TEST_CMD="touch '$full_mark'"
EOF
  git -C "$PROJECT_DIR" commit -qam "chore: opt out split=0"
  b0="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  git -C "$PROJECT_DIR" push -q -f origin main
  git -C "$PROJECT_DIR" commit --allow-empty -qm "feat: push with split=0"
  h0="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  run bash -c "cd '$PROJECT_DIR' && PROCESS_GATE_SPLIT=1 TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/heavy-launcher' '$STUB/scripts/run-all.sh' --mode=push --fast-eligible=origin --range='$b0..$h0'"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -f "$full_mark" ] && [ -f "$heavy_mark" ] && [ -f "$sec_mark" ] || false
  [[ "$output" != *'push-check-timing:'* ]] || { echo "$output"; false; }
}

@test "1.8.0 split default: fast push derives affected Go/Python tests when PROCESS_GATE_FAST_TEST_CMD is unset" {
  cp "$REAL_SCRIPTS/check-tests.sh" "$STUB/scripts/check-tests.sh"
  local bare_remote="$BATS_TEST_TMPDIR/affected-origin.git"
  local go_log="$BATS_TEST_TMPDIR/go.log"
  local py_log="$BATS_TEST_TMPDIR/py.log"
  local shim="$BATS_TEST_TMPDIR/shim-bin"
  mkdir -p "$shim"
  cat > "$shim/go" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> '$go_log'
exit 0
EOF
  cat > "$shim/golangci-lint" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  cat > "$shim/python" <<EOF
#!/usr/bin/env bash
if [ "\${3:-}" = "--version" ]; then exit 0; fi
printf '%s\n' "\$*" >> '$py_log'
exit 0
EOF
  chmod +x "$shim/go" "$shim/golangci-lint" "$shim/python"

  # 1. Go repo with two packages: touching only pkg/a runs `go test ./pkg/a` at fast push and `go test ./...` at merge.
  git init -q --bare -b main "$bare_remote"
  git -C "$PROJECT_DIR" remote add origin "$bare_remote"
  mkdir -p "$PROJECT_DIR/pkg/a" "$PROJECT_DIR/pkg/b"
  printf 'module example.invalid/demo\n' > "$PROJECT_DIR/go.mod"
  printf 'package a\n' > "$PROJECT_DIR/pkg/a/a.go"
  printf 'package a\n' > "$PROJECT_DIR/pkg/a/a_test.go"
  printf 'package b\n' > "$PROJECT_DIR/pkg/b/b.go"
  printf 'package b\n' > "$PROJECT_DIR/pkg/b/b_test.go"
  git -C "$PROJECT_DIR" add -A
  git -C "$PROJECT_DIR" commit -qm "chore: go base"
  local b0 h0
  b0="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  git -C "$PROJECT_DIR" push -q origin main
  git -C "$bare_remote" symbolic-ref HEAD refs/heads/main
  git -C "$PROJECT_DIR" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main

  printf 'package a\n// edit\n' > "$PROJECT_DIR/pkg/a/a.go"
  git -C "$PROJECT_DIR" commit -qam "feat: edit pkg/a"
  h0="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  : > "$go_log"
  run bash -c "cd '$PROJECT_DIR' && PATH='$shim:$PATH' TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/no-launcher' '$STUB/scripts/run-all.sh' --mode=push --fast-eligible=origin --range='$b0..$h0'"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *'Tests: affected (fast-push)'* ]] || { echo "$output"; false; }
  grep -qx 'test ./pkg/a' "$go_log" || { cat "$go_log"; false; }
  ! grep -qx 'test ./...' "$go_log" || { cat "$go_log"; false; }

  # Merge mode ALWAYS runs full `go test ./...`.
  : > "$go_log"
  run bash -c "cd '$PROJECT_DIR' && PATH='$shim:$PATH' TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/no-launcher' '$STUB/scripts/run-all.sh' --mode=merge --range='$b0..$h0'"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *'Tests: full'* ]] || { echo "$output"; false; }
  grep -qx 'test ./...' "$go_log" || { cat "$go_log"; false; }

  # 2. Python pytest repo: touching src/calc.py when tests/test_calc.py exists narrows to tests/test_calc.py at fast push.
  git -C "$PROJECT_DIR" rm -qr go.mod pkg
  mkdir -p "$PROJECT_DIR/src" "$PROJECT_DIR/tests"
  printf '[tool.pytest.ini_options]\n[tool.mypy]\n[tool.ruff]\n' > "$PROJECT_DIR/pyproject.toml"
  printf 'def add(a, b): return a + b\n' > "$PROJECT_DIR/src/calc.py"
  printf 'def test_add(): pass\n' > "$PROJECT_DIR/tests/test_calc.py"
  printf 'def test_other(): pass\n' > "$PROJECT_DIR/tests/test_other.py"
  git -C "$PROJECT_DIR" add -A
  git -C "$PROJECT_DIR" commit -qm "chore: python base"
  b0="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  git -C "$PROJECT_DIR" push -q -f origin main

  printf 'def add(a, b): return a + b + 0\n' > "$PROJECT_DIR/src/calc.py"
  git -C "$PROJECT_DIR" commit -qam "feat: edit calc"
  h0="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  : > "$py_log"
  run bash -c "cd '$PROJECT_DIR' && PATH='$shim:$PATH' TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/no-launcher' '$STUB/scripts/run-all.sh' --mode=push --fast-eligible=origin --range='$b0..$h0'"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *'Tests: affected (fast-push)'* ]] || { echo "$output"; false; }
  grep -qx -- '-m pytest tests/test_calc.py' "$py_log" || { cat "$py_log"; false; }
  ! grep -qx -- '-m pytest' "$py_log" || { cat "$py_log"; false; }
}

@test "F2: previous PR push cannot supply Secrets allowlist/skip rules or Tests commands to the next push" {
  local bare_remote="$BATS_TEST_TMPDIR/remote-f2.git"
  git init -q --bare -b main "$bare_remote"
  git -C "$PROJECT_DIR" remote add origin "$bare_remote"

  local shim="$BATS_TEST_TMPDIR/shim-f2"
  local go_log="$BATS_TEST_TMPDIR/go-f2.log"
  local prior_log="$BATS_TEST_TMPDIR/prior-cmd.log"
  mkdir -p "$shim"
  cat > "$shim/go" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$go_log"
exit 0
EOF
  printf '#!/usr/bin/env bash\nexit 0\n' > "$shim/golangci-lint"
  chmod +x "$shim/go" "$shim/golangci-lint"

  # Use real check-secrets.sh and real check-tests.sh in STUB.
  cp "$REAL_SCRIPTS/check-secrets.sh" "$STUB/scripts/check-secrets.sh"
  cp "$REAL_SCRIPTS/check-tests.sh" "$STUB/scripts/check-tests.sh"
  chmod +x "$STUB/scripts/check-secrets.sh" "$STUB/scripts/check-tests.sh"

  # Autodetecting Go default branch with NO declared test cmd, skip paths or allowlist.
  mkdir -p "$PROJECT_DIR/pkg/a" "$PROJECT_DIR/pkg/b"
  printf 'module example.com/f2\n\ngo 1.22\n' > "$PROJECT_DIR/go.mod"
  printf 'package a\n' > "$PROJECT_DIR/pkg/a/a.go"
  printf 'package a\n' > "$PROJECT_DIR/pkg/a/a_test.go"
  printf 'package b\n' > "$PROJECT_DIR/pkg/b/b.go"
  printf 'package b\n' > "$PROJECT_DIR/pkg/b/b_test.go"
  git -C "$PROJECT_DIR" add -A
  git -C "$PROJECT_DIR" commit -qm "chore: autodetect go default"
  git -C "$PROJECT_DIR" push -q origin main
  git -C "$bare_remote" symbolic-ref HEAD refs/heads/main
  git -C "$PROJECT_DIR" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main

  # First feature push commits unapproved config (test cmd override + secrets skip + allowlist).
  git -C "$PROJECT_DIR" checkout -q -b feat/two-pushes
  mkdir -p "$PROJECT_DIR/.claude/skills/process-gate-local"
  cat > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" <<EOF
PROCESS_GATE_TEST_CMD="echo prior-ran >> '$prior_log'"
PROCESS_GATE_TYPECHECK_CMD=true
PROCESS_GATE_LINT_CMD=true
PROCESS_GATE_SECRETS_SKIP_PATHS=("leaked/**")
EOF
  printf 'leaked/key.txt:AKIA\n' > "$PROJECT_DIR/.claude/skills/process-gate-local/secrets-allowlist.txt"
  git -C "$PROJECT_DIR" add -A
  git -C "$PROJECT_DIR" commit -qm "feat: first push with unapproved config"
  local h1
  h1="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  # Second push (clean code edit): autodetection must run, NEVER h1's prior-command.
  printf 'package a\n// second push\n' > "$PROJECT_DIR/pkg/a/a.go"
  git -C "$PROJECT_DIR" commit -qam "feat: second push edit pkg/a"
  local h2
  h2="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  : > "$go_log"
  rm -f "$prior_log"
  run bash -c "cd '$PROJECT_DIR' && PATH='$shim:$PATH' TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/no-launcher' '$STUB/scripts/run-all.sh' --mode=push --fast-eligible=origin --range='$h1..$h2'"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ ! -e "$prior_log" ] || { echo "prior-command leaked from first push!"; false; }
  grep -qx 'test ./pkg/a' "$go_log" || { cat "$go_log"; false; }

  # Second push with a synthetic secret under leaked/key.txt MUST be blocked by Secrets!
  mkdir -p "$PROJECT_DIR/leaked"
  printf 'AWS_KEY=%s%s\n' 'AKIA' 'IOSFODNN7EXAMPLE' > "$PROJECT_DIR/leaked/key.txt"
  git -C "$PROJECT_DIR" add -A
  git -C "$PROJECT_DIR" commit -qm "feat: synthetic secret on second push"
  local h3
  h3="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  run bash -c "cd '$PROJECT_DIR' && PATH='$shim:$PATH' TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/no-launcher' '$STUB/scripts/run-all.sh' --mode=push --fast-eligible=origin --range='$h1..$h3'"
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *'Secrets:'*'fail'* ]] || { echo "$output"; false; }
  [[ "$output" == *'Overall: BLOCKED'* ]] || { echo "$output"; false; }
}

@test "F3: stale tracking ref cannot ignore a newly opted-out live default tip" {
  local bare_remote="$BATS_TEST_TMPDIR/remote-f3.git"
  local other_clone="$BATS_TEST_TMPDIR/other-f3"
  git init -q --bare -b main "$bare_remote"
  git -C "$PROJECT_DIR" remote add origin "$bare_remote"

  # Default initially has NO PROCESS_GATE_SPLIT (default-on = 1).
  mkdir -p "$PROJECT_DIR/.claude/skills/process-gate-local"
  cat > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" <<'EOF'
PROCESS_GATE_STACK_PROFILE=n-a
PROCESS_GATE_TYPECHECK_CMD=true
PROCESS_GATE_LINT_CMD=true
PROCESS_GATE_TEST_CMD=true
EOF
  git -C "$PROJECT_DIR" add -A
  git -C "$PROJECT_DIR" commit -qm "chore: base default"
  local b0
  b0="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  git -C "$PROJECT_DIR" push -q origin main
  git -C "$bare_remote" symbolic-ref HEAD refs/heads/main
  git -C "$PROJECT_DIR" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main

  # Feature branch off b0.
  git -C "$PROJECT_DIR" checkout -q -b feat/stale-optout
  printf 'hello\n' > "$PROJECT_DIR/work.txt"
  git -C "$PROJECT_DIR" add work.txt
  git -C "$PROJECT_DIR" commit -qm "feat: work"
  local h0
  h0="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  # Another clone lands PROCESS_GATE_SPLIT=0 on origin/main; PROJECT_DIR has NOT fetched it!
  git clone -q "$bare_remote" "$other_clone"
  git -C "$other_clone" config user.email "t@e.invalid"
  git -C "$other_clone" config user.name "t"
  printf 'PROCESS_GATE_SPLIT=0\n' >> "$other_clone/.claude/skills/process-gate-local/local.config.sh"
  git -C "$other_clone" commit -qam "chore: opt out of gate split"
  git -C "$other_clone" push -q origin main
  local live_b1
  live_b1="$(git -C "$other_clone" rev-parse HEAD)"
  ! git -C "$PROJECT_DIR" cat-file -e "${live_b1}^{commit}" 2>/dev/null

  # Case A: fetch blocked (unfetched live commit unavailable) -> MUST take full path, NEVER cached b0!
  local git_shim="$BATS_TEST_TMPDIR/git-shim-f3"
  local real_git
  real_git="$(command -v git)"
  mkdir -p "$git_shim"
  cat > "$git_shim/git" <<EOF
#!/usr/bin/env bash
for a in "\$@"; do
  if [ "\$a" = fetch ]; then exit 1; fi
done
exec "$real_git" "\$@"
EOF
  chmod +x "$git_shim/git"
  run bash -c "cd '$PROJECT_DIR' && PATH='$git_shim:$PATH' TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/no-launcher' '$STUB/scripts/run-all.sh' --mode=push --fast-eligible=origin --range='$b0..$h0'"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" != *'push-check-timing:'* ]] || { echo "fast push ran on stale cached ref! $output"; false; }
  [[ "$output" == *'Security (diff):'*'pass'* ]] || { echo "Security (diff) skipped on stale cached ref! $output"; false; }

  # Case B: live fetch succeeds -> fetches live_b1, reads PROCESS_GATE_SPLIT=0, takes full path!
  run bash -c "cd '$PROJECT_DIR' && TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/no-launcher' '$STUB/scripts/run-all.sh' --mode=push --fast-eligible=origin --range='$b0..$h0'"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" != *'push-check-timing:'* ]] || { echo "fast push ignored live opt-out! $output"; false; }
  [[ "$output" == *'Security (diff):'*'pass'* ]] || { echo "Security (diff) skipped despite live opt-out! $output"; false; }
}

@test "F6: 1 MiB checker output preserves notice rows and hard AI-attribution failures at push" {
  printf 'c2\n' > "$PROJECT_DIR/c2.txt"
  git -C "$PROJECT_DIR" add c2.txt
  git -C "$PROJECT_DIR" commit -qm "feat: second commit"

  # 1. 1 MiB notice output must stay 'notice' (NOT silently turn into 'pass').
  cat > "$STUB/scripts/check-docs.sh" <<'SH'
#!/usr/bin/env bash
printf 'notice Docs discipline\n'
python3 -I -c '
line = "  detail: " + ("d" * 90) + "\n"
for _ in range(12000):
    print(line, end="")
'
exit 0
SH
  chmod +x "$STUB/scripts/check-docs.sh"

  run bash -c "cd '$PROJECT_DIR' && '$STUB/scripts/run-all.sh' --mode=push --range=HEAD~1..HEAD"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *'Docs discipline:'*'notice'* ]] || { echo "1 MiB notice turned into pass!"; false; }
  [[ "$output" == *'## Findings'* ]] || { echo "1 MiB notice dropped Findings!"; false; }

  # 2. 1 MiB AI-attribution failure from check-pr.sh at push MUST stay BLOCKED (rc=1),
  #    NEVER downgrade to warn (rc=2).
  cp "$REAL_SCRIPTS/check-pr.sh" "$STUB/scripts/check-pr.sh"
  cp "$REAL_SCRIPTS/lib/pr.sh" "$STUB/scripts/lib/pr.sh"
  chmod +x "$STUB/scripts/check-pr.sh"
  # Restore small check-docs.sh for this case.
  printf '#!/usr/bin/env bash\necho "pass Docs discipline"\nexit 0\n' > "$STUB/scripts/check-docs.sh"
  chmod +x "$STUB/scripts/check-docs.sh"

  # Create a commit with an AI attribution trailer plus many long-subject commits so
  # check-pr.sh emits >1 MiB after the ai-attribution finding.
  git -C "$PROJECT_DIR" checkout -q -b feat/big-ai
  local base_ai
  base_ai="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  local big_msg
  big_msg="$(python3 -I -c '
print("feat: " + ("a" * 100))
print()
print("Co-Authored-By: Claude <noreply@anthropic.com>")
')"
  printf 'x\n' > "$PROJECT_DIR/ai.txt"
  git -C "$PROJECT_DIR" add ai.txt
  git -C "$PROJECT_DIR" commit -q -m "$big_msg"
  # Also wrap check-pr.sh with real check-pr.sh + 1 MiB trailing finding detail to hit >1 MiB reliably.
  mv "$STUB/scripts/check-pr.sh" "$STUB/scripts/check-pr-real.sh"
  cat > "$STUB/scripts/check-pr.sh" <<'SH'
#!/usr/bin/env bash
rc=0
bash -p "$(dirname "$0")/check-pr-real.sh" "$@" || rc=$?
python3 -I -c '
line = "  padding: " + ("p" * 90) + "\n"
for _ in range(12000):
    print(line, end="")
'
exit "$rc"
SH
  chmod +x "$STUB/scripts/check-pr.sh"

  run bash -c "cd '$PROJECT_DIR' && '$STUB/scripts/run-all.sh' --mode=push --range='$base_ai..HEAD'"
  [ "$status" -eq 1 ] || { echo "1 MiB AI-attribution downgraded! rc=$status"; false; }
  [[ "$output" == *'Overall: BLOCKED'* ]] || { echo "missing Overall: BLOCKED"; false; }
  [[ "$output" == *'PR hygiene:'*'fail'* ]] || { echo "PR hygiene was not fail"; false; }
}

@test "R3 F10: missing pnpm still runs self-contained PROCESS_GATE_FAST_*_CMD stages and blocks on failing test" {
  cp "$REAL_SCRIPTS/check-tests.sh" "$STUB/scripts/check-tests.sh"
  chmod +x "$STUB/scripts/check-tests.sh"

  local bare_remote="$BATS_TEST_TMPDIR/r3-f10-origin.git"
  local cmd_log="$BATS_TEST_TMPDIR/r3-f10-cmds.log"
  local no_pm_bin="$BATS_TEST_TMPDIR/r3-f10-nopm"
  mkdir -p "$no_pm_bin"
  local cmd src
  for cmd in bash sh env python3 git jq perl awk sed tr grep sort uniq cut head tail cat rm mv cp mkdir mktemp chmod cksum date uname shasum sha256sum wc od id stat realpath dirname basename find xargs true false printf echo getconf; do
    src="$(command -v "$cmd" 2>/dev/null || true)"
    [ -n "$src" ] && ln -sf "$src" "$no_pm_bin/$cmd"
  done
  [ ! -e "$no_pm_bin/pnpm" ]

  git init -q --bare -b main "$bare_remote"
  git -C "$PROJECT_DIR" remote add origin "$bare_remote"
  mkdir -p "$PROJECT_DIR/.claude/skills/process-gate-local"
  : > "$PROJECT_DIR/pnpm-lock.yaml"
  printf '%s\n' '{"scripts":{"typecheck":"tsc","lint":"eslint","test":"vitest run"}}' > "$PROJECT_DIR/package.json"
  printf 'export const a = 1;\n' > "$PROJECT_DIR/index.ts"
  cat > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" <<CFG
PROCESS_GATE_SPLIT=1
PROCESS_GATE_FAST_TYPECHECK_CMD="echo typecheck >> '$cmd_log'"
PROCESS_GATE_FAST_LINT_CMD="echo lint >> '$cmd_log'"
PROCESS_GATE_FAST_TEST_CMD="echo test >> '$cmd_log' && false"
CFG
  git -C "$PROJECT_DIR" add -A
  git -C "$PROJECT_DIR" commit -qm "chore: fast overrides without ordinary cmds"
  git -C "$PROJECT_DIR" push -q origin main
  git -C "$bare_remote" symbolic-ref HEAD refs/heads/main
  git -C "$PROJECT_DIR" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main

  git -C "$PROJECT_DIR" checkout -q -b feat/r3-f10
  printf 'export const a = 2;\n' > "$PROJECT_DIR/index.ts"
  git -C "$PROJECT_DIR" commit -qam "feat: change index.ts"

  # 1. All three fast overrides supplied with pnpm absent: all three run, failing test blocks.
  : > "$cmd_log"
  run bash -c "cd '$PROJECT_DIR' && PATH='$no_pm_bin' TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/no-launcher' '$STUB/scripts/run-all.sh' --mode=push --fast-eligible=origin --range=HEAD~1..HEAD"
  [ "$status" -eq 1 ] || { echo "expected rc 1 (BLOCKED), got $status: $output"; false; }
  [[ "$output" == *'Overall: BLOCKED'* ]] || { echo "$output"; false; }
  grep -qx 'typecheck' "$cmd_log" || { echo "typecheck did not run: $(cat "$cmd_log") | out=$output"; false; }
  grep -qx 'lint' "$cmd_log" || { echo "lint did not run: $(cat "$cmd_log")"; false; }
  grep -qx 'test' "$cmd_log" || { echo "test did not run: $(cat "$cmd_log")"; false; }
  [[ "$output" != *"package manager 'pnpm' not on PATH"* ]] || { echo "unexpected missing-pm warning when all stages supplied: $output"; false; }

  # 2. Partial fast override (only failing test supplied) with pnpm absent: test still runs and blocks,
  #    while typecheck and lint warn about missing pnpm.
  git -C "$PROJECT_DIR" checkout -q main
  cat > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh" <<CFG
PROCESS_GATE_SPLIT=1
PROCESS_GATE_FAST_TEST_CMD="echo partial-test >> '$cmd_log' && false"
CFG
  git -C "$PROJECT_DIR" commit -qam "chore: partial fast test override"
  git -C "$PROJECT_DIR" push -q origin main
  git -C "$PROJECT_DIR" checkout -q -b feat/r3-f10-partial
  printf 'export const a = 3;\n' > "$PROJECT_DIR/index.ts"
  git -C "$PROJECT_DIR" commit -qam "feat: change index.ts partial"

  : > "$cmd_log"
  run bash -c "cd '$PROJECT_DIR' && PATH='$no_pm_bin' TRELLIS_HOME='$BATS_TEST_TMPDIR/no-home' PROCESS_GATE_HEAVY_LAUNCHER='$BATS_TEST_TMPDIR/no-launcher' '$STUB/scripts/run-all.sh' --mode=push --fast-eligible=origin --range=HEAD~1..HEAD"
  [ "$status" -eq 1 ] || { echo "expected rc 1 (BLOCKED) for partial failing fast test, got $status: $output"; false; }
  [[ "$output" == *'Overall: BLOCKED'* ]] || { echo "$output"; false; }
  grep -qx 'partial-test' "$cmd_log" || { echo "partial fast test did not run: $(cat "$cmd_log")"; false; }
  [[ "$output" == *"typecheck: package manager 'pnpm' not on PATH"* ]] || { echo "$output"; false; }
  [[ "$output" == *"lint: package manager 'pnpm' not on PATH"* ]] || { echo "$output"; false; }
  [[ "$output" != *"tests: package manager 'pnpm' not on PATH"* ]] || { echo "$output"; false; }
}
