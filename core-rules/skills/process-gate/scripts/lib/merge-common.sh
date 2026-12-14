#!/usr/bin/env bash
# Shared helpers for the laptop merge queue, the merge-check producer and
# `trellis merge` (Spec 087 §6.15 W15, T48-T49). Sourced; do not run directly.

# pg_default_setup_cmd <dir>: the frozen-lockfile install for the lockfile
# present in <dir>, or nothing when there is no lockfile. Callers prefer
# PROCESS_GATE_SETUP_CMD from the base config and always run it with HUSKY=0.
pg_default_setup_cmd() {
  if [ -f "$1/pnpm-lock.yaml" ]; then
    printf 'pnpm install --frozen-lockfile\n'
  elif [ -f "$1/bun.lock" ] || [ -f "$1/bun.lockb" ]; then
    printf 'bun install --frozen-lockfile\n'
  elif [ -f "$1/package-lock.json" ]; then
    printf 'npm ci\n'
  elif [ -f "$1/uv.lock" ]; then
    printf 'uv sync --frozen\n'
  fi
}

# pg_queue_push <repo-dir> <refspec>...: a push made by the laptop merge queue
# itself (never by an agent): publishing a merge commit it built under
# refs/trellis-queue/ (outside refs/heads, so no branch workflow fires) so
# GitHub can hold statuses on it, landing that tested commit on the default
# branch, and deleting the hidden ref. The clone's pre-push hook is not loaded for these
# pushes: it would re-run the merge gate the commit is being or has been judged
# by, and it refuses a direct push to the default branch by design. Never
# forced onto the default branch: GitHub refuses a landing that does not
# fast-forward. Bounded by pg_default_branch_run_bounded (lib/default-branch.sh).
pg_queue_push() {
  local dir="$1"
  shift
  pg_default_branch_run_bounded "${TRELLIS_MERGE_QUEUE_PUSH_TIMEOUT:-300}" \
    git -c core.hooksPath=/dev/null -C "$dir" push --porcelain origin "$@"
}

# pg_queue_ref <pr>: the hidden ref that publishes the queue's merge commit.
pg_queue_ref() {
  printf 'refs/trellis-queue/pr-%s\n' "$1"
}

# pg_merge_build_receipt <state-dir> <pr> <head> <base>: where merge-check.sh
# --build-merge writes its receipt, so the queue can read the tested commit.
pg_merge_build_receipt() {
  printf '%s/receipts/pr-%s-%s-on-%s.json\n' "$1" "$2" "$3" "$4"
}

# pg_merge_request_verdict <poster> <pr> <label-time>: reads paginated statuses
# of a PR head on stdin (as pg_merge_statuses_verdict) and succeeds only when
# the newest trellis/merge-request entry is `success`, posted by <poster>,
# names this PR and a request nonce ("trellis merge request pr=<n> nonce=<id>"),
# and is no older than <label-time>, the newest event that added the queue
# label. `trellis merge` labels first, then posts it on the exact head it
# checked; the queue posts `error` there after a refusal or a landing, so a
# request is used once and the label alone lands nothing.
pg_merge_request_verdict() {
  python3 -I -c '
import json, re, sys
poster, pr, label_time = sys.argv[1], sys.argv[2], sys.argv[3]
raw = sys.stdin.read()
dec, idx, items = json.JSONDecoder(), 0, []
try:
    while idx < len(raw):
        while idx < len(raw) and raw[idx].isspace():
            idx += 1
        if idx >= len(raw):
            break
        obj, idx = dec.raw_decode(raw, idx)
        items.extend(obj if isinstance(obj, list) else [])
except ValueError:
    sys.exit(1)
for entry in items:
    if isinstance(entry, dict) and entry.get("context") == "trellis/merge-request":
        login = (entry.get("creator") or {}).get("login") or ""
        desc = entry.get("description") or ""
        made = entry.get("created_at") or ""
        ok = (poster and entry.get("state") == "success" and login == poster
              and re.fullmatch(r"trellis merge request pr=" + re.escape(pr) + r" nonce=[0-9A-Za-z.-]{8,}", desc)
              and label_time and made and made >= label_time)
        sys.exit(0 if ok else 1)
sys.exit(1)
' "$1" "$2" "$3"
}

# pg_merge_statuses_verdict <default-tip> <poster>: reads the raw output of
# `gh api --paginate repos/<o>/<r>/commits/<sha>/statuses` (pages concatenated,
# newest first) on stdin and takes the newest entry for each of
# trellis/merge-check and trellis/security. Both must be `success`, posted by
# <poster> (creator.login), with a description that names <default-tip> as a
# whole 40-character SHA and no other 40-character SHA. Prints "green", or
# "red<TAB><reason>" and returns 1. Anything unreadable is red.
pg_merge_statuses_verdict() {
  python3 -I -c '
import json, re, sys
tip, poster = sys.argv[1], sys.argv[2]
def red(why):
    print("red\t" + why)
    sys.exit(1)
if not re.fullmatch(r"[0-9a-f]{40}", tip):
    red("default tip is not a 40-character SHA")
if not poster:
    red("no status poster configured")
raw = sys.stdin.read()
dec, idx, items = json.JSONDecoder(), 0, []
try:
    while idx < len(raw):
        while idx < len(raw) and raw[idx].isspace():
            idx += 1
        if idx >= len(raw):
            break
        obj, idx = dec.raw_decode(raw, idx)
        if not isinstance(obj, list):
            red("statuses page is not a JSON array")
        items.extend(obj)
except ValueError:
    red("statuses response is not JSON")
latest = {}
for entry in items:
    if isinstance(entry, dict):
        ctx = entry.get("context")
        if ctx in ("trellis/merge-check", "trellis/security") and ctx not in latest:
            latest[ctx] = entry
for ctx in ("trellis/merge-check", "trellis/security"):
    entry = latest.get(ctx)
    if entry is None:
        red(f"{ctx}: missing")
    state = entry.get("state")
    if state != "success":
        red(f"{ctx}: newest state is {state}")
    login = (entry.get("creator") or {}).get("login") or "unknown"
    if login != poster:
        red(f"{ctx}: posted by {login}, expected {poster}")
    desc = entry.get("description") or ""
    shas = re.findall(r"(?<![0-9A-Za-z])[0-9a-f]{40}(?![0-9A-Za-z])", desc)
    if shas != [tip]:
        red(f"{ctx}: description does not name default tip {tip}")
print("green")
' "$1" "$2"
}
