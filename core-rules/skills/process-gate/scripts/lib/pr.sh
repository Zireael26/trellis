#!/usr/bin/env bash
# PR and GitHub helpers for the process-gate rows that read a PR: check-pr.sh,
# check-review.sh, and run-all.sh's gate-config approval. Sourced after
# lib/common.sh. Kept out of common.sh, which the security adapter's payload
# inventory reads. Do not run directly.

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

# AI attribution, normalised first: NFKC, format characters (zero-width and
# the like) dropped, Unicode dashes folded to "-", inline HTML tags and the
# Markdown wrappers (asterisk, underscore, tilde, backtick, quotes, brackets,
# parentheses) turned into spaces, whitespace collapsed, casefolded. python3
# does this; without it a sed pass handles the ASCII part only. The forms then
# match where they open a line (after any bullet, emoji or punctuation): a
# Co-authored-by naming an AI or a bot, an AI or agent session line,
# "Generated/written/... with/by <AI or agent>" (vendor words such as github
# or google may come between), or a robot-emoji footer. Names match as whole
# words, with an optional version or code/bot/agent suffix (claude3.5, gpt4,
# claudecode, cursorbot).
PG_AI_NORM_PY='
import re, sys, unicodedata
dash = dict.fromkeys(map(ord, "‐‑‒–—―−﹘﹣－"), "-")
tag = re.compile(r"</?[A-Za-z][A-Za-z0-9-]*(\s[^<>@]*)?/?>")
wrap = re.compile(r"[*_~\x60\x22\x27()\[\]]")
for raw in sys.stdin.buffer.read().decode("utf-8", "replace").split("\n"):
    text = unicodedata.normalize("NFKC", raw)
    text = "".join(c for c in text if unicodedata.category(c) != "Cf").translate(dash)
    text = wrap.sub(" ", tag.sub(" ", text))
    print(re.sub(r"\s+", " ", text).strip().casefold())
'
PG_AI_LEAD='^[^[:alnum:]]*'
PG_AI_NAME='(claude|anthropic|codex|openai|chatgpt|gpt|gemini|google[ -]?ai|copilot|cursor|cursoragent|muse|meta[ -]?ai|llama|aider|windsurf|codeium|amazon[ -]?q)(code|bot|agent|[0-9][0-9.]*)?'
PG_AI_RE="${PG_AI_LEAD}co[ -]?authored[ -]?by ?:(.*[^[:alnum:]])?(${PG_AI_NAME}|bot|ai[ -]?(agent|assistant))([^[:alnum:]]|$)"
PG_AI_RE="${PG_AI_RE}|${PG_AI_LEAD}co[ -]?authored[ -]?by ?:.*@(anthropic|openai)\.com"
PG_AI_RE="${PG_AI_RE}|${PG_AI_LEAD}(${PG_AI_NAME}|ai|agent)[ -]?session ?:"
PG_AI_RE="${PG_AI_RE}|${PG_AI_LEAD}(generated|written|created|authored|produced|coded|drafted|built|made)( [a-z]+ly)? (with|by|using|via) ((the|an?|help|of|github|google|anthropic|openai|meta|amazon|microsoft|my|our|s) )*[^[:alnum:]]*(${PG_AI_NAME}|ai|llm|agent|bot)([^[:alnum:]]|$)"
PG_AI_RE="${PG_AI_RE}|${PG_AI_LEAD}🤖"

# pg_ai_normalize: stdin lines normalised as above, one per input line.
pg_ai_normalize() {
  if command -v python3 >/dev/null 2>&1; then
    python3 -I -c "$PG_AI_NORM_PY"
  else
    sed -E -e 's#</?[A-Za-z][A-Za-z0-9-]*([[:space:]][^<>@]*)?/?>#  #g' | tr -d '\r' | tr '*_~"()\133\135\140\047\t' ' ' | tr -s ' ' | sed -e 's/^ //' -e 's/ $//' | tr '[:upper:]' '[:lower:]'
  fi
}

# pg_ai_attribution_line: print the first line of stdin (as written) that
# carries AI attribution, nothing when none does. It reads all of stdin, so a
# writer never meets a closed pipe.
pg_ai_attribution_line() {
  local text hit n=0 line
  text="$(cat; printf .)"
  text="${text%.}"
  hit="$(printf '%s' "$text" | pg_ai_normalize | grep -nE -- "$PG_AI_RE" || true)"
  [ -n "$hit" ] || return 0
  hit="${hit%%:*}"
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    if [ "$n" -eq "$hit" ]; then
      printf '%s' "${line%$'\r'}"
      return 0
    fi
  done <<< "$text"
}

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

# pg_open_pr_at_head <head>: read the one open PR whose head is <head> (a hex
# SHA) with one bounded gh call in $PROJECT_DIR. Sets PG_PR_NUMBER,
# PG_PR_TITLE (its first line; PG_PR_TITLE_MULTILINE=1 when it has more) and
# PG_PR_BODY, or sets PG_PR_REASON and returns 1: gh missing or failing, no
# listing, no open PR or more than one at that head, or a search with no match
# that returned 100 results and may be truncated.
# shellcheck disable=SC2034  # PG_PR_* are read by the callers
pg_open_pr_at_head() {
  local head="$1" lines rec rc=0 total="" matched=""
  PG_PR_NUMBER="" PG_PR_TITLE="" PG_PR_TITLE_MULTILINE=0 PG_PR_BODY="" PG_PR_REASON=""
  if ! command -v gh >/dev/null 2>&1; then
    PG_PR_REASON="unable to look up the open PR (gh not found on PATH)"
    return 1
  fi
  lines="$(cd "$PROJECT_DIR" && pg_run_gh_bounded gh pr list --state open --search "$head" --limit 100 \
    --json number,headRefOid,state,title,body \
    --jq '[.[] | select(.headRefOid == "'"$head"'" and .state == "OPEN")] as $m | "count\t\(length)\t\($m | length)", (if ($m | length) == 1 then "number\t\($m[0].number)", ($m[0].title // "" | tostring | if test("[\r\n]") then "multiline\t" + (split("\n")[0] | split("\r")[0]) else "title\t" + . end), (($m[0].body // "") | tostring | split("\n")[] | "body\t" + .) else empty end)' \
    2>/dev/null)" || rc=$?
  if [ "$rc" -ne 0 ]; then
    PG_PR_REASON="unable to look up open PR via gh (offline/unauthenticated, exit $rc)"
    return 1
  fi
  while IFS= read -r rec; do
    case "$rec" in
      count$'\t'*)
        rec="${rec#count$'\t'}"
        total="${rec%%$'\t'*}"
        matched="${rec#*$'\t'}"
        ;;
      number$'\t'*) PG_PR_NUMBER="${rec#number$'\t'}" ;;
      title$'\t'*) PG_PR_TITLE="${rec#title$'\t'}" ;;
      multiline$'\t'*) PG_PR_TITLE="${rec#multiline$'\t'}"; PG_PR_TITLE_MULTILINE=1 ;;
      body$'\t'*) PG_PR_BODY+="${rec#body$'\t'}"$'\n' ;;
    esac
  done <<< "$lines"
  case "$total:$matched" in
    *[!0-9:]*|:*|*:)
      PG_PR_REASON="gh returned no open-PR listing for head $head"
      return 1
      ;;
  esac
  if [ "$matched" -eq 1 ]; then
    return 0
  elif [ "$matched" -eq 0 ] && [ "$total" -ge 100 ]; then
    PG_PR_REASON="open-PR search returned $total results and may be truncated; no open PR found at head $head"
  elif [ "$matched" -eq 0 ]; then
    PG_PR_REASON="no open PR has head $head; merge needs exactly one"
  else
    PG_PR_REASON="$matched open PRs have head $head; merge needs exactly one"
  fi
  return 1
}

# pg_repo_owner: the repo's owner login and type (User or Organization) and
# nameWithOwner, read via gh in $PROJECT_DIR. Sets PG_OWNER_LOGIN,
# PG_OWNER_TYPE and PG_REPO_NWO, or PG_OWNER_REASON and returns 1. gh repo
# view queries GraphQL RepositoryOwner, which omits .owner.type, so the type
# comes from the REST repo endpoint when missing; any lookup failure fails
# closed, so an Organization repo is never taken for a User repo. jq -r would
# print a missing login as "null": missing fields default to "".
# shellcheck disable=SC2034  # PG_OWNER_* and PG_REPO_NWO are read by the callers
pg_repo_owner() {
  local info rest
  PG_OWNER_LOGIN="" PG_OWNER_TYPE="" PG_REPO_NWO="" PG_OWNER_REASON=""
  if ! command -v gh >/dev/null 2>&1; then
    PG_OWNER_REASON="gh is unavailable"
    return 1
  fi
  if info="$(cd "$PROJECT_DIR" && pg_run_gh_bounded gh repo view --json owner,nameWithOwner \
    --jq '"\(.owner.login // "")\t\(.owner.type // "")\t\(.nameWithOwner // "")"' 2>/dev/null)"; then
    PG_OWNER_LOGIN="${info%%$'\t'*}"; rest="${info#*$'\t'}"
    PG_OWNER_TYPE="${rest%%$'\t'*}"
    PG_REPO_NWO="${rest#*$'\t'}"
  fi
  if [ -z "$PG_OWNER_LOGIN" ]; then
    PG_OWNER_REASON="gh could not read the repo owner"
    return 1
  fi
  if [ -z "$PG_OWNER_TYPE" ]; then
    if [ -n "$PG_REPO_NWO" ]; then
      if ! PG_OWNER_TYPE="$(cd "$PROJECT_DIR" && pg_run_gh_bounded gh api "repos/$PG_REPO_NWO" --jq '.owner.type // empty' 2>/dev/null)" ||
         [ -z "$PG_OWNER_TYPE" ]; then
        PG_OWNER_REASON="gh could not read the repo owner type"
        return 1
      fi
    else
      PG_OWNER_TYPE="User"
    fi
  fi
  case "$PG_OWNER_TYPE" in
    User|Organization) ;;
    *) PG_OWNER_REASON="unknown repo owner type $PG_OWNER_TYPE"; return 1 ;;
  esac
}

# pg_approval_repo_permission <nameWithOwner> <login>: print the login's repo
# permission as reported by gh (empty on any lookup failure); succeed iff the
# lookup itself worked. Callers compare and fail closed.
pg_approval_repo_permission() {
  local perm
  perm="$(cd "$PROJECT_DIR" && pg_run_gh_bounded gh api "repos/$1/collaborators/$2/permission" --jq '.permission // empty' 2>/dev/null)" || return 1
  printf '%s' "$perm"
}

# pg_is_owner_login <login>: after pg_repo_owner, succeed iff <login> speaks
# for the owner: the owner login of a User repo, or a login with admin
# permission on an Organization repo. A failed lookup is a refusal.
pg_is_owner_login() {
  local perm
  case "$1" in ''|'(deleted)') return 1 ;; esac
  if [ "$PG_OWNER_TYPE" = User ]; then
    [ "$1" = "$PG_OWNER_LOGIN" ]
    return
  fi
  [ -n "$PG_REPO_NWO" ] && perm="$(pg_approval_repo_permission "$PG_REPO_NWO" "$1")" && [ "$perm" = admin ]
}

# pg_owner_approval <head-sha> <line-ere> <need>: an owner approval line for
# the exact head — a line matching <line-ere> (its LAST group is the SHA; for
# example `gate-config-approved: <sha>` or `owner-approved: <sha>`) in a
# comment or non-dismissed review on the one open PR whose head is <head-sha>,
# authored by the repository OWNER, all read via gh in $PROJECT_DIR. <need>
# opens every refusal reason. For an ORGANIZATION-owned
# repo the owner login can never author a comment, so an approval line from an
# author whose repo permission is admin is accepted instead (looked up live
# via gh; any lookup failure fails closed). User-owned repos keep the exact
# owner-login rule. The open-PR search is
# complete or refused (a full page may be truncated), and the chosen PR's
# state and head are re-checked when its bodies are read. Only the owner (or
# an org admin) may post the line; no agent posts or scripts it. Sets
# APPROVAL_PR, APPROVAL_AUTHOR, APPROVAL_PERMISSION and APPROVAL_LINE, or
# APPROVAL_REASON on failure. There is
# no override.
# shellcheck disable=SC2034  # APPROVAL_* are read by the callers
pg_owner_approval() {
  local head="$1" re="$2" need="$3" owner otype nwo listing total prs view first lines author line other="" limit=1000 perm sha
  if ! pg_repo_owner; then
    APPROVAL_REASON="$need; $PG_OWNER_REASON"
    return 1
  fi
  owner="$PG_OWNER_LOGIN" otype="$PG_OWNER_TYPE" nwo="$PG_REPO_NWO"
  listing="$(cd "$PROJECT_DIR" && pg_run_gh_bounded gh pr list --state open --search "$head" --limit "$limit" \
    --json number,headRefOid,state \
    --jq "\"\(length)\t\" + ([.[] | select(.headRefOid == \"$head\" and .state == \"OPEN\") | .number | tostring] | join(\" \"))" \
    2>/dev/null)" || listing=""
  total="${listing%%$'\t'*}"
  prs="${listing#*$'\t'}"
  case "$total" in
    ''|*[!0-9]*)
      APPROVAL_REASON="$need; gh could not list open PRs"
      return 1
      ;;
  esac
  if [ "$total" -ge "$limit" ]; then
    APPROVAL_REASON="$need; the open-PR search returned $total results and may be truncated"
    return 1
  fi
  case "$prs" in
    ''|*[!0-9]*)
      APPROVAL_REASON="$need; no single open PR has head $head"
      return 1
      ;;
  esac
  APPROVAL_PR="$prs"
  # First row "<state>\t<head>", then one "<author>\t<line>" row per body line
  # of every comment and non-dismissed review.
  if ! view="$(cd "$PROJECT_DIR" && pg_run_gh_bounded gh pr view "$prs" --json state,headRefOid,comments,reviews \
    --jq '"\(.state)\t\(.headRefOid)", ((.comments[], (.reviews[] | select(.state != "DISMISSED"))) | (.author.login // "(deleted)") as $a | (.body // "") | split("\n")[] | "\($a)\t\(.)")' 2>/dev/null)"; then
    APPROVAL_REASON="$need; gh could not read PR #$prs"
    return 1
  fi
  first="${view%%$'\n'*}"
  lines=""
  case "$view" in
    *$'\n'*) lines="${view#*$'\n'}" ;;
  esac
  if [ "$first" != "OPEN"$'\t'"$head" ]; then
    APPROVAL_REASON="$need; PR #$prs is no longer open at head $head"
    return 1
  fi
  while IFS=$'\t' read -r author line; do
    line="${line%$'\r'}"
    [[ "$line" =~ $re ]] || continue
    sha="${BASH_REMATCH[${#BASH_REMATCH[@]}-1]}"
    line="${line#"${line%%[![:space:]]*}"}"
    if [ "$sha" = "$head" ]; then
      if [ "$author" = "$owner" ]; then
        APPROVAL_AUTHOR="$author"
        APPROVAL_PERMISSION="owner"
        APPROVAL_LINE="$line"
        return 0
      fi
      if [ "$otype" = Organization ]; then
        if [ -n "$nwo" ] && perm="$(pg_approval_repo_permission "$nwo" "$author")" && [ "$perm" = admin ]; then
          APPROVAL_AUTHOR="$author"
          APPROVAL_PERMISSION="$perm"
          APPROVAL_LINE="$line"
          return 0
        elif [ -n "${perm:-}" ]; then
          other="$author (permission $perm, need admin): \"$line\""
        else
          other="$author (permission lookup failed): \"$line\""
        fi
      else
        other="$author (not the repo owner $owner): \"$line\""
      fi
    else
      other="$author for another SHA: \"$line\""
    fi
  done <<< "$lines"
  if [ -n "$other" ]; then
    APPROVAL_REASON="$need; PR #$prs has an approval by $other"
  else
    APPROVAL_REASON="$need; PR #$prs carries no approval line"
  fi
  return 1
}
