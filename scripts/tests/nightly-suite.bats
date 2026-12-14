#!/usr/bin/env bats
# Nightly full suite (Spec 087 W15; owner answer 2026-12-11): flake-aware runs
# on the default tip, bisect over first-parent history, a revert PR on a new
# branch, and expired quarantine entries failing the night.

REPO_ROOT="$(CDPATH='' cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
NIGHTLY="$REPO_ROOT/scripts/nightly-suite.sh"
load helpers/fake-gh-merge

setup() {
  SANDBOX="$(cd "$BATS_TEST_TMPDIR" && pwd -P)"
  export SANDBOX HOME="$SANDBOX/home" TMPDIR="$SANDBOX/tmp"
  export GIT_CONFIG_GLOBAL="$HOME/.gitconfig" GIT_CONFIG_NOSYSTEM=1
  mkdir -p "$HOME" "$TMPDIR" "$SANDBOX/state/nightly"
  git config --global user.email "test@example.invalid"
  git config --global user.name "test"
  git config --global init.defaultBranch main
  install_fake_gh
  export PATH="$SANDBOX/bin:$PATH" FAKE_NWO="acme/widget" TRELLIS_TODAY=2026-12-11
  # A check stand-in: a commit whose tree has BROKEN always fails; one with
  # FLAKY fails on its first run only.
  cat > "$SANDBOX/check.sh" <<'EOF'
#!/usr/bin/env bash
while [ "$#" -gt 0 ]; do case "$1" in --repo) repo="$2"; shift 2 ;; --commit) sha="$2"; shift 2 ;; *) shift ;; esac; done
echo "$sha" >> "$SANDBOX/probes.log"
git -C "$repo" cat-file -e "$sha:BROKEN" 2>/dev/null && exit 1
if git -C "$repo" cat-file -e "$sha:FLAKY" 2>/dev/null && [ ! -e "$SANDBOX/flaked" ]; then
  touch "$SANDBOX/flaked"
  exit 1
fi
exit 0
EOF
  chmod +x "$SANDBOX/check.sh"
  export TRELLIS_MERGE_CHECK_BIN="$SANDBOX/check.sh"
}

commit_main() {
  git -C "$CLONE" checkout -q main
  printf '%s\n' "$2" > "$CLONE/$1"
  git -C "$CLONE" add -A
  git -C "$CLONE" commit -qm "$3"
  git -C "$CLONE" push -q origin main
  git -C "$CLONE" rev-parse HEAD
}

@test "nightly: a new failure is bisected to the merge that caused it and gets a revert PR, never a push to main" {
  init_merge_remote main 1
  local c0 c1 c2 c3 tip
  c0="$(git -C "$REMOTE" rev-parse main)"
  printf '%s\n' "$c0" > "$SANDBOX/state/nightly/acme_widget.last-green"
  c1="$(commit_main a.txt a "feat: a")"
  git -C "$CLONE" checkout -q -b feat/breaks main
  echo broken > "$CLONE/BROKEN" && git -C "$CLONE" add -A && git -C "$CLONE" commit -qm "feat: breaks"
  git -C "$CLONE" checkout -q main
  git -C "$CLONE" merge -q --no-ff -m "Merge pull request #3 from feat/breaks" feat/breaks
  git -C "$CLONE" push -q origin main
  c2="$(git -C "$CLONE" rev-parse HEAD)"
  c3="$(commit_main b.txt b "feat: b")"
  tip="$c3"

  run "$NIGHTLY" --repo "$CLONE" --state-dir "$SANDBOX/state" --runs 3
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"bisected to $c2; revert PR https://github.com/acme/widget/pull/99"* ]] || { echo "$output"; false; }
  # Three runs on the tip, one passing run on c1, three failing runs on c2.
  [ "$(grep -c "^$tip$" "$SANDBOX/probes.log")" -eq 3 ]
  [ "$(grep -c "^$c1$" "$SANDBOX/probes.log")" -eq 1 ]
  [ "$(grep -c "^$c2$" "$SANDBOX/probes.log")" -eq 3 ]
  # The revert sits on its own branch, off the tip, and undoes the merge.
  local branch="revert/nightly-${c2:0:12}"
  [ "$(git -C "$REMOTE" rev-parse main)" = "$tip" ]
  [ "$(git -C "$REMOTE" rev-parse "$branch^")" = "$tip" ]
  ! git -C "$REMOTE" cat-file -e "$branch:BROKEN" 2>/dev/null || false
  [ "$(git -C "$REMOTE" log -1 --format=%s "$branch")" = "revert: undo ${c2:0:12} after nightly suite failure" ]
  grep -q '"base": "main", "head": "'"$branch"'"' "$SANDBOX/gh/created-prs.log"
}

@test "nightly: when the baseline fails too, it reports drift and blames nobody" {
  init_merge_remote main 1
  local c0 tip
  c0="$(git -C "$REMOTE" rev-parse main)"
  printf '%s\n' "$c0" > "$SANDBOX/state/nightly/acme_widget.last-green"
  tip="$(commit_main a.txt a "feat: a")"
  cat > "$SANDBOX/check.sh" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
  run "$NIGHTLY" --repo "$CLONE" --state-dir "$SANDBOX/state" --runs 3
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"at the last green $c0 too"* ]] || { echo "$output"; false; }
  [ ! -e "$SANDBOX/gh/created-prs.log" ]
  [ -z "$(git -C "$REMOTE" for-each-ref refs/heads/revert)" ]
}

@test "nightly: a tip that fails once then passes is a logged flake, and the green tip becomes the new baseline" {
  init_merge_remote main 1
  local tip
  tip="$(commit_main FLAKY x "test: flaky")"
  run "$NIGHTLY" --repo "$CLONE" --state-dir "$SANDBOX/state" --runs 3
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(cat "$SANDBOX/state/nightly/acme_widget.last-green")" = "$tip" ]
  grep -q "$tip	flake: failed 1 of 2 runs" "$SANDBOX/state/nightly/flakes.tsv"
  [ ! -e "$SANDBOX/gh/created-prs.log" ]
}

@test "nightly: an expired quarantine entry fails the night even when the suite is green" {
  init_merge_remote main 1
  commit_main .claude/skills/process-gate-local/quarantine.tsv "$(printf 'tests/a.bats::old flake\ttiming\t2026-11-28\t2026-12-01')" "chore: quarantine" >/dev/null
  run "$NIGHTLY" --repo "$CLONE" --state-dir "$SANDBOX/state" --runs 3
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *'"errors": [], "active": [], "expired": [{"id": "tests/a.bats::old flake", "expires": "2026-12-01"}]'* ]] || { echo "$output"; false; }
}
