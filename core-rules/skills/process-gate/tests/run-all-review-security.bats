#!/usr/bin/env bats
# run-all.sh: the Security row's own verdict (spec 087 W6, SC-8) and the merge-
# mode Review row (W4, W8). Rows are stubs whose exit codes the tests drive, as
# in run-all-mode.bats.

setup() {
  local sandbox
  sandbox="$(cd "$BATS_TEST_TMPDIR" && pwd -P)"
  export HOME="$sandbox/home" TRELLIS_HOME="$sandbox/trellis" TMPDIR="$sandbox/tmp"
  mkdir -p "$HOME" "$TRELLIS_HOME" "$TMPDIR"
  unset PG_PUSH_TEST_SCOPE
  export TRELLIS_GATE_STATE_DIR="$BATS_TEST_TMPDIR/trellis-gate-state"
  REAL_SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)/scripts"
  STUB="$BATS_TEST_TMPDIR/process-gate"
  mkdir -p "$STUB/scripts/lib"
  cp "$REAL_SCRIPTS/run-all.sh" "$STUB/scripts/run-all.sh"
  cp "$REAL_SCRIPTS/lib/common.sh" "$STUB/scripts/lib/common.sh"
  cp "$REAL_SCRIPTS/lib/diff-base.sh" "$STUB/scripts/lib/diff-base.sh"
  cp "$REAL_SCRIPTS/lib/pr.sh" "$STUB/scripts/lib/pr.sh"
  local name env
  for name in check-pr.sh:STUB_RC_0 check-secrets.sh:STUB_RC_1 check-bypass.sh:STUB_RC_2 \
    check-tests.sh:STUB_RC_3 check-docs.sh:STUB_RC_4 check-security-diff.sh:STUB_RC_6 \
    check-analyze.sh:STUB_RC_7 check-review.sh:STUB_RC_REVIEW; do
    env="${name#*:}" name="${name%%:*}"
    printf '#!/usr/bin/env bash\necho "[stub:%s] ran $*"\nexit "${%s:-0}"\n' "$name" "$env" > "$STUB/scripts/$name"
  done
  printf '#!/usr/bin/env bash\necho "info Anti-slop: n/a"\n' > "$STUB/scripts/check-slop.sh"
  chmod +x "$STUB"/scripts/*.sh

  PROJECT_DIR="$BATS_TEST_TMPDIR/project"
  git init -q -b main "$PROJECT_DIR"
  git -C "$PROJECT_DIR" config user.email test@example.com
  git -C "$PROJECT_DIR" config user.name test
  git -C "$PROJECT_DIR" commit --allow-empty -qm init
  git -C "$PROJECT_DIR" commit --allow-empty -qm 'feat: change'
  export CLAUDE_PROJECT_DIR="$PROJECT_DIR" PROCESS_GATE_STACK_PROFILE=n-a
  unset CODEX_PROJECT_DIR
}

gate() {
  run bash -c "cd '$PROJECT_DIR' && '$STUB/scripts/run-all.sh' $*"
}

@test "merge: tests green with security red is not mergeable and says so on its own line" {
  STUB_RC_6=1 gate --mode=merge --range=HEAD~1..HEAD
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"Tests & coverage:  ✅ pass"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }
  [[ "$output" == *$'\nSecurity: BLOCKED'* ]] || { echo "$output"; false; }

  # Control: security green, everything green.
  gate --mode=merge --range=HEAD~1..HEAD
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *$'\nSecurity: MERGEABLE'* ]] || { echo "$output"; false; }
}

@test "security red with tests red reports both; a security warn is its own NEEDS CHANGES" {
  STUB_RC_3=1 STUB_RC_6=1 gate --mode=merge --range=HEAD~1..HEAD
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"Tests & coverage:  ❌ fail"* ]] || { echo "$output"; false; }
  [[ "$output" == *$'\nSecurity: BLOCKED'* ]] || { echo "$output"; false; }

  STUB_RC_6=2 gate --mode=merge --range=HEAD~1..HEAD
  [ "$status" -eq 2 ] || { echo "$output"; false; }
  [[ "$output" == *$'\nSecurity: NEEDS CHANGES'* ]] || { echo "$output"; false; }
}

@test "push: a secrets hit still blocks, and security red still blocks" {
  STUB_RC_1=1 gate --mode=push --range=HEAD~1..HEAD
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  STUB_RC_6=1 gate --mode=push --range=HEAD~1..HEAD
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *$'\nSecurity: BLOCKED'* ]] || { echo "$output"; false; }
}

@test "merge: the Review row runs on the range and its failure blocks" {
  STUB_RC_REVIEW=1 gate --mode=merge --range=HEAD~1..HEAD
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"Review:            ❌ fail"* ]] || { echo "$output"; false; }
  [[ "$output" == *"### Review"*"[stub:check-review.sh] ran --range=HEAD~1..HEAD"* ]] || { echo "$output"; false; }

  STUB_RC_REVIEW=2 gate --mode=merge --range=HEAD~1..HEAD
  [ "$status" -eq 2 ] || { echo "$output"; false; }

  gate --mode=merge --range=HEAD~1..HEAD
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"Review:            ✅ pass"* ]] || { echo "$output"; false; }
}

@test "push mode does not run the Review row" {
  STUB_RC_REVIEW=1 gate --mode=push --range=HEAD~1..HEAD
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" != *"Review:"* ]] || { echo "$output"; false; }
}

@test "merge: a missing check-review.sh fails the Review row closed" {
  rm "$STUB/scripts/check-review.sh"
  gate --mode=merge --range=HEAD~1..HEAD
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"Review:            ❌ fail"* ]] || { echo "$output"; false; }
  [[ "$output" == *"validator not found at scripts/check-review.sh"* ]] || { echo "$output"; false; }
}



# skip_fixture: a GitHub origin and a gh stub serving $PRS_JSON (or failing
# when GH_FAIL=1) for the --skip-review PR lookup.
skip_fixture() {
  git -C "$PROJECT_DIR" remote add origin https://github.com/example/repo.git
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  export PRS_JSON="$BATS_TEST_TMPDIR/prs.json" GH_LOG="$BATS_TEST_TMPDIR/gh.log"
  printf '[]\n' > "$PRS_JSON"
  cat > "$BATS_TEST_TMPDIR/bin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
[ "${GH_FAIL:-0}" != 1 ] || exit 1
filter=""
while [ "$#" -gt 0 ]; do
  case "$1" in --jq|-q) filter="$2"; shift 2 ;; *) shift ;; esac
done
jq -r "$filter" "$PRS_JSON"
SH
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

@test "--skip-review with no open PR at the head: Review is n/a and does not run" {
  skip_fixture
  STUB_RC_REVIEW=1 gate --mode=merge --range=HEAD~1..HEAD --skip-review
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"Review:            ➖ n/a"* ]] || { echo "$output"; false; }
  [[ "$output" != *"--skip-review ignored"* ]] || { echo "$output"; false; }
  grep -q -- "--search $(git -C "$PROJECT_DIR" rev-parse HEAD)" "$GH_LOG"
}

@test "--skip-review with an open PR at the head is ignored and the Review row runs" {
  skip_fixture
  local head
  head="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  jq -n --arg h "$head" '[{number: 4, headRefOid: $h, state: "OPEN", title: "feat: change", body: ""}]' > "$PRS_JSON"
  STUB_RC_REVIEW=1 gate --mode=merge --range=HEAD~1..HEAD --skip-review
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"--skip-review ignored: PR #4 is open at head $head"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Review:            ❌ fail"* ]] || { echo "$output"; false; }
  [[ "$output" == *"[stub:check-review.sh] ran"* ]] || { echo "$output"; false; }
}

@test "--skip-review fails the Review row closed when the PR lookup fails" {
  skip_fixture
  GH_FAIL=1 gate --mode=merge --range=HEAD~1..HEAD --skip-review
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"Review:            ❌ fail"* ]] || { echo "$output"; false; }
  [[ "$output" == *"cannot tell whether a PR exists"* ]] || { echo "$output"; false; }
}

# R1: --target=main (with or without --skip-review) never hides an open PR.
@test "a push that targets the default branch runs the Review row when a PR is open, n/a only when gh finds none" {
  skip_fixture
  local head flags
  head="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  for flags in '--target=main' '--target=main --skip-review'; do
    printf '[]\n' > "$PRS_JSON"
    STUB_RC_REVIEW=1 gate --mode=merge --range=HEAD~1..HEAD $flags
    [ "$status" -eq 0 ] || { echo "$flags: $output"; false; }
    [[ "$output" == *"Review:            ➖ n/a"* ]] || { echo "$output"; false; }
    jq -n --arg h "$head" '[{number: 4, headRefOid: $h, state: "OPEN", title: "feat: change", body: ""}]' > "$PRS_JSON"
    STUB_RC_REVIEW=1 gate --mode=merge --range=HEAD~1..HEAD $flags
    [ "$status" -eq 1 ] || { echo "$flags: $output"; false; }
    [[ "$output" == *"ignored: PR #4 is open at head $head; the Review row runs"* ]] || { echo "$output"; false; }
    [[ "$output" == *"Review:            ❌ fail"* ]] || { echo "$output"; false; }
  done
  GH_FAIL=1 gate --mode=merge --range=HEAD~1..HEAD --target=main
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"cannot tell whether a PR exists"* ]] || { echo "$output"; false; }
}

# R2: a payload without lib/pr.sh cannot look, so it fails closed.
@test "--skip-review without lib/pr.sh fails the Review row closed" {
  skip_fixture
  rm "$STUB/scripts/lib/pr.sh"
  gate --mode=merge --range=HEAD~1..HEAD --skip-review
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"lib/pr.sh is missing or did not load"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Review:            ❌ fail"* ]] || { echo "$output"; false; }
}

# R3: the lookup does not depend on a remote named origin.
@test "--skip-review looks for PRs through gh whatever the remote is called" {
  skip_fixture
  local head
  head="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  git -C "$PROJECT_DIR" remote rename origin upstream
  jq -n --arg h "$head" '[{number: 4, headRefOid: $h, state: "OPEN", title: "feat: change", body: ""}]' > "$PRS_JSON"
  STUB_RC_REVIEW=1 gate --mode=merge --range=HEAD~1..HEAD --skip-review
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"--skip-review ignored: PR #4"* ]] || { echo "$output"; false; }

  git -C "$PROJECT_DIR" remote remove upstream
  STUB_RC_REVIEW=1 GH_REPO=example/repo gate --mode=merge --range=HEAD~1..HEAD --skip-review
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"--skip-review ignored: PR #4"* ]] || { echo "$output"; false; }
}

@test "--skip-review with no GitHub remote gh can use fails closed rather than assume no PR" {
  # gh here is a stub that fails as gh does with no usable remote.
  skip_fixture
  git -C "$PROJECT_DIR" remote remove origin
  GH_FAIL=1 gate --mode=merge --range=HEAD~1..HEAD --skip-review
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"Review:            ❌ fail"* ]] || { echo "$output"; false; }
}

# The owner's first push of the default branch to a proven-empty repository
# (the dispatcher's TRELLIS_PREPUSH_EMPTY_REMOTE_HEAD). gh fails throughout, as
# it does with the gate's private HOME, and check-pr.sh is the real one.
first_push_fixture() {
  skip_fixture
  cp "$REAL_SCRIPTS/check-pr.sh" "$STUB/scripts/check-pr.sh"
  git -C "$PROJECT_DIR" checkout -q --orphan first
  git -C "$PROJECT_DIR" commit --allow-empty -qm 'chore: start'
  git -C "$PROJECT_DIR" branch -M main
  FIRST="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  FIRST_RANGE="$(git -C "$PROJECT_DIR" hash-object -t tree /dev/null)..$FIRST"
  export GH_FAIL=1 STUB_RC_REVIEW=1
}

@test "a proven first push to an empty repository waives the open-PR rule and says so" {
  first_push_fixture
  TRELLIS_ALLOW_MAIN_PUSH=1 TRELLIS_PREPUSH_EMPTY_REMOTE_HEAD="$FIRST" \
    gate --mode=merge --range="$FIRST_RANGE" --target=main
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"open-PR rule waived: TRELLIS_ALLOW_MAIN_PUSH=1 is set and a live git ls-remote found no refs"*"$FIRST"* ]] || { echo "$output"; false; }
  [[ "$output" == *"PR hygiene:        ✅ pass"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Review:            ➖ n/a — waived (first push to an empty repository)"* ]] || { echo "$output"; false; }
  [ ! -e "$GH_LOG" ]
}

@test "the first-push waiver needs every condition" {
  first_push_fixture
  local empty_tree="${FIRST_RANGE%%..*}" old
  old="$(git -C "$PROJECT_DIR" commit-tree -m 'chore: other' "$empty_tree")"
  refused() {
    [ "$status" -eq 1 ] || { echo "$output"; return 1; }
    [[ "$output" != *waived* && "$output" == *"Review:            ❌ fail"* ]] || { echo "$output"; return 1; }
  }
  # No proof; no owner override; proof for another commit; not from the empty
  # tree; not a push of the default branch.
  TRELLIS_ALLOW_MAIN_PUSH=1 gate --mode=merge --range="$FIRST_RANGE" --target=main
  refused
  TRELLIS_PREPUSH_EMPTY_REMOTE_HEAD="$FIRST" gate --mode=merge --range="$FIRST_RANGE" --target=main
  refused
  TRELLIS_ALLOW_MAIN_PUSH=1 TRELLIS_PREPUSH_EMPTY_REMOTE_HEAD="$old" gate --mode=merge --range="$FIRST_RANGE" --target=main
  refused
  TRELLIS_ALLOW_MAIN_PUSH=1 TRELLIS_PREPUSH_EMPTY_REMOTE_HEAD="$FIRST" gate --mode=merge --range="$old..$FIRST" --target=main
  refused
  TRELLIS_ALLOW_MAIN_PUSH=1 TRELLIS_PREPUSH_EMPTY_REMOTE_HEAD="$FIRST" gate --mode=merge --range="$FIRST_RANGE"
  refused
}

@test "the first-push waiver leaves every other check blocking" {
  first_push_fixture
  export TRELLIS_ALLOW_MAIN_PUSH=1 TRELLIS_PREPUSH_EMPTY_REMOTE_HEAD="$FIRST"
  local row
  for row in STUB_RC_1 STUB_RC_2 STUB_RC_3 STUB_RC_6; do
    export "$row=1"
    gate --mode=merge --range="$FIRST_RANGE" --target=main
    unset "$row"
    [ "$status" -eq 1 ] || { echo "$row: $output"; false; }
    [[ "$output" == *'Overall: BLOCKED'* ]] || { echo "$row: $output"; false; }
  done
  # The rest of PR hygiene still judges the commits.
  git -C "$PROJECT_DIR" commit --allow-empty -qm 'not a conventional subject'
  FIRST="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  TRELLIS_PREPUSH_EMPTY_REMOTE_HEAD="$FIRST" gate --mode=merge --range="${FIRST_RANGE%%..*}..$FIRST" --target=main
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"PR hygiene:        ❌ fail"*"commit-subject: not a conventional subject"* ]] || { echo "$output"; false; }
  # Gate config in the first push is refused, whatever it claims.
  printf '{"schema_version":1}\n' > "$PROJECT_DIR/.trellis.json"
  git -C "$PROJECT_DIR" add .trellis.json
  git -C "$PROJECT_DIR" commit -qm 'chore: gate config'
  FIRST="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  TRELLIS_PREPUSH_EMPTY_REMOTE_HEAD="$FIRST" gate --mode=merge --range="${FIRST_RANGE%%..*}..$FIRST" --target=main
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *'a push that targets main/master cannot change gate config'* ]] || { echo "$output"; false; }
}
