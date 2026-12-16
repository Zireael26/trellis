#!/usr/bin/env bash
# Validate the first authored commit-message header using Trellis's native
# Conventional Commit grammar. Generated Git headers are exempt below.

set -euo pipefail

# Git supplies one message-file argument. Keep the historical no-op behavior
# for an absent/non-file argument; Git itself rejects an empty message.
if [ "$#" -lt 1 ] || [ ! -f "$1" ]; then
  exit 0
fi

MSG_FILE=$1
HEADER=''
BLANK_RE='^[[:space:]]*$'
COMMENT_RE='^[[:space:]]*#'

# The first line that is neither blank nor a comment is the authored header.
while IFS= read -r line || [ -n "$line" ]; do
  if [[ $line =~ $BLANK_RE || $line =~ $COMMENT_RE ]]; then
    continue
  fi
  HEADER=$line
  break
done < "$MSG_FILE"

[ -n "$HEADER" ] || exit 0

# No AI attribution (owner rule). The whole message is checked, comment lines
# included: `git commit -m` keeps "#" lines (cleanup=whitespace). Only Git's
# own verbose scissors block (the scissors line followed by "Do not modify or
# remove the line above.") ends the message.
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
AI_NORM_PY='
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
AI_LEAD='^[^[:alnum:]]*'
AI_NAME='(claude|anthropic|codex|openai|chatgpt|gpt|gemini|google[ -]?ai|copilot|cursor|cursoragent|muse|meta[ -]?ai|llama|aider|windsurf|codeium|amazon[ -]?q)(code|bot|agent|[0-9][0-9.]*)?'
AI_RE="${AI_LEAD}co[ -]?authored[ -]?by ?:(.*[^[:alnum:]])?(${AI_NAME}|bot|ai[ -]?(agent|assistant))([^[:alnum:]]|$)"
AI_RE="${AI_RE}|${AI_LEAD}co[ -]?authored[ -]?by ?:.*@(anthropic|openai)\.com"
AI_RE="${AI_RE}|${AI_LEAD}(${AI_NAME}|ai|agent)[ -]?session ?:"
AI_RE="${AI_RE}|${AI_LEAD}(generated|written|created|authored|produced|coded|drafted|built|made)( [a-z]+ly)? (with|by|using|via) ((the|an?|help|of|github|google|anthropic|openai|meta|amazon|microsoft|my|our|s) )*[^[:alnum:]]*(${AI_NAME}|ai|llm|agent|bot)([^[:alnum:]]|$)"
AI_RE="${AI_RE}|${AI_LEAD}🤖"
AI_TEXT="$(awk '{ l[NR] = $0 } END { for (i = 1; i <= NR; i++) { if (l[i] == "# ------------------------ >8 ------------------------" && l[i + 1] == "# Do not modify or remove the line above.") break; print l[i] } }' "$MSG_FILE")"
if command -v python3 >/dev/null 2>&1; then
  AI_NORM="$(printf '%s\n' "$AI_TEXT" | python3 -I -c "$AI_NORM_PY")"
else
  AI_NORM="$(printf '%s\n' "$AI_TEXT" | sed -E -e 's#</?[A-Za-z][A-Za-z0-9-]*([[:space:]][^<>@]*)?/?>#  #g' | tr -d '\r' | tr '*_~"()\133\135\140\047\t' ' ' | tr -s ' ' | sed -e 's/^ //' -e 's/ $//' | tr '[:upper:]' '[:lower:]')"
fi
AI_HIT="$(printf '%s\n' "$AI_NORM" | grep -nE -- "$AI_RE" || true)"
if [ -n "$AI_HIT" ]; then
  AI_HIT="$(printf '%s\n' "$AI_HIT" | head -n 1)"
  echo "[commit-msg] AI attribution found; Trellis commits carry none (no AI or bot Co-authored-by, session line, Generated/written-by-AI line or robot-emoji footer)." >&2
  echo "  line: $(printf '%s\n' "$AI_TEXT" | sed -n "${AI_HIT%%:*}p")" >&2
  exit 1
fi

# Git-shaped subjects are exempt only with corresponding repository evidence.
# This is kept in sync with the standalone githooks and husky templates.
git_operation_marker() (
  marker="$(git rev-parse --git-path "$1" 2>/dev/null)" || return 1
  [ -f "$marker" ]
)

generated_header_allowed() (
  git rev-parse --git-dir >/dev/null 2>&1 || return 1
  case "$HEADER" in
    "Merge "*)
      git_operation_marker MERGE_HEAD || return 1
      marker="$(git rev-parse --git-path MERGE_MSG 2>/dev/null)" || return 1
      [ -f "$marker" ] || return 1
      generated=""
      IFS= read -r generated < "$marker" || [ -n "$generated" ] || return 1
      [ "$HEADER" = "$generated" ] ;;
    'Revert "'*'"')
      git_operation_marker REVERT_HEAD && return 0
      while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
          'This reverts commit '*)
            sha="${line#This reverts commit }"
            case "$sha" in *.) sha="${sha%.}" ;; *) continue ;; esac
            case "$sha" in ''|*[!0-9a-fA-F]*) continue ;; esac
            [ "${#sha}" -ge 7 ] && [ "${#sha}" -le 64 ] || continue
            git cat-file -e "${sha}^{commit}" 2>/dev/null && return 0 ;;
        esac
      done < "$MSG_FILE"
      return 1 ;;
    'fixup! '*|'squash! '*|'amend! '*)
      target="${HEADER#*! }"
      [ -n "$target" ] || return 1
      git log --format='%s' HEAD 2>/dev/null | grep -Fx -- "$target" >/dev/null ;;
    'Applying '*)
      [ -n "${HEADER#Applying }" ] && git_operation_marker rebase-apply/applying ;;
    *) return 1 ;;
  esac
)

case "$HEADER" in
  'Merge '*|'Revert '*|'fixup!'*|'squash!'*|'amend!'*|'Applying '*)
    if generated_header_allowed; then exit 0; fi ;;
esac

TYPES='build|chore|ci|docs|feat|fix|perf|refactor|revert|style|test|draft|merge'
HEADER_RE="^(${TYPES})(\\([a-z0-9._/-]+\\))?!?: .+\$"

fail() {
  printf '[commit-msg] %s\n' "$1" >&2
  printf '\n' >&2
  printf '  header: %s\n' "$HEADER" >&2
  printf '\n' >&2
  printf '  Expected: <type>[(scope)][!]: <description>\n' >&2
  printf '  Types:    build chore ci docs feat fix perf refactor revert style test draft merge\n' >&2
  printf '\n' >&2
  printf '  e.g.  feat(baseline): track HRV on the log scale\n' >&2
  printf '        fix!: reject out-of-range nights instead of clamping\n' >&2
  exit 1
}

if [[ ! $HEADER =~ $HEADER_RE ]]; then
  fail 'not a conventional commit.'
fi

SUBJECT=${HEADER#*: }
[ -n "$SUBJECT" ] || fail 'description is empty.'
case "$SUBJECT" in
  *.) fail 'description must not end with a period.' ;;
esac

if [ "${#HEADER}" -gt 72 ]; then
  printf '[commit-msg] warning: header is %s chars; the limit is 72.\n' "${#HEADER}" >&2
fi

exit 0
