#!/usr/bin/env bash
export GIT_OPTIONAL_LOCKS=0
# Shared on-demand primer index and drift audit library.
#
# Modes:
#   1. Full on-demand drift audit (`--check`, or no arguments):
#        bash .../inject-primer-index-core.sh [--check] [claude|codex]
#      Audits every primer in <canonical-root>/.claude/primers/ (falling back to
#      .agents/primers/ when .claude/primers/ is unbootstrapped unless `claude`
#      is forced): frontmatter sanity (`BROKEN`), reachable pin
#      (`UNREACHABLE_PIN`), entry points (`NO_ENTRY_POINTS`, `MISSING_PATHS`),
#      commit-volume drift (`FRESH`, `WARM`, `STALE`, `UNKNOWN`), and
#      `INDEX.md` bidirectional consistency (`INDEX_DRIFT`).
#   2. Fast tree-diff index summary (`<deps.sh> <claude|codex>`):
#      Reads a JSON source envelope on stdin (`startup`/`resume`), skips
#      commit-graph walks in favour of `git diff-tree` (`FRESH`/`CHANGED`), and
#      emits a capped JSON summary envelope.
#
# Dependencies: git (optional — degrades gracefully); jq (fast JSON mode only).

__pi_mode="index"
__se_lib=""
__pi_harness="auto"

if [ "$#" -eq 0 ]; then
  __pi_mode="check"
else
  for __pi_arg in "$@"; do
    case "$__pi_arg" in
      --check) __pi_mode="check" ;;
      claude|codex) __pi_harness="$__pi_arg" ;;
      *) [ -n "$__se_lib" ] || __se_lib="$__pi_arg" ;;
    esac
  done
fi

if [ -z "$__se_lib" ]; then
  __pi_self_dir="$(unset CDPATH; cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" || exit 1
  __se_lib="$__pi_self_dir/deps.sh"
  if [ "$__pi_harness" = "auto" ]; then
    case "$__pi_self_dir" in
      */.codex/hooks/lib|*/core-rules/codex/hooks/lib) __pi_harness="codex" ;;
    esac
  fi
fi

[ -f "$__se_lib" ] || { echo "inject-primer-index: missing sibling lib at $__se_lib — re-run sync-hooks" >&2; exit 1; }
# shellcheck source=lib/deps.sh disable=SC1090
. "$__se_lib"

if [ "$__pi_mode" = "index" ]; then
  INPUT=$(cat 2>/dev/null || true)
  _se_require_jq "inject-primer-index"
  SOURCE=$(printf '%s' "$INPUT" | jq -r '.source // "startup"')
  case "$SOURCE" in
    startup|resume) ;;
    *) exit 0 ;;
  esac
fi

PROJECT_DIR=$(_se_project_dir)
cd "$PROJECT_DIR" 2>/dev/null || exit 0
REPO_ROOT=$(_se_repo_root "$PROJECT_DIR")

PRIMERS_DIR="${REPO_ROOT}/.claude/primers"
if [ "$__pi_mode" = "index" ]; then
  if [ "$__pi_harness" = "codex" ] && [ ! -f "${PRIMERS_DIR}/INDEX.md" ]; then
    PRIMERS_DIR="${REPO_ROOT}/.agents/primers"
  fi
  INDEX="${PRIMERS_DIR}/INDEX.md"
  [ -f "$INDEX" ] || exit 0
else
  if [ "$__pi_harness" != "claude" ] && [ ! -f "${PRIMERS_DIR}/INDEX.md" ]; then
    __pi_claude_has_primers=0
    for __pi_candidate in "${PRIMERS_DIR}"/*.md; do
      if [ -f "$__pi_candidate" ]; then __pi_claude_has_primers=1; break; fi
    done
    if [ "$__pi_claude_has_primers" -eq 0 ] && [ -d "${REPO_ROOT}/.agents/primers" ]; then
      PRIMERS_DIR="${REPO_ROOT}/.agents/primers"
    fi
  fi
  INDEX="${PRIMERS_DIR}/INDEX.md"
fi

HAS_GIT=0
if command -v git >/dev/null 2>&1 && git -C "$REPO_ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  HAS_GIT=1
fi

# Expand the first `{a,b}` group of an entry span, recursively, one result per
# line. No eval: the span is primer text. A group without a comma (a route's
# `{id}`) or with a nested `{` stays literal.
_pi_expand_braces() {
  local s=$1 pre rest body post alt
  case "$s" in *'{'*'}'*) ;; *) printf '%s\n' "$s"; return ;; esac
  pre=${s%%\{*}; rest=${s#*\{}; body=${rest%%\}*}; post=${rest#*\}}
  case "$body" in
    *','*) ;;
    *) printf '%s\n' "$s"; return ;;
  esac
  case "$body" in *'{'*) printf '%s\n' "$s"; return ;; esac
  while :; do
    alt=${body%%,*}
    _pi_expand_braces "${pre}${alt}${post}"
    [ "$alt" != "$body" ] || break
    body=${body#*,}
  done
}

# Expansion stays bounded: at most 2 brace groups and 64 results per span,
# 256 pathspecs per primer. A span over the cap is reported unchecked, never
# MISSING_PATHS.
PI_BRACE_GROUPS_MAX=2
PI_BRACE_RESULTS_MAX=64
PI_PATHSPECS_MAX=256

_pi_brace_bounded() {
  local s=$1 body commas groups=0 total=1
  while :; do
    case "$s" in *'{'*'}'*) ;; *) return 0 ;; esac
    s=${s#*\{}; body=${s%%\}*}; s=${s#*\}}
    case "$body" in *'{'*) return 0 ;; *','*) ;; *) return 0 ;; esac
    groups=$((groups + 1))
    [ "$groups" -le "$PI_BRACE_GROUPS_MAX" ] || return 1
    commas=${body//[!,]/}
    total=$((total * (${#commas} + 1)))
    [ "$total" -le "$PI_BRACE_RESULTS_MAX" ] || return 1
  done
}

# Is any expansion present (`*` matched as a glob)? Appends every expansion to
# __path_arr for the drift comparison.
_pi_span_exists() {
  local e found=1
  while IFS= read -r e; do
    __path_arr+=("$e")
    [ "$found" -eq 0 ] && continue
    case "$e" in
      *'*'*) compgen -G "${REPO_ROOT}/${e}" >/dev/null && found=0 ;;
      *) [ -e "${REPO_ROOT}/${e}" ] && found=0 ;;
    esac
  done < <(_pi_expand_braces "$1")
  return "$found"
}

# Extract real primer slugs from INDEX.md, skipping ``` fences, single- and
# multi-line <!-- ... --> HTML comment blocks, headings, blanks, and
# <placeholder> template slugs.
_pi_index_slugs() {
  local index_file=$1 line slug in_fence=0 in_comment=0
  [ -f "$index_file" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      '```'*) in_fence=$(( 1 - in_fence )); continue ;;
    esac
    [ "$in_fence" -eq 0 ] || continue

    if [ "$in_comment" -eq 1 ]; then
      case "$line" in
        *'-->'*) in_comment=0 ;;
      esac
      continue
    fi
    case "$line" in
      *'<!--'*'-->'*) continue ;;
      *'<!--'*) in_comment=1; continue ;;
    esac

    case "$line" in
      ''|\#*) continue ;;
    esac
    slug=$(printf '%s' "$line" | sed -n 's/^[[:space:]]*-[[:space:]]*\[\([^]]*\)\].*/\1/p')
    [ -n "$slug" ] || continue
    case "$slug" in
      *'<'*|*'>'*) continue ;;
    esac
    printf '%s\n' "$slug"
  done < "$index_file"
}

# Collect entry-point paths from "## Entry points" (heading case-insensitive)
# and validate existence into __pi_ep_status / __pi_ep_detail / __path_arr.
_pi_check_entry_points() {
  local primer=$1 paths p missing="" over_cap=0 too_many=0 unchecked=""
  __pi_ep_status=""
  __pi_ep_detail=""
  __pi_ep_unchecked=""
  __path_arr=()

  paths=$(awk '
    tolower($0) ~ /^## entry points/ {flag=1; next}
    /^## / {flag=0}
    flag && /`/ {
      n = split($0, arr, "`")
      if (n >= 2 && arr[2] ~ /[\/.]/) print arr[2]
    }
  ' "$primer")

  if [ -z "$paths" ]; then
    __pi_ep_status="NO_ENTRY_POINTS"
    __pi_ep_detail="primer missing ## Entry points section"
    return 0
  fi

  while IFS= read -r p; do
    [ -n "$p" ] || continue
    if ! _pi_brace_bounded "$p"; then
      over_cap=$((over_cap + 1))
      continue
    fi
    _pi_span_exists "$p" || missing="${missing}${p} "
    if [ "${#__path_arr[@]}" -gt "$PI_PATHSPECS_MAX" ]; then
      too_many=1
      break
    fi
  done <<< "$paths"

  if [ "$over_cap" -eq 1 ]; then
    unchecked="1 entry span over the brace cap, unchecked"
  elif [ "$over_cap" -gt 1 ]; then
    unchecked="${over_cap} entry spans over the brace cap, unchecked"
  fi
  __pi_ep_unchecked="$unchecked"

  if [ "$too_many" -eq 1 ]; then
    __pi_ep_status="UNKNOWN"
    __pi_ep_detail="over ${PI_PATHSPECS_MAX} entry paths, unchecked; trim Entry points"
  elif [ -n "$missing" ]; then
    __pi_ep_status="MISSING_PATHS"
    __pi_ep_detail=$(printf '%s' "$missing" | awk '{print $1; if (NF>1) print "+"NF-1" more"}' | tr '\n' ' ')
    __pi_ep_detail="${__pi_ep_detail% }"
  elif [ "${#__path_arr[@]}" -eq 0 ]; then
    __pi_ep_status="UNKNOWN"
    __pi_ep_detail="$unchecked"
  fi
}

if [ "$__pi_mode" = "index" ]; then
  OUT="## Primers (on-demand)"$'\n'
  while IFS= read -r slug; do
    [ -n "$slug" ] || continue
    primer="${PRIMERS_DIR}/${slug}.md"
    if [ ! -f "$primer" ]; then
      OUT="${OUT}- ${slug} — MISSING_FILE (run /primer-check)"$'\n'
      continue
    fi

    status="UNKNOWN"
    detail=""
    if [ "$HAS_GIT" = "1" ]; then
      pinned=$(awk '/^pinned_to:/ {print $2; exit}' "$primer")
      if [ -z "$pinned" ]; then
        status="BROKEN"
        detail="no pinned_to"
      elif ! git -C "$REPO_ROOT" cat-file -e "${pinned}^{commit}" 2>/dev/null; then
        status="UNREACHABLE_PIN"
        detail="${pinned:0:7}"
      else
        _pi_check_entry_points "$primer"
        if [ -n "$__pi_ep_status" ]; then
          status="$__pi_ep_status"
          detail="$__pi_ep_detail"
        else
          if __changed=$(git -C "$REPO_ROOT" diff-tree --name-only -r "$pinned" HEAD -- "${__path_arr[@]}" 2>/dev/null); then
            if [ -z "$__changed" ]; then
              status="FRESH"
            else
              status="CHANGED"
              detail="entry points differ from pin; /primer-check for drift size"
            fi
          else
            status="UNKNOWN"
          fi
          if [ -n "$__pi_ep_unchecked" ]; then
            detail="${detail:+${detail}; }${__pi_ep_unchecked}"
          fi
        fi
      fi
    fi

    if [ -n "$detail" ]; then
      OUT="${OUT}- ${slug} — ${status} (${detail})"$'\n'
    else
      OUT="${OUT}- ${slug} — ${status}"$'\n'
    fi
  done < <(_pi_index_slugs "$INDEX")

  if [ "${#OUT}" -gt 1500 ]; then
    OUT=$(printf '%s' "$OUT" | head -c 1480)
    OUT="${OUT}
...[trimmed]"
  fi

  jq -nc --arg ctx "$OUT" \
    '{hookSpecificOutput: {hookEventName: "SessionStart", additionalContext: $ctx}}'
  exit 0
fi

# --- Mode 1: full on-demand `/primer-check` audit ----------------------------

__pi_indexed=()
if [ -f "$INDEX" ]; then
  while IFS= read -r slug; do
    [ -n "$slug" ] && __pi_indexed+=("$slug")
  done < <(_pi_index_slugs "$INDEX")
fi

__pi_files=()
if [ -d "$PRIMERS_DIR" ]; then
  for __pi_f in "$PRIMERS_DIR"/*.md; do
    [ -f "$__pi_f" ] || continue
    __pi_base="${__pi_f##*/}"
    [ "$__pi_base" != "INDEX.md" ] || continue
    __pi_files+=("${__pi_base%.md}")
  done
fi

if [ "${#__pi_indexed[@]}" -eq 0 ] && [ "${#__pi_files[@]}" -eq 0 ]; then
  printf 'no primers, nothing to audit\n'
  exit 0
fi

_pi_in_indexed() {
  local needle=$1 item
  for item in ${__pi_indexed[@]+"${__pi_indexed[@]}"}; do
    [ "$item" = "$needle" ] && return 0
  done
  return 1
}

__rows_broken=()
__rows_unreachable=()
__rows_missing_paths=()
__rows_no_entries=()
__rows_index_drift=()
__rows_unknown=()
__rows_stale=()
__rows_warm=()
__rows_fresh=()

_pi_add_row() {
  local st=$1 sl=$2 dt=$3 formatted
  if [ -n "$dt" ]; then
    formatted=$(printf '%-15s —  %-20s (%s)' "$st" "$sl" "$dt")
  else
    formatted=$(printf '%-15s —  %s' "$st" "$sl")
  fi
  case "$st" in
    BROKEN) __rows_broken+=("$formatted") ;;
    UNREACHABLE_PIN) __rows_unreachable+=("$formatted") ;;
    MISSING_PATHS) __rows_missing_paths+=("$formatted") ;;
    NO_ENTRY_POINTS) __rows_no_entries+=("$formatted") ;;
    INDEX_DRIFT) __rows_index_drift+=("$formatted") ;;
    UNKNOWN) __rows_unknown+=("$formatted") ;;
    STALE) __rows_stale+=("$formatted") ;;
    WARM) __rows_warm+=("$formatted") ;;
    FRESH)
      if [ -n "$dt" ]; then
        __rows_fresh+=("${sl} (${dt})")
      else
        __rows_fresh+=("$sl")
      fi
      ;;
  esac
}

for slug in ${__pi_indexed[@]+"${__pi_indexed[@]}"}; do
  if [ ! -f "${PRIMERS_DIR}/${slug}.md" ]; then
    _pi_add_row "INDEX_DRIFT" "$slug" "listed in INDEX.md but file missing"
  fi
done

for slug in ${__pi_files[@]+"${__pi_files[@]}"}; do
  primer="${PRIMERS_DIR}/${slug}.md"
  in_idx=1
  if ! _pi_in_indexed "$slug"; then
    in_idx=0
    _pi_add_row "INDEX_DRIFT" "$slug" "file exists but not in INDEX.md"
  fi

  fm_parsed=$(awk '
    function clean(v) {
      sub(/[[:space:]]+$/, "", v)
      if (length(v) >= 2) {
        first = substr(v, 1, 1); last = substr(v, length(v), 1)
        if ((first == "\"" && last == "\"") || (first == sprintf("%c", 39) && last == sprintf("%c", 39))) v = substr(v, 2, length(v) - 2)
      }
      return v
    }
    function value(key,   v) { v = $0; sub("^" key ":[[:space:]]*", "", v); return clean(v) }
    NR == 1 { line = $0; sub(/\r$/, "", line); if (line ~ /^---[[:space:]]*$/) fm = 1; next }
    fm && !closed {
      line = $0; sub(/\r$/, "", line)
      if (line ~ /^---[[:space:]]*$/) { closed = 1; next }
      if ($0 ~ /^slug:/) slug = value("slug")
      else if ($0 ~ /^pinned_to:/) pinned = value("pinned_to")
      else if ($0 ~ /^purpose:/) purpose = value("purpose")
    }
    END { printf "%s\037%s\037%s\037%s\n", (fm && closed) ? 1 : 0, slug, pinned, purpose }
  ' "$primer")
  IFS=$(printf '\037') read -r fm_closed fm_slug fm_pinned fm_purpose <<< "$fm_parsed"

  if [ "$fm_closed" != "1" ]; then
    _pi_add_row "BROKEN" "$slug" "malformed frontmatter"
    continue
  fi
  if [ -z "$fm_pinned" ]; then
    _pi_add_row "BROKEN" "$slug" "no pinned_to frontmatter"
    continue
  fi
  case "$fm_pinned" in
    *[!0-9a-fA-F]*)
      _pi_add_row "BROKEN" "$slug" "pinned_to '${fm_pinned}' is not a SHA"
      continue
      ;;
  esac
  if [ "${#fm_pinned}" -lt 4 ] || [ "${#fm_pinned}" -gt 40 ]; then
    _pi_add_row "BROKEN" "$slug" "pinned_to '${fm_pinned}' is not a SHA"
    continue
  fi
  if [ -z "$fm_slug" ]; then
    _pi_add_row "BROKEN" "$slug" "no slug frontmatter"
    continue
  fi
  if [ "$fm_slug" != "$slug" ]; then
    _pi_add_row "BROKEN" "$slug" "slug '${fm_slug}' mismatches filename"
    continue
  fi
  if [ -z "$fm_purpose" ]; then
    _pi_add_row "BROKEN" "$slug" "no purpose frontmatter"
    continue
  fi
  if [ "${#fm_purpose}" -ge 200 ]; then
    _pi_add_row "BROKEN" "$slug" "purpose is ${#fm_purpose} chars (must be < 200)"
    continue
  fi

  if [ "$HAS_GIT" != "1" ]; then
    _pi_add_row "UNKNOWN" "$slug" "git unavailable"
    continue
  fi

  if ! git -C "$REPO_ROOT" cat-file -e "${fm_pinned}^{commit}" 2>/dev/null; then
    _pi_add_row "UNREACHABLE_PIN" "$slug" "sha ${fm_pinned:0:7} not in repo"
    continue
  fi

  _pi_check_entry_points "$primer"
  if [ -n "$__pi_ep_status" ]; then
    _pi_add_row "$__pi_ep_status" "$slug" "$__pi_ep_detail"
    continue
  fi

  status="UNKNOWN"
  detail=""
  if __changed=$(git -C "$REPO_ROOT" diff-tree --name-only -r "$fm_pinned" HEAD -- "${__path_arr[@]}" 2>/dev/null); then
    if [ -z "$__changed" ]; then
      status="FRESH"
    elif __commits=$(git -C "$REPO_ROOT" rev-list --count "${fm_pinned}..HEAD" -- "${__path_arr[@]}" 2>/dev/null); then
      if [ "$__commits" -eq 0 ]; then
        status="WARM"
        detail="entry points differ from pin"
      elif [ "$__commits" -le 10 ]; then
        status="WARM"
        if [ "$__commits" -eq 1 ]; then
          detail="1 commit since pin"
        else
          detail="${__commits} commits since pin"
        fi
      else
        status="STALE"
        detail="${__commits} commits since pin"
      fi
    else
      status="UNKNOWN"
    fi
  fi
  if [ -n "$__pi_ep_unchecked" ]; then
    detail="${detail:+${detail}; }${__pi_ep_unchecked}"
  fi

  # Avoid double-listing an unindexed primer as FRESH when INDEX_DRIFT already
  # reported it; non-FRESH statuses still surface alongside INDEX_DRIFT.
  if [ "$status" = "FRESH" ] && [ "$in_idx" -eq 0 ]; then
    continue
  fi
  _pi_add_row "$status" "$slug" "$detail"
done

for row in \
  ${__rows_broken[@]+"${__rows_broken[@]}"} \
  ${__rows_unreachable[@]+"${__rows_unreachable[@]}"} \
  ${__rows_missing_paths[@]+"${__rows_missing_paths[@]}"} \
  ${__rows_no_entries[@]+"${__rows_no_entries[@]}"} \
  ${__rows_index_drift[@]+"${__rows_index_drift[@]}"} \
  ${__rows_unknown[@]+"${__rows_unknown[@]}"} \
  ${__rows_stale[@]+"${__rows_stale[@]}"} \
  ${__rows_warm[@]+"${__rows_warm[@]}"}; do
  printf '%s\n' "$row"
done

if [ "${#__rows_fresh[@]}" -gt 0 ]; then
  if [ "${#__pi_files[@]}" -ge 50 ]; then
    printf '%-15s —  %d primers\n' "FRESH" "${#__rows_fresh[@]}"
  else
    __fresh_joined=""
    for item in "${__rows_fresh[@]}"; do
      __fresh_joined="${__fresh_joined:+${__fresh_joined}, }${item}"
    done
    printf '%-15s —  %s\n' "FRESH" "$__fresh_joined"
  fi
fi

exit 0
