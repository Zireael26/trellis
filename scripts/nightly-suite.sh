#!/usr/bin/env bash
# Laptop nightly full suite on each repo's default tip (Spec 087 §6.15 W15;
# owner answer 2026-12-11: a safety net, not the merge gate).
#
# Usage:
#   nightly-suite.sh [--repo <dir>]... [--repos-file <path>] [--state-dir <dir>]
#                    [--runs <n>] [--no-revert-pr] [--alert-cmd <cmd>]
#
# For each repo: fetch the default tip and run merge-check.sh --commit on it, the
# whole check with quarantined tests included (their failures are reported; an
# expired or invalid quarantine list fails the night). A failing tip is rerun
# until it has failed --runs times (default 3); one pass makes it a flake, which
# is logged, not a failure. A new failure is bisected over the first-parent
# history since the last green night, each step run up to --runs times and bad
# only when every run fails, and the culprit gets a revert PR on a new branch.
# Nothing here pushes to the default branch.

set -euo pipefail

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(CDPATH='' cd -- "$SCRIPT_DIR/.." && pwd -P)"
PG_DIR="$REPO_ROOT/core-rules/skills/process-gate"
# shellcheck source=../core-rules/skills/process-gate/scripts/lib/default-branch.sh
. "$PG_DIR/scripts/lib/default-branch.sh"

die() {
  printf 'nightly-suite: %s\n' "$1" >&2
  exit 2
}

repos_file="${TRELLIS_MERGE_WATCH_REPOS_FILE:-${HOME:?HOME is unset}/.config/trellis/merge-check-repos.conf}"
state_dir="${TRELLIS_MERGE_CHECK_STATE_DIR:-$HOME/.local/state/trellis-merge-check}"
runs=3
revert_pr=1
alert_cmd="${TRELLIS_MERGE_WATCH_ALERT_CMD:-}"
explicit_repos=()

while [ "$#" -gt 0 ]; do
  case "$1" in
    --repo) [ "$#" -ge 2 ] || die "--repo requires a directory"; explicit_repos+=("$2"); shift 2 ;;
    --repos-file) [ "$#" -ge 2 ] || die "--repos-file requires a path"; repos_file="$2"; shift 2 ;;
    --state-dir) [ "$#" -ge 2 ] || die "--state-dir requires a path"; state_dir="$2"; shift 2 ;;
    --runs) [ "$#" -ge 2 ] || die "--runs requires a number"; runs="$2"; shift 2 ;;
    --no-revert-pr) revert_pr=0; shift ;;
    --alert-cmd) [ "$#" -ge 2 ] || die "--alert-cmd requires a command"; alert_cmd="$2"; shift 2 ;;
    -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
    *) die "unexpected argument: $1" ;;
  esac
done
case "$runs" in ''|0|*[!0-9]*) die "--runs must be a positive integer" ;; esac
command -v gh >/dev/null 2>&1 || die "gh CLI is unavailable"

umask 077
mkdir -p "$state_dir/nightly" "$state_dir/alerts" "$state_dir/worktrees"
merge_check_bin="${TRELLIS_MERGE_CHECK_BIN:-$SCRIPT_DIR/merge-check.sh}"
today="${TRELLIS_TODAY:-$(date -u +%Y-%m-%d)}"
seq_n=0
night_failed=0
net_timeout="${TRELLIS_MERGE_CHECK_GH_TIMEOUT:-120}"
case "$net_timeout" in ''|0|*[!0-9]*) net_timeout=120 ;; esac
# Every network call is bounded: a stalled remote must not hang the oneshot unit.
net() {
  pg_default_branch_run_bounded "$net_timeout" "$@"
}

alert() {
  local msg="ALERT: nightly-suite: $1"
  printf '%s\n' "$msg" >&2
  printf '%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$msg" >> "$state_dir/alerts/alerts.log"
  if [ -n "$alert_cmd" ]; then
    TRELLIS_ALERT_MESSAGE="$msg" bash -c "$alert_cmd" || true
  fi
}

list_repos() {
  local line
  if [ "${#explicit_repos[@]}" -gt 0 ]; then
    printf '%s\n' "${explicit_repos[@]}"
    return 0
  fi
  [ -f "$repos_file" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    case "$line" in ''|'#'*) continue ;; esac
    printf '%s\n' "$line"
  done < "$repos_file"
}

# probe <dir> <sha>: one full check of <sha>; 0 when green.
probe() {
  seq_n=$((seq_n + 1))
  "$merge_check_bin" --repo "$1" --commit "$2" --no-retry --receipt-dir "$state_dir" \
    --run-marker "nightly-$$-$seq_n" >>"$log_file" 2>&1
}

# bad <dir> <sha>: 0 when <sha> fails every one of --runs checks. A pass after
# a failure is a flake: logged, and <sha> counts as good.
bad() {
  local i
  for i in $(seq 1 "$runs"); do
    if probe "$1" "$2"; then
      [ "$i" -eq 1 ] || printf '%s\t%s\t%s\tflake: failed %s of %s runs\n' "$today" "$repo_key" "$2" "$((i - 1))" "$i" \
        >> "$state_dir/nightly/flakes.tsv"
      return 1
    fi
  done
  return 0
}

open_revert_pr() {
  local dir="$1" culprit="$2" tip="$3" branch wt parents subject body url
  branch="revert/nightly-${culprit:0:12}"
  if [ -n "$(cd "$dir" && net gh pr list --state open --head "$branch" --json number --jq '.[].number' 2>/dev/null)" ]; then
    printf 'revert PR for %s already open\n' "$culprit" >> "$log_file"
    return 0
  fi
  wt="$(mktemp -d "$state_dir/worktrees/nightly-revert-${repo_key}-XXXXXX")"
  rmdir "$wt"
  git -C "$dir" worktree add --quiet --detach "$wt" "$tip" >>"$log_file" 2>&1 || { alert "$nwo: revert worktree failed"; return 1; }
  parents="$(git -C "$dir" rev-list --parents -n 1 "$culprit" | wc -w | tr -d ' ')"
  if [ "$parents" -gt 2 ]; then
    git -C "$wt" revert --no-commit -m 1 "$culprit" >>"$log_file" 2>&1 || parents=fail
  else
    git -C "$wt" revert --no-commit "$culprit" >>"$log_file" 2>&1 || parents=fail
  fi
  if [ "$parents" = fail ]; then
    git -C "$wt" revert --abort >/dev/null 2>&1 || true
    git -C "$dir" worktree remove --force "$wt" >/dev/null 2>&1 || rm -rf "$wt"
    alert "$nwo: revert of $culprit does not apply cleanly on $default_branch $tip; revert by hand"
    return 1
  fi
  subject="revert: undo ${culprit:0:12} after nightly suite failure"
  body="This reverts commit $culprit.

The nightly full suite on $default_branch failed at $tip in $runs of $runs runs,
and a bisect with $runs runs per step points at this commit."
  git -C "$wt" commit --quiet -m "$subject" -m "$body" >>"$log_file" 2>&1 &&
    net git -C "$wt" push --quiet origin "HEAD:refs/heads/$branch" >>"$log_file" 2>&1 &&
    url="$(cd "$dir" && net gh pr create --base "$default_branch" --head "$branch" --title "$subject" --body "$body" 2>>"$log_file")" ||
    url=""
  git -C "$dir" worktree remove --force "$wt" >/dev/null 2>&1 || rm -rf "$wt"
  git -C "$dir" worktree prune >/dev/null 2>&1 || true
  if [ -n "$url" ]; then
    alert "$nwo: nightly failure bisected to $culprit; revert PR $url"
  else
    alert "$nwo: nightly failure bisected to $culprit; opening the revert PR failed (log $log_file)"
  fi
}

night_one() {
  local dir="$1" tip qtmp qout last_green list n lo hi mid culprit
  dir="$(CDPATH='' cd -P -- "$dir" && pwd -P)" || { alert "$1: not a directory"; return 0; }
  nwo="$(cd "$dir" && net gh repo view --json nameWithOwner --jq '.nameWithOwner // empty' 2>/dev/null)" || nwo=""
  [ -n "$nwo" ] || { alert "$dir: gh repo view failed"; night_failed=1; return 0; }
  repo_key="$(printf '%s' "$nwo" | LC_ALL=C tr -c 'A-Za-z0-9._-' '_')"
  log_file="$state_dir/nightly/${repo_key}-$(date -u +%Y%m%dT%H%M%SZ).log"
  : > "$log_file"
  pg_resolve_default_branch "$dir" >/dev/null 2>>"$log_file" || { alert "$nwo: default branch unresolved"; night_failed=1; return 0; }
  default_branch="$PG_DEFAULT_BRANCH"
  net git -C "$dir" fetch --no-tags -q origin "+refs/heads/$default_branch:refs/remotes/origin/$default_branch" >>"$log_file" 2>&1 ||
    { alert "$nwo: fetch failed"; night_failed=1; return 0; }
  tip="$(git -C "$dir" rev-parse "refs/remotes/origin/$default_branch^{commit}")"

  for qpath in .claude/skills/process-gate-local/quarantine.tsv .agents/skills/process-gate-local/quarantine.tsv; do
    qtmp="$(mktemp "$state_dir/worktrees/nightly-quarantine-XXXXXX")"
    if git -C "$dir" show "$tip:$qpath" > "$qtmp" 2>/dev/null &&
       ! qout="$(python3 -I "$PG_DIR/scripts/lib/quarantine.py" validate --list "$qtmp" --today "$today")"; then
      alert "$nwo: quarantine list $qpath at $tip is invalid or has expired entries: $qout"
      night_failed=1
    fi
    rm -f "$qtmp"
  done

  if ! bad "$dir" "$tip"; then
    printf '%s\n' "$tip" > "$state_dir/nightly/${repo_key}.last-green"
    printf 'green %s\n' "$tip" >> "$log_file"
    return 0
  fi
  night_failed=1
  last_green=""
  [ ! -f "$state_dir/nightly/${repo_key}.last-green" ] || IFS= read -r last_green < "$state_dir/nightly/${repo_key}.last-green" || true
  if [ -z "$last_green" ] || ! git -C "$dir" merge-base --is-ancestor "$last_green" "$tip" 2>/dev/null; then
    alert "$nwo: nightly suite fails at $default_branch $tip and there is no earlier green night to bisect from"
    return 0
  fi
  list=()
  while IFS= read -r culprit; do list+=("$culprit"); done < <(git -C "$dir" rev-list --first-parent --reverse "$last_green..$tip")
  n="${#list[@]}"
  if [ "$n" -eq 0 ]; then
    alert "$nwo: nightly suite fails at $default_branch $tip, which passed on an earlier night (toolchain or date drift?)"
    return 0
  fi
  lo=-1
  hi=$((n - 1))
  while [ $((hi - lo)) -gt 1 ]; do
    mid=$(((lo + hi) / 2))
    if bad "$dir" "${list[$mid]}"; then hi="$mid"; else lo="$mid"; fi
  done
  culprit="${list[$hi]}"
  printf 'culprit %s\n' "$culprit" >> "$log_file"
  # The first commit after the last green night: before blaming it, check the
  # baseline still passes. If it fails too, the toolchain or the date moved.
  if [ "$hi" -eq 0 ] && bad "$dir" "$last_green"; then
    alert "$nwo: nightly suite fails at $default_branch $tip and at the last green $last_green too (toolchain or date drift?); no revert PR"
    return 0
  fi
  if [ "$revert_pr" -eq 1 ]; then
    open_revert_pr "$dir" "$culprit" "$tip"
  else
    alert "$nwo: nightly failure at $tip bisected to $culprit"
  fi
}

while IFS= read -r repo; do
  [ -n "$repo" ] || continue
  night_one "$repo"
done < <(list_repos)
exit "$night_failed"
