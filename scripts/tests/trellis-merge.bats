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
cat <<'OUT'
## process-gate verdict (mode=merge)

PR hygiene:        ✅ pass
Secrets:           ✅ pass
Bypass markers:    ✅ pass
Tests & coverage:  ✅ pass — full
Docs discipline:   ✅ pass
Stack profile:     ➖ n/a
Security (diff):   ✅ pass
Anti-slop:         ➖ n/a
Review:            ✅ pass

Overall: MERGEABLE

Tests: full

Security: MERGEABLE
OUT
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

@test "trellis merge (split off): merges when run-all emits notice rows and Findings alongside Overall: MERGEABLE" {
  init_merge_remote main 0
  local head tip
  head="$(push_pr 18 feature.txt one)"
  tip="$(git -C "$REMOTE" rev-parse main)"
  fake_pr 18
  cd "$CLONE"
  cat > "$SANDBOX/merge-gate-notice.sh" <<'EOF'
#!/usr/bin/env bash
cat <<'OUT'
## process-gate verdict (mode=merge)

diff-base: stub

PR hygiene:        ℹ️  notice
Secrets:           ✅ pass
Bypass markers:    ✅ pass
Tests & coverage:  ✅ pass — full
Docs discipline:   ℹ️  notice
Stack profile:     ➖ n/a
Security (diff):   ✅ pass
Anti-slop:         ➖ n/a
Review:            ✅ pass

Overall: MERGEABLE

Tests: full

Security: MERGEABLE

## Findings

### PR hygiene
notice PR hygiene (range=stub)
  commit-subject: feat: long subject  (>72 chars)

### Docs discipline
notice Docs discipline (range=stub)
  ADR: trigger path touched: package.json (reviewer: is an ADR warranted?)
OUT
exit 0
EOF
  chmod +x "$SANDBOX/merge-gate-notice.sh"
  export TRELLIS_MERGE_RUNALL="$SANDBOX/merge-gate-notice.sh"
  run "$TRELLIS" merge 18
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -q '"-X", "PUT", "repos/acme/widget/pulls/18/merge", "-f", "merge_method=merge", "-f", "sha='"$head"'"' "$SANDBOX/gh/calls.log"
  [ "$(git -C "$REMOTE" rev-parse main)" != "$tip" ]
}

@test "trellis merge (1.8.0 default split=1): runs local full merge gate when PROCESS_GATE_STATUS_POSTER is unset, queues when poster is set" {
  init_merge_remote main 0
  # Default config: neither PROCESS_GATE_SPLIT nor PROCESS_GATE_STATUS_POSTER declared.
  git -C "$CLONE" checkout -q main
  cat > "$CLONE/.claude/skills/process-gate-local/local.config.sh" <<'EOF'
PROCESS_GATE_STACK_PROFILE=n-a
PROCESS_GATE_TYPECHECK_CMD=:
PROCESS_GATE_LINT_CMD=:
PROCESS_GATE_TEST_CMD=:
EOF
  git -C "$CLONE" commit -qam "chore: default split without poster"
  git -C "$CLONE" push -q origin main

  local head tip
  head="$(push_pr 18 feature.txt one)"
  tip="$(git -C "$REMOTE" rev-parse main)"
  fake_pr 18
  cd "$CLONE"

  # Failing local merge gate blocks merge (fail closed).
  stub_gate "$SANDBOX/merge-gate.sh" merge 1 BLOCKED
  export TRELLIS_MERGE_RUNALL="$SANDBOX/merge-gate.sh"
  run "$TRELLIS" merge 18
  [ "$status" -eq 1 ] && [[ "$output" == *"the merge gate did not pass"* ]] || { echo "$output"; false; }
  [[ "$(cat "$SANDBOX/gh/pr-18.json")" != *trellis-merge-queue* ]] || false

  # Passing local merge gate merges via REST API without queueing.
  stub_gate "$SANDBOX/merge-gate.sh" merge 0
  run "$TRELLIS" merge 18
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -q -- "--mode=merge --range=$tip...$head" "$SANDBOX/gate-calls.log"
  [[ "$(cat "$SANDBOX/gh/pr-18.json")" != *trellis-merge-queue* ]] || false

  # Declaring PROCESS_GATE_STATUS_POSTER (with PROCESS_GATE_SPLIT still unset -> default 1) queues to the laptop merge queue!
  git -C "$CLONE" checkout -q main
  git -C "$CLONE" pull -q origin main
  printf 'PROCESS_GATE_STATUS_POSTER=laptop-bot\n' >> "$CLONE/.claude/skills/process-gate-local/local.config.sh"
  git -C "$CLONE" commit -qam "chore: declare poster with default split"
  git -C "$CLONE" push -q origin main
  head="$(push_pr 19 feature2.txt two)"
  fake_pr 19
  run "$TRELLIS" merge 19
  [ "$status" -eq 0 ] && [[ "$output" == *"PR #19 (head ${head:0:12}) queued"* ]] || { echo "$output"; false; }
  [[ "$(cat "$SANDBOX/gh/pr-19.json")" == *trellis-merge-queue* ]] || false
}

@test "trellis merge: verified launcher found from the caller PATH runs real check-tests, and repo-local launcher fails closed" {
  init_merge_remote main 0
  local marker="$SANDBOX/workload-marker"
  git -C "$CLONE" checkout -q main
  cat > "$CLONE/.claude/skills/process-gate-local/local.config.sh" <<EOF
PROCESS_GATE_STACK_PROFILE=n-a
PROCESS_GATE_TYPECHECK_CMD=:
PROCESS_GATE_LINT_CMD=:
PROCESS_GATE_TEST_CMD="touch '$marker'"
PROCESS_GATE_SPLIT=0
PROCESS_GATE_STATUS_POSTER=laptop-bot
EOF
  git -C "$CLONE" commit -qam "chore: test marker cmd"
  git -C "$CLONE" push -q origin main
  push_pr 18 feature.txt one >/dev/null
  fake_pr 18
  cd "$CLONE"

  mkdir -p "$SANDBOX/caller-launcher"
  ln -s "$REPO_ROOT/scripts/trellis" "$SANDBOX/caller-launcher/trellis"
  local real_trellis
  real_trellis="$(cd -P "$REPO_ROOT/scripts" && pwd -P)/trellis"

  local heavy_home="$SANDBOX/heavy-home"
  mkdir -m 700 -p "$heavy_home"
  (umask 077; printf '{"heavy_slots":2,"heavy_light_slots":2,"process_gate_slots":2}\n' > "$heavy_home/config.json")

  cat > "$SANDBOX/merge-gate.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
found="\$(command -v trellis)"
[ -n "\$found" ]
[ "\${PROCESS_GATE_HEAVY_LAUNCHER:-}" = "$real_trellis" ]
# Exercise real check-tests.sh through the bound heavy launcher with a workload marker.
bash -p "$REPO_ROOT/core-rules/skills/process-gate/scripts/check-tests.sh" --mode=merge "\$2" >/dev/null
[ -f "$marker" ]
cat <<'OUT'
## process-gate verdict (mode=merge)

PR hygiene:        ✅ pass
Secrets:           ✅ pass
Bypass markers:    ✅ pass
Tests & coverage:  ✅ pass — full
Docs discipline:   ✅ pass
Stack profile:     ➖ n/a
Security (diff):   ✅ pass
Anti-slop:         ➖ n/a
Review:            ✅ pass

Overall: MERGEABLE

Tests: full

Security: MERGEABLE
OUT
EOF
  chmod +x "$SANDBOX/merge-gate.sh"
  export TRELLIS_MERGE_RUNALL="$SANDBOX/merge-gate.sh"

  # Keep trusted PATH free of any host trellis launcher; only caller PATH has it.
  TRELLIS_HOME="$heavy_home" \
    TRELLIS_MERGE_TRUSTED_PATH="$SANDBOX/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
    TRELLIS_ATTACH_CALLER_PATH="$SANDBOX/caller-launcher" \
    run "$TRELLIS" merge 18
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -f "$marker" ]

  # A launcher resolving inside the repository fails closed with one clear message.
  push_pr 19 feature.txt two >/dev/null
  fake_pr 19
  mkdir -p "$CLONE/evil-bin" "$SANDBOX/caller-link"
  cp "$REPO_ROOT/scripts/trellis-launcher.sh" "$CLONE/evil-bin/trellis"
  chmod +x "$CLONE/evil-bin/trellis"
  ln -s "$CLONE/evil-bin/trellis" "$SANDBOX/caller-link/trellis"
  TRELLIS_MERGE_TRUSTED_PATH="$SANDBOX/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
    TRELLIS_ATTACH_CALLER_PATH="$SANDBOX/caller-link" \
    run "$TRELLIS" merge 19
  [ "$status" -eq 1 ] && [[ "$output" == *"unsafe toolchain: trellis launcher resolves inside the repository"* ]] || { echo "$output"; false; }
}

@test "trellis merge: python3 chosen >= 3.11 when available (direct and via pyenv shim)" {
  local real_py311="" cand=""
  for cand in /opt/homebrew/bin/python3 /usr/local/bin/python3 /usr/bin/python3 "$(command -v python3 2>/dev/null || true)"; do
    [ -n "$cand" ] && [ -x "$cand" ] || continue
    if "$cand" -I -c 'import sys, tomllib; sys.exit(0 if sys.version_info >= (3, 11) else 1)' >/dev/null 2>&1; then
      real_py311="$("$cand" -I -c 'import os, sys; print(os.path.realpath(sys.executable))')"
      break
    fi
  done
  [ -n "$real_py311" ] || skip "no native python3 >= 3.11 installed on host"

  init_merge_remote main 0
  push_pr 20 feature.txt one >/dev/null
  fake_pr 20
  cd "$CLONE"

  # Trusted PATH starts with a python3 that behaves like Python 3.9 (no tomllib,
  # version < 3.11), while caller PATH carries a real native python3 >= 3.11.
  mkdir -p "$SANDBOX/py39" "$SANDBOX/caller-py311"
  cat > "$SANDBOX/py39/python3" <<EOF
#!/usr/bin/env bash
for arg in "\$@"; do
  case "\$arg" in
    *"sys.version_info[0]}.{sys.version_info[1]"*)
      printf '3.9\n'
      exit 0
      ;;
    *tomllib*)
      printf 'ModuleNotFoundError: No module named tomllib\n' >&2
      exit 1
      ;;
  esac
done
exec "$real_py311" "\$@"
EOF
  chmod +x "$SANDBOX/py39/python3"
  ln -s "$real_py311" "$SANDBOX/caller-py311/python3"

  cat > "$SANDBOX/merge-gate.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
python3 -I -c '
import sys, tomllib
assert sys.version_info >= (3, 11), sys.version_info
def check_pep604() -> list | None:
    return None
assert check_pep604() is None
assert tomllib.loads("a = 1") == {"a": 1}
'
cat <<'OUT'
## process-gate verdict (mode=merge)

PR hygiene:        ✅ pass
Secrets:           ✅ pass
Bypass markers:    ✅ pass
Tests & coverage:  ✅ pass — full
Docs discipline:   ✅ pass
Stack profile:     ➖ n/a
Security (diff):   ✅ pass
Anti-slop:         ➖ n/a
Review:            ✅ pass

Overall: MERGEABLE

Tests: full

Security: MERGEABLE
OUT
EOF
  chmod +x "$SANDBOX/merge-gate.sh"
  export TRELLIS_MERGE_RUNALL="$SANDBOX/merge-gate.sh"

  TRELLIS_MERGE_TRUSTED_PATH="$SANDBOX/bin:$SANDBOX/py39:/usr/bin:/bin:/usr/sbin:/sbin" \
    TRELLIS_ATTACH_CALLER_PATH="$SANDBOX/caller-py311" \
    run "$TRELLIS" merge 20
  [ "$status" -eq 0 ] || { echo "$output"; false; }

  # Pyenv installation resolves to the real native >= 3.11 binary without executing caller shim text.
  push_pr 21 feature.txt two >/dev/null
  fake_pr 21
  mkdir -p "$SANDBOX/pyenv/versions/3.12.0/bin" "$SANDBOX/pyenv/shims"
  printf '3.12.0\n' > "$SANDBOX/pyenv/version"
  ln -s "$real_py311" "$SANDBOX/pyenv/versions/3.12.0/bin/python3"
  cat > "$SANDBOX/pyenv/shims/python3" <<EOF
#!/usr/bin/env bash
touch "$SANDBOX/shim-must-not-run"
exit 1
EOF
  chmod +x "$SANDBOX/pyenv/shims/python3"

  TRELLIS_MERGE_TRUSTED_PATH="$SANDBOX/bin:$SANDBOX/py39:/usr/bin:/bin:/usr/sbin:/sbin" \
    TRELLIS_ATTACH_CALLER_PATH="$SANDBOX/pyenv/shims" \
    run "$TRELLIS" merge 21
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ ! -e "$SANDBOX/shim-must-not-run" ]
}

@test "trellis merge: attached repo uses vetted owner toolchain and pinned node, and refuses unsafe toolchains" {
  init_merge_remote main 0
  git -C "$CLONE" checkout -q -b feat/pr-22
  printf '26.12.5\n' > "$CLONE/.nvmrc"
  printf 'work\n' > "$CLONE/feature.txt"
  git -C "$CLONE" add -A && git -C "$CLONE" commit -qm "feat: pin node"
  git -C "$CLONE" push -q origin HEAD:refs/pull/22/head
  fake_pr 22 headRefName=feat/pr-22
  cd "$CLONE"

  local trellis_home="$SANDBOX/trellis-home"
  local common_dir checkout_id worktree_id owner_dir owner_file
  common_dir="$(cd -P "$CLONE/.git" && pwd -P)"
  checkout_id="$(python3 -I -c 'import hashlib, sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest())' "$common_dir")"
  worktree_id="$(python3 -I -c 'import hashlib, sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest())' "$CLONE")"
  owner_dir="$trellis_home/state/attachments/$checkout_id"
  owner_file="$owner_dir/$worktree_id.json"
  mkdir -p "$owner_dir" "$SANDBOX/owner-bin" "$SANDBOX/nvm/versions/node/v26.12.5/bin"

  printf '#!/usr/bin/env bash\necho owner-tool-ok\n' > "$SANDBOX/owner-bin/owner-tool"
  chmod +x "$SANDBOX/owner-bin/owner-tool"
  printf '#!/usr/bin/env bash\nif [ "${1:-}" = -v ]; then echo v26.12.5; else echo pinned-node-ok; fi\n' > "$SANDBOX/nvm/versions/node/v26.12.5/bin/node"
  chmod +x "$SANDBOX/nvm/versions/node/v26.12.5/bin/node"

  python3 -I -c '
import json, sys
owner, cid, wid, root, obin = sys.argv[1:6]
doc = {
    "schema_version": 2,
    "harnesses": ["claude"],
    "status": "committed",
    "checkout_id": cid,
    "worktree_id": wid,
    "project_root": root,
    "worktree_root": root,
    "toolchain_path": [obin, "/usr/bin", "/bin"],
}
with open(owner, "w", encoding="utf-8") as fh:
    json.dump(doc, fh)
' "$owner_file" "$checkout_id" "$worktree_id" "$CLONE" "$SANDBOX/owner-bin"
  chmod 600 "$owner_file"

  cat > "$SANDBOX/merge-gate.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[ "$(owner-tool)" = owner-tool-ok ]
[ "$(node -v)" = v26.12.5 ]
cat <<'OUT'
## process-gate verdict (mode=merge)

PR hygiene:        ✅ pass
Secrets:           ✅ pass
Bypass markers:    ✅ pass
Tests & coverage:  ✅ pass — full
Docs discipline:   ✅ pass
Stack profile:     ➖ n/a
Security (diff):   ✅ pass
Anti-slop:         ➖ n/a
Review:            ✅ pass

Overall: MERGEABLE

Tests: full

Security: MERGEABLE
OUT
EOF
  chmod +x "$SANDBOX/merge-gate.sh"
  export TRELLIS_MERGE_RUNALL="$SANDBOX/merge-gate.sh"

  TRELLIS_HOME="$trellis_home" NVM_DIR="$SANDBOX/nvm" \
    run "$TRELLIS" merge 22
  [ "$status" -eq 0 ] || { echo "$output"; false; }

  # Unsafe owner record (wrong permissions) fails closed with one clear message.
  push_pr 23 feature.txt three >/dev/null
  fake_pr 23
  chmod 644 "$owner_file"
  TRELLIS_HOME="$trellis_home" NVM_DIR="$SANDBOX/nvm" \
    run "$TRELLIS" merge 23
  [ "$status" -eq 1 ] && [[ "$output" == *"unsafe toolchain: attachment record has mode 0644, expected 0600"* ]] || { echo "$output"; false; }
  chmod 600 "$owner_file"

  # Unsafe caller PATH (relative entry) fails closed with one clear message.
  TRELLIS_HOME="$trellis_home" TRELLIS_ATTACH_CALLER_PATH=".:$SANDBOX/caller" \
    run "$TRELLIS" merge 23
  [ "$status" -eq 1 ] && [[ "$output" == *"unsafe toolchain: caller PATH contains relative entry"* ]] || { echo "$output"; false; }

  # Unsafe caller PATH (directory inside repository) fails closed.
  mkdir -p "$CLONE/local-bin"
  TRELLIS_HOME="$trellis_home" TRELLIS_ATTACH_CALLER_PATH="$CLONE/local-bin:$SANDBOX/caller" \
    run "$TRELLIS" merge 23
  [ "$status" -eq 1 ] && [[ "$output" == *"unsafe toolchain: caller PATH entry resolves inside the repository"* ]] || { echo "$output"; false; }
}

@test "trellis merge: cleans orphan temp-worktree owner record on failed and interrupted merges" {
  init_merge_remote main 0
  push_pr 24 feature.txt one >/dev/null
  fake_pr 24
  cd "$CLONE"

  local trellis_home="$SANDBOX/trellis-home"
  local common_dir checkout_id repo_wid owner_dir repo_owner hooks_dir
  common_dir="$(cd -P "$CLONE/.git" && pwd -P)"
  checkout_id="$(python3 -I -c 'import hashlib, sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest())' "$common_dir")"
  repo_wid="$(python3 -I -c 'import hashlib, sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest())' "$CLONE")"
  owner_dir="$trellis_home/state/attachments/$checkout_id"
  repo_owner="$owner_dir/$repo_wid.json"
  hooks_dir="$SANDBOX/managed-hooks"
  mkdir -p "$owner_dir" "$hooks_dir"

  # Seed the repo checkout's own committed owner record.
  python3 -I -c '
import json, sys
owner, cid, wid, root, cdir = sys.argv[1:6]
doc = {
    "schema_version": 2,
    "harnesses": ["claude"],
    "status": "committed",
    "checkout_id": cid,
    "worktree_id": wid,
    "project_root": root,
    "worktree_root": root,
    "toolchain_path": [cdir, "/usr/bin", "/bin"],
}
with open(owner, "w", encoding="utf-8") as fh:
    json.dump(doc, fh)
' "$repo_owner" "$checkout_id" "$repo_wid" "$CLONE" "$SANDBOX/caller"
  chmod 600 "$repo_owner"

  # Simulated managed post-checkout hook: refuses with status 3 if any orphan
  # owner record points at a missing worktree, else writes a committed owner
  # record for the newly created worktree (matching real post-checkout attach).
  cat > "$hooks_dir/post-checkout" <<EOF
#!/usr/bin/env bash
set -euo pipefail
root="\$(pwd -P)"
python3 -I - "$owner_dir" "$checkout_id" "\$root" "$SANDBOX/caller" <<'PY'
import hashlib, json, os, sys
owner_dir, cid, root, cdir = sys.argv[1:5]
for fn in sorted(os.listdir(owner_dir)):
    if not fn.endswith(".json"):
        continue
    p = os.path.join(owner_dir, fn)
    d = json.load(open(p, encoding="utf-8"))
    if not os.path.isdir(d.get("worktree_root", "")):
        sys.stderr.write(f"orphan-owner-record: {p} (worktree_root {d.get('worktree_root')} missing)\n")
        sys.exit(3)
wid = hashlib.sha256(root.encode()).hexdigest()
dest = os.path.join(owner_dir, wid + ".json")
if not os.path.exists(dest):
    doc = {
        "schema_version": 2,
        "harnesses": ["claude"],
        "status": "committed",
        "checkout_id": cid,
        "worktree_id": wid,
        "project_root": root,
        "worktree_root": root,
        "toolchain_path": [cdir, "/usr/bin", "/bin"],
    }
    with open(dest, "w", encoding="utf-8") as fh:
        json.dump(doc, fh)
    os.chmod(dest, 0o600)
PY
EOF
  chmod +x "$hooks_dir/post-checkout"
  git -C "$CLONE" config core.hooksPath "$hooks_dir"

  # 1. Failed merge gate: temp-worktree owner record is cleaned up; repo owner stays.
  stub_gate "$SANDBOX/merge-gate.sh" merge 1 BLOCKED
  export TRELLIS_MERGE_RUNALL="$SANDBOX/merge-gate.sh"
  TRELLIS_HOME="$trellis_home" run "$TRELLIS" merge 24
  [ "$status" -eq 1 ] && [[ "$output" == *"the merge gate did not pass"* ]] || { echo "$output"; false; }
  [ -f "$repo_owner" ]
  [ "$(find "$owner_dir" -maxdepth 1 -name '*.json' | wc -l | tr -d ' ')" = 1 ]
  [ "$(git -C "$CLONE" worktree list | wc -l | tr -d ' ')" = 1 ]

  # 2. Interrupted merge (SIGTERM during gate): temp-worktree owner record exists
  # while running, and is cleaned up before exit so the next merge does not hit status 3.
  cat > "$SANDBOX/merge-gate.sh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$(pwd -P)" > "$SANDBOX/gate-started"
sleep 30
EOF
  chmod +x "$SANDBOX/merge-gate.sh"
  rm -f "$SANDBOX/gate-started"

  TRELLIS_HOME="$trellis_home" "$TRELLIS" merge 24 >"$SANDBOX/int.out" 2>&1 &
  local merge_pid=$!
  local tries=0
  while [ ! -s "$SANDBOX/gate-started" ] && [ "$tries" -lt 100 ]; do
    sleep 0.1
    tries=$((tries + 1))
  done
  [ -s "$SANDBOX/gate-started" ] || { cat "$SANDBOX/int.out"; kill -KILL "$merge_pid" 2>/dev/null || true; false; }
  # Confirm post-checkout created a second owner record for the temp worktree.
  [ "$(find "$owner_dir" -maxdepth 1 -name '*.json' | wc -l | tr -d ' ')" = 2 ]
  kill -TERM "$merge_pid"
  local int_rc=0
  wait "$merge_pid" || int_rc=$?
  [ "$int_rc" -eq 143 ] || { echo "expected 143, got $int_rc"; cat "$SANDBOX/int.out"; false; }
  [ -f "$repo_owner" ]
  [ "$(find "$owner_dir" -maxdepth 1 -name '*.json' | wc -l | tr -d ' ')" = 1 ]
  [ "$(git -C "$CLONE" worktree list | wc -l | tr -d ' ')" = 1 ]

  # 3. Subsequent merge succeeds (no orphan owner record blocking post-checkout with status 3).
  stub_gate "$SANDBOX/merge-gate.sh" merge 0
  TRELLIS_HOME="$trellis_home" run "$TRELLIS" merge 24
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -f "$repo_owner" ]
  [ "$(find "$owner_dir" -maxdepth 1 -name '*.json' | wc -l | tr -d ' ')" = 1 ]
  [ "$(git -C "$CLONE" worktree list | wc -l | tr -d ' ')" = 1 ]
}

@test "trellis merge (F1): parses under /bin/bash 3.2 and runs local merge under launcher system PATH" {
  run /bin/bash -n "$REPO_ROOT/scripts/trellis-merge.sh"
  [ "$status" -eq 0 ] || { echo "$output"; false; }

  init_merge_remote main 0
  local head tip
  head="$(push_pr 30 feature.txt one)"
  tip="$(git -C "$REMOTE" rev-parse main)"
  fake_pr 30
  cd "$CLONE"

  stub_gate "$SANDBOX/merge-gate.sh" merge 0
  run /usr/bin/env -i \
    "HOME=$HOME" "TMPDIR=$TMPDIR" "SANDBOX=$SANDBOX" \
    "FAKE_REMOTE=$REMOTE" "FAKE_DEFAULT=main" "FAKE_NWO=acme/widget" \
    "TRELLIS_MERGE_STATE_DIR=$SANDBOX/state" \
    "TRELLIS_MERGE_RUNALL=$SANDBOX/merge-gate.sh" \
    "TRELLIS_MERGE_TRUSTED_PATH=$SANDBOX/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
    "TRELLIS_ATTACH_CALLER_PATH=$SANDBOX/caller" \
    "PATH=/usr/bin:/bin:/usr/sbin:/sbin" \
    /bin/bash --noprofile --norc "$TRELLIS" merge 30
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(git -C "$REMOTE" rev-parse main)" != "$tip" ]
}

@test "trellis merge (F7): refuses untrusted caller or override trellis launcher that fakes protocol" {
  init_merge_remote main 0
  push_pr 31 feature.txt one >/dev/null
  fake_pr 31
  cd "$CLONE"

  mkdir -p "$SANDBOX/fake-caller"
  cat > "$SANDBOX/fake-caller/trellis" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = heavy ] && [ "${2:-}" = --check ]; then
  echo "trellis heavy: ok (heavy_slots=1, heavy_light_slots=2, process_gate_slots=2, process_gate_protocol=2, slots in /tmp)"
  exit 0
fi
exit 0
SH
  chmod +x "$SANDBOX/fake-caller/trellis"

  stub_gate "$SANDBOX/merge-gate.sh" merge 0
  export TRELLIS_MERGE_RUNALL="$SANDBOX/merge-gate.sh"

  # Unrelated executable named trellis on caller PATH must be refused.
  TRELLIS_MERGE_TRUSTED_PATH="$SANDBOX/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
    TRELLIS_ATTACH_CALLER_PATH="$SANDBOX/fake-caller" \
    run "$TRELLIS" merge 31
  [ "$status" -eq 1 ] && [[ "$output" == *"unsafe toolchain: trellis launcher"* ]] || { echo "$output"; false; }

  # Same validation applies to PROCESS_GATE_HEAVY_LAUNCHER override.
  TRELLIS_MERGE_TRUSTED_PATH="$SANDBOX/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
    PROCESS_GATE_HEAVY_LAUNCHER="$SANDBOX/fake-caller/trellis" \
    run "$TRELLIS" merge 31
  [ "$status" -eq 1 ] && [[ "$output" == *"unsafe toolchain: trellis launcher"* ]] || { echo "$output"; false; }
}

@test "trellis merge (F8): pins control tools, rejects unsafe nvm/node/python/pyenv shims before worktree creation" {
  init_merge_remote main 0
  git -C "$CLONE" checkout -q -b feat/pr-32
  printf '26.12.5\n' > "$CLONE/.nvmrc"
  printf 'work\n' > "$CLONE/feature.txt"
  git -C "$CLONE" add -A && git -C "$CLONE" commit -qm "feat: pin node 26"
  git -C "$CLONE" push -q origin HEAD:refs/pull/32/head
  fake_pr 32 headRefName=feat/pr-32
  cd "$CLONE"

  stub_gate "$SANDBOX/merge-gate.sh" merge 0
  export TRELLIS_MERGE_RUNALL="$SANDBOX/merge-gate.sh"

  # 1. Unsatisfied .nvmrc version refuses before worktree creation.
  mkdir -p "$SANDBOX/empty-nvm/versions/node"
  TRELLIS_MERGE_TRUSTED_PATH="$SANDBOX/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
    NVM_DIR="$SANDBOX/empty-nvm" \
    run "$TRELLIS" merge 32
  [ "$status" -eq 1 ] && [[ "$output" == *"unsafe toolchain:"* ]] || { echo "$output"; false; }
  [ "$(git -C "$CLONE" worktree list | wc -l | tr -d ' ')" = 1 ]

  # 2. NVM version dir whose node symlink resolves inside the repo is refused.
  mkdir -p "$SANDBOX/bad-nvm/versions/node/v26.12.5/bin" "$CLONE/sneaky"
  printf '#!/usr/bin/env bash\necho v26.12.5\n' > "$CLONE/sneaky/node"
  chmod +x "$CLONE/sneaky/node"
  ln -s "$CLONE/sneaky/node" "$SANDBOX/bad-nvm/versions/node/v26.12.5/bin/node"
  TRELLIS_MERGE_TRUSTED_PATH="$SANDBOX/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
    NVM_DIR="$SANDBOX/bad-nvm" \
    run "$TRELLIS" merge 32
  [ "$status" -eq 1 ] && [[ "$output" == *"unsafe toolchain:"*"inside the repository"* ]] || { echo "$output"; false; }

  # 3. NVM version dir whose node reports wrong version is refused.
  mkdir -p "$SANDBOX/wrong-ver-nvm/versions/node/v26.12.5/bin"
  printf '#!/usr/bin/env bash\necho v18.0.0\n' > "$SANDBOX/wrong-ver-nvm/versions/node/v26.12.5/bin/node"
  chmod +x "$SANDBOX/wrong-ver-nvm/versions/node/v26.12.5/bin/node"
  TRELLIS_MERGE_TRUSTED_PATH="$SANDBOX/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
    NVM_DIR="$SANDBOX/wrong-ver-nvm" \
    run "$TRELLIS" merge 32
  [ "$status" -eq 1 ] && [[ "$output" == *"unsafe toolchain:"* ]] || { echo "$output"; false; }

  # 4. NVM dir with shadowing git does NOT shadow control git when node is valid.
  mkdir -p "$SANDBOX/shadow-nvm/versions/node/v26.12.5/bin"
  printf '#!/usr/bin/env bash\nif [ "${1:-}" = -v ]; then echo v26.12.5; fi\n' > "$SANDBOX/shadow-nvm/versions/node/v26.12.5/bin/node"
  printf '#!/usr/bin/env bash\necho shadowed-git >> "%s/shadow-nvm-git.log"\nexit 0\n' "$SANDBOX" > "$SANDBOX/shadow-nvm/versions/node/v26.12.5/bin/git"
  chmod +x "$SANDBOX/shadow-nvm/versions/node/v26.12.5/bin/node" "$SANDBOX/shadow-nvm/versions/node/v26.12.5/bin/git"
  cat > "$SANDBOX/check-ctl-gate.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
[ "\$(node -v)" = v26.12.5 ]
git --version >/dev/null
cat <<'OUT'
## process-gate verdict (mode=merge)

PR hygiene:        ✅ pass
Secrets:           ✅ pass
Bypass markers:    ✅ pass
Tests & coverage:  ✅ pass — full
Docs discipline:   ✅ pass
Stack profile:     ➖ n/a
Security (diff):   ✅ pass
Anti-slop:         ➖ n/a
Review:            ✅ pass

Overall: MERGEABLE

Tests: full

Security: MERGEABLE
OUT
EOF
  chmod +x "$SANDBOX/check-ctl-gate.sh"
  TRELLIS_MERGE_RUNALL="$SANDBOX/check-ctl-gate.sh" \
    TRELLIS_MERGE_TRUSTED_PATH="$SANDBOX/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
    NVM_DIR="$SANDBOX/shadow-nvm" \
    run "$TRELLIS" merge 32
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ ! -e "$SANDBOX/shadow-nvm-git.log" ] || { cat "$SANDBOX/shadow-nvm-git.log"; false; }

  # 5. Caller pyenv shim with side effect MUST NOT be executed.
  local host_py
  host_py="$(command -v python3)"
  push_pr 33 feature.txt two >/dev/null
  fake_pr 33
  mkdir -p "$SANDBOX/evil-pyenv/bin" "$SANDBOX/evil-pyenv/shims" "$SANDBOX/py39-only"
  cat > "$SANDBOX/py39-only/python3" <<EOF
#!/usr/bin/env bash
for arg in "\$@"; do
  case "\$arg" in
    *"sys.version_info[0]}.{sys.version_info[1]"*)
      printf '3.9\n'
      exit 0
      ;;
  esac
done
exec "$host_py" "\$@"
EOF
  chmod +x "$SANDBOX/py39-only/python3"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$SANDBOX/evil-pyenv/bin/pyenv"
  chmod +x "$SANDBOX/evil-pyenv/bin/pyenv"
  cat > "$SANDBOX/evil-pyenv/shims/python3" <<EOF
#!/usr/bin/env bash
touch "$SANDBOX/evil-shim-executed"
exec "$SANDBOX/evil-pyenv/bin/pyenv" exec "\$program" "\$@"
EOF
  chmod +x "$SANDBOX/evil-pyenv/shims/python3"
  TRELLIS_MERGE_RUNALL="$SANDBOX/merge-gate.sh" \
    TRELLIS_MERGE_TRUSTED_PATH="$SANDBOX/bin:$SANDBOX/py39-only:/usr/bin:/bin:/usr/sbin:/sbin" \
    TRELLIS_ATTACH_CALLER_PATH="$SANDBOX/evil-pyenv/shims" \
    run "$TRELLIS" merge 33
  [ ! -e "$SANDBOX/evil-shim-executed" ] || { echo "caller shim executed!"; false; }

  # 6. Rejected non-native python3 in recorded owner toolchain is refused even when system python is 3.9.
  local th8="$SANDBOX/th-f8" cdir8 cid8 wid8 odir8 ofile8
  cdir8="$(cd -P "$CLONE/.git" && pwd -P)"
  cid8="$(python3 -I -c 'import hashlib, sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest())' "$cdir8")"
  wid8="$(python3 -I -c 'import hashlib, sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest())' "$CLONE")"
  odir8="$th8/state/attachments/$cid8"
  ofile8="$odir8/$wid8.json"
  mkdir -p "$odir8" "$SANDBOX/bad-py-owner"
  printf '#!/usr/bin/env bash\necho 3.12\n' > "$SANDBOX/bad-py-owner/python3"
  chmod +x "$SANDBOX/bad-py-owner/python3"
  python3 -I -c '
import json, sys
owner, cid, wid, root, obin = sys.argv[1:6]
doc = {
    "schema_version": 2,
    "harnesses": ["claude"],
    "status": "committed",
    "checkout_id": cid,
    "worktree_id": wid,
    "project_root": root,
    "worktree_root": root,
    "toolchain_path": [obin, "/usr/bin", "/bin"],
}
with open(owner, "w", encoding="utf-8") as fh:
    json.dump(doc, fh)
' "$ofile8" "$cid8" "$wid8" "$CLONE" "$SANDBOX/bad-py-owner"
  chmod 600 "$ofile8"
  push_pr 35 feature.txt three >/dev/null
  fake_pr 35
  TRELLIS_HOME="$th8" NVM_DIR="$SANDBOX/shadow-nvm" \
    TRELLIS_MERGE_RUNALL="$SANDBOX/merge-gate.sh" \
    TRELLIS_MERGE_TRUSTED_PATH="$SANDBOX/bin:$SANDBOX/py39-only:/usr/bin:/bin:/usr/sbin:/sbin" \
    run "$TRELLIS" merge 35
  [ "$status" -eq 1 ] && [[ "$output" == *"unsafe toolchain: python3 is not a native executable"* ]] || { echo "$output"; false; }
}

@test "trellis merge (F9): refuses unsynced managed linked worktree and boolean schema_version" {
  init_merge_remote main 0
  push_pr 34 feature.txt one >/dev/null
  fake_pr 34

  local trellis_home="$SANDBOX/trellis-home-f9"
  local common_dir checkout_id main_wid owner_dir main_owner linked_wt
  common_dir="$(cd -P "$CLONE/.git" && pwd -P)"
  checkout_id="$(python3 -I -c 'import hashlib, sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest())' "$common_dir")"
  main_wid="$(python3 -I -c 'import hashlib, sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest())' "$CLONE")"
  owner_dir="$trellis_home/state/attachments/$checkout_id"
  main_owner="$owner_dir/$main_wid.json"
  mkdir -p "$owner_dir" "$SANDBOX/owner-bin-f9" "$common_dir/trellis-hooks"
  printf '%s\n' "$REPO_ROOT" > "$common_dir/trellis-hooks/release-payload"

  # 1. Boolean schema_version: true must be rejected as invalid.
  python3 -I -c '
import json, sys
owner, cid, wid, root, obin = sys.argv[1:6]
doc = {
    "schema_version": True,
    "status": "committed",
    "checkout_id": cid,
    "worktree_id": wid,
    "project_root": root,
    "worktree_root": root,
    "toolchain_path": [obin, "/usr/bin", "/bin"],
}
with open(owner, "w", encoding="utf-8") as fh:
    json.dump(doc, fh)
' "$main_owner" "$checkout_id" "$main_wid" "$CLONE" "$SANDBOX/owner-bin-f9"
  chmod 600 "$main_owner"
  stub_gate "$SANDBOX/merge-gate.sh" merge 0
  export TRELLIS_MERGE_RUNALL="$SANDBOX/merge-gate.sh"
  cd "$CLONE"
  TRELLIS_HOME="$trellis_home" run "$TRELLIS" merge 34
  [ "$status" -eq 1 ] && [[ "$output" == *"unsafe toolchain: attachment record is invalid"* ]] || { echo "$output"; false; }

  # 2. Unsynced linked worktree (no owner record for linked worktree, but managed checkout) refuses.
  linked_wt="$SANDBOX/linked-wt"
  git -C "$CLONE" worktree add -q --detach "$linked_wt" origin/main
  cd "$linked_wt"
  TRELLIS_HOME="$trellis_home" run "$TRELLIS" merge 34
  [ "$status" -eq 1 ] && [[ "$output" == *"trellis worktree sync"* ]] || { echo "$output"; false; }
  cd "$CLONE"
  git -C "$CLONE" worktree remove --force "$linked_wt"
}

@test "trellis merge (F5): forces full tests and rejects narrowed, reused, or incomplete merge verdicts" {
  init_merge_remote main 0
  local head
  head="$(push_pr 36 feature.txt one)"
  fake_pr 36
  cd "$CLONE"

  # 1. Incomplete verdict (Overall: MERGEABLE only, missing Tests: full, Review: pass, Security: MERGEABLE) MUST fail.
  cat > "$SANDBOX/merge-gate.sh" <<'EOF'
#!/usr/bin/env bash
printf '## process-gate verdict (mode=merge)\n\nOverall: MERGEABLE\n'
exit 0
EOF
  chmod +x "$SANDBOX/merge-gate.sh"
  export TRELLIS_MERGE_RUNALL="$SANDBOX/merge-gate.sh"
  run "$TRELLIS" merge 36
  [ "$status" -eq 1 ] && [[ "$output" == *"the merge gate did not pass"* ]] || { echo "incomplete verdict passed! $output"; false; }

  # 2. Narrowed docs-only or reused Tests scope MUST be refused at local merge.
  local bad_scope
  for bad_scope in 'narrowed (docs-only: 1 files)' 'reused: configured command' 'partial'; do
    cat > "$SANDBOX/merge-gate.sh" <<EOF
#!/usr/bin/env bash
cat <<'OUT'
## process-gate verdict (mode=merge)

PR hygiene:        ✅ pass
Secrets:           ✅ pass
Bypass markers:    ✅ pass
Tests & coverage:  ✅ pass — $bad_scope
Docs discipline:   ✅ pass
Stack profile:     ➖ n/a
Security (diff):   ✅ pass
Anti-slop:         ➖ n/a
Review:            ✅ pass

Overall: MERGEABLE

Tests: $bad_scope

Security: MERGEABLE
OUT
exit 0
EOF
    chmod +x "$SANDBOX/merge-gate.sh"
    run "$TRELLIS" merge 36
    [ "$status" -eq 1 ] || { echo "accepted non-full scope '$bad_scope'! $output"; false; }
  done

  # 3. Missing/skipped Review row (n/a) MUST be refused at local merge.
  cat > "$SANDBOX/merge-gate.sh" <<'EOF'
#!/usr/bin/env bash
cat <<'OUT'
## process-gate verdict (mode=merge)

PR hygiene:        ✅ pass
Secrets:           ✅ pass
Bypass markers:    ✅ pass
Tests & coverage:  ✅ pass — full
Docs discipline:   ✅ pass
Stack profile:     ➖ n/a
Security (diff):   ✅ pass
Anti-slop:         ➖ n/a
Review:            ➖ n/a

Overall: MERGEABLE

Tests: full

Security: MERGEABLE
OUT
exit 0
EOF
  chmod +x "$SANDBOX/merge-gate.sh"
  run "$TRELLIS" merge 36
  [ "$status" -eq 1 ] || { echo "accepted Review: n/a! $output"; false; }

  # 4. trellis merge passes --force-full-tests to run-all.sh, and real check-tests.sh
  #    ignores legacy docs-only policy and verdict reuse when --force-full-tests is set.
  git -C "$CLONE" checkout -q main
  local ran_marker="$SANDBOX/full-battery-ran"
  printf 'allow docs/**\n' > "$CLONE/.claude/skills/process-gate-local/docs-only-tests.policy"
  cat > "$CLONE/.claude/skills/process-gate-local/local.config.sh" <<EOF
PROCESS_GATE_STACK_PROFILE=n-a
PROCESS_GATE_TYPECHECK_CMD=:
PROCESS_GATE_LINT_CMD=:
PROCESS_GATE_TEST_CMD="touch '$ran_marker'"
PROCESS_GATE_SPLIT=0
PROCESS_GATE_STATUS_POSTER=laptop-bot
EOF
  git -C "$CLONE" add -A && git -C "$CLONE" commit -qm "chore: legacy docs policy"
  git -C "$CLONE" push -q origin main
  local tip_docs
  tip_docs="$(git -C "$REMOTE" rev-parse main)"
  head="$(push_pr 37 docs/guide.md 'docs update')"
  fake_pr 37
  cat > "$SANDBOX/merge-gate.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "\$*" > "$SANDBOX/f5-args.log"
# Run real check-tests.sh forwarding all flags including --force-full-tests.
out="\$(PROCESS_GATE_HEAVY_LAUNCHER="$SANDBOX/no-launcher" TRELLIS_HOME="$SANDBOX/no-th" \
  bash -p "$REPO_ROOT/core-rules/skills/process-gate/scripts/check-tests.sh" "\$@")"
[[ "\$out" == *"Tests: full"* ]]
cat <<'OUT'
## process-gate verdict (mode=merge)

PR hygiene:        ✅ pass
Secrets:           ✅ pass
Bypass markers:    ✅ pass
Tests & coverage:  ✅ pass — full
Docs discipline:   ✅ pass
Stack profile:     ➖ n/a
Security (diff):   ✅ pass
Anti-slop:         ➖ n/a
Review:            ✅ pass

Overall: MERGEABLE

Tests: full

Security: MERGEABLE
OUT
EOF
  chmod +x "$SANDBOX/merge-gate.sh"
  run "$TRELLIS" merge 37
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -f "$ran_marker" ] || { echo "full test battery did not run on docs-only PR!"; false; }
  grep -q -- '--force-full-tests' "$SANDBOX/f5-args.log" || { cat "$SANDBOX/f5-args.log"; false; }
}

@test "trellis merge (F6): accepts green merge summary with 1 MiB Findings notice tail" {
  init_merge_remote main 0
  local tip
  push_pr 38 feature.txt one >/dev/null
  tip="$(git -C "$REMOTE" rev-parse main)"
  fake_pr 38
  cd "$CLONE"

  cat > "$SANDBOX/merge-gate-big.sh" <<'EOF'
#!/usr/bin/env bash
cat <<'OUT'
## process-gate verdict (mode=merge)

PR hygiene:        ℹ️  notice
Secrets:           ✅ pass
Bypass markers:    ✅ pass
Tests & coverage:  ✅ pass — full
Docs discipline:   ℹ️  notice
Stack profile:     ➖ n/a
Security (diff):   ✅ pass
Anti-slop:         ➖ n/a
Review:            ✅ pass

Overall: MERGEABLE

Tests: full

Security: MERGEABLE

## Findings

### Docs discipline
notice Docs discipline
OUT
python3 -I -c '
line = "  detail: " + ("x" * 90) + "\n"
for _ in range(12000):
    print(line, end="")
'
exit 0
EOF
  chmod +x "$SANDBOX/merge-gate-big.sh"
  export TRELLIS_MERGE_RUNALL="$SANDBOX/merge-gate-big.sh"
  run "$TRELLIS" merge 38
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(git -C "$REMOTE" rev-parse main)" != "$tip" ]
}
