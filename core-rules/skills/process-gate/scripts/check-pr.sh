#!/usr/bin/env bash
# Gate 1: PR hygiene — branch name, commit format, and PR title.
# Usage: check-pr.sh [--range=<gitspec>] [--mode=push|merge] [--pr-title=<title>]

set -euo pipefail

SKILL_DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=lib/common.sh
. "$SKILL_DIR/scripts/lib/common.sh"

pr_title_arg=""
pr_title_set=0
mode_arg=""
mode_set=0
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

# Return 0 iff <url> targets github.com (or ssh.github.com / $GH_HOST).
pg_is_github_remote() {
  local url="$1" url_lc="" rest="" host="" before_colon="" gh_host=""
  case "$url" in
    ''|*$'\n'*|*$'\r'*) return 1 ;;
  esac
  url_lc="$(printf '%s' "$url" | tr '[:upper:]' '[:lower:]')"
  case "$url_lc" in
    https://*|http://*|ssh://*|git+ssh://*|git://*)
      rest="${url_lc#*://}"
      host="${rest%%/*}"
      if [ "$host" = "$rest" ] || [ -z "${rest#*/}" ]; then
        return 1
      fi
      case "$host" in *@*) host="${host##*@}" ;; esac
      case "$host" in *:*) host="${host%%:*}" ;; esac
      ;;
    *@*:*)
      before_colon="${url_lc%%:*}"
      case "$before_colon" in */*) return 1 ;; *@*) ;; *) return 1 ;; esac
      if [ -z "${url_lc#*:}" ]; then
        return 1
      fi
      host="${before_colon##*@}"
      ;;
    *)
      return 1
      ;;
  esac
  if [ "$host" = "github.com" ] || [ "$host" = "ssh.github.com" ]; then
    return 0
  fi
  if [ -n "${GH_HOST:-}" ]; then
    gh_host="$(printf '%s' "$GH_HOST" | tr '[:upper:]' '[:lower:]')"
    if [ -n "$gh_host" ] && [ "$host" = "$gh_host" ]; then
      return 0
    fi
  fi
  return 1
}

# Bound gh network calls so a blackholed connection cannot hang the gate.
pg_run_gh_bounded() {
  local secs="${PROCESS_GATE_GH_TIMEOUT:-10}"
  case "$secs" in ''|*[!0-9]*) secs=10 ;; esac
  secs="${secs#"${secs%%[!0]*}"}"
  if [ -z "$secs" ] || [ "${#secs}" -gt 9 ]; then secs=10; fi
  secs=$((10#$secs))
  if [ "$secs" -le 0 ]; then secs=10; fi
  if command -v timeout >/dev/null 2>&1; then
    env GH_HTTP_TIMEOUT="${GH_HTTP_TIMEOUT:-${secs}s}" timeout "$secs" "$@"
  elif command -v gtimeout >/dev/null 2>&1; then
    env GH_HTTP_TIMEOUT="${GH_HTTP_TIMEOUT:-${secs}s}" gtimeout "$secs" "$@"
  elif command -v perl >/dev/null 2>&1; then
    env GH_HTTP_TIMEOUT="${GH_HTTP_TIMEOUT:-${secs}s}" perl -e '
      use POSIX ();
      my $secs = shift @ARGV;
      my $pid = fork();
      exit 125 if !defined $pid;
      if ($pid == 0) { POSIX::setsid(); exec @ARGV or POSIX::_exit(127); }
      $SIG{ALRM} = sub {
        kill("TERM", -$pid); select(undef, undef, undef, 0.3);
        kill("KILL", -$pid); waitpid($pid, 0); exit(142);
      };
      alarm $secs;
      waitpid($pid, 0);
      my $st = $?;
      exit($st & 127 ? 128 + ($st & 127) : $st >> 8);
    ' "$secs" "$@"
  else
    env GH_HTTP_TIMEOUT="${GH_HTTP_TIMEOUT:-${secs}s}" "$@"
  fi
}

worst="pass"
findings=()
SUBJECT_RE='^(pi-agent|codex|feat|fix|refactor|chore|docs|style|test|perf|build|ci|revert)(\([a-z0-9.-]+\))?!?: .{1,}$'

# --- Branch name -----------------------------------------------------------
branch=""
if ! branch="$(git rev-parse --abbrev-ref HEAD 2>/dev/null)"; then
  findings+=("branch: unable to determine current branch")
  worst="fail"
elif [ "$branch" = "HEAD" ] || [ -z "$branch" ]; then
  pg_log info "detached HEAD; skipping branch-name check"
elif [ "$branch" = "main" ] || [ "$branch" = "master" ]; then
  pg_log info "on $branch; branch-name check is N/A"
else
  # Invariant: allowed branches are `pi-agent-*` (producer @tintinweb/pi-subagents worktree.js:70)
  # and `<type>/<kebab-slug>` where type ∈ {codex, feature, feat, fix, chore, docs, refactor, test, perf, build, ci, revert}.
  # Producer contract: spec/SKILL.md:37,58,83; plan/SKILL.md:28; tasks/SKILL.md:26 mandate `feature/<slug>`.
  if ! printf "%s" "$branch" | grep -qE '^(pi-agent-[a-z0-9][a-z0-9-]*|(codex|feature|feat|fix|chore|docs|refactor|test|perf|build|ci|revert)/[a-z0-9][a-z0-9-]*)$'; then
    findings+=("branch:$branch — does not match <type>/<kebab-slug>")
    if [ "$worst" = "pass" ]; then
      worst="warn"
    fi
  fi
fi

# --- Commit messages -------------------------------------------------------
declare -a bad_subjects=()
declare -a long_subjects=()
commit_subjects=""
if ! commit_subjects="$(git log --format='%H%x09%s' "$RANGE" 2>/dev/null)"; then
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
    worst="warn"
  fi
fi

# --- PR title --------------------------------------------------------------
declare -a pr_titles=()
if [ "$pr_title_set" -eq 1 ]; then
  pr_titles+=("$pr_title_arg")
elif [ "$effective_mode" != "push" ]; then
  origin_url="$(git -C "$PROJECT_DIR" remote get-url origin 2>/dev/null || true)"
  if pg_is_github_remote "$origin_url"; then
    if ! command -v gh >/dev/null 2>&1; then
      findings+=("pr-title: unable to look up open PR (gh not found on PATH); pass --pr-title=<title> to verify")
      if [ "$worst" = "pass" ]; then
        worst="warn"
      fi
    else
      range_head="$(pg_range_head "$PROJECT_DIR" "$RANGE" 2>/dev/null || true)"
      case "$range_head" in
        ''|*[!0-9a-fA-F]*) range_head="" ;;
      esac
      if [ -n "$range_head" ]; then
        gh_rc=0
        pr_title_lines="$(cd "$PROJECT_DIR" && pg_run_gh_bounded gh pr list --state open --search "$range_head" --limit 100 \
          --json headRefOid,state,title \
          --jq 'if ([.[] | select(.headRefOid == "'"$range_head"'" and .state == "OPEN" and (.title | type == "string"))] | length) > 0 then .[] | select(.headRefOid == "'"$range_head"'" and .state == "OPEN" and (.title | type == "string")) | if (.title | (contains("\n") or contains("\r"))) then "multiline:" + (.title | split("\n")[0] | split("\r")[0]) else "title:" + .title end elif length >= 100 then "truncated:" + (length | tostring) else empty end' \
          2>/dev/null)" || gh_rc=$?
        if [ "$gh_rc" -ne 0 ]; then
          findings+=("pr-title: unable to look up open PR via gh (offline/unauthenticated, exit $gh_rc); pass --pr-title=<title> to verify")
          if [ "$worst" = "pass" ]; then
            worst="warn"
          fi
        elif [ -n "$pr_title_lines" ]; then
          while IFS= read -r t; do
            case "$t" in
              multiline:*)
                pr_titles+=("${t#multiline:}"$'\n')
                ;;
              title:*)
                pr_titles+=("${t#title:}")
                ;;
              truncated:*)
                trunc_count="${t#truncated:}"
                case "$trunc_count" in
                  ''|*[!0-9]*)
                    findings+=("pr-title: $t")
                    worst="fail"
                    ;;
                  *)
                    findings+=("pr-title: open-PR search returned $trunc_count results and may be truncated; pass --pr-title=<title> to verify")
                    if [ "$worst" = "pass" ]; then
                      worst="warn"
                    fi
                    ;;
                esac
                ;;
              *)
                findings+=("pr-title: $t")
                worst="fail"
                ;;
            esac
          done <<< "$pr_title_lines"
        fi
      fi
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
      worst="fail"
    fi
  done
fi

# --- Output ----------------------------------------------------------------
case "$worst" in
  pass) pg_log pass "PR hygiene (range=$RANGE)" ;;
  warn) pg_log warn "PR hygiene (range=$RANGE)"; for f in "${findings[@]}"; do pg_finding "$f"; done ;;
  fail) pg_log fail "PR hygiene (range=$RANGE)"; for f in "${findings[@]}"; do pg_finding "$f"; done ;;
esac

pg_exit_code "$worst"
