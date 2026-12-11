#!/usr/bin/env bash
# tick.sh — the R1 "checkbox drift" isolation point for the execute skill.
#
# ALL checkbox mutation goes through here; the execute loop NEVER hand-edits a
# checkbox.
#
# Usage:  tick.sh <tasks-file> <section> <locator> [--cmd <cmd>] [--exit <rc>] [--diff <diff>]
#
#   <section>  scopes the search to lines from the "## <section>" header up to
#              the next "## " header. The match is EXACT, not a prefix: the
#              <section> arg and each "## " header are BOTH normalized (strip
#              leading "#" chars + surrounding whitespace) and compared for
#              EQUALITY. So the caller passes the COMPLETE header line text;
#              section "Phase 1" never leaks into "Phase 10" / "Phase 1.5" /
#              "Phase 1b" / "Phase 1-rework" (those are distinct headers, and a
#              section that equals no header yields exit 4 — a safe refuse).
#              An EMPTY string ("") means the whole file. Scoping is what
#              resolves locator collisions (a plan repeats "Step N: Commit" 10x;
#              a backtick path repeats across phases).
#   <locator>  selects exactly one unchecked checkbox WITHIN the scope.
#   --cmd <cmd>, --exit <rc>, --diff <diff>
#              optional verification evidence fields. When any field is
#              supplied, tick.sh logs it to stderr (and appends to
#              $TICK_LOG_FILE when set to a regular non-symlink path) after
#              flipping the box, and NEVER writes it into the tasks file.
#              Newlines in any field are rejected (exit 3), and --exit, when
#              given, must be a non-negative integer (exit 3).
#
# Two checkbox loci, auto-detected during the scan:
#   LIST locus — a line matching the PREFIX-anchored unchecked pattern
#     ^[[:space:]]*- \[ \]  whose text CONTAINS <locator> as a FIXED string.
#     Flip the LEADING "- [ ]" to "- [x]" (prefix-anchored sub) so a "- [ ]"
#     token embedded in the description is NEVER touched. Covers flat tasks.md
#     rows, plan "- [ ] **Step N:**" steps, and Done-criteria boxes.
#   TABLE locus — a table row (line starts with "|") whose FIRST data cell,
#     trimmed, EXACTLY equals <locator> (T1 must NOT match T10) AND whose LAST
#     cell, trimmed, is "[ ]". Flip that LAST cell "[ ]" -> "[x]" (never the
#     first "[ ]" on the row — a Task/Covers cell may legitimately hold "[ ]").
#
# Behavior (in order):
#   1. Parse <tasks-file> <section> <locator> plus optional --cmd/--exit/--diff
#      flags. Wrong positional count, unknown flags, or missing flag values ->
#      exit 2.
#   2. Validate optional evidence fields BEFORE any file read/scan that could
#      mutate:
#        (a) any field containing a newline is rejected -> exit 3;
#        (b) --exit, when provided, must be digits only -> exit 3, file
#            BYTE-UNCHANGED.
#   3. Within the section scope, count unchecked checkboxes matching <locator>
#      across both loci. >1 -> exit 5 (ambiguous, file unchanged). 0 unchecked:
#        - if an already-CHECKED box matches the locator -> exit 0 no-op
#          (idempotent re-run, file byte-unchanged);
#        - else -> exit 4 (not found, file unchanged).
#   4. Exactly 1 unchecked -> flip that single box. The ONLY byte change is the
#      checkbox itself ("- [ ]"->"- [x]" or the table's last cell). NO append:
#      evidence fields are NOT written into the file. Atomic write (mktemp in
#      the file's own dir + mv), log supplied fields, exit 0.
#
# Portability: bash 3.2 (no namerefs/declare -n, mapfile/readarray, associative
# arrays); BSD awk/sed safe (no GNU-only flags; awk+mktemp+mv, never sed -i);
# clean under "shellcheck --severity=warning". Self-contained (does NOT source
# hooks/lib), so it runs on hook-less harnesses.
#
# Injection safety: <section>, <locator>, and optional fields are UNTRUSTED.
# They are never interpolated into the awk program text, never eval'd, never
# used as a printf format string. Section and locator reach awk only via the
# environment (ENVIRON[], which does no escape processing), never via -v. The
# optional evidence fields never reach awk at all.

set -euo pipefail

usage() {
  printf 'usage: tick.sh <tasks-file> <section> <locator> [--cmd <cmd>] [--exit <rc>] [--diff <diff>]\n' >&2
}

# --- Step 1: arg parsing ----------------------------------------------------
if [ "$#" -lt 3 ]; then
  usage
  exit 2
fi

TASKS_FILE="$1"
SECTION="$2"
LOCATOR="$3"
shift 3

CMD_VAL=""
HAVE_CMD=0
EXIT_VAL=""
HAVE_EXIT=0
DIFF_VAL=""
HAVE_DIFF=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --cmd)
      if [ "$#" -lt 2 ]; then usage; exit 2; fi
      CMD_VAL="$2"
      HAVE_CMD=1
      shift 2
      ;;
    --cmd=*)
      CMD_VAL="${1#--cmd=}"
      HAVE_CMD=1
      shift
      ;;
    --exit)
      if [ "$#" -lt 2 ]; then usage; exit 2; fi
      EXIT_VAL="$2"
      HAVE_EXIT=1
      shift 2
      ;;
    --exit=*)
      EXIT_VAL="${1#--exit=}"
      HAVE_EXIT=1
      shift
      ;;
    --diff)
      if [ "$#" -lt 2 ]; then usage; exit 2; fi
      DIFF_VAL="$2"
      HAVE_DIFF=1
      shift 2
      ;;
    --diff=*)
      DIFF_VAL="${1#--diff=}"
      HAVE_DIFF=1
      shift
      ;;
    *)
      usage
      exit 2
      ;;
  esac
done

# --- Step 2: validate optional fields FIRST (before locating / touching file)
# (a) Reject any field containing a newline.
#     bash-3.2-safe: $'\n' is ANSI-C quoting (a literal LF), NOT command
#     substitution — $(printf '\n') would strip the trailing newline and yield
#     "" which matches every string.
nl=$'\n'
for field_val in "$CMD_VAL" "$EXIT_VAL" "$DIFF_VAL"; do
  case "$field_val" in
    *"$nl"*)
      printf 'tick.sh: multi-line field rejected for locator %s — no tick written.\n' "$LOCATOR" >&2
      exit 3
      ;;
  esac
done

# (b) When --exit is given, require a non-negative integer.
if [ "$HAVE_EXIT" -eq 1 ]; then
  case "$EXIT_VAL" in
    ""|*[!0-9]*)
      printf 'tick.sh: invalid --exit value for locator %s — no tick written.\n' "$LOCATOR" >&2
      exit 3
      ;;
  esac
fi

# --- File must exist now that optional fields are valid --------------------
if [ ! -f "$TASKS_FILE" ]; then
  printf 'tick.sh: tasks file not found: %s\n' "$TASKS_FILE" >&2
  exit 4
fi

# --- Step 3: classify matches within the section scope ----------------------
# Single awk pass. SECTION and LOCATOR arrive via ENVIRON (NOT -v: -v processes
# backslash escapes and is an injection surface; ENVIRON does neither). Optional
# evidence fields are NOT passed — they never enter awk. The pass emits two integers:
#   unchecked  — boxes (LIST or TABLE) matching the locator that are UNCHECKED
#   checked    — boxes matching the locator that are already CHECKED (idempotency)
#
# Scope rule: with an empty SECTION the whole file is in scope. Otherwise scope
# opens at each "## " header whose NORMALIZED text EXACTLY EQUALS the normalized
# SECTION arg (both stripped of leading "#" chars + surrounding whitespace via
# hdrnorm) and closes at the next "## " header. EXACT equality — not a prefix —
# so "Phase 1" never matches "Phase 10" / "Phase 1b" / "Phase 1.5".
#
# LIST detection is PREFIX-ANCHORED via a regex on $0 (^[[:space:]]*- \[ \]),
# never index($0,"- [ ]") — that is the embedded-token fix: a description
# containing the text "- [ ]" must NOT be counted as an unchecked box.
# TABLE detection keys on FIRST-cell EXACT equality (T1 != T10) and LAST-cell.
COUNTS="$(
  TICK_SECTION="$SECTION" TICK_LOC="$LOCATOR" awk '
    function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
    function hdrnorm(s) { gsub(/^#+[[:space:]]*/, "", s); gsub(/[[:space:]]+$/, "", s); return s }
    BEGIN {
      loc     = ENVIRON["TICK_LOC"]
      # Normalize the SECTION arg ONCE: strip leading "#" chars + surrounding
      # whitespace so it compares EXACTLY against each normalized header.
      snorm = hdrnorm(ENVIRON["TICK_SECTION"])
      have_section = (length(snorm) > 0)
      in_scope = (have_section ? 0 : 1)
      unchecked = 0
      checked = 0
    }
    # Section scoping on "## " headers (only when a section was requested).
    have_section && /^## / {
      # EXACT full-header scope: normalize THIS header the SAME way as the
      # section arg and scope on EQUALITY. "Phase 1" thus never matches
      # "Phase 10" / "Phase 1b" / "Phase 1.5" — those normalize to distinct
      # strings. This expression MUST stay byte-identical in the flip pass.
      hnorm = hdrnorm($0)
      in_scope = (hnorm == snorm) ? 1 : 0;
      next
    }
    in_scope == 0 { next }

    # TABLE locus: row starts with "|". Split on "|"; first data cell is $2,
    # last cell is $(NF-1) given the trailing "|". Exact-equality on the ID.
    /^[ \t]*\|/ {
      n = split($0, cell, "|")
      if (n >= 3) {
        first = trim(cell[2])
        last  = trim(cell[n - 1])
        if (first == loc) {
          if (last == "[ ]") { unchecked++ }
          else if (last == "[x]") { checked++ }
        }
      }
      next
    }

    # LIST locus: prefix-anchored unchecked / checked, locator as fixed string.
    {
      if (index($0, loc) > 0) {
        if ($0 ~ /^[ \t]*- \[ \]/) { unchecked++ }
        else if ($0 ~ /^[ \t]*- \[x\]/) { checked++ }
      }
    }
    END { print unchecked, checked }
  ' "$TASKS_FILE"
)"
UNCHECKED="${COUNTS%% *}"
CHECKED="${COUNTS##* }"

# --- Act on the counts ------------------------------------------------------
if [ "$UNCHECKED" -gt 1 ]; then
  printf 'tick.sh: ambiguous locator %s in section "%s" — matches %s unchecked boxes.\n' "$LOCATOR" "$SECTION" "$UNCHECKED" >&2
  exit 5
fi

if [ "$UNCHECKED" -eq 0 ]; then
  # Idempotency: the locator already points at a CHECKED box → safe no-op.
  if [ "$CHECKED" -ge 1 ]; then
    exit 0
  fi
  printf 'tick.sh: locator %s in section "%s" matched no unchecked box.\n' "$LOCATOR" "$SECTION" >&2
  exit 4
fi

# --- Step 4: exactly one unchecked match → flip it, NO append ---------------
# Section + locator via ENVIRON; neither touches the awk program text. Optional
# evidence fields are NOT involved here. `flipped` guards against touching any
# later line. The ONLY byte change is the single checkbox.
DIR="$(dirname "$TASKS_FILE")"
TMP="$(mktemp "$DIR/.tick.XXXXXX")"
# Best-effort cleanup if we die before the atomic mv.
trap 'rm -f "$TMP"' EXIT

# Record whether the original file ends in a trailing newline. awk's print adds
# one newline per record, so a file that lacked a final newline would gain one.
# $(tail -c1) strips a trailing newline in command substitution: a NON-empty
# result means the last byte is content (NO trailing newline); an empty result
# means the last byte was a newline (HAS trailing newline). We restore the
# original state after the awk pass so the only byte change is the checkbox.
ORIG_HAS_NL=1
if [ -n "$(tail -c1 "$TASKS_FILE")" ]; then ORIG_HAS_NL=0; fi

# FS=OFS="|" so that assigning a TABLE field rebuilds $0 with "|" as separator
# (the default OFS=" " would turn every pipe into a space and corrupt the
# table). LIST lines contain no "|", so $0 is a single field and rebuilds
# verbatim; the LIST sub() operates on $0 directly without an OFS rebuild.
TICK_SECTION="$SECTION" TICK_LOC="$LOCATOR" awk '
  function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
  function hdrnorm(s) { gsub(/^#+[[:space:]]*/, "", s); gsub(/[[:space:]]+$/, "", s); return s }
  BEGIN {
    FS = "|"; OFS = "|"
    loc     = ENVIRON["TICK_LOC"]
    # Normalize the SECTION arg ONCE: strip leading "#" chars + surrounding
    # whitespace so it compares EXACTLY against each normalized header.
    snorm = hdrnorm(ENVIRON["TICK_SECTION"])
    have_section = (length(snorm) > 0)
    in_scope = (have_section ? 0 : 1)
    flipped = 0
  }
  # Header lines: re-scope. $0 has no "|" so it prints back verbatim.
  have_section && /^## / {
    # EXACT full-header scope: normalize THIS header the SAME way as the
    # section arg and scope on EQUALITY. "Phase 1" thus never matches
    # "Phase 10" / "Phase 1b" / "Phase 1.5" — those normalize to distinct
    # strings. This expression MUST stay byte-identical in the scan pass.
    hnorm = hdrnorm($0)
    in_scope = (hnorm == snorm) ? 1 : 0;
    print $0
    next
  }
  {
    if (flipped == 0 && in_scope == 1) {
      # TABLE locus.
      if ($0 ~ /^[ \t]*\|/ && NF >= 3) {
        first = trim($2)
        last  = trim($(NF - 1))
        if (first == loc && last == "[ ]") {
          sub(/\[ \]/, "[x]", $(NF - 1))
          flipped = 1
          print $0
          next
        }
      }
      # LIST locus: prefix-anchored unchecked + fixed-string locator. The
      # sub() is anchored to the LEADING box so an embedded "- [ ]" in the
      # description is never touched.
      else if ($0 ~ /^[ \t]*- \[ \]/ && index($0, loc) > 0) {
        sub(/- \[ \]/, "- [x]")
        flipped = 1
        print $0
        next
      }
    }
    print $0
  }
' "$TASKS_FILE" > "$TMP"

# Restore the original's no-trailing-newline state if it lacked one. $(cat …)
# strips ALL trailing newlines; awk added exactly one (the original's last byte
# was content), so this is a byte-perfect restore. bash performs the command
# substitution BEFORE the redirection truncates $TMP, so reading and writing the
# same file here is safe.
if [ "$ORIG_HAS_NL" -eq 0 ]; then
  printf '%s' "$(cat "$TMP")" > "$TMP"
fi

# Preserve mode of the original where possible (best-effort; ignore failure).
# GNU first, each probe its own assignment: GNU `stat -f` is --file-system and
# prints a filesystem block before failing, which a fallback inside the same
# substitution would append to (BSD `stat -c` fails with nothing on stdout).
tasks_mode="$(stat -c '%a' "$TASKS_FILE" 2>/dev/null)" ||
  tasks_mode="$(stat -f '%Lp' "$TASKS_FILE" 2>/dev/null)" || tasks_mode=644
chmod "$tasks_mode" "$TMP" 2>/dev/null || true

mv "$TMP" "$TASKS_FILE"
trap - EXIT

if [ "$HAVE_CMD" -eq 1 ] || [ "$HAVE_EXIT" -eq 1 ] || [ "$HAVE_DIFF" -eq 1 ]; then
  log_line="tick.sh: ticked locator=$LOCATOR section=$SECTION"
  if [ "$HAVE_CMD" -eq 1 ]; then log_line="$log_line cmd=$CMD_VAL"; fi
  if [ "$HAVE_EXIT" -eq 1 ]; then log_line="$log_line exit=$EXIT_VAL"; fi
  if [ "$HAVE_DIFF" -eq 1 ]; then log_line="$log_line diff=$DIFF_VAL"; fi
  printf '%s\n' "$log_line" >&2
  if [ -n "${TICK_LOG_FILE:-}" ] && [ ! -L "$TICK_LOG_FILE" ] && { [ ! -e "$TICK_LOG_FILE" ] || [ -f "$TICK_LOG_FILE" ]; }; then
    printf '%s\n' "$log_line" >> "$TICK_LOG_FILE" 2>/dev/null ||
      printf 'tick.sh: warning: could not append to TICK_LOG_FILE: %s\n' "$TICK_LOG_FILE" >&2
  fi
fi

exit 0
