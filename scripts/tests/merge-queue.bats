#!/usr/bin/env bats
# Laptop merge queue (Spec 087 W15, T48-T49; owner answer 2026-12-11): the
# status verdict, the quarantine list, merge-check's merge-commit and flake
# handling, merge-queue.sh landing, and the watcher driving the queue.

REPO_ROOT="$(CDPATH='' cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
MERGE_CHECK="$REPO_ROOT/scripts/merge-check.sh"
MERGE_QUEUE="$REPO_ROOT/scripts/merge-queue.sh"
WATCH="$REPO_ROOT/scripts/merge-check-watch.sh"
LIB="$REPO_ROOT/core-rules/skills/process-gate/scripts/lib/merge-common.sh"
QPY="$REPO_ROOT/core-rules/skills/process-gate/scripts/lib/quarantine.py"
load helpers/fake-gh-merge

setup() {
  SANDBOX="$(cd "$BATS_TEST_TMPDIR" && pwd -P)"
  export SANDBOX HOME="$SANDBOX/home" TMPDIR="$SANDBOX/tmp"
  export GIT_CONFIG_GLOBAL="$HOME/.gitconfig" GIT_CONFIG_NOSYSTEM=1
  mkdir -p "$HOME" "$TMPDIR" "$SANDBOX/state"
  git config --global user.email "test@example.invalid"
  git config --global user.name "test"
  git config --global init.defaultBranch main
  install_fake_gh
  export PATH="$SANDBOX/bin:$PATH" FAKE_NWO="acme/widget" FAKE_POSTER="laptop-bot"
  TIP="$(printf 'a%.0s' $(seq 40))"
}

statuses() {
  python3 -I -c '
import json, sys
rows = []
for spec in sys.argv[1:]:
    ctx, state, login, desc = spec.split("|")
    rows.append({"context": ctx, "state": state, "creator": {"login": login}, "description": desc})
print(json.dumps(rows))
' "$@"
}

verdict() {
  bash -c ". '$LIB' && pg_merge_statuses_verdict '$TIP' laptop-bot"
}

@test "status verdict (T49): only the newest success by the poster naming the exact full tip is green" {
  local mc="trellis/merge-check" sec="trellis/security"
  run verdict <<< "$(statuses "$mc|success|laptop-bot|ok (base $TIP)" "$sec|success|laptop-bot|ok (base $TIP)")"
  [ "$status" -eq 0 ] && [ "$output" = green ] || { echo "$output"; false; }

  # missing, pending, failed
  run verdict <<< "$(statuses "$mc|success|laptop-bot|ok (base $TIP)")"
  [ "$status" -eq 1 ] && [[ "$output" == *"trellis/security: missing"* ]] || { echo "$output"; false; }
  run verdict <<< "$(statuses "$mc|pending|laptop-bot|testing (base $TIP)" "$sec|success|laptop-bot|ok (base $TIP)")"
  [ "$status" -eq 1 ] && [[ "$output" == *"newest state is pending"* ]] || { echo "$output"; false; }
  run verdict <<< "$(statuses "$mc|failure|laptop-bot|checks failed (base $TIP)" "$sec|success|laptop-bot|ok (base $TIP)")"
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  # a newer failure supersedes an older success (newest first)
  run verdict <<< "$(statuses "$mc|failure|laptop-bot|again (base $TIP)" "$mc|success|laptop-bot|ok (base $TIP)" "$sec|success|laptop-bot|ok (base $TIP)")"
  [ "$status" -eq 1 ] && [[ "$output" == *"newest state is failure"* ]] || { echo "$output"; false; }
  # another login
  run verdict <<< "$(statuses "$mc|success|someone|ok (base $TIP)" "$sec|success|laptop-bot|ok (base $TIP)")"
  [ "$status" -eq 1 ] && [[ "$output" == *"posted by someone"* ]] || { echo "$output"; false; }
  # short, wrong, or extra base SHA
  run verdict <<< "$(statuses "$mc|success|laptop-bot|ok (base ${TIP:0:12})" "$sec|success|laptop-bot|ok (base $TIP)")"
  [ "$status" -eq 1 ] && [[ "$output" == *"does not name default tip"* ]] || { echo "$output"; false; }
  run verdict <<< "$(statuses "$mc|success|laptop-bot|ok (base $(printf 'b%.0s' $(seq 40)))" "$sec|success|laptop-bot|ok (base $TIP)")"
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  run verdict <<< "$(statuses "$mc|success|laptop-bot|ok (base ${TIP}a)" "$sec|success|laptop-bot|ok (base $TIP)")"
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  # the newest entry for a context sits on the second page
  run verdict <<< "$(statuses "$mc|success|laptop-bot|ok (base $TIP)")
$(statuses "$sec|success|laptop-bot|ok (base $TIP)" "$sec|failure|laptop-bot|old (base $TIP)")"
  [ "$status" -eq 0 ] && [ "$output" = green ] || { echo "$output"; false; }
  # unreadable input is red
  run verdict <<< "not json"
  [ "$status" -eq 1 ] || { echo "$output"; false; }
}

@test "quarantine.py: expiry within 14 days, a cap of 10 or 2%, file-qualified ids, and classification" {
  local list="$SANDBOX/q.tsv" out="$SANDBOX/tap.txt" tree="$SANDBOX/tree"
  mkdir -p "$tree/tests"
  printf '@test "flaky one" {\n}\n@test "flaky two" {\n}\n' > "$tree/tests/a.bats"
  printf '# id\treason\tadded\texpires\ntests/a.bats::slow test\ttiming\t2026-12-01\t2026-12-15\n' > "$list"
  run python3 -I "$QPY" validate --list "$list" --today 2026-12-11
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run python3 -I "$QPY" validate --list "$list" --today 2026-12-16
  [ "$status" -eq 1 ] && [[ "$output" == *'"expired": [{"id": "tests/a.bats::slow test"'* ]] || { echo "$output"; false; }
  printf 'tests/a.bats::a\tr\t2026-12-01\t2026-12-16\n' > "$list"
  run python3 -I "$QPY" validate --list "$list" --today 2026-12-11
  [ "$status" -eq 1 ] && [[ "$output" == *"expiry must be 0-14 days"* ]] || { echo "$output"; false; }
  printf 'slow test\tr\t2026-12-10\t2026-12-20\n' > "$list"
  run python3 -I "$QPY" validate --list "$list" --today 2026-12-11
  [ "$status" -eq 1 ] && [[ "$output" == *"a test id is <test file>::<test name>"* ]] || { echo "$output"; false; }
  : > "$list"
  for i in $(seq 11); do printf 'tests/a.bats::t%s\tr\t2026-12-10\t2026-12-20\n' "$i" >> "$list"; done
  run python3 -I "$QPY" validate --list "$list" --today 2026-12-11
  [ "$status" -eq 1 ] && [[ "$output" == *"11 entries exceed the cap of 10"* ]] || { echo "$output"; false; }

  printf 'tests/a.bats::flaky one\tr\t2026-12-10\t2026-12-20\ntests/a.bats::flaky two\tr\t2026-12-10\t2026-12-20\n' > "$list"
  tap_out() { # <total> <failing name>...
    local total="$1" i=0 name
    shift
    echo "1..$total"
    for name in "$@"; do i=$((i + 1)); printf 'not ok %s %s\n# (in test file tests/a.bats, line %s)\n' "$i" "$name" "$i"; done
    while [ "$i" -lt "$total" ]; do i=$((i + 1)); echo "ok $i pass $i"; done
  }
  classify() { python3 -I "$QPY" classify --list "$list" --today 2026-12-11 --output "$out" --tree "$tree"; }
  # 60 tests: 2% is 1, so two entries are over the cap and nothing is honoured.
  tap_out 60 "flaky one" "flaky two" > "$out"
  run classify
  [[ "$output" == *'"quarantined": []'* && "$output" == *"exceed the cap of 1"* ]] || { echo "$output"; false; }
  # 100 tests: cap 2, both failures quarantined; a third failure is not.
  tap_out 100 "flaky one" "flaky two" > "$out"
  run classify
  [[ "$output" == *'"quarantined": ["tests/a.bats::flaky one", "tests/a.bats::flaky two"], "unquarantined": []'* ]] || { echo "$output"; false; }
  tap_out 100 "flaky one" "real failure" > "$out"
  run classify
  [[ "$output" == *'"unquarantined": ["tests/a.bats::real failure"]'* ]] || { echo "$output"; false; }
}

@test "quarantine.py: output the code under test can forge is an integrity error, and nothing is quarantined" {
  local list="$SANDBOX/q.tsv" out="$SANDBOX/tap.txt" tree="$SANDBOX/tree"
  mkdir -p "$tree/tests"
  printf '@test "flaky one" {\n}\n' > "$tree/tests/a.bats"
  printf 'tests/a.bats::flaky one\tr\t2026-12-10\t2026-12-20\n' > "$list"
  classify() { python3 -I "$QPY" classify --list "$list" --today 2026-12-11 --output "$out" --tree "$tree"; }
  ok_lines() { local i; for i in $(seq "$1" "$2"); do echo "ok $i pass $i"; done; }
  # Baseline: a genuine quarantined failure.
  { echo "1..100"; printf 'not ok 1 flaky one\n# (in test file tests/a.bats, line 1)\n'; ok_lines 2 100; } > "$out"
  run classify
  [[ "$output" == *'"quarantined": ["tests/a.bats::flaky one"]'* && "$output" == *'"integrity_errors": []'* ]] || { echo "$output"; false; }
  # A forged extra result line repeats a test number.
  { echo "1..100"; printf 'not ok 1 flaky one\n# (in test file tests/a.bats, line 1)\n'; ok_lines 2 100;
    printf 'not ok 7 flaky one\n# (in test file tests/a.bats, line 1)\n'; } > "$out"
  run classify
  [[ "$output" == *'"quarantined": []'* && "$output" == *"repeated or outside"* ]] || { echo "$output"; false; }
  # A failure with no test file.
  { echo "1..100"; echo "not ok 1 flaky one"; ok_lines 2 100; } > "$out"
  run classify
  [[ "$output" == *'"quarantined": []'* && "$output" == *"failure without a test file"* ]] || { echo "$output"; false; }
  # A failing TODO test.
  { echo "1..100"; printf 'not ok 1 flaky one # TODO later\n# (in test file tests/a.bats, line 1)\n'; ok_lines 2 100; } > "$out"
  run classify
  [[ "$output" == *'"quarantined": []'* && "$output" == *"failing TODO or SKIP"* ]] || { echo "$output"; false; }
  # Results before any plan.
  { printf 'not ok 1 flaky one\n# (in test file tests/a.bats, line 1)\n'; echo "1..99"; ok_lines 1 99; } > "$out"
  run classify
  [[ "$output" == *'"quarantined": []'* && "$output" == *"before any plan"* ]] || { echo "$output"; false; }
  # A second runner's output, or a truncation note, after a clean TAP stream.
  { echo "1..100"; printf 'not ok 1 flaky one\n# (in test file tests/a.bats, line 1)\n'; ok_lines 2 100; echo "mypy: error: bad"; } > "$out"
  run classify
  [[ "$output" == *'"quarantined": []'* && "$output" == *"output that is not TAP: mypy"* ]] || { echo "$output"; false; }
  { echo "1..100"; printf 'not ok 1 flaky one\n# (in test file tests/a.bats, line 1)\n'; ok_lines 2 100; printf '\n[check-tests: output truncated at 5 MiB]\n'; } > "$out"
  run classify
  [[ "$output" == *'"quarantined": []'* && "$output" == *"not TAP: [check-tests: output truncated"* ]] || { echo "$output"; false; }
  # A " # " inside a name is part of the name, not a directive.
  { echo "1..100"; printf 'not ok 1 flaky one # real bug\n# (in test file tests/a.bats, line 1)\n'; ok_lines 2 100; } > "$out"
  run classify
  [[ "$output" == *'"unquarantined": ["tests/a.bats::flaky one # real bug"]'* ]] || { echo "$output"; false; }
  # A name starting with dashes keeps them.
  { echo "1..100"; printf 'not ok 1 --flaky one\n# (in test file tests/a.bats, line 1)\n'; ok_lines 2 100; } > "$out"
  run classify
  [[ "$output" == *'"unquarantined": ["tests/a.bats::--flaky one"]'* ]] || { echo "$output"; false; }
  # The tree under test defines the quarantined name twice.
  printf '@test "flaky one" {\n}\n@test "flaky one" {\n}\n' > "$tree/tests/a.bats"
  { echo "1..100"; printf 'not ok 1 flaky one\n# (in test file tests/a.bats, line 1)\n'; ok_lines 2 100; } > "$out"
  run classify
  [[ "$output" == *'"quarantined": []'* && "$output" == *"not defined exactly once"* ]] || { echo "$output"; false; }
}

@test "merge-check --build-merge: tests and posts on <tip> + head, exits 3 when the tip moved and 4 on a conflict" {
  init_merge_remote main 1
  local head tip merge
  head="$(push_pr 5 feature.txt one)"
  fake_pr 5 headRefName=feat/pr-5
  advance_default other.txt two
  tip="$(git -C "$REMOTE" rev-parse main)"
  stub_gate "$SANDBOX/checks.sh" checks 0
  export TRELLIS_MERGE_CHECK_RUNALL="$SANDBOX/checks.sh"

  # A head behind the tip is not refused in merge-queue mode: the merge is built.
  run "$MERGE_CHECK" --no-slot --repo "$CLONE" --pr 5 --head "$head" --build-merge --base "$tip" --receipt-dir "$SANDBOX/state"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  merge="$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["tested_commit"])' "$SANDBOX/state/receipts/pr-5-$head-on-$tip.json")"
  [ "$(git -C "$CLONE" rev-parse "$merge^1")" = "$tip" ]
  [ "$(git -C "$CLONE" rev-parse "$merge^2")" = "$head" ]
  [ "$(git -C "$CLONE" log -1 --format=%s "$merge")" = "Merge pull request #5 from feat/pr-5" ]
  grep -q -- "--range=$tip...$merge" "$SANDBOX/gate-calls.log"
  # Published for its statuses under a hidden ref, never as a branch.
  [ "$(git -C "$REMOTE" rev-parse refs/trellis-queue/pr-5)" = "$merge" ]
  [ "$(git -C "$REMOTE" for-each-ref --format='%(refname)' refs/heads)" = refs/heads/main ]
  run python3 -I -c '
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1])]
assert {r["context"] for r in rows} == {"trellis/merge-check", "trellis/security"}, rows
assert all(r["sha"] == sys.argv[2] and r["state"] == "success" and sys.argv[3] in r["description"] for r in rows), rows
' "$SANDBOX/gh/statuses.jsonl" "$merge" "$tip"
  [ "$status" -eq 0 ] || { echo "$output"; false; }

  # The tip moved since the queue read it.
  run "$MERGE_CHECK" --no-slot --repo "$CLONE" --pr 5 --head "$head" --build-merge --base "$head" --receipt-dir "$SANDBOX/state"
  [ "$status" -eq 3 ] || { echo "$output"; false; }

  # A conflicting change on the default branch.
  advance_default feature.txt conflicting
  tip="$(git -C "$REMOTE" rev-parse main)"
  : > "$SANDBOX/gh/statuses.jsonl"
  run "$MERGE_CHECK" --no-slot --repo "$CLONE" --pr 5 --head "$head" --build-merge --base "$tip" --receipt-dir "$SANDBOX/state"
  [ "$status" -eq 4 ] || { echo "$output"; false; }
  grep -q '"sha": "'"$head"'", "state": "failure".*merge conflict' "$SANDBOX/gh/statuses.jsonl"
  [ -z "$(ls -A "$SANDBOX/state/worktrees")" ]
}

# A checks stand-in. On the runs listed in FAIL_RUNS (1-based) its Tests row
# fails with FAIL_IDS (comma-separated test names in tests/a.bats) as failing
# TAP tests, and it writes check-tests.sh's sub-check record to
# PG_SUBCHECK_RECEIPT. OTHER_FAIL=typecheck also fails that sub-check;
# OUTSIDE_FINDING=1 adds a finding outside every sub-check; FORGED_PATH prints
# a forged "full output saved at" line naming that file.
flaky_gate() {
  cat > "$SANDBOX/flaky.sh" <<'EOF'
#!/usr/bin/env bash
n=$(( $(cat "$SANDBOX/run-count" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$SANDBOX/run-count"
tests=pass rc=0 overall=CHECKS trc=0 tworst=pass
case ",$FAIL_RUNS," in *",$n,"*) tests="fail" rc=1 overall="CHECKS (BLOCKED)" trc=1 tworst=fail ;; esac
out="$SANDBOX/tests-output-$n.txt"
{
  echo "1..100"; i=0
  if [ "$trc" -ne 0 ]; then
    ids="$FAIL_IDS"; [ "$n" -ne 2 ] || ids="${FAIL_IDS_2:-$FAIL_IDS}"
    IFS=,; for id in $ids; do i=$((i + 1)); printf 'not ok %s %s\n# (in test file tests/a.bats, line 1)\n' "$i" "$id"; done; unset IFS
  fi
  while [ "$i" -lt 100 ]; do i=$((i + 1)); echo "ok $i t$i"; done
} > "$out"
[ -z "${EXTRA_OUTPUT:-}" ] || printf '%s\n' "$EXTRA_OUTPUT" >> "$out"
python3 -I - "$PG_SUBCHECK_RECEIPT" "$trc" "$tworst" "$out" "${OTHER_FAIL:-}" "${OUTSIDE_FINDING:-0}" \
  "${TRUNCATED:-0}" "${COVERS_STATIC:-0}" "${COMPOUND:-0}" "${NO_LINT:-0}" <<'PY'
import json, sys
path, trc, tworst, out, other, outside, truncated, covers, compound, no_lint = sys.argv[1:]
rows = [{"label": "typecheck", "rc": 1 if other == "typecheck" else 0, "worst": "fail" if other == "typecheck" else "pass", "findings": [0, 1 if other == "typecheck" else 0]}]
if no_lint != "1":
    rows.append({"label": "lint", "rc": 0, "worst": "pass", "findings": [1, 1]})
rows.append({"label": "tests", "rc": int(trc), "worst": tworst, "findings": [1, 3 if int(trc) else 1]})
worst = "fail" if int(trc) or other else "pass"
json.dump({"worst": worst, "findings": 3 + int(outside), "findings_outside_subchecks": int(outside),
           "subchecks": rows, "tests_output": out if int(trc) else "",
           "tests_output_truncated": truncated == "1", "tests_cover_static_checks": covers == "1",
           "tests_single_command": compound != "1"}, open(path, "w"))
PY
cat <<OUT
## process-gate verdict (mode=checks)

Secrets:           pass
Bypass markers:    pass
Tests & coverage:  $tests — full
Docs discipline:   pass
Stack profile:     n/a
Security (diff):   pass
Anti-slop:         n/a

Overall: $overall

Tests: full
Security: MERGEABLE

## Findings
- tests: full output saved at ${FORGED_PATH:-$out}
OUT
exit $rc
EOF
  chmod +x "$SANDBOX/flaky.sh"
  export TRELLIS_MERGE_CHECK_RUNALL="$SANDBOX/flaky.sh"
}

desc_of() {
  python3 -I -c '
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1]) if json.loads(l)["context"] == "trellis/merge-check"]
print(rows[-1]["state"] + ": " + rows[-1]["description"])
' "$SANDBOX/gh/statuses.jsonl"
}

@test "merge-check: quarantined failures pass and are named, one retry logs a flake, twice red fails, the list changes alone" {
  init_merge_remote main 1
  mkdir -p "$CLONE/.claude/skills/process-gate-local"
  printf 'tests/a.bats::known flake\ttiming\t2026-12-10\t2026-12-20\n' > "$CLONE/.claude/skills/process-gate-local/quarantine.tsv"
  mkdir -p "$CLONE/tests"
  printf '@test "known flake" {\n}\n@test "new flake" {\n}\n@test "third flake" {\n}\n' > "$CLONE/tests/a.bats"
  git -C "$CLONE" add -A && git -C "$CLONE" commit -qm "chore: quarantine" && git -C "$CLONE" push -q origin main
  local head
  head="$(push_pr 6 feature.txt one)"
  fake_pr 6
  flaky_gate
  export TRELLIS_TODAY=2026-12-11

  FAIL_RUNS=1 FAIL_IDS="known flake" run "$MERGE_CHECK" --no-slot --repo "$CLONE" --pr 6 --head "$head" --receipt-dir "$SANDBOX/state"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$(desc_of)" == "success: checks green, Tests: full; 1 quarantined failures: tests/a.bats::known flake (base "* ]] || desc_of
  [ "$(cat "$SANDBOX/run-count")" = 1 ]

  rm -f "$SANDBOX/run-count"
  FAIL_RUNS=1 FAIL_IDS="new flake" run "$MERGE_CHECK" --no-slot --repo "$CLONE" --pr 6 --head "$head" --receipt-dir "$SANDBOX/state"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$(desc_of)" == "success: checks green on retry; flake: tests/a.bats::new flake (base "* ]] || desc_of
  [ "$(cat "$SANDBOX/run-count")" = 2 ]
  grep -q "	tests/a.bats::new flake$" "$SANDBOX/state/flakes/ledger.tsv"

  # A second flake of the same test within 14 days raises an alert.
  rm -f "$SANDBOX/run-count"
  FAIL_RUNS=1 FAIL_IDS="new flake" run "$MERGE_CHECK" --no-slot --repo "$CLONE" --pr 6 --head "$head" --receipt-dir "$SANDBOX/state"
  [ "$status" -eq 0 ]
  grep -q "tests/a.bats::new flake flaked 2 times in 14 days" "$SANDBOX/state/alerts/alerts.log"

  # A flake beside a quarantined failure is logged and reported too.
  rm -f "$SANDBOX/run-count"
  FAIL_RUNS=1,2 FAIL_IDS="known flake,third flake" FAIL_IDS_2="known flake" run "$MERGE_CHECK" --no-slot --repo "$CLONE" --pr 6 --head "$head" --receipt-dir "$SANDBOX/state"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$(desc_of)" == "success: checks green on retry; flake: tests/a.bats::third flake; quarantined: tests/a.bats::known flake"* ]] || desc_of
  grep -q "	tests/a.bats::third flake$" "$SANDBOX/state/flakes/ledger.tsv"

  rm -f "$SANDBOX/run-count"
  FAIL_RUNS=1,2 FAIL_IDS="real failure" run "$MERGE_CHECK" --no-slot --repo "$CLONE" --pr 6 --head "$head" --receipt-dir "$SANDBOX/state"
  [ "$status" -eq 1 ]
  [[ "$(desc_of)" == "failure: checks failed rc=1"* ]] || desc_of

  # The PR may not edit the quarantine list it is judged by, together with code.
  git -C "$CLONE" checkout -q feat/pr-6
  printf 'tests/a.bats::new flake\ttiming\t2026-12-11\t2026-12-20\n' >> "$CLONE/.claude/skills/process-gate-local/quarantine.tsv"
  git -C "$CLONE" commit -qam "chore: quarantine with code"
  git -C "$CLONE" push -q -f origin "HEAD:refs/pull/6/head"
  head="$(git -C "$CLONE" rev-parse HEAD)"
  rm -f "$SANDBOX/run-count"
  run "$MERGE_CHECK" --no-slot --repo "$CLONE" --pr 6 --head "$head" --receipt-dir "$SANDBOX/state"
  [ "$status" -eq 1 ]
  [[ "$(desc_of)" == "failure: quarantine list must change in its own PR"* ]] || desc_of
  [ ! -e "$SANDBOX/run-count" ]

  # Alone, but with an entry that lasts longer than 14 days: invalid.
  git -C "$CLONE" checkout -q -B feat/q origin/main
  printf 'tests/a.bats::other\ttiming\t2026-12-01\t2026-12-31\n' >> "$CLONE/.claude/skills/process-gate-local/quarantine.tsv"
  git -C "$CLONE" commit -qam "chore: quarantine other"
  git -C "$CLONE" push -q -f origin "HEAD:refs/pull/6/head"
  head="$(git -C "$CLONE" rev-parse HEAD)"
  run "$MERGE_CHECK" --no-slot --repo "$CLONE" --pr 6 --head "$head" --receipt-dir "$SANDBOX/state"
  [ "$status" -eq 1 ]
  [[ "$(desc_of)" == "failure: quarantine list invalid: line 2: tests/a.bats::other: expiry must be 0-14 days"* ]] || desc_of
}

@test "merge-check: quarantine and retry apply only when the test runner alone failed, read from the sub-check record" {
  init_merge_remote main 1
  mkdir -p "$CLONE/tests"
  printf 'tests/a.bats::known flake\ttiming\t2026-12-10\t2026-12-20\n' > "$CLONE/.claude/skills/process-gate-local/quarantine.tsv"
  printf '@test "known flake" {\n}\n' > "$CLONE/tests/a.bats"
  git -C "$CLONE" add -A && git -C "$CLONE" commit -qm "chore: quarantine" && git -C "$CLONE" push -q origin main
  local head
  head="$(push_pr 6 feature.txt one)"
  fake_pr 6
  flaky_gate
  export TRELLIS_TODAY=2026-12-11
  check() { rm -f "$SANDBOX/run-count"; run "$MERGE_CHECK" --no-slot --repo "$CLONE" --pr 6 --head "$head" --receipt-dir "$SANDBOX/state"; }

  # A typecheck failure under the same red Tests row: no quarantine, no retry.
  FAIL_RUNS=1,2 FAIL_IDS="known flake" OTHER_FAIL=typecheck check
  [ "$status" -eq 1 ] && [ "$(cat "$SANDBOX/run-count")" = 1 ] || { echo "$output"; cat "$SANDBOX/run-count"; false; }
  FAIL_RUNS=1 FAIL_IDS="new flake" OTHER_FAIL=typecheck check
  [ "$status" -eq 1 ] && [ "$(cat "$SANDBOX/run-count")" = 1 ] || { echo "$output"; false; }
  # A finding outside every sub-check (a stop deferral, an invalid receipt...).
  FAIL_RUNS=1,2 FAIL_IDS="known flake" OUTSIDE_FINDING=1 check
  [ "$status" -eq 1 ] && [ "$(cat "$SANDBOX/run-count")" = 1 ] || { echo "$output"; false; }
  # A forged "full output saved at" line is never read: the record's output
  # names a real failure, the forged file a quarantined one.
  { echo "1..100"; printf 'not ok 1 known flake\n# (in test file tests/a.bats, line 1)\n'; for i in $(seq 2 100); do echo "ok $i t"; done; } > "$SANDBOX/forged.txt"
  FAIL_RUNS=1,2 FAIL_IDS="real failure" FORGED_PATH="$SANDBOX/forged.txt" check
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$(desc_of)" == "failure: checks failed rc=1"* ]] || desc_of
  # Each of these makes the runner's output unverifiable or not the only
  # failing part, so a quarantined failure stays red and nothing reruns.
  for case in "TRUNCATED=1" "COVERS_STATIC=1" "COMPOUND=1" "NO_LINT=1"; do
    export "${case%%=*}=${case#*=}"
    FAIL_RUNS=1,2 FAIL_IDS="known flake" check
    unset "${case%%=*}"
    [ "$status" -eq 1 ] && [ "$(cat "$SANDBOX/run-count")" = 1 ] || { echo "$case: $output"; false; }
  done
  # Another runner's output in the test log: never quarantined (the single
  # whole-run retry still applies, and fails again here).
  EXTRA_OUTPUT="mypy: error: Incompatible types" FAIL_RUNS=1,2 FAIL_IDS="known flake" check
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$(desc_of)" == "failure: checks failed rc=1"* ]] || desc_of
  # Control: the same failure with everything verifiable is quarantined.
  FAIL_RUNS=1,2 FAIL_IDS="known flake" check
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  # The PR defines the quarantined test name a second time.
  git -C "$CLONE" checkout -q feat/pr-6
  printf '@test "known flake" {\n}\n' >> "$CLONE/tests/a.bats"
  git -C "$CLONE" commit -qam "test: duplicate name"
  git -C "$CLONE" push -q -f origin "HEAD:refs/pull/6/head"
  head="$(git -C "$CLONE" rev-parse HEAD)"
  FAIL_RUNS=1,2 FAIL_IDS="known flake" check
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$(desc_of)" == "failure: checks failed rc=1"* ]] || desc_of
}

# The real run-all.sh: scanner shims and a seeded security baseline, as in
# merge-check.bats (I-4), with the given test and typecheck commands.
seed_real_gate() {
  local test_cmd="$1" typecheck_cmd="$2"
  cat > "$SANDBOX/bin/semgrep" <<'SH'
#!/usr/bin/env bash
scanned=()
skip_next=0
for arg in "$@"; do
  if [ "$skip_next" -eq 1 ]; then skip_next=0; continue; fi
  case "$arg" in
    scan|--json|--metrics=*|--quiet|--config=*|--exclude=*) ;;
    --timeout) skip_next=1 ;;
    -*) ;;
    *) scanned+=("$arg") ;;
  esac
done
python3 -I -c 'import json, sys; print(json.dumps({"results": [], "errors": [], "paths": {"scanned": sys.argv[1:]}}))' ${scanned[@]+"${scanned[@]}"}
SH
  cat > "$SANDBOX/bin/gitleaks" <<'SH'
#!/usr/bin/env bash
while [ "$#" -gt 1 ]; do
  if [ "$1" = --report-path ]; then printf '[]' > "$2"; break; fi
  shift
done
exit 0
SH
  cat > "$SANDBOX/bin/osv-scanner" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" != --version ] || { echo 'osv-scanner version 2.4.0'; exit 0; }
printf '{"results":[]}\n'
SH
  chmod +x "$SANDBOX/bin/semgrep" "$SANDBOX/bin/gitleaks" "$SANDBOX/bin/osv-scanner"
  git -C "$CLONE" checkout -q main
  mkdir -p "$CLONE/audits" "$CLONE/.claude/skills/security-gate-local" "$CLONE/tests"
  printf '# Gotchas\n' > "$CLONE/gotchas.md"
  printf '# Changelog\n\n## [Unreleased]\n' > "$CLONE/CHANGELOG.md"
  printf 'SECURITY_GATE_PROJECT_NAME="widget"\nSECURITY_GATE_STACK_PROFILE="web-next"\nSECURITY_GATE_SHELLCHECK=0\n' \
    > "$CLONE/.claude/skills/security-gate-local/local.config.sh"
  printf '%s\n' '{"schema":"security-gate.baseline.v2","profile":"web-next","complete":true,"engines":{"semgrep":{"status":"ok","exit":0},"osv-scanner":{"status":"ok","exit":0},"gitleaks":{"status":"ok","exit":0}},"findings":[],"historical_findings":[]}' \
    > "$CLONE/audits/2026-01-01-baseline-widget.json"
  printf 'PROCESS_GATE_STATUS_POSTER=laptop-bot\nPROCESS_GATE_STACK_PROFILE=n-a\nPROCESS_GATE_TYPECHECK_CMD=%s\nPROCESS_GATE_LINT_CMD=true\nPROCESS_GATE_TEST_CMD="%s"\n' \
    "$typecheck_cmd" "$test_cmd" > "$CLONE/.claude/skills/process-gate-local/local.config.sh"
  printf 'tests/a.bats::known flake\ttiming\t2026-12-10\t2026-12-20\n' > "$CLONE/.claude/skills/process-gate-local/quarantine.tsv"
  { printf '@test "known flake" {\n  false\n}\n'; for i in $(seq 60); do printf '@test "t%s" {\n  true\n}\n' "$i"; done; } > "$CLONE/tests/a.bats"
  git -C "$CLONE" add -A
  git -C "$CLONE" commit -qm "chore: seed real gate base"
  git -C "$CLONE" push -q origin main
}

@test "merge-check with the real run-all.sh: a quarantined Bats failure passes, the same failure beside a failing typecheck does not" {
  init_merge_remote main 1
  unset TRELLIS_MERGE_CHECK_RUNALL
  export TRELLIS_TODAY=2026-12-11 TRELLIS_HOME="$SANDBOX/th" PROCESS_GATE_HEAVY_LAUNCHER="$SANDBOX/no-launcher"
  seed_real_gate "bats tests" true
  local head
  git -C "$CLONE" checkout -q -b feat/real
  printf '\n- change\n' >> "$CLONE/CHANGELOG.md"
  git -C "$CLONE" commit -qam "feat: change"
  git -C "$CLONE" push -q origin HEAD:refs/pull/21/head
  head="$(git -C "$CLONE" rev-parse HEAD)"
  fake_pr 21
  run "$MERGE_CHECK" --no-slot --repo "$CLONE" --pr 21 --head "$head" --receipt-dir "$SANDBOX/state"
  [ "$status" -eq 0 ] || { echo "$output"; cat "$SANDBOX"/state/logs/*; false; }
  [[ "$(desc_of)" == "success: checks green, Tests: full; 1 quarantined failures: tests/a.bats::known flake (base "* ]] || desc_of

  git -C "$CLONE" checkout -q main
  sed -i.bak 's/^PROCESS_GATE_TYPECHECK_CMD=true$/PROCESS_GATE_TYPECHECK_CMD=false/' "$CLONE/.claude/skills/process-gate-local/local.config.sh"
  rm -f "$CLONE/.claude/skills/process-gate-local/local.config.sh.bak"
  git -C "$CLONE" commit -qam "chore: failing typecheck" && git -C "$CLONE" push -q origin main
  git -C "$CLONE" checkout -q feat/real && git -C "$CLONE" merge -q --no-edit main
  git -C "$CLONE" push -q -f origin HEAD:refs/pull/21/head
  head="$(git -C "$CLONE" rev-parse HEAD)"
  run "$MERGE_CHECK" --no-slot --repo "$CLONE" --pr 21 --head "$head" --receipt-dir "$SANDBOX/state"
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$(desc_of)" == "failure: checks failed rc=1"* ]] || desc_of
  [ "$(grep -c 'rerunning the whole check' "$SANDBOX"/state/logs/pr-21-*.log | awk -F: '{s += $NF} END {print s}')" -eq 0 ]
}

# request_merge <head> <pr> [login] [created_at] [description]: the status
# trellis merge records on the head it queued.
request_merge() {
  printf '{"sha": "%s", "state": "success", "context": "trellis/merge-request", "description": "%s", "creator": {"login": "%s"}, "created_at": "%s"}\n' \
    "$1" "${5:-trellis merge request pr=$2 nonce=1797000000-a1b2c3d4}" "${3:-laptop-bot}" "${4:-2026-06-01T00:00:00Z}" >> "$SANDBOX/gh/statuses.jsonl"
}

@test "run-all.sh --config-base=left: a behind PR's review reads gate config from the live tip, not where it branched" {
  init_merge_remote main 1
  local head tip
  head="$(push_pr 16 feature.txt one feat/pr-sixteen)"
  # The tip's config changes after the PR branched (here into something that
  # is not data, so the run shows which config it read).
  git -C "$CLONE" checkout -q main
  printf 'touch /tmp/not-data\n' >> "$CLONE/.claude/skills/process-gate-local/local.config.sh"
  git -C "$CLONE" commit -qam "chore: tip config" && git -C "$CLONE" push -q origin main
  tip="$(git -C "$REMOTE" rev-parse main)"
  git -C "$CLONE" checkout -q --detach "$head"
  review() {
    (cd "$CLONE" && env -u BASH_ENV CLAUDE_PROJECT_DIR="$CLONE" TRELLIS_HOME="$SANDBOX/th" \
      bash -p "$REPO_ROOT/core-rules/skills/process-gate/scripts/run-all.sh" --mode=review "$@" \
      "--range=$tip...$head" --branch=feat/pr-sixteen 2>&1)
  }
  run review
  [[ "$output" != *"not data"* && "$output" != *"did not load"* && "$output" != *"is not data"* ]] || { echo "$output"; false; }
  run review --config-base=left
  [ "$status" -ne 0 ] && [[ "$output" == *"Overall: REVIEW (BLOCKED)"* ]] || { echo "$output"; false; }
  run review --config-base=merge-base
  [ "$status" -eq 2 ] || { echo "$output"; false; }
}

queue_env() {
  stub_gate "$SANDBOX/checks.sh" checks 0
  stub_gate "$SANDBOX/review.sh" review 0
  export TRELLIS_MERGE_CHECK_RUNALL="$SANDBOX/checks.sh" TRELLIS_MERGE_QUEUE_RUNALL="$SANDBOX/review.sh"
  export FAKE_MERGED_ON_PUSH=1 TRELLIS_MERGE_QUEUE_MERGED_WAIT=0
}

@test "merge-queue: lands exactly the tested merge commit by fast-forward, and the PR reads as merged" {
  init_merge_remote main 1
  local head tip landed
  head="$(push_pr 7 feature.txt one)"
  advance_default other.txt two
  tip="$(git -C "$REMOTE" rev-parse main)"
  fake_pr 7 labels=trellis-merge-queue headRefName=feat/pr-7
  queue_env
  request_merge "$head" 7

  run "$MERGE_QUEUE" --no-slot --repo "$CLONE" --pr 7 --state-dir "$SANDBOX/state"
  [ "$status" -eq 0 ] || { echo "$output"; cat "$SANDBOX"/state/logs/queue-*.log; false; }
  landed="$(git -C "$REMOTE" rev-parse main)"
  [ "$(git -C "$REMOTE" rev-parse "$landed^1")" = "$tip" ]
  [ "$(git -C "$REMOTE" rev-parse "$landed^2")" = "$head" ]
  # The landed commit is the one the checks ran on, with green statuses on it.
  grep -q -- "--range=$tip...$landed" "$SANDBOX/gate-calls.log"
  grep -q -- "--mode=review --config-base=left --range=$tip...$head --branch=feat/pr-7" "$SANDBOX/gate-calls.log"
  run python3 -I -c '
import json, sys
d = json.load(open(sys.argv[1]))
assert d["tested_commit"] == d["landed_commit"] == sys.argv[2], d
assert d["first_parent"] == d["default_tip"] == sys.argv[3] and d["race"] is False, d
assert d["land_method"] == "push" and d["pr_state_after_landing"] == "MERGED", d
' "$SANDBOX/state/landings/pr-7-$head.json" "$landed" "$tip"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$(cat "$SANDBOX/gh/pr-7.json")" == *'"labels": []'* ]] || false
  grep -q '"sha": "'"$head"'", "state": "success", "context": "trellis/merge-queue"' "$SANDBOX/gh/statuses.jsonl"
}

@test "merge-queue: a default branch that moves mid-run rejects the push, and the queue rebuilds and retests" {
  init_merge_remote main 1
  local head first_tip landed
  head="$(push_pr 8 feature.txt one)"
  fake_pr 8 labels=trellis-merge-queue
  queue_env
  request_merge "$head" 8
  first_tip="$(git -C "$REMOTE" rev-parse main)"
  # The first checks run lands an unrelated commit on main behind the queue's back.
  cat > "$SANDBOX/checks.sh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$SANDBOX/gate-calls.log"
if [ ! -e "$SANDBOX/moved" ]; then
  touch "$SANDBOX/moved"
  git -C "$CLONE" fetch -q origin && git -C "$CLONE" checkout -q -B main origin/main
  echo moved > "$CLONE/moved.txt" && git -C "$CLONE" add -A && git -C "$CLONE" commit -qm "chore: move" && git -C "$CLONE" push -q origin main
fi
$(sed -n '/^cat <<OUT/,$p' "$SANDBOX/review.sh" | sed 's/mode=review/mode=checks/; s/Overall: REVIEW/Overall: CHECKS/')
EOF
  run "$MERGE_QUEUE" --no-slot --repo "$CLONE" --pr 8 --state-dir "$SANDBOX/state"
  [ "$status" -eq 0 ] || { echo "$output"; cat "$SANDBOX"/state/logs/queue-*.log; false; }
  landed="$(git -C "$REMOTE" rev-parse main)"
  [ "$(git -C "$REMOTE" rev-parse "$landed^1")" != "$first_tip" ]
  [ "$(git -C "$REMOTE" log -1 --format=%s "$landed^1")" = "chore: move" ]
  [ "$(git -C "$REMOTE" rev-parse "$landed^2")" = "$head" ]
  grep -q '"attempts": 2' "$SANDBOX/state/landings/pr-8-$head.json"
  [ "$(grep -c -- '--mode=checks' "$SANDBOX/gate-calls.log")" -eq 2 ]
}

@test "merge-queue: refuses blocked review, split off and drafts, and keeps a PR whose head moved queued" {
  init_merge_remote main 1
  local head tip
  head="$(push_pr 9 feature.txt one)"
  queue_env
  tip="$(git -C "$REMOTE" rev-parse main)"
  request_merge "$head" 9

  stub_gate "$SANDBOX/review.sh" review 1 "REVIEW (BLOCKED)"
  fake_pr 9 labels=trellis-merge-queue
  run "$MERGE_QUEUE" --no-slot --repo "$CLONE" --pr 9 --state-dir "$SANDBOX/state"
  [ "$status" -eq 1 ] && [[ "$output" == *"review blocked"* ]] || { echo "$output"; false; }
  [[ "$(cat "$SANDBOX/gh/pr-9.json")" == *'"labels": []'* ]] || false
  [ "$(git -C "$REMOTE" rev-parse main)" = "$tip" ]
  stub_gate "$SANDBOX/review.sh" review 0

  fake_pr 9 labels=trellis-merge-queue isDraft=true
  run "$MERGE_QUEUE" --no-slot --repo "$CLONE" --pr 9 --state-dir "$SANDBOX/state"
  [ "$status" -eq 1 ] && [[ "$output" == *"draft"* ]] || { echo "$output"; false; }

  # Not labelled: nothing to do.
  fake_pr 9
  run "$MERGE_QUEUE" --no-slot --repo "$CLONE" --pr 9 --state-dir "$SANDBOX/state"
  [ "$status" -eq 0 ] && [ "$(git -C "$REMOTE" rev-parse main)" = "$tip" ] || false

  # The head moves while the checks run: nothing lands, the PR stays queued.
  # (Each refusal above spent the request; trellis merge posts a fresh one.)
  fake_pr 9 labels=trellis-merge-queue
  request_merge "$head" 9
  cat > "$SANDBOX/checks.sh" <<EOF
#!/usr/bin/env bash
git -C "$CLONE" checkout -q feat/pr-9 && echo more >> "$CLONE/feature.txt" && git -C "$CLONE" commit -qam "feat: more" &&
  git -C "$CLONE" push -q -f origin HEAD:refs/pull/9/head
$(sed -n '/^cat <<OUT/,$p' "$SANDBOX/review.sh" | sed 's/mode=review/mode=checks/; s/Overall: REVIEW/Overall: CHECKS/')
EOF
  run "$MERGE_QUEUE" --no-slot --repo "$CLONE" --pr 9 --state-dir "$SANDBOX/state"
  [ "$status" -eq 3 ] && [[ "$output" == *"head moved"* ]] || { echo "$output"; false; }
  [ "$(git -C "$REMOTE" rev-parse main)" = "$tip" ]
  [[ "$(cat "$SANDBOX/gh/pr-9.json")" == *trellis-merge-queue* ]] || false

  # Split off at the default tip: the queue does not land; trellis merge does.
  request_merge "$(git -C "$REMOTE" rev-parse refs/pull/9/head)" 9
  advance_default .claude/skills/process-gate-local/local.config.sh $'PROCESS_GATE_SPLIT=0\nPROCESS_GATE_STACK_PROFILE=n-a'
  run "$MERGE_QUEUE" --no-slot --repo "$CLONE" --pr 9 --state-dir "$SANDBOX/state"
  [ "$status" -eq 1 ] && [[ "$output" == *"split is off"* ]] || { echo "$output"; false; }
}

@test "merge-queue: a label without a trellis merge request on the exact head lands nothing" {
  init_merge_remote main 1
  local old head tip
  old="$(push_pr 10 feature.txt one)"
  fake_pr 10 labels=trellis-merge-queue
  queue_env
  tip="$(git -C "$REMOTE" rev-parse main)"
  run "$MERGE_QUEUE" --no-slot --repo "$CLONE" --pr 10 --state-dir "$SANDBOX/state"
  [ "$status" -eq 1 ] && [[ "$output" == *"no trellis merge request on head $old"* ]] || { echo "$output"; false; }
  [[ "$(cat "$SANDBOX/gh/pr-10.json")" == *'"labels": []'* ]] || false
  # A request by someone other than the configured poster.
  fake_pr 10 labels=trellis-merge-queue
  request_merge "$old" 10 someone-else
  run "$MERGE_QUEUE" --no-slot --repo "$CLONE" --pr 10 --state-dir "$SANDBOX/state"
  [ "$status" -eq 1 ] && [[ "$output" == *"no trellis merge request"* ]] || { echo "$output"; false; }
  # A request on an older head does not carry over to a new push.
  request_merge "$old" 10
  head="$(push_pr 10 feature.txt two)"
  fake_pr 10 labels=trellis-merge-queue
  run "$MERGE_QUEUE" --no-slot --repo "$CLONE" --pr 10 --state-dir "$SANDBOX/state"
  [ "$status" -eq 1 ] && [[ "$output" == *"no trellis merge request on head $head"* ]] || { echo "$output"; false; }
  [ "$(git -C "$REMOTE" rev-parse main)" = "$tip" ]
  # A request for another PR, or one older than the newest label event.
  fake_pr 10 labels=trellis-merge-queue
  request_merge "$head" 11
  run "$MERGE_QUEUE" --no-slot --repo "$CLONE" --pr 10 --state-dir "$SANDBOX/state"
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  fake_pr 10 labels=trellis-merge-queue
  request_merge "$head" 10 laptop-bot 2025-12-31T23:59:59Z
  run "$MERGE_QUEUE" --no-slot --repo "$CLONE" --pr 10 --state-dir "$SANDBOX/state"
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  # Every refusal spends the request on the head.
  [ "$(python3 -I -c '
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
print([r for r in rows if r["sha"] == sys.argv[2] and r["context"] == "trellis/merge-request"][-1]["state"])
' "$SANDBOX/gh/statuses.jsonl" "$head")" = error ]
  [ ! -e "$SANDBOX/gate-calls.log" ] || ! grep -q -- '--mode=checks' "$SANDBOX/gate-calls.log" || false
}

@test "merge-queue: a spent request cannot be replayed, and the merge commit is never a branch" {
  init_merge_remote main 1
  local head
  head="$(push_pr 15 feature.txt one)"
  fake_pr 15 labels=trellis-merge-queue
  queue_env
  request_merge "$head" 15
  # Review blocks: refused, and the request is spent.
  stub_gate "$SANDBOX/review.sh" review 1 "REVIEW (BLOCKED)"
  run "$MERGE_QUEUE" --no-slot --repo "$CLONE" --pr 15 --state-dir "$SANDBOX/state"
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  # Relabelled and review now green: the old request does not land it.
  stub_gate "$SANDBOX/review.sh" review 0
  fake_pr 15 labels=trellis-merge-queue
  run "$MERGE_QUEUE" --no-slot --repo "$CLONE" --pr 15 --state-dir "$SANDBOX/state"
  [ "$status" -eq 1 ] && [[ "$output" == *"no trellis merge request"* ]] || { echo "$output"; false; }
  # A fresh request lands it; no refs/heads branch ever held the merge commit,
  # and the hidden ref is gone afterwards.
  fake_pr 15 labels=trellis-merge-queue
  request_merge "$head" 15 laptop-bot 2026-06-02T00:00:00Z "trellis merge request pr=15 nonce=1797000001-ffffeeee"
  run "$MERGE_QUEUE" --no-slot --repo "$CLONE" --pr 15 --state-dir "$SANDBOX/state"
  [ "$status" -eq 0 ] || { echo "$output"; cat "$SANDBOX"/state/logs/queue-*.log; false; }
  [ -z "$(git -C "$REMOTE" for-each-ref refs/heads/trellis-queue refs/trellis-queue)" ]
  [ "$(git -C "$REMOTE" for-each-ref --format='%(refname)' refs/heads)" = refs/heads/main ]
  # Landing spends the request too.
  [[ "$(grep '"context": "trellis/merge-request"' "$SANDBOX/gh/statuses.jsonl" | tail -1)" == *'"state": "error"'* ]] || false
}

@test "merge-queue: a label removed mid-run lands nothing and leaves no hidden ref" {
  init_merge_remote main 1
  local head tip
  head="$(push_pr 18 feature.txt one)"
  fake_pr 18 labels=trellis-merge-queue
  queue_env
  request_merge "$head" 18
  tip="$(git -C "$REMOTE" rev-parse main)"
  cat > "$SANDBOX/checks.sh" <<EOF
#!/usr/bin/env bash
gh pr edit 18 --remove-label trellis-merge-queue
$(sed -n '/^cat <<OUT/,$p' "$SANDBOX/review.sh" | sed 's/mode=review/mode=checks/; s/Overall: REVIEW/Overall: CHECKS/')
EOF
  run "$MERGE_QUEUE" --no-slot --repo "$CLONE" --pr 18 --state-dir "$SANDBOX/state"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(git -C "$REMOTE" rev-parse main)" = "$tip" ]
  [ -z "$(git -C "$REMOTE" for-each-ref refs/trellis-queue)" ] || { git -C "$REMOTE" for-each-ref refs/trellis-queue; false; }
}

@test "merge-check-watch: after the queue lands a PR, the other PRs are judged against the new tip" {
  init_merge_remote main 1
  local h1 old_tip new_tip
  push_pr 1 a.txt a >/dev/null
  h1="$(push_pr 2 b.txt b)"
  fake_pr 1 labels=trellis-merge-queue
  fake_pr 2
  old_tip="$(git -C "$REMOTE" rev-parse main)"
  # The queue lands PR 1: the default branch moves.
  cat > "$SANDBOX/queue-stub.sh" <<EOF
#!/usr/bin/env bash
git -C "$CLONE" fetch -q origin && git -C "$CLONE" checkout -q -B main origin/main
echo landed > "$CLONE/landed.txt" && git -C "$CLONE" add -A && git -C "$CLONE" commit -qm "chore: landed" && git -C "$CLONE" push -q origin main
EOF
  cat > "$SANDBOX/check-stub.sh" <<EOF
#!/usr/bin/env bash
printf 'check %s\n' "\$*" >> "$SANDBOX/watch.log"
EOF
  chmod +x "$SANDBOX/queue-stub.sh" "$SANDBOX/check-stub.sh"
  TRELLIS_MERGE_QUEUE_BIN="$SANDBOX/queue-stub.sh" TRELLIS_MERGE_CHECK_BIN="$SANDBOX/check-stub.sh" \
    run "$WATCH" --once --repo "$CLONE" --state-dir "$SANDBOX/state"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  new_tip="$(git -C "$REMOTE" rev-parse main)"
  [ "$new_tip" != "$old_tip" ]
  # PR 2 is behind the new tip: marked behind, not checked against the old one.
  [ ! -e "$SANDBOX/watch.log" ] || { cat "$SANDBOX/watch.log"; false; }
  grep -q '"sha": "'"$h1"'", "state": "failure", "context": "trellis/merge-check", "description": "behind main '"$new_tip"'"' "$SANDBOX/gh/statuses.jsonl" ||
    { cat "$SANDBOX/gh/statuses.jsonl"; false; }
}

@test "merge-check-watch: queued PRs go to the queue in PR order and get no head check" {
  init_merge_remote main 1
  local h3 h4
  h4="$(push_pr 4 a.txt a)"
  h3="$(push_pr 3 b.txt b)"
  push_pr 2 c.txt c >/dev/null
  fake_pr 4 labels=trellis-merge-queue
  fake_pr 3 labels=trellis-merge-queue
  fake_pr 2
  cat > "$SANDBOX/queue-stub.sh" <<EOF
#!/usr/bin/env bash
printf 'queue %s\n' "\$*" >> "$SANDBOX/watch.log"
EOF
  cat > "$SANDBOX/check-stub.sh" <<EOF
#!/usr/bin/env bash
printf 'check %s\n' "\$*" >> "$SANDBOX/watch.log"
EOF
  chmod +x "$SANDBOX/queue-stub.sh" "$SANDBOX/check-stub.sh"
  TRELLIS_MERGE_QUEUE_BIN="$SANDBOX/queue-stub.sh" TRELLIS_MERGE_CHECK_BIN="$SANDBOX/check-stub.sh" \
    run "$WATCH" --once --repo "$CLONE" --state-dir "$SANDBOX/state"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run cat "$SANDBOX/watch.log"
  [ "${#lines[@]}" -eq 3 ] || { echo "$output"; false; }
  [[ "${lines[0]}" == "queue --repo $CLONE --pr 3 --land push --label trellis-merge-queue "* ]] || false
  [[ "${lines[1]}" == "queue --repo $CLONE --pr 4 "* ]] || false
  [[ "${lines[2]}" == "check --repo $CLONE --pr 2 "* ]] || false
}

@test "merge-queue (F6): accepts green review summary with 1 MiB Findings notice tail" {
  init_merge_remote main 1
  local head
  head="$(push_pr 22 feature.txt one)"
  fake_pr 22 labels=trellis-merge-queue headRefName=feat/pr-22
  queue_env
  request_merge "$head" 22

  cat > "$SANDBOX/review.sh" <<'EOF'
#!/usr/bin/env bash
cat <<'OUT'
## process-gate verdict (mode=review)

PR hygiene:        ℹ️  notice
Secrets:           ➖ n/a
Bypass markers:    ➖ n/a
Tests & coverage:  ➖ n/a — not run
Docs discipline:   ➖ n/a
Stack profile:     ➖ n/a
Security (diff):   ➖ n/a
Anti-slop:         ➖ n/a
Review:            ✅ pass

Overall: REVIEW

Tests: not run

Security: not run

## Findings

### PR hygiene
notice PR hygiene
OUT
python3 -I -c '
line = "  detail: " + ("r" * 90) + "\n"
for _ in range(12000):
    print(line, end="")
'
exit 0
EOF
  chmod +x "$SANDBOX/review.sh"

  run "$MERGE_QUEUE" --no-slot --repo "$CLONE" --pr 22 --state-dir "$SANDBOX/state"
  [ "$status" -eq 0 ] || { echo "$output"; tail -n 30 "$SANDBOX"/state/logs/queue-*.log; false; }
  grep -q '"sha": "'"$head"'", "state": "success", "context": "trellis/merge-queue"' "$SANDBOX/gh/statuses.jsonl"
}
