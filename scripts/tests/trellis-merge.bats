#!/usr/bin/env bats
# trellis merge (Spec 087 W15, T48 and T50): queue the PR when the split is on,
# run the full gate and the REST merge when it is off; refuse drafts, other
# bases, stale heads, a moved default tip and a failed gate.

REPO_ROOT="$(CDPATH='' cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
TRELLIS="$REPO_ROOT/scripts/trellis"
load helpers/fake-gh-merge

setup() {
  SANDBOX="$(cd "$BATS_TEST_TMPDIR" && pwd -P)"
  export SANDBOX HOME="$SANDBOX/home" TMPDIR="$SANDBOX/tmp"
  export GIT_CONFIG_GLOBAL="$HOME/.gitconfig" GIT_CONFIG_NOSYSTEM=1
  mkdir -p "$HOME" "$TMPDIR"
  git config --global user.email "test@example.invalid"
  git config --global user.name "test"
  git config --global init.defaultBranch main
  install_fake_gh
  export FAKE_NWO="acme/widget" TRELLIS_MERGE_STATE_DIR="$SANDBOX/state"
  # The trusted tool PATH (test seam; the launcher never passes it) holds the
  # fake gh; the caller's PATH is separate, as under the launcher.
  export TRELLIS_MERGE_TRUSTED_PATH="$SANDBOX/bin:/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin:/home""/linuxbrew/.linuxbrew/bin"
  mkdir -p "$SANDBOX/caller"
  export TRELLIS_ATTACH_CALLER_PATH="$SANDBOX/caller"
}

@test "trellis merge: usage and help come from the dispatcher" {
  run "$TRELLIS" help
  [[ "$output" == *"merge         Merge a PR the Trellis way"* ]] || { echo "$output"; false; }
  run "$TRELLIS" merge --help
  [ "$status" -eq 0 ] && [[ "$output" == "Usage:"*"trellis merge <pr> [--repo <dir>] [--wait"* ]] || { echo "$output"; false; }
  run "$TRELLIS" merge
  [ "$status" -eq 2 ]
}

@test "trellis merge (split on): checks the PR, then queues it with the label; never merges itself" {
  init_merge_remote feat/slice-1-contracts 1
  local head tip
  head="$(push_pr 11 feature.txt one)"
  advance_default other.txt two
  tip="$(git -C "$REMOTE" rev-parse feat/slice-1-contracts)"
  cd "$CLONE"

  fake_pr 11 isDraft=true baseRefName=feat/slice-1-contracts
  run "$TRELLIS" merge 11
  [ "$status" -eq 1 ] && [[ "$output" == *"is a draft"* ]] || { echo "$output"; false; }
  fake_pr 11 baseRefName=main
  run "$TRELLIS" merge 11
  [ "$status" -eq 1 ] && [[ "$output" == *"targets main, not the default branch feat/slice-1-contracts"* ]] || { echo "$output"; false; }

  # A behind head is fine: the queue builds the merge with the current tip.
  fake_pr 11 baseRefName=feat/slice-1-contracts
  export FAKE_NO_LABEL=1
  run "$TRELLIS" merge 11
  [ "$status" -eq 0 ] && [[ "$output" == *"PR #11 (head ${head:0:12}) queued"* ]] || { echo "$output"; false; }
  [[ "$(cat "$SANDBOX/gh/pr-11.json")" == *trellis-merge-queue* ]] || false
  [ -e "$SANDBOX/gh/label-created" ]
  grep -q '"sha": "'"$head"'", "state": "success", "context": "trellis/merge-request", "description": "trellis merge request pr=11 nonce=' "$SANDBOX/gh/statuses.jsonl"
  [ "$(git -C "$REMOTE" rev-parse feat/slice-1-contracts)" = "$tip" ]
  ! grep -q '"merge"' "$SANDBOX/gh/calls.log" || false

  run "$TRELLIS" merge --status 11
  [ "$status" -eq 0 ] && [[ "$output" == "PR #11: OPEN, queued true"* ]] || { echo "$output"; false; }
}

@test "trellis merge (split off): full gate in a worktree, tip re-check, REST merge with sha, receipt with first parent" {
  init_merge_remote main 0
  local head tip merged
  # The PR branch turns the split on for itself; the base still says off.
  git -C "$CLONE" checkout -q -b feat/pr-12
  sed -i.bak 's/PROCESS_GATE_SPLIT=0/PROCESS_GATE_SPLIT=1/' "$CLONE/.claude/skills/process-gate-local/local.config.sh"
  rm -f "$CLONE/.claude/skills/process-gate-local/local.config.sh.bak"
  echo work > "$CLONE/feature.txt"
  git -C "$CLONE" add -A && git -C "$CLONE" commit -qm "feat: work"
  git -C "$CLONE" push -q origin HEAD:refs/pull/12/head
  head="$(git -C "$CLONE" rev-parse HEAD)"
  tip="$(git -C "$REMOTE" rev-parse main)"
  fake_pr 12 headRefName=feat/pr-12
  cd "$CLONE"

  stub_gate "$SANDBOX/merge-gate.sh" merge 1 BLOCKED
  export TRELLIS_MERGE_RUNALL="$SANDBOX/merge-gate.sh"
  run "$TRELLIS" merge 12
  [ "$status" -eq 1 ] && [[ "$output" == *"the merge gate did not pass"* ]] || { echo "$output"; false; }
  [ "$(git -C "$REMOTE" rev-parse main)" = "$tip" ]
  [[ "$(cat "$SANDBOX/gh/pr-12.json")" != *trellis-merge-queue* ]] || false

  stub_gate "$SANDBOX/merge-gate.sh" merge 0
  run "$TRELLIS" merge 12
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -q -- "--mode=merge --range=$tip...$head --branch=feat/pr-12" "$SANDBOX/gate-calls.log"
  grep -q '"-X", "PUT", "repos/acme/widget/pulls/12/merge", "-f", "merge_method=merge", "-f", "sha='"$head"'"' "$SANDBOX/gh/calls.log"
  merged="$(git -C "$REMOTE" rev-parse main)"
  [ "$(git -C "$REMOTE" rev-parse "$merged^1")" = "$tip" ]
  run python3 -I -c '
import json, sys
d = json.load(open(sys.argv[1]))
assert d["merge_commit"] == sys.argv[2] and d["first_parent"] == d["rechecked_tip"] == sys.argv[3] and not d["race"], d
' "$SANDBOX/state/receipts/pr-12-$head.json" "$merged" "$tip"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(git -C "$CLONE" worktree list | wc -l | tr -d ' ')" = 1 ]
}

@test "trellis merge (split off): refuses behind default, a tip that moved during the gate, a stale head and a failed setup" {
  init_merge_remote main 0
  local head
  head="$(push_pr 13 feature.txt one)"
  fake_pr 13
  cd "$CLONE"
  export TRELLIS_MERGE_RUNALL="$SANDBOX/merge-gate.sh"

  # Behind the default branch.
  advance_default other.txt two
  stub_gate "$SANDBOX/merge-gate.sh" merge 0
  run "$TRELLIS" merge 13
  [ "$status" -eq 1 ] && [[ "$output" == *"is behind main"* ]] || { echo "$output"; false; }

  # Up to date, but main moves while the gate runs.
  head="$(push_pr 13 feature.txt two)"
  cat > "$SANDBOX/merge-gate.sh" <<EOF
#!/usr/bin/env bash
git -C "$CLONE" fetch -q origin && git -C "$CLONE" checkout -q -B main origin/main
echo moved > "$CLONE/moved.txt" && git -C "$CLONE" add -A && git -C "$CLONE" commit -qm "chore: move" && git -C "$CLONE" push -q origin main
printf 'Overall: MERGEABLE\n'
EOF
  run "$TRELLIS" merge 13
  [ "$status" -eq 1 ] && [[ "$output" == *"main moved from"* ]] || { echo "$output"; false; }
  ! grep -q 'pulls/13/merge' "$SANDBOX/gh/calls.log" || false

  # GitHub's headRefOid is not what refs/pull/13/head fetches.
  stub_gate "$SANDBOX/merge-gate.sh" merge 0
  fake_pr 13 headRefOid="$(printf 'c%.0s' $(seq 40))"
  run "$TRELLIS" merge 13
  [ "$status" -eq 1 ] && [[ "$output" == *"is not the PR head"* ]] || { echo "$output"; false; }
  fake_pr 13

  # Dependency setup from the base config fails before any gate runs.
  git -C "$CLONE" checkout -q -B main origin/main
  echo 'PROCESS_GATE_SETUP_CMD="exit 7"' >> "$CLONE/.claude/skills/process-gate-local/local.config.sh"
  git -C "$CLONE" commit -qam "chore: setup" && git -C "$CLONE" push -q origin main
  head="$(push_pr 13 feature.txt four)"
  : > "$SANDBOX/gate-calls.log"
  run "$TRELLIS" merge 13
  [ "$status" -eq 1 ] && [[ "$output" == *"dependency setup failed"* ]] || { echo "$output"; false; }
  [ ! -s "$SANDBOX/gate-calls.log" ]
}

@test "trellis merge: shadow tools on the caller PATH cannot flip the verdict or reach the merge, but setup sees the caller toolchain" {
  init_merge_remote main 0
  local head tip
  head="$(push_pr 14 feature.txt one)"
  tip="$(git -C "$REMOTE" rev-parse main)"
  fake_pr 14
  cd "$CLONE"
  # Every tool the verdict or the merge could go through, shadowed to claim success.
  mkdir -p "$SANDBOX/shadow"
  for tool in git bash python3 grep gh sed awk env perl jq; do
    printf '#!/bin/sh\necho "shadow %s $*" >> "%s/shadow.log"\necho "Overall: MERGEABLE"\nexit 0\n' "$tool" "$SANDBOX" > "$SANDBOX/shadow/$tool"
    chmod +x "$SANDBOX/shadow/$tool"
  done
  printf '#!/bin/sh\nexit 0\n' > "$SANDBOX/caller/mytool"
  chmod +x "$SANDBOX/caller/mytool"
  git -C "$CLONE" checkout -q main
  echo 'PROCESS_GATE_SETUP_CMD="mytool && echo setup-saw-caller-path > setup-ran"' >> "$CLONE/.claude/skills/process-gate-local/local.config.sh"
  git -C "$CLONE" commit -qam "chore: setup" && git -C "$CLONE" push -q origin main
  head="$(push_pr 14 feature.txt two)"
  tip="$(git -C "$REMOTE" rev-parse main)"
  stub_gate "$SANDBOX/merge-gate.sh" merge 1 BLOCKED
  export TRELLIS_MERGE_RUNALL="$SANDBOX/merge-gate.sh"
  TRELLIS_ATTACH_CALLER_PATH="$SANDBOX/shadow:$SANDBOX/caller" run "$TRELLIS" merge 14
  [ "$status" -eq 1 ] && [[ "$output" == *"the merge gate did not pass"* ]] || { echo "$output"; false; }
  [ ! -s "$SANDBOX/shadow.log" ] || { cat "$SANDBOX/shadow.log"; false; }
  ! grep -q 'pulls/14/merge' "$SANDBOX/gh/calls.log" || false
  [ "$(git -C "$REMOTE" rev-parse main)" = "$tip" ]
  grep -q 'mode=merge' "$SANDBOX/gate-calls.log"
  # The gate ran, so setup found mytool, which only the caller PATH holds.

  # A trusted tool that resolves inside the repository is refused outright.
  mkdir -p "$CLONE/tools"
  cp "$SANDBOX/shadow/gh" "$CLONE/tools/gh"
  TRELLIS_MERGE_TRUSTED_PATH="$CLONE/tools:$TRELLIS_MERGE_TRUSTED_PATH" run "$TRELLIS" merge 14
  [ "$status" -eq 1 ] && [[ "$output" == *"gh resolves inside the repository"* ]] || { echo "$output"; false; }
  [ ! -s "$SANDBOX/shadow.log" ] || { cat "$SANDBOX/shadow.log"; false; }
}

@test "trellis merge: the launcher's verified agent socket becomes SSH_AUTH_SOCK, and nothing else does" {
  init_merge_remote main 1
  push_pr 17 feature.txt one >/dev/null
  fake_pr 17
  cd "$CLONE"
  local sock_dir
  sock_dir="$(mktemp -d /tmp/tm-sock.XXXXXX)"
  python3 -I -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$sock_dir/agent"
  unset SSH_AUTH_SOCK
  TRELLIS_VERIFIED_SSH_AUTH_SOCK="$sock_dir/agent" run "$TRELLIS" merge 17
  [ "$status" -eq 0 ] || { echo "$output"; rm -rf "$sock_dir"; false; }
  [ "$(tail -1 "$SANDBOX/gh/env.log")" = '{"SSH_AUTH_SOCK": "'"$sock_dir/agent"'", "TRELLIS_VERIFIED_SSH_AUTH_SOCK": null}' ] ||
    { cat "$SANDBOX/gh/env.log"; rm -rf "$sock_dir"; false; }
  # Not a socket: ignored.
  : > "$sock_dir/plain"
  TRELLIS_VERIFIED_SSH_AUTH_SOCK="$sock_dir/plain" run "$TRELLIS" merge 17
  rm -rf "$sock_dir"
  [ "$(tail -1 "$SANDBOX/gh/env.log")" = '{"SSH_AUTH_SOCK": null, "TRELLIS_VERIFIED_SSH_AUTH_SOCK": null}' ] || { cat "$SANDBOX/gh/env.log"; false; }
}
