#!/usr/bin/env bash
# Laptop merge-check producer (Spec 087 §6.15 W15, T46).
#
# Usage:
#   merge-check.sh --repo <dir> --pr <number> --head <40-hex-sha> [--no-slot] [--receipt-dir <dir>]
#
# Runs under laptop-slot.sh by default (unless already inside a slot or --no-slot).
# Steps:
#   1. Resolve the repository's default branch via lib/default-branch.sh and fetch
#      both refs/heads/<default> and refs/pull/<n>/head (full 40-char SHAs).
#      Refuse unless the fetched PR head equals --head.
#   1a. Create a clean detached worktree at the head and install dependencies:
#       PROCESS_GATE_SETUP_CMD from the base local.config.sh when declared, else
#       frozen-lockfile install for the lockfile present, always with HUSKY=0.
#       A failed install posts `failure` ("could not run: setup (base <tip>)") on
#       both `trellis/merge-check` and `trellis/security` and stops.
#   2. If the default tip is not an ancestor of the head, post `failure`
#      ("behind <default> <tip>") on both contexts and stop without running suites.
#   3. Run `run-all.sh --mode=checks --range=<default-tip>...<head>` in the clean
#      worktree. Post `trellis/merge-check` and `trellis/security` on the exact
#      head with the full 40-character default-tip SHA in the description.
#      A context gets `success` ONLY when `run-all.sh --mode=checks` exits 0
#      with `Overall: CHECKS`, `Tests: full`, `Security: MERGEABLE`, and every
#      non-security row token after `:` equal to `pass` or `n/a`; any other exit,
#      any other scope (`not run`, `unknown`, `partial`, `narrowed`, `reused`),
#      a timeout or a could-not-run posts `failure` with the reason.
#
# Merge-queue mode (`--build-merge --base <tip>`, owner answer 2026-12-11):
#   instead of refusing a head that is behind, build the merge commit
#   (<tip> + head, --no-ff) in the clean worktree, run the checks on that exact
#   commit and post both statuses on it. Exits 3 when the default branch no
#   longer points at <tip>, 4 when the merge does not apply cleanly.
#
# Probe mode (`--commit <sha>`, nightly): no PR and no statuses; run the checks
#   on <sha> against its first parent and write a receipt.
#
# Flaky tests: when only the Tests row fails, failures of tests listed in the
# base quarantine list (lib/quarantine.py) are reported in the description and
# do not fail the run; any other test failure reruns the whole check once on
# the same commit (never an agent). Fail then pass is a flake, logged in
# <state>/flakes/ledger.tsv; fail twice is a real failure.

set -euo pipefail

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(CDPATH='' cd -- "$SCRIPT_DIR/.." && pwd -P)"
PG_DIR="$REPO_ROOT/core-rules/skills/process-gate"
# shellcheck source=../core-rules/skills/process-gate/scripts/lib/common.sh
. "$PG_DIR/scripts/lib/common.sh"
# shellcheck source=../core-rules/skills/process-gate/scripts/lib/default-branch.sh
. "$PG_DIR/scripts/lib/default-branch.sh"
# shellcheck source=../core-rules/skills/process-gate/scripts/lib/merge-common.sh
. "$PG_DIR/scripts/lib/merge-common.sh"
QUARANTINE_PY="$PG_DIR/scripts/lib/quarantine.py"

usage() {
  cat <<'EOF'
Usage: merge-check.sh --repo <dir> --pr <number> --head <40-char-sha> [--build-merge --base <40-char-sha>]
                      [--no-retry] [--no-slot] [--receipt-dir <dir>]
       merge-check.sh --repo <dir> --commit <40-char-sha> [--no-retry] [--no-slot] [--receipt-dir <dir>]

Runs the Trellis merge-check producer on a clean detached worktree and posts
trellis/merge-check and trellis/security commit statuses on the exact head, or
with --build-merge on the merge commit of <base> + head. --commit runs the same
checks on one commit without a PR or statuses (nightly).
EOF
}

run_with_timeout() {
  local secs="$1"; shift
  if command -v timeout >/dev/null 2>&1; then
    local _t_rc=0
    timeout -k 10 "$secs" "$@" || _t_rc=$?
    [ "$_t_rc" -eq 137 ] && return 124
    return "$_t_rc"
  elif command -v gtimeout >/dev/null 2>&1; then
    local _t_rc=0
    gtimeout -k 10 "$secs" "$@" || _t_rc=$?
    [ "$_t_rc" -eq 137 ] && return 124
    return "$_t_rc"
  else
    perl -e '
      use POSIX ();
      my $secs = shift @ARGV;
      my $pid = fork();
      exit 125 if !defined $pid;
      if ($pid == 0) { POSIX::setsid(); exec @ARGV or POSIX::_exit(127); }
      $SIG{ALRM} = sub {
        kill("TERM", -$pid); select(undef, undef, undef, 1.0);
        kill("KILL", -$pid); waitpid($pid, 0); exit(142);
      };
      alarm $secs;
      waitpid($pid, 0);
      my $st = $?;
      exit($st & 127 ? 128 + ($st & 127) : $st >> 8);
    ' "$secs" "$@"
  fi
}

die() {
  printf 'merge-check: %s\n' "$1" >&2
  exit 1
}

repo_dir=""
pr_num=""
req_head=""
build_merge=0
build_base=""
probe_sha=""
no_retry=0
no_slot=0
run_marker=""
receipt_dir="${TRELLIS_MERGE_CHECK_STATE_DIR:-${HOME:?HOME is unset}/.local/state/trellis-merge-check}"

orig_args=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --repo) [ "$#" -ge 2 ] || die "--repo requires a directory"; repo_dir="$2"; shift 2 ;;
    --repo=*) repo_dir="${1#--repo=}"; shift ;;
    --pr) [ "$#" -ge 2 ] || die "--pr requires a number"; pr_num="$2"; shift 2 ;;
    --pr=*) pr_num="${1#--pr=}"; shift ;;
    --head) [ "$#" -ge 2 ] || die "--head requires a 40-char SHA"; req_head="$2"; shift 2 ;;
    --head=*) req_head="${1#--head=}"; shift ;;
    --build-merge) build_merge=1; shift ;;
    --base) [ "$#" -ge 2 ] || die "--base requires a 40-char SHA"; build_base="$2"; shift 2 ;;
    --base=*) build_base="${1#--base=}"; shift ;;
    --commit) [ "$#" -ge 2 ] || die "--commit requires a 40-char SHA"; probe_sha="$2"; shift 2 ;;
    --commit=*) probe_sha="${1#--commit=}"; shift ;;
    --no-retry) no_retry=1; shift ;;
    --no-slot) no_slot=1; shift ;;
    --run-marker) [ "$#" -ge 2 ] || die "--run-marker requires a token"; run_marker="$2"; shift 2 ;;
    --run-marker=*) run_marker="${1#--run-marker=}"; shift ;;
    --receipt-dir) [ "$#" -ge 2 ] || die "--receipt-dir requires a path"; receipt_dir="$2"; shift 2 ;;
    --receipt-dir=*) receipt_dir="${1#--receipt-dir=}"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unexpected argument: $1" ;;
  esac
done

[ -n "$repo_dir" ] || die "--repo is required"
[ -d "$repo_dir" ] || die "repository directory does not exist: $repo_dir"
repo_dir="$(CDPATH='' cd -P -- "$repo_dir" && pwd -P)"
is_sha40() {
  case "$1" in
    [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) return 0 ;;
  esac
  return 1
}
mode="pr"
if [ -n "$probe_sha" ]; then
  mode=probe
  [ -z "$pr_num$req_head" ] && [ "$build_merge" -eq 0 ] || die "--commit takes no --pr, --head or --build-merge"
  is_sha40 "$probe_sha" || die "--commit must be a lowercase 40-character hex SHA (got: $probe_sha)"
else
  case "$pr_num" in ''|*[!0-9]*|0) die "--pr must be a positive integer (got: $pr_num)" ;; esac
  is_sha40 "$req_head" || die "--head must be a lowercase 40-character hex SHA (got: $req_head)"
  if [ "$build_merge" -eq 1 ]; then
    mode=build
    is_sha40 "$build_base" || die "--build-merge requires --base <40-char SHA> (got: $build_base)"
  fi
fi
today="${TRELLIS_TODAY:-$(date -u +%Y-%m-%d)}"

if [ -n "$run_marker" ]; then
  case "$run_marker" in *[!A-Za-z0-9._-]*) die "--run-marker must use letters, digits, . _ -" ;; esac
else
  run_marker="direct-$$-$(date -u +%s)"
fi

# Acquire a laptop slot unless --no-slot or already holding this project's slot.
if [ "$no_slot" -eq 0 ] && [ -x "$SCRIPT_DIR/laptop-slot.sh" ]; then
  exec "$SCRIPT_DIR/laptop-slot.sh" -- "$0" --no-slot "${orig_args[@]}"
fi

if [ "$mode" = probe ]; then
  nwo=""
  repo_key="$(printf '%s' "${repo_dir##*/}" | LC_ALL=C tr -c 'A-Za-z0-9._-' '_')"
  git -C "$repo_dir" rev-parse --verify -q "$probe_sha^{commit}" >/dev/null || die "commit $probe_sha is not in $repo_dir"
  default_tip="$(git -C "$repo_dir" rev-parse --verify -q "$probe_sha^1")" || die "commit $probe_sha has no parent to check against"
  default_branch=""
  req_head="$probe_sha"
  pr_num=0
else
  command -v gh >/dev/null 2>&1 || die "gh CLI is unavailable"

  gh_timeout="${TRELLIS_MERGE_CHECK_GH_TIMEOUT:-60}"
  case "$gh_timeout" in ''|0|*[!0-9]*) gh_timeout=60 ;; esac
  fetch_timeout=$((gh_timeout * 2))

  nwo="$(cd "$repo_dir" && run_with_timeout "$gh_timeout" gh repo view --json nameWithOwner --jq '.nameWithOwner // empty' 2>/dev/null)" || nwo=""
  [ -n "$nwo" ] || die "gh repo view could not determine nameWithOwner for $repo_dir"
  repo_key="$(printf '%s' "$nwo" | LC_ALL=C tr -c 'A-Za-z0-9._-' '_')"

  pg_resolve_default_branch "$repo_dir" >/dev/null || die "could not resolve default branch for $repo_dir"
  default_branch="$PG_DEFAULT_BRANCH"
  default_tip="$PG_DEFAULT_TIP"

  # Verify PR state via gh pr view: must be OPEN, not a draft, based on the
  # repository's default branch, and at the requested head SHA.
  pr_meta="$(cd "$repo_dir" && run_with_timeout "$gh_timeout" gh pr view "$pr_num" --json state,isDraft,baseRefName,headRefName,headRefOid 2>/dev/null)" ||
    die "gh pr view failed for PR #$pr_num"
  pr_check_err="$(python3 -I -c '
import json, sys
raw, want_base, want_head = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    doc = json.loads(raw)
except Exception:
    print("invalid gh pr view JSON")
    sys.exit(1)
st = doc.get("state")
if st != "OPEN":
    print(f"PR state is {st!r}, expected OPEN")
    sys.exit(1)
if doc.get("isDraft") is True:
    print("PR is a draft")
    sys.exit(1)
bs = doc.get("baseRefName")
if bs != want_base:
    print(f"PR baseRefName is {bs!r}, expected default branch {want_base!r}")
    sys.exit(1)
hd = doc.get("headRefOid")
if hd != want_head:
    print(f"PR headRefOid is {hd!r}, expected {want_head!r}")
    sys.exit(1)
  ' "$pr_meta" "$default_branch" "$req_head" 2>&1)" || die "PR #$pr_num rejected: $pr_check_err"
  head_ref_name="$(python3 -I -c 'import json, sys; print(json.loads(sys.argv[1]).get("headRefName") or "")' "$pr_meta")"

  # Fetch the default branch and the PR head into explicit local refs.
  pr_fetch_ref="refs/trellis-merge-check/pr-$pr_num"
  run_with_timeout "$fetch_timeout" git -C "$repo_dir" fetch --no-tags -q origin \
    "+refs/heads/$default_branch:refs/remotes/origin/$default_branch" \
    "+refs/pull/$pr_num/head:$pr_fetch_ref" || die "git fetch failed for PR #$pr_num"

  fetched_pr_head="$(git -C "$repo_dir" rev-parse --verify -q "${pr_fetch_ref}^{commit}" 2>/dev/null)" || fetched_pr_head=""
  git -C "$repo_dir" update-ref -d "$pr_fetch_ref" >/dev/null 2>&1 || true
  fetched_def_tip="$(git -C "$repo_dir" rev-parse --verify -q "refs/remotes/origin/$default_branch^{commit}" 2>/dev/null)" || fetched_def_tip=""

  [ -n "$fetched_def_tip" ] || die "could not resolve fetched default tip for $default_branch"
  default_tip="$fetched_def_tip"

  if [ "$fetched_pr_head" != "$req_head" ]; then
    die "fetched refs/pull/$pr_num/head ($fetched_pr_head) does not match requested --head ($req_head)"
  fi
  if [ "$mode" = build ] && [ "$default_tip" != "$build_base" ]; then
    printf 'merge-check: %s moved from %s to %s; rebuild the merge\n' "$default_branch" "$build_base" "$default_tip" >&2
    exit 3
  fi

  # Option A (I-8): inspect base config at default_tip before posting ANY status.
  # Whenever PROCESS_GATE_SPLIT=1 on the default tip, PROCESS_GATE_STATUS_POSTER
  # MUST be explicitly declared there; otherwise refuse to post statuses!
  base_cfg_state="$(
    unset PROCESS_GATE_SPLIT PROCESS_GATE_STATUS_POSTER
    CLAUDE_PROJECT_DIR="$repo_dir"
    export CLAUDE_PROJECT_DIR
    unset CODEX_PROJECT_DIR
    if ! pg_load_config --range="$default_tip..$default_tip" >/dev/null 2>&1; then
      printf 'invalid\n'
    elif [ "${PROCESS_GATE_SPLIT:-1}" = "1" ] && [ -z "${PROCESS_GATE_STATUS_POSTER:-}" ]; then
      printf 'missing-poster\n'
    else
      printf 'ok\n'
    fi
  )"
  if [ "$base_cfg_state" = "missing-poster" ]; then
    die "PROCESS_GATE_STATUS_POSTER must be declared in local.config.sh at default tip $default_tip when PROCESS_GATE_SPLIT=1; refusing to post statuses"
  fi
fi

umask 077
mkdir -p "$receipt_dir/logs" "$receipt_dir/receipts" "$receipt_dir/worktrees"
stamp="$(date -u +%Y%m%dT%H%M%SZ)"
case "$mode" in
  pr)
    log_file="$receipt_dir/logs/pr-${pr_num}-${req_head:0:12}-${stamp}.log"
    receipt_file="$receipt_dir/receipts/pr-${pr_num}-${req_head}.json"
    ;;
  build)
    log_file="$receipt_dir/logs/pr-${pr_num}-${req_head:0:12}-merge-${stamp}.log"
    receipt_file="$(pg_merge_build_receipt "$receipt_dir" "$pr_num" "$req_head" "$build_base")"
    ;;
  probe)
    log_file="$receipt_dir/logs/commit-${probe_sha:0:12}-${stamp}.log"
    receipt_file="$receipt_dir/receipts/commit-${probe_sha}-${stamp}.json"
    ;;
esac
: > "$log_file"
# Statuses go on the exact commit the checks ran on: the PR head, or the merge
# commit in merge-queue mode once it exists. Probe mode posts nothing.
status_sha="$req_head"
tested_sha="$req_head"
quarantine_ids=""
flake_ids=""

format_status_desc() {
  local prefix="$1" suffix="$2" max_prefix
  max_prefix=$((140 - ${#suffix}))
  if [ "$max_prefix" -lt 0 ]; then
    max_prefix=0
  fi
  if [ "${#prefix}" -gt "$max_prefix" ]; then
    prefix="${prefix:0:$max_prefix}"
  fi
  printf '%s%s' "$prefix" "$suffix"
}

# GitHub holds statuses only on commits it has. In merge-queue mode the merge
# commit stays local until the first status on it, then goes to a hidden ref
# (pg_queue_ref, outside refs/heads); failing to publish it posts on the head.
published=0
publish_tested() {
  [ "$mode" = build ] && [ "$status_sha" != "$req_head" ] && [ "$published" -eq 0 ] || return 0
  if pg_queue_push "$repo_dir" "+$status_sha:$(pg_queue_ref "$pr_num")" >>"$log_file" 2>&1; then
    published=1
  else
    status_sha="$req_head"
    post_status "trellis/merge-check" "failure" "could not run: publish merge commit"
    post_status "trellis/security" "failure" "could not run: publish merge commit"
    write_receipt 1 "failure" "failure" "could not run: publish merge commit (base $default_tip)" "git push"
    exit 1
  fi
}

post_status() {
  local context="$1" state="$2" reason_prefix="$3" suffix=" (base $default_tip)" desc
  [ "$mode" != probe ] || return 0
  publish_tested
  if [ "${4:-}" = "behind" ]; then
    suffix=" $default_tip"
  fi
  desc="$(format_status_desc "$reason_prefix" "$suffix")"
  (cd "$repo_dir" && run_with_timeout "$gh_timeout" gh api "repos/$nwo/statuses/$status_sha" \
    -f "state=$state" \
    -f "context=$context" \
    -f "description=$desc" >/dev/null)
}

write_receipt() {
  local exit_code="$1" mc_state="$2" sec_state="$3" reason="$4" cmd_str="$5"
  python3 -I -c '
import json, sys
(path, mode, repo, nwo, pr, head, tested, base_branch, base_sha, cmd, rc, mc, sec, reason,
 quarantined, flakes, log_path, ts) = sys.argv[1:]
doc = {
    "schema_version": 2,
    "mode": mode,
    "repo": repo,
    "name_with_owner": nwo,
    "pr": int(pr),
    "head": head,
    "tested_commit": tested,
    "default_branch": base_branch,
    "default_tip": base_sha,
    "command": cmd,
    "exit_code": int(rc),
    "merge_check_state": mc,
    "security_state": sec,
    "reason": reason,
    "quarantined_failures": [t for t in quarantined.split("\n") if t],
    "flakes": [t for t in flakes.split("\n") if t],
    "log_path": log_path,
    "recorded_at": ts,
}
with open(path, "w", encoding="utf-8") as fh:
    json.dump(doc, fh, indent=2)
    fh.write("\n")
' "$receipt_file" "$mode" "$repo_dir" "$nwo" "$pr_num" "$req_head" "$tested_sha" "$default_branch" "$default_tip" \
  "$cmd_str" "$exit_code" "$mc_state" "$sec_state" "$reason" "$quarantine_ids" "$flake_ids" "$log_file" "$stamp"
}

wt_dir=""
gate_out_tmp=""
active_child_pid=""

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
      # If the job leader is no longer in the process table, or is not a
      # process-group/session leader (pgid == root, as established by setsid),
      # the root PID was already reaped or reused — signal nothing!
      return ([], {}) unless exists $pgid{$r} && $pgid{$r} eq $r;
      my @all;
      my @q = ($r);
      my %seen;
      while (my $cur = shift @q) {
        next if $seen{$cur}++;
        push @all, $cur;
        push @q, @{ $kids{$cur} || [] };
      }
      return ([reverse @all], \%pgid); # children before parents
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
    # Re-snapshot before KILL: only signal PIDs that are STILL alive in a fresh
    # ps table AND still belong to the job tree / job process groups, so a PID
    # that exited and wrapped around to an unrelated process is never hit.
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

cleanup_wt() {
  kill_active_child
  [ -z "$gate_out_tmp" ] || rm -f "$gate_out_tmp"
  [ -z "${quarantine_list:-}" ] || rm -f "$quarantine_list"
  [ -z "${subcheck_receipt:-}" ] || rm -f "$subcheck_receipt"
  if [ -n "$wt_dir" ]; then
    if [ -d "$wt_dir" ]; then
      git -C "$repo_dir" worktree remove --force "$wt_dir" >/dev/null 2>&1 || rm -rf "$wt_dir"
    fi
    git -C "$repo_dir" worktree prune >/dev/null 2>&1 || true
  fi
}
trap 'cleanup_wt' EXIT
trap 'kill_active_child; exit 130' INT
trap 'kill_active_child; exit 143' TERM

# Step 2: Refuse immediately if default tip is not an ancestor of the head,
# before creating a worktree or installing dependencies on a stale base.
if [ "$mode" = pr ] && ! git -C "$repo_dir" merge-base --is-ancestor "$default_tip" "$req_head" 2>/dev/null; then
  desc="$(format_status_desc "behind $default_branch" " $default_tip")"
  post_status "trellis/merge-check" "failure" "behind $default_branch" "behind"
  post_status "trellis/security" "failure" "behind $default_branch" "behind"
  printf '%s\n' "$desc" >> "$log_file"
  write_receipt 1 "failure" "failure" "$desc" "merge-base --is-ancestor"
  exit 1
fi

# The quarantine list is gate config: it changes only in a PR of its own (so a
# PR can never unblock itself), and the version it proposes must be valid.
quarantine_paths=(.claude/skills/process-gate-local/quarantine.tsv .agents/skills/process-gate-local/quarantine.tsv)
if [ "$mode" != probe ]; then
  list_changed=0
  other_changed=0
  quarantine_err=""
  if ! changed_paths="$(git -C "$repo_dir" diff --name-only --no-renames "$default_tip...$req_head" -- 2>>"$log_file")"; then
    quarantine_err="could not run: list changed paths"
  fi
  while IFS= read -r changed_path; do
    [ -n "$changed_path" ] || continue
    case "$changed_path" in
      .claude/skills/process-gate-local/quarantine.tsv|.agents/skills/process-gate-local/quarantine.tsv) list_changed=1 ;;
      *) other_changed=1 ;;
    esac
  done <<< "${changed_paths:-}"
  if [ -n "$quarantine_err" ]; then
    :
  elif [ "$list_changed" -eq 1 ] && [ "$other_changed" -eq 1 ]; then
    quarantine_err="quarantine list must change in its own PR"
  elif [ "$list_changed" -eq 1 ]; then
    for qpath in "${quarantine_paths[@]}"; do
      qtmp="$(umask 077; mktemp "$receipt_dir/worktrees/quarantine-${repo_key}-pr${pr_num}-${run_marker}-XXXXXX")"
      if git -C "$repo_dir" show "$req_head:$qpath" > "$qtmp" 2>/dev/null &&
         ! qout="$(python3 -I "$QUARANTINE_PY" validate --list "$qtmp" --today "$today")"; then
        quarantine_err="quarantine list invalid: $(python3 -I -c 'import json, sys; d = json.loads(sys.argv[1]); print((d["errors"] + ["expired: " + e["id"] for e in d["expired"]])[0])' "$qout")"
      fi
      rm -f "$qtmp"
      [ -z "$quarantine_err" ] || break
    done
  fi
  if [ -n "$quarantine_err" ]; then
    post_status "trellis/merge-check" "failure" "$quarantine_err"
    post_status "trellis/security" "failure" "$quarantine_err"
    write_receipt 1 "failure" "failure" "$quarantine_err (base $default_tip)" "quarantine list check"
    exit 1
  fi
fi

wt_dir="$(mktemp -d "$receipt_dir/worktrees/wt-${repo_key}-pr${pr_num}-${run_marker}-XXXXXX")"
rmdir "$wt_dir"
wt_start="$req_head"
[ "$mode" != build ] || wt_start="$default_tip"
git -C "$repo_dir" worktree add --quiet --detach "$wt_dir" "$wt_start" >>"$log_file" 2>&1 || {
  post_status "trellis/merge-check" "failure" "could not run: worktree"
  post_status "trellis/security" "failure" "could not run: worktree"
  write_receipt 1 "failure" "failure" "could not run: worktree (base $default_tip)" "git worktree add"
  exit 1
}

# Merge-queue mode: the commit under test is <default tip> + head, built here
# with --no-ff so the queue can land exactly this commit by fast-forward.
if [ "$mode" = build ]; then
  if ! git -C "$wt_dir" merge --quiet --no-ff --no-edit \
      -m "Merge pull request #$pr_num from ${head_ref_name:-$req_head}" "$req_head" >>"$log_file" 2>&1; then
    git -C "$wt_dir" merge --abort >/dev/null 2>&1 || true
    post_status "trellis/merge-check" "failure" "could not run: merge conflict"
    post_status "trellis/security" "failure" "could not run: merge conflict"
    write_receipt 1 "failure" "failure" "could not run: merge conflict (base $default_tip)" "git merge --no-ff"
    exit 4
  fi
  tested_sha="$(git -C "$wt_dir" rev-parse HEAD)"
  status_sha="$tested_sha"
fi

# Step 1a: Load base config from default_tip to read PROCESS_GATE_SETUP_CMD and PROCESS_GATE_SETUP_TIMEOUT.
unset PROCESS_GATE_SETUP_CMD PROCESS_GATE_SETUP_TIMEOUT
if ! (
  CLAUDE_PROJECT_DIR="$wt_dir"
  export CLAUDE_PROJECT_DIR
  unset CODEX_PROJECT_DIR
  pg_load_config --range="$default_tip..$req_head" >/dev/null
) >>"$log_file" 2>&1; then
  post_status "trellis/merge-check" "failure" "could not run: base config invalid"
  post_status "trellis/security" "failure" "could not run: base config invalid"
  write_receipt 1 "failure" "failure" "could not run: base config invalid (base $default_tip)" "pg_load_config"
  exit 1
fi

CLAUDE_PROJECT_DIR="$wt_dir"
export CLAUDE_PROJECT_DIR
unset CODEX_PROJECT_DIR
pg_load_config --range="$default_tip..$req_head" >/dev/null

setup_cmd="${PROCESS_GATE_SETUP_CMD:-}"
[ -n "$setup_cmd" ] || setup_cmd="$(pg_default_setup_cmd "$wt_dir")"

if [ -n "$setup_cmd" ]; then
  setup_timeout="${PROCESS_GATE_SETUP_TIMEOUT:-1800}"
  case "$setup_timeout" in ''|0|*[!0-9]*) setup_timeout=1800 ;; esac
  set +e
  perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV or POSIX::_exit(127);' \
    bash -c '
      secs="$1"; dir="$2"; cmd="$3"
      if command -v timeout >/dev/null 2>&1; then
        rc=0; timeout -k 10 "$secs" bash -c "cd \"\$1\" && HUSKY=0 exec bash -c \"\$2\"" _ "$dir" "$cmd" || rc=$?
        [ "$rc" -eq 137 ] && exit 124
        exit "$rc"
      elif command -v gtimeout >/dev/null 2>&1; then
        rc=0; gtimeout -k 10 "$secs" bash -c "cd \"\$1\" && HUSKY=0 exec bash -c \"\$2\"" _ "$dir" "$cmd" || rc=$?
        [ "$rc" -eq 137 ] && exit 124
        exit "$rc"
      else
        perl -e '\''
          use POSIX ();
          my ($s, $d, $c) = @ARGV;
          my $pid = fork();
          exit 125 if !defined $pid;
          if ($pid == 0) { POSIX::setsid(); chdir($d) or POSIX::_exit(1); $ENV{HUSKY} = "0"; exec("bash", "-c", $c) or POSIX::_exit(127); }
          $SIG{ALRM} = sub { kill("TERM", -$pid); select(undef, undef, undef, 1.0); kill("KILL", -$pid); waitpid($pid, 0); exit(142); };
          alarm $s;
          waitpid($pid, 0);
          my $st = $?;
          exit($st & 127 ? 128 + ($st & 127) : $st >> 8);
        '\'' "$secs" "$dir" "$cmd"
      fi
    ' _ "$setup_timeout" "$wt_dir" "$setup_cmd" >>"$log_file" 2>&1 &
  active_child_pid=$!
  _setup_wait_rc=0
  wait "$active_child_pid" || _setup_wait_rc=$?
  active_child_pid=""
  setup_rc=$_setup_wait_rc
  unset _setup_wait_rc
  set -e
  if [ "$setup_rc" -eq 124 ] || [ "$setup_rc" -eq 142 ]; then
    post_status "trellis/merge-check" "failure" "could not run: setup timeout"
    post_status "trellis/security" "failure" "could not run: setup timeout"
    write_receipt "$setup_rc" "failure" "failure" "could not run: setup timeout (base $default_tip)" "$setup_cmd"
    exit 1
  elif [ "$setup_rc" -ne 0 ]; then
    post_status "trellis/merge-check" "failure" "could not run: setup"
    post_status "trellis/security" "failure" "could not run: setup"
    write_receipt "$setup_rc" "failure" "failure" "could not run: setup (base $default_tip)" "$setup_cmd"
    exit 1
  fi
fi

# Step 3: Run run-all.sh --mode=checks --range=<default-tip>...<tested commit>
runall_script="$PG_DIR/scripts/run-all.sh"
if [ -n "${TRELLIS_MERGE_CHECK_RUNALL:-}" ]; then
  runall_script="$TRELLIS_MERGE_CHECK_RUNALL"
fi
check_range="$default_tip...$tested_sha"
cmd_str="bash -p $runall_script --mode=checks --range=$check_range"

# The quarantine list honoured here is the one at the base (the default tip, or
# the probed commit itself), never the tree under test.
quarantine_list="$(umask 077; mktemp "$receipt_dir/worktrees/quarantine-base-${repo_key}-pr${pr_num}-${run_marker}-XXXXXX")"
quarantine_commit="$default_tip"
[ "$mode" != probe ] || quarantine_commit="$probe_sha"
for qpath in "${quarantine_paths[@]}"; do
  if git -C "$repo_dir" show "$quarantine_commit:$qpath" > "$quarantine_list" 2>/dev/null; then
    break
  fi
  : > "$quarantine_list"
done

# run_checks: one gate run on the tested commit. Sets gate_rc, overall_line,
# tests_scope, sec_row_status, non_sec_bad, bad_rows, and subcheck_receipt:
# check-tests.sh's own record of each sub-check (PG_SUBCHECK_RECEIPT), which
# names the saved test output; nothing is read back from the gate's text
# output, which the code under test can print into.
subcheck_receipt=""
run_checks() {
  gate_out_tmp="$(umask 077; mktemp "$receipt_dir/worktrees/gate-out-${repo_key}-pr${pr_num}-${run_marker}-XXXXXX")"
  [ -z "$subcheck_receipt" ] || rm -f "$subcheck_receipt"
  subcheck_receipt="$(umask 077; mktemp "$receipt_dir/worktrees/subchecks-${repo_key}-pr${pr_num}-${run_marker}-XXXXXX")"
  : > "$subcheck_receipt"
  set +e
  perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV or POSIX::_exit(127);' \
    bash -c 'cd "$1" && exec env -u BASH_ENV -u ENV CLAUDE_PROJECT_DIR="$1" HUSKY=0 PG_SUBCHECK_RECEIPT="$4" bash -p "$2" --mode=checks "--range=$3"' \
    _ "$wt_dir" "$runall_script" "$check_range" "$subcheck_receipt" >"$gate_out_tmp" 2>&1 &
  active_child_pid=$!
  _gate_wait_rc=0
  wait "$active_child_pid" || _gate_wait_rc=$?
  active_child_pid=""
  gate_rc=$_gate_wait_rc
  unset _gate_wait_rc
  set -e
  gate_out="$(< "$gate_out_tmp")"
  rm -f "$gate_out_tmp"
  gate_out_tmp=""
  printf '%s\n' "$gate_out" >> "$log_file"
  { printf 'sub-check record: '; cat "$subcheck_receipt"; printf '\n'; } >> "$log_file" 2>/dev/null || true

  # Parse verdict lines from the main verdict block (before ## Findings).
  verdict_summary="$(printf '%s\n' "$gate_out" | awk '
    /^## process-gate verdict \(mode=checks\)$/ { inside = 1; next }
    /^## Findings$/ { inside = 0 }
    inside { print }
  ')"
  overall_line="$(printf '%s\n' "$verdict_summary" | sed -n 's/^Overall: //p' | head -n 1)"
  tests_scope="$(printf '%s\n' "$verdict_summary" | sed -n 's/^Tests: //p' | head -n 1)"
  sec_row_status="$(printf '%s\n' "$verdict_summary" | sed -n 's/^Security: //p' | head -n 1)"
  # run-all prints the Security verdict; only MERGEABLE (the row passed) counts.
  case "$sec_row_status" in
    MERGEABLE) sec_row_status=pass ;;
    pass) sec_row_status="unrecognised (pass)" ;;
  esac

  # Name every non-security row (Secrets, Bypass markers, Tests & coverage,
  # Docs discipline, Stack profile, Anti-slop) whose status token after `:` is
  # none of `pass`, `n/a`, or `notice` (never match `pass` against `Bypass markers:`).
  bad_rows="$(printf '%s\n' "$verdict_summary" | awk '
    /^(Secrets|Bypass markers|Tests & coverage|Docs discipline|Stack profile|Anti-slop):/ {
      label = $0
      sub(/:.*/, "", label)
      val = $0
      sub(/^[^:]*:[[:space:]]*/, "", val)
      if (val !~ /(^|[[:space:]])pass([[:space:]]|$)/ && val !~ /(^|[[:space:]])n\/a([[:space:]]|$)/ && val !~ /(^|[[:space:]])notice([[:space:]]|$)/) print label
    }
  ')"
  non_sec_bad=0
  [ -z "$bad_rows" ] || non_sec_bad="$(printf '%s\n' "$bad_rows" | wc -l | tr -d ' ')"
}

verdict_green() {
  [ "$gate_rc" -eq 0 ] && [ "$overall_line" = "CHECKS" ] && [ "$tests_scope" = "full" ] &&
    [ "$sec_row_status" = "pass" ] && [ "$non_sec_bad" -eq 0 ]
}

# Only the test runner failed: the Tests row is the only bad row, in full
# scope, with security green, and check-tests.sh's sub-check record shows the
# tests sub-check as its only failing part: typecheck and lint both ran and
# passed with no warning, no other finding, one simple test command that does
# not stand in for the static checks, and its whole output saved untruncated. The one case where quarantine and the single
# retry apply; anything unreadable is not it. Sets tests_output.
tests_only_red() {
  tests_output=""
  [ "$gate_rc" -ne 0 ] && [ -n "$overall_line" ] && [ "$tests_scope" = "full" ] &&
    [ "$sec_row_status" = "pass" ] && [ "$bad_rows" = "Tests & coverage" ] && [ -s "$subcheck_receipt" ] || return 1
  tests_output="$(python3 -I -c '
import json, os, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
rows = d["subchecks"]
tests = [r for r in rows if r["label"] == "tests"]
others = [r for r in rows if r["label"] != "tests"]
labels = sorted(r["label"] for r in others)
ok = (d["worst"] == "fail" and d["findings_outside_subchecks"] == 0 and len(tests) == 1
      and tests[0]["rc"] != 0 and tests[0]["worst"] == "fail"
      and labels == ["lint", "typecheck"]
      and all(r["rc"] == 0 and r["worst"] == "pass" for r in others)
      and d.get("tests_single_command") is True
      and d.get("tests_output_truncated") is False
      and d.get("tests_cover_static_checks") is False
      and d["tests_output"] and os.path.isfile(d["tests_output"]))
if not ok:
    sys.exit(1)
print(d["tests_output"])
' "$subcheck_receipt" 2>/dev/null)" || { tests_output=""; return 1; }
}

# classify_failures: 0 when the saved test output names at least one failing
# test and every one is on the base quarantine list. Sets failed_ids,
# quarantine_ids and unquarantined_ids (newline-separated).
classify_failures() {
  local cls
  failed_ids=""
  quarantine_ids=""
  unquarantined_ids=""
  [ -n "$tests_output" ] && [ -f "$tests_output" ] || return 1
  cls="$(python3 -I "$QUARANTINE_PY" classify --list "$quarantine_list" --today "$today" \
    --output "$tests_output" --tree "$wt_dir")" || return 1
  failed_ids="$(python3 -I -c 'import json, sys; print("\n".join(json.loads(sys.argv[1])["failed"]))' "$cls")"
  quarantine_ids="$(python3 -I -c 'import json, sys; print("\n".join(json.loads(sys.argv[1])["quarantined"]))' "$cls")"
  unquarantined_ids="$(python3 -I -c 'import json, sys; print("\n".join(json.loads(sys.argv[1])["unquarantined"]))' "$cls")"
  [ -n "$failed_ids" ] && [ -z "$unquarantined_ids" ]
}

# record_flakes <ids>: append to the flake ledger, and alert once a test has
# flaked twice within 14 days so the owner can open a quarantine PR.
record_flakes() {
  local ledger="$receipt_dir/flakes/ledger.tsv" id repeats
  mkdir -p "$receipt_dir/flakes" "$receipt_dir/alerts"
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    printf '%s\t%s\t%s\t%s\n' "$today" "${nwo:-$repo_key}" "$tested_sha" "$id" >> "$ledger"
    repeats="$(python3 -I -c '
import datetime, sys
path, today, repo, test_id = sys.argv[1:]
cutoff = datetime.date.fromisoformat(today) - datetime.timedelta(days=14)
n = 0
for line in open(path, encoding="utf-8"):
    f = line.rstrip("\n").split("\t")
    if len(f) == 4 and f[1] == repo and f[3] == test_id and datetime.date.fromisoformat(f[0]) >= cutoff:
        n += 1
print(n)
' "$ledger" "$today" "${nwo:-$repo_key}" "$id")"
    if [ "$repeats" -ge 2 ]; then
      printf '%s\tALERT: merge-check: %s flaked %s times in 14 days on %s; quarantine it in its own PR or fix it\n' \
        "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$id" "$repeats" "${nwo:-$repo_key}" >> "$receipt_dir/alerts/alerts.log"
    fi
  done <<< "$1"
}

join_ids() {
  printf '%s\n' "$1" | awk 'NF { printf "%s%s", sep, $0; sep = ", " }'
}

quarantine_ids=""
flake_ids=""
outcome="red"
run_checks
if verdict_green; then
  outcome="green"
elif tests_only_red && classify_failures; then
  outcome="quarantined"
elif tests_only_red && [ "$no_retry" -eq 0 ]; then
  first_failed="$unquarantined_ids"
  printf 'merge-check: tests failed; rerunning the whole check once on %s\n' "$tested_sha" >> "$log_file"
  run_checks
  if verdict_green; then
    outcome="flake"
    flake_ids="${first_failed:-unidentified test}"
    record_flakes "$flake_ids"
  elif tests_only_red && classify_failures; then
    # Still failing only on quarantined tests: whatever else failed on the
    # first run and passed now was a flake, and is logged and reported too.
    outcome="quarantined"
    flake_ids="$(printf '%s\n' "$first_failed" | grep -vxF -f <(printf '%s\n' "$quarantine_ids") || true)"
    [ -z "$flake_ids" ] || record_flakes "$flake_ids"
  fi
fi

mc_state="failure"
sec_state="failure"
reason=""

case "$outcome" in
  green|quarantined|flake)
    mc_state="success"
    sec_state="success"
    sec_reason="security green"
    reason="ok"
    case "$outcome" in
      green) mc_reason="checks green, Tests: full" ;;
      quarantined)
        mc_reason="checks green, Tests: full; $(printf '%s\n' "$quarantine_ids" | awk 'NF' | wc -l | tr -d ' ') quarantined failures: $(join_ids "$quarantine_ids")"
        reason="ok; quarantined failures: $(join_ids "$quarantine_ids")"
        if [ -n "$flake_ids" ]; then
          mc_reason="checks green on retry; flake: $(join_ids "$flake_ids"); quarantined: $(join_ids "$quarantine_ids")"
          reason="$reason; flake: $(join_ids "$flake_ids")"
        fi
        ;;
      flake)
        mc_reason="checks green on retry; flake: $(join_ids "$flake_ids")"
        reason="ok on retry; flake: $(join_ids "$flake_ids")"
        ;;
    esac
    ;;
  *)
    quarantine_ids=""
    if [ -z "$overall_line" ]; then
      reason="no checks verdict (rc=$gate_rc)"
      mc_reason="failed: $reason"
      sec_reason="failed: $reason"
    elif [ "$tests_scope" != "full" ]; then
      reason="tests scope ${tests_scope:-unknown} != full"
      mc_reason="failed: $reason"
      sec_reason="failed: $reason"
    else
      mc_reason="checks failed rc=$gate_rc"
      if [ "$sec_row_status" = "pass" ]; then
        sec_reason="checks exited $gate_rc"
      else
        sec_reason="security ${sec_row_status:-failed} rc=$gate_rc"
      fi
      reason="gate exited $gate_rc (overall=$overall_line, security=${sec_row_status:-unknown}, non_sec_bad=$non_sec_bad)"
    fi
    ;;
esac

post_status "trellis/merge-check" "$mc_state" "$mc_reason"
post_status "trellis/security" "$sec_state" "$sec_reason"
write_receipt "$gate_rc" "$mc_state" "$sec_state" "$reason" "$cmd_str"

if [ "$mc_state" = "success" ] && [ "$sec_state" = "success" ]; then
  exit 0
fi
exit 1
