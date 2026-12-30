#!/usr/bin/env bash
# Gate 1: PR hygiene — branch name, commit format, PR title and body, and no
# AI attribution.
# Usage: check-pr.sh [--range=<gitspec>] [--mode=push|merge] [--pr-title=<title>] [--branch=<name>]

set -euo pipefail

SKILL_DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=lib/common.sh
. "$SKILL_DIR/scripts/lib/common.sh"
# shellcheck source=lib/pr.sh
. "$SKILL_DIR/scripts/lib/pr.sh"

pr_title_arg=""
pr_title_set=0
mode_arg=""
mode_set=0
pr_status_file=""
first_push=0 # run-all.sh only: a proven first push to an empty repository
published_tips="" # run-all.sh only: what the pushed remote's branches hold, asked live
for arg in "$@"; do
  case "$arg" in
    --pr-title=*)
      pr_title_arg="${arg#--pr-title=}"
      pr_title_set=1
      ;;
    --mode=*)
      mode_arg="${arg#--mode=}"
      mode_set=1
      ;;
    --status-file=*)
      pr_status_file="${arg#--status-file=}"
      ;;
    --first-push) first_push=1 ;;
    --published-tips=*) published_tips="${arg#--published-tips=}" ;;
  esac
done

effective_mode="${PG_MODE:-merge}"
if [ "$mode_set" -eq 1 ]; then
  effective_mode="$mode_arg"
fi
case "$effective_mode" in
  push) effective_mode="push" ;;
  *)    effective_mode="merge" ;;
esac

PROJECT_DIR="$(pg_project_dir)" || PROJECT_DIR=""
if [ -n "$PROJECT_DIR" ] && [ -d "$PROJECT_DIR" ]; then
  cd "$PROJECT_DIR"
  PROJECT_DIR="$PWD"
fi

pg_load_config "$@" || exit 1
RANGE="$(pg_parse_range "$@")"

explicit_branch=""
for arg in "$@"; do
  case "$arg" in
    --branch=*) explicit_branch="${arg#--branch=}" ;;
  esac
done

worst="pass"
findings=()
SUBJECT_RE='^(pi-agent|codex|feat|fix|refactor|chore|docs|style|test|perf|build|ci|revert)(\([a-z0-9.-]+\))?!?: .{1,}$'

# --- Branch name -----------------------------------------------------------
branch=""
if [ -n "$explicit_branch" ]; then
  branch="$explicit_branch"
elif ! branch="$(git rev-parse --abbrev-ref HEAD 2>/dev/null)"; then
  findings+=("branch: unable to determine current branch")
  worst="fail"
fi

if [ "$worst" != "fail" ]; then
  if [ "$branch" = "HEAD" ] || [ -z "$branch" ]; then
    pg_log info "detached HEAD; skipping branch-name check"
  elif [ "$branch" = "main" ] || [ "$branch" = "master" ]; then
    pg_log info "on $branch; branch-name check is N/A"
  else
    # Invariant: allowed branches are `pi-agent-*` (producer @tintinweb/pi-subagents worktree.js:70)
    # and `<type>/<kebab-slug>` where type ∈ {codex, feature, feat, fix, chore, docs, refactor, test, perf, build, ci, revert}.
    # Producer contract: `feature/<slug>` is the conventional feature-branch
    # prefix; the spec skill creates no branch.
    if ! printf "%s" "$branch" | grep -qE '^(pi-agent-[a-z0-9][a-z0-9-]*|(codex|feature|feat|fix|chore|docs|refactor|test|perf|build|ci|revert)/[a-z0-9][a-z0-9-]*)$'; then
      findings+=("branch:$branch — does not match <type>/<kebab-slug>")
      if [ "$worst" = "pass" ]; then
        worst="notice"
      fi
    fi
  fi
fi

# --- Commit messages -------------------------------------------------------
declare -a bad_subjects=()
declare -a long_subjects=()
commit_subjects=""
# A push answers for the messages it adds to the remote. A commit that a branch
# there already holds, say one merged in from it, cannot be reworded without
# rewriting published history, so it is left out here. The branch tips come from
# the dispatcher's live lookup, never from local remote-tracking refs, which
# anyone can write; a tip that was not fetched yet leaves nothing out. The
# secrets and diff checks still read the whole range.
published=""
# Local replace refs and grafts would show another history than the pushed one.
export GIT_NO_REPLACE_OBJECTS=1 GIT_GRAFT_FILE=/dev/null
if [ "$effective_mode" = push ] && [ -f "$published_tips" ]; then
  published="$(grep -xE '[0-9a-f]{40}|[0-9a-f]{64}' "$published_tips" |
    env GIT_NO_LAZY_FETCH=1 git cat-file --batch-check='%(objecttype) %(objectname)' 2>/dev/null |
    sed -n 's/^commit /^/p')" || published=""
fi
if ! commit_subjects="$(git log --format='%H%x09%s' "$RANGE" --stdin 2>/dev/null <<< "$published")"; then
  findings+=("commit-subject: unable to enumerate commit subjects for range $RANGE")
  worst="fail"
else
  while IFS= read -r record; do
    [ -z "$record" ] && continue
    commit="${record%%$'\t'*}"
    line="${record#*$'\t'}"
    case "$line" in
      'Merge '*)
        parents="$(git rev-list --parents -n 1 "$commit" 2>/dev/null)" || parents=""
        read -r -a parent_fields <<< "$parents"
        if [ "${#parent_fields[@]}" -ge 3 ]; then continue; fi ;;
      'Revert "'*'"')
        body="$(git show -s --format='%b' "$commit" 2>/dev/null)" || body=""
        valid_revert=0
        while IFS= read -r body_line || [ -n "$body_line" ]; do
          case "$body_line" in
            'This reverts commit '*)
              reverted="${body_line#This reverts commit }"
              case "$reverted" in *.) reverted="${reverted%.}" ;; *) continue ;; esac
              case "$reverted" in ''|*[!0-9a-fA-F]*) continue ;; esac
              [ "${#reverted}" -ge 7 ] && [ "${#reverted}" -le 64 ] || continue
              if git cat-file -e "${reverted}^{commit}" 2>/dev/null; then valid_revert=1; break; fi ;;
          esac
        done <<< "$body"
        if [ "$valid_revert" -eq 1 ]; then continue; fi ;;
    esac
    # Invariant: harness-authored subjects `pi-agent: <description>` (@tintinweb/pi-subagents index.js)
    # and `codex: <description>` are valid types alongside conventional-commit types.
    if ! printf "%s" "$line" | grep -qE "$SUBJECT_RE"; then
      bad_subjects+=("$line")
    elif [ "${#line}" -gt 72 ]; then
      long_subjects+=("$line  (>72 chars)")
    fi
  done <<< "$commit_subjects"
fi

if [ "${#bad_subjects[@]}" -gt 0 ]; then
  for s in "${bad_subjects[@]}"; do findings+=("commit-subject: $s"); done
  worst="fail"
fi
if [ "${#long_subjects[@]}" -gt 0 ]; then
  for s in "${long_subjects[@]}"; do findings+=("commit-subject: $s"); done
  if [ "$worst" = "pass" ]; then
    worst="notice"
  fi
fi

# --- PR text: title, body sections and AI attribution ----------------------
# Merge mode reads the one open PR whose head is the gated head SHA through gh
# (one bounded call for title and body) and fails closed when gh is missing or
# fails, when the search may be truncated, or when not exactly one open PR has
# that head. The body is checked for Testing, Risk and How to revert sections
# (missing or empty emits notice), and neither title nor body may carry AI
# attribution. Push mode makes no gh call: it checks only an explicit
# --pr-title, and AI attribution there or in the range's commit messages fails
# the push too (run-all never downgrades it), because merge never re-reads
# commits: reviewed history is not rewritten. An origin that is not GitHub has
# no PR to read, so the lookup is skipped there.
declare -a pr_titles=()
declare -a ai_lines=()
pr_found=0
pr_number=""
pr_body=""
[ "$pr_title_set" -eq 0 ] || pr_titles+=("$pr_title_arg")

pr_fail() {
  findings+=("$1")
  worst="fail"
}

if [ "$first_push" -eq 1 ]; then
  pg_log info "first push to an empty repository; no pull request can exist, lookup waived"
elif [ "$effective_mode" != "push" ]; then
  origin_url="$(git -C "$PROJECT_DIR" remote get-url origin 2>/dev/null || true)"
  if pg_is_github_remote "$origin_url"; then
    range_head="$(pg_range_head "$PROJECT_DIR" "$RANGE" 2>/dev/null || true)"
    case "$range_head" in
      ''|*[!0-9a-fA-F]*) range_head="" ;;
    esac
    if [ -z "$range_head" ]; then
      pr_fail "pr: unable to resolve the head of $RANGE; merge reads the open PR at that head"
    elif pg_open_pr_at_head "$range_head"; then
      pr_found=1
      pr_number="$PG_PR_NUMBER"
      pr_body="$PG_PR_BODY"
      if [ "$PG_PR_TITLE_MULTILINE" -eq 1 ]; then
        pr_titles+=("$PG_PR_TITLE"$'\n')
      else
        pr_titles+=("$PG_PR_TITLE")
      fi
    else
      pr_fail "pr: $PG_PR_REASON"
    fi
  fi
fi

if [ "${#pr_titles[@]}" -gt 0 ]; then
  for t in "${pr_titles[@]}"; do
    case "$t" in
      *$'\n'*|*$'\r'*)
        findings+=("pr-title: ${t%%[$'\r\n']*}")
        worst="fail"
        continue
        ;;
    esac
    if ! printf "%s" "$t" | grep -qE "$SUBJECT_RE"; then
      findings+=("pr-title: $t")
      worst="fail"
    elif [ "${#t}" -gt 72 ]; then
      findings+=("pr-title: $t  (>72 chars)")
      [ "$worst" != "pass" ] || worst="notice"
    fi
    hit="$(printf '%s\n' "$t" | pg_ai_attribution_line)"
    [ -z "$hit" ] || ai_lines+=("ai-attribution: PR title: $hit")
  done
fi

# Required body sections (pg_md_section): a section is empty when nothing but
# blank lines and HTML comments sits under its heading.
pr_section_state() {
  local section line rest in_comment=0
  section="$(pg_md_section "$1" <<< "$2")" || { printf 'missing'; return 0; }
  while IFS= read -r line; do
    rest="$line"
    while [ -n "$rest" ]; do
      if [ "$in_comment" -eq 1 ]; then
        case "$rest" in
          *'-->'*) rest="${rest#*-->}"; in_comment=0 ;;
          *) rest="" ;;
        esac
      else
        case "${rest%%<!--*}" in
          *[![:space:]]*) printf 'present'; return 0 ;;
        esac
        case "$rest" in
          *'<!--'*) rest="${rest#*<!--}"; in_comment=1 ;;
          *) rest="" ;;
        esac
      fi
    done
  done <<< "$section"
  printf 'empty'
}

if [ "$pr_found" -eq 1 ]; then
  for section in Testing Risk 'How to revert'; do
    case "$(pr_section_state "$section" "$pr_body")" in
      missing)
        findings+=("pr-body: PR #$pr_number has no \"$section\" section")
        [ "$worst" != "pass" ] || worst="notice"
        ;;
      empty)
        findings+=("pr-body: PR #$pr_number has an empty \"$section\" section")
        [ "$worst" != "pass" ] || worst="notice"
        ;;
    esac
  done
  hit="$(printf '%s' "$pr_body" | pg_ai_attribution_line)"
  [ -z "$hit" ] || ai_lines+=("ai-attribution: PR #$pr_number body: $hit")
fi

if [ "$effective_mode" = "push" ] && [ -n "$commit_subjects" ]; then
  while IFS= read -r record; do
    [ -n "$record" ] || continue
    commit="${record%%$'\t'*}"
    hit="$(git show -s --format=%B "$commit" 2>/dev/null | pg_ai_attribution_line)"
    [ -z "$hit" ] || ai_lines+=("ai-attribution: commit ${commit:0:12}: $hit")
  done <<< "$commit_subjects"
fi

# AI attribution fails in every mode: a commit made with the commit-msg hook
# bypassed still cannot reach the remote.
if [ "${#ai_lines[@]}" -gt 0 ]; then
  for s in "${ai_lines[@]}"; do findings+=("$s"); done
  [ "$effective_mode" != push ] ||
    findings+=("a commit that a branch on the remote already holds is not judged; if one is listed here, its branch was not fetched yet (run git fetch and push again) or the remote could not be asked")
  worst="fail"
  if [ -n "$pr_status_file" ]; then
    printf 'hard_fail=ai-attribution\n' > "$pr_status_file" 2>/dev/null || true
  fi
fi

# --- Output ----------------------------------------------------------------
case "$worst" in
  pass)   pg_log pass "PR hygiene (range=$RANGE)" ;;
  notice) pg_log notice "PR hygiene (range=$RANGE)"; for f in "${findings[@]}"; do pg_finding "$f"; done ;;
  warn)   pg_log warn "PR hygiene (range=$RANGE)"; for f in "${findings[@]}"; do pg_finding "$f"; done ;;
  fail)   pg_log fail "PR hygiene (range=$RANGE)"; for f in "${findings[@]}"; do pg_finding "$f"; done ;;
esac

pg_exit_code "$worst"
