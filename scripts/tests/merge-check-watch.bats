#!/usr/bin/env bats
# Tests for scripts/merge-check-watch.sh and systemd user unit template (Spec 087 W15 T47, SC-16).

REPO_ROOT="$(CDPATH='' cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
WATCH_SCRIPT="$REPO_ROOT/scripts/merge-check-watch.sh"
UNIT_TEMPLATE="$REPO_ROOT/core-rules/templates/trellis-merge-check-watch.service"

setup() {
  SANDBOX="$(cd "$BATS_TEST_TMPDIR" && pwd -P)"
  export HOME="$SANDBOX/home" TMPDIR="$SANDBOX/tmp"
  export GIT_CONFIG_GLOBAL="$HOME/.gitconfig" GIT_CONFIG_NOSYSTEM=1
  mkdir -p "$HOME" "$TMPDIR" "$SANDBOX/bin" "$SANDBOX/state" "$SANDBOX/api"
  git config --global user.email "watch@example.invalid"
  git config --global user.name "watch-test"
  git config --global init.defaultBranch main

  export FAKE_GH_DEFAULT_BRANCH="main"
  export FAKE_GH_NWO="acme/widget"
  export FAKE_GH_USER="Zireael26"
  export FAKE_PRS_JSON="$SANDBOX/api/prs.json"
  export FAKE_STATUS_DB="$SANDBOX/api/statuses.jsonl"
  printf '[]\n' > "$FAKE_PRS_JSON"
  : > "$FAKE_STATUS_DB"

  cat > "$SANDBOX/bin/gh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "repo" ] && [ "${2:-}" = "view" ]; then
  if [[ "$*" == *"defaultBranchRef"* ]]; then
    printf '%s\n' "$FAKE_GH_DEFAULT_BRANCH"
    exit 0
  fi
  if [[ "$*" == *"nameWithOwner"* ]]; then
    printf '%s\n' "$FAKE_GH_NWO"
    exit 0
  fi
fi
if [ "${1:-}" = "pr" ] && [ "${2:-}" = "list" ]; then
  [ "${FAKE_GH_PR_LIST_FAIL:-0}" != "1" ] || exit 1
  jq_expr=""
  while [ "$#" -gt 0 ]; do
    if [ "$1" = "--jq" ]; then jq_expr="$2"; shift 2; else shift; fi
  done
  if [ -n "$jq_expr" ]; then
    jq -r "$jq_expr" "$FAKE_PRS_JSON"
  else
    cat "$FAKE_PRS_JSON"
  fi
  exit 0
fi
if [ "${1:-}" = "api" ]; then
  shift
  paginate=0
  if [ "${1:-}" = "--paginate" ]; then paginate=1; shift; fi
  endpoint="${1:-}"; shift || true
  if [ "$endpoint" = "user" ]; then
    printf '%s\n' "${FAKE_GH_USER:-}"
    exit 0
  fi
  if [[ "$endpoint" == repos/*/commits/*/statuses ]]; then
    sha="${endpoint%/statuses}"
    sha="${sha##*/}"
    python3 -I -c '
import json, sys
db, sha = sys.argv[1], sys.argv[2]
rows = []
with open(db, encoding="utf-8") as fh:
    for line in fh:
        if not line.strip(): continue
        r = json.loads(line)
        if r["sha"] == sha:
            rows.append(r)
# GitHub returns statuses newest first!
rows.reverse()
print(json.dumps(rows))
' "$FAKE_STATUS_DB" "$sha"
    exit 0
  fi
  if [[ "$endpoint" == repos/*/statuses/* ]]; then
    sha="${endpoint##*/}"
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
import json, os, sys
db, sha, st, ctx, desc = sys.argv[1:]
login = os.environ.get("FAKE_STATUS_CREATOR") or os.environ.get("FAKE_GH_USER") or "Zireael26"
with open(db, "a", encoding="utf-8") as fh:
    fh.write(json.dumps({"sha": sha, "state": st, "context": ctx, "description": desc, "creator": {"login": login}}) + "\n")
' "$FAKE_STATUS_DB" "$sha" "$state" "$context" "$desc"
    printf '{"state":"%s"}\n' "$state"
    exit 0
  fi
fi
exit 1
SH
  chmod +x "$SANDBOX/bin/gh"
  export PATH="$SANDBOX/bin:$PATH"

  export PRODUCER_RUNS="$SANDBOX/api/producer-runs.log"
  : > "$PRODUCER_RUNS"
  cat > "$SANDBOX/bin/fake-merge-check.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
repo="" pr="" head=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --repo) repo="$2"; shift 2 ;;
    --pr) pr="$2"; shift 2 ;;
    --head) head="$2"; shift 2 ;;
    --receipt-dir) shift 2 ;;
    *) shift ;;
  esac
done
printf 'pr=%s head=%s\n' "$pr" "$head" >> "$PRODUCER_RUNS"
if [ "${FAKE_PRODUCER_NO_POST:-0}" = "1" ]; then
  exit 1
fi
def_tip="$(git -C "$repo" rev-parse "refs/remotes/origin/$FAKE_GH_DEFAULT_BRANCH")"
(cd "$repo" && gh api "repos/$FAKE_GH_NWO/statuses/$head" -f state=success -f context=trellis/merge-check -f "description=checks green, Tests: full (base $def_tip)" >/dev/null)
(cd "$repo" && gh api "repos/$FAKE_GH_NWO/statuses/$head" -f state=success -f context=trellis/security -f "description=security green (base $def_tip)" >/dev/null)
SH
  chmod +x "$SANDBOX/bin/fake-merge-check.sh"
  export TRELLIS_MERGE_CHECK_BIN="$SANDBOX/bin/fake-merge-check.sh"
}

init_watch_repo() {
  local def_branch="${1:-main}"
  REMOTE="$SANDBOX/remote.git"
  CLONE="$SANDBOX/clone"
  git init -q --bare -b "$def_branch" "$REMOTE"
  git clone -q "$REMOTE" "$CLONE"
  git -C "$CLONE" checkout -q -b "$def_branch"
  mkdir -p "$CLONE/.claude/skills/process-gate-local"
  cat > "$CLONE/.claude/skills/process-gate-local/local.config.sh" <<'EOF'
PROCESS_GATE_SPLIT=1
PROCESS_GATE_STATUS_POSTER="Zireael26"
PROCESS_GATE_STACK_PROFILE=n-a
EOF
  printf 'v1\n' > "$CLONE/file.txt"
  git -C "$CLONE" add -A
  git -C "$CLONE" commit -qm "chore: init"
  git -C "$CLONE" push -q -u origin "$def_branch"
  git -C "$REMOTE" symbolic-ref HEAD "refs/heads/$def_branch"
  export FAKE_GH_DEFAULT_BRANCH="$def_branch"
}

@test "systemd user unit template: present and references merge-check-watch.sh and toolchain PATH settings" {
  [ -f "$UNIT_TEMPLATE" ]
  grep -Fq 'ExecStart=/bin/bash __TRELLIS_REPO_ROOT__/scripts/merge-check-watch.sh' "$UNIT_TEMPLATE"
  grep -Fq 'Environment="HUSKY=0"' "$UNIT_TEMPLATE"
  grep -Fq '%h/.local/share/pnpm:%h/.bun/bin:%h/.cargo/bin' "$UNIT_TEMPLATE"
  grep -Fq 'EnvironmentFile=-%h/.config/trellis/merge-check-watch.env' "$UNIT_TEMPLATE"
}

@test "merge-check-watch.sh: queues producer for unstatused PR, skips once current, and only marks behind when default branch moves" {
  init_watch_repo "feat/slice-1-contracts"
  local tip1 tip2 pr_head1 pr_head2
  tip1="$(git -C "$REMOTE" rev-parse refs/heads/feat/slice-1-contracts)"

  # Open PR #10 based on default branch.
  git -C "$CLONE" checkout -q -b feat/pr-10
  printf 'pr10\n' > "$CLONE/pr10.txt"
  git -C "$CLONE" add pr10.txt
  git -C "$CLONE" commit -qm "feat: pr 10"
  pr_head1="$(git -C "$CLONE" rev-parse HEAD)"
  git -C "$CLONE" push -q origin "HEAD:refs/pull/10/head"

  cat > "$FAKE_PRS_JSON" <<EOF
[
  {"number": 10, "headRefOid": "$pr_head1", "baseRefName": "feat/slice-1-contracts", "isDraft": false},
  {"number": 11, "headRefOid": "$pr_head1", "baseRefName": "feat/slice-1-contracts", "isDraft": true}
]
EOF

  # 1. First poll queues producer for PR #10 (skips draft PR #11).
  run "$WATCH_SCRIPT" --once --repo "$CLONE" --state-dir "$SANDBOX/state"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(cat "$PRODUCER_RUNS")" = "pr=10 head=$pr_head1" ]

  # 2. Second poll with no changes sees current statuses naming tip1 -> does not re-run producer.
  run "$WATCH_SCRIPT" --once --repo "$CLONE" --state-dir "$SANDBOX/state"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(wc -l < "$PRODUCER_RUNS" | tr -d ' ')" -eq 1 ]

  # 3. Advance the default branch on origin -> PR #10 is now behind tip2.
  #    Watcher MUST ONLY mark PR #10 as `behind feat/slice-1-contracts <tip2>`
  #    on both contexts WITHOUT running merge-check.sh!
  git -C "$CLONE" checkout -q feat/slice-1-contracts
  printf 'v2\n' >> "$CLONE/file.txt"
  git -C "$CLONE" commit -am "feat: advance default"
  git -C "$CLONE" push -q origin feat/slice-1-contracts
  tip2="$(git -C "$REMOTE" rev-parse refs/heads/feat/slice-1-contracts)"

  run "$WATCH_SCRIPT" --once --repo "$CLONE" --state-dir "$SANDBOX/state"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  # Producer still only ran once (not called for behind PR!).
  [ "$(wc -l < "$PRODUCER_RUNS" | tr -d ' ')" -eq 1 ]

  # Newest status on pr_head1 for both contexts is now `failure` "behind feat/slice-1-contracts <tip2>".
  run python3 -I -c '
import json, sys
db, sha, tip2 = sys.argv[1:]
rows = [json.loads(line) for line in open(db, encoding="utf-8") if json.loads(line)["sha"] == sha]
rows.reverse()
latest = {}
for r in rows:
    if r["context"] not in latest:
        latest[r["context"]] = r
for ctx in ("trellis/merge-check", "trellis/security"):
    assert latest[ctx]["state"] == "failure", latest
    assert latest[ctx]["description"] == f"behind feat/slice-1-contracts {tip2}", latest
' "$FAKE_STATUS_DB" "$pr_head1" "$tip2"
  [ "$status" -eq 0 ] || { echo "$output"; false; }

  # Another poll while still behind does not re-post or run producer.
  local status_lines_before
  status_lines_before="$(wc -l < "$FAKE_STATUS_DB" | tr -d ' ')"
  run "$WATCH_SCRIPT" --once --repo "$CLONE" --state-dir "$SANDBOX/state"
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$FAKE_STATUS_DB" | tr -d ' ')" -eq "$status_lines_before" ]
  [ "$(wc -l < "$PRODUCER_RUNS" | tr -d ' ')" -eq 1 ]

  # 4. Branch merges new default tip -> watcher runs producer for pr_head2!
  git -C "$CLONE" checkout -q feat/pr-10
  git -C "$CLONE" merge -q --no-edit feat/slice-1-contracts
  pr_head2="$(git -C "$CLONE" rev-parse HEAD)"
  git -C "$CLONE" push -q -f origin "HEAD:refs/pull/10/head"
  cat > "$FAKE_PRS_JSON" <<EOF
[{"number": 10, "headRefOid": "$pr_head2", "baseRefName": "feat/slice-1-contracts", "isDraft": false}]
EOF

  run "$WATCH_SCRIPT" --once --repo "$CLONE" --state-dir "$SANDBOX/state"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(wc -l < "$PRODUCER_RUNS" | tr -d ' ')" -eq 2 ]
  [ "$(tail -n 1 "$PRODUCER_RUNS")" = "pr=10 head=$pr_head2" ]
}

@test "merge-check-watch.sh: fires 60-minute alert once when a PR head waits over 60 minutes without status" {
  init_watch_repo "main"
  git -C "$CLONE" checkout -q -b feat/stuck-pr
  printf 'stuck\n' > "$CLONE/stuck.txt"
  git -C "$CLONE" add stuck.txt
  git -C "$CLONE" commit -qm "feat: stuck pr"
  local stuck_head
  stuck_head="$(git -C "$CLONE" rev-parse HEAD)"
  git -C "$CLONE" push -q origin "HEAD:refs/pull/99/head"

  cat > "$FAKE_PRS_JSON" <<EOF
[{"number": 99, "headRefOid": "$stuck_head", "baseRefName": "main", "isDraft": false}]
EOF

  export FAKE_PRODUCER_NO_POST=1
  local hook_mark="$SANDBOX/alert-hook.txt"

  # t=1000: first seen, no alert yet.
  TRELLIS_NOW_EPOCH=1000 run "$WATCH_SCRIPT" --once --repo "$CLONE" --state-dir "$SANDBOX/state" \
    --alert-minutes 60 --alert-cmd "printf '%s\n' \"\$TRELLIS_ALERT_PR:\$TRELLIS_ALERT_MINUTES\" >> '$hook_mark'"
  [ "$status" -eq 0 ]
  [ ! -f "$hook_mark" ]

  # t=1000 + 61*60 = 4660: waited 61m >= 60m -> alert fires!
  TRELLIS_NOW_EPOCH=4660 run "$WATCH_SCRIPT" --once --repo "$CLONE" --state-dir "$SANDBOX/state" \
    --alert-minutes 60 --alert-cmd "printf '%s\n' \"\$TRELLIS_ALERT_PR:\$TRELLIS_ALERT_MINUTES\" >> '$hook_mark'"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ALERT: merge-check-watch: acme/widget PR #99"* ]] || { echo "$output"; false; }
  [ "$(cat "$hook_mark")" = "99:61" ]
  [ -f "$SANDBOX/state/alerts/alerts.log" ]

  # t=5000: subsequent poll does not spam duplicate alert for the same (PR, head, base).
  TRELLIS_NOW_EPOCH=5000 run "$WATCH_SCRIPT" --once --repo "$CLONE" --state-dir "$SANDBOX/state" \
    --alert-minutes 60 --alert-cmd "printf '%s\n' \"\$TRELLIS_ALERT_PR:\$TRELLIS_ALERT_MINUTES\" >> '$hook_mark'"
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$hook_mark" | tr -d ' ')" -eq 1 ]
}

@test "merge-check-watch.sh (M-B): bounds hung jobs and alerts on early-return repo poll outages" {
  init_watch_repo "main"
  git -C "$CLONE" checkout -q -b feat/hung-pr
  printf 'hung\n' > "$CLONE/hung.txt"
  git -C "$CLONE" add hung.txt
  git -C "$CLONE" commit -qm "feat: hung pr"
  local hung_head
  hung_head="$(git -C "$CLONE" rev-parse HEAD)"
  git -C "$CLONE" push -q origin "HEAD:refs/pull/55/head"
  cat > "$FAKE_PRS_JSON" <<EOF
[{"number": 55, "headRefOid": "$hung_head", "baseRefName": "main", "isDraft": false}]
EOF

  # 1. Hung producer job is killed by --job-timeout.
  cat > "$SANDBOX/bin/hung-producer.sh" <<'SH'
#!/usr/bin/env bash
sleep 30
SH
  chmod +x "$SANDBOX/bin/hung-producer.sh"
  local t0=$SECONDS el
  TRELLIS_MERGE_CHECK_BIN="$SANDBOX/bin/hung-producer.sh" run "$WATCH_SCRIPT" --once --repo "$CLONE" \
    --state-dir "$SANDBOX/state" --job-timeout 1
  el=$((SECONDS - t0))
  [ "$status" -eq 0 ]
  [ "$el" -le 8 ] || { echo "watcher hung for ${el}s"; false; }
  [[ "$output" == *"merge-check timed out after 1s"* ]] || { echo "$output"; false; }

  # 2. Early-return failure (gh pr list failing, e.g. expired auth) logs error and triggers per-repo heartbeat alert past 60m!
  local outage_hook="$SANDBOX/outage-alert.txt"
  rm -rf "$SANDBOX/state/watch" "$SANDBOX/state/alerts"
  mkdir -p "$SANDBOX/state/watch" "$SANDBOX/state/alerts"

  FAKE_GH_PR_LIST_FAIL=1 TRELLIS_NOW_EPOCH=1000 run "$WATCH_SCRIPT" --once --repo "$CLONE" \
    --state-dir "$SANDBOX/state" --alert-minutes 60 \
    --alert-cmd "printf '%s\n' \"\$TRELLIS_ALERT_REPO:\$TRELLIS_ALERT_MINUTES\" >> '$outage_hook'"
  [ "$status" -eq 0 ]
  [[ "$output" == *"poll error for acme/widget: gh pr list failed"* ]] || { echo "$output"; false; }
  [ ! -f "$outage_hook" ]

  FAKE_GH_PR_LIST_FAIL=1 TRELLIS_NOW_EPOCH=4660 run "$WATCH_SCRIPT" --once --repo "$CLONE" \
    --state-dir "$SANDBOX/state" --alert-minutes 60 \
    --alert-cmd "printf '%s\n' \"\$TRELLIS_ALERT_REPO:\$TRELLIS_ALERT_MINUTES\" >> '$outage_hook'"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ALERT: merge-check-watch: repo acme/widget poll outage for 61m"* ]] || { echo "$output"; false; }
  [ "$(cat "$outage_hook")" = "acme/widget:61" ]
}

@test "merge-check-watch.sh (L-A): ignores statuses posted by another creator.login and re-runs producer" {
  init_watch_repo "main"
  git -C "$CLONE" checkout -q main
  printf 'PROCESS_GATE_STATUS_POSTER="Zireael26"\n' >> "$CLONE/.claude/skills/process-gate-local/local.config.sh"
  git -C "$CLONE" commit -am "chore: configure poster"
  git -C "$CLONE" push -q origin main
  local tip pr_head
  tip="$(git -C "$REMOTE" rev-parse refs/heads/main)"

  git -C "$CLONE" checkout -q -b feat/pr-poster
  printf 'poster\n' > "$CLONE/poster.txt"
  git -C "$CLONE" add poster.txt
  git -C "$CLONE" commit -qm "feat: poster check"
  pr_head="$(git -C "$CLONE" rev-parse HEAD)"
  git -C "$CLONE" push -q origin "HEAD:refs/pull/77/head"
  cat > "$FAKE_PRS_JSON" <<EOF
[{"number": 77, "headRefOid": "$pr_head", "baseRefName": "main", "isDraft": false}]
EOF

  # Seed spoofed green statuses from another login ("rogue-bot") naming the exact tip!
  FAKE_STATUS_CREATOR="rogue-bot" gh api "repos/acme/widget/statuses/$pr_head" \
    -f state=success -f context=trellis/merge-check -f "description=checks green, Tests: full (base $tip)" >/dev/null
  FAKE_STATUS_CREATOR="rogue-bot" gh api "repos/acme/widget/statuses/$pr_head" \
    -f state=success -f context=trellis/security -f "description=security green (base $tip)" >/dev/null

  # Watcher refuses to treat rogue-bot's statuses as current and runs the real producer (Zireael26)!
  run "$WATCH_SCRIPT" --once --repo "$CLONE" --state-dir "$SANDBOX/state"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(cat "$PRODUCER_RUNS")" = "pr=77 head=$pr_head" ]

  # Next poll sees Zireael26's statuses -> skips!
  run "$WATCH_SCRIPT" --once --repo "$CLONE" --state-dir "$SANDBOX/state"
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$PRODUCER_RUNS" | tr -d ' ')" -eq 1 ]
}

@test "merge-check-watch.sh (L-E, L-F): filters PR baseRefName safely via jq --arg even with quotes and writes no dead .tip file" {
  local weird_branch='feat/quote"branch'
  init_watch_repo "$weird_branch"
  git -C "$CLONE" checkout -q -b feat/pr-quote
  printf 'q\n' > "$CLONE/q.txt"
  git -C "$CLONE" add q.txt
  git -C "$CLONE" commit -qm "feat: quote test"
  local pr_head
  pr_head="$(git -C "$CLONE" rev-parse HEAD)"
  git -C "$CLONE" push -q origin "HEAD:refs/pull/81/head"

  python3 -I -c '
import json, sys
out, head, base = sys.argv[1:]
with open(out, "w", encoding="utf-8") as fh:
    json.dump([{"number": 81, "headRefOid": head, "baseRefName": base, "isDraft": false if False else False}], fh)
' "$FAKE_PRS_JSON" "$pr_head" "$weird_branch"

  run "$WATCH_SCRIPT" --once --repo "$CLONE" --state-dir "$SANDBOX/state"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(cat "$PRODUCER_RUNS")" = "pr=81 head=$pr_head" ]
  [ -z "$(find "$SANDBOX/state/watch" -name '*.tip' -print -quit)" ]
}

@test "merge-check-watch.sh (N-1 / O1): timed-out real merge-check kills inner process group, removes worktree, posts timeout failure, and does not re-run next cycle" {
  # Extend fake gh to support `gh pr view` used by real merge-check.sh!
  cat > "$SANDBOX/bin/gh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "repo" ] && [ "${2:-}" = "view" ]; then
  if [[ "$*" == *"defaultBranchRef"* ]]; then printf '%s\n' "$FAKE_GH_DEFAULT_BRANCH"; exit 0; fi
  if [[ "$*" == *"nameWithOwner"* ]]; then printf '%s\n' "$FAKE_GH_NWO"; exit 0; fi
fi
if [ "${1:-}" = "pr" ] && [ "${2:-}" = "list" ]; then
  cat "$FAKE_PRS_JSON"
  exit 0
fi
if [ "${1:-}" = "pr" ] && [ "${2:-}" = "view" ]; then
  pr_n="${3:-}"
  jq -c --arg n "$pr_n" '.[] | select((.number | tostring) == $n) | {state: "OPEN", isDraft: .isDraft, baseRefName: .baseRefName, headRefOid: .headRefOid}' "$FAKE_PRS_JSON"
  exit 0
fi
if [ "${1:-}" = "api" ]; then
  shift
  if [ "${1:-}" = "--paginate" ]; then shift; fi
  endpoint="${1:-}"; shift || true
  if [ "$endpoint" = "user" ]; then printf '%s\n' "${FAKE_GH_USER:-Zireael26}"; exit 0; fi
  if [[ "$endpoint" == repos/*/commits/*/statuses ]]; then
    sha="${endpoint%/statuses}"; sha="${sha##*/}"
    python3 -I -c '
import json, sys
db, sha = sys.argv[1], sys.argv[2]
rows = [json.loads(l) for l in open(db, encoding="utf-8") if l.strip() and json.loads(l)["sha"] == sha]
rows.reverse()
print(json.dumps(rows))
' "$FAKE_STATUS_DB" "$sha"
    exit 0
  fi
  if [[ "$endpoint" == repos/*/statuses/* ]]; then
    sha="${endpoint##*/}"
    state="" context="" desc=""
    while [ "$#" -gt 0 ]; do
      case "$1" in
        -f)
          kv="$2"; shift 2
          case "$kv" in
            state=*) state="${kv#state=}" ;;
            context=*) context="${kv#context=}" ;;
            description=*) desc="${kv#description=}" ;;
          esac ;;
        *) shift ;;
      esac
    done
    python3 -I -c '
import json, os, sys
db, sha, st, ctx, desc = sys.argv[1:]
login = os.environ.get("FAKE_GH_USER") or "Zireael26"
with open(db, "a", encoding="utf-8") as fh:
    fh.write(json.dumps({"sha": sha, "state": st, "context": ctx, "description": desc, "creator": {"login": login}}) + "\n")
' "$FAKE_STATUS_DB" "$sha" "$state" "$context" "$desc"
    printf '{"state":"%s"}\n' "$state"
    exit 0
  fi
fi
exit 1
SH
  chmod +x "$SANDBOX/bin/gh"

  init_watch_repo "main"
  local sleep_token="trellis-n1-sleep-$$-$RANDOM"
  local run_counter="$SANDBOX/n1-setup-runs.log"
  : > "$run_counter"
  cat > "$SANDBOX/n1-slow-setup.sh" <<EOF
#!/usr/bin/env bash
echo ran >> '$run_counter'
exec -a "$sleep_token" sleep 300
EOF
  chmod +x "$SANDBOX/n1-slow-setup.sh"

  git -C "$CLONE" checkout -q main
  cat > "$CLONE/.claude/skills/process-gate-local/local.config.sh" <<EOF
PROCESS_GATE_SPLIT=1
PROCESS_GATE_STATUS_POSTER="Zireael26"
PROCESS_GATE_STACK_PROFILE=n-a
PROCESS_GATE_SETUP_TIMEOUT=600
PROCESS_GATE_SETUP_CMD="bash $SANDBOX/n1-slow-setup.sh"
EOF
  git -C "$CLONE" commit -am "chore: slow setup exceeding watcher job timeout"
  git -C "$CLONE" push -q origin main
  local def_tip pr_head
  def_tip="$(git -C "$REMOTE" rev-parse refs/heads/main)"

  git -C "$CLONE" checkout -q -b feat/n1-timeout
  printf 'n1\n' > "$CLONE/n1.txt"
  git -C "$CLONE" add n1.txt
  git -C "$CLONE" commit -qm "feat: n1 pr"
  pr_head="$(git -C "$CLONE" rev-parse HEAD)"
  git -C "$CLONE" push -q origin "HEAD:refs/pull/9/head"

  cat > "$FAKE_PRS_JSON" <<EOF
[{"number": 9, "headRefOid": "$pr_head", "baseRefName": "main", "isDraft": false}]
EOF

  # Also plant a stale dead-watcher worktree directory before startup to verify dead-PID cleanup.
  mkdir -p "$SANDBOX/state/worktrees/wt-acme_widget-pr9-watch-99999999-1-stale"

  # Run watcher against REAL merge-check.sh (via wrapper passing --no-slot so we test merge-check.sh directly under --job-timeout 30)!
  # The job must reach the setup command before the cap: on a busy host 2 s is not enough.
  cat > "$SANDBOX/bin/real-mc-noslot.sh" <<EOF
#!/usr/bin/env bash
exec '$REPO_ROOT/scripts/merge-check.sh' --no-slot "\$@"
EOF
  chmod +x "$SANDBOX/bin/real-mc-noslot.sh"

  TRELLIS_MERGE_CHECK_BIN="$SANDBOX/bin/real-mc-noslot.sh" run "$WATCH_SCRIPT" --once --repo "$CLONE" \
    --state-dir "$SANDBOX/state" --job-timeout 30
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"merge-check timed out after 30s"* ]] || { echo "$output"; false; }

  # 1. No surviving inner process!
  ! pgrep -f "$sleep_token" >/dev/null 2>&1 || {
    pkill -9 -f "$sleep_token" 2>/dev/null || true
    echo "inner setup process survived watcher job timeout!"
    false
  }

  # 2. No leftover worktree dir or registered git worktree!
  [ -z "$(ls -A "$SANDBOX/state/worktrees")" ] || { ls -la "$SANDBOX/state/worktrees"; false; }
  [ "$(git -C "$CLONE" worktree list --porcelain | grep -c '^worktree ')" -eq 1 ] || {
    git -C "$CLONE" worktree list
    false
  }

  # 3. Both contexts posted `failure` with `could not run: timeout (base <40-char-tip>)`!
  run python3 -I -c '
import json, sys
db, sha, tip = sys.argv[1:]
rows = [json.loads(l) for l in open(db, encoding="utf-8") if l.strip() and json.loads(l)["sha"] == sha]
rows.reverse()
latest = {}
for r in rows:
    if r["context"] not in latest:
        latest[r["context"]] = r
for ctx in ("trellis/merge-check", "trellis/security"):
    assert latest[ctx]["state"] == "failure", latest
    assert latest[ctx]["description"] == f"could not run: timeout (base {tip})", latest
' "$FAKE_STATUS_DB" "$pr_head" "$def_tip"
  [ "$status" -eq 0 ] || { echo "$output"; false; }

  # 4. Next `--once` poll sees terminal timeout failure naming def_tip and does NOT re-run the head!
  [ "$(wc -l < "$run_counter" | tr -d ' ')" -eq 1 ]
  TRELLIS_MERGE_CHECK_BIN="$SANDBOX/bin/real-mc-noslot.sh" run "$WATCH_SCRIPT" --once --repo "$CLONE" \
    --state-dir "$SANDBOX/state" --job-timeout 30
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(wc -l < "$run_counter" | tr -d ' ')" -eq 1 ]
}

@test "merge-check-watch.sh (N-4): startup and timeout worktree cleanups are scoped to repo + run-marker and preserve live or direct worktrees" {
  init_watch_repo "main"
  git -C "$CLONE" checkout -q -b feat/n4
  printf 'n4\n' > "$CLONE/n4.txt"
  git -C "$CLONE" add n4.txt
  git -C "$CLONE" commit -qm "feat: n4"
  local pr_head
  pr_head="$(git -C "$CLONE" rev-parse HEAD)"
  git -C "$CLONE" push -q origin "HEAD:refs/pull/9/head"
  cat > "$FAKE_PRS_JSON" <<EOF
[{"number": 9, "headRefOid": "$pr_head", "baseRefName": "main", "isDraft": false}]
EOF

  # Spawn a live bystander process to own a live-watcher worktree.
  sleep 30 &
  local live_pid=$!

  local direct_wt="$SANDBOX/state/worktrees/wt-acme_widget-pr9-direct-1234-100-keep"
  local other_repo_wt="$SANDBOX/state/worktrees/wt-other_repo-pr9-watch-${live_pid}-1-keep"
  local live_same_pr_wt="$SANDBOX/state/worktrees/wt-acme_widget-pr9-watch-${live_pid}-2-keep"
  local dead_wt="$SANDBOX/state/worktrees/wt-acme_widget-pr9-watch-99999998-1-drop"
  mkdir -p "$direct_wt" "$other_repo_wt" "$live_same_pr_wt" "$dead_wt"

  # Producer creates its own run-marker worktree and hangs past --job-timeout 1!
  cat > "$SANDBOX/bin/n4-hung-mc.sh" <<'SH'
#!/usr/bin/env bash
marker="" rdir="" pr=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --run-marker) marker="$2"; shift 2 ;;
    --receipt-dir) rdir="$2"; shift 2 ;;
    --pr) pr="$2"; shift 2 ;;
    *) shift ;;
  esac
done
mkdir -p "$rdir/worktrees/wt-acme_widget-pr${pr}-${marker}-own"
sleep 30
SH
  chmod +x "$SANDBOX/bin/n4-hung-mc.sh"

  TRELLIS_MERGE_CHECK_BIN="$SANDBOX/bin/n4-hung-mc.sh" run "$WATCH_SCRIPT" --once --repo "$CLONE" \
    --state-dir "$SANDBOX/state" --job-timeout 1
  kill -9 "$live_pid" 2>/dev/null || true
  wait "$live_pid" 2>/dev/null || true

  [ "$status" -eq 0 ] || { echo "$output"; false; }
  # Dead-watcher worktree and timed-out own run-marker worktree were removed:
  [ ! -d "$dead_wt" ] || { echo "dead watcher worktree was not pruned"; false; }
  [ -z "$(find "$SANDBOX/state/worktrees" -name '*-own' -print -quit)" ] || { echo "timed-out run worktree remained"; false; }
  # Direct run worktree, other repo worktree, and live watcher worktree on the SAME PR# survived!
  [ -d "$direct_wt" ] || { echo "direct merge-check worktree was wiped!"; false; }
  [ -d "$other_repo_wt" ] || { echo "other repo worktree was wiped!"; false; }
  [ -d "$live_same_pr_wt" ] || { echo "live watcher worktree on same PR was wiped!"; false; }
}

@test "merge-check-watch.sh (Option A / I-8): refuses to run or post statuses when PROCESS_GATE_SPLIT=1 lacks PROCESS_GATE_STATUS_POSTER, while allowing pre-flip SPLIT=0" {
  init_watch_repo "main"
  git -C "$CLONE" checkout -q main
  cat > "$CLONE/.claude/skills/process-gate-local/local.config.sh" <<'EOF'
PROCESS_GATE_SPLIT=1
PROCESS_GATE_STACK_PROFILE=n-a
EOF
  git -C "$CLONE" commit -am "chore: split=1 without poster"
  git -C "$CLONE" push -q origin main

  git -C "$CLONE" checkout -q -b feat/pr-noposter
  printf 'np\n' > "$CLONE/np.txt"
  git -C "$CLONE" add np.txt
  git -C "$CLONE" commit -qm "feat: no poster"
  local pr_head
  pr_head="$(git -C "$CLONE" rev-parse HEAD)"
  git -C "$CLONE" push -q origin "HEAD:refs/pull/61/head"
  cat > "$FAKE_PRS_JSON" <<EOF
[{"number": 61, "headRefOid": "$pr_head", "baseRefName": "main", "isDraft": false}]
EOF

  # 1. SPLIT=1 without PROCESS_GATE_STATUS_POSTER: watcher logs poll error, runs NO producer, posts NO status!
  run "$WATCH_SCRIPT" --once --repo "$CLONE" --state-dir "$SANDBOX/state"
  [ "$status" -eq 0 ]
  [[ "$output" == *"PROCESS_GATE_STATUS_POSTER missing (required when PROCESS_GATE_SPLIT=1)"* ]] || { echo "$output"; false; }
  [ ! -s "$PRODUCER_RUNS" ]
  [ ! -s "$FAKE_STATUS_DB" ]

  # 2. Pre-flip rollout step 3 (SPLIT=0, explicitly watched via --repo): falls back to gh api user and runs producer!
  git -C "$CLONE" checkout -q main
  cat > "$CLONE/.claude/skills/process-gate-local/local.config.sh" <<'EOF'
PROCESS_GATE_SPLIT=0
PROCESS_GATE_STACK_PROFILE=n-a
EOF
  git -C "$CLONE" commit -am "chore: pre-flip split=0"
  git -C "$CLONE" push -q origin main
  git -C "$CLONE" checkout -q feat/pr-noposter
  git -C "$CLONE" merge -q --no-edit main
  pr_head="$(git -C "$CLONE" rev-parse HEAD)"
  git -C "$CLONE" push -q -f origin "HEAD:refs/pull/61/head"
  cat > "$FAKE_PRS_JSON" <<EOF
[{"number": 61, "headRefOid": "$pr_head", "baseRefName": "main", "isDraft": false}]
EOF

  run "$WATCH_SCRIPT" --once --repo "$CLONE" --state-dir "$SANDBOX/state"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(cat "$PRODUCER_RUNS")" = "pr=61 head=$pr_head" ]
}
