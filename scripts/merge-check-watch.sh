#!/usr/bin/env bash
# Laptop merge-check watcher (Spec 087 §6.15 W15, T47).
#
# Polls open PRs on split-enabled repositories, queues scripts/merge-check.sh
# for any PR head without a current producer result, marks open PRs as behind
# without running suites when the default branch moves, and emits an alert when
# any open PR head has waited longer than --alert-minutes (default 60) without a
# terminal producer result for the current default tip.
#
# It is also the one serial merge queue (owner answer 2026-12-11): before the
# head checks, each repo's PRs carrying the queue label (added by
# `trellis merge`) are landed one at a time, lowest PR number first, by
# scripts/merge-queue.sh. Queued PRs get no separate head check: the queue
# tests the merge commit it lands.
#
# Usage:
#   merge-check-watch.sh [--once] [--interval <seconds>] [--repos-file <path>]
#                        [--repo <dir>]... [--state-dir <dir>]
#                        [--alert-minutes <minutes>] [--alert-cmd <cmd>]
#                        [--label <name>] [--land push|api] [--queue-timeout <sec>]

set -euo pipefail

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(CDPATH='' cd -- "$SCRIPT_DIR/.." && pwd -P)"
PG_DIR="$REPO_ROOT/core-rules/skills/process-gate"
# shellcheck source=../core-rules/skills/process-gate/scripts/lib/common.sh
. "$PG_DIR/scripts/lib/common.sh"
# shellcheck source=../core-rules/skills/process-gate/scripts/lib/default-branch.sh
. "$PG_DIR/scripts/lib/default-branch.sh"

usage() {
  cat <<'EOF'
Usage: merge-check-watch.sh [--once] [--interval <sec>] [--repos-file <path>]
                            [--repo <dir>]... [--state-dir <dir>]
                            [--alert-minutes <min>] [--alert-cmd <cmd>]
                            [--job-timeout <sec>] [--label <name>]
                            [--land push|api] [--queue-timeout <sec>]

Polls open PRs on split-enabled repositories (or repos listed in --repos-file /
--repo) and runs scripts/merge-check.sh for heads needing producer results.
EOF
}

run_bounded() {
  local secs="$1"; shift
  if command -v timeout >/dev/null 2>&1; then
    local _t_rc=0
    timeout -k 30 "$secs" "$@" || _t_rc=$?
    [ "$_t_rc" -eq 137 ] && return 124
    return "$_t_rc"
  elif command -v gtimeout >/dev/null 2>&1; then
    local _t_rc=0
    gtimeout -k 30 "$secs" "$@" || _t_rc=$?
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
  printf 'merge-check-watch: %s\n' "$1" >&2
  exit 1
}

once=0
interval=60
repos_file="${TRELLIS_MERGE_WATCH_REPOS_FILE:-${HOME:?HOME is unset}/.config/trellis/merge-check-repos.conf}"
state_dir="${TRELLIS_MERGE_CHECK_STATE_DIR:-${HOME}/.local/state/trellis-merge-check}"
alert_minutes=60
alert_cmd="${TRELLIS_MERGE_WATCH_ALERT_CMD:-}"
job_timeout="${TRELLIS_MERGE_WATCH_JOB_TIMEOUT:-7500}"
queue_label="${TRELLIS_MERGE_QUEUE_LABEL:-trellis-merge-queue}"
queue_land="${TRELLIS_MERGE_QUEUE_LAND:-push}"
queue_timeout=""
explicit_repos=()

while [ "$#" -gt 0 ]; do
  case "$1" in
    --once) once=1; shift ;;
    --interval) [ "$#" -ge 2 ] || die "--interval requires seconds"; interval="$2"; shift 2 ;;
    --interval=*) interval="${1#--interval=}"; shift ;;
    --repos-file) [ "$#" -ge 2 ] || die "--repos-file requires a path"; repos_file="$2"; shift 2 ;;
    --repos-file=*) repos_file="${1#--repos-file=}"; shift ;;
    --repo) [ "$#" -ge 2 ] || die "--repo requires a directory"; explicit_repos+=("$2"); shift 2 ;;
    --repo=*) explicit_repos+=("${1#--repo=}"); shift ;;
    --state-dir) [ "$#" -ge 2 ] || die "--state-dir requires a path"; state_dir="$2"; shift 2 ;;
    --state-dir=*) state_dir="${1#--state-dir=}"; shift ;;
    --alert-minutes) [ "$#" -ge 2 ] || die "--alert-minutes requires minutes"; alert_minutes="$2"; shift 2 ;;
    --alert-minutes=*) alert_minutes="${1#--alert-minutes=}"; shift ;;
    --alert-cmd) [ "$#" -ge 2 ] || die "--alert-cmd requires a command"; alert_cmd="$2"; shift 2 ;;
    --alert-cmd=*) alert_cmd="${1#--alert-cmd=}"; shift ;;
    --job-timeout) [ "$#" -ge 2 ] || die "--job-timeout requires seconds"; job_timeout="$2"; shift 2 ;;
    --job-timeout=*) job_timeout="${1#--job-timeout=}"; shift ;;
    --label) [ "$#" -ge 2 ] || die "--label requires a name"; queue_label="$2"; shift 2 ;;
    --land) [ "$#" -ge 2 ] || die "--land requires push or api"; queue_land="$2"; shift 2 ;;
    --queue-timeout) [ "$#" -ge 2 ] || die "--queue-timeout requires seconds"; queue_timeout="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "unexpected argument: $1" ;;
  esac
done

case "$interval" in ''|0|*[!0-9]*) die "--interval must be a positive integer" ;; esac
case "$alert_minutes" in ''|0|*[!0-9]*) die "--alert-minutes must be a positive integer" ;; esac
case "$job_timeout" in ''|0|*[!0-9]*) die "--job-timeout must be a positive integer" ;; esac
# A landing may rebuild up to three times when the default branch moves.
[ -n "$queue_timeout" ] || queue_timeout=$((job_timeout * 3))
case "$queue_timeout" in ''|0|*[!0-9]*) die "--queue-timeout must be a positive integer" ;; esac
case "$queue_land" in push|api) ;; *) die "--land must be push or api" ;; esac

command -v gh >/dev/null 2>&1 || die "gh CLI is unavailable"

umask 077
mkdir -p "$state_dir/watch" "$state_dir/alerts" "$state_dir/worktrees"

# Remove leftover watcher-owned (`*-watch-<pid>-*`: merge-check and review
# worktrees, gate output and quarantine scratch files) whose owning watcher
# PID is no longer alive; never touch `direct-*` worktrees or another live
# watcher's worktrees (N-4).
prune_dead_watcher_worktrees() {
  local entry base rest wpid
  for entry in "$state_dir/worktrees/"*-watch-*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    base="${entry##*/}"
    rest="${base#*-watch-}"
    wpid="${rest%%-*}"
    case "$wpid" in
      ''|*[!0-9]*) continue ;;
      *)
        if ! kill -0 "$wpid" 2>/dev/null; then
          rm -rf "$entry" 2>/dev/null || true
        fi
        ;;
    esac
  done
}
prune_dead_watcher_worktrees
watch_seq=0

merge_check_bin="${TRELLIS_MERGE_CHECK_BIN:-$SCRIPT_DIR/merge-check.sh}"
merge_queue_bin="${TRELLIS_MERGE_QUEUE_BIN:-$SCRIPT_DIR/merge-queue.sh}"

# Discover candidate repositories: explicit --repo args, else lines in --repos-file,
# else active primary checkouts from `trellis registry list --json` when present.
list_candidate_repos() {
  local line
  if [ "${#explicit_repos[@]}" -gt 0 ]; then
    printf '%s\n' "${explicit_repos[@]}"
    return 0
  fi
  if [ -f "$repos_file" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      line="${line#"${line%%[![:space:]]*}"}"
      line="${line%"${line##*[![:space:]]}"}"
      case "$line" in ''|'#'*) continue ;; esac
      printf '%s\n' "$line"
    done < "$repos_file"
    return 0
  fi
  if [ -x "$SCRIPT_DIR/registry.sh" ]; then
    "$SCRIPT_DIR/registry.sh" list --json 2>/dev/null | python3 -I -c '
import json, sys
try:
    doc = json.load(sys.stdin)
except Exception:
    sys.exit(0)
seen = set()
for row in doc.get("worktrees", doc if isinstance(doc, list) else []):
    if not isinstance(row, dict):
        continue
    root = row.get("checkout_root") or row.get("worktree_root") or row.get("root")
    if isinstance(root, str) and root and root not in seen:
        seen.add(root)
        print(root)
' || true
  fi
}

# Check if repo is eligible for watcher polling: either explicitly listed (via
# --repo or --repos-file, which allows pre-flip green test PR verification in
# W15 rollout step 3 while PROCESS_GATE_SPLIT is still 0!), OR discovered via
# registry with PROCESS_GATE_SPLIT=1 at the default tip.
repo_is_watch_enabled() {
  local rdir="$1" def_tip="$2"
  if [ "${#explicit_repos[@]}" -gt 0 ] || [ -f "$repos_file" ]; then
    return 0
  fi
  (
    unset PROCESS_GATE_SPLIT PROCESS_GATE_STATUS_POSTER
    CLAUDE_PROJECT_DIR="$rdir"
    export CLAUDE_PROJECT_DIR
    unset CODEX_PROJECT_DIR
    pg_load_config --range="$def_tip..$def_tip" >/dev/null 2>&1 &&
      [ "${PROCESS_GATE_SPLIT:-1}" = "1" ] && [ -n "${PROCESS_GATE_STATUS_POSTER:-}" ]
  )
}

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

post_status() {
  local rdir="$1" nwo="$2" sha="$3" context="$4" state="$5" prefix="$6" suffix="$7" desc
  desc="$(format_status_desc "$prefix" "$suffix")"
  (cd "$rdir" && gh api "repos/$nwo/statuses/$sha" \
    -f "state=$state" \
    -f "context=$context" \
    -f "description=$desc" >/dev/null)
}

# Resolve expected status poster login for <rdir> at <def_tip> (Option A, I-8):
# - When PROCESS_GATE_SPLIT=1 at <def_tip>, PROCESS_GATE_STATUS_POSTER MUST be
#   explicitly declared in base local.config.sh; if missing, prints nothing so
#   the caller records a poll outage and refuses to post statuses.
# - When PROCESS_GATE_SPLIT=0 (pre-flip rollout step 3), falls back to the
#   active laptop `gh` user login (`gh api user --jq .login`).
resolve_expected_poster() {
  local rdir="$1" def_tip="$2" state_and_poster="" split_val="" poster=""
  state_and_poster="$(
    unset PROCESS_GATE_SPLIT PROCESS_GATE_STATUS_POSTER
    CLAUDE_PROJECT_DIR="$rdir"
    export CLAUDE_PROJECT_DIR
    unset CODEX_PROJECT_DIR
    if pg_load_config --range="$def_tip..$def_tip" >/dev/null 2>&1; then
      printf '%s\t%s\n' "${PROCESS_GATE_SPLIT:-1}" "${PROCESS_GATE_STATUS_POSTER:-}"
    else
      printf 'invalid\t\n'
    fi
  )"
  split_val="${state_and_poster%%$'\t'*}"
  poster="${state_and_poster#*$'\t'}"
  if [ "$split_val" = "invalid" ]; then
    return 0
  fi
  if [ "$split_val" = "1" ]; then
    # Option A: mandatory declared poster when split is on; no gh api user fallback.
    printf '%s' "$poster"
    return 0
  fi
  if [ -z "$poster" ]; then
    poster="$(cd "$rdir" && run_bounded 30 gh api user --jq '.login // empty' 2>/dev/null)" || poster=""
  fi
  printf '%s' "$poster"
}

# Inspect latest statuses on <sha> for trellis/merge-check and trellis/security:
# Prints "current" if BOTH newest entries exist, their creator.login matches
# <poster>, and their descriptions contain the exact 40-char <default_tip>;
# otherwise prints "needs-run".
head_status_disposition() {
  local rdir="$1" nwo="$2" sha="$3" def_tip="$4" poster="$5" raw=""
  [ -n "$poster" ] || { printf 'needs-run\n'; return 0; }
  raw="$(cd "$rdir" && run_bounded 60 gh api --paginate "repos/$nwo/commits/$sha/statuses" 2>/dev/null)" || raw=""
  [ -n "$raw" ] || { printf 'needs-run\n'; return 0; }
  python3 -I -c '
import json, sys
tip, poster = sys.argv[1], sys.argv[2]
raw = sys.stdin.read().strip()
if not raw or not poster:
    print("needs-run")
    sys.exit(0)
# gh api --paginate may concatenate JSON arrays; decode sequentially.
dec = json.JSONDecoder()
idx = 0
items = []
while idx < len(raw):
    while idx < len(raw) and raw[idx].isspace():
        idx += 1
    if idx >= len(raw):
        break
    obj, idx = dec.raw_decode(raw, idx)
    if isinstance(obj, list):
        items.extend(obj)
latest = {}
for entry in items:
    if not isinstance(entry, dict):
        continue
    ctx = entry.get("context")
    if ctx in ("trellis/merge-check", "trellis/security") and ctx not in latest:
        latest[ctx] = entry
if len(latest) < 2:
    print("needs-run")
    sys.exit(0)
for ctx in ("trellis/merge-check", "trellis/security"):
    st = latest[ctx].get("state")
    desc = latest[ctx].get("description") or ""
    creator = (latest[ctx].get("creator") or {}).get("login") or ""
    if st not in ("success", "failure", "error") or creator != poster or tip not in desc:
        print("needs-run")
        sys.exit(0)
print("current")
' "$def_tip" "$poster" <<< "$raw"
}

emit_alert() {
  local nwo="$1" pr="$2" head="$3" waited_min="$4"
  local msg="ALERT: merge-check-watch: $nwo PR #$pr (head ${head:0:12}) has waited ${waited_min}m (> ${alert_minutes}m) without a producer status"
  printf '%s\n' "$msg" >&2
  printf '%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$msg" >> "$state_dir/alerts/alerts.log"
  if [ -n "$alert_cmd" ]; then
    TRELLIS_ALERT_REPO="$nwo" TRELLIS_ALERT_PR="$pr" TRELLIS_ALERT_HEAD="$head" \
      TRELLIS_ALERT_MINUTES="$waited_min" TRELLIS_ALERT_MESSAGE="$msg" \
      bash -c "$alert_cmd" || true
  fi
}

now_epoch_fn() {
  TRELLIS_NOW_EPOCH="${TRELLIS_NOW_EPOCH:-}" python3 -I -c 'import os, time; print(int(os.environ.get("TRELLIS_NOW_EPOCH") or time.time()))'
}

emit_repo_outage_alert() {
  local label="$1" waited_min="$2" why="$3"
  local msg="ALERT: merge-check-watch: repo $label poll outage for ${waited_min}m (> ${alert_minutes}m): $why"
  printf '%s\n' "$msg" >&2
  printf '%s\t%s\n' "$(date -u +%Y-%m-%dT%H%M%SZ)" "$msg" >> "$state_dir/alerts/alerts.log"
  if [ -n "$alert_cmd" ]; then
    TRELLIS_ALERT_REPO="$label" TRELLIS_ALERT_PR="0" TRELLIS_ALERT_HEAD="" \
      TRELLIS_ALERT_MINUTES="$waited_min" TRELLIS_ALERT_MESSAGE="$msg" \
      bash -c "$alert_cmd" || true
  fi
}

record_poll_failure() {
  local path_key="$1" label="$2" why="$3" now_ep hb_file hb_ts waited_min alert_flag
  printf 'merge-check-watch: poll error for %s: %s\n' "$label" "$why" >&2
  now_ep="$(now_epoch_fn)"
  hb_file="$state_dir/watch/${path_key}.heartbeat"
  alert_flag="$state_dir/watch/${path_key}.heartbeat.alerted"
  if [ ! -f "$hb_file" ]; then
    printf '%s\n' "$now_ep" > "$hb_file"
    hb_ts="$now_ep"
  else
    IFS= read -r hb_ts < "$hb_file" || hb_ts="$now_ep"
  fi
  waited_min=$(( (now_ep - hb_ts) / 60 ))
  if [ "$waited_min" -ge "$alert_minutes" ] && [ ! -f "$alert_flag" ]; then
    emit_repo_outage_alert "$label" "$waited_min" "$why"
    : > "$alert_flag"
  fi
}

record_poll_success() {
  local path_key="$1"
  printf '%s\n' "$(now_epoch_fn)" > "$state_dir/watch/${path_key}.heartbeat"
  rm -f "$state_dir/watch/${path_key}.heartbeat.alerted"
}

poll_one_repo() {
  local rdir="$1" nwo="" default_branch="" default_tip="" repo_key="" path_key=""
  path_key="$(python3 -I -c 'import hashlib, sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest()[:16])' "$rdir")"
  if [ ! -d "$rdir" ]; then
    record_poll_failure "$path_key" "$rdir" "directory does not exist"
    return 0
  fi
  rdir="$(CDPATH='' cd -P -- "$rdir" && pwd -P)" || {
    record_poll_failure "$path_key" "$1" "cannot resolve physical path"
    return 0
  }
  path_key="$(python3 -I -c 'import hashlib, sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest()[:16])' "$rdir")"

  if ! nwo="$(cd "$rdir" && run_bounded 60 gh repo view --json nameWithOwner --jq '.nameWithOwner // empty' 2>/dev/null)" || [ -z "$nwo" ]; then
    record_poll_failure "$path_key" "$rdir" "gh repo view nameWithOwner failed"
    return 0
  fi

  if ! pg_resolve_default_branch "$rdir" >/dev/null 2>&1; then
    record_poll_failure "$path_key" "$nwo" "default-branch resolution failed"
    return 0
  fi
  default_branch="$PG_DEFAULT_BRANCH"
  default_tip="$PG_DEFAULT_TIP"

  if ! run_bounded 120 git -C "$rdir" fetch --no-tags -q origin "+refs/heads/$default_branch:refs/remotes/origin/$default_branch" >/dev/null 2>&1; then
    record_poll_failure "$path_key" "$nwo" "git fetch origin/$default_branch failed"
    return 0
  fi
  default_tip="$(git -C "$rdir" rev-parse --verify -q "refs/remotes/origin/$default_branch^{commit}" 2>/dev/null)" || {
    record_poll_failure "$path_key" "$nwo" "rev-parse origin/$default_branch failed"
    return 0
  }

  if ! repo_is_watch_enabled "$rdir" "$default_tip"; then
    # Not split-enabled; not an outage.
    record_poll_success "$path_key"
    return 0
  fi

  repo_key="$(printf '%s' "$nwo" | LC_ALL=C tr -c 'A-Za-z0-9._-' '_')"

  local expected_poster=""
  expected_poster="$(resolve_expected_poster "$rdir" "$default_tip")"
  if [ -z "$expected_poster" ]; then
    record_poll_failure "$path_key" "$nwo" "PROCESS_GATE_STATUS_POSTER missing (required when PROCESS_GATE_SPLIT=1) or unreadable at $default_tip"
    return 0
  fi

  local prs_raw="" prs_tsv=""
  if ! prs_raw="$(cd "$rdir" && run_bounded 60 gh pr list --state open --limit 200 --json number,headRefOid,baseRefName,isDraft,labels 2>/dev/null)"; then
    record_poll_failure "$path_key" "$nwo" "gh pr list failed"
    return 0
  fi
  local queued="" queued_pr queue_rc
  queued="$(jq -r --arg label "$queue_label" '[.[] | select(any(.labels[]?; .name == $label)) | .number] | sort | .[]' <<< "$prs_raw" 2>/dev/null)" || {
    record_poll_failure "$path_key" "$nwo" "gh pr list JSON parse failed"
    return 0
  }
  # The queue: one PR at a time; merge-queue.sh refuses drafts, other bases and
  # repos without the split, and says why on the PR head.
  while IFS= read -r queued_pr; do
    [ -n "$queued_pr" ] || continue
    watch_seq=$((watch_seq + 1))
    queue_rc=0
    run_bounded "$queue_timeout" "$merge_queue_bin" --repo "$rdir" --pr "$queued_pr" --land "$queue_land" \
      --label "$queue_label" --state-dir "$state_dir" --run-marker "watch-$$-${watch_seq}" || queue_rc=$?
    case "$queue_rc" in
      0|1|3) ;;
      124|142)
        printf 'merge-check-watch: merge queue timed out after %ss on %s PR #%s\n' "$queue_timeout" "$nwo" "$queued_pr" >&2
        rm -rf "$state_dir/worktrees/"*"-${repo_key}-pr${queued_pr}-watch-$$-${watch_seq}"* 2>/dev/null || true
        git -C "$rdir" worktree prune >/dev/null 2>&1 || true
        ;;
      *) printf 'merge-check-watch: merge queue exited %s on %s PR #%s\n' "$queue_rc" "$nwo" "$queued_pr" >&2 ;;
    esac
  done <<< "$queued"
  # A landing moves the default branch: judge the remaining PRs against the new tip.
  if [ -n "$queued" ]; then
    if ! run_bounded 120 git -C "$rdir" fetch --no-tags -q origin "+refs/heads/$default_branch:refs/remotes/origin/$default_branch" >/dev/null 2>&1 ||
       ! default_tip="$(git -C "$rdir" rev-parse --verify -q "refs/remotes/origin/$default_branch^{commit}" 2>/dev/null)"; then
      record_poll_failure "$path_key" "$nwo" "git fetch origin/$default_branch after the queue failed"
      return 0
    fi
  fi
  prs_tsv="$(jq -r --arg base "$default_branch" --arg label "$queue_label" '.[] | select((.isDraft | not) and .baseRefName == $base and (any(.labels[]?; .name == $label) | not)) | "\(.number)\t\(.headRefOid)"' <<< "$prs_raw" 2>/dev/null)" || {
    record_poll_failure "$path_key" "$nwo" "gh pr list JSON parse failed"
    return 0
  }
  if [ -z "$prs_tsv" ]; then
    record_poll_success "$path_key"
    return 0
  fi

  local pr_num head_sha disp now_epoch wait_file first_seen waited_min pr_ref poll_had_error=0 job_rc=0
  while IFS=$'\t' read -r pr_num head_sha; do
    [ -n "$pr_num" ] && [ -n "$head_sha" ] || continue
    now_epoch="$(now_epoch_fn)"
    wait_file="$state_dir/watch/${repo_key}-pr-${pr_num}-${head_sha}-${default_tip}.wait"

    disp="$(head_status_disposition "$rdir" "$nwo" "$head_sha" "$default_tip" "$expected_poster")"
    if [ "$disp" = "current" ]; then
      rm -f "$wait_file" "$state_dir/watch/${repo_key}-pr-${pr_num}-${head_sha}-${default_tip}.alerted"
      continue
    fi

    if [ ! -f "$wait_file" ]; then
      printf '%s\n' "$now_epoch" > "$wait_file"
      first_seen="$now_epoch"
    else
      IFS= read -r first_seen < "$wait_file" || first_seen="$now_epoch"
    fi
    waited_min=$(( (now_epoch - first_seen) / 60 ))
    if [ "$waited_min" -ge "$alert_minutes" ] &&
       [ ! -f "$state_dir/watch/${repo_key}-pr-${pr_num}-${head_sha}-${default_tip}.alerted" ]; then
      emit_alert "$nwo" "$pr_num" "$head_sha" "$waited_min"
      : > "$state_dir/watch/${repo_key}-pr-${pr_num}-${head_sha}-${default_tip}.alerted"
    fi

    # Fetch the PR head ref so we can test ancestry locally before launching a slot job.
    pr_ref="refs/trellis-merge-watch/pr-$pr_num"
    if ! run_bounded 120 git -C "$rdir" fetch --no-tags -q origin "+refs/pull/$pr_num/head:$pr_ref" >/dev/null 2>&1; then
      printf 'merge-check-watch: failed to fetch PR #%s head on %s\n' "$pr_num" "$nwo" >&2
      poll_had_error=1
      continue
    fi
    fetched_head="$(git -C "$rdir" rev-parse --verify -q "${pr_ref}^{commit}" 2>/dev/null)" || fetched_head=""
    git -C "$rdir" update-ref -d "$pr_ref" >/dev/null 2>&1 || true
    if [ "$fetched_head" != "$head_sha" ]; then
      printf 'merge-check-watch: PR #%s head moved during poll on %s (%s != %s)\n' "$pr_num" "$nwo" "$fetched_head" "$head_sha" >&2
      continue
    fi

    # If the branch does not contain the current default tip (including right
    # after the default branch moved), only mark it behind without running suites!
    if ! git -C "$rdir" merge-base --is-ancestor "$default_tip" "$head_sha" 2>/dev/null; then
      post_status "$rdir" "$nwo" "$head_sha" "trellis/merge-check" "failure" "behind $default_branch" " $default_tip"
      post_status "$rdir" "$nwo" "$head_sha" "trellis/security" "failure" "behind $default_branch" " $default_tip"
      rm -f "$wait_file"
      continue
    fi

    watch_seq=$((watch_seq + 1))
    local run_marker="watch-$$-${watch_seq}"
    job_rc=0
    run_bounded "$job_timeout" "$merge_check_bin" --repo "$rdir" --pr "$pr_num" --head "$head_sha" --receipt-dir "$state_dir" --run-marker "$run_marker" || job_rc=$?
    if [ "$job_rc" -eq 124 ] || [ "$job_rc" -eq 142 ]; then
      printf 'merge-check-watch: merge-check timed out after %ss on %s PR #%s (%s)\n' "$job_timeout" "$nwo" "$pr_num" "$head_sha" >&2
      rm -rf "$state_dir/worktrees/wt-${repo_key}-pr${pr_num}-${run_marker}-"* \
             "$state_dir/worktrees/gate-out-${repo_key}-pr${pr_num}-${run_marker}-"* 2>/dev/null || true
      git -C "$rdir" worktree prune >/dev/null 2>&1 || true
      post_status "$rdir" "$nwo" "$head_sha" "trellis/merge-check" "failure" "could not run: timeout" " (base $default_tip)" || poll_had_error=1
      post_status "$rdir" "$nwo" "$head_sha" "trellis/security" "failure" "could not run: timeout" " (base $default_tip)" || poll_had_error=1
    fi

    # Re-check disposition after merge-check finishes; clear wait timer if terminal status landed.
    disp="$(head_status_disposition "$rdir" "$nwo" "$head_sha" "$default_tip" "$expected_poster")"
    if [ "$disp" = "current" ]; then
      rm -f "$wait_file" "$state_dir/watch/${repo_key}-pr-${pr_num}-${head_sha}-${default_tip}.alerted"
    fi
  done <<< "$prs_tsv"

  if [ "$poll_had_error" -eq 0 ]; then
    record_poll_success "$path_key"
  else
    record_poll_failure "$path_key" "$nwo" "one or more PR jobs timed out or failed to fetch"
  fi
}

run_cycle() {
  local repo
  while IFS= read -r repo; do
    [ -n "$repo" ] || continue
    poll_one_repo "$repo"
  done < <(list_candidate_repos)
}

if [ "$once" -eq 1 ]; then
  run_cycle
  exit 0
fi

while :; do
  run_cycle
  sleep "$interval"
done
