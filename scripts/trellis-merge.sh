#!/usr/bin/env bash
# trellis merge: the one agent merge path (Spec 087 §6.15 W15, T48; owner answer
# 2026-12-11 on the laptop merge queue).
#
# Usage:
#   trellis merge <pr> [--repo <dir>] [--wait [--timeout <sec>]]
#   trellis merge --status <pr> [--repo <dir>]
#
# Split on (PROCESS_GATE_SPLIT=1 by default in 1.8.0) with PROCESS_GATE_STATUS_POSTER
# declared in local.config.sh at the default tip: check the PR, then add the
# queue label. The laptop queue (scripts/merge-queue.sh) builds <tip> + head as
# a --no-ff merge commit, runs the full checks and the review rows on it, and
# fast-forwards the default branch to that exact commit. --wait polls until the
# PR is merged or refused.
#
# Split off (PROCESS_GATE_SPLIT=0) or no PROCESS_GATE_STATUS_POSTER declared:
# run today's full merge gate here instead: a clean detached worktree at the
# head with dependencies installed, run-all.sh --mode=merge against the default
# tip, a re-check of the tip just before merging, then the REST merge with
# merge_method=merge and sha=<head>. Squash is never used. A local receipt
# records the head, the re-checked tip and the merge commit's first parent.
#
# Config (split flag, poster) is read at the default tip, never from the working
# tree or the PR branch.
#
# PATH: everything that produces or reads the verdict, and the merge itself, runs
# on a fixed trusted PATH (package-manager and system directories), with git,
# bash, python3, grep, gh and the rest resolved there once and refused if they
# resolve inside the repository or a caller-only PATH directory. For the merge
# gate itself (dependency setup and run-all.sh --mode=merge), trellis merge
# builds the same vetted toolchain environment as pre-push: the checkout's
# committed attachment toolchain_path (when attached, validated with the same
# fail-closed checks as pre-push), pinned node from .nvmrc/.node-version/
# package.json, a vetted trellis launcher (including from caller PATH), and a
# vetted native python3 >= 3.11 when available — failing closed with one clear
# message if the toolchain is unsafe. TRELLIS_MERGE_TRUSTED_PATH replaces the
# trusted PATH for tests; the launcher's clean environment never passes it.

set -euo pipefail

caller_path="${TRELLIS_ATTACH_CALLER_PATH:-}"
unset TRELLIS_ATTACH_CALLER_PATH
explicit_heavy_launcher="${PROCESS_GATE_HEAVY_LAUNCHER:-}"
verified_launcher="${TRELLIS_VERIFIED_LAUNCHER:-}"
unset TRELLIS_VERIFIED_LAUNCHER
# The installed launcher clears SSH_AUTH_SOCK and forwards the verified agent
# socket as TRELLIS_VERIFIED_SSH_AUTH_SOCK; git over SSH needs it back.
if [ -n "${TRELLIS_VERIFIED_SSH_AUTH_SOCK:-}" ] && [ -S "$TRELLIS_VERIFIED_SSH_AUTH_SOCK" ]; then
  SSH_AUTH_SOCK="$TRELLIS_VERIFIED_SSH_AUTH_SOCK"
  export SSH_AUTH_SOCK
fi
unset TRELLIS_VERIFIED_SSH_AUTH_SOCK
trusted_path="${TRELLIS_MERGE_TRUSTED_PATH:-/opt/homebrew/bin:/usr/local/bin:/home"/linuxbrew/.linuxbrew/bin":/usr/bin:/bin:/usr/sbin:/sbin}"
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
control_tools_manifest=""
trusted_python_real=""
for tool in git bash python3 grep gh sed awk env perl jq timeout gtimeout; do
  tool_path="$(command -v "$tool" 2>/dev/null)" || {
    case "$tool" in jq|timeout|gtimeout) continue ;; esac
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
  if [ "$tool" = python3 ]; then
    trusted_python_real="$tool_real"
  else
    control_tools_manifest="${control_tools_manifest}${tool}=${tool_real}"$'\n'
  fi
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
  printf '%s\t%s\n' "${PROCESS_GATE_SPLIT:-1}" "${PROCESS_GATE_STATUS_POSTER:-}"
)" || die "process-gate config at $default_branch $tip does not load"
split="${cfg%%$'\t'*}"
poster="${cfg#*$'\t'}"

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

if [ "$split" = 1 ] && [ -n "$poster" ]; then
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
trellis_home="${TRELLIS_HOME:-${HOME:?HOME is unset}/.trellis}"
while [ "${trellis_home%/}" != "$trellis_home" ] && [ "$trellis_home" != / ]; do
  trellis_home="${trellis_home%/}"
done
case "$trellis_home" in
  /*) ;;
  *) die "TRELLIS_HOME must be an absolute path: $trellis_home" ;;
esac
repo_common_dir="$(git -C "$repo_dir" rev-parse --git-common-dir 2>/dev/null)" || die "cannot resolve git common dir"
case "$repo_common_dir" in
  /*) ;;
  *) repo_common_dir="$repo_dir/$repo_common_dir" ;;
esac
repo_common_dir="$(CDPATH='' cd -P -- "$repo_common_dir" && pwd -P)"
repo_git_dir="$(git -C "$repo_dir" rev-parse --absolute-git-dir 2>/dev/null)" || die "cannot resolve git dir"
repo_git_dir="$(CDPATH='' cd -P -- "$repo_git_dir" && pwd -P)"

wt_parent="$(CDPATH='' cd -P -- "${TMPDIR:-/tmp}" && pwd -P)"
wt_dir="$(mktemp -d "$wt_parent/trellis-merge-pr$pr_num-XXXXXX")"
rmdir "$wt_dir"
control_bin="$(umask 077 && mktemp -d "$wt_parent/trellis-merge-ctl-XXXXXX")"
gate_bin="$(umask 077 && mktemp -d "$wt_parent/trellis-merge-bin-XXXXXX")"
gate_out_file="$(umask 077 && mktemp "$wt_parent/trellis-merge-out-XXXXXX")"
gate_env_out_file=""
gate_env_err_file=""

while IFS='=' read -r ctl_name ctl_target; do
  [ -n "$ctl_name" ] && [ -n "$ctl_target" ] || continue
  ln -s "$ctl_target" "$control_bin/$ctl_name"
done <<< "$control_tools_manifest"

ids_out="$(python3 -I -c '
import hashlib, sys
print("\x1f".join(hashlib.sha256(s.encode()).hexdigest() for s in sys.argv[1:]))
' "$repo_common_dir" "$repo_dir" "$wt_dir")"
IFS=$'\x1f' read -r repo_checkout_id repo_worktree_id wt_worktree_id <<< "$ids_out"
repo_owner="$trellis_home/state/attachments/$repo_checkout_id/$repo_worktree_id.json"
wt_owner="$trellis_home/state/attachments/$repo_checkout_id/$wt_worktree_id.json"

active_child_pid=""
_cleanup_done=0

kill_active_child() {
  local pid="$active_child_pid"
  [ -n "$pid" ] || return 0
  active_child_pid=""
  perl -e '
    my $root = shift @ARGV;
    exit 0 unless defined $root && $root =~ /^\d+$/;
    sub snapshot_tree {
      my ($r) = @_;
      my (%kids, %pgid);
      if (open(my $ps, "-|", "ps", "-axo", "pid=,ppid=,pgid=")) {
        while (<$ps>) {
          if (/^\s*(\d+)\s+(\d+)\s+(\d+)\s*$/) {
            push @{ $kids{$2} }, $1;
            $pgid{$1} = $3;
          }
        }
        close $ps;
      }
      return ([], {}) unless exists $pgid{$r} && $pgid{$r} eq $r;
      my (@all, %seen);
      my @q = ($r);
      while (my $cur = shift @q) {
        next if $seen{$cur}++;
        push @all, $cur;
        push @q, @{ $kids{$cur} || [] };
      }
      return ([reverse @all], \%pgid);
    }
    my ($targets, $initial_pgid) = snapshot_tree($root);
    exit 0 unless @$targets;
    my %job_pgids = map { $initial_pgid->{$_} => 1 } @$targets;
    for my $p (@$targets) {
      kill "TERM", -$p if $initial_pgid->{$p} eq $p;
      kill "TERM", $p;
    }
    for (1 .. 15) {
      my $alive = 0;
      for my $p (@$targets) { $alive = 1 if kill(0, $p) > 0; }
      last unless $alive;
      select(undef, undef, undef, 0.1);
    }
    my (%cur_pgid, %cur_kids);
    if (open(my $ps2, "-|", "ps", "-axo", "pid=,ppid=,pgid=")) {
      while (<$ps2>) {
        if (/^\s*(\d+)\s+(\d+)\s+(\d+)\s*$/) {
          push @{ $cur_kids{$2} }, $1;
          $cur_pgid{$1} = $3;
        }
      }
      close $ps2;
    }
    for my $p (@$targets) {
      next unless exists $cur_pgid{$p};
      next unless $job_pgids{ $cur_pgid{$p} } && $cur_pgid{$p} eq $initial_pgid->{$p};
      kill "KILL", -$p if $cur_pgid{$p} eq $p;
      kill "KILL", $p;
    }
  ' "$pid" >/dev/null 2>&1 || true
  wait "$pid" >/dev/null 2>&1 || true
}

run_interruptible() {
  local rc=0
  perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV; exit 127' -- "$@" &
  active_child_pid=$!
  wait "$active_child_pid" || rc=$?
  active_child_pid=""
  return "$rc"
}

cleanup_worktree_attachment() {
  local fleets="" fleet=""
  if [ -f "$trellis_home/registry.json" ] && [ ! -L "$trellis_home/registry.json" ]; then
    fleets="$(python3 -I -c '
import json, sys
reg_path, cid, wid = sys.argv[1:4]
try:
    reg = json.load(open(reg_path, encoding="utf-8"))
except Exception:
    sys.exit(0)
seen = set()
projects = reg.get("projects")
if isinstance(projects, dict):
    for proj in projects.values():
        if not isinstance(proj, dict):
            continue
        fleet = proj.get("fleet")
        if not isinstance(fleet, str) or not fleet or fleet in seen:
            continue
        checkouts = proj.get("checkouts")
        if not isinstance(checkouts, dict):
            continue
        co = checkouts.get(cid)
        if not isinstance(co, dict):
            continue
        wts = co.get("worktrees")
        if isinstance(wts, dict) and wid in wts:
            seen.add(fleet)
            print(fleet)
' "$trellis_home/registry.json" "$repo_checkout_id" "$wt_worktree_id" 2>/dev/null || true)"
  fi
  # Detach the temp worktree while it still exists so post-checkout's owner
  # record, shared exclude entries and hooks stay consistent for siblings.
  if [ -d "$wt_dir" ] && { [ -e "$wt_owner" ] || [ -L "$wt_owner" ]; } && [ -x "$SCRIPT_DIR/attach-project.sh" ]; then
    "$SCRIPT_DIR/attach-project.sh" detach --home "$trellis_home" "$wt_dir" >/dev/null 2>&1 || true
  fi
  if [ -d "$wt_dir" ]; then
    git -C "$repo_dir" worktree remove --force "$wt_dir" >/dev/null 2>&1 || rm -rf "$wt_dir"
  fi
  git -C "$repo_dir" worktree prune >/dev/null 2>&1 || true
  # If detach could not run (for example, interrupted during post-checkout or
  # worktree already removed), retire only this temp worktree's orphan owner
  # record so the next run does not refuse with status 3.
  if [ -e "$wt_owner" ] || [ -L "$wt_owner" ]; then
    if [ -x "$SCRIPT_DIR/attach-project.sh" ]; then
      "$SCRIPT_DIR/attach-project.sh" recover --home "$trellis_home" --discard-orphan-owner "$wt_worktree_id" "$repo_dir" >/dev/null 2>&1 || true
    fi
    if [ -f "$wt_owner" ] && [ ! -L "$wt_owner" ] && [ ! -e "$wt_dir" ]; then
      python3 -I -c '
import json, os, sys
owner, cid, wid, root = sys.argv[1:5]
try:
    d = json.load(open(owner, encoding="utf-8"))
except Exception:
    sys.exit(0)
if (isinstance(d, dict) and d.get("checkout_id") == cid
        and d.get("worktree_id") == wid and d.get("worktree_root") == root):
    os.unlink(owner)
' "$wt_owner" "$repo_checkout_id" "$wt_worktree_id" "$wt_dir" 2>/dev/null || true
    fi
  fi
  if [ -n "$fleets" ] && [ -x "$SCRIPT_DIR/registry.sh" ]; then
    while IFS= read -r fleet; do
      [ -n "$fleet" ] || continue
      "$SCRIPT_DIR/registry.sh" deregister --home "$trellis_home" --fleet "$fleet" --worktree-root "$wt_dir" >/dev/null 2>&1 || true
    done <<< "$fleets"
  fi
}

cleanup() {
  [ "$_cleanup_done" -eq 0 ] || return 0
  _cleanup_done=1
  trap '' HUP INT TERM
  set +e
  kill_active_child
  [ -z "${control_bin:-}" ] || rm -rf "$control_bin"
  [ -z "${gate_bin:-}" ] || rm -rf "$gate_bin"
  [ -z "${gate_out_file:-}" ] || rm -f "$gate_out_file"
  [ -z "${gate_env_out_file:-}" ] || rm -f "$gate_env_out_file"
  [ -z "${gate_env_err_file:-}" ] || rm -f "$gate_env_err_file"
  cleanup_worktree_attachment
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# Build the same vetted toolchain environment as pre-push: validate caller PATH
# and any committed attachment owner record (failing closed with one clear
# message if unsafe), pin control tools separately from project tools, validate
# final node/python/trellis executables (including symlink targets), resolve
# pyenv without executing caller shim text, and refuse unsafe tools or
# unsatisfied required versions before worktree creation.
gate_env_err=""
gate_env_fields=""
gate_env_out_file="$(umask 077 && mktemp "$wt_parent/trellis-merge-env-out-XXXXXX")"
gate_env_err_file="$(umask 077 && mktemp "$wt_parent/trellis-merge-env-err-XXXXXX")"
if ! python3 -I - \
    "$repo_dir" "$wt_dir" "$head" "$repo_checkout_id" "$repo_worktree_id" \
    "$repo_owner" "$trusted_path" "$caller_path" "$control_bin" "$gate_bin" \
    "$explicit_heavy_launcher" "$verified_launcher" "$SCRIPT_DIR" \
    "$trellis_home" "$repo_common_dir" "$repo_git_dir" "$trusted_python_real" \
    >"$gate_env_out_file" 2>"$gate_env_err_file" <<'PY'
import json
import os
import re
import stat
import subprocess
import sys

(
    repo_dir,
    wt_dir,
    head_sha,
    checkout_id,
    worktree_id,
    repo_owner,
    trusted_path,
    caller_path,
    control_bin,
    gate_bin,
    explicit_launcher,
    verified_launcher,
    script_dir,
    trellis_home,
    repo_common_dir,
    repo_git_dir,
    trusted_python_real,
) = sys.argv[1:18]

CONTROL_DIRS = {"/usr/bin", "/bin", "/usr/sbin", "/sbin"}
CONTROL_TOOL_NAMES = {"git", "bash", "grep", "gh", "sed", "awk", "env", "perl", "jq", "timeout", "gtimeout"}
VALID_HARNESSES = {"antigravity", "claude", "codex", "opencode", "pi"}
NATIVE_MAGICS = (
    b"\x7fELF",
    b"\xfe\xed\xfa\xce",
    b"\xfe\xed\xfa\xcf",
    b"\xce\xfa\xed\xfe",
    b"\xcf\xfa\xed\xfe",
    b"\xca\xfe\xba\xbe",
    b"\xbe\xba\xfe\xca",
    b"\xca\xfe\xba\xbf",
    b"\xbf\xba\xfe\xca",
)
PIN_BEGIN = "# BEGIN B1 companion pin (T55)."
PIN_END = "# END B1 companion pin (T55)."


def fail(msg):
    sys.stderr.write(msg + "\n")
    sys.exit(1)


def has_controls(s):
    return any(ord(c) < 32 or 127 <= ord(c) <= 159 for c in s)


def is_inside(path, root):
    return bool(root) and (path == root or path.startswith(root + "/"))


def is_unsafe_repo_path(path):
    return is_inside(path, repo_dir) or is_inside(path, wt_dir)


def is_world_writable_unsafe(st):
    if stat.S_ISDIR(st.st_mode):
        return bool(st.st_mode & 0o002) and not bool(st.st_mode & 0o1000)
    return bool(st.st_mode & 0o002)


def is_canonical_dir(p):
    if (
        not isinstance(p, str)
        or not p.startswith("/")
        or p == "/"
        or p.endswith("/")
        or "//" in p
        or has_controls(p)
    ):
        return False
    parts = p.split("/")[1:]
    if any(part in ("", ".", "..") for part in parts):
        return False
    cur = ""
    for part in parts:
        cur = cur + "/" + part
        try:
            lst = os.lstat(cur)
        except OSError:
            return False
        if stat.S_ISLNK(lst.st_mode) or not stat.S_ISDIR(lst.st_mode):
            return False
    return os.path.realpath(p) == p


def is_native_exec(path):
    try:
        with open(path, "rb") as fh:
            hdr = fh.read(4)
    except OSError:
        return False
    return len(hdr) == 4 and hdr in NATIVE_MAGICS


def dedup(seq):
    out = []
    seen = set()
    for item in seq:
        if item and item not in seen:
            seen.add(item)
            out.append(item)
    return out


def validate_exec_target(cand, label):
    if not (os.path.lexists(cand) or os.path.exists(cand)):
        return None
    if os.path.isdir(cand):
        return None
    real = os.path.realpath(cand)
    if is_unsafe_repo_path(real):
        fail(f"unsafe toolchain: {label} resolves inside the repository: {real}")
    try:
        st = os.stat(real)
    except OSError:
        return None
    if not stat.S_ISREG(st.st_mode) or not os.access(real, os.X_OK):
        return None
    if is_world_writable_unsafe(st):
        fail(f"unsafe toolchain: {label} is world-writable: {real}")
    pdir = os.path.dirname(real)
    try:
        pst = os.stat(pdir)
    except OSError:
        return None
    if is_world_writable_unsafe(pst):
        fail(f"unsafe toolchain: {label} parent directory is world-writable: {pdir}")
    return real


def parse_py_ver(text):
    m = re.fullmatch(r"(\d+)\.(\d+)", (text or "").strip())
    if not m:
        return None
    return (int(m.group(1)), int(m.group(2)))


def probe_python_exec(real):
    try:
        r = subprocess.run(
            [real, "-I", "-c", "import sys; print(f'{sys.version_info[0]}.{sys.version_info[1]}')"],
            cwd="/",
            env={"PATH": trusted_path, "LANG": "C"},
            capture_output=True,
            text=True,
            timeout=10,
        )
    except Exception:
        return None
    return parse_py_ver(r.stdout) if r.returncode == 0 else None


def probe_python(cand, allow_script, strict_non_native=False):
    real = validate_exec_target(cand, "python3")
    if real is None:
        return None
    if is_native_exec(real):
        ver = probe_python_exec(real)
        return (real, ver) if ver else None
    if allow_script:
        ver = probe_python_exec(real)
        return (real, ver) if ver else None
    if strict_non_native:
        fail(f"unsafe toolchain: python3 is not a native executable: {real}")
    return None


def resolve_pyenv_roots(search_dirs):
    roots = []
    env_root = os.environ.get("PYENV_ROOT", "")
    if env_root:
        roots.append(env_root)
    home_dir = os.environ.get("HOME", "")
    if home_dir:
        roots.append(os.path.join(home_dir, ".pyenv"))
    for d in search_dirs:
        if os.path.basename(d) == "shims":
            roots.append(os.path.dirname(d))
    valid_roots = []
    for r in dedup(roots):
        if not os.path.isdir(r):
            continue
        rr = os.path.realpath(r)
        if is_unsafe_repo_path(rr):
            continue
        try:
            st = os.stat(rr)
        except OSError:
            continue
        if is_world_writable_unsafe(st):
            continue
        if os.path.isdir(os.path.join(rr, "versions")):
            valid_roots.append(rr)
    return dedup(valid_roots)


def resolve_pyenv_pythons(trusted_dirs, search_dirs):
    # Never execute caller shim text. Resolve pyenv interpreters strictly via a
    # trusted pyenv installation on trusted_dirs or by reading plain-text version
    # metadata and scanning <pyenv_root>/versions/*/bin/python3 for native binaries.
    roots = resolve_pyenv_roots(search_dirs)
    if not roots:
        return []
    trusted_pyenv = None
    for d in trusted_dirs:
        cand = os.path.join(d, "pyenv")
        real = validate_exec_target(cand, "pyenv")
        if real is not None:
            trusted_pyenv = real
            break
    cands = []
    for root in roots:
        if trusted_pyenv is not None:
            try:
                r = subprocess.run(
                    [trusted_pyenv, "which", "python3"],
                    cwd="/",
                    env={
                        "PATH": trusted_path,
                        "HOME": os.environ.get("HOME", "/"),
                        "PYENV_ROOT": root,
                        "LANG": "C",
                    },
                    capture_output=True,
                    text=True,
                    timeout=10,
                )
                if r.returncode == 0:
                    p = r.stdout.strip().splitlines()[0].strip() if r.stdout.strip() else ""
                    if os.path.isabs(p):
                        cands.append(p)
            except Exception:
                pass
        ver_file = os.path.join(root, "version")
        if os.path.isfile(ver_file) and not os.path.islink(ver_file):
            try:
                with open(ver_file, "r", encoding="utf-8", errors="ignore") as fh:
                    for raw_line in fh:
                        vname = raw_line.strip()
                        if vname and "/" not in vname and vname not in (".", ".."):
                            cands.append(os.path.join(root, "versions", vname, "bin", "python3"))
            except OSError:
                pass
        versions_dir = os.path.join(root, "versions")
        try:
            entries = sorted(os.listdir(versions_dir), reverse=True)
        except OSError:
            entries = []
        for ent in entries:
            if ent.startswith(".") or "/" in ent:
                continue
            cands.append(os.path.join(versions_dir, ent, "bin", "python3"))
    return dedup(cands)


def normalize_launcher_template(text, expected_home):
    if PIN_BEGIN not in text or PIN_END not in text:
        return None
    before, rest = text.split(PIN_BEGIN, 1)
    pin_block, after = rest.split(PIN_END, 1)
    out_lines = []
    pins = {}
    for ln in pin_block.splitlines():
        m = re.fullmatch(r"(launcher_native_(?:entry|sha256|version))='([^']*)'", ln)
        if m:
            key, val = m.group(1), m.group(2)
            if key in pins:
                return None
            pins[key] = val
            out_lines.append(f"{key}=''")
        else:
            out_lines.append(ln)
    if set(pins.keys()) != {"launcher_native_entry", "launcher_native_sha256", "launcher_native_version"}:
        return None
    entry, sha, ver = pins["launcher_native_entry"], pins["launcher_native_sha256"], pins["launcher_native_version"]
    if any((entry, sha, ver)):
        if not (entry and sha and ver):
            return None
        if not re.fullmatch(r"[0-9a-f]{64}", sha):
            return None
        if not re.fullmatch(r"[0-9A-Za-z][0-9A-Za-z.+-]*", ver):
            return None
        valid_prefixes = tuple(
            os.path.join(expected_home, "bin", "native", ver, tgt, sha, "trellis-hooks")
            for tgt in ("aarch64-apple-darwin", "x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl")
        )
        if entry not in valid_prefixes:
            return None
    return before + PIN_BEGIN + "\n".join(out_lines) + PIN_END + after


def verify_trellis_launcher(cand):
    real = validate_exec_target(cand, "trellis launcher")
    if real is None:
        return None
    release_cli = os.path.realpath(os.path.join(script_dir, "trellis"))
    if real == release_cli:
        return real
    template_path = os.path.join(script_dir, "trellis-launcher.sh")
    if not os.path.isfile(template_path):
        return None
    try:
        with open(template_path, "r", encoding="utf-8") as fh:
            expected_norm = normalize_launcher_template(fh.read(), trellis_home)
        with open(real, "r", encoding="utf-8") as fh:
            actual_norm = normalize_launcher_template(fh.read(), trellis_home)
    except OSError:
        return None
    if expected_norm is not None and actual_norm == expected_norm:
        return real
    return None


def detect_managed_checkout_without_owner():
    sidecars = ("release-payload", "pre-push-source", "previous-hooks-path")
    managed_hooks_dir = os.path.join(repo_common_dir, "trellis-hooks")
    for sc in sidecars:
        if os.path.lexists(os.path.join(managed_hooks_dir, sc)):
            return True
    if os.path.lexists(os.path.join(trellis_home, "state", "git-hooks", checkout_id, "release-payload")):
        return True
    r = subprocess.run(
        ["git", "-C", repo_dir, "config", "--get", "core.hooksPath"],
        capture_output=True,
        text=True,
    )
    if r.returncode == 0:
        hp = r.stdout.strip()
        if hp:
            hp_abs = hp if os.path.isabs(hp) else os.path.join(repo_dir, hp)
            for sc in sidecars:
                if os.path.lexists(os.path.join(hp_abs, sc)):
                    return True
    if os.path.lexists(os.path.join(repo_dir, ".trellis", "runtime")):
        return True
    checkout_owner_dir = os.path.join(trellis_home, "state", "attachments", checkout_id)
    if os.path.isdir(checkout_owner_dir):
        try:
            for fn in os.listdir(checkout_owner_dir):
                if fn.endswith(".json"):
                    return True
        except OSError:
            pass
    return False


# 1. Parse trusted_path directories.
trusted_dirs = []
for entry in trusted_path.split(":"):
    if entry and os.path.isdir(entry):
        trusted_dirs.append(os.path.realpath(entry))
trusted_dirs = dedup(trusted_dirs)
trusted_set = set(trusted_dirs)

# 2. Validate caller_path when non-empty (fail closed on unsafe entries).
vetted_caller_dirs = []
if caller_path:
    for entry in caller_path.split(":"):
        if entry == "":
            fail("unsafe toolchain: caller PATH contains an empty entry")
        if not entry.startswith("/"):
            fail(f"unsafe toolchain: caller PATH contains relative entry '{entry}'")
        if has_controls(entry):
            fail("unsafe toolchain: caller PATH entry contains control characters")
        if not os.path.lexists(entry) and not os.path.exists(entry):
            continue
        if not os.path.isdir(entry):
            if not os.path.exists(entry):
                continue
            fail(f"unsafe toolchain: caller PATH entry is not a directory: {entry}")
        real = os.path.realpath(entry)
        if is_unsafe_repo_path(real):
            fail(f"unsafe toolchain: caller PATH entry resolves inside the repository: {real}")
        try:
            st = os.stat(real)
        except OSError:
            fail(f"unsafe toolchain: cannot stat caller PATH directory: {real}")
        if is_world_writable_unsafe(st):
            fail(f"unsafe toolchain: caller PATH directory is world-writable: {real}")
        vetted_caller_dirs.append(real)
vetted_caller_dirs = dedup(vetted_caller_dirs)

# 3. Validate committed attachment owner record when the repo is attached (pre-push parity).
is_attached = False
recorded_tp = []
base_dirs = []
if os.path.lexists(repo_owner):
    if os.path.islink(repo_owner):
        fail(f"unsafe toolchain: attachment record is a symlink: {repo_owner}")
    try:
        ost = os.lstat(repo_owner)
    except OSError:
        fail(f"unsafe toolchain: attachment record is unreadable: {repo_owner}")
    if not stat.S_ISREG(ost.st_mode):
        fail(f"unsafe toolchain: attachment record is not a regular file: {repo_owner}")
    mode = stat.S_IMODE(ost.st_mode)
    if mode != 0o600:
        fail(f"unsafe toolchain: attachment record has mode {mode:04o}, expected 0600: {repo_owner}")
    try:
        with open(repo_owner, "r", encoding="utf-8") as fh:
            rec = json.load(fh)
    except Exception:
        fail(f"unsafe toolchain: attachment record is invalid JSON, re-attach {repo_dir}: {repo_owner}")
    if not isinstance(rec, dict):
        fail(f"unsafe toolchain: attachment record is invalid, re-attach {repo_dir}: {repo_owner}")
    sv = rec.get("schema_version")
    harnesses = rec.get("harnesses")
    schema_ok = type(sv) is int and (
        (sv == 1 and "harnesses" not in rec)
        or (
            sv == 2
            and isinstance(harnesses, list)
            and len(harnesses) > 0
            and all(isinstance(h, str) and h in VALID_HARNESSES for h in harnesses)
            and len(set(harnesses)) == len(harnesses)
        )
    )
    tp = rec.get("toolchain_path")
    if (
        not schema_ok
        or rec.get("status") != "committed"
        or rec.get("checkout_id") != checkout_id
        or rec.get("worktree_id") != worktree_id
        or rec.get("project_root") != repo_dir
        or rec.get("worktree_root") != repo_dir
        or not isinstance(tp, list)
        or len(tp) == 0
    ):
        fail(f"unsafe toolchain: attachment record is invalid, re-attach {repo_dir}: {repo_owner}")
    non_control = False
    for entry in tp:
        if not is_canonical_dir(entry):
            fail(f"unsafe toolchain: recorded toolchain directory is missing or not canonical: {entry} (re-attach {repo_dir})")
        if is_unsafe_repo_path(entry):
            fail(f"unsafe toolchain: recorded toolchain directory resolves inside the repository: {entry}")
        try:
            est = os.stat(entry)
        except OSError:
            fail(f"unsafe toolchain: cannot stat recorded toolchain directory: {entry}")
        if is_world_writable_unsafe(est):
            fail(f"unsafe toolchain: recorded toolchain directory is world-writable: {entry}")
        if entry not in CONTROL_DIRS:
            non_control = True
    if not non_control:
        fail(f"unsafe toolchain: recorded toolchain is the sanitized control PATH; run trellis attach --refresh-toolchain {repo_dir}")
    is_attached = True
    recorded_tp = list(tp)
    base_dirs = dedup(recorded_tp + trusted_dirs)
else:
    if detect_managed_checkout_without_owner():
        if repo_git_dir != repo_common_dir:
            fail(f"unsafe toolchain: managed worktree is missing attachment record ({repo_owner}); run `trellis worktree sync {repo_dir}`")
        fail(f"unsafe toolchain: managed checkout is missing attachment record ({repo_owner}); run `trellis attach {repo_dir}`")
    base_dirs = list(trusted_dirs)


# 4. Pinned node resolution from .nvmrc / .node-version / package.json engines.node (pre-push parity).
def read_head_blob(rel_path):
    r = subprocess.run(
        ["git", "-C", repo_dir, "ls-tree", head_sha, "--", rel_path],
        capture_output=True,
        text=True,
    )
    if r.returncode != 0 or not r.stdout.strip():
        return None
    line = r.stdout.splitlines()[0]
    meta = line.split("\t", 1)[0].split()
    if len(meta) < 3 or meta[0] not in ("100644", "100755") or meta[1] != "blob":
        return None
    b = subprocess.run(
        ["git", "-C", repo_dir, "cat-file", "blob", meta[2]],
        capture_output=True,
        text=True,
    )
    return b.stdout if b.returncode == 0 else None


def parse_node_ver(s):
    m = re.match(r"^\s*v?(\d+)(?:\.(\d+))?(?:\.(\d+))?(?:[-+].*)?\s*$", s or "")
    if not m:
        return None
    return (int(m.group(1)), int(m.group(2) or 0), int(m.group(3) or 0))


def node_clause_ok(v, c):
    c = c.strip()
    if c == "" or c == "*" or c.lower() in ("x", "node", "stable", "current"):
        return True
    m = re.match(r"^lts/(\*|[a-z0-9_-]+)$", c.lower())
    if m:
        lts = {"*": 26, "lithium": 26, "jod": 24, "iron": 20, "hydrogen": 18}
        return m.group(1) in lts and v[0] == lts[m.group(1)]
    m = re.match(r"^(>=|<=|>|<|=)\s*v?(\d+)(?:\.(\d+|x|\*))?(?:\.(\d+|x|\*))?(?:[-+].*)?$", c, re.I)
    if m:
        op, rM, rm, rp = m.group(1), int(m.group(2)), m.group(3), m.group(4)
        hm = rm is not None and rm.isdigit()
        hp = rp is not None and rp.isdigit()
        mi = int(rm) if hm else 0
        pi = int(rp) if hp else 0
        if op == "=":
            return v[0] == rM and (not hm or v[1] == mi) and (not hp or v[2] == pi)
        if not hm and op in ("<=", ">"):
            return v[0] <= rM if op == "<=" else v[0] > rM
        if hm and not hp and op in ("<=", ">"):
            nxt = (rM, mi + 1, 0)
            return v < nxt if op == "<=" else v >= nxt
        tgt = (rM, mi, pi)
        if op == ">=":
            return v >= tgt
        if op == "<=":
            return v <= tgt
        if op == ">":
            return v > tgt
        return v < tgt
    m = re.match(r"^\^\s*v?(\d+)(?:\.(\d+|x|\*))?(?:\.(\d+|x|\*))?(?:[-+].*)?$", c, re.I)
    if m:
        M, rm, rp = int(m.group(1)), m.group(2), m.group(3)
        hm = rm is not None and rm.isdigit()
        hp = rp is not None and rp.isdigit()
        mi = int(rm) if hm else 0
        pi = int(rp) if hp else 0
        lo = (M, mi, pi)
        if M > 0:
            hi = (M + 1, 0, 0)
        elif hm and mi > 0:
            hi = (0, mi + 1, 0)
        elif hp:
            hi = (0, 0, pi + 1)
        else:
            hi = (1, 0, 0)
        return lo <= v < hi
    m = re.match(r"^~\s*v?(\d+)(?:\.(\d+|x|\*))?(?:\.(\d+|x|\*))?(?:[-+].*)?$", c, re.I)
    if m:
        M, rm, rp = int(m.group(1)), m.group(2), m.group(3)
        hm = rm is not None and rm.isdigit()
        mi = int(rm) if hm else 0
        pi = int(rp) if (rp is not None and rp.isdigit()) else 0
        lo = (M, mi, pi)
        hi = (M, mi + 1, 0) if hm else (M + 1, 0, 0)
        return lo <= v < hi
    m = re.match(r"^v?(\d+)(?:\.(\d+|x|\*))?(?:\.(\d+|x|\*))?(?:[-+].*)?$", c, re.I)
    if m:
        M, rm, rp = int(m.group(1)), m.group(2), m.group(3)
        hm = rm is not None and rm.isdigit()
        hp = rp is not None and rp.isdigit()
        return v[0] == M and (not hm or v[1] == int(rm)) and (not hp or v[2] == int(rp))
    return False


def node_constraint_ok(v, spec):
    for alt in spec.split("||"):
        alt = alt.strip()
        if alt == "":
            return True
        alt = re.sub(r"v?(\d+(?:\.\d+){0,2})\s+-\s+v?(\d+(?:\.\d+){0,2})", r">=\1 <=\2", alt, flags=re.I)
        alt = re.sub(r"([><=~^])\s+", r"\1", alt)
        parts = [p for p in alt.split() if p]
        if all(node_clause_ok(v, p) for p in parts):
            return True
    return False


def probe_node_version(nreal):
    try:
        nr = subprocess.run(
            [nreal, "-v"],
            cwd="/",
            env={"PATH": trusted_path, "LANG": "C"},
            capture_output=True,
            text=True,
            timeout=5,
        )
    except Exception:
        return None
    return parse_node_ver(nr.stdout) if nr.returncode == 0 else None


def expose_node(nreal, companion_dir=None):
    os.symlink(nreal, os.path.join(gate_bin, "node"))
    if companion_dir:
        for tool_name in ("npm", "npx", "corepack"):
            if tool_name in CONTROL_TOOL_NAMES:
                continue
            cand = os.path.join(companion_dir, tool_name)
            real = validate_exec_target(cand, tool_name)
            if real is not None:
                os.symlink(real, os.path.join(gate_bin, tool_name))


node_spec = ""
for fn in (".nvmrc", ".node-version"):
    blob = read_head_blob(fn)
    if blob:
        for ln in blob.splitlines():
            ln = re.sub(r"#.*$", "", ln).strip()
            if ln:
                node_spec = ln
                break
    if node_spec:
        break
if not node_spec:
    pkg_blob = read_head_blob("package.json")
    if pkg_blob:
        try:
            pkg = json.loads(pkg_blob)
            eng = (pkg.get("engines") or {}).get("node") if isinstance(pkg, dict) else None
            if isinstance(eng, str):
                node_spec = eng.strip()
        except Exception:
            pass

# Always validate any node binary on base_dirs so unsafe symlinks fail closed.
first_base_node = None
for d in base_dirs:
    nb = os.path.join(d, "node")
    if os.path.lexists(nb) or os.path.exists(nb):
        nreal = validate_exec_target(nb, "node")
        if nreal is not None and first_base_node is None:
            first_base_node = (d, nreal)

selected_node = None
selected_node_dir = None
if node_spec:
    if first_base_node is not None:
        nv = probe_node_version(first_base_node[1])
        if nv and node_constraint_ok(nv, node_spec):
            selected_node = first_base_node[1]
    if selected_node is None:
        nvm_dir = os.environ.get("NVM_DIR") or os.path.join(os.environ.get("HOME", ""), ".nvm")
        nvm_root = os.path.join(nvm_dir, "versions", "node")
        if os.path.isdir(nvm_root):
            cands = []
            try:
                entries = os.listdir(nvm_root)
            except OSError:
                entries = []
            for ent in entries:
                if ent.startswith("."):
                    continue
                bdir = os.path.join(nvm_root, ent, "bin")
                nbin = os.path.join(bdir, "node")
                if os.path.isdir(bdir) and (os.path.lexists(nbin) or os.path.exists(nbin)):
                    nv = parse_node_ver(ent)
                    if nv and node_constraint_ok(nv, node_spec):
                        cands.append((nv, bdir))
            cands.sort(key=lambda item: item[0], reverse=True)
            for _, bdir in cands:
                real_bdir = os.path.realpath(bdir)
                if not is_canonical_dir(real_bdir):
                    fail(f"unsafe toolchain: NVM directory is not canonical: {bdir}")
                if is_unsafe_repo_path(real_bdir):
                    fail(f"unsafe toolchain: NVM directory resolves inside the repository: {real_bdir}")
                if is_world_writable_unsafe(os.stat(real_bdir)):
                    fail(f"unsafe toolchain: NVM directory is world-writable: {real_bdir}")
                nreal = validate_exec_target(os.path.join(real_bdir, "node"), "node")
                if nreal is None:
                    continue
                actual_nv = probe_node_version(nreal)
                if actual_nv and node_constraint_ok(actual_nv, node_spec):
                    selected_node = nreal
                    selected_node_dir = real_bdir
                    break
    if selected_node is None and not is_attached:
        for d in vetted_caller_dirs:
            cand = os.path.join(d, "node")
            if not (os.path.lexists(cand) or os.path.exists(cand)):
                continue
            nreal = validate_exec_target(cand, "node")
            if nreal is not None and is_native_exec(nreal):
                actual_nv = probe_node_version(nreal)
                if actual_nv and node_constraint_ok(actual_nv, node_spec):
                    selected_node = nreal
                    break
    if selected_node is None:
        fail(f"unsafe toolchain: no safe node satisfying '{node_spec}' found")
    expose_node(selected_node, companion_dir=selected_node_dir)
else:
    if first_base_node is not None:
        expose_node(first_base_node[1])
    elif not is_attached:
        for d in vetted_caller_dirs:
            cand = os.path.join(d, "node")
            if not (os.path.lexists(cand) or os.path.exists(cand)):
                continue
            nreal = validate_exec_target(cand, "node")
            if nreal is not None and is_native_exec(nreal):
                expose_node(nreal)
                break

# 5. Bind heavy runner strictly to a verified Trellis launcher identity.
gate_launcher = ""
if explicit_launcher:
    lreal = verify_trellis_launcher(explicit_launcher)
    if lreal is None:
        fail(f"unsafe toolchain: trellis launcher is not a verified Trellis installation: {explicit_launcher}")
    gate_launcher = lreal
    os.symlink(lreal, os.path.join(gate_bin, "trellis"))
elif verified_launcher:
    lreal = verify_trellis_launcher(verified_launcher)
    if lreal is None:
        fail(f"unsafe toolchain: trellis launcher is not a verified Trellis installation: {verified_launcher}")
    gate_launcher = lreal
    os.symlink(lreal, os.path.join(gate_bin, "trellis"))
else:
    launcher_search = dedup(base_dirs + vetted_caller_dirs + trusted_dirs)
    for d in launcher_search:
        cand = os.path.join(d, "trellis")
        if not (os.path.lexists(cand) or os.path.exists(cand)) or os.path.isdir(cand):
            continue
        lreal = verify_trellis_launcher(cand)
        if lreal is None:
            fail(f"unsafe toolchain: trellis launcher is not a verified Trellis installation: {cand}")
        gate_launcher = lreal
        os.symlink(lreal, os.path.join(gate_bin, "trellis"))
        break

# 6. Resolve a validated python3 (>= 3.11 when available), always pinning the
# chosen binary in gate_bin so no rejected python3 can remain first on PATH.
chosen_py = None
for d in base_dirs:
    cand = os.path.join(d, "python3")
    if not (os.path.lexists(cand) or os.path.exists(cand)) or os.path.isdir(cand):
        continue
    is_shims = os.path.basename(d) == "shims"
    if d in trusted_set:
        res = probe_python(cand, allow_script=True, strict_non_native=False)
    elif is_shims:
        # Never execute caller/pyenv shim text; pyenv is resolved below.
        validate_exec_target(cand, "python3")
        res = None
    else:
        res = probe_python(cand, allow_script=False, strict_non_native=True)
    if res is not None and res[1] >= (3, 11):
        chosen_py = res[0]
        break

if chosen_py is None:
    py_candidates = []
    for d in trusted_dirs:
        py_candidates.append((os.path.join(d, "python3"), True))
        for name in ("python3.15", "python3.14", "python3.13", "python3.12", "python3.11"):
            py_candidates.append((os.path.join(d, name), True))
    for cand in resolve_pyenv_pythons(trusted_dirs, dedup(base_dirs + vetted_caller_dirs)):
        py_candidates.append((cand, False))
    for d in vetted_caller_dirs:
        if os.path.basename(d) != "shims":
            py_candidates.append((os.path.join(d, "python3"), False))
    seen_cands = set()
    for cand, allow_script in py_candidates:
        if cand in seen_cands:
            continue
        seen_cands.add(cand)
        res = probe_python(cand, allow_script=allow_script, strict_non_native=False)
        if res is not None and res[1] >= (3, 11):
            chosen_py = res[0]
            break

if chosen_py is None:
    chosen_py = validate_exec_target(trusted_python_real, "python3")
    if chosen_py is None:
        fail(f"unsafe toolchain: trusted python3 unavailable: {trusted_python_real}")

os.symlink(chosen_py, os.path.join(gate_bin, "python3"))

extra_recorded = [d for d in recorded_tp if d not in trusted_set]
gate_dirs = dedup([control_bin, gate_bin] + trusted_dirs + extra_recorded)
vetted_caller_extra = [d for d in vetted_caller_dirs if d not in gate_dirs]
setup_dirs = gate_dirs + vetted_caller_extra
gate_path = ":".join(gate_dirs)
setup_path = ":".join(setup_dirs)
tests_toolchain_path = "" if is_attached else setup_path
print("\x1f".join([gate_path, setup_path, tests_toolchain_path, gate_launcher]))
PY
then
  gate_env_err="$(cat "$gate_env_err_file" 2>/dev/null || true)"
  rm -f "$gate_env_out_file" "$gate_env_err_file"
  die "${gate_env_err:-unsafe gate toolchain}"
fi
gate_env_fields="$(cat "$gate_env_out_file")"
rm -f "$gate_env_out_file" "$gate_env_err_file"
IFS=$'\x1f' read -r gate_path setup_path tests_toolchain_path gate_launcher <<< "$gate_env_fields"

run_interruptible git -C "$repo_dir" worktree add --quiet --detach "$wt_dir" "$head" >>"$log_file" 2>&1 || die "worktree at $head failed"

setup_cmd="$(
  unset PROCESS_GATE_SETUP_CMD
  CLAUDE_PROJECT_DIR="$wt_dir"
  export CLAUDE_PROJECT_DIR
  unset CODEX_PROJECT_DIR
  pg_load_config --range="$tip..$head" >/dev/null 2>&1 || exit 1
  printf '%s\n' "${PROCESS_GATE_SETUP_CMD:-}"
)" || die "process-gate config at $tip does not load"
[ -n "$setup_cmd" ] || setup_cmd="$(pg_default_setup_cmd "$wt_dir")"
bash_bin="$(command -v bash)"
env_bin="$(command -v env)"
if [ -n "$setup_cmd" ]; then
  run_interruptible "$bash_bin" -p -c 'cd "$1" && shift && exec "$1" PATH="$2" HUSKY=0 "$3" -c "$4"' _ \
    "$wt_dir" "$env_bin" "$setup_path" "$bash_bin" "$setup_cmd" >>"$log_file" 2>&1 ||
    die "dependency setup failed: $setup_cmd (log $log_file)"
fi

runall="${TRELLIS_MERGE_RUNALL:-$PG_DIR/scripts/run-all.sh}"
gate_rc=0
gate_env_args=(
  -u BASH_ENV -u ENV -u CODEX_PROJECT_DIR
  "PATH=$gate_path"
  "CLAUDE_PROJECT_DIR=$wt_dir"
  "HUSKY=0"
  "pnpm_config_verify_deps_before_run=error"
  "PROCESS_GATE_TOOLCHAIN_PATH=$tests_toolchain_path"
)
if [ -n "$gate_launcher" ]; then
  gate_env_args+=("PROCESS_GATE_HEAVY_LAUNCHER=$gate_launcher")
fi
run_interruptible "$bash_bin" -p -c 'cd "$1" && shift && env_bin="$1" && shift && exec "$env_bin" "$@"' _ \
  "$wt_dir" "$env_bin" "${gate_env_args[@]}" "$bash_bin" -p "$runall" --mode=merge "--range=$tip...$head" "--branch=$head_ref" --force-full-tests \
  >"$gate_out_file" 2>&1 || gate_rc=$?
cat "$gate_out_file" >> "$log_file"
verdict_ok=0
if [ "$gate_rc" -eq 0 ] && python3 -I - "$gate_out_file" <<'PY'
import re, sys

path = sys.argv[1]
headers = 0
inside = False
overalls = []
tests_scopes = []
sec_verdicts = []
rows = {}
row_re = re.compile(
    r"^(PR hygiene|Secrets|Bypass markers|Tests & coverage|Docs discipline|Stack profile|Security \(diff\)|Anti-slop|Review):\s*(.+)$"
)
status_ok_re = re.compile(r"(?:^|\s)(pass|n/a|notice)(?:\s|$)")
status_pass_re = re.compile(r"(?:^|\s)pass(?:\s|$)")

with open(path, "r", encoding="utf-8", errors="replace") as fh:
    for raw in fh:
        line = raw.rstrip("\r\n")
        if line == "## process-gate verdict (mode=merge)":
            headers += 1
            inside = True
            continue
        if line == "## Findings":
            inside = False
            continue
        if not inside:
            continue
        if line.startswith("Overall: "):
            overalls.append(line[len("Overall: "):])
        elif line.startswith("Tests: "):
            tests_scopes.append(line[len("Tests: "):])
        elif line.startswith("Security: "):
            sec_verdicts.append(line[len("Security: "):])
        else:
            m = row_re.match(line)
            if m:
                rows[m.group(1)] = m.group(2)

if headers != 1:
    sys.exit(1)
if overalls != ["MERGEABLE"]:
    sys.exit(1)
if tests_scopes != ["full"]:
    sys.exit(1)
if sec_verdicts != ["MERGEABLE"]:
    sys.exit(1)
if "Review" not in rows or not status_pass_re.search(rows["Review"]):
    sys.exit(1)
if "Security (diff)" in rows and not status_pass_re.search(rows["Security (diff)"]):
    sys.exit(1)
for label, val in rows.items():
    if not status_ok_re.search(val):
        sys.exit(1)
sys.exit(0)
PY
then
  verdict_ok=1
fi
if [ "$verdict_ok" -ne 1 ]; then
  awk '/^## process-gate verdict/,/^## Findings$/ { print }' "$gate_out_file" >&2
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
