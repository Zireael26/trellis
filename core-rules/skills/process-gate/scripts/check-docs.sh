#!/usr/bin/env bash
# Gate 5: Docs discipline — CHANGELOG, ADR triggers, project EPM.
# Usage: check-docs.sh [--range=<gitspec>]

set -euo pipefail

SKILL_DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=lib/common.sh
. "$SKILL_DIR/scripts/lib/common.sh"

# Strict opt-ins come only from the range-base local.config.sh, never from the
# caller's environment or the candidate tree.
unset PROCESS_GATE_ADR_STRICT PROCESS_GATE_CHANGELOG_STRICT
pg_load_config "$@" || exit 1
RANGE="$(pg_parse_range "$@")"
PROJECT_DIR="$(pg_project_dir)"
cd "$PROJECT_DIR"

worst="pass"
findings=()

# Defaults — overridable via local.config.sh
DEFAULT_CHANGELOG_PATHS=("src/" "app/" "lib/" "components/" "packages/" "scripts/" "content/")
CHANGELOG_PATHS=("${PROCESS_GATE_CHANGELOG_PATHS[@]:-${DEFAULT_CHANGELOG_PATHS[@]}}")
CHANGELOG_FILE="${PROCESS_GATE_CHANGELOG_FILE:-CHANGELOG.md}"
CHANGELOG_STRICT="${PROCESS_GATE_CHANGELOG_STRICT:-0}"
ADR_DIR="${PROCESS_GATE_ADR_DIR:-docs/adr}"
DEFAULT_ADR_TRIGGERS=("next.config." "middleware." "package.json" "tsconfig.json" "drizzle.config." "prisma/schema.prisma" "vite.config.")
ADR_TRIGGERS=("${PROCESS_GATE_ADR_TRIGGERS[@]:-${DEFAULT_ADR_TRIGGERS[@]}}")
ADR_STRICT="${PROCESS_GATE_ADR_STRICT:-0}"
PROJECT_EPM="${PROCESS_GATE_PROJECT_EPM:-}"

# Get changed files.
#
# Membership against $changed_files uses a HERESTRING, never `printf | grep -q`.
# Under `pipefail` that pipeline is a race: `grep -q` exits at the first match,
# `printf` takes SIGPIPE and returns 141, and the pipeline reports 141 — so the
# check reports "not found" because the match succeeded early. A plain grep on
# the same payload consumes the whole stream and is not exposed.
changed_files="$(pg_diff_files "$RANGE" || true)"
# ADR triggers also consider deletions. The shared changed-file helper omits
# them because most gates cannot validate deleted content, but deleting an
# architectural manifest/config is itself an architectural change.
adr_changed_files=""
adr_diff_failed=false
case "$RANGE" in
  -*) adr_diff_failed=true ;;
  *)
    if ! adr_changed_files="$(git diff --name-only --no-renames --diff-filter=ACMRDT "$RANGE" 2>/dev/null)"; then
      adr_diff_failed=true
    fi
    ;;
esac
if $adr_diff_failed; then
  findings+=("ADR: unable to enumerate trigger paths for range '$RANGE' — verify the range and retry")
  worst="fail"
fi

# --- Changelog presence ----------------------------------------------------
if [ ! -f "$CHANGELOG_FILE" ]; then
  findings+=("$CHANGELOG_FILE: missing — seed via Keep a Changelog 1.1.0 format")
  if [ "$CHANGELOG_STRICT" = "1" ]; then
    worst="fail"
  else
    [ "$worst" = "pass" ] && worst="notice"
  fi
else
  # Include deleted paths and use Git's NUL framing so quoting, whitespace
  # and newlines cannot hide a code path or a changed changelog.
  code_changed=false
  changelog_changed=false
  changelog_diff_rc=""
  while IFS= read -r -d '' f; do
    if [ -z "$f" ]; then
      IFS= read -r -d '' changelog_diff_rc || changelog_diff_rc=1
      break
    fi
    if [ "$f" = "$CHANGELOG_FILE" ]; then changelog_changed=true; fi
    for prefix in "${CHANGELOG_PATHS[@]}"; do
      case "$f" in
        "$prefix"*) code_changed=true; break ;;
      esac
    done
  done < <(rc=0; git diff --name-only --no-renames --diff-filter=ACMRDT -z "$RANGE" 2>/dev/null || rc=$?; printf '\0%s\0' "$rc")
  if [ "$changelog_diff_rc" != 0 ]; then
    findings+=("CHANGELOG: unable to enumerate changed paths for range '$RANGE'")
    worst="fail"
  fi

  if $code_changed; then
    if ! $changelog_changed; then
      findings+=("$CHANGELOG_FILE: not updated despite code changes under: ${CHANGELOG_PATHS[*]}")
      if [ "$CHANGELOG_STRICT" = "1" ]; then
        worst="fail"
      else
        [ "$worst" = "pass" ] && worst="notice"
      fi
    else
      # Invariant: a touched changelog must add a new '- ' bullet or '### ' impact subhead;
      # whitespace/heading-only touches do not count. Notice by default; warn when
      # PROCESS_GATE_CHANGELOG_STRICT=1. Doctrine: core-rules/references/versioning.md.
      if ! git diff "$RANGE" -- "$CHANGELOG_FILE" 2>/dev/null | grep -Eq '^\+[[:space:]]*(- |### )'; then
        findings+=("$CHANGELOG_FILE: touched but no new entry added — add a '- ' bullet under the right impact group (Added/Changed/Fixed/Deprecated/Removed/Security); see core-rules/references/versioning.md")
        if [ "$CHANGELOG_STRICT" = "1" ]; then
          case "$worst" in pass|notice) worst="warn" ;; esac
        else
          [ "$worst" = "pass" ] && worst="notice"
        fi
      fi
    fi
  fi
fi

# --- ADR triggers ----------------------------------------------------------
adr_trigger_files=()
while IFS= read -r f; do
  [ -n "$f" ] || continue
  for trigger in "${ADR_TRIGGERS[@]}"; do
    case "$f" in
      *"$trigger"*)
        adr_trigger_files+=("$f")
        break
        ;;
    esac
  done
done <<< "$adr_changed_files"

# A literal tracked path is an unambiguous reference, including date-named ADRs.
adr_path_referenced() {
  local needle="$1" text="$2" prefix suffix before after
  while [[ "$text" == *"$needle"* ]]; do
    prefix="${text%%"$needle"*}"
    suffix="${text#*"$needle"}"
    before="${prefix: -1}"; after="${suffix:0:1}"
    case "$before" in
      ''|[[:space:]]|'('|'['|'<'|'{'|'"'|"'"|'`'|':'|'=') ;;
      *) text="$suffix"; continue ;;
    esac
    case "$after" in
      ''|[[:space:]]|')'|']'|'>'|'}'|'"'|"'"|'`'|'.'|','|';'|':'|'!'|'?') return 0 ;;
    esac
    text="$suffix"
  done
  return 1
}

if [ "${#adr_trigger_files[@]}" -gt 0 ]; then
  # Either a new/modified file in $ADR_DIR, OR a commit body referencing an existing ADR
  adr_diff="$(printf "%s\n" "$changed_files" | grep -E "^${ADR_DIR}/" || true)"
  body_ref=""
  if [ -z "$adr_diff" ]; then
    messages="$(git log --format='%B' "$RANGE" 2>/dev/null || true)"
    refs="$(printf '%s\n' "$messages" | grep -oE 'ADR-[0-9]+' || true)"
    head="$(pg_range_head "$PROJECT_DIR" "$RANGE")" || head=""
    while IFS= read -r -d '' entry; do
      case "$entry" in "100644 blob "*|"100755 blob "*) ;; *) continue ;; esac
      path="${entry#*$'\t'}"
      case "$path" in "$ADR_DIR/"*.md) ;; *) continue ;; esac
      name="${path##*/}"
      # Dates require a literal citation; several decisions can share a day.
      case "$name" in
        [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]-*.md)
          if adr_path_referenced "$path" "$messages"; then body_ref="$path"; break; fi
          continue ;;
      esac
      case "$name" in ADR-*|adr-*) name="${name#*-}" ;; esac
      number="${name%%-*}"; number="${number%.md}"
      case "$number" in ''|*[!0-9]*) continue ;; esac
      case "$name" in "$number.md"|"$number-"*.md) ;; *) continue ;; esac
      if adr_path_referenced "$path" "$messages"; then body_ref="$path"; break; fi
      while [ "${number#0}" != "$number" ]; do number="${number#0}"; done
      [ -n "$number" ] || number=0
      for ref in $refs; do
        ref_number="${ref#ADR-}"
        while [ "${ref_number#0}" != "$ref_number" ]; do ref_number="${ref_number#0}"; done
        [ -n "$ref_number" ] || ref_number=0
        if [ "$number" = "$ref_number" ]; then body_ref="$ref"; break; fi
      done
      [ -z "$body_ref" ] || break
    done < <(git --literal-pathspecs ls-tree -r -z "$head" -- "$ADR_DIR" 2>/dev/null)
  fi
  if [ -z "$adr_diff" ] && [ -z "$body_ref" ]; then
    adr_files_list=""
    for f in "${adr_trigger_files[@]}"; do
      adr_files_list="${adr_files_list:+$adr_files_list, }$f"
    done
    if [ "$ADR_STRICT" = "1" ]; then
      findings+=("ADR: trigger path touched: $adr_files_list — no new/updated ADR or commit-body reference")
      worst="fail"
    else
      findings+=("ADR: trigger path touched: $adr_files_list (reviewer: is an ADR warranted?)")
      [ "$worst" = "pass" ] && worst="notice"
    fi
  fi
fi

# --- Project EPM -----------------------------------------------------------
if [ -n "$PROJECT_EPM" ] && [ -f "$PROJECT_EPM" ]; then
  process_change=false
  for f in $changed_files; do
    case "$f" in
      .husky/*|.githooks/*|.claude/hooks/*|.claude/skills/*) process_change=true; break ;;
    esac
  done
  if $process_change && ! grep -qF -- "$PROJECT_EPM" <<<"$changed_files"; then
    findings+=("$PROJECT_EPM: process trigger paths changed without EPM update")
    case "$worst" in pass|notice) worst="warn" ;; esac
  fi
fi

case "$worst" in
  pass)   pg_log pass "Docs discipline (range=$RANGE)" ;;
  notice) pg_log notice "Docs discipline (range=$RANGE)"; for f in "${findings[@]}"; do pg_finding "$f"; done ;;
  warn)   pg_log warn "Docs discipline (range=$RANGE)"; for f in "${findings[@]}"; do pg_finding "$f"; done ;;
  fail)   pg_log fail "Docs discipline (range=$RANGE)"; for f in "${findings[@]}"; do pg_finding "$f"; done ;;
esac

pg_exit_code "$worst"
