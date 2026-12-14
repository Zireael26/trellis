#!/usr/bin/env bats
# revert-rate.py fixtures (spec 087 T3): a standard git revert, a
# GitHub-style Revert "<title>" PR-title revert (title in the merge body),
# a same-PR revert that must not count, and a repo with no reverts. Each
# positive fixture asserts the exact reverted merge identities, so
# crediting the wrong merge, counting same-PR reverts, or missing the
# merge-body title path all fail.

REPO_ROOT="$(CDPATH='' cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
SCRIPT="$REPO_ROOT/scripts/revert-rate.py"

setup() {
  SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/revert-rate.XXXXXX")"
  SANDBOX="$(CDPATH='' cd "$SANDBOX" && pwd -P)"
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid
  export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
  export EDITOR=true GIT_EDITOR=true
  REPO="$SANDBOX/repo"
  mkdir -p "$REPO"
  git -C "$REPO" init -q -b main
}

teardown() {
  if [ -n "${SANDBOX:-}" ] && [ -d "$SANDBOX" ]; then rm -rf "$SANDBOX"; fi
}

at() { printf '%sT12:00:00Z' "$1"; }

commit_file() { # date message filename
  printf '%s\n' "$3" >> "$REPO/$3"
  git -C "$REPO" add "$3"
  GIT_AUTHOR_DATE="$(at "$1")" GIT_COMMITTER_DATE="$(at "$1")" git -C "$REPO" commit -q -m "$2"
}

feature_merge() { # date branch message filename
  git -C "$REPO" checkout -q -b "$2"
  commit_file "$1" "$3" "$4"
  git -C "$REPO" checkout -q main
  GIT_AUTHOR_DATE="$(at "$1")" GIT_COMMITTER_DATE="$(at "$1")" \
    git -C "$REPO" merge -q --no-ff "$2" -m "Merge branch '$2'"
}

@test "revert-rate counts a standard revert and a Revert-title revert" {
  commit_file 2026-11-01 "feat: base" a.txt
  feature_merge 2026-11-03 feat-a "feat: a change" a.txt
  merge_a="$(git -C "$REPO" rev-parse HEAD)"
  feature_merge 2026-11-10 feat-b "feat: b change" b.txt
  feature_merge 2026-11-17 feat-c "feat: c change" c.txt
  merge_c="$(git -C "$REPO" rev-parse HEAD)"
  export MERGE_A="$merge_a" MERGE_C="$merge_c"
  # GitHub revert-PR style: the revert branch commit does not quote the
  # original, and carries no This-reverts body. Only the PR title does:
  # the first body line of the Merge pull request commit.
  git -C "$REPO" checkout -q -b revert-c
  GIT_AUTHOR_DATE="$(at 2026-11-20)" GIT_COMMITTER_DATE="$(at 2026-11-20)" \
    git -C "$REPO" commit -q --allow-empty -m 'undo the c change'
  git -C "$REPO" checkout -q main
  GIT_AUTHOR_DATE="$(at 2026-11-20)" GIT_COMMITTER_DATE="$(at 2026-11-20)" \
    git -C "$REPO" merge -q --no-ff revert-c \
      -m "Merge pull request #999 from Zireael26/revert-c" \
      -m 'Revert "feat: c change"'
  merge_revert_c="$(git -C "$REPO" rev-parse HEAD)"
  export MERGE_REVERT_C="$merge_revert_c"
  # Standard revert of the feat-a merge commit.
  GIT_AUTHOR_DATE="$(at 2026-11-22)" GIT_COMMITTER_DATE="$(at 2026-11-22)" \
    git -C "$REPO" revert -m 1 --no-edit "$merge_a" >/dev/null
  feature_merge 2026-11-24 feat-d "feat: d change" d.txt

  run python3 "$SCRIPT" --repo "$REPO" --weeks 5 --until 2026-12-01T00:00:00Z --format json
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run python3 -c '
import json, os, sys
d = json.load(sys.stdin)
assert d["branch"] == "main", d
assert d["merged_prs"] == 5, d
assert d["reverted_prs"] == 2, d
assert abs(d["revert_rate"] - 0.4) < 1e-9, d
# Identities, not just counts: the feat-a and feat-c merges, never the
# revert merge itself. Crediting the wrong merge fails here.
assert set(d["reverted_merge_shas"]) == {os.environ["MERGE_A"], os.environ["MERGE_C"]}, d
assert os.environ["MERGE_REVERT_C"] not in d["reverted_merge_shas"], d
assert sum(w["merged"] for w in d["per_week"]) == 5, d
assert sum(w["reverted"] for w in d["per_week"]) == 2, d
assert all(w["rate"] is None or 0.0 <= w["rate"] <= 1.0 for w in d["per_week"]), d
print("ok")
' <<<"$output"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" != *"Traceback"* ]] || false
}

@test "revert-rate ignores a revert contained in the same PR merge but counts a later revert" {
  commit_file 2026-11-01 "feat: base" a.txt
  # feat-x carries commit X and its revert on the same branch, merged once.
  # That PR was never reverted after merge, so it must not count.
  git -C "$REPO" checkout -q -b feat-x
  commit_file 2026-11-03 "feat: x change" x.txt
  commit_x="$(git -C "$REPO" rev-parse HEAD)"
  GIT_AUTHOR_DATE="$(at 2026-11-04)" GIT_COMMITTER_DATE="$(at 2026-11-04)" \
    git -C "$REPO" revert --no-edit "$commit_x" >/dev/null
  git -C "$REPO" checkout -q main
  GIT_AUTHOR_DATE="$(at 2026-11-05)" GIT_COMMITTER_DATE="$(at 2026-11-05)" \
    git -C "$REPO" merge -q --no-ff feat-x -m "Merge branch 'feat-x'"
  merge_x="$(git -C "$REPO" rev-parse HEAD)"
  # feat-y is reverted after it merged, by a direct revert on main.
  feature_merge 2026-11-10 feat-y "feat: y change" y.txt
  merge_y="$(git -C "$REPO" rev-parse HEAD)"
  export MERGE_X="$merge_x" MERGE_Y="$merge_y"
  GIT_AUTHOR_DATE="$(at 2026-11-12)" GIT_COMMITTER_DATE="$(at 2026-11-12)" \
    git -C "$REPO" revert -m 1 --no-edit "$merge_y" >/dev/null

  run python3 "$SCRIPT" --repo "$REPO" --weeks 5 --until 2026-12-01T00:00:00Z --format json
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run python3 -c '
import json, os, sys
d = json.load(sys.stdin)
assert d["merged_prs"] == 2, d
assert d["reverted_prs"] == 1, d
assert set(d["reverted_merge_shas"]) == {os.environ["MERGE_Y"]}, d
assert os.environ["MERGE_X"] not in d["reverted_merge_shas"], d
print("ok")
' <<<"$output"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "revert-rate reports zero when nothing was reverted" {
  commit_file 2026-11-01 "feat: base" a.txt
  feature_merge 2026-11-03 feat-a "feat: a change" a.txt
  feature_merge 2026-11-10 feat-b "feat: b change" b.txt

  run python3 "$SCRIPT" --repo "$REPO" --weeks 5 --until 2026-12-01T00:00:00Z
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"2 merged, 0 reverted, baseline revert rate 0.0%"* ]] || { echo "$output"; false; }
}

@test "revert-rate fails closed on a bad branch, a non-repo, and a bad window" {
  commit_file 2026-11-01 "feat: base" a.txt

  run python3 "$SCRIPT" --repo "$REPO" --branch no-such-branch
  [ "$status" -eq 2 ]
  [[ "$output" == *"error:"* ]] || false

  run python3 "$SCRIPT" --repo "$SANDBOX"
  [ "$status" -eq 2 ]
  [[ "$output" == *"not a git checkout"* ]] || false

  run python3 "$SCRIPT" --repo "$REPO" --weeks 0
  [ "$status" -eq 2 ]
  [[ "$output" == *"error:"* ]] || false
}
