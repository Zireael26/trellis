#!/usr/bin/env bash
# Laptop merge queue: land one queued PR (Spec 087 §6.15 W15, T48; owner answer
# 2026-12-11: one laptop process lands PRs one at a time).
#
# Usage:
#   merge-queue.sh --repo <dir> --pr <number> [--land push|api] [--state-dir <dir>]
#                  [--attempts <n>] [--label <name>] [--run-marker <token>] [--no-slot]
#
# merge-check-watch.sh calls this for each PR carrying the queue label
# (`trellis merge` adds it), one at a time. Steps:
#   1. Resolve the default branch and its tip; read PROCESS_GATE_SPLIT and
#      PROCESS_GATE_STATUS_POSTER from local.config.sh at that tip. The queue
#      lands only on repos whose base has the split on.
#   2. Require the PR open, not a draft, based on the default branch, still
#      labelled, and refs/pull/<n>/head equal to headRefOid.
#   3. run-all.sh --mode=review on the head, with gate config read from the live
#      tip (--config-base=left), not from where the PR branched; require REVIEW.
#   4. merge-check.sh --build-merge: build <tip> + head as a --no-ff merge commit
#      in a clean worktree, run --mode=checks on it, post both statuses on it.
#   5. Re-read the newest trellis/merge-check and trellis/security statuses on
#      the merge commit (pg_merge_statuses_verdict); both must be green.
#   6. Land. push (default): fast-forward the default branch to the tested merge
#      commit with a plain push, which GitHub rejects if the default moved; the
#      queue then rebuilds and retests. api: re-check the tip, then
#      gh pr merge --merge --match-head-commit <head>; the landing receipt
#      flags a race when the merge commit's first parent is not the tested tip.
#   7. Confirm GitHub marks the PR merged, drop the label, write a receipt.
# Progress and outcome are posted as trellis/merge-queue on the PR head.
#
# Exit: 0 landed, 1 refused (label removed, reason on trellis/merge-queue),
# 2 usage, 3 not landed this time (still queued; the next cycle retries).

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

die() {
  printf 'merge-queue: %s\n' "$1" >&2
  exit 2
}

repo_dir=""
pr_num=""
land="${TRELLIS_MERGE_QUEUE_LAND:-push}"
state_dir="${TRELLIS_MERGE_CHECK_STATE_DIR:-${HOME:?HOME is unset}/.local/state/trellis-merge-check}"
attempts=3
label="${TRELLIS_MERGE_QUEUE_LABEL:-trellis-merge-queue}"
run_marker=""
slot_args=()

while [ "$#" -gt 0 ]; do
  case "$1" in
    --repo) [ "$#" -ge 2 ] || die "--repo requires a directory"; repo_dir="$2"; shift 2 ;;
    --pr) [ "$#" -ge 2 ] || die "--pr requires a number"; pr_num="$2"; shift 2 ;;
    --land) [ "$#" -ge 2 ] || die "--land requires push or api"; land="$2"; shift 2 ;;
    --state-dir) [ "$#" -ge 2 ] || die "--state-dir requires a path"; state_dir="$2"; shift 2 ;;
    --attempts) [ "$#" -ge 2 ] || die "--attempts requires a number"; attempts="$2"; shift 2 ;;
    --label) [ "$#" -ge 2 ] || die "--label requires a name"; label="$2"; shift 2 ;;
    --run-marker) [ "$#" -ge 2 ] || die "--run-marker requires a token"; run_marker="$2"; shift 2 ;;
    --no-slot) slot_args=(--no-slot); shift ;;
    -h|--help) sed -n '2,31p' "$0"; exit 0 ;;
    *) die "unexpected argument: $1" ;;
  esac
done

[ -n "$repo_dir" ] && [ -d "$repo_dir" ] || die "--repo must be an existing directory"
repo_dir="$(CDPATH='' cd -P -- "$repo_dir" && pwd -P)"
case "$pr_num" in ''|*[!0-9]*|0) die "--pr must be a positive integer (got: $pr_num)" ;; esac
case "$land" in push|api) ;; *) die "--land must be push or api (got: $land)" ;; esac
case "$attempts" in ''|0|*[!0-9]*) die "--attempts must be a positive integer" ;; esac
[ -n "$run_marker" ] || run_marker="queue-$$-$(date -u +%s)"
case "$run_marker" in *[!A-Za-z0-9._-]*) die "--run-marker must use letters, digits, . _ -" ;; esac
command -v gh >/dev/null 2>&1 || die "gh CLI is unavailable"

gh_timeout="${TRELLIS_MERGE_CHECK_GH_TIMEOUT:-60}"
case "$gh_timeout" in ''|0|*[!0-9]*) gh_timeout=60 ;; esac
review_timeout="${TRELLIS_MERGE_QUEUE_REVIEW_TIMEOUT:-900}"
merged_wait="${TRELLIS_MERGE_QUEUE_MERGED_WAIT:-60}"
merge_check_bin="${TRELLIS_MERGE_CHECK_BIN:-$SCRIPT_DIR/merge-check.sh}"
runall_script="${TRELLIS_MERGE_QUEUE_RUNALL:-$PG_DIR/scripts/run-all.sh}"

bounded() {
  pg_default_branch_run_bounded "$gh_timeout" "$@"
}

umask 077
mkdir -p "$state_dir/logs" "$state_dir/landings" "$state_dir/worktrees"
log_file="$state_dir/logs/queue-pr-${pr_num}-$(date -u +%Y%m%dT%H%M%SZ).log"
: > "$log_file"
log() {
  printf '%s\n' "$*" >> "$log_file"
}

nwo="$(cd "$repo_dir" && bounded gh repo view --json nameWithOwner --jq '.nameWithOwner // empty' 2>/dev/null)" || nwo=""
[ -n "$nwo" ] || { printf 'merge-queue: cannot read nameWithOwner for %s\n' "$repo_dir" >&2; exit 3; }
repo_key="$(printf '%s' "$nwo" | LC_ALL=C tr -c 'A-Za-z0-9._-' '_')"

head=""
queue_status() {
  local state="$1" desc="$2"
  [ -n "$head" ] || return 0
  [ "${#desc}" -le 140 ] || desc="${desc:0:140}"
  (cd "$repo_dir" && bounded gh api "repos/$nwo/statuses/$head" \
    -f "state=$state" -f "context=trellis/merge-queue" -f "description=$desc" >/dev/null) ||
    log "could not post trellis/merge-queue $state on $head"
}

# drop_scratch: delete the hidden ref that published the queue's merge commit,
# and spend the head's merge request so it can never be replayed.
drop_scratch() {
  pg_queue_push "$repo_dir" ":$(pg_queue_ref "$pr_num")" >>"$log_file" 2>&1 ||
    log "hidden ref $(pg_queue_ref "$pr_num") not deleted"
  [ -n "$head" ] || return 0
  (cd "$repo_dir" && bounded gh api "repos/$nwo/statuses/$head" -f state=error -f context=trellis/merge-request \
    -f "description=spent by the merge queue" >/dev/null) || log "could not spend the merge request on $head"
}

# refuse <reason>: take the PR out of the queue and say why on its head.
refuse() {
  printf 'merge-queue: PR #%s refused: %s\n' "$pr_num" "$1" >&2
  log "refused: $1"
  queue_status failure "$1"
  drop_scratch
  (cd "$repo_dir" && bounded gh pr edit "$pr_num" --remove-label "$label" >/dev/null 2>&1) ||
    log "could not remove label $label from PR #$pr_num"
  exit 1
}

# later <reason>: leave the PR queued; the next cycle tries again.
later() {
  printf 'merge-queue: PR #%s not landed yet: %s\n' "$pr_num" "$1" >&2
  log "later: $1"
  queue_status pending "queued: $1"
  exit 3
}

review_wt=""
cleanup() {
  if [ -n "$review_wt" ] && [ -d "$review_wt" ]; then
    git -C "$repo_dir" worktree remove --force "$review_wt" >/dev/null 2>&1 || rm -rf "$review_wt"
    git -C "$repo_dir" worktree prune >/dev/null 2>&1 || true
  fi
  review_wt=""
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# pr_snapshot: read the PR; prints state, isDraft, baseRefName, headRefName,
# headRefOid and whether it carries the queue label, separated by 0x1f (no
# refname holds a control character, and empty fields must not collapse).
pr_snapshot() {
  local raw
  raw="$(cd "$repo_dir" && bounded gh pr view "$pr_num" --json state,isDraft,baseRefName,headRefName,headRefOid,labels 2>/dev/null)" || return 1
  python3 -I -c '
import json, sys
d = json.loads(sys.argv[1])
labels = [l.get("name") for l in d.get("labels") or [] if isinstance(l, dict)]
print("\x1f".join([str(d.get("state")), str(d.get("isDraft")).lower(), d.get("baseRefName") or "",
                 d.get("headRefName") or "", d.get("headRefOid") or "", "yes" if sys.argv[2] in labels else "no"]))
' "$raw" "$label"
}

attempt=0
while [ "$attempt" -lt "$attempts" ]; do
  attempt=$((attempt + 1))
  log "attempt $attempt of $attempts"

  # 1. Default branch, tip and base config.
  pg_resolve_default_branch "$repo_dir" >/dev/null 2>>"$log_file" || later "default branch unresolved"
  default_branch="$PG_DEFAULT_BRANCH"
  tip="$PG_DEFAULT_TIP"
  bounded git -C "$repo_dir" fetch --no-tags -q origin "+refs/heads/$default_branch:refs/remotes/origin/$default_branch" \
    >>"$log_file" 2>&1 || later "fetch of $default_branch failed"
  tip="$(git -C "$repo_dir" rev-parse --verify -q "refs/remotes/origin/$default_branch^{commit}")" || later "no local $default_branch"
  cfg="$(
    unset PROCESS_GATE_SPLIT PROCESS_GATE_STATUS_POSTER
    CLAUDE_PROJECT_DIR="$repo_dir"
    export CLAUDE_PROJECT_DIR
    unset CODEX_PROJECT_DIR
    if pg_load_config --range="$tip..$tip" >/dev/null 2>&1; then
      printf '%s\t%s\n' "${PROCESS_GATE_SPLIT:-1}" "${PROCESS_GATE_STATUS_POSTER:-}"
    else
      printf 'invalid\t\n'
    fi
  )"
  split="${cfg%%$'\t'*}"
  poster="${cfg#*$'\t'}"

  # 2. PR state.
  snap="$(pr_snapshot)" || later "gh pr view failed"
  IFS=$'\x1f' read -r pr_state pr_draft pr_base head_ref head pr_labelled <<< "$snap"
  [ "$pr_labelled" = yes ] || { log "not queued"; exit 0; }
  [ "$pr_state" = OPEN ] || refuse "PR is $pr_state"
  [ "$pr_draft" = false ] || refuse "PR is a draft"
  [ "$pr_base" = "$default_branch" ] || refuse "PR base is $pr_base, not $default_branch"
  case "$head" in [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;; *) later "PR head is not a 40-character SHA" ;; esac
  [ "$split" = 1 ] || refuse "split is off at $default_branch; land with trellis merge"
  [ -n "$poster" ] || refuse "PROCESS_GATE_STATUS_POSTER missing at $default_branch"
  bounded git -C "$repo_dir" fetch --no-tags -q origin "+refs/pull/$pr_num/head:refs/trellis-merge-queue/pr-$pr_num" \
    >>"$log_file" 2>&1 || later "fetch of PR head failed"
  fetched="$(git -C "$repo_dir" rev-parse --verify -q "refs/trellis-merge-queue/pr-$pr_num^{commit}")" || fetched=""
  git -C "$repo_dir" update-ref -d "refs/trellis-merge-queue/pr-$pr_num" >/dev/null 2>&1 || true
  [ "$fetched" = "$head" ] || later "PR head moved while reading it"
  # A label is not a request: trellis merge records one on this exact head,
  # for this PR, no older than the newest event that added the label.
  label_events="$(cd "$repo_dir" && bounded gh api --paginate "repos/$nwo/issues/$pr_num/events" 2>>"$log_file")" ||
    later "could not read label events on PR #$pr_num"
  label_time="$(python3 -I -c '
import json, sys
label, raw = sys.argv[1], sys.stdin.read()
dec, idx, newest = json.JSONDecoder(), 0, ""
while idx < len(raw):
    while idx < len(raw) and raw[idx].isspace():
        idx += 1
    if idx >= len(raw):
        break
    obj, idx = dec.raw_decode(raw, idx)
    for e in obj if isinstance(obj, list) else []:
        if isinstance(e, dict) and e.get("event") == "labeled" and (e.get("label") or {}).get("name") == label:
            newest = max(newest, e.get("created_at") or "")
print(newest)
' "$label" <<< "$label_events" 2>/dev/null)" || label_time=""
  head_statuses="$(cd "$repo_dir" && bounded gh api --paginate "repos/$nwo/commits/$head/statuses" 2>>"$log_file")" ||
    later "could not read statuses on $head"
  pg_merge_request_verdict "$poster" "$pr_num" "$label_time" <<< "$head_statuses" ||
    refuse "no trellis merge request on head $head; run trellis merge $pr_num"
  queue_status pending "testing on $default_branch $tip"

  # 3. Review rows against the live tip.
  review_wt="$(mktemp -d "$state_dir/worktrees/review-${repo_key}-pr${pr_num}-${run_marker}-XXXXXX")"
  rmdir "$review_wt"
  git -C "$repo_dir" worktree add --quiet --detach "$review_wt" "$head" >>"$log_file" 2>&1 || later "review worktree failed"
  review_rc=0
  review_out_file="$(umask 077 && mktemp "$state_dir/worktrees/review-out-${repo_key}-pr${pr_num}-XXXXXX")"
  (cd "$review_wt" && pg_default_branch_run_bounded "$review_timeout" env -u BASH_ENV -u ENV \
    CLAUDE_PROJECT_DIR="$review_wt" HUSKY=0 bash -p "$runall_script" --mode=review --config-base=left \
    "--range=$tip...$head" "--branch=$head_ref") >"$review_out_file" 2>&1 || review_rc=$?
  cat "$review_out_file" >> "$log_file"
  review_ok=0
  if [ "$review_rc" -eq 0 ] && awk '
    /^## process-gate verdict \(mode=review\)$/ { headers++; inside = 1; next }
    /^## Findings$/ { inside = 0; next }
    inside && /^Overall: / {
      overall_count++
      overall = substr($0, 10)
      next
    }
    inside && /^(PR hygiene|Secrets|Bypass markers|Tests & coverage|Docs discipline|Stack profile|Security \(diff\)|Anti-slop|Review):/ {
      val = $0
      sub(/^[^:]*:[[:space:]]*/, "", val)
      if (val !~ /(^|[[:space:]])pass([[:space:]]|$)/ && val !~ /(^|[[:space:]])n\/a([[:space:]]|$)/ && val !~ /(^|[[:space:]])notice([[:space:]]|$)/) bad++
    }
    END {
      if (headers == 1 && overall_count == 1 && overall == "REVIEW" && bad == 0) exit 0
      exit 1
    }
  ' "$review_out_file"; then
    review_ok=1
  fi
  rm -f "$review_out_file"
  cleanup
  if [ "$review_ok" -ne 1 ]; then
    refuse "review blocked (rc=$review_rc) on $default_branch $tip"
  fi

  # 4. Build and check the merge commit.
  mc_rc=0
  "$merge_check_bin" ${slot_args[@]+"${slot_args[@]}"} --repo "$repo_dir" --pr "$pr_num" --head "$head" \
    --build-merge --base "$tip" --receipt-dir "$state_dir" --run-marker "$run_marker-$attempt" \
    >>"$log_file" 2>&1 || mc_rc=$?
  case "$mc_rc" in
    0) ;;
    3) log "$default_branch moved before the merge was built"; continue ;;
    4) refuse "merge conflict with $default_branch $tip" ;;
    *) refuse "checks failed on the merge commit (see trellis/merge-check, base $tip)" ;;
  esac
  receipt="$(pg_merge_build_receipt "$state_dir" "$pr_num" "$head" "$tip")"
  merge_sha="$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["tested_commit"])' "$receipt" 2>/dev/null)" ||
    refuse "merge-check receipt unreadable: $receipt"
  git -C "$repo_dir" cat-file -e "$merge_sha^{commit}" 2>/dev/null || refuse "tested merge commit $merge_sha is not in $repo_dir"
  [ "$(git -C "$repo_dir" rev-parse "$merge_sha^1")" = "$tip" ] && [ "$(git -C "$repo_dir" rev-parse "$merge_sha^2")" = "$head" ] ||
    refuse "tested commit $merge_sha is not $tip + $head"

  # 5. The landing decision reads what was posted, not what merge-check said.
  statuses="$(cd "$repo_dir" && bounded gh api --paginate "repos/$nwo/commits/$merge_sha/statuses" 2>>"$log_file")" ||
    later "could not read statuses on $merge_sha"
  if ! verdict="$(pg_merge_statuses_verdict "$tip" "$poster" <<< "$statuses")"; then
    refuse "merge commit statuses not green: ${verdict#red$'\t'}"
  fi

  # The author may have pushed while the suite ran: land only the tested head.
  snap="$(pr_snapshot)" || later "gh pr view failed before landing"
  IFS=$'\x1f' read -r pr_state pr_draft pr_base head_ref now_head pr_labelled <<< "$snap"
  if [ "$pr_labelled" != yes ]; then
    log "label removed while testing; not landing"
    pg_queue_push "$repo_dir" ":$(pg_queue_ref "$pr_num")" >>"$log_file" 2>&1 || log "hidden ref not deleted"
    exit 0
  fi
  [ "$pr_state" = OPEN ] && [ "$pr_draft" = false ] && [ "$pr_base" = "$default_branch" ] ||
    refuse "PR changed while testing ($pr_state, draft $pr_draft, base $pr_base)"
  [ "$now_head" = "$head" ] || later "PR head moved to $now_head while testing"

  # 6. Land.
  landed=""
  if [ "$land" = push ]; then
    # A plain (never forced) push of the tested commit: GitHub refuses it unless
    # it fast-forwards the default branch (pg_queue_push says why the clone's
    # pre-push hook is not loaded for it).
    if pg_queue_push "$repo_dir" "$merge_sha:refs/heads/$default_branch" >>"$log_file" 2>&1; then
      landed="$merge_sha"
    else
      now_tip="$(bounded git -C "$repo_dir" ls-remote origin "refs/heads/$default_branch" 2>/dev/null | awk '{print $1}')" || now_tip=""
      if [ -n "$now_tip" ] && [ "$now_tip" != "$tip" ]; then
        log "push rejected: $default_branch moved to $now_tip; rebuilding"
        continue
      fi
      later "push of $merge_sha to $default_branch failed"
    fi
  else
    now_tip="$(bounded git -C "$repo_dir" ls-remote origin "refs/heads/$default_branch" 2>/dev/null | awk '{print $1}')" || now_tip=""
    if [ "$now_tip" != "$tip" ]; then
      log "$default_branch moved to ${now_tip:-unknown}; rebuilding"
      continue
    fi
    (cd "$repo_dir" && bounded gh pr merge "$pr_num" --merge --match-head-commit "$head" >>"$log_file" 2>&1) ||
      later "gh pr merge failed"
    landed="$(cd "$repo_dir" && bounded gh pr view "$pr_num" --json mergeCommit --jq '.mergeCommit.oid // empty' 2>/dev/null)" || landed=""
    [ -n "$landed" ] || later "merged, but the merge commit could not be read"
  fi
  break
done
[ -n "${landed:-}" ] || later "$default_branch kept moving ($attempts attempts)"

# 7. Confirm and record.
bounded git -C "$repo_dir" fetch --no-tags -q origin "+refs/heads/$default_branch:refs/remotes/origin/$default_branch" \
  >>"$log_file" 2>&1 || log "post-landing fetch failed"
first_parent="$(git -C "$repo_dir" rev-parse --verify -q "$landed^1" 2>/dev/null)" || first_parent=""
race=false
[ "$first_parent" = "$tip" ] || race=true
pr_state_after=""
waited=0
while :; do
  pr_state_after="$(cd "$repo_dir" && bounded gh pr view "$pr_num" --json state --jq '.state' 2>/dev/null)" || pr_state_after=""
  [ "$pr_state_after" != MERGED ] || break
  [ "$waited" -lt "$merged_wait" ] || break
  sleep 5
  waited=$((waited + 5))
done
(cd "$repo_dir" && bounded gh pr edit "$pr_num" --remove-label "$label" >/dev/null 2>&1) ||
  log "could not remove label $label from PR #$pr_num"
drop_scratch
python3 -I -c '
import json, sys
(path, repo, nwo, pr, head, branch, tip, tested, landed, first_parent, race, method,
 pr_state, receipt, attempt, log_path) = sys.argv[1:]
doc = {
    "schema_version": 1,
    "repo": repo,
    "name_with_owner": nwo,
    "pr": int(pr),
    "head": head,
    "default_branch": branch,
    "default_tip": tip,
    "tested_commit": tested,
    "landed_commit": landed,
    "first_parent": first_parent,
    "race": race == "true",
    "land_method": method,
    "pr_state_after_landing": pr_state,
    "merge_check_receipt": receipt,
    "attempts": int(attempt),
    "log_path": log_path,
}
with open(path, "w", encoding="utf-8") as fh:
    json.dump(doc, fh, indent=2)
    fh.write("\n")
' "$state_dir/landings/pr-${pr_num}-${head}.json" "$repo_dir" "$nwo" "$pr_num" "$head" "$default_branch" "$tip" \
  "$merge_sha" "$landed" "$first_parent" "$race" "$land" "${pr_state_after:-unknown}" "$receipt" "$attempt" "$log_file"

if [ "$pr_state_after" = MERGED ]; then
  queue_status success "landed ${landed:0:12} on $default_branch"
else
  queue_status success "landed ${landed:0:12} on $default_branch; GitHub shows the PR ${pr_state_after:-unknown}"
  printf 'merge-queue: landed %s but GitHub shows PR #%s as %s\n' "$landed" "$pr_num" "${pr_state_after:-unknown}" >&2
fi
[ "$race" = false ] || printf 'merge-queue: race: %s first parent %s is not the tested tip %s\n' "$landed" "$first_parent" "$tip" >&2
exit 0
