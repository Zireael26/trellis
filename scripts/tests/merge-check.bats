#!/usr/bin/env bats
# Tests for lib/default-branch.sh and scripts/merge-check.sh (Spec 087 W15 T46, SC-8, SC-16).

REPO_ROOT="$(CDPATH='' cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
MERGE_CHECK="$REPO_ROOT/scripts/merge-check.sh"
DEFAULT_BRANCH_LIB="$REPO_ROOT/core-rules/skills/process-gate/scripts/lib/default-branch.sh"

setup() {
  SANDBOX="$(cd "$BATS_TEST_TMPDIR" && pwd -P)"
  export HOME="$SANDBOX/home" TMPDIR="$SANDBOX/tmp"
  export GIT_CONFIG_GLOBAL="$HOME/.gitconfig" GIT_CONFIG_NOSYSTEM=1
  mkdir -p "$HOME" "$TMPDIR" "$SANDBOX/bin" "$SANDBOX/statuses" "$SANDBOX/state"
  git config --global user.email "test@example.invalid"
  git config --global user.name "test"
  git config --global init.defaultBranch main

  export FAKE_GH_DEFAULT_BRANCH="main"
  export FAKE_GH_NWO="acme/widget"
  export FAKE_PR_STATE="OPEN"
  export FAKE_PR_DRAFT="false"
  export FAKE_PR_BASE=""
  export FAKE_PR_HEAD=""
  export FAKE_STATUS_LOG="$SANDBOX/statuses/posted.jsonl"
  : > "$FAKE_STATUS_LOG"

  cat > "$SANDBOX/bin/gh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "repo" ] && [ "${2:-}" = "view" ]; then
  if [[ "$*" == *"defaultBranchRef"* ]]; then
    [ -n "${FAKE_GH_DEFAULT_BRANCH:-}" ] || exit 1
    printf '%s\n' "$FAKE_GH_DEFAULT_BRANCH"
    exit 0
  fi
  if [[ "$*" == *"nameWithOwner"* ]]; then
    [ -n "${FAKE_GH_NWO:-}" ] || exit 1
    printf '%s\n' "$FAKE_GH_NWO"
    exit 0
  fi
fi
if [ "${1:-}" = "pr" ] && [ "${2:-}" = "view" ]; then
  [ -z "${FAKE_GH_HANG_SECONDS:-}" ] || sleep "$FAKE_GH_HANG_SECONDS"
  pr_n="${3:-}"
  base_b="${FAKE_PR_BASE:-${FAKE_GH_DEFAULT_BRANCH:-main}}"
  head_s="${FAKE_PR_HEAD:-}"
  if [ -z "$head_s" ]; then
    head_s="$(git ls-remote origin "refs/pull/$pr_n/head" 2>/dev/null | awk '{print $1}')"
  fi
  python3 -I -c '
import json, sys
st, dr, bs, hd = sys.argv[1], sys.argv[2] == "true", sys.argv[3], sys.argv[4]
print(json.dumps({"state": st, "isDraft": dr, "baseRefName": bs, "headRefOid": hd}))
' "${FAKE_PR_STATE:-OPEN}" "${FAKE_PR_DRAFT:-false}" "$base_b" "$head_s"
  exit 0
fi
if [ "${1:-}" = "api" ]; then
  endpoint="${2:-}"
  shift 2
  state="" context="" desc=""
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -f)
        kv="$2"; shift 2
        case "$kv" in
          state=*) state="${kv#state=}" ;;
          context=*) context="${kv#context=}" ;;
          description=*) desc="${kv#description=}" ;;
        esac
        ;;
      *) shift ;;
    esac
  done
  python3 -I -c '
import json, sys
ep, st, ctx, desc, out = sys.argv[1:]
with open(out, "a", encoding="utf-8") as fh:
    fh.write(json.dumps({"endpoint": ep, "state": st, "context": ctx, "description": desc}) + "\n")
' "$endpoint" "$state" "$context" "$desc" "$FAKE_STATUS_LOG"
  printf '{"state":"%s"}\n' "$state"
  exit 0
fi
exit 1
SH
  chmod +x "$SANDBOX/bin/gh"
  export PATH="$SANDBOX/bin:$PATH"
}

init_remote_and_clone() {
  local def_branch="${1:-main}"
  REMOTE="$SANDBOX/remote.git"
  CLONE="$SANDBOX/clone"
  rm -rf "$REMOTE" "$CLONE"
  git init -q --bare -b "$def_branch" "$REMOTE"
  git clone -q "$REMOTE" "$CLONE"
  git -C "$CLONE" checkout -q -b "$def_branch"
  mkdir -p "$CLONE/.claude/skills/process-gate-local"
  cat > "$CLONE/.claude/skills/process-gate-local/local.config.sh" <<'EOF'
PROCESS_GATE_STATUS_POSTER="Zireael26"
PROCESS_GATE_STACK_PROFILE=n-a
PROCESS_GATE_TYPECHECK_CMD=:
PROCESS_GATE_LINT_CMD=:
PROCESS_GATE_TEST_CMD=:
EOF
  printf 'init\n' > "$CLONE/README.md"
  git -C "$CLONE" add -A
  git -C "$CLONE" commit -qm "chore: initial commit"
  git -C "$CLONE" push -q -u origin "$def_branch"
  git -C "$REMOTE" symbolic-ref HEAD "refs/heads/$def_branch"
  export FAKE_GH_DEFAULT_BRANCH="$def_branch"
}

make_stub_runall() {
  local rc="$1" overall="$2" scope="$3" sec="${4:-pass}" nonsec="${5:-pass}" bypass="${6:-pass}" secv
  # run-all's Security verdict line for the row's status.
  case "$sec" in
    pass) secv=MERGEABLE ;;
    warn) secv="NEEDS CHANGES" ;;
    n/a) secv="not run" ;;
    *) secv=BLOCKED ;;
  esac
  STUB_RUNALL="$SANDBOX/stub-run-all.sh"
  cat > "$STUB_RUNALL" <<EOF
#!/usr/bin/env bash
cat <<OUT
## process-gate verdict (mode=checks)

diff-base: stub

PR hygiene:        ➖ n/a
Secrets:           ${nonsec}
Bypass markers:    ${bypass}
Tests & coverage:  ${nonsec} — ${scope}
Docs discipline:   pass
Stack profile:     ➖ n/a
Security (diff):   ${sec}
Analyze:           ➖ n/a
Anti-slop:         ➖ n/a

Overall: ${overall}

Tests: ${scope}
Security: ${secv}
OUT
exit ${rc}
EOF
  chmod +x "$STUB_RUNALL"
  export TRELLIS_MERGE_CHECK_RUNALL="$STUB_RUNALL"
}

@test "default-branch.sh: fails closed without origin or on gh vs ls-remote mismatch, and syncs renamed default" {
  local no_origin="$SANDBOX/no-origin"
  git init -q "$no_origin"
  run bash -c ". '$DEFAULT_BRANCH_LIB' && pg_resolve_default_branch '$no_origin'"
  [ "$status" -eq 1 ]
  [[ "$output" == *"missing origin remote"* ]] || { echo "$output"; false; }

  init_remote_and_clone "feat/slice-1-contracts"
  local expected_tip
  expected_tip="$(git -C "$REMOTE" rev-parse "refs/heads/feat/slice-1-contracts")"

  # Mismatch between gh and origin HEAD fails closed.
  FAKE_GH_DEFAULT_BRANCH="main" run bash -c ". '$DEFAULT_BRANCH_LIB' && pg_resolve_default_branch '$CLONE'"
  [ "$status" -eq 1 ]
  [[ "$output" == *"mismatch between gh (main) and origin HEAD (feat/slice-1-contracts)"* ]] || { echo "$output"; false; }

  # Matching non-main default resolves and sets origin/HEAD.
  run bash -c ". '$DEFAULT_BRANCH_LIB' && pg_resolve_default_branch '$CLONE'"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$output" = "feat/slice-1-contracts	$expected_tip" ]
  [ "$(git -C "$CLONE" symbolic-ref refs/remotes/origin/HEAD)" = "refs/remotes/origin/feat/slice-1-contracts" ]

  # Rename default branch on remote: git fetch alone leaves origin/HEAD stale,
  # while pg_resolve_default_branch updates origin/HEAD to the renamed branch.
  git -C "$CLONE" checkout -q -b recovery/desktop-2026-09-08
  printf 'renamed\n' >> "$CLONE/README.md"
  git -C "$CLONE" commit -am "chore: move to renamed default"
  local renamed_tip
  renamed_tip="$(git -C "$CLONE" rev-parse HEAD)"
  git -C "$CLONE" push -q origin recovery/desktop-2026-09-08
  git -C "$REMOTE" symbolic-ref HEAD refs/heads/recovery/desktop-2026-09-08
  # Delete local remote-tracking ref to prove helper fetches it before remote set-head -a.
  git -C "$CLONE" update-ref -d refs/remotes/origin/recovery/desktop-2026-09-08
  [ "$(git -C "$CLONE" symbolic-ref refs/remotes/origin/HEAD)" = "refs/remotes/origin/feat/slice-1-contracts" ]

  FAKE_GH_DEFAULT_BRANCH="recovery/desktop-2026-09-08" run bash -c ". '$DEFAULT_BRANCH_LIB' && pg_resolve_default_branch '$CLONE'"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$output" = "recovery/desktop-2026-09-08	$renamed_tip" ]
  [ "$(git -C "$CLONE" symbolic-ref refs/remotes/origin/HEAD)" = "refs/remotes/origin/recovery/desktop-2026-09-08" ]
}

@test "merge-check.sh: non-main default branch, clean worktree, exact 40-char base SHA in both green statuses and receipt" {
  init_remote_and_clone "feat/slice-1-contracts"
  local base_tip pr_head
  base_tip="$(git -C "$REMOTE" rev-parse "refs/heads/feat/slice-1-contracts")"

  git -C "$CLONE" checkout -q -b feat/my-pr
  printf 'work\n' >> "$CLONE/README.md"
  git -C "$CLONE" commit -am "feat: add work"
  pr_head="$(git -C "$CLONE" rev-parse HEAD)"
  git -C "$CLONE" push -q origin "HEAD:refs/pull/42/head"

  # Dirty the working checkout to verify merge-check runs in a clean detached worktree.
  printf 'uncommitted-dirty\n' > "$CLONE/dirty.txt"
  make_stub_runall 0 "CHECKS" "full" "pass" "pass"

  run "$MERGE_CHECK" --no-slot --repo "$CLONE" --pr 42 --head "$pr_head" --receipt-dir "$SANDBOX/state"
  [ "$status" -eq 0 ] || { echo "$output"; false; }

  # Verify two statuses posted on exact head with full 40-char base_tip.
  run python3 -I -c '
import json, sys
log, head, base = sys.argv[1:]
rows = [json.loads(line) for line in open(log, encoding="utf-8")]
assert len(rows) == 2, rows
by_ctx = {r["context"]: r for r in rows}
for ctx in ("trellis/merge-check", "trellis/security"):
    r = by_ctx[ctx]
    assert r["endpoint"] == f"repos/acme/widget/statuses/{head}", r
    assert r["state"] == "success", r
    assert base in r["description"] and len(base) == 40, r
' "$FAKE_STATUS_LOG" "$pr_head" "$base_tip"
  [ "$status" -eq 0 ] || { echo "$output"; false; }

  # Receipt exists and worktree was cleaned up.
  [ -f "$SANDBOX/state/receipts/pr-42-${pr_head}.json" ]
  [ -z "$(ls -A "$SANDBOX/state/worktrees")" ]
}

@test "merge-check.sh: refuses mismatched --head, behind-default branch, failed setup, non-full Tests scope, and security-red (SC-8)" {
  init_remote_and_clone "main"
  local base_tip pr_head other_sha
  base_tip="$(git -C "$REMOTE" rev-parse "refs/heads/main")"

  git -C "$CLONE" checkout -q -b feat/pr-one
  printf 'pr1\n' >> "$CLONE/README.md"
  git -C "$CLONE" commit -am "feat: pr one"
  pr_head="$(git -C "$CLONE" rev-parse HEAD)"
  git -C "$CLONE" push -q origin "HEAD:refs/pull/7/head"

  # 1. Mismatched requested SHA refuses before posting statuses.
  other_sha="1111111111111111111111111111111111111111"
  make_stub_runall 0 "CHECKS" "full" "pass" "pass"
  FAKE_PR_HEAD="$other_sha" run "$MERGE_CHECK" --no-slot --repo "$CLONE" --pr 7 --head "$other_sha" --receipt-dir "$SANDBOX/state"
  [ "$status" -eq 1 ]
  [[ "$output" == *"does not match requested --head"* ]] || { echo "$output"; false; }
  [ ! -s "$FAKE_STATUS_LOG" ]

  # 2. Failed dependency setup (PROCESS_GATE_SETUP_CMD from base, run with HUSKY=0) posts failure on both contexts.
  cat > "$SANDBOX/setup-fail.sh" <<'SH'
#!/usr/bin/env bash
[ "${HUSKY:-}" = "0" ] || exit 99
exit 9
SH
  chmod +x "$SANDBOX/setup-fail.sh"
  cat > "$SANDBOX/setup-pass.sh" <<'SH'
#!/usr/bin/env bash
[ "${HUSKY:-}" = "0" ] || exit 99
exit 0
SH
  chmod +x "$SANDBOX/setup-pass.sh"

  git -C "$CLONE" checkout -q main
  cat >> "$CLONE/.claude/skills/process-gate-local/local.config.sh" <<EOF
PROCESS_GATE_SETUP_CMD="bash $SANDBOX/setup-fail.sh"
EOF
  git -C "$CLONE" commit -am "chore: add failing setup cmd"
  git -C "$CLONE" push -q origin main
  local setup_base
  setup_base="$(git -C "$REMOTE" rev-parse refs/heads/main)"

  # PR 7 is now behind main! Test behind-default refusal first (before updating PR 7).
  : > "$FAKE_STATUS_LOG"
  run "$MERGE_CHECK" --no-slot --repo "$CLONE" --pr 7 --head "$pr_head" --receipt-dir "$SANDBOX/state"
  [ "$status" -eq 1 ]
  run python3 -I -c '
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8")]
assert len(rows) == 2, rows
for r in rows:
    assert r["state"] == "failure", r
    assert r["description"] == f"behind main {sys.argv[2]}", r
' "$FAKE_STATUS_LOG" "$setup_base"
  [ "$status" -eq 0 ] || { echo "$output"; false; }

  # Rebase/merge main into PR 7 so it contains setup_base, and test failed setup.
  git -C "$CLONE" checkout -q feat/pr-one
  git -C "$CLONE" merge -q --no-edit main
  pr_head="$(git -C "$CLONE" rev-parse HEAD)"
  git -C "$CLONE" push -q -f origin "HEAD:refs/pull/7/head"

  : > "$FAKE_STATUS_LOG"
  run "$MERGE_CHECK" --no-slot --repo "$CLONE" --pr 7 --head "$pr_head" --receipt-dir "$SANDBOX/state"
  [ "$status" -eq 1 ]
  run python3 -I -c '
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8")]
assert len(rows) == 2, rows
for r in rows:
    assert r["state"] == "failure", r
    assert "could not run: setup" in r["description"] and sys.argv[2] in r["description"], r
' "$FAKE_STATUS_LOG" "$setup_base"
  [ "$status" -eq 0 ] || { echo "$output"; false; }

  # Fix setup on main, advance PR 7, then test non-full Tests scopes (partial, reused, not run).
  git -C "$CLONE" checkout -q main
  cat > "$CLONE/.claude/skills/process-gate-local/local.config.sh" <<EOF
PROCESS_GATE_STATUS_POSTER="Zireael26"
PROCESS_GATE_STACK_PROFILE=n-a
PROCESS_GATE_SETUP_CMD="bash $SANDBOX/setup-pass.sh"
PROCESS_GATE_TYPECHECK_CMD=:
PROCESS_GATE_LINT_CMD=:
PROCESS_GATE_TEST_CMD=:
EOF
  git -C "$CLONE" commit -am "chore: passing setup"
  git -C "$CLONE" push -q origin main
  base_tip="$(git -C "$REMOTE" rev-parse refs/heads/main)"
  git -C "$CLONE" checkout -q feat/pr-one
  git -C "$CLONE" merge -q --no-edit main
  pr_head="$(git -C "$CLONE" rev-parse HEAD)"
  git -C "$CLONE" push -q -f origin "HEAD:refs/pull/7/head"

  for bad_scope in "partial" "unknown" "reused: configured command" "not run" "narrowed: 1 selected" "affected (fast-push)" "deferred (push-cap)"; do
    : > "$FAKE_STATUS_LOG"
    make_stub_runall 0 "CHECKS" "$bad_scope" "pass" "pass"
    run "$MERGE_CHECK" --no-slot --repo "$CLONE" --pr 7 --head "$pr_head" --receipt-dir "$SANDBOX/state"
    [ "$status" -eq 1 ]
    run python3 -I -c '
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8")]
assert len(rows) == 2 and all(r["state"] == "failure" for r in rows), rows
' "$FAKE_STATUS_LOG"
    [ "$status" -eq 0 ] || { echo "scope $bad_scope did not fail both contexts: $output"; false; }
  done

  # SC-8 & §6.15 step 3 (M-A): a context gets success ONLY when run-all.sh exits 0
  # with Overall: CHECKS and Tests: full. Tests green + Security red (exit 1) or
  # Security warn (exit 2) posts failure on BOTH contexts, with security's own
  # reason on trellis/security.
  : > "$FAKE_STATUS_LOG"
  make_stub_runall 1 "CHECKS (BLOCKED)" "full" "fail" "pass"
  run "$MERGE_CHECK" --no-slot --repo "$CLONE" --pr 7 --head "$pr_head" --receipt-dir "$SANDBOX/state"
  [ "$status" -eq 1 ]
  run python3 -I -c '
import json, sys
rows = {r["context"]: r for r in (json.loads(line) for line in open(sys.argv[1], encoding="utf-8"))}
assert rows["trellis/merge-check"]["state"] == "failure", rows
assert rows["trellis/security"]["state"] == "failure", rows
assert "security BLOCKED" in rows["trellis/security"]["description"], rows
' "$FAKE_STATUS_LOG"
  [ "$status" -eq 0 ] || { echo "$output"; false; }

  # MC1 & MC2 regressions: Bypass markers fail (whose label contains "pass") is
  # never misparsed as a pass, even if run-all were forged to exit 0; and rc=2
  # (Security warn / NEEDS CHANGES) posts failure on both contexts.
  : > "$FAKE_STATUS_LOG"
  make_stub_runall 0 "CHECKS" "full" "pass" "pass" "❌ fail"
  run "$MERGE_CHECK" --no-slot --repo "$CLONE" --pr 7 --head "$pr_head" --receipt-dir "$SANDBOX/state"
  [ "$status" -eq 1 ]
  run python3 -I -c '
import json, sys
rows = {r["context"]: r for r in (json.loads(line) for line in open(sys.argv[1], encoding="utf-8"))}
assert rows["trellis/merge-check"]["state"] == "failure", rows
assert rows["trellis/security"]["state"] == "failure", rows
' "$FAKE_STATUS_LOG"
  [ "$status" -eq 0 ] || { echo "$output"; false; }

  : > "$FAKE_STATUS_LOG"
  make_stub_runall 2 "CHECKS (NEEDS CHANGES)" "full" "warn" "pass" "✅ pass"
  run "$MERGE_CHECK" --no-slot --repo "$CLONE" --pr 7 --head "$pr_head" --receipt-dir "$SANDBOX/state"
  [ "$status" -eq 1 ]
  run python3 -I -c '
import json, sys
rows = {r["context"]: r for r in (json.loads(line) for line in open(sys.argv[1], encoding="utf-8"))}
assert rows["trellis/merge-check"]["state"] == "failure", rows
assert rows["trellis/security"]["state"] == "failure", rows
' "$FAKE_STATUS_LOG"
  [ "$status" -eq 0 ] || { echo "$output"; false; }

  # Security n/a (even with exit 0 and Tests: full) is not Security: MERGEABLE -> fails closed!
  : > "$FAKE_STATUS_LOG"
  make_stub_runall 0 "CHECKS" "full" "n/a" "pass"
  run "$MERGE_CHECK" --no-slot --repo "$CLONE" --pr 7 --head "$pr_head" --receipt-dir "$SANDBOX/state"
  [ "$status" -eq 1 ]
  run python3 -I -c '
import json, sys
rows = {r["context"]: r for r in (json.loads(line) for line in open(sys.argv[1], encoding="utf-8"))}
assert rows["trellis/security"]["state"] == "failure", rows
' "$FAKE_STATUS_LOG"
  [ "$status" -eq 0 ] || { echo "$output"; false; }

  # M-B (MC3): Hung dependency setup is killed by PROCESS_GATE_SETUP_TIMEOUT and posts setup timeout failure!
  git -C "$CLONE" checkout -q main
  cat > "$CLONE/.claude/skills/process-gate-local/local.config.sh" <<'EOF'
PROCESS_GATE_STATUS_POSTER="Zireael26"
PROCESS_GATE_STACK_PROFILE=n-a
PROCESS_GATE_SETUP_TIMEOUT=1
PROCESS_GATE_SETUP_CMD="sleep 30"
PROCESS_GATE_TYPECHECK_CMD=:
PROCESS_GATE_LINT_CMD=:
PROCESS_GATE_TEST_CMD=:
EOF
  git -C "$CLONE" commit -am "chore: hung setup"
  git -C "$CLONE" push -q origin main
  base_tip="$(git -C "$REMOTE" rev-parse refs/heads/main)"
  git -C "$CLONE" checkout -q feat/pr-one
  git -C "$CLONE" merge -q --no-edit main
  pr_head="$(git -C "$CLONE" rev-parse HEAD)"
  git -C "$CLONE" push -q -f origin "HEAD:refs/pull/7/head"

  : > "$FAKE_STATUS_LOG"
  local t0=$SECONDS el
  run "$MERGE_CHECK" --no-slot --repo "$CLONE" --pr 7 --head "$pr_head" --receipt-dir "$SANDBOX/state"
  el=$((SECONDS - t0))
  [ "$status" -eq 1 ]
  [ "$el" -le 12 ] || { echo "setup hung for ${el}s"; false; }
  run python3 -I -c '
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8")]
assert len(rows) == 2, rows
for r in rows:
    assert r["state"] == "failure", r
    assert f"could not run: setup timeout (base {sys.argv[2]})" == r["description"], r
' "$FAKE_STATUS_LOG" "$base_tip"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "merge-check.sh (L-B): SIGTERM exits 143 immediately without posting statuses and prunes git worktree metadata" {
  init_remote_and_clone "main"
  git -C "$CLONE" checkout -q -b feat/pr-term
  printf 'term\n' > "$CLONE/term.txt"
  git -C "$CLONE" add term.txt
  git -C "$CLONE" commit -qm "feat: term test"
  local pr_head
  pr_head="$(git -C "$CLONE" rev-parse HEAD)"
  git -C "$CLONE" push -q origin "HEAD:refs/pull/88/head"

  # Stub run-all sends SIGTERM to its parent (merge-check.sh) and sleeps briefly:
  # under `trap cleanup_wt EXIT INT TERM` (the pre-fix bug), merge-check ran
  # cleanup_wt on TERM and continued to post "no checks verdict" statuses!
  local stub="$SANDBOX/term-runall.sh"
  cat > "$stub" <<'SH'
#!/usr/bin/env bash
kill -TERM "$TRELLIS_TEST_MC_PID"
sleep 5
exit 0
SH
  chmod +x "$stub"
  export TRELLIS_MERGE_CHECK_RUNALL="$stub"

  : > "$FAKE_STATUS_LOG"
  run bash -c 'exec env TRELLIS_TEST_MC_PID=$$ "$@"' _ "$MERGE_CHECK" --no-slot --repo "$CLONE" --pr 88 --head "$pr_head" --receipt-dir "$SANDBOX/state"
  [ "$status" -eq 143 ] || { echo "expected 143, got $status: $output"; false; }
  [ ! -s "$FAKE_STATUS_LOG" ]
  [ -z "$(ls -A "$SANDBOX/state/worktrees")" ]
  [ "$(git -C "$CLONE" worktree list --porcelain | grep -c '^worktree ')" -eq 1 ]
}

@test "merge-check.sh (L-C): >140-character status reason truncates the reason prefix while preserving the full 40-char base SHA" {
  init_remote_and_clone "main"
  local base_tip pr_head long_scope
  base_tip="$(git -C "$REMOTE" rev-parse refs/heads/main)"
  git -C "$CLONE" checkout -q -b feat/pr-long
  printf 'long\n' > "$CLONE/long.txt"
  git -C "$CLONE" add long.txt
  git -C "$CLONE" commit -qm "feat: long desc"
  pr_head="$(git -C "$CLONE" rev-parse HEAD)"
  git -C "$CLONE" push -q origin "HEAD:refs/pull/91/head"

  long_scope="$(python3 -I -c 'print("narrowed (" + "x" * 130 + ")")')"
  make_stub_runall 0 "CHECKS" "$long_scope" "pass" "pass"
  : > "$FAKE_STATUS_LOG"
  run "$MERGE_CHECK" --no-slot --repo "$CLONE" --pr 91 --head "$pr_head" --receipt-dir "$SANDBOX/state"
  [ "$status" -eq 1 ]
  run python3 -I -c '
import json, sys
log, base = sys.argv[1], sys.argv[2]
rows = [json.loads(line) for line in open(log, encoding="utf-8")]
assert len(rows) == 2, rows
for r in rows:
    desc = r["description"]
    assert len(desc) <= 140, (len(desc), desc)
    assert desc.endswith(f" (base {base})"), desc
' "$FAKE_STATUS_LOG" "$base_tip"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "merge-check.sh (L-D): refuses closed, draft, wrong-base, or stale-headRefOid PRs without posting statuses" {
  init_remote_and_clone "feat/slice-1-contracts"
  git -C "$CLONE" checkout -q -b feat/pr-state
  printf 'state\n' > "$CLONE/state.txt"
  git -C "$CLONE" add state.txt
  git -C "$CLONE" commit -qm "feat: pr state"
  local pr_head
  pr_head="$(git -C "$CLONE" rev-parse HEAD)"
  git -C "$CLONE" push -q origin "HEAD:refs/pull/95/head"
  make_stub_runall 0 "CHECKS" "full" "pass" "pass"

  : > "$FAKE_STATUS_LOG"
  FAKE_PR_STATE="CLOSED" run "$MERGE_CHECK" --no-slot --repo "$CLONE" --pr 95 --head "$pr_head" --receipt-dir "$SANDBOX/state"
  [ "$status" -eq 1 ]
  [[ "$output" == *"PR state is 'CLOSED', expected OPEN"* ]] || { echo "$output"; false; }
  [ ! -s "$FAKE_STATUS_LOG" ]

  FAKE_PR_DRAFT="true" run "$MERGE_CHECK" --no-slot --repo "$CLONE" --pr 95 --head "$pr_head" --receipt-dir "$SANDBOX/state"
  [ "$status" -eq 1 ]
  [[ "$output" == *"PR is a draft"* ]] || { echo "$output"; false; }
  [ ! -s "$FAKE_STATUS_LOG" ]

  FAKE_PR_BASE="feat/parent-stack" run "$MERGE_CHECK" --no-slot --repo "$CLONE" --pr 95 --head "$pr_head" --receipt-dir "$SANDBOX/state"
  [ "$status" -eq 1 ]
  [[ "$output" == *"PR baseRefName is 'feat/parent-stack', expected default branch 'feat/slice-1-contracts'"* ]] || { echo "$output"; false; }
  [ ! -s "$FAKE_STATUS_LOG" ]

  FAKE_PR_HEAD="2222222222222222222222222222222222222222" run "$MERGE_CHECK" --no-slot --repo "$CLONE" --pr 95 --head "$pr_head" --receipt-dir "$SANDBOX/state"
  [ "$status" -eq 1 ]
  [[ "$output" == *"PR headRefOid is"* ]] || { echo "$output"; false; }
  [ ! -s "$FAKE_STATUS_LOG" ]
}

@test "merge-check.sh (I-4): parses real run-all.sh --mode=checks output end-to-end without TRELLIS_MERGE_CHECK_RUNALL" {
  init_remote_and_clone "main"
  unset TRELLIS_MERGE_CHECK_RUNALL

  # Provide lightweight scanner shims on PATH so real security-gate/run-diff.sh executes cleanly.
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
python3 -I -c '
import json, sys
print(json.dumps({"results": [], "errors": [], "paths": {"scanned": sys.argv[1:]}}))
' ${scanned[@]+"${scanned[@]}"}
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

  # Seed base requirements for real run-all.sh (gotchas.md, CHANGELOG.md, complete v2 security baseline; no .trellis.json so an unattached worktree does not emit an attachment warning).
  git -C "$CLONE" checkout -q main
  mkdir -p "$CLONE/audits" "$CLONE/.claude/skills/security-gate-local"
  printf '# Gotchas\n' > "$CLONE/gotchas.md"
  printf '# Changelog\n\n## [Unreleased]\n' > "$CLONE/CHANGELOG.md"
  printf 'SECURITY_GATE_PROJECT_NAME="widget"\nSECURITY_GATE_STACK_PROFILE="web-next"\nSECURITY_GATE_SHELLCHECK=0\n' \
    > "$CLONE/.claude/skills/security-gate-local/local.config.sh"
  printf '%s\n' '{"schema":"security-gate.baseline.v2","profile":"web-next","complete":true,"engines":{"semgrep":{"status":"ok","exit":0},"osv-scanner":{"status":"ok","exit":0},"gitleaks":{"status":"ok","exit":0}},"findings":[],"historical_findings":[]}' \
    > "$CLONE/audits/2026-01-01-baseline-widget.json"
  cat > "$CLONE/.claude/skills/process-gate-local/local.config.sh" <<'EOF'
PROCESS_GATE_STATUS_POSTER="Zireael26"
PROCESS_GATE_STACK_PROFILE=n-a
PROCESS_GATE_TYPECHECK_CMD=true
PROCESS_GATE_LINT_CMD=true
PROCESS_GATE_TEST_CMD=true
EOF
  git -C "$CLONE" add -A
  git -C "$CLONE" commit -qm "chore: seed real gate base"
  git -C "$CLONE" push -q origin main
  local base_tip pr_head
  base_tip="$(git -C "$REMOTE" rev-parse refs/heads/main)"

  git -C "$CLONE" checkout -q -b feat/real-checks
  printf 'export const answer = 42;\n' > "$CLONE/index.js"
  printf '\n- Added answer\n' >> "$CLONE/CHANGELOG.md"
  git -C "$CLONE" add -A
  git -C "$CLONE" commit -qm "feat: add answer"
  pr_head="$(git -C "$CLONE" rev-parse HEAD)"
  git -C "$CLONE" push -q origin "HEAD:refs/pull/101/head"

  : > "$FAKE_STATUS_LOG"
  TRELLIS_HOME="$SANDBOX/no-trellis-home" PROCESS_GATE_HEAVY_LAUNCHER="$SANDBOX/no-launcher" \
    run "$MERGE_CHECK" --no-slot --repo "$CLONE" --pr 101 --head "$pr_head" --receipt-dir "$SANDBOX/state"
  [ "$status" -eq 0 ] || {
    echo "merge-check output: $output"
    cat "$SANDBOX/state/logs/"* 2>/dev/null || true
    false
  }
  run python3 -I -c '
import json, sys
log, head, base = sys.argv[1:]
rows = {r["context"]: r for r in (json.loads(line) for line in open(log, encoding="utf-8"))}
assert rows["trellis/merge-check"]["state"] == "success", rows
assert rows["trellis/security"]["state"] == "success", rows
assert base in rows["trellis/merge-check"]["description"], rows
assert base in rows["trellis/security"]["description"], rows
' "$FAKE_STATUS_LOG" "$pr_head" "$base_tip"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "merge-check.sh (I-10): bounds its own gh calls with TRELLIS_MERGE_CHECK_GH_TIMEOUT on direct invocation" {
  init_remote_and_clone "main"
  git -C "$CLONE" checkout -q -b feat/gh-timeout
  printf 'gh\n' > "$CLONE/gh.txt"
  git -C "$CLONE" add gh.txt
  git -C "$CLONE" commit -qm "feat: gh timeout"
  local pr_head t0 el
  pr_head="$(git -C "$CLONE" rev-parse HEAD)"
  git -C "$CLONE" push -q origin "HEAD:refs/pull/105/head"

  t0=$SECONDS
  FAKE_GH_HANG_SECONDS=30 TRELLIS_MERGE_CHECK_GH_TIMEOUT=1 \
    run "$MERGE_CHECK" --no-slot --repo "$CLONE" --pr 105 --head "$pr_head" --receipt-dir "$SANDBOX/state"
  el=$((SECONDS - t0))
  [ "$status" -eq 1 ]
  [ "$el" -le 12 ] || { echo "gh call hung for ${el}s"; false; }
  [[ "$output" == *"gh pr view failed for PR #105"* ]] || { echo "$output"; false; }
}

@test "merge-check.sh (N-2): kill_active_child re-checks job pgid before KILL so reused PIDs outside the job session are never killed" {
  perl -MPOSIX -e 'POSIX::setsid(); $SIG{TERM} = "IGNORE"; sleep 60;' &
  local bystander_pid=$!
  sleep 0.2
  kill -0 "$bystander_pid" 2>/dev/null || { echo "bystander did not start"; false; }
  local bystander_pgid
  bystander_pgid="$(ps -o pgid= -p "$bystander_pid" | tr -d ' ')"

  # ps shim honors both 2-column (pid=,ppid=) and 3-column (pid=,ppid=,pgid=) calls:
  # Call 1 (initial tree snapshot): reports fake job root 999991 (ppid 1, pgid 999991)
  #   and child $bystander_pid (ppid 999991, pgid 999991). TERM is sent, which
  #   $bystander_pid ignores.
  # Call 2 (pre-KILL re-snapshot): reports $bystander_pid with its REAL unrelated
  #   ppid 1 and pgid ($bystander_pgid != 999991), simulating PID wraparound.
  # Pre-fix code never ran a second ps and blindly sent SIGKILL to $bystander_pid!
  local ps_shim_dir="$SANDBOX/ps-shim"
  local ps_count_file="$SANDBOX/ps-count"
  mkdir -p "$ps_shim_dir"
  printf '0\n' > "$ps_count_file"
  cat > "$ps_shim_dir/ps" <<EOF
#!/usr/bin/env bash
n=\$(cat '$ps_count_file')
n=\$((n + 1))
printf '%s\n' "\$n" > '$ps_count_file'
want_pgid=0
[[ "\$*" == *pgid* ]] && want_pgid=1
if [ "\$n" -eq 1 ]; then
  if [ "\$want_pgid" -eq 1 ]; then
    printf '999991 1 999991\n%s 999991 999991\n' '$bystander_pid'
  else
    printf '999991 1\n%s 999991\n' '$bystander_pid'
  fi
else
  if [ "\$want_pgid" -eq 1 ]; then
    printf '%s 1 %s\n' '$bystander_pid' '$bystander_pgid'
  else
    printf '%s 1\n' '$bystander_pid'
  fi
fi
EOF
  chmod +x "$ps_shim_dir/ps"

  local fn_body
  fn_body="$(awk '/^kill_active_child\(\) \{/,/^\}/' "$MERGE_CHECK")"
  PATH="$ps_shim_dir:$PATH" bash -c "$fn_body; active_child_pid=999991; kill_active_child"

  # Bystander MUST still be alive (SIGKILL was NOT sent to the wrapped-around PID)!
  if ! kill -0 "$bystander_pid" 2>/dev/null; then
    echo "reused bystander PID $bystander_pid was SIGKILLed!"
    false
  fi
  kill -9 "$bystander_pid" 2>/dev/null || true
  wait "$bystander_pid" 2>/dev/null || true
}

@test "merge-check.sh (Option A / I-8): refuses to post statuses when PROCESS_GATE_SPLIT=1 lacks PROCESS_GATE_STATUS_POSTER at default tip" {
  init_remote_and_clone "main"
  git -C "$CLONE" checkout -q main
  cat > "$CLONE/.claude/skills/process-gate-local/local.config.sh" <<'EOF'
PROCESS_GATE_SPLIT=1
PROCESS_GATE_STACK_PROFILE=n-a
PROCESS_GATE_TYPECHECK_CMD=:
PROCESS_GATE_LINT_CMD=:
PROCESS_GATE_TEST_CMD=:
EOF
  git -C "$CLONE" commit -am "chore: split=1 without poster"
  git -C "$CLONE" push -q origin main

  git -C "$CLONE" checkout -q -b feat/mc-noposter
  printf 'x\n' > "$CLONE/x.txt"
  git -C "$CLONE" add x.txt
  git -C "$CLONE" commit -qm "feat: mc no poster"
  local pr_head
  pr_head="$(git -C "$CLONE" rev-parse HEAD)"
  git -C "$CLONE" push -q origin "HEAD:refs/pull/109/head"
  make_stub_runall 0 "CHECKS" "full" "pass" "pass"

  : > "$FAKE_STATUS_LOG"
  run "$MERGE_CHECK" --no-slot --repo "$CLONE" --pr 109 --head "$pr_head" --receipt-dir "$SANDBOX/state"
  [ "$status" -eq 1 ]
  [[ "$output" == *"PROCESS_GATE_STATUS_POSTER must be declared"* ]] || { echo "$output"; false; }
  [ ! -s "$FAKE_STATUS_LOG" ]

  # Once PROCESS_GATE_STATUS_POSTER is declared on the default tip, merge-check runs and posts both green statuses!
  git -C "$CLONE" checkout -q main
  printf 'PROCESS_GATE_STATUS_POSTER="Zireael26"\n' >> "$CLONE/.claude/skills/process-gate-local/local.config.sh"
  git -C "$CLONE" commit -am "chore: declare poster"
  git -C "$CLONE" push -q origin main
  git -C "$CLONE" checkout -q feat/mc-noposter
  git -C "$CLONE" merge -q --no-edit main
  pr_head="$(git -C "$CLONE" rev-parse HEAD)"
  git -C "$CLONE" push -q -f origin "HEAD:refs/pull/109/head"

  run "$MERGE_CHECK" --no-slot --repo "$CLONE" --pr 109 --head "$pr_head" --receipt-dir "$SANDBOX/state"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(wc -l < "$FAKE_STATUS_LOG" | tr -d ' ')" -eq 2 ]
}

@test "merge-check.sh: notice rows with Overall: CHECKS and Findings stay green and post success" {
  init_remote_and_clone main
  git -C "$CLONE" checkout -q -b feat/notice-green
  printf 'x\n' > "$CLONE/x.txt"
  git -C "$CLONE" add x.txt
  git -C "$CLONE" commit -qm "feat: notice green"
  local pr_head
  pr_head="$(git -C "$CLONE" rev-parse HEAD)"
  git -C "$CLONE" push -q origin "HEAD:refs/pull/110/head"

  STUB_RUNALL="$SANDBOX/stub-run-all-notice.sh"
  cat > "$STUB_RUNALL" <<'EOF'
#!/usr/bin/env bash
cat <<'OUT'
## process-gate verdict (mode=checks)

diff-base: stub

PR hygiene:        ➖ n/a
Secrets:           ✅ pass
Bypass markers:    ✅ pass
Tests & coverage:  ✅ pass — full
Docs discipline:   ℹ️  notice
Stack profile:     ➖ n/a
Security (diff):   ✅ pass
Anti-slop:         ℹ️  notice

Overall: CHECKS

Tests: full

Security: MERGEABLE

## Findings

### Docs discipline
notice Docs discipline (range=stub)
  ADR: trigger path touched: package.json (reviewer: is an ADR warranted?)

### Anti-slop
notice Anti-slop (range=stub, posture=advisory)
  src/x.ts:1 — ts-as-any
OUT
exit 0
EOF
  chmod +x "$STUB_RUNALL"
  export TRELLIS_MERGE_CHECK_RUNALL="$STUB_RUNALL"

  : > "$FAKE_STATUS_LOG"
  run "$MERGE_CHECK" --no-slot --repo "$CLONE" --pr 110 --head "$pr_head" --receipt-dir "$SANDBOX/state"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run python3 -I -c '
import json, sys
rows = {r["context"]: r for r in (json.loads(line) for line in open(sys.argv[1], encoding="utf-8"))}
assert rows["trellis/merge-check"]["state"] == "success", rows
assert rows["trellis/security"]["state"] == "success", rows
' "$FAKE_STATUS_LOG"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}
