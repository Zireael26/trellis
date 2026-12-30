#!/usr/bin/env bash
# Review tier (spec 087 W4, W8). Computes the gated range's review tier from
# its changed paths alone and requires the verdicts that tier needs for the
# exact head. Policy: references/review-tiers.md.
# Usage: check-review.sh [--range=<gitspec>]
#
# Paths come from `git diff --name-only --no-renames -z <range>`, so a deletion
# and both sides of a rename count. Each is folded (NFKC + casefold) and
# matched against the release map below plus PROCESS_GATE_HIGH_RISK_PATHS from
# the range base's local.config.sh, which can only add paths. A path with any
# non-ASCII byte is high. PR title, body, labels and commit messages never
# lower the tier; a stated higher tier is honoured.
#
# Verdicts are `review: <tier> <family>/<model> <APPROVE|CHANGES|DEGRADED> <sha>`
# lines in PR comments or non-dismissed reviews (never the PR body, which the
# author edits); one posted by the head commit's author login is refused when
# that login is not the owner's. High needs an APPROVE recorded at
# tier high and an owner approval (`owner-approved: <head>`, or
# `gate-config-approved: <head>`, from the repo owner or an org admin). A
# DEGRADED verdict never counts on high. Ordinary needs one APPROVE or
# DEGRADED verdict. A CHANGES verdict blocks. Verdicts name the exact head;
# fresh-context verdicts (never owner approvals) carry from A to B only when
# B's parents are A and a commit on the default branch (an ancestor of the
# default tip from lib/default-branch.sh) and `git merge-tree --write-tree`
# of the two yields B's tree.

set -euo pipefail

SKILL_DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=lib/common.sh
. "$SKILL_DIR/scripts/lib/common.sh"
# shellcheck source=lib/pr.sh
. "$SKILL_DIR/scripts/lib/pr.sh"

PROJECT_DIR="$(pg_project_dir)" || PROJECT_DIR=""
if [ -n "$PROJECT_DIR" ] && [ -d "$PROJECT_DIR" ]; then
  cd "$PROJECT_DIR"
  PROJECT_DIR="$PWD"
fi

pg_load_config "$@" || exit 1
RANGE="$(pg_parse_range "$@")"

# The release-default high-risk map. Patterns match the whole folded path
# (`**/` is zero or more directories, `*` and `?` stay inside one path
# component); a pattern with no `/` matches the file name at any depth.
PG_RELEASE_HIGH_RISK_PATHS=(
  # auth, billing, schema and migrations, credentials and secrets
  '**/auth/**' '**/authn/**' '**/authz/**' '**/oauth/**'
  '**/billing/**' '**/payments/**'
  '**/migrations/**' '**/migrate/**' '**/alembic/**' '**/schema/**' 'schema.prisma' 'schema.sql'
  '**/secrets/**' '**/credentials/**' '*.pem' '*.key' '*.p12'
  # the gate-config namespace (run-all.sh pg_is_gate_config_path), hook
  # registrations and repo automation
  '.claude/**' '.codex/**' '**/.agents/**' '**/.pi/**' '**/.trellis/**' '.trellis.json'
  '.envrc' '.env*' 'secrets-allowlist.txt' '.gitleaks.toml' '.gitleaksignore' '.semgrepignore'
  'osv-scanner.toml' '**/*-baseline-*.json' '.husky/**' '.githooks/**' '.github/**'
  # Trellis hooks, native code and its seal, release and publication, the
  # merge path
  'core-rules/githooks/**' 'core-rules/husky/**' 'core-rules/hooks/**' 'core-rules/codex/hooks/**'
  'core-rules/pi/**' 'core-rules/native/**' 'native/**' 'core-rules/VERSION'
  'core-rules/skills/process-gate/**' 'core-rules/skills/security-gate/**'
  'scripts/release*' 'scripts/lib/release*' 'scripts/build-native-hooks.sh' 'scripts/check-mirror-preseal.sh'
  'scripts/gen-guard-rules.py' 'scripts/sync-hooks.sh' 'scripts/sync-codex-hooks.sh' 'scripts/sync-to-template.sh'
  'scripts/sync-merge-gate.sh' 'scripts/trellis' 'scripts/trellis-launcher.sh'
  'scripts/trellis-merge.sh' 'scripts/merge-check*' 'scripts/install-commit-hooks.sh'
  'scripts/check-commit-message.sh'
)

# One python3 -I call folds and classifies every path: patterns are argv,
# paths a NUL list on stdin; out comes "<pattern>\0<path>\0" per high path.
PG_TIER_PY='
import os, re, sys, unicodedata


def fold(text):
    return unicodedata.normalize("NFKC", unicodedata.normalize("NFKC", text).casefold())


def compile_glob(pattern):
    p = fold(pattern).lstrip("/")
    out, i = "", 0
    while i < len(p):
        if p.startswith("**/", i):
            out, i = out + "(?:.*/)?", i + 3
        elif p.startswith("/**", i) and i + 3 == len(p):
            out, i = out + "(?:/.*)?", i + 3
        elif p.startswith("**", i):
            out, i = out + ".*", i + 2
        elif p[i] == "*":
            out, i = out + "[^/]*", i + 1
        elif p[i] == "?":
            out, i = out + "[^/]", i + 1
        else:
            out, i = out + re.escape(p[i]), i + 1
    return re.compile(("(?:.*/)?" if "/" not in p else "") + out + r"\Z", re.S)


patterns = [(p, compile_glob(p)) for p in sys.argv[1:] if p]
out = sys.stdout.buffer
for item in sys.stdin.buffer.read().split(b"\0"):
    if not item:
        continue
    if any(byte > 0x7F for byte in item):
        out.write(b"non-ASCII path\0" + item + b"\0")
        continue
    path = fold(os.fsdecode(item))
    for raw, rx in patterns:
        if rx.match(path):
            out.write(os.fsencode(raw) + b"\0" + item + b"\0")
            break
'

worst="pass"
findings=()
note() {
  findings+=("$1")
}
block() {
  findings+=("$1")
  worst="fail"
}
caution() {
  findings+=("$1")
  [ "$worst" != "pass" ] || worst="warn"
}
finish() {
  pg_log "$worst" "Review (tier=${tier:-unknown}, range=$RANGE)"
  local f
  for f in ${findings[@]+"${findings[@]}"}; do pg_finding "$f"; done
  pg_exit_code "$worst"
  exit
}

# --- Tier from paths -------------------------------------------------------
head="$(pg_range_head "$PROJECT_DIR" "$RANGE" 2>/dev/null)" || head=""
case "$head" in
  ''|*[!0-9a-f]*) block "review: cannot resolve the head of $RANGE"; finish ;;
esac

paths=() rc="" ended=0
while IFS= read -r -d '' rec; do
  if [ "$ended" -eq 1 ]; then rc="$rec"; continue; fi
  if [ -z "$rec" ]; then ended=1; continue; fi
  paths+=("$rec")
done < <(git -C "$PROJECT_DIR" diff --name-only --no-renames --ignore-submodules=none -z "$RANGE" 2>/dev/null; printf '\0%s\0' "$?")
[ "$rc" = 0 ] || { block "review: cannot list the paths changed in $RANGE"; finish; }

high_hits=() rc="" ended=0 reason=""
if [ "${#paths[@]}" -gt 0 ]; then
  while IFS= read -r -d '' rec; do
    if [ "$ended" -eq 1 ]; then rc="$rec"; continue; fi
    if [ -z "$rec" ]; then ended=1; continue; fi
    if [ -z "$reason" ]; then
      reason="$rec"
    else
      case "$rec" in
        *[[:cntrl:]]*) high_hits+=("$(printf '%q' "$rec") ($reason)") ;;
        *) high_hits+=("$rec ($reason)") ;;
      esac
      reason=""
    fi
  done < <(printf '%s\0' "${paths[@]}" |
    python3 -I -c "$PG_TIER_PY" "${PG_RELEASE_HIGH_RISK_PATHS[@]}" ${PROCESS_GATE_HIGH_RISK_PATHS[@]+"${PROCESS_GATE_HIGH_RISK_PATHS[@]}"} 2>/dev/null
    printf '\0%s\0' "$?")
  [ "$rc" = 0 ] || { block "review: cannot classify the changed paths (python3 -I)"; finish; }
fi

tier=ordinary
if [ "${#high_hits[@]}" -gt 0 ]; then
  tier=high
  for ((i = 0; i < ${#high_hits[@]} && i < 10; i++)); do
    note "review: high-risk path: ${high_hits[i]}"
  done
  [ "${#high_hits[@]}" -le 10 ] || note "review: ... and $((${#high_hits[@]} - 10)) more high-risk paths"
fi

# --- The PR and its verdicts ----------------------------------------------
if ! pg_open_pr_at_head "$head"; then
  block "review: $PG_PR_REASON; verdicts are posted on it"
  finish
fi
pr="$PG_PR_NUMBER"

# A stated tier (the Risk section's `tier: <high|ordinary>`, or any verdict's
# tier) can raise the computed one, never lower it.
stated=""
while IFS= read -r line; do
  if [[ "$line" =~ ^[^[:alnum:]]*([Cc]omputed[[:space:]]+)?[Tt]ier:[*[:space:]]*(high|ordinary|High|Ordinary|HIGH|ORDINARY)([^[:alnum:]]|$) ]]; then
    [ "$stated" = high ] || stated="$(printf '%s' "${BASH_REMATCH[2]}" | tr '[:upper:]' '[:lower:]')"
  fi
done < <(pg_md_section risk <<< "$PG_PR_BODY" || true)

verdict_start_re='^[[:space:]]*([-*][[:space:]]+)?`?review:'
verdict_re='^[[:space:]]*([-*][[:space:]]+)?`?review:[[:space:]]+(high|ordinary)[[:space:]]+([A-Za-z0-9._-]+)/([A-Za-z0-9._:-]+)[[:space:]]+(APPROVE|CHANGES|DEGRADED)[[:space:]]+([0-9a-f]{40}([0-9a-f]{24})?)`?[[:space:]]*$'

# The PR body is the author's to edit, so a verdict written there never counts.
while IFS= read -r line; do
  if [[ "$line" =~ $verdict_start_re ]]; then
    note "review: PR #$pr body holds a verdict line, which does not count; post verdicts as a PR comment or review"
    break
  fi
done <<< "$PG_PR_BODY"

# Verdicts are read from the PR's comments and non-dismissed reviews with
# their poster's login, like owner approvals. Lines inside a fenced code block
# or a blockquote are quoted text, never verdicts. Which posters count is
# decided below, once the heads a verdict may name are known.
if ! pg_repo_owner; then
  block "review: $PG_OWNER_REASON"
  finish
fi
if ! view="$(cd "$PROJECT_DIR" && pg_run_gh_bounded gh pr view "$pr" --json state,headRefOid,author,comments,reviews \
  --jq '"\(.state)\t\(.headRefOid)\t\(.author.login // "")", ((.comments[], (.reviews[] | select(.state != "DISMISSED"))) | (.author.login // "(deleted)") as $a | "\($a)\t\u001e", ((.body // "") | split("\n")[] | "\($a)\t\(.)"))' 2>/dev/null)"; then
  block "review: gh could not read the comments and reviews of PR #$pr"
  finish
fi
first="${view%%$'\n'*}"
pr_author="${first##*$'\t'}"
if [ "${first%$'\t'*}" != "OPEN"$'\t'"$head" ]; then
  block "review: PR #$pr is no longer open at head $head"
  finish
fi
posts=""
case "$view" in *$'\n'*) posts="${view#*$'\n'}" ;; esac

structured_re='^[[:space:]]*([-*][[:space:]]+)?`?review:[[:space:]]+(high|ordinary)[[:space:]]'
v_tier=() v_family=() v_decision=() v_sha=() v_line=() v_poster=()
m_poster=() m_line=()
fence=""
while IFS=$'\t' read -r poster line; do
  line="${line%$'\r'}"
  if [ "$line" = $'\036' ]; then
    fence=""
    continue
  fi
  trimmed="${line#"${line%%[![:space:]]*}"}"
  if [ -n "$fence" ]; then
    case "$trimmed" in "$fence"*) fence="" ;; esac
    continue
  fi
  case "$trimmed" in
    '```'*) fence='```'; continue ;;
    '~~~'*) fence='~~~'; continue ;;
    '>'*) continue ;;
  esac
  if [[ "$line" =~ $verdict_re ]]; then
    v_tier+=("${BASH_REMATCH[2]}")
    v_family+=("${BASH_REMATCH[3]}")
    v_decision+=("${BASH_REMATCH[5]}")
    v_sha+=("${BASH_REMATCH[6]}")
    v_poster+=("$poster")
    v_line+=("$trimmed (by $poster)")
  elif [[ "$line" =~ $structured_re ]]; then
    m_poster+=("$poster")
    m_line+=("$trimmed")
  fi
done <<< "$posts"

# --- Heads a verdict may name (W8, OQ-4 carry) -----------------------------
heads=("$head")
carry_note=""
default_tip=""
resolve_default_tip() {
  [ -z "$default_tip" ] || return 0
  if [ ! -f "$SKILL_DIR/scripts/lib/default-branch.sh" ]; then
    carry_note="no default-branch helper in this release"
    return 1
  fi
  # shellcheck source=/dev/null
  . "$SKILL_DIR/scripts/lib/default-branch.sh"
  if ! pg_resolve_default_branch "$PROJECT_DIR" >/dev/null 2>&1 || [ -z "${PG_DEFAULT_TIP:-}" ]; then
    carry_note="the default branch could not be resolved"
    return 1
  fi
  default_tip="$PG_DEFAULT_TIP"
}
commit="$head"
for ((step = 0; step < 50; step++)); do
  read -r -a parents <<< "$(git -C "$PROJECT_DIR" rev-list --parents -n 1 "$commit" 2>/dev/null || true)"
  [ "${#parents[@]}" -eq 3 ] || break
  resolve_default_tip || break
  first="${parents[1]}" second="${parents[2]}"
  if ! git -C "$PROJECT_DIR" merge-base --is-ancestor "$second" "$default_tip" 2>/dev/null; then
    carry_note="${commit:0:12}'s second parent is not on the default branch"
    break
  fi
  merged="$(git -C "$PROJECT_DIR" merge-tree --write-tree "$first" "$second" 2>/dev/null | head -n 1)" || merged=""
  if [ -z "$merged" ] || [ "$merged" != "$(git -C "$PROJECT_DIR" rev-parse "$commit^{tree}")" ]; then
    carry_note="${commit:0:12} is not a clean merge of ${first:0:12} and the default branch"
    break
  fi
  heads+=("$first")
  commit="$first"
done

# --- Who may post a verdict (H3, H4) ---------------------------------------
# A poster counts only with write, maintain or admin permission on the repo
# (a deleted account never counts). A poster who wrote the change (the PR
# author, the head commit's author or committer, or the author of a carried
# head) is refused unless that login speaks for the owner (pg_is_owner_login):
# agents post under the owner's login, so there a login check cannot tell
# author from reviewer (review-tiers.md, residual limit). Every lookup that
# fails refuses.
self_logins=("$pr_author")
for s in "${heads[@]}"; do
  if ! who="$(cd "$PROJECT_DIR" && pg_run_gh_bounded gh api "repos/$PG_REPO_NWO/commits/$s" \
    --jq '"\(.author.login // "")\t\(.committer.login // "")"' 2>/dev/null)"; then
    block "review: gh could not read the author of $s"
    finish
  fi
  self_logins+=("${who%%$'\t'*}" "${who#*$'\t'}")
done
ok_posters=() bad_posters=()
poster_ok() {
  local p="$1" perm s
  for s in ${ok_posters[@]+"${ok_posters[@]}"}; do [ "$s" != "$p" ] || return 0; done
  for s in ${bad_posters[@]+"${bad_posters[@]}"}; do [ "$s" != "$p" ] || return 1; done
  poster_reason=""
  if [ "$p" = '(deleted)' ] || [ -z "$p" ]; then
    poster_reason="a deleted account"
  elif ! perm="$(pg_approval_repo_permission "$PG_REPO_NWO" "$p")" || [ -z "$perm" ]; then
    poster_reason="$p (permission lookup failed)"
  else
    case "$perm" in
      admin|maintain|write)
        for s in "${self_logins[@]}"; do
          if [ -n "$s" ] && [ "$s" = "$p" ] && ! pg_is_owner_login "$p"; then
            poster_reason="$p, who wrote the change"
            break
          fi
        done ;;
      *) poster_reason="$p (permission $perm, need write)" ;;
    esac
  fi
  if [ -z "$poster_reason" ]; then
    ok_posters+=("$p")
    return 0
  fi
  bad_posters+=("$p")
  note "review: verdicts do not count from $poster_reason"
  return 1
}

for ((i = 0; i < ${#m_poster[@]}; i++)); do
  poster_ok "${m_poster[i]}" && caution "review: PR #$pr has a malformed verdict line from ${m_poster[i]} (ignored): ${m_line[i]}"
done

counted=() changes=() lower=() degraded=()
for ((i = 0; i < ${#v_sha[@]}; i++)); do
  for s in "${heads[@]}"; do
    [ "${v_sha[i]}" = "$s" ] || continue
    poster_ok "${v_poster[i]}" || continue
    [ "${v_tier[i]}" != high ] || stated=high
    case "${v_decision[i]}" in
      CHANGES) changes+=("${v_line[i]}") ;;
      DEGRADED) degraded+=("${v_line[i]}") ;;
      APPROVE) counted+=("${v_line[i]}|${v_tier[i]}") ;;
    esac
  done
done

if [ "$stated" = high ] && [ "$tier" = ordinary ]; then
  tier=high
  note "review: PR #$pr states tier high; honoured over the computed ordinary"
elif [ "$stated" = ordinary ] && [ "$tier" = high ]; then
  caution "review: PR #$pr states tier ordinary, but the changed paths make it high"
fi

approved=()
for v in ${counted[@]+"${counted[@]}"}; do
  if [ "$tier" = high ] && [ "${v##*|}" != high ]; then lower+=("${v%|*}"); else approved+=("${v%|*}"); fi
done
if [ "$tier" != high ]; then
  approved+=(${degraded[@]+"${degraded[@]}"})
  degraded=()
fi
counted=(${approved[@]+"${approved[@]}"})
[ "${#heads[@]}" -eq 1 ] || note "review: verdicts for ${heads[*]:1} carry to $head (clean merges of the default branch)"

for l in ${changes[@]+"${changes[@]}"}; do block "review: changes requested: $l"; done
for l in ${degraded[@]+"${degraded[@]}"}; do note "review: DEGRADED does not satisfy the cross-family requirement on high tier: $l"; done
for l in ${lower[@]+"${lower[@]}"}; do note "review: verdict recorded at tier ordinary does not count on high tier: $l"; done
if [ "${#counted[@]}" -eq 0 ]; then
  if [ "$tier" = high ]; then
    block "review: PR #$pr has no cross-family APPROVE at tier high for head $head"
  else
    block "review: PR #$pr has no fresh-context verdict for head $head"
  fi
  [ -z "$carry_note" ] || note "review: earlier verdicts do not carry: $carry_note"
fi

if [ "$tier" = high ]; then
  APPROVAL_PR="" APPROVAL_AUTHOR="" APPROVAL_PERMISSION="" APPROVAL_LINE="" APPROVAL_REASON=""
  if pg_owner_approval "$head" '^[[:space:]]*(owner|gate-config)-approved:[[:space:]]*([0-9a-f]+)[[:space:]]*$' \
    "high tier: merge requires owner-approved: $head from the repo owner on the PR"; then
    note "review: owner approval on PR #$APPROVAL_PR by $APPROVAL_AUTHOR ($APPROVAL_PERMISSION permission): \"$APPROVAL_LINE\""
  else
    block "review: $APPROVAL_REASON"
  fi
fi

if [ "$worst" = pass ] && [ "${#counted[@]}" -gt 0 ]; then
  note "review: ${counted[0]}"
fi
finish
