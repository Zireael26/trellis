#!/usr/bin/env bats
# Tests for check-pr.sh — Conventional Commits subject regex (line 35).
# Covers:
#   - Audit-closure: `!` breaking-change marker (scoped + unscoped) accepted;
#     empty scope `feat(): subject` rejected.
#   - Real defect: `codex` type is allowed on commit subjects, matching the
#     branch-name allowlist on line 24.
#
# Approach: each test stages a single commit on top of a clean fixture repo
# and invokes `check-pr.sh --range=HEAD~1..HEAD`, so the subject check is
# isolated from branch-name and PR-size gates.
#   - HEAD stays on `main` so branch-name check short-circuits (lines 21–22).
#   - `--allow-empty` keeps PR size at 0/0, so the size gate is satisfied.
#   - CLAUDE_PROJECT_DIR is pointed at the fixture so no host config leaks in.

setup() {
  # BATS_TEST_FILENAME is set by bats to the real path of this .bats file
  # (top-level $BASH_SOURCE[0] is unreliable across bats releases).
  SCRIPT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)/scripts/check-pr.sh"
  PROJECT_DIR="$(mktemp -d)"
  (
    cd "$PROJECT_DIR"
    git init -q -b main
    git config user.email "test@example.com"
    git config user.name  "test"
    git commit --allow-empty -q -m "init"
  )
  export CLAUDE_PROJECT_DIR="$PROJECT_DIR"
  unset CODEX_PROJECT_DIR
}

teardown() {
  if [ -n "${PROJECT_DIR:-}" ] && [ -d "$PROJECT_DIR" ]; then
    rm -rf "$PROJECT_DIR"
  fi
}

# Commit a single empty commit with the given subject, then run check-pr.sh
# against just that commit. Exit code: 0=pass, 1=fail, 2=warn (per pg_exit_code).
commit_and_check() {
  local subject="$1"
  (
    cd "$PROJECT_DIR"
    git commit --allow-empty -q -m "$subject"
  )
  run bash -c "cd '$PROJECT_DIR' && '$SCRIPT' --range=HEAD~1..HEAD"
}

@test "audit-closure: 'feat!: bang' passes (breaking-change marker, no scope)" {
  commit_and_check "feat!: bang"
  [ "$status" -eq 0 ]
}

@test "audit-closure: 'fix(api)!: scoped bang' passes (breaking-change marker, scoped)" {
  commit_and_check "fix(api)!: scoped bang"
  [ "$status" -eq 0 ]
}

@test "audit-closure: 'feat(): empty' fails (empty scope is invalid)" {
  commit_and_check "feat(): empty"
  [ "$status" -eq 1 ]
  [[ "$output" == *"commit-subject"* ]] || false
}

@test "codex-fix: 'codex: subject' passes (unscoped)" {
  commit_and_check "codex: subject"
  [ "$status" -eq 0 ]
}

@test "codex-fix: 'codex(scope): subject' passes (scoped)" {
  commit_and_check "codex(scope): subject"
  [ "$status" -eq 0 ]
}

@test "range accepts real merge commits but rejects an authored Merge subject" {
  commit_and_check 'Merge invented subject'
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  git -C "$PROJECT_DIR" switch -qc feature
  git -C "$PROJECT_DIR" commit --allow-empty -qm 'feat: real work'
  git -C "$PROJECT_DIR" switch -q main
  git -C "$PROJECT_DIR" merge --no-ff -qm 'Merge feature: real merge' feature
  run bash -c "cd '$PROJECT_DIR' && '$SCRIPT' --range=HEAD^1..HEAD"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "range accepts a standard revert only when its referenced commit exists" {
  local target
  target="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  git -C "$PROJECT_DIR" commit --allow-empty -qm 'Revert "init"' -m "This reverts commit $target."
  run bash -c "cd '$PROJECT_DIR' && '$SCRIPT' --range=HEAD~1..HEAD"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  git -C "$PROJECT_DIR" commit --allow-empty -qm 'Revert "init"' -m 'This reverts commit deadbeef.'
  run bash -c "cd '$PROJECT_DIR' && '$SCRIPT' --range=HEAD~1..HEAD"
  [ "$status" -eq 1 ] || { echo "$output"; false; }
}

@test "range refuses autosquash and Applying subjects even with existing targets" {
  local subject
  for subject in 'fixup! init' 'squash! init' 'amend! init' 'Applying patch subject'; do
    commit_and_check "$subject"
    [ "$status" -eq 1 ] || { echo "$subject passed: $output"; false; }
  done
}

@test "baseline: 'feat: subject' passes" {
  commit_and_check "feat: subject"
  [ "$status" -eq 0 ]
}

@test "baseline: 'random: subject' fails (unknown type)" {
  commit_and_check "random: subject"
  [ "$status" -eq 1 ]
  [[ "$output" == *"commit-subject"* ]] || false
}

@test "baseline: 'feat:nospace' fails (missing space after colon)" {
  commit_and_check "feat:nospace"
  [ "$status" -eq 1 ]
  [[ "$output" == *"commit-subject"* ]] || false
}

@test "length: 72-char conventional subject passes, 73-char emits notice (exit 0), non-conventional >72-char fails" {
  local subject_72 subject_73 bad_75
  subject_72="feat(gate): $(printf '%60s' '' | tr ' ' 'a')"
  subject_73="feat(gate): $(printf '%61s' '' | tr ' ' 'a')"
  bad_75="Update gate $(printf '%63s' '' | tr ' ' 'a')"
  [ "${#subject_72}" -eq 72 ]
  [ "${#subject_73}" -eq 73 ]
  [ "${#bad_75}" -eq 75 ]

  commit_and_check "$subject_72"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -Fq 'pass PR hygiene' <<<"$output" || { echo "$output"; false; }

  commit_and_check "$subject_73"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -Fq 'notice PR hygiene' <<<"$output" || { echo "$output"; false; }
  grep -Fq "commit-subject: $subject_73  (>72 chars)" <<<"$output" || { echo "$output"; false; }

  commit_and_check "$bad_75"
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  grep -Fq 'fail PR hygiene' <<<"$output" || { echo "$output"; false; }
  grep -Fq "commit-subject: $bad_75" <<<"$output" || { echo "$output"; false; }
}

@test "pr-title: 72-char passes, 73-char emits notice (exit 0), non-conventional and multiline PR titles fail" {
  local title_72 title_73
  title_72="feat(gate): $(printf '%60s' '' | tr ' ' 'b')"
  title_73="feat(gate): $(printf '%61s' '' | tr ' ' 'b')"
  [ "${#title_72}" -eq 72 ]
  [ "${#title_73}" -eq 73 ]

  git -C "$PROJECT_DIR" commit --allow-empty -q -m "feat(gate): short commit subject"

  run "$SCRIPT" --range=HEAD~1..HEAD --pr-title="$title_72"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -Fq 'pass PR hygiene' <<<"$output" || { echo "$output"; false; }

  run "$SCRIPT" --range=HEAD~1..HEAD --pr-title="$title_73"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -Fq 'notice PR hygiene' <<<"$output" || { echo "$output"; false; }
  grep -Fq "pr-title: $title_73  (>72 chars)" <<<"$output" || { echo "$output"; false; }

  run "$SCRIPT" --range=HEAD~1..HEAD --pr-title="Update gate"
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  grep -Fq 'fail PR hygiene' <<<"$output" || { echo "$output"; false; }
  grep -Fq 'pr-title: Update gate' <<<"$output" || { echo "$output"; false; }

  run "$SCRIPT" --range=HEAD~1..HEAD --pr-title=$'feat(gate): ok\nsecond-line-payload'
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  grep -Fq 'fail PR hygiene' <<<"$output" || { echo "$output"; false; }
  grep -Fq 'pr-title: feat(gate): ok' <<<"$output" || { echo "$output"; false; }
}

@test "pr-title: push mode makes no gh call via PG_MODE=push or --mode=push" {
  local title_73 head_oid bin_dir prs_json gh_log
  title_73="feat(gate): $(printf '%61s' '' | tr ' ' 'b')"
  [ "${#title_73}" -eq 73 ]

  git -C "$PROJECT_DIR" commit --allow-empty -q -m "feat(gate): short commit subject"
  head_oid="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  git -C "$PROJECT_DIR" remote add origin https://github.com/example/repo.git

  bin_dir="$BATS_TEST_TMPDIR/gh-push-bin"
  prs_json="$BATS_TEST_TMPDIR/prs-push.json"
  gh_log="$BATS_TEST_TMPDIR/gh-push.log"
  mkdir -p "$bin_dir"
  jq -n --arg h "$head_oid" --arg t "$title_73" \
    '[{number:1,headRefOid:$h,state:"OPEN",title:$t}]' > "$prs_json"
  cat > "$bin_dir/gh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> '$gh_log'
filter=""
while [ "\$#" -gt 0 ]; do
  case "\$1" in
    --jq|-q) filter="\$2"; shift 2 ;;
    *) shift ;;
  esac
done
jq -r "\$filter" '$prs_json'
EOF
  chmod +x "$bin_dir/gh"

  run env PATH="$bin_dir:$PATH" PG_MODE=push "$SCRIPT" --range=HEAD~1..HEAD
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ ! -e "$gh_log" ] || { cat "$gh_log"; false; }

  run env -u PG_MODE PATH="$bin_dir:$PATH" "$SCRIPT" --mode=push --range=HEAD~1..HEAD
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ ! -e "$gh_log" ] || { cat "$gh_log"; false; }

  run env PATH="$bin_dir:$PATH" PG_MODE=merge "$SCRIPT" --mode=push --range=HEAD~1..HEAD
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ ! -e "$gh_log" ] || { cat "$gh_log"; false; }

  # Explicit --mode=merge overrides PG_MODE=push and surfaces the 73-char PR title as notice (exit 0).
  run env PATH="$bin_dir:$PATH" PG_MODE=push "$SCRIPT" --mode=merge --range=HEAD~1..HEAD
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -s "$gh_log" ] || { echo "expected gh call in merge mode"; false; }
  grep -Fq 'notice PR hygiene' <<<"$output" || { echo "$output"; false; }
  grep -Fq "pr-title: $title_73  (>72 chars)" <<<"$output" || { echo "$output"; false; }
}

@test "pr-title: non-GitHub remotes never invoke gh" {
  local bin_dir gh_log url
  git -C "$PROJECT_DIR" commit --allow-empty -q -m "feat(gate): short commit subject"
  git -C "$PROJECT_DIR" remote add origin https://gitlab.example.com/team/repo.git

  bin_dir="$BATS_TEST_TMPDIR/gh-non-github-bin"
  gh_log="$BATS_TEST_TMPDIR/gh-non-github.log"
  mkdir -p "$bin_dir"
  cat > "$bin_dir/gh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> '$gh_log'
exit 1
EOF
  chmod +x "$bin_dir/gh"

  for url in \
    "https://gitlab.example.com/team/repo.git" \
    "git@gitlab.com:team/repo.git" \
    "https://bitbucket.org/team/repo.git" \
    "https://example.com/github.com/repo.git" \
    "https://notgithub.com/team/repo.git" \
    "/tmp/local-origin.git"; do
    git -C "$PROJECT_DIR" config remote.origin.url "$url"
    run env -u PG_MODE -u GH_HOST PATH="$bin_dir:$PATH" "$SCRIPT" --range=HEAD~1..HEAD
    [ "$status" -eq 0 ] || { echo "url=$url: $output"; false; }
    [ ! -e "$gh_log" ] || { echo "gh called for $url:"; cat "$gh_log"; false; }
  done
}

@test "pr: gh empty list, gh failure and hung gh fail closed in merge mode, and standalone jq is unnecessary" {
  local title_73 head_oid bin_dir prs_json gh_log no_jq_bin jq_bin util util_path url
  title_73="feat(gate): $(printf '%61s' '' | tr ' ' 'c')"
  [ "${#title_73}" -eq 73 ]

  git -C "$PROJECT_DIR" commit --allow-empty -q -m "feat(gate): short commit subject"
  head_oid="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  git -C "$PROJECT_DIR" remote add origin https://github.com/example/repo.git

  bin_dir="$BATS_TEST_TMPDIR/gh-state-bin"
  prs_json="$BATS_TEST_TMPDIR/prs-state.json"
  gh_log="$BATS_TEST_TMPDIR/gh-state.log"
  mkdir -p "$bin_dir"

  # 1. Empty [] response from gh (no open PR yet) -> merge fails closed (1).
  printf '[]\n' > "$prs_json"
  cat > "$bin_dir/gh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> '$gh_log'
filter=""
while [ "\$#" -gt 0 ]; do
  case "\$1" in
    --jq|-q) filter="\$2"; shift 2 ;;
    *) shift ;;
  esac
done
jq -r "\$filter" '$prs_json'
EOF
  chmod +x "$bin_dir/gh"

  run env -u PG_MODE PATH="$bin_dir:$PATH" "$SCRIPT" --range=HEAD~1..HEAD
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [ -s "$gh_log" ] || { echo "expected gh lookup"; false; }
  grep -Fq "pr: no open PR has head $head_oid; merge needs exactly one" <<<"$output" || { echo "$output"; false; }

  # 2. Failing gh (offline/unauthenticated) on HTTPS and SSH GitHub remotes -> fail (1).
  cat > "$bin_dir/gh" <<'EOF'
#!/usr/bin/env bash
echo "error connecting to api.github.com" >&2
exit 1
EOF
  chmod +x "$bin_dir/gh"

  for url in "https://github.com/example/repo.git" "git@github.com:example/repo.git"; do
    git -C "$PROJECT_DIR" config remote.origin.url "$url"
    run env -u PG_MODE PATH="$bin_dir:$PATH" "$SCRIPT" --range=HEAD~1..HEAD
    [ "$status" -eq 1 ] || { echo "url=$url status=$status: $output"; false; }
    grep -Fq 'fail PR hygiene' <<<"$output" || { echo "$output"; false; }
    grep -Fq 'pr: unable to look up open PR via gh' <<<"$output" || { echo "$output"; false; }
  done

  # 2b. Hung gh is bounded by PROCESS_GATE_GH_TIMEOUT and fails closed (1).
  cat > "$bin_dir/gh" <<'EOF'
#!/usr/bin/env bash
sleep 30
EOF
  chmod +x "$bin_dir/gh"
  run env -u PG_MODE PROCESS_GATE_GH_TIMEOUT=1 PATH="$bin_dir:$PATH" "$SCRIPT" --range=HEAD~1..HEAD
  [ "$status" -eq 1 ] || { echo "status=$status: $output"; false; }
  grep -Fq 'fail PR hygiene' <<<"$output" || { echo "$output"; false; }
  grep -Fq 'pr: unable to look up open PR via gh' <<<"$output" || { echo "$output"; false; }

  cat > "$bin_dir/gh" <<'EOF'
#!/usr/bin/env bash
echo "error connecting to api.github.com" >&2
exit 1
EOF
  chmod +x "$bin_dir/gh"

  # 3. Failing gh reports beside an already-failing commit-subject finding.
  git -C "$PROJECT_DIR" commit --allow-empty -q -m "bad non-conventional commit"
  run env -u PG_MODE PATH="$bin_dir:$PATH" "$SCRIPT" --range=HEAD~1..HEAD
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  grep -Fq 'fail PR hygiene' <<<"$output" || { echo "$output"; false; }
  grep -Fq 'commit-subject: bad non-conventional commit' <<<"$output" || { echo "$output"; false; }
  grep -Fq 'pr: unable to look up open PR via gh' <<<"$output" || { echo "$output"; false; }

  # 4. Standalone jq absent from PATH still invokes gh --jq and catches a 73-char PR title.
  git -C "$PROJECT_DIR" commit --allow-empty -q -m "feat(gate): clean commit"
  head_oid="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  jq_bin="$(command -v jq)"
  "$jq_bin" -n --arg h "$head_oid" --arg t "$title_73" \
    '[{number:1,headRefOid:$h,state:"OPEN",title:$t}]' > "$prs_json"

  no_jq_bin="$BATS_TEST_TMPDIR/no-jq-bin"
  mkdir -p "$no_jq_bin"
  for util in bash dirname git env tr grep sed awk head tail cat wc cut mktemp rm mkdir; do
    util_path="$(type -P "$util" || true)"
    if [ -n "$util_path" ]; then
      ln -sf "$util_path" "$no_jq_bin/$util"
    fi
  done
  cat > "$no_jq_bin/gh" <<EOF
#!/bin/bash
filter=""
while [ "\$#" -gt 0 ]; do
  case "\$1" in
    --jq|-q) filter="\$2"; shift 2 ;;
    *) shift ;;
  esac
done
'$jq_bin' -r "\$filter" '$prs_json'
EOF
  chmod +x "$no_jq_bin/gh"
  if PATH="$no_jq_bin" command -v jq >/dev/null 2>&1; then
    echo "jq unexpectedly remained on PATH"
    false
  fi

  run env -u PG_MODE PATH="$no_jq_bin" "$SCRIPT" --range=HEAD~1..HEAD
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -Fq 'notice PR hygiene' <<<"$output" || { echo "$output"; false; }
  grep -Fq "pr-title: $title_73  (>72 chars)" <<<"$output" || { echo "$output"; false; }
}

@test "pr-title: multiline gh PR title fails and CLAUDE_PROJECT_DIR overrides caller PWD" {
  local title_73 head_oid bin_dir prs_json gh_pwd other_repo
  title_73="feat(gate): $(printf '%61s' '' | tr ' ' 'd')"
  [ "${#title_73}" -eq 73 ]

  git -C "$PROJECT_DIR" commit --allow-empty -q -m "feat(gate): short commit subject"
  head_oid="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  git -C "$PROJECT_DIR" remote add origin https://github.com/example/repo.git

  bin_dir="$BATS_TEST_TMPDIR/gh-multi-bin"
  prs_json="$BATS_TEST_TMPDIR/prs-multi.json"
  gh_pwd="$BATS_TEST_TMPDIR/gh-pwd.txt"
  mkdir -p "$bin_dir"

  # 1. Multiline title in JSON evaluated through gh --jq fails closed.
  jq -n --arg h "$head_oid" --arg t $'feat(gate): ok\nsecond-line-payload' \
    '[{number:1,headRefOid:$h,state:"OPEN",title:$t}]' > "$prs_json"
  cat > "$bin_dir/gh" <<EOF
#!/usr/bin/env bash
pwd > '$gh_pwd'
filter=""
while [ "\$#" -gt 0 ]; do
  case "\$1" in
    --jq|-q) filter="\$2"; shift 2 ;;
    *) shift ;;
  esac
done
jq -r "\$filter" '$prs_json'
EOF
  chmod +x "$bin_dir/gh"

  run env -u PG_MODE PATH="$bin_dir:$PATH" "$SCRIPT" --range=HEAD~1..HEAD
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  grep -Fq 'fail PR hygiene' <<<"$output" || { echo "$output"; false; }
  grep -Fq 'pr-title: feat(gate): ok' <<<"$output" || { echo "$output"; false; }

  # 2. Raw unescaped trailing line emitted by gh also fails closed.
  cat > "$bin_dir/gh" <<'EOF'
#!/usr/bin/env bash
printf 'title:feat(gate): ok\nsecond-line-payload\n'
EOF
  chmod +x "$bin_dir/gh"

  run env -u PG_MODE PATH="$bin_dir:$PATH" "$SCRIPT" --range=HEAD~1..HEAD
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  grep -Fq 'fail PR hygiene' <<<"$output" || { echo "$output"; false; }

  # 3. Caller PWD in a different repository still inspects CLAUDE_PROJECT_DIR for git & gh.
  other_repo="$BATS_TEST_TMPDIR/other-repo"
  mkdir -p "$other_repo"
  git -C "$other_repo" init -q -b main
  git -C "$other_repo" config user.email "other@example.com"
  git -C "$other_repo" config user.name "other"
  git -C "$other_repo" commit --allow-empty -q -m "chore: other init"
  git -C "$other_repo" commit --allow-empty -q -m "chore: other second"
  git -C "$other_repo" remote add origin https://gitlab.example.com/other/repo.git

  jq -n --arg h "$head_oid" --arg t "$title_73" \
    '[{number:1,headRefOid:$h,state:"OPEN",title:$t}]' > "$prs_json"
  cat > "$bin_dir/gh" <<EOF
#!/usr/bin/env bash
pwd > '$gh_pwd'
filter=""
while [ "\$#" -gt 0 ]; do
  case "\$1" in
    --jq|-q) filter="\$2"; shift 2 ;;
    *) shift ;;
  esac
done
jq -r "\$filter" '$prs_json'
EOF
  chmod +x "$bin_dir/gh"

  run bash -c "cd '$other_repo' && env -u PG_MODE PATH='$bin_dir:$PATH' CLAUDE_PROJECT_DIR='$PROJECT_DIR' '$SCRIPT' --range=HEAD~1..HEAD"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -Fq 'notice PR hygiene' <<<"$output" || { echo "$output"; false; }
  grep -Fq "pr-title: $title_73  (>72 chars)" <<<"$output" || { echo "$output"; false; }
  [ "$(cd "$(cat "$gh_pwd")" && pwd -P)" = "$(cd "$PROJECT_DIR" && pwd -P)" ] || {
    echo "gh ran in $(cat "$gh_pwd") instead of $PROJECT_DIR"
    false
  }
}

@test "pr: missing gh on PATH fails GitHub remotes in merge mode without affecting non-GitHub or push mode" {
  local no_gh_bin util util_path url
  no_gh_bin="$BATS_TEST_TMPDIR/no-gh-bin"
  mkdir -p "$no_gh_bin"
  for util in bash dirname git env tr grep sed awk head tail cat wc cut mktemp rm mkdir; do
    util_path="$(type -P "$util" || true)"
    if [ -n "$util_path" ]; then
      ln -sf "$util_path" "$no_gh_bin/$util"
    fi
  done
  if PATH="$no_gh_bin" command -v gh >/dev/null 2>&1; then
    echo "gh unexpectedly remained on PATH"
    false
  fi

  git -C "$PROJECT_DIR" commit --allow-empty -q -m "feat(gate): short commit subject"

  # 1. Local repo without origin passes without gh.
  run env -u PG_MODE -u GH_HOST PATH="$no_gh_bin" "$SCRIPT" --range=HEAD~1..HEAD
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -Fq 'pass PR hygiene' <<<"$output" || { echo "$output"; false; }

  # 2. Non-GitHub origin passes without gh.
  git -C "$PROJECT_DIR" remote add origin https://gitlab.example.com/team/repo.git
  run env -u PG_MODE -u GH_HOST PATH="$no_gh_bin" "$SCRIPT" --range=HEAD~1..HEAD
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -Fq 'pass PR hygiene' <<<"$output" || { echo "$output"; false; }

  # 3. GitHub origin in merge mode without gh fails closed (rc=1).
  for url in "https://github.com/example/repo.git" "git@github.com:example/repo.git"; do
    git -C "$PROJECT_DIR" config remote.origin.url "$url"
    run env -u PG_MODE -u GH_HOST PATH="$no_gh_bin" "$SCRIPT" --range=HEAD~1..HEAD
    [ "$status" -eq 1 ] || { echo "url=$url status=$status: $output"; false; }
    grep -Fq 'fail PR hygiene' <<<"$output" || { echo "$output"; false; }
    grep -Fq 'pr: unable to look up the open PR (gh not found on PATH)' <<<"$output" || { echo "$output"; false; }
  done

  # 4. Push mode passes without gh on a GitHub origin; an explicit --pr-title
  # does not stand in for the PR body at merge.
  run env -u PG_MODE -u GH_HOST PATH="$no_gh_bin" "$SCRIPT" --mode=push --range=HEAD~1..HEAD
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run env -u GH_HOST PG_MODE=push PATH="$no_gh_bin" "$SCRIPT" --range=HEAD~1..HEAD
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run env -u PG_MODE -u GH_HOST PATH="$no_gh_bin" "$SCRIPT" --range=HEAD~1..HEAD --pr-title="feat(gate): explicit title"
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  grep -Fq 'pr: unable to look up the open PR (gh not found on PATH)' <<<"$output" || { echo "$output"; false; }
  run env -u GH_HOST PATH="$no_gh_bin" "$SCRIPT" --mode=push --range=HEAD~1..HEAD --pr-title="feat(gate): explicit title"
  [ "$status" -eq 0 ] || { echo "$output"; false; }

  # 5. Missing gh reports beside an already-failing commit subject.
  git -C "$PROJECT_DIR" commit --allow-empty -q -m "bad non-conventional commit"
  run env -u PG_MODE -u GH_HOST PATH="$no_gh_bin" "$SCRIPT" --range=HEAD~1..HEAD
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  grep -Fq 'fail PR hygiene' <<<"$output" || { echo "$output"; false; }
  grep -Fq 'commit-subject: bad non-conventional commit' <<<"$output" || { echo "$output"; false; }
  grep -Fq 'pr: unable to look up the open PR (gh not found on PATH)' <<<"$output" || { echo "$output"; false; }
}

@test "pr-title: url.<base>.insteadOf aliases, uppercase URL schemes, and GH_HOST match GitHub remotes" {
  local title_73 head_oid bin_dir prs_json gh_log url
  title_73="feat(gate): $(printf '%61s' '' | tr ' ' 'e')"
  [ "${#title_73}" -eq 73 ]

  git -C "$PROJECT_DIR" commit --allow-empty -q -m "feat(gate): short commit subject"
  head_oid="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

  bin_dir="$BATS_TEST_TMPDIR/gh-insteadof-bin"
  prs_json="$BATS_TEST_TMPDIR/prs-insteadof.json"
  gh_log="$BATS_TEST_TMPDIR/gh-insteadof.log"
  mkdir -p "$bin_dir"
  jq -n --arg h "$head_oid" --arg t "$title_73" \
    '[{number:1,headRefOid:$h,state:"OPEN",title:$t}]' > "$prs_json"
  cat > "$bin_dir/gh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> '$gh_log'
filter=""
while [ "\$#" -gt 0 ]; do
  case "\$1" in
    --jq|-q) filter="\$2"; shift 2 ;;
    *) shift ;;
  esac
done
jq -r "\$filter" '$prs_json'
EOF
  chmod +x "$bin_dir/gh"

  # 1. url.<base>.insteadOf shorthand resolving to GitHub invokes gh and surfaces the >72-char PR title as notice.
  git -C "$PROJECT_DIR" config 'url.git@github.com:.insteadOf' 'gh:'
  git -C "$PROJECT_DIR" remote add origin 'gh:example/repo.git'
  rm -f "$gh_log"
  run env -u PG_MODE -u GH_HOST PATH="$bin_dir:$PATH" "$SCRIPT" --range=HEAD~1..HEAD
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -s "$gh_log" ] || { echo "expected gh call via url.insteadOf"; false; }
  grep -Fq 'notice PR hygiene' <<<"$output" || { echo "$output"; false; }
  grep -Fq "pr-title: $title_73  (>72 chars)" <<<"$output" || { echo "$output"; false; }

  # 2. Uppercase and mixed-case URL schemes targeting github.com / ssh.github.com invoke gh.
  git -C "$PROJECT_DIR" config --unset 'url.git@github.com:.insteadOf'
  for url in \
    "HTTPS://github.com/example/repo.git" \
    "Http://GitHub.COM/example/repo.git" \
    "SSH://git@ssh.github.com:443/example/repo.git" \
    "GIT+SSH://git@github.com/example/repo.git" \
    "GIT://github.com/example/repo.git"; do
    git -C "$PROJECT_DIR" config remote.origin.url "$url"
    rm -f "$gh_log"
    run env -u PG_MODE -u GH_HOST PATH="$bin_dir:$PATH" "$SCRIPT" --range=HEAD~1..HEAD
    [ "$status" -eq 0 ] || { echo "url=$url status=$status: $output"; false; }
    [ -s "$gh_log" ] || { echo "expected gh call for $url"; false; }
    grep -Fq 'notice PR hygiene' <<<"$output" || { echo "$output"; false; }
  done

  # 3. GH_HOST matches an enterprise host case-insensitively, including with an uppercase scheme.
  git -C "$PROJECT_DIR" config remote.origin.url "HTTPS://ghe.example.com/team/repo.git"
  rm -f "$gh_log"
  run env -u PG_MODE GH_HOST="GHE.Example.COM" PATH="$bin_dir:$PATH" "$SCRIPT" --range=HEAD~1..HEAD
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -s "$gh_log" ] || { echo "expected gh call for GH_HOST"; false; }
  grep -Fq 'notice PR hygiene' <<<"$output" || { echo "$output"; false; }
}

@test "pr-title: multi-zero and leading-zero PROCESS_GATE_GH_TIMEOUT values normalize to positive base-10 seconds" {
  local bin_dir timeout_log perl_bin util util_path raw expected
  git -C "$PROJECT_DIR" commit --allow-empty -q -m "feat(gate): short commit subject"
  git -C "$PROJECT_DIR" remote add origin https://github.com/example/repo.git

  bin_dir="$BATS_TEST_TMPDIR/gh-timeout-bin"
  timeout_log="$BATS_TEST_TMPDIR/gh-timeout.log"
  mkdir -p "$bin_dir"

  cat > "$bin_dir/timeout" <<EOF
#!/usr/bin/env bash
dur="\$1"
shift
printf 'dur=%s ' "\$dur" > '$timeout_log'
exec "\$@"
EOF
  chmod +x "$bin_dir/timeout"
  cp "$bin_dir/timeout" "$bin_dir/gtimeout"

  cat > "$bin_dir/gh" <<EOF
#!/usr/bin/env bash
printf 'http=%s\n' "\${GH_HTTP_TIMEOUT:-unset}" >> '$timeout_log'
exit 0
EOF
  chmod +x "$bin_dir/gh"

  for pair in "0:10" "00:10" "000:10" "08:8" "009:9"; do
    raw="${pair%%:*}"
    expected="${pair#*:}"
    rm -f "$timeout_log"
    # The stub answers with no listing, which merge mode refuses (1).
    run env -u PG_MODE -u GH_HTTP_TIMEOUT PROCESS_GATE_GH_TIMEOUT="$raw" PATH="$bin_dir:$PATH" "$SCRIPT" --range=HEAD~1..HEAD
    [ "$status" -eq 1 ] || { echo "raw=$raw status=$status: $output"; false; }
    grep -Fq 'pr: gh returned no open-PR listing' <<<"$output" || { echo "$output"; false; }
    [ "$(cat "$timeout_log")" = "dur=$expected http=${expected}s" ] || {
      echo "raw=$raw got '$(cat "$timeout_log")', expected 'dur=$expected http=${expected}s'"
      false
    }
  done

  # Leading-zero positive timeout (01) also bounds a hung gh on the perl fallback path.
  perl_bin="$BATS_TEST_TMPDIR/perl-only-bin"
  mkdir -p "$perl_bin"
  for util in bash dirname git env tr grep sed awk head tail cat wc cut mktemp rm mkdir perl sleep; do
    util_path="$(type -P "$util" || true)"
    if [ -n "$util_path" ]; then
      ln -sf "$util_path" "$perl_bin/$util"
    fi
  done
  cat > "$perl_bin/gh" <<'EOF'
#!/bin/bash
sleep 30
EOF
  chmod +x "$perl_bin/gh"

  run env -u PG_MODE -u GH_HTTP_TIMEOUT PROCESS_GATE_GH_TIMEOUT=01 PATH="$perl_bin" "$SCRIPT" --range=HEAD~1..HEAD
  [ "$status" -eq 1 ] || { echo "status=$status: $output"; false; }
  grep -Fq 'fail PR hygiene' <<<"$output" || { echo "$output"; false; }
  grep -Fq 'pr: unable to look up open PR via gh' <<<"$output" || { echo "$output"; false; }
}

@test "pr: an open-PR search with no head match fails closed, truncated or not" {
  local title_73 head_oid bin_dir prs_json
  title_73="feat(gate): $(printf '%61s' '' | tr ' ' 'f')"
  [ "${#title_73}" -eq 73 ]

  git -C "$PROJECT_DIR" commit --allow-empty -q -m "feat(gate): short commit subject"
  head_oid="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  git -C "$PROJECT_DIR" remote add origin https://github.com/example/repo.git

  bin_dir="$BATS_TEST_TMPDIR/gh-trunc-bin"
  prs_json="$BATS_TEST_TMPDIR/prs-trunc.json"
  mkdir -p "$bin_dir"
  cat > "$bin_dir/gh" <<EOF
#!/usr/bin/env bash
filter=""
while [ "\$#" -gt 0 ]; do
  case "\$1" in
    --jq|-q) filter="\$2"; shift 2 ;;
    *) shift ;;
  esac
done
jq -r "\$filter" '$prs_json'
EOF
  chmod +x "$bin_dir/gh"

  # 1. 99 non-matching open PRs (below --limit 100) -> no PR at the head -> fail (1).
  jq -n '[range(1; 100) | {number: ., headRefOid: "0000000000000000000000000000000000000000", state: "OPEN", title: "feat: unrelated"}]' > "$prs_json"
  run env -u PG_MODE PATH="$bin_dir:$PATH" "$SCRIPT" --range=HEAD~1..HEAD
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  grep -Fq "pr: no open PR has head $head_oid; merge needs exactly one" <<<"$output" || { echo "$output"; false; }

  # 2. 100 non-matching open PRs (hits --limit 100 with no match) -> fail (1).
  jq -n '[range(1; 101) | {number: ., headRefOid: "0000000000000000000000000000000000000000", state: "OPEN", title: "feat: unrelated"}]' > "$prs_json"
  run env -u PG_MODE PATH="$bin_dir:$PATH" "$SCRIPT" --range=HEAD~1..HEAD
  [ "$status" -eq 1 ] || { echo "status=$status: $output"; false; }
  grep -Fq 'fail PR hygiene' <<<"$output" || { echo "$output"; false; }
  grep -Fq "pr: open-PR search returned 100 results and may be truncated; no open PR found at head $head_oid" <<<"$output" || { echo "$output"; false; }

  # 3. 100 open PRs where one matches range_head still validates the matched PR title directly.
  jq -n --arg h "$head_oid" --arg b $'## Testing\nbats, exit 0\n## Risk\nordinary\n## How to revert\ngit revert -m 1 <merge>\n' \
    '([range(1; 100) | {number: ., headRefOid: "0000000000000000000000000000000000000000", state: "OPEN", title: "feat: unrelated"}]) + [{number: 100, headRefOid: $h, state: "OPEN", title: "feat(gate): matching valid title", body: $b}]' > "$prs_json"
  run env -u PG_MODE PATH="$bin_dir:$PATH" "$SCRIPT" --range=HEAD~1..HEAD
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -Fq 'pass PR hygiene' <<<"$output" || { echo "$output"; false; }

  jq -n --arg h "$head_oid" --arg t "$title_73" \
    '([range(1; 100) | {number: ., headRefOid: "0000000000000000000000000000000000000000", state: "OPEN", title: "feat: unrelated"}]) + [{number: 100, headRefOid: $h, state: "OPEN", title: $t}]' > "$prs_json"
  run env -u PG_MODE PATH="$bin_dir:$PATH" "$SCRIPT" --range=HEAD~1..HEAD
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -Fq 'notice PR hygiene' <<<"$output" || { echo "$output"; false; }
  grep -Fq "pr-title: $title_73  (>72 chars)" <<<"$output" || { echo "$output"; false; }

  # 4. A truncated search reports beside an already-failing commit subject.
  jq -n '[range(1; 101) | {number: ., headRefOid: "0000000000000000000000000000000000000000", state: "OPEN", title: "feat: unrelated"}]' > "$prs_json"
  git -C "$PROJECT_DIR" commit --allow-empty -q -m "bad non-conventional commit"
  run env -u PG_MODE PATH="$bin_dir:$PATH" "$SCRIPT" --range=HEAD~1..HEAD
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  grep -Fq 'fail PR hygiene' <<<"$output" || { echo "$output"; false; }
  grep -Fq 'commit-subject: bad non-conventional commit' <<<"$output" || { echo "$output"; false; }
  grep -Fq 'pr: open-PR search returned 100 results and may be truncated' <<<"$output" || { echo "$output"; false; }
}

@test "push: commits the remote's branches already hold are not judged, new ones are" {
  local long before tips="$BATS_TEST_TMPDIR/tips"
  long="Old subject $(printf '%80s' '' | tr ' ' 'a')"
  cd "$PROJECT_DIR"
  git switch -qc feat/x
  git commit --allow-empty -qm 'feat: own work'
  before="$(git rev-parse HEAD)"
  git switch -qc uat main
  git commit --allow-empty -qm "$long" -m 'Co-authored-by: Claude <noreply@anthropic.com>'
  git switch -q feat/x
  git merge -q --no-ff -m "Merge branch 'uat' into feat/x" uat
  # A local remote-tracking ref proves nothing: anyone can write one.
  git update-ref refs/remotes/origin/env/uat uat
  run "$SCRIPT" --mode=push --range="$before..HEAD"
  [ "$status" -eq 1 ] && [[ "$output" == *"ai-attribution: commit"* && "$output" == *"commit-subject"* && "$output" == *'run git fetch'* ]] ||
    { echo "$output"; false; }
  # Tips that say nothing about it: empty, unknown here, not a commit, junk.
  printf '%s\n' "" 1111111111111111111111111111111111111111 "$(git rev-parse 'HEAD^{tree}')" '--all' uat > "$tips"
  run "$SCRIPT" --mode=push --published-tips="$tips" --range="$before..HEAD"
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  # The remote's live answer names it.
  git rev-parse uat >> "$tips"
  run "$SCRIPT" --mode=push --published-tips="$tips" --range="$before..HEAD"
  [ "$status" -eq 0 ] && [[ "$output" == *'pass PR hygiene'* ]] || { echo "$output"; false; }
  run "$SCRIPT" --mode=merge --published-tips="$tips" --range="$before..HEAD"
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  # The same message on a new local commit is refused.
  git commit --allow-empty -qm "$long" -m 'Co-authored-by: Claude <noreply@anthropic.com>'
  run "$SCRIPT" --mode=push --published-tips="$tips" --range="$before..HEAD"
  [ "$status" -eq 1 ] && [[ "$output" == *"ai-attribution: commit $(git rev-parse --short=12 HEAD)"* ]] || { echo "$output"; false; }
  [ "$(grep -c 'ai-attribution: commit' <<< "$output")" -eq 1 ] || { echo "$output"; false; }
  # A local replace ref shows a clean message for it; the push still sends the real one.
  git replace HEAD "$(git commit-tree 'HEAD^{tree}' -p HEAD^ -m 'feat: clean')"
  run "$SCRIPT" --mode=push --published-tips="$tips" --range="$before..HEAD"
  [ "$status" -eq 1 ] && [[ "$output" == *'ai-attribution: commit'* ]] || { echo "$output"; false; }
}
