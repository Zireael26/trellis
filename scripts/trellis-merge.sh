#!/usr/bin/env bash
# trellis merge: the one agent merge path (Spec 087 §6.15 W15, T48; owner answer
# 2026-12-11 on the laptop merge queue).
#
# Usage:
#   trellis merge <pr> [--repo <dir>] [--wait [--timeout <sec>]]
#   trellis merge --status <pr> [--repo <dir>]
#
# Split on (PROCESS_GATE_SPLIT=1 in local.config.sh at the default tip): check the
# PR, then add the queue label. The laptop queue (scripts/merge-queue.sh) builds
# <tip> + head as a --no-ff merge commit, runs the full checks and the review
# rows on it, and fast-forwards the default branch to that exact commit. --wait
# polls until the PR is merged or refused.
#
# Split off: run today's full gate here instead: a clean detached worktree at the
# head with dependencies installed, run-all.sh --mode=merge against the default
# tip, a re-check of the tip just before merging, then the REST merge with
# merge_method=merge and sha=<head>. Squash is never used. A local receipt
# records the head, the re-checked tip and the merge commit's first parent.
#
# Config (split flag, poster) is read at the default tip, never from the working
# tree or the PR branch.
#
# PATH: everything that produces or reads the verdict, and the merge itself, runs
# on a fixed trusted PATH (system and package-manager directories), with git,
# bash, python3, grep, gh and the rest resolved there once and refused if they
# resolve inside the repository or a caller-only PATH directory. The caller's
# PATH, which the launcher forwards as TRELLIS_ATTACH_CALLER_PATH, reaches only
# the dependency setup and the gate's typecheck, lint and test commands
# (PROCESS_GATE_TOOLCHAIN_PATH). TRELLIS_MERGE_TRUSTED_PATH replaces the trusted
# PATH for tests; the launcher's clean environment never passes it.

set -euo pipefail

caller_path="${TRELLIS_ATTACH_CALLER_PATH:-}"
unset TRELLIS_ATTACH_CALLER_PATH
# The installed launcher clears SSH_AUTH_SOCK and forwards the verified agent
# socket as TRELLIS_VERIFIED_SSH_AUTH_SOCK; git over SSH needs it back.
if [ -n "${TRELLIS_VERIFIED_SSH_AUTH_SOCK:-}" ] && [ -S "$TRELLIS_VERIFIED_SSH_AUTH_SOCK" ]; then
  SSH_AUTH_SOCK="$TRELLIS_VERIFIED_SSH_AUTH_SOCK"
  export SSH_AUTH_SOCK
fi
unset TRELLIS_VERIFIED_SSH_AUTH_SOCK
trusted_path="${TRELLIS_MERGE_TRUSTED_PATH:-/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin:/home"/linuxbrew/.linuxbrew/bin"}"
unset TRELLIS_MERGE_TRUSTED_PATH
PATH="$trusted_path"
export PATH

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname "$0")" && pwd -P)"
PG_DIR="$(CDPATH='' cd -- "$SCRIPT_DIR/.." && pwd -P)/core-rules/skills/process-gate"
# shellcheck source=../core-rules/skills/process-gate/scripts/lib/common.sh
. "$PG_DIR/scripts/lib/common.sh"
# shellcheck source=../core-rules/skills/process-gate/scripts/lib/default-branch.sh
. "$PG_DIR/scripts/lib/default-branch.sh"
# shellcheck source=../core-rules/skills/process-gate/scripts/lib/merge-common.sh
. "$PG_DIR/scripts/lib/merge-common.sh"

usage() {
  sed -n '5,7p' "$0" | sed 's/^# \{0,1\}//'
}

die() {
  printf 'trellis merge: %s\n' "$1" >&2
  exit "${2:-1}"
}

pr_num=""
repo_dir=""
wait_for=0
status_only=0
timeout_secs="${TRELLIS_MERGE_WAIT_TIMEOUT:-14400}"
label="${TRELLIS_MERGE_QUEUE_LABEL:-trellis-merge-queue}"
state_dir="${TRELLIS_MERGE_STATE_DIR:-${HOME:?HOME is unset}/.local/state/trellis-merge}"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --repo) [ "$#" -ge 2 ] || die "--repo requires a directory" 2; repo_dir="$2"; shift 2 ;;
    --wait) wait_for=1; shift ;;
    --timeout) [ "$#" -ge 2 ] || die "--timeout requires seconds" 2; timeout_secs="$2"; shift 2 ;;
    --status) status_only=1; shift ;;
    -h|--help) usage; exit 0 ;;
    -*) die "unknown option: $1" 2 ;;
    *) [ -z "$pr_num" ] || die "one PR at a time" 2; pr_num="$1"; shift ;;
  esac
done
case "$pr_num" in ''|*[!0-9]*|0) usage >&2; exit 2 ;; esac
case "$timeout_secs" in ''|0|*[!0-9]*) die "--timeout must be a positive integer" 2 ;; esac

[ -n "$repo_dir" ] || repo_dir="$(git rev-parse --show-toplevel 2>/dev/null)" || die "not inside a git checkout; pass --repo"
repo_dir="$(CDPATH='' cd -P -- "$repo_dir" && pwd -P)"

# Every tool the verdict or the merge depends on, resolved once on the trusted
# PATH. Refuse one that resolves (after symlinks) inside the repository or in a
# caller PATH directory that is not itself trusted.
on_trusted_path() {
  local d
  local IFS=:
  for d in $trusted_path; do
    [ -n "$d" ] && [ -d "$d" ] || continue
    [ "$(CDPATH='' cd -P -- "$d" && pwd -P)" != "$1" ] || return 0
  done
  return 1
}
for tool in git bash python3 grep gh sed awk env perl timeout gtimeout; do
  tool_path="$(command -v "$tool" 2>/dev/null)" || {
    case "$tool" in timeout|gtimeout) continue ;; esac
    die "$tool is not on the trusted PATH ($trusted_path)"
  }
  case "$tool_path" in /*) ;; *) die "$tool does not resolve to an absolute path: $tool_path" ;; esac
  tool_real="$(/usr/bin/perl -MCwd=abs_path -e 'print abs_path($ARGV[0])' "$tool_path")"
  tool_dir="$(CDPATH='' cd -P -- "$(dirname "$tool_path")" && pwd -P)"
  case "$tool_real" in "$repo_dir"/*) die "$tool resolves inside the repository: $tool_real" ;; esac
  old_ifs="$IFS"
  IFS=:
  for d in $caller_path; do
    [ -n "$d" ] && [ -d "$d" ] || continue
    d="$(CDPATH='' cd -P -- "$d" && pwd -P)"
    if ! on_trusted_path "$d"; then
      case "$tool_real" in "$d"/*) IFS="$old_ifs"; die "$tool resolves inside caller PATH directory $d" ;; esac
      [ "$tool_dir" != "$d" ] || { IFS="$old_ifs"; die "$tool resolves inside caller PATH directory $d"; }
    fi
  done
  IFS="$old_ifs"
done
hash -r
gh_timeout="${TRELLIS_MERGE_CHECK_GH_TIMEOUT:-60}"
case "$gh_timeout" in ''|0|*[!0-9]*) gh_timeout=60 ;; esac
bounded() {
  pg_default_branch_run_bounded "$gh_timeout" "$@"
}
ghr() {
  (cd "$repo_dir" && bounded gh "$@")
}

# queue_state: one line about the PR's place in the queue, from GitHub.
queue_state() {
  local view head desc
  view="$(ghr pr view "$pr_num" --json state,headRefOid,labels \
    --jq '[.state, .headRefOid, ([.labels[]?.name] | index("'"$label"'") != null | tostring)] | join(" ")')" ||
    die "gh pr view failed for PR #$pr_num"
  set -- $view
  head="$2"
  desc="$(ghr api "repos/{owner}/{repo}/commits/$head/statuses" \
    --jq '[.[] | select(.context == "trellis/merge-queue")][0] | "\(.state): \(.description)"' 2>/dev/null)" || desc=""
  printf 'PR #%s: %s, queued %s, merge queue %s\n' "$pr_num" "$1" "$3" "${desc:-no status yet}"
}

if [ "$status_only" -eq 1 ]; then
  queue_state
  exit 0
fi

pg_resolve_default_branch "$repo_dir" >/dev/null || die "could not resolve the default branch"
default_branch="$PG_DEFAULT_BRANCH"
bounded git -C "$repo_dir" fetch --no-tags -q origin "+refs/heads/$default_branch:refs/remotes/origin/$default_branch" ||
  die "fetch of $default_branch failed"
tip="$(git -C "$repo_dir" rev-parse --verify -q "refs/remotes/origin/$default_branch^{commit}")" || die "no origin/$default_branch"

cfg="$(
  unset PROCESS_GATE_SPLIT PROCESS_GATE_STATUS_POSTER
  CLAUDE_PROJECT_DIR="$repo_dir"
  export CLAUDE_PROJECT_DIR
  unset CODEX_PROJECT_DIR
  pg_load_config --range="$tip..$tip" >/dev/null 2>&1 || exit 1
  printf '%s\n' "${PROCESS_GATE_SPLIT:-0}"
)" || die "process-gate config at $default_branch $tip does not load"
split="$cfg"

pr_json="$(ghr pr view "$pr_num" --json state,isDraft,baseRefName,headRefName,headRefOid)" || die "gh pr view failed for PR #$pr_num"
pr_fields="$(python3 -I -c '
import json, sys
d = json.loads(sys.argv[1])
print("\x1f".join([str(d.get("state")), str(d.get("isDraft")).lower(), d.get("baseRefName") or "",
                   d.get("headRefName") or "", d.get("headRefOid") or ""]))
' "$pr_json")"
IFS=$'\x1f' read -r pr_state pr_draft pr_base head_ref head <<< "$pr_fields"
[ "$pr_state" = OPEN ] || die "PR #$pr_num is $pr_state"
[ "$pr_draft" = false ] || die "PR #$pr_num is a draft"
[ "$pr_base" = "$default_branch" ] || die "PR #$pr_num targets $pr_base, not the default branch $default_branch"
bounded git -C "$repo_dir" fetch --no-tags -q origin "+refs/pull/$pr_num/head:refs/trellis-merge/pr-$pr_num" ||
  die "fetch of refs/pull/$pr_num/head failed"
fetched="$(git -C "$repo_dir" rev-parse --verify -q "refs/trellis-merge/pr-$pr_num^{commit}")" || fetched=""
git -C "$repo_dir" update-ref -d "refs/trellis-merge/pr-$pr_num" >/dev/null 2>&1 || true
[ "$fetched" = "$head" ] || die "refs/pull/$pr_num/head ($fetched) is not the PR head $head"

if [ "$split" = 1 ]; then
  if ! ghr pr edit "$pr_num" --add-label "$label" >/dev/null 2>&1; then
    ghr label create "$label" --color 0E8A16 --description "Queued for the Trellis laptop merge queue" >/dev/null 2>&1 || true
    ghr pr edit "$pr_num" --add-label "$label" >/dev/null || die "could not add the $label label to PR #$pr_num"
  fi
  # The queue lands only a head carrying this request, for this PR, posted after
  # the label: a label alone, which anyone with triage rights can set, lands
  # nothing, and the queue spends the request when it refuses or lands.
  nonce="$(date -u +%s)-$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')"
  ghr api "repos/{owner}/{repo}/statuses/$head" -f state=success -f context=trellis/merge-request \
    -f "description=trellis merge request pr=$pr_num nonce=$nonce" >/dev/null ||
    die "could not record the merge request on $head"
  printf 'trellis merge: PR #%s (head %s) queued; the laptop queue tests %s + head and lands it\n' \
    "$pr_num" "${head:0:12}" "$default_branch"
  [ "$wait_for" -eq 1 ] || exit 0
  waited=0
  while :; do
    view="$(ghr pr view "$pr_num" --json state,labels --jq '[.state, ([.labels[]?.name] | index("'"$label"'") != null | tostring)] | join(" ")' 2>/dev/null)" || view=""
    case "$view" in
      MERGED*) queue_state; exit 0 ;;
      "OPEN false"|"CLOSED"*) queue_state; exit 1 ;;
    esac
    [ "$waited" -lt "$timeout_secs" ] || { queue_state; exit 3; }
    sleep 30
    waited=$((waited + 30))
  done
fi

# Split off: today's full merge gate, run here.
git -C "$repo_dir" merge-base --is-ancestor "$tip" "$head" ||
  die "PR #$pr_num is behind $default_branch $tip; update the branch and push"
nwo="$(ghr repo view --json nameWithOwner --jq .nameWithOwner)" || die "gh repo view failed"
mkdir -p "$state_dir/receipts" "$state_dir/logs"
log_file="$state_dir/logs/pr-$pr_num-${head:0:12}-$(date -u +%Y%m%dT%H%M%SZ).log"
wt_dir="$(mktemp -d "${TMPDIR:-/tmp}/trellis-merge-pr$pr_num-XXXXXX")"
rmdir "$wt_dir"
cleanup() {
  if [ -d "$wt_dir" ]; then
    git -C "$repo_dir" worktree remove --force "$wt_dir" >/dev/null 2>&1 || rm -rf "$wt_dir"
  fi
  git -C "$repo_dir" worktree prune >/dev/null 2>&1 || true
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
git -C "$repo_dir" worktree add --quiet --detach "$wt_dir" "$head" >>"$log_file" 2>&1 || die "worktree at $head failed"

setup_cmd="$(
  unset PROCESS_GATE_SETUP_CMD
  CLAUDE_PROJECT_DIR="$wt_dir"
  export CLAUDE_PROJECT_DIR
  unset CODEX_PROJECT_DIR
  pg_load_config --range="$tip..$head" >/dev/null 2>&1 || exit 1
  printf '%s\n' "${PROCESS_GATE_SETUP_CMD:-}"
)" || die "process-gate config at $tip does not load"
[ -n "$setup_cmd" ] || setup_cmd="$(pg_default_setup_cmd "$wt_dir")"
if [ -n "$setup_cmd" ]; then
  bash_bin="$(command -v bash)"
  (cd "$wt_dir" && PATH="${caller_path:+$caller_path:}$PATH" HUSKY=0 "$bash_bin" -c "$setup_cmd") >>"$log_file" 2>&1 ||
    die "dependency setup failed: $setup_cmd (log $log_file)"
fi

runall="${TRELLIS_MERGE_RUNALL:-$PG_DIR/scripts/run-all.sh}"
gate_rc=0
gate_out="$(cd "$wt_dir" && env -u BASH_ENV -u ENV CLAUDE_PROJECT_DIR="$wt_dir" HUSKY=0 \
  PROCESS_GATE_TOOLCHAIN_PATH="$caller_path" bash -p "$runall" --mode=merge "--range=$tip...$head" "--branch=$head_ref" 2>&1)" || gate_rc=$?
printf '%s\n' "$gate_out" >> "$log_file"
if [ "$gate_rc" -ne 0 ] || ! printf '%s\n' "$gate_out" | grep -qx 'Overall: MERGEABLE'; then
  printf '%s\n' "$gate_out" | sed -n '/^## process-gate verdict/,/^## Findings/p' >&2
  die "the merge gate did not pass (rc=$gate_rc; log $log_file)"
fi

now_tip="$(bounded git -C "$repo_dir" ls-remote origin "refs/heads/$default_branch" | awk '{print $1}')" || now_tip=""
[ "$now_tip" = "$tip" ] || die "$default_branch moved from $tip to ${now_tip:-unknown} while the gate ran; run trellis merge again"
merge_json="$(ghr api -X PUT "repos/$nwo/pulls/$pr_num/merge" -f merge_method=merge -f "sha=$head")" ||
  die "GitHub refused the merge (head moved, or not mergeable)"
merge_sha="$(python3 -I -c 'import json, sys; print(json.loads(sys.argv[1]).get("sha") or "")' "$merge_json")"
bounded git -C "$repo_dir" fetch --no-tags -q origin "+refs/heads/$default_branch:refs/remotes/origin/$default_branch" >>"$log_file" 2>&1 || true
first_parent="$(git -C "$repo_dir" rev-parse --verify -q "$merge_sha^1" 2>/dev/null)" || first_parent=""
python3 -I -c '
import json, sys
path, nwo, pr, head, branch, tip, merge, parent, log = sys.argv[1:]
with open(path, "w", encoding="utf-8") as fh:
    json.dump({"schema_version": 1, "name_with_owner": nwo, "pr": int(pr), "head": head,
               "default_branch": branch, "rechecked_tip": tip, "merge_commit": merge,
               "first_parent": parent, "race": parent != tip, "split": False, "log_path": log}, fh, indent=2)
    fh.write("\n")
' "$state_dir/receipts/pr-$pr_num-$head.json" "$nwo" "$pr_num" "$head" "$default_branch" "$tip" "$merge_sha" "$first_parent" "$log_file"
printf 'trellis merge: PR #%s merged as %s\n' "$pr_num" "$merge_sha"
[ "$first_parent" = "$tip" ] || printf 'trellis merge: race: first parent %s is not the checked tip %s\n' "${first_parent:-unknown}" "$tip" >&2
