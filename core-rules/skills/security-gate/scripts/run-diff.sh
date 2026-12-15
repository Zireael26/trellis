#!/usr/bin/env bash
# Mode 2 — diff scan against the latest baseline.
# Scoped to files changed in the push range. Findings already known to the
# baseline JSON are skipped, except Semgrep findings without a proven
# unchanged start line. Emits a verdict block in the same shape as
# process-gate. Exit codes:
#   0  MERGEABLE          — no new Critical/High findings
#   2  NEEDS CHANGES      — only new Medium/Low findings
#   1  BLOCKED            — new Critical/High finding or required scan incomplete
#
# Usage: run-diff.sh [<project-dir>] [--range=<gitspec>] [--no-llm]
#                    [--baseline=<path-to-json>] [--mode=push|merge]
#
# Husky pre-push wiring (added to core-rules/husky/pre-push) passes the
# computed range derived from the stdin refs. process-gate's adapter passes
# --mode; run directly, the gate defaults to push.
#
# The range never configures its own scan. Project-local config, the gitleaks
# config/ignore files, the OSV config and the dedupe baseline are read from the
# range BASE; local.config.sh is parsed as data; engines are absolute PATH
# binaries outside the project. A range that changes any of them is scanned
# under the base copies: push mode prints a notice, merge mode BLOCKS until the
# repo owner's `gate-config-approved: <head>` line is on the one open PR.

# A function named after a tool or builtin this gate runs would answer for it,
# and an exported one (`BASH_FUNC_semgrep%%`) arrives with the environment.
# Every command name can be shadowed, `builtin` included; a variable assignment
# cannot. Setting POSIXLY_CORRECT turns on POSIX mode, where special builtins
# (`unset`, `set`) are found before functions, so the first purge cannot be
# intercepted. The rest go once `builtin` is the real one again. Callers that
# launch this script use `bash -p`, which imports no functions and reads no
# BASH_ENV at all; this prologue covers a direct launch.
POSIXLY_CORRECT=y
unset -f builtin command type set unset compgen
set +o posix
builtin unset POSIXLY_CORRECT
for _sg_fn in $(builtin compgen -A function 2>/dev/null); do builtin unset -f "$_sg_fn"; done
builtin unset -f semgrep gitleaks osv-scanner shellcheck python3 git jq gh
builtin unset _sg_fn

set -uo pipefail

case "$0" in */*) _sg_self_dir="${0%/*}" ;; *) _sg_self_dir=. ;; esac
SKILL_DIR="$(builtin cd "$_sg_self_dir/.." && builtin pwd)"
builtin source "$SKILL_DIR/scripts/lib/engine.sh"
# Relative and empty PATH entries resolve against the cwd; drop them before the
# first external command. Entries inside the project go once it is known.
sg_path_sanitize

# --- arg parse -------------------------------------------------------------
PROJECT_DIR=""
RANGE=""
BASELINE=""
MODE="push"
TARGET_MAIN=false
# NO_LLM is set by --no-llm; consumption pending — flag accepted for CLI parity
# with run-baseline.sh / run-redteam.sh.
# shellcheck disable=SC2034
NO_LLM=0
# shellcheck disable=SC2034
for arg in "$@"; do
  case "$arg" in
    --range=*)    RANGE="${arg#--range=}" ;;
    --baseline=*) BASELINE="${arg#--baseline=}" ;;
    --no-llm)     NO_LLM=1 ;;
    --mode=push|--mode=merge) MODE="${arg#--mode=}" ;;
    --target=main) TARGET_MAIN=true ;;
    --*)        echo "unknown flag: $arg" >&2; exit 64 ;;
    *)            PROJECT_DIR="$arg" ;;
  esac
done

print_verdict() {
  local sast="$1" deps="$2" secrets="$3" overall="$4"
  printf "## security-gate verdict (diff)\n\n"
  # A refusal before the diff base resolves has no receipt to print.
  [ -z "${DIFF_BASE_RECEIPT:-}" ] || printf "%s\n\n" "$DIFF_BASE_RECEIPT"
  # Set once the baseline is read; a refusal before that has none.
  [ -z "${BASELINE_RECEIPT:-}" ] || printf "%-18s %s\n" "Baseline:" "$BASELINE_RECEIPT"
  printf "%-18s %s\n" "SAST:"            "$sast"
  printf "%-18s %s\n" "Deps:"            "$deps"
  printf "%-18s %s\n" "Secrets:"         "$secrets"
  printf "%-18s ➖ n/a\n" "Stack-specific:"
  printf "\nOverall: %s\n\n" "$overall"
}

# A refusal before any scan: the gate cannot name whose config to trust.
config_refuse() {
  printf 'security-gate: %s\n' "$1" >&2
  print_verdict "❌ fail" "❌ fail" "❌ fail" "BLOCKED"
  exit 1
}

# --- resolve project dir --------------------------------------------------
if [ -z "$PROJECT_DIR" ]; then
  if [ -n "${CODEX_PROJECT_DIR:-}" ] && [ -d "$CODEX_PROJECT_DIR" ]; then
    PROJECT_DIR="$CODEX_PROJECT_DIR"
  elif [ -n "${CLAUDE_PROJECT_DIR:-}" ] && [ -d "$CLAUDE_PROJECT_DIR" ]; then
    PROJECT_DIR="$CLAUDE_PROJECT_DIR"
  else
    # The checkout cannot supply the git used to discover its own root.
    PROJECT_DIR="$(sg_project_from_cwd)" || config_refuse "cannot discover the project root"
  fi
fi
PROJECT_DIR="$(cd "$PROJECT_DIR" && pwd)"
if ! sg_path_sanitize "$PROJECT_DIR"; then
  echo "security-gate: cannot resolve project dir $PROJECT_DIR" >&2
  exit 1
fi
# git runs from here on, so it is vetted before its first use, not after.
sg_resolve_engine git "$PROJECT_DIR" >/dev/null || [ "$?" -ne 3 ] \
  || config_refuse "git resolves inside the scanned project; refusing to run it"
# PATH entries outside the checkout can themselves contain symlinks into it.
# Pin every bare helper used here and by the diff-base resolver before use.
sg_vet_helpers "$PROJECT_DIR" bash git basename mktemp mkdir rm cat head awk cut sed grep tr jq ls sort tail date \
  || config_refuse "unsafe helper; refusing to run it"
SG_BASH="$(sg_checked_program "$BASH" "$PROJECT_DIR")" \
  || config_refuse "unsafe bash at $BASH; refusing to run it"
builtin unset BASH_ENV ENV PYTHONPATH PYTHONHOME CDPATH
# The project key names the REPOSITORY, not the directory the run happened in.
# `basename $PROJECT_DIR` is the worktree name inside a linked worktree, so a
# worktree could never match its own repo's baseline and every diff scan there
# was skipped as "no baseline found". Derive from the common git dir instead,
# which is shared by every worktree of one repository.
PROJECT_NAME="$(basename "$PROJECT_DIR")"
if _sg_common="$(git -C "$PROJECT_DIR" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" \
   && [ -n "$_sg_common" ]; then
  _sg_repo="$(cd "$_sg_common/.." 2>/dev/null && pwd)" || _sg_repo=""
  [ -n "$_sg_repo" ] && PROJECT_NAME="$(basename "$_sg_repo")"
fi
PROJECT_NAME="${SECURITY_GATE_PROJECT_NAME:-$PROJECT_NAME}"

# Merge mode never derives a range: a guessed `HEAD~1..HEAD` would make an
# earlier candidate commit the trusted base.
[ "$MODE" != merge ] || [ -n "$RANGE" ] || config_refuse "merge mode requires --range/--base"

# --- diff base ------------------------------------------------------------
# Spec 067: the process-gate resolver picks the base (an explicit --range stays
# verbatim) and print_verdict prints its receipt. Nothing resolvable leaves
# RANGE empty, and the failed diff below BLOCKs. The old default, minus its
# HEAD~1..HEAD last resort (D1), survives only for an install without the
# process-gate skill beside this one.
DIFF_BASE_LIB="$SKILL_DIR/../process-gate/scripts/lib/diff-base.sh"
if [ -f "$DIFF_BASE_LIB" ]; then
  # shellcheck source=../../process-gate/scripts/lib/diff-base.sh
  . "$DIFF_BASE_LIB"
  _sg_cwd="$PWD"
  cd "$PROJECT_DIR" || exit 1
  if [ -n "$RANGE" ]; then db_resolve --range="$RANGE"; else db_resolve; fi
  _sg_db_rc=$?
  DIFF_BASE_RECEIPT="$(db_receipt)"
  cd "$_sg_cwd" || exit 1
  if [ -z "$RANGE" ] && [ "$_sg_db_rc" -ne 0 ]; then
    printf 'security-gate: %s\n' "$DB_REASON" >&2
  fi
  RANGE="${RANGE:-$DB_RANGE}"
else
  _sg_source=explicit
  if [ -z "$RANGE" ]; then
    _sg_source=default
    if git -C "$PROJECT_DIR" rev-parse --verify origin/main >/dev/null 2>&1; then
      RANGE="origin/main..HEAD"
    elif git -C "$PROJECT_DIR" rev-parse --verify main >/dev/null 2>&1; then
      RANGE="main..HEAD"
    elif git -C "$PROJECT_DIR" rev-parse --verify master >/dev/null 2>&1; then
      RANGE="master..HEAD"
    fi
  fi
  _sg_head="$(git -C "$PROJECT_DIR" symbolic-ref -q --short HEAD 2>/dev/null)" || _sg_head=detached
  if [ -z "$RANGE" ]; then
    printf 'security-gate: no diff base resolvable; pass --range\n' >&2
    DIFF_BASE_RECEIPT="diff-base: - - via refused (no diff base resolvable; pass --range) range=- head=$_sg_head"
  else
    DIFF_BASE_RECEIPT="diff-base: - ${RANGE%%..*} via $_sg_source (resolver absent) range=$RANGE head=$_sg_head"
  fi
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
WORK="$(builtin cd -- "$WORK" && builtin pwd)" || config_refuse "could not resolve the scratch directory"

# --- range base and head --------------------------------------------------
# Security config is read from the range BASE, so the base must be one commit.
# `A..B` diffs A against B and `A...B` diffs merge-base(A, B) against B; an
# empty side means HEAD, as in git. Any other spec (a single rev, `^A B`) has no
# single base, and guessing one would be choosing whose config to trust.
case "$RANGE" in
  *...*) RANGE_BASE_SPEC="${RANGE%%...*}"; RANGE_HEAD_SPEC="${RANGE#*...}"; RANGE_SYMMETRIC=1 ;;
  *..*)  RANGE_BASE_SPEC="${RANGE%%..*}";  RANGE_HEAD_SPEC="${RANGE#*..}";  RANGE_SYMMETRIC=0 ;;
  *)     config_refuse "cannot derive the range base from '$RANGE' (expected <base>..<head> or <base>...<head>)" ;;
esac
resolve_commit() {
  case "$1" in -*) return 1 ;; esac
  git -C "$PROJECT_DIR" rev-parse --verify --quiet "${1:-HEAD}^{commit}" 2>/dev/null
}
if ! RANGE_BASE="$(resolve_commit "$RANGE_BASE_SPEC")" \
   || ! RANGE_HEAD="$(resolve_commit "$RANGE_HEAD_SPEC")"; then
  config_refuse "cannot resolve the range base and head of '$RANGE'"
fi
if [ "$RANGE_SYMMETRIC" -eq 1 ]; then
  RANGE_BASE="$(git -C "$PROJECT_DIR" merge-base "$RANGE_BASE" "$RANGE_HEAD" 2>/dev/null)" \
    || config_refuse "no merge base for the range base of '$RANGE'"
fi

# --- load project-local config from the range base -------------------------
# The file used to be sourced from the worktree being scanned, so the range
# under review could define semgrep()/gitleaks(), prepend PATH or switch
# ShellCheck off, and then be judged MERGEABLE by the scanner it had replaced.
# It is now read from the base commit and parsed as data. Accepted lines are
# blanks, comments and NAME=value, where NAME is SECURITY_GATE_* (applied) or
# LLM_* (documented, consumed by baseline/redteam, ignored here), and value is a
# literal: a bare word, '...', "..." without $ ` \, or the default-preserving
# "${NAME:-literal}" naming its own key. Anything else BLOCKS. A plain
# assignment overrides the environment, as sourcing did.
CONFIG_BAD_LINE=0
parse_config_data() {
  # Literal patterns preserve C byte semantics, including invalid UTF-8.
  local line key val raw tail default n=0 whitespace=$' \t\r\n\v\f'
  while IFS= builtin read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    line="${line#"${line%%[!$whitespace]*}"}"
    case "$line" in ''|'#'*) continue ;; esac
    CONFIG_BAD_LINE="$n"
    case "$line" in *=*) ;; *) return 1 ;; esac
    key=${line%%=*} val=${line#*=}
    case "$key" in SECURITY_GATE_?*) raw=${key#SECURITY_GATE_} ;; LLM_?*) raw=${key#LLM_} ;; *) return 1 ;; esac
    case "$raw" in *[!ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_]*) return 1 ;; esac
    default=false
    case "$val" in
      '"'*)
        val=${val#'"'}
        case "$val" in *'"'*) tail=${val#*'"'}; val=${val%%'"'*} ;; *) return 1 ;; esac
        case "$val" in
          '${'*':-'*'}')
            raw=${val#'${'}; raw=${raw%%':-'*}
            [ "$raw" = "$key" ] || return 1
            val=${val#*':-'}; val=${val%'}'}
            case "$val" in *'}'*) return 1 ;; esac
            default=true ;;
        esac
        case "$val" in *'$'*|*'`'*|*'\'*|*'"'*) return 1 ;; esac ;;
      "'"*)
        val=${val#"'"}
        case "$val" in *"'"*) tail=${val#*"'"}; val=${val%%"'"*} ;; *) return 1 ;; esac ;;
      *)
        raw=$val; val=${val%%[$whitespace]*}; tail=${raw#"$val"}
        case "$val" in *[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_./:,@+%=-]*) return 1 ;; esac ;;
    esac
    case "$tail" in
      '') ;;
      [$whitespace]*) tail=${tail#"${tail%%[!$whitespace]*}"}; case "$tail" in ''|'#'*) ;; *) return 1 ;; esac ;;
      *) return 1 ;;
    esac
    # A repeated key is last-wins; a self-default preserves a nonempty value.
    case "$key" in
      SECURITY_GATE_*)
        if [ "$default" = false ] || [ -z "${!key:-}" ]; then
          builtin printf -v "$key" '%s' "$val"
        fi ;;
    esac
  done < "$1"
  CONFIG_BAD_LINE=0
}
base_has() {
  git -C "$PROJECT_DIR" cat-file -e "$RANGE_BASE:$1" 2>/dev/null
}
base_copy() {
  git -C "$PROJECT_DIR" show "$RANGE_BASE:$1" >"$2" 2>/dev/null \
    || config_refuse "could not read $1 from range base $RANGE_BASE"
}
# A worktree-only file is not loaded. Say so, so a fallback to defaults is
# never mistaken for the project's own settings.
note_worktree_only() {
  [ ! -e "$PROJECT_DIR/$1" ] \
    || printf 'security-gate: note: %s is not in range base %s; the worktree copy is not loaded\n' "$1" "$RANGE_BASE"
}
cfg_n=0
for cfg in \
  .claude/skills/security-gate-local/local.config.sh \
  .agents/skills/security-gate-local/local.config.sh; do
  cfg_n=$((cfg_n + 1))
  if base_has "$cfg"; then
    base_copy "$cfg" "$WORK/local.config.$cfg_n"
    parse_config_data "$WORK/local.config.$cfg_n" \
      || config_refuse "security-gate local config is not data: $cfg line $CONFIG_BAD_LINE at $RANGE_BASE"
  else
    note_worktree_only "$cfg"
  fi
done

# PROJECT_NAME was resolved before the config load, so a pin set in that file
# never took effect and a clone or detached export fell back to its directory
# basename, found no baseline and skipped the whole diff scan (2026-09-07: the
# clone reported "no baseline JSON found for project
# 'spec047-gate-clone.XXXXXX'" while the tracked config pinned
# trellis-instance). Re-apply after the load so the file's own intent holds; an
# inherited environment value still wins when the file uses the
# default-preserving form.
PROJECT_NAME="${SECURITY_GATE_PROJECT_NAME:-$PROJECT_NAME}"

PROFILE="${SECURITY_GATE_STACK_PROFILE:-web-next}"
# semgrep's own per-file rule timeout is 5 s, which a loaded machine exceeds on
# large files. A rule that still times out leaves the scan partial, which
# blocks. 0 would disable timeouts, so only 1-600 seconds is accepted.
SEMGREP_RULE_TIMEOUT=30
case "${SECURITY_GATE_SEMGREP_TIMEOUT:-}" in
  '') ;;
  *[!0-9]*|0*) echo "warn: SECURITY_GATE_SEMGREP_TIMEOUT must be 1-600 seconds; using $SEMGREP_RULE_TIMEOUT" >&2 ;;
  *) if [ "$SECURITY_GATE_SEMGREP_TIMEOUT" -le 600 ]; then
       SEMGREP_RULE_TIMEOUT="$SECURITY_GATE_SEMGREP_TIMEOUT"
     else
       echo "warn: SECURITY_GATE_SEMGREP_TIMEOUT must be 1-600 seconds; using $SEMGREP_RULE_TIMEOUT" >&2
     fi ;;
esac
# The project manifest is another gate config input, but it is read only from
# the resolved range base. A candidate cannot shorten its own Semgrep timeout.
TRELLIS_MANIFEST="$WORK/trellis.json"
if base_has .trellis.json; then
  base_copy .trellis.json "$TRELLIS_MANIFEST"
  jq -e '
    def valid_security_gate:
      type == "object"
      and ((keys_unsorted - ["semgrep_timeout"]) | length == 0)
      and ((has("semgrep_timeout") | not) or
        (.semgrep_timeout | type == "number" and floor == . and . >= 1 and . <= 600));
    type == "object"
    and ((has("security_gate") | not) or (.security_gate | valid_security_gate))
  ' "$TRELLIS_MANIFEST" >/dev/null 2>&1 \
    || config_refuse "base .trellis.json security_gate.semgrep_timeout must be an integer from 1-600"
  BASE_SEMGREP_TIMEOUT="$(jq -r 'if has("security_gate") and (.security_gate | has("semgrep_timeout")) then .security_gate.semgrep_timeout else empty end' "$TRELLIS_MANIFEST")" \
    || config_refuse "could not read security_gate.semgrep_timeout from base .trellis.json"
  [ -z "$BASE_SEMGREP_TIMEOUT" ] || SEMGREP_RULE_TIMEOUT="$BASE_SEMGREP_TIMEOUT"
else
  note_worktree_only .trellis.json
fi
AUDIT_DIR_REL="${SECURITY_GATE_AUDIT_DIR:-audits}"
AUDIT_DIR_REL="${AUDIT_DIR_REL#./}"
AUDIT_DIR_REL="${AUDIT_DIR_REL%/}"

# --- engines --------------------------------------------------------------
# Absolute PATH binaries outside the project (lib/engine.sh): no function,
# alias or builtin, no relative PATH entry, nothing whose real path is in the
# scanned tree. The config above is data, so it cannot have moved PATH. An
# engine that resolves into the project BLOCKS; a missing one is reported by
# its stage. osv-scanner is resolved the same way inside lib/osv.sh.
resolve_engine() {
  local path rc=0
  path="$(sg_resolve_engine "$2" "$PROJECT_DIR")" || rc=$?
  [ "$rc" -ne 3 ] || config_refuse "$2 resolves inside the scanned project; refusing to run it"
  builtin printf -v "$1" '%s' "$path"
}
resolve_engine SEMGREP_BIN semgrep
resolve_engine SHELLCHECK_BIN shellcheck
resolve_engine GITLEAKS_BIN gitleaks
resolve_engine GH_BIN gh
resolve_engine GIT_BIN git
# python3 is run as the real binary behind any shim (lib/engine.sh).
_sg_py_rc=0
PYTHON3_BIN="$(sg_resolve_python "$PROJECT_DIR")" || _sg_py_rc=$?
[ "$_sg_py_rc" -ne 3 ] || config_refuse "python3 resolves inside the scanned project, or to an interpreter that cannot be vouched for; refusing to run it"
[ -n "$PYTHON3_BIN" ] || config_refuse "python3 not found on PATH; scanner output cannot be parsed"
builtin unset _sg_py_rc

# --- scanner config from the range base -------------------------------------
# gitleaks loads .gitleaks.toml from --source and .gitleaksignore from --source
# and the working directory unless told otherwise. Hand it the base copies, or
# the built-in rules and an empty ignore set when the base has none, and point
# --source at the git dir, which holds no tracked file.
GL_CONFIG_FILE="$WORK/gitleaks.toml"
GL_IGNORE_DIR="$WORK/gitleaks-ignore"
mkdir -p "$GL_IGNORE_DIR"
if base_has .gitleaks.toml; then
  base_copy .gitleaks.toml "$GL_CONFIG_FILE"
  # `[extend] path` is resolved against the invocation directory, not the
  # config file, so a base config that extends a file would read the range's
  # copy of it. Diff mode refuses external extensions; `useDefault` is fine.
  # gitleaks reads its config through Viper, which case-folds keys, so the
  # match is case-insensitive over a real TOML parse (quoted and dotted keys
  # included). Without tomllib the config cannot be verified and BLOCKS.
  # When `[extend] useDefault = true`, append the narrow Trellis prose
  # allowlist for `generic-api-key` (`floats/inexact` in Markdown prose).
  "$PYTHON3_BIN" -I - "$GL_CONFIG_FILE" <<'PY'
import sys
try:
    import tomllib
except ImportError:
    sys.exit(3)

PROSE_ALLOWLIST = b"""
[[allowlists]]
description = "Trellis: ignore lowercase slash-joined prose words in generic-api-key"
targetRules = ["generic-api-key"]
regexTarget = "secret"
regexes = ['''^[a-z]+(?:/[a-z]+)+$''']
"""

try:
    with open(sys.argv[1], "rb") as fh:
        raw = fh.read()
    data = tomllib.loads(raw.decode("utf-8"))
except (OSError, ValueError):
    sys.exit(2)

use_defaults = []
has_singular_allowlist = False
for key, value in data.items():
    low = key.lower()
    if low == "allowlist":
        has_singular_allowlist = True
    elif low == "extend" and isinstance(value, dict):
        if any(k.lower() == "path" for k in value):
            sys.exit(1)
        for k, v in value.items():
            if k.lower() == "usedefault":
                use_defaults.append(v)

# Gitleaks rejects mixing deprecated [allowlist] with [[allowlists]]; skip
# injection rather than break a valid base config, failing closed on prose.
if use_defaults and all(v is True for v in use_defaults) and not has_singular_allowlist:
    updated = raw + (b"" if raw.endswith(b"\n") else b"\n") + PROSE_ALLOWLIST
    try:
        tomllib.loads(updated.decode("utf-8"))
    except ValueError:
        sys.exit(0)
    try:
        with open(sys.argv[1], "wb") as fh:
            fh.write(updated)
    except OSError:
        sys.exit(4)
sys.exit(0)
PY
  case "$?" in
    0) ;;
    1) config_refuse "base .gitleaks.toml uses [extend] path; diff mode does not load external gitleaks config" ;;
    3) config_refuse "cannot verify base .gitleaks.toml: python3 has no tomllib" ;;
    4) config_refuse "could not write working gitleaks config" ;;
    *) config_refuse "base .gitleaks.toml is not valid TOML" ;;
  esac
else
  note_worktree_only .gitleaks.toml
  cat > "$GL_CONFIG_FILE" <<'TOML'
[extend]
useDefault = true

[[allowlists]]
description = "Trellis: ignore lowercase slash-joined prose words in generic-api-key"
targetRules = ["generic-api-key"]
regexTarget = "secret"
regexes = ['''^[a-z]+(?:/[a-z]+)+$''']
TOML
fi
if base_has .gitleaksignore; then
  base_copy .gitleaksignore "$GL_IGNORE_DIR/.gitleaksignore"
else
  note_worktree_only .gitleaksignore
fi
GL_SOURCE="$(git -C "$PROJECT_DIR" rev-parse --absolute-git-dir 2>/dev/null)" \
  || config_refuse "could not resolve the git dir of $PROJECT_DIR"

# osv-scanner auto-loads osv-scanner.toml beside every scanned manifest; its
# ignores would let the range waive its own advisories. lib/osv.sh passes this
# file as --config, which replaces discovery: the base root copy, else empty.
OSV_CONFIG_FILE="$WORK/osv-scanner.toml"
if base_has osv-scanner.toml; then
  base_copy osv-scanner.toml "$OSV_CONFIG_FILE"
else
  note_worktree_only osv-scanner.toml
  : > "$OSV_CONFIG_FILE"
fi

# --- dedupe baseline from the range base -------------------------------------
# A baseline the range adds or edits would mark its own findings as known.
# An explicit --baseline names a repository file (relative to the repo root,
# or absolute inside it); it is read from the BASE like the default, and a
# change to it is a gate-config change. Anything outside the repo is refused.
# Default to the newest baseline in the BASE commit's audit dir; tree entries
# are byte-sorted, so the last match is the newest date-prefixed file.
BASELINE_REL=""
if [ -n "$BASELINE" ]; then
  _sg_b="$BASELINE"
  case "$_sg_b" in
    /*)
      _sg_root="$(sg_physical_dir "$PROJECT_DIR")" || _sg_root=""
      _sg_dir="$(sg_physical_dir "${_sg_b%/*}/")" || _sg_dir=""
      [ -n "$_sg_root" ] && [ -n "$_sg_dir" ] \
        || config_refuse "--baseline must name a file in the repository: $BASELINE"
      sg_inside "$_sg_dir" "$_sg_root" \
        || config_refuse "--baseline must name a file in the repository: $BASELINE"
      _sg_b="${_sg_dir#"$_sg_root"}/${_sg_b##*/}"
      _sg_b="${_sg_b#/}" ;;
  esac
  _sg_b="${_sg_b#./}"
  case "/$_sg_b/" in
    //|*/../*|*/./*|*//*) config_refuse "--baseline must name a file in the repository: $BASELINE" ;;
  esac
  BASELINE_REL="$_sg_b"
  BASELINE=""
  if [ "$(git -C "$PROJECT_DIR" cat-file -t "$RANGE_BASE:$BASELINE_REL" 2>/dev/null)" = blob ]; then
    mkdir -p "$WORK/baseline"
    BASELINE="$WORK/baseline/${BASELINE_REL##*/}"
    base_copy "$BASELINE_REL" "$BASELINE"
  fi
elif [ -z "$BASELINE" ]; then
  _sg_base_baseline=""
  while IFS= builtin read -r -d '' _sg_path; do
    case "${_sg_path##*/}" in *-baseline-"$PROJECT_NAME".json) _sg_base_baseline="$_sg_path" ;; esac
  done < <(git -C "$PROJECT_DIR" ls-tree -z --name-only "$RANGE_BASE" -- "$AUDIT_DIR_REL/" 2>/dev/null)
  if [ -n "$_sg_base_baseline" ]; then
    mkdir -p "$WORK/baseline"
    BASELINE="$WORK/baseline/${_sg_base_baseline##*/}"
    base_copy "$_sg_base_baseline" "$BASELINE"
  fi
fi

# --- security config changed in range -------------------------------------
# The scan always runs under the base config. A range that changes it is a
# change to the gate itself: push mode says so and keeps the normal verdict;
# merge mode BLOCKS until the repo owner's `gate-config-approved: <head SHA>`
# line is on the one open PR for that head. There is no environment override.
# The scanner inputs are root-only: diff mode loads only these root paths (and
# the base audit dir's baselines and an explicit --baseline), so a nested copy
# of any of them is inert. The agent-loader paths of ruling B0-6 match at ANY
# depth, because pi can start in a subdirectory: **/.pi/**,
# **/.agents/{agents,workflows,skills}/**, and **/.trellis/**; and env files,
# **/.envrc and **/.env*, matched on the path only: this gate never reads an
# .env* file's contents. process-gate's own inputs count too: both
# process-gate-local trees, the deprecated .claude/skills/process-gate/
# local.config.sh and any secrets-allowlist.txt. Matching is case-insensitive
# across the whole set.
# This gate does not load the agent or env paths; process-gate (B0-4) keeps
# the identical list. **/.trellis.json counts too, at any depth: its
# template.branch can steer a default diff base, and a subproject's copy or a
# checkout started below the root steers resolution as well.
is_security_config_path() {
  local rc=1
  shopt -s nocasematch
  if [ -n "$FOLD_BASELINE_REL" ]; then
    case "$1" in "$FOLD_BASELINE_REL") shopt -u nocasematch; return 0 ;; esac
  fi
  case "$1" in
    .claude/skills/security-gate-local|.claude/skills/security-gate-local/*|\
    .claude/skills/process-gate-local|.claude/skills/process-gate-local/*|\
    .agents/skills/process-gate-local|.agents/skills/process-gate-local/*|\
    .claude/skills/process-gate/local.config.sh|\
    secrets-allowlist.txt|*/secrets-allowlist.txt|\
    .agents/skills/security-gate-local|.agents/skills/security-gate-local/*|\
    .gitleaks.toml|.gitleaksignore|.semgrepignore|osv-scanner.toml|\
    .pi|.pi/*|*/.pi|*/.pi/*|\
    .agents/agents|.agents/agents/*|*/.agents/agents|*/.agents/agents/*|\
    .agents/workflows|.agents/workflows/*|*/.agents/workflows|*/.agents/workflows/*|\
    .agents/skills|.agents/skills/*|*/.agents/skills|*/.agents/skills/*|\
    .trellis|.trellis/*|*/.trellis|*/.trellis/*|\
    .envrc|*/.envrc|.env*|*/.env*|\
    .trellis.json|*/.trellis.json|\
    "$FOLD_AUDIT_DIR_REL"/*-baseline-*.json) rc=0 ;;
  esac
  shopt -u nocasematch
  return "$rc"
}
git -C "$PROJECT_DIR" -c core.quotePath=false diff -z --name-only --no-renames \
  "$RANGE_BASE" "$RANGE_HEAD" -- >"$WORK/range-paths.z" 2>/dev/null \
  || config_refuse "could not list the paths changed in '$RANGE'"
# Gate-config paths are matched after NFKC + full case folding, and the audit
# dir and --baseline are folded the same way, so ASCII case variants (`.PI/x`)
# and compatibility forms match the protected set. Beyond that, ONE rule ends
# the Unicode look-alike chase: a changed path containing ANY non-ASCII byte,
# anywhere, is gate config (owner approval at merge, refused under
# --target=main). A case-insensitive filesystem can check such a name out as a
# protected path (`.agents/ſkills` as `.agents/skills`), and no list of
# look-alikes, format characters or fillers is complete. Non-ASCII names are
# rare in this fleet; the cost is an occasional owner approval. Only path
# names are read here.
FOLDED="$("$PYTHON3_BIN" -I - "$WORK/range-paths.z" "$WORK/range-paths.folded.z" \
  "$AUDIT_DIR_REL" "$BASELINE_REL" <<'PY'
import os, sys, unicodedata


def fold(text):
    return unicodedata.normalize("NFKC", unicodedata.normalize("NFKC", text).casefold())


src, dst, audit, baseline = sys.argv[1:5]
with open(src, "rb") as fh:
    raw = fh.read()
with open(dst, "wb") as out:
    for item in raw.split(b"\0"):
        if not item:
            continue
        path = os.fsdecode(item)
        folded = fold(path)
        # Any non-ASCII byte anywhere in the raw path makes it gate config.
        flag = b"1" if any(byte > 0x7F for byte in item) else b"0"
        out.write(item + b"\0" + os.fsencode(folded) + b"\0" + flag + b"\0")
print(fold(audit))
print(fold(baseline))
print("end")
PY
)" || config_refuse "could not normalise the paths changed in '$RANGE'"
# Three lines: folded audit dir, folded --baseline (possibly empty), "end".
FOLD_AUDIT_DIR_REL="${FOLDED%%$'\n'*}"
FOLDED="${FOLDED#*$'\n'}"
FOLD_BASELINE_REL="${FOLDED%%$'\n'*}"
[ "${FOLDED#*$'\n'}" = end ] || config_refuse "could not normalise the gate-config paths"
CONFIG_CHANGED=""
while IFS= builtin read -r -d '' p && IFS= builtin read -r -d '' folded \
    && IFS= builtin read -r -d '' nonascii; do
  if [ "$nonascii" = 1 ] || is_security_config_path "$folded"; then
    CONFIG_CHANGED="${CONFIG_CHANGED:+$CONFIG_CHANGED, }$p"
  fi
done < "$WORK/range-paths.folded.z"

cat > "$WORK/approval.py" <<'PY'
import json, re, sys


def load(path):
    try:
        with open(path) as fh:
            return json.load(fh)
    except (OSError, ValueError):
        return None


mode, path = sys.argv[1], sys.argv[2]
data = load(path)
if mode == "repo":
    owner_obj = data.get("owner") if isinstance(data, dict) else None
    owner = owner_obj.get("login") if isinstance(owner_obj, dict) else None
    otype = owner_obj.get("type") if isinstance(owner_obj, dict) else ""
    nwo = data.get("nameWithOwner") if isinstance(data, dict) else None
    if not isinstance(owner, str) or not owner or not isinstance(nwo, str) or not nwo:
        print("gh returned no repository owner")
        sys.exit(2)
    if not isinstance(otype, str):
        otype = ""
    print(f"{owner}\t{nwo}\t{otype}")
    sys.exit(0)

head = sys.argv[3].lower()
if mode == "select":
    if not isinstance(data, list):
        print("gh returned no PR list")
        sys.exit(2)
    # A full page may hide a second PR with this head; refuse rather than guess.
    if len(data) >= 1000:
        print("the open-PR search returned a full page (1000) and may be truncated")
        sys.exit(3)
    hits = [p for p in data if isinstance(p, dict) and isinstance(p.get("number"), int)
            and p.get("state") == "OPEN" and str(p.get("headRefOid") or "").lower() == head]
    if len(hits) != 1:
        found = ", ".join(f"#{p['number']} into {p.get('baseRefName') or '?'}" for p in hits)
        print(f"{len(hits)} open PRs have head {head}" + (f" ({found})" if found else "")
              + "; exactly one is required")
        sys.exit(3)
    print(hits[0]["number"])
    sys.exit(0)

owner, number = sys.argv[4], sys.argv[5]
otype = sys.argv[6] if len(sys.argv) > 6 else "User"
if not isinstance(data, dict) or str(data.get("number")) != number:
    print(f"gh returned no PR #{number}")
    sys.exit(2)
if data.get("state") != "OPEN" or str(data.get("headRefOid") or "").lower() != head:
    print(f"PR #{number} is not open at head {head}")
    sys.exit(3)
# The SHA is exact lowercase hex of the repository's object format (the range
# head's length: 40 for SHA-1, 64 for SHA-256); the owner login is exact. A
# trailing CR (CRLF bodies) is stripped from each line before matching.
line_re = re.compile(r"[ \t]*gate-config-approved:[ \t]*([0-9a-f]{%d})[ \t]*" % len(head))
login_re = re.compile(r"[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?")
comments = data.get("comments") or []
reviews = data.get("reviews") or []
# gh returns at most a page of each; a full page may hide the owner's line.
if len(comments) >= 100 or len(reviews) >= 100:
    print(f"PR #{number} has a full page of comments or reviews (100); the approval search may be truncated")
    sys.exit(5)
items = [("comment", c) for c in comments if isinstance(c, dict)]
items += [("review", r) for r in reviews if isinstance(r, dict) and r.get("state") != "DISMISSED"]
others = []
org_candidates = []
seen_org = set()
for kind, item in items:
    login = str((item.get("author") or {}).get("login") or "unknown")
    for line in str(item.get("body") or "").split("\n"):
        line = line[:-1] if line.endswith("\r") else line
        m = line_re.fullmatch(line)
        if not m:
            continue
        sha = m.group(1)
        if sha == head and login == owner:
            print(f"\"{line.strip()}\" ({kind} by @{login}, the repo owner, on PR #{number})")
            sys.exit(0)
        if sha == head and otype == "Organization" and login_re.fullmatch(login):
            if login not in seen_org:
                seen_org.add(login)
                org_candidates.append((kind, login, line.strip()))
        others.append(f"{sha[:12]} by @{login}")
if org_candidates:
    for kind, login, stripped in org_candidates:
        print(f"{kind}\t{login}\t{stripped}")
    sys.exit(6)
if others:
    print(f"PR #{number} has no repo-owner approval of head {head} (found {', '.join(others)})")
else:
    print(f"PR #{number} has no 'gate-config-approved: {head}' line from the repo owner")
sys.exit(4)
PY

# Sets CONFIG_BLOCK to the reason when the owner's approval is missing or
# cannot be read. The PR is the one OPEN PR whose head is the range head;
# none, several, or a closed one BLOCKS.
CONFIG_BLOCK=""
check_config_approval() {
  local out owner nwo otype number rc perm kind cand_login cand_line org_errors=""
  if [ -z "$GH_BIN" ]; then
    CONFIG_BLOCK="gh unavailable; the PR approval cannot be read"
    return
  fi
  if ! (builtin cd "$PROJECT_DIR" && "$GH_BIN" repo view --json owner,nameWithOwner) \
      >"$WORK/gh-repo.json" 2>/dev/null; then
    CONFIG_BLOCK="gh could not read the repository owner"
    return
  fi
  out="$("$PYTHON3_BIN" -I "$WORK/approval.py" repo "$WORK/gh-repo.json")" \
    || { CONFIG_BLOCK="$out"; return; }
  IFS=$'\t' read -r owner nwo otype <<< "$out"
  # gh repo view queries GraphQL RepositoryOwner, which omits .owner.type.
  # Resolve via REST repos/<nwo> whenever omitted; fail closed on lookup error
  # so Organization-owned repos are never silently downgraded to User.
  if [ -z "$otype" ]; then
    if ! otype="$(builtin cd "$PROJECT_DIR" && "$GH_BIN" api "repos/$nwo" --jq '.owner.type // empty' 2>/dev/null)" || [ -z "$otype" ]; then
      CONFIG_BLOCK="gh could not read the repository owner type for $nwo"
      return
    fi
  fi
  case "$otype" in
    User|Organization) ;;
    *) CONFIG_BLOCK="unknown repository owner type '$otype' for $nwo"; return ;;
  esac
  if ! (builtin cd "$PROJECT_DIR" && "$GH_BIN" pr list --repo "$nwo" --state open \
      --search "$RANGE_HEAD" --json number,state,headRefOid,baseRefName --limit 1000) \
      >"$WORK/gh-prs.json" 2>/dev/null; then
    CONFIG_BLOCK="gh could not list the open PRs of $nwo"
    return
  fi
  number="$("$PYTHON3_BIN" -I "$WORK/approval.py" select "$WORK/gh-prs.json" "$RANGE_HEAD")" \
    || { CONFIG_BLOCK="$number"; return; }
  if ! (builtin cd "$PROJECT_DIR" && "$GH_BIN" pr view "$number" --repo "$nwo" \
      --json number,state,headRefOid,baseRefName,comments,reviews) >"$WORK/gh-pr.json" 2>/dev/null; then
    CONFIG_BLOCK="gh could not read PR #$number"
    return
  fi
  rc=0
  out="$("$PYTHON3_BIN" -I "$WORK/approval.py" approve "$WORK/gh-pr.json" "$RANGE_HEAD" "$owner" "$number" "$otype")" || rc=$?
  if [ "$rc" -eq 0 ]; then
    printf 'security-gate: approval: %s\n' "$out"
    return
  fi
  if [ "$rc" -eq 6 ] && [ "$otype" = "Organization" ]; then
    while IFS=$'\t' read -r kind cand_login cand_line; do
      [ -n "$cand_login" ] || continue
      if perm="$(builtin cd "$PROJECT_DIR" && "$GH_BIN" api "repos/$nwo/collaborators/$cand_login/permission" --jq '.permission // empty' 2>/dev/null)" && [ "$perm" = "admin" ]; then
        printf 'security-gate: approval: "%s" (%s by @%s, org repo admin, on PR #%s)\n' "$cand_line" "$kind" "$cand_login" "$number"
        return
      elif [ -n "${perm:-}" ]; then
        org_errors="${org_errors:+$org_errors, }@$cand_login (permission $perm, need admin)"
      else
        org_errors="${org_errors:+$org_errors, }@$cand_login (permission lookup failed)"
      fi
    done <<< "$out"
    CONFIG_BLOCK="PR #$number has no org-admin approval of head $RANGE_HEAD (checked ${org_errors:-none})"
    return
  fi
  CONFIG_BLOCK="${out:-the PR approval could not be parsed}"
}

if [ -n "$CONFIG_CHANGED" ]; then
  printf 'security-gate: security-gate config files changed in range: %s\n' "$CONFIG_CHANGED"
  # A push that targets main/master (pre-push passes --target=main through
  # process-gate) never changes gate config, whatever PR approval exists.
  [ "$TARGET_MAIN" != true ] \
    || config_refuse "gate config changed in range: a push that targets main/master cannot change gate config, approved or not; merge it through its PR"
  if [ "$MODE" = merge ]; then
    check_config_approval
  else
    printf 'security-gate: NOTICE: security config changed in range: scanned with BASE config; merge requires gate-config-approved: %s\n' "$RANGE_HEAD"
  fi
fi

# Every verdict passes through here, so a pending merge refusal can never be
# skipped by an early success.
apply_config_block() {
  [ -n "$CONFIG_BLOCK" ] || return 0
  printf "security config changed: needs human review (%s); merge needs the repo owner's gate-config-approved: %s line on the PR\n" \
    "$CONFIG_BLOCK" "$RANGE_HEAD"
  OVERALL="BLOCKED"
}

if [ -z "$BASELINE" ] || [ ! -f "$BASELINE" ]; then
  echo "## security-gate verdict (diff)" >&2
  echo "" >&2
  echo "fail: no baseline JSON found for project '$PROJECT_NAME' under $AUDIT_DIR_REL/ at range base $RANGE_BASE" >&2
  echo "" >&2
  echo "The repo owner runs run-baseline.sh and commits the baseline JSON." >&2
  echo "" >&2
  echo "Diff scan cannot run — baseline required (BLOCKED)." >&2
  print_verdict "❌ fail" "❌ fail" "❌ fail" "BLOCKED"
  exit 1
fi

# --- baseline completeness ------------------------------------------------
# Dedupe trusts the baseline's findings to stand for the whole tree; a
# baseline that says, or by its own engine records shows, that an engine did
# not complete cannot. lib/baseline_state.py is the one schema check (shared
# with red-team mode and process-gate's adapter): profile engine set,
# status/exit pairs, where not_applicable may appear, and `complete`. One
# written before 1.4.2 has no completion fields, keeps its old treatment, and
# the verdict says its completeness is unknown. Anything else BLOCKS, on every
# path that returns a verdict.
BASELINE_STATE=""
_sg_state="$("$PYTHON3_BIN" -I "$SKILL_DIR/scripts/lib/baseline_state.py" "$BASELINE" "${BASELINE##*/}" 2>/dev/null)" \
  && BASELINE_STATE="${_sg_state%%$'\t'*}" && BASELINE_RECEIPT="${_sg_state#*$'\t'}"
case "$BASELINE_STATE" in
  complete|unknown|incomplete:*) ;;
  *) BASELINE_STATE="unreadable"; BASELINE_RECEIPT="❌ unreadable — ${BASELINE##*/}" ;;
esac
builtin unset _sg_state

# Every verdict after this point passes through here, as through
# apply_config_block.
apply_baseline_block() {
  case "$BASELINE_STATE" in
    complete) ;;
    unknown)
      printf 'security-gate: baseline completeness unknown (pre-1.4.2 baseline): %s records no engine completion; deduped as before\n' \
        "${BASELINE##*/}" ;;
    incomplete:*)
      printf 'security-gate: baseline %s is incomplete (%s): its findings do not cover the whole tree, so no diff is MERGEABLE on it. Re-run run-baseline.sh until it completes and commit that baseline.\n' \
        "${BASELINE##*/}" "${BASELINE_STATE#incomplete: }"
      OVERALL="BLOCKED" ;;
    *)
      printf 'security-gate: baseline %s cannot be read, so its completeness is unknown and no diff is MERGEABLE on it\n' "${BASELINE##*/}"
      OVERALL="BLOCKED" ;;
  esac
}

# --- changed files in range -----------------------------------------------
# An empty file list and a FAILED diff are different facts, and the previous
# form could not tell them apart: `2>/dev/null || true` swallowed the error, so
# a wrong repository, an unresolvable range or any git error produced an empty
# changed list and three green rows with MERGEABLE. A secret scan that reports
# clean having scanned nothing is worse than no scan, because it carries assurance.
# Capture the status separately and let a failed diff BLOCK.
CHANGED_ERR="$WORK/changed.err"
CHANGED_LIST="$WORK/changed.list"
# NUL delimiters preserve non-ASCII, quotes, tabs and newlines literally. T
# includes a symlink replaced by a regular source file, not only A/C/M/R.
git -C "$PROJECT_DIR" -c core.quotePath=false diff -z --name-only --diff-filter=ACMRT "$RANGE" >"$CHANGED_LIST" 2>"$CHANGED_ERR"
CHANGED_RC=$?
if [ "$CHANGED_RC" -ne 0 ]; then
  printf 'security-gate: could not resolve the diff for range %s in %s (git exit %s)\n' \
    "$RANGE" "$PROJECT_DIR" "$CHANGED_RC" >&2
  sed 's/^/security-gate: git: /' "$CHANGED_ERR" >&2
  rm -f "$CHANGED_ERR"
  print_verdict "❌ fail" "❌ fail" "❌ fail" "BLOCKED"
  exit 1
fi
rm -f "$CHANGED_ERR"

# `-C` changes the working directory only; it does NOT override an inherited
# GIT_DIR, so the diff above can be routed at a repository that is not
# PROJECT_DIR. Assert the resolution landed where we intended before trusting
# an empty result to mean "nothing changed".
RESOLVED_TOP="$(git -C "$PROJECT_DIR" rev-parse --show-toplevel 2>/dev/null || printf '')"
if [ -z "$RESOLVED_TOP" ] || [ "$(cd "$RESOLVED_TOP" 2>/dev/null && pwd -P)" != "$(cd "$PROJECT_DIR" 2>/dev/null && pwd -P)" ]; then
  printf 'security-gate: diff resolved to %s, expected %s — refusing to report a verdict\n' \
    "${RESOLVED_TOP:-<unresolvable>}" "$PROJECT_DIR" >&2
  print_verdict "❌ fail" "❌ fail" "❌ fail" "BLOCKED"
  exit 1
fi

if [ ! -s "$CHANGED_LIST" ]; then
  # A range can carry secrets even when its net file diff is empty (or contains
  # only deletions). Only an empty commit range may skip the history scan.
  RANGE_COMMITS="$(git -C "$PROJECT_DIR" rev-list --count "$RANGE" 2>/dev/null)"
  if [ "$?" -ne 0 ]; then
    printf 'gitleaks did not complete: could not resolve commit range %s\n' "$RANGE" >&2
    print_verdict "✅ pass" "✅ pass" "❌ fail" "BLOCKED"
    exit 1
  fi
  if [ "$RANGE_COMMITS" -eq 0 ]; then
    OVERALL="MERGEABLE"
    apply_baseline_block
    apply_config_block
    print_verdict "✅ pass" "✅ pass" "✅ pass" "$OVERALL"
    [ "$OVERALL" = MERGEABLE ] || exit 1
    exit 0
  fi
fi

# --- scoped scans ---------------------------------------------------------
SEMGREP_OUT="$WORK/semgrep.jsonl"
OSV_OUT="$WORK/osv.jsonl"
GITLEAKS_OUT="$WORK/gitleaks.jsonl"

# Completion is independent of findings and baseline dedupe. Keep the scanner's
# exit separate from the parser's; a clean-looking report cannot excuse a crash.
SAST_INCOMPLETE=0; DEPS_INCOMPLETE=0; SECRETS_INCOMPLETE=0
scanner_status() {
  local engine="$1" ran="$2" rc="$3" parsed="$4" scanned="$5" reason="$6"
  printf '%s: ran=%s exit=%s parsed=%s scanned=%s\n' "$engine" "$ran" "$rc" "$parsed" "$scanned"
  [ -n "$reason" ] || return 0
  printf '%s did not complete: %s\n' "$engine" "$reason"
  case "$engine" in
    semgrep|shellcheck) SAST_INCOMPLETE=1 ;;
    osv-scanner) DEPS_INCOMPLETE=1 ;;
    gitleaks) SECRETS_INCOMPLETE=1 ;;
  esac
}

# A shell script does not have to carry a suffix. `pre-push`, `commit-msg`,
# `pre-commit` and a CLI entrypoint conventionally carry none, so a suffix-only
# filter drops the highest-value scripts in a repository out of *every* arm at
# once — not in the semgrep scope, not in the ShellCheck scope. Classification
# falls back to the shebang, which is what ShellCheck itself dispatches on.
# `env` is resolved through to the real interpreter, and only the four dialects
# ShellCheck accepts count; a `#!/usr/bin/env bats` or `#!/usr/bin/env python3`
# file is not shell and returns non-zero here.
shebang_is_shell() {
  # Bounded read: only the shebang line can matter, and a changed file may be a
  # large binary.
  head -c 256 "$1" 2>/dev/null | awk 'BEGIN { rc = 1 }
       NR == 1 {
         if ($0 ~ /^#!/) {
           sub(/^#![ \t]*/, "")
           interp = $1
           if (interp ~ /(^|\/)env$/) {
             for (i = 2; i <= NF; i++) { if ($i !~ /^-/) { interp = $i; break } }
           }
           sub(/.*\//, "", interp)
           if (interp ~ /^(sh|bash|dash|ksh)$/) rc = 0
         }
         exit rc
       }
       END { exit rc }' 2>/dev/null
}

# Paths carved out of the ShellCheck stage, as whitespace-separated globs
# matched against the repo-relative path. Empty by default: a project sets this
# in its `security-gate-local/local.config.sh` to mirror whatever its own lint
# gate carves out, so the two agree. It is deliberately not hardcoded — this
# skill is inherited by every registered project and must not name one project's
# directory layout.
SHELLCHECK_EXCLUDE_GLOBS=()
if [ -n "${SECURITY_GATE_SHELLCHECK_EXCLUDE_GLOBS:-}" ]; then
  # Split on whitespace but never pathname-expand. These are patterns to match a
  # repo-relative path against, not paths to resolve against the current
  # directory — and `core-rules/evals/*` resolves against a real directory when
  # the gate runs from the repository root, which silently turned the pattern
  # into a list of literal paths that matched nothing.
  set -f
  # shellcheck disable=SC2206  # word splitting is the point; globbing is off
  SHELLCHECK_EXCLUDE_GLOBS=(${SECURITY_GATE_SHELLCHECK_EXCLUDE_GLOBS})
  set +f
fi

# Decide whether ShellCheck will run before assigning it any Semgrep parse
# errors. A disabled stage cannot supply substitute coverage.
case "${SECURITY_GATE_SHELLCHECK:-}" in
  1|true|on|yes)  SHELLCHECK_ENABLED=true ;;
  0|false|off|no) SHELLCHECK_ENABLED=false ;;
  "")             if [ "$PROFILE" = "shell-tooling" ]; then SHELLCHECK_ENABLED=true; else SHELLCHECK_ENABLED=false; fi ;;
  *)              echo "warn: unrecognized SECURITY_GATE_SHELLCHECK value — treating as unset" >&2
                  if [ "$PROFILE" = "shell-tooling" ]; then SHELLCHECK_ENABLED=true; else SHELLCHECK_ENABLED=false; fi ;;
esac

# Semgrep — scoped to changed files (filter to existing files; skip deletions).
:>"$SEMGREP_OUT"
SCOPE_FILES=()
SCOPE_REL_FILES=()
SHELL_SCOPE_FILES=()
while IFS= read -r -d '' f; do
  [ -z "$f" ] && continue
  [ -f "$PROJECT_DIR/$f" ] || continue
  is_shell=false
  case "$f" in
    *.js|*.jsx|*.ts|*.tsx|*.mjs|*.cjs|*.py|*.go|*.rs|*.java|*.kt|*.rb|*.php) ;;
    # Shell is a first-class language here. Excluding it meant a shell-heavy
    # repository had ~2% of its diff inspected while the row still read `pass`.
    #
    # `.bats` is deliberately NOT in this list. Semgrep's default ignore set skips
    # test directories on a directory scan but not on explicit targets, so a
    # baseline can never hold a finding this mode would then raise out of a test
    # fixture — every run would report the same fixture credentials as new. Test
    # files are covered by the baseline's whole-tree scan instead.
    *.sh|*.bash) is_shell=true ;;
    # `.zsh` gets semgrep only, and that is a real gap rather than coverage:
    # semgrep's registry has no shell ruleset, so only the generic secret and
    # command-injection patterns can fire, and ShellCheck has no zsh dialect to
    # fall back on. A zsh file is listed as scanned and is, in practice, only
    # grepped for secrets.
    *.zsh) ;;
    *) shebang_is_shell "$PROJECT_DIR/$f" || continue; is_shell=true ;;
  esac
  SCOPE_FILES+=("$PROJECT_DIR/$f")
  SCOPE_REL_FILES+=("$f")
  # ShellCheck refuses anything that is not sh/bash/dash/ksh and reports the
  # refusal as a high-severity finding, so it gets its own narrower list.
  #
  # The carve-out is load-bearing rather than cosmetic: the baseline engine
  # never runs ShellCheck (scripts/lib/semgrep.sh), so a shell finding has no
  # baseline entry to be deduped against and every one is permanently "new". A
  # project therefore scopes this stage to exactly the tree its own lint gate
  # owns; a file the lint gate is not allowed to clean must not be able to block
  # a push here.
  [ "$is_shell" = true ] || continue
  shell_excluded=false
  for glob in ${SHELLCHECK_EXCLUDE_GLOBS[@]+"${SHELLCHECK_EXCLUDE_GLOBS[@]}"}; do
    # shellcheck disable=SC2254  # the config value is a glob pattern by design
    case "$f" in $glob) shell_excluded=true; break ;; esac
  done
  [ "$shell_excluded" = true ] || SHELL_SCOPE_FILES+=("$PROJECT_DIR/$f")
done < "$CHANGED_LIST"

# ShellCheck starts here, before semgrep, so the two engines overlap. It runs
# once per file, at most SC_PARALLEL at a time, each writing its own JSON and
# exit status. ShellCheck analyses every file on its own (a sourced file is
# followed for that file only), so the per-file lists joined in argument order
# are what one invocation over all files prints; the stage below joins them and
# keeps the single-invocation verdict rules. The wall time is the largest file,
# not the sum (attachment.sh alone is ~7 s).
SC_PID=""
GL_PID=""
SC_PARALLEL=4
if [ "$SHELLCHECK_ENABLED" = true ] && [ "${#SHELL_SCOPE_FILES[@]}" -gt 0 ] && [ -n "$SHELLCHECK_BIN" ]; then
  (
    sc_index=0
    sc_pids=()
    for f in "${SHELL_SCOPE_FILES[@]}"; do
      if [ "${#sc_pids[@]}" -ge "$SC_PARALLEL" ]; then
        wait "${sc_pids[0]}"
        sc_pids=(${sc_pids[@]+"${sc_pids[@]:1}"})
      fi
      (
        "$SHELLCHECK_BIN" --severity=warning --format=json "$f" >"$WORK/shellcheck.raw.$sc_index.json" 2>/dev/null
        printf '%s\n' "$?" >"$WORK/shellcheck.rc.$sc_index"
      ) &
      sc_pids+=("$!")
      sc_index=$((sc_index + 1))
    done
    wait
  ) &
  SC_PID=$!
fi
# Gitleaks writes only to $WORK/gitleaks.raw.json and reads the immutable base
# config + git dir, so overlap it with semgrep whenever SAST files will run.
if [ "${#SCOPE_FILES[@]}" -gt 0 ] && [ -n "$SEMGREP_BIN" ] && [ -n "$GITLEAKS_BIN" ]; then
  (
    "$GITLEAKS_BIN" detect \
      --source "$GL_SOURCE" \
      --config "$GL_CONFIG_FILE" \
      --gitleaks-ignore-path "$GL_IGNORE_DIR" \
      --log-opts="$RANGE" \
      --report-format json \
      --report-path "$WORK/gitleaks.raw.json" \
      --redact \
      --no-banner \
      >/dev/null 2>&1
    printf '%s\n' "$?" >"$WORK/gitleaks.rc"
  ) &
  GL_PID=$!
fi
if [ -n "$SC_PID" ] || [ -n "$GL_PID" ]; then
  trap '[ -z "$SC_PID" ] || kill "$SC_PID" 2>/dev/null; [ -z "$GL_PID" ] || kill "$GL_PID" 2>/dev/null; rm -rf "$WORK"' EXIT
fi

RAN=0; RC=not-run; PARSED=0; SCANNED=0; REASON=""
if [ "${#SCOPE_FILES[@]}" -gt 0 ]; then
  [ -z "$SEMGREP_BIN" ] || RAN=1
  # One profile map owns both rule selection and required language coverage.
  # Shell has no registry SAST pack; its coverage is verified by ShellCheck.
  WEB_EXTENSIONS=".js .jsx .ts .tsx .mjs .cjs"
  SOURCE_EXTENSIONS="$WEB_EXTENSIONS .py .go .rs .java .kt .rb .php"
  case "$PROFILE" in
    web-next)      CONFIGS=(--config=p/owasp-top-ten --config=p/javascript --config=p/typescript --config=p/nextjs --config=p/react); COVERED_EXTENSIONS="$WEB_EXTENSIONS" ;;
    web-static)    CONFIGS=(--config=p/owasp-top-ten --config=p/javascript --config=p/typescript); COVERED_EXTENSIONS="$WEB_EXTENSIONS" ;;
    shell-tooling) CONFIGS=(--config=p/owasp-top-ten --config=p/command-injection --config=p/secrets); COVERED_EXTENSIONS="$SOURCE_EXTENSIONS" ;;
    *)             CONFIGS=(--config=p/owasp-top-ten); COVERED_EXTENSIONS="$SOURCE_EXTENSIONS" ;;
  esac
  # Same exclusions the baseline engine applies (scripts/lib/semgrep.sh), so a
  # diff finding is comparable to a baseline finding rather than an artefact of
  # the two modes disagreeing about scope.
  EXCLUDES=(--exclude=node_modules --exclude=.next --exclude=dist --exclude=build --exclude=.turbo --exclude=test-results --exclude=coverage --exclude=audits --exclude=playwright-report)
  RAW="$WORK/semgrep.raw.json"
  BASE_TREE="$WORK/base-tree"
  BASE_RAW="$WORK/semgrep.base.raw.json"
  BASE_SCOPE_FILE="$WORK/semgrep.base-scope"
  : > "$BASE_SCOPE_FILE"
  BASE_STATE="empty"
  BASE_RC="not-run"
  SG_BASE_PID=""
  if [ "$RAN" -eq 1 ]; then
    # Stage regular blobs (100644/100755) from RANGE_BASE so pre-existing findings
    # and parser gaps on touched files can be compared without following symlinks.
    mkdir -p "$BASE_TREE" || BASE_STATE="unavailable"
    BASE_TARGETS=()
    if [ "$BASE_STATE" != unavailable ] \
       && git -C "$PROJECT_DIR" --literal-pathspecs ls-tree -z "$RANGE_BASE" -- "${SCOPE_REL_FILES[@]}" >"$WORK/semgrep.base.ls" 2>/dev/null; then
      while IFS= builtin read -r -d '' _sg_entry; do
        [ -n "$_sg_entry" ] || continue
        _sg_meta="${_sg_entry%%$'\t'*}"
        _sg_rel="${_sg_entry#*$'\t'}"
        if [ "$_sg_meta" = "$_sg_entry" ] || [ -z "$_sg_rel" ]; then
          BASE_STATE="unavailable"; break
        fi
        case "/$_sg_rel/" in
          //|*/../*|*/./*|*//*) BASE_STATE="unavailable"; break ;;
        esac
        case "$_sg_meta" in
          '100644 blob '*|'100755 blob '*) ;;
          *) continue ;;
        esac
        if ! git -C "$PROJECT_DIR" cat-file -e "$RANGE_BASE:$_sg_rel" 2>/dev/null; then
          BASE_STATE="unavailable"; break
        fi
        case "$_sg_rel" in
          */*)
            if ! mkdir -p "$BASE_TREE/${_sg_rel%/*}"; then
              BASE_STATE="unavailable"; break
            fi ;;
        esac
        if [ -e "$BASE_TREE/$_sg_rel" ] || [ -L "$BASE_TREE/$_sg_rel" ]; then
          BASE_STATE="unavailable"; break
        fi
        if ! git -C "$PROJECT_DIR" show "$RANGE_BASE:$_sg_rel" >"$BASE_TREE/$_sg_rel" 2>/dev/null; then
          BASE_STATE="unavailable"; break
        fi
        printf '%s\0' "$_sg_rel" >> "$BASE_SCOPE_FILE"
        case "$_sg_rel" in
          -*) BASE_TARGETS+=("./$_sg_rel") ;;
          *)  BASE_TARGETS+=("$_sg_rel") ;;
        esac
      done < "$WORK/semgrep.base.ls"
      builtin unset _sg_entry _sg_meta _sg_rel
    else
      BASE_STATE="unavailable"
    fi
    if [ "$BASE_STATE" != unavailable ] && [ "${#BASE_TARGETS[@]}" -gt 0 ]; then
      BASE_STATE="scanned"
      (
        builtin cd "$BASE_TREE" || exit 2
        "$SEMGREP_BIN" scan --json --metrics=off --quiet --timeout "$SEMGREP_RULE_TIMEOUT" \
          "${CONFIGS[@]}" "${EXCLUDES[@]}" "${BASE_TARGETS[@]}" >"$BASE_RAW" 2>/dev/null
        printf '%s\n' "$?" >"$WORK/semgrep.base.rc"
      ) &
      SG_BASE_PID=$!
      trap '[ -z "$SC_PID" ] || kill "$SC_PID" 2>/dev/null; [ -z "$GL_PID" ] || kill "$GL_PID" 2>/dev/null; [ -z "$SG_BASE_PID" ] || kill "$SG_BASE_PID" 2>/dev/null; rm -rf "$WORK"' EXIT
    fi
  fi
  # Without --error, semgrep scan returns 0 even with findings (see
  # lib/semgrep.sh). Exit 1 is findings only WITH --error, not in this mode.
  "$SEMGREP_BIN" scan --json --metrics=off --quiet --timeout "$SEMGREP_RULE_TIMEOUT" "${CONFIGS[@]}" "${EXCLUDES[@]}" "${SCOPE_FILES[@]}" >"$RAW" 2>/dev/null
  RC=$?
  if [ -n "$SG_BASE_PID" ]; then
    wait "$SG_BASE_PID"
    SG_BASE_PID=""
    BASE_RC=missing
    [ ! -f "$WORK/semgrep.base.rc" ] || IFS= read -r BASE_RC < "$WORK/semgrep.base.rc" || BASE_RC=missing
  fi
  [ "$RC" -eq 0 ] || REASON="scanner exit $RC"
  [ "$RAN" -eq 1 ] || REASON="binary not installed"
  # Every gate-owned parser runs isolated (-I: no cwd, no PYTHON* env) and
  # proves it reached its end by creating SG_PARSE_DONE; rc 0 alone is not
  # completion.
  # Only shell files eligible for ShellCheck can transfer parse coverage to it.
  # Keep this exact scope: excluded shell paths and zsh receive no exception,
  # nor does a shell shebang on any other basename holding a '.' (evil.cgi,
  # .foo, ..ts): semgrep picks the language by suffix, so that error is a real
  # gap. lib/semgrep.sh applies the same rule to a baseline.
  : > "$WORK/semgrep.shell-scope"
  if [ "$SHELLCHECK_ENABLED" = true ]; then
    for f in ${SHELL_SCOPE_FILES[@]+"${SHELL_SCOPE_FILES[@]}"}; do
      case "${f##*/}" in
        *.sh|*.bash) ;;
        *.*) continue ;;
      esac
      printf '%s\0' "$f" >> "$WORK/semgrep.shell-scope"
    done
  fi
  SG_SHELL_SCOPE="$WORK/semgrep.shell-scope" SG_PARSE_NOTICE="$WORK/semgrep.parse-notice" \
    SG_BASE_STATE="$BASE_STATE" SG_BASE_RC="$BASE_RC" SG_BASE_RAW="$BASE_RAW" \
    SG_BASE_TREE="$BASE_TREE" SG_BASE_SCOPE="$BASE_SCOPE_FILE" \
    SG_GIT_BIN="$GIT_BIN" SG_RANGE_BASE="$RANGE_BASE" SG_RANGE_HEAD="$RANGE_HEAD" \
    SG_PARSE_DONE="$WORK/semgrep.done" "$PYTHON3_BIN" -I - "$RAW" "$PROJECT_DIR" "$WORK/semgrep.scanned" "$COVERED_EXTENSIONS" "$WORK/semgrep.reason" "${SCOPE_FILES[@]}" >"$SEMGREP_OUT" 2>/dev/null <<'PY'
from collections import Counter
import json, os, re, subprocess, sys
raw, root = sys.argv[1], os.path.abspath(sys.argv[2])
sev_map = {"ERROR": "high", "WARNING": "medium", "INFO": "low"}
try:
    with open(raw) as fh: data = json.load(fh)
except (OSError, ValueError):
    sys.exit(2)
if not isinstance(data, dict) or not isinstance(data.get("results"), list): sys.exit(2)
if not all(isinstance(r, dict) for r in data["results"]): sys.exit(2)
if not isinstance(data.get("errors", []), list): sys.exit(2)
paths = data.get("paths", {})
if not isinstance(paths, dict) or not isinstance(paths.get("scanned"), list): sys.exit(2)
if not all(isinstance(path, str) for path in paths["scanned"]): sys.exit(2)
with open(sys.argv[3], "w") as fh:
    fh.write(str(len(paths["scanned"])) + "\n")
# The profile map above supplies coverage; do not duplicate or narrow it here.
covered = set(sys.argv[4].split())
scanned = {os.path.abspath(os.path.join(root, path)) for path in paths["scanned"]}
missing = [os.path.relpath(path, root) for path in sys.argv[6:]
           if path.endswith(tuple(covered)) and os.path.abspath(path) not in scanned]
targets = {os.path.abspath(path) for path in sys.argv[6:]}
parse_types = {"Syntax error", "PartialParsing", "Lexical error"}
HUNK_RE = re.compile(rb"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@")

def is_line_int(val):
    return isinstance(val, int) and not isinstance(val, bool) and val >= 1

raw_cache = {}

def read_raw_lines(file_path):
    if file_path not in raw_cache:
        try:
            with open(file_path, "rb") as fh:
                raw_lines = fh.readlines()  # Git counts LF only. Preserve exact bytes.
        except OSError:
            raw_cache[file_path] = None
        else:
            starts = []
            off = 0
            for ln in raw_lines:
                starts.append(off)
                off += len(ln)
            raw_cache[file_path] = (raw_lines, starts)
    return raw_cache[file_path]

def regular_file_under(root_dir, rel):
    cur = root_dir
    for part in rel.split(os.sep):
        cur = os.path.join(cur, part)
        if os.path.islink(cur):
            return None
    return cur if os.path.isfile(cur) else None

def resolve_rel_in(root_dir, raw_path, allowed_rels):
    if not isinstance(raw_path, str) or not raw_path or "\0" in raw_path:
        return None
    rel = os.path.relpath(os.path.abspath(os.path.join(root_dir, raw_path)), root_dir)
    return rel if rel in allowed_rels else None

def finding_span_key(root_dir, result, allowed_rels):
    check_id = result.get("check_id")
    if not isinstance(check_id, str) or not check_id:
        return None, None, None, False
    rel = resolve_rel_in(root_dir, result.get("path"), allowed_rels)
    if rel is None:
        return None, None, None, False
    start_obj = result.get("start")
    start_ln = start_obj.get("line") if isinstance(start_obj, dict) else None
    if not is_line_int(start_ln):
        return None, None, None, False
    end_obj = result.get("end")
    if end_obj is None:
        end_ln = start_ln
    elif isinstance(end_obj, dict):
        end_ln = start_ln if "line" not in end_obj else end_obj.get("line")
        if not is_line_int(end_ln) or end_ln < start_ln:
            return None, None, None, False
    else:
        return None, None, None, False
    full = regular_file_under(root_dir, rel)
    if full is None:
        return None, None, None, False
    info = read_raw_lines(full)
    if info is None or end_ln > len(info[0]):
        return None, None, None, False
    norm = b" ".join(b"".join(info[0][start_ln - 1:end_ln]).split())
    if not norm:
        return None, start_ln, end_ln, True
    return (check_id, rel, norm, end_ln - start_ln), start_ln, end_ln, True

def canonical_span(span, lines, starts):
    # Line-relative bounds survive insertions before the gap. Never clamp a
    # malformed location to the file or interpret an absent span as zero bytes.
    s, e = span.get("start"), span.get("end")
    if not isinstance(s, dict) or not isinstance(e, dict):
        return None
    first, last = s.get("line"), e.get("line")
    if not (is_line_int(first) and is_line_int(last) and first <= last <= len(lines)):
        return None
    left, right = s.get("col"), e.get("col")
    offsets = s.get("offset"), e.get("offset")
    if any(v is not None and (type(v) is not int or v < -1) for v in offsets):
        return None
    # pysemgrep sometimes supplies two dummy zero offsets alongside real
    # columns. Otherwise any supplied offsets must agree with the location.
    if offsets not in ((None, None), (-1, -1), (0, 0)):
        if any(v is None or v < 0 for v in offsets):
            return None
        cols = offsets[0] - starts[first - 1] + 1, offsets[1] - starts[last - 1] + 1
        if left is None and right is None:
            left, right = cols
        elif (left, right) != cols:
            return None
    if left is None and right is None:
        # Line-only evidence covers the complete line range.
        if offsets == (0, 0):
            return None
    elif (not is_line_int(left) or not is_line_int(right)
          or left > len(lines[first - 1].rstrip(b"\r\n")) + 1
          or right > len(lines[last - 1].rstrip(b"\r\n")) + 1
          or (first == last and right <= left)):
        return None
    return first, last, left, right

def scoped_parse_error(root_dir, error, allowed_rels, scanned_abs):
    if not isinstance(error, dict):
        return None
    kind = error.get("type")
    groups = []
    if isinstance(kind, list):
        if len(kind) != 2 or kind[0] != "PartialParsing" or not isinstance(kind[1], list):
            return None
        if not all(isinstance(span, dict) and "path" in span for span in kind[1]):
            return None
        groups.append(kind[1])
        kind = kind[0]
    elif isinstance(kind, str):
        kind = " ".join(kind.split())
        if kind not in parse_types:
            return None
    else:
        return None
    if error.get("spans") is not None:
        groups.append(error["spans"])
    if not groups:
        return None
    paths = [] if error.get("path") in (None, "") else [error["path"]]
    for group in groups:
        if not isinstance(group, list) or not group:
            return None
        for span in group:
            if not isinstance(span, dict):
                return None
            paths.extend(span[k] for k in ("path", "file") if k in span)
    rels = {resolve_rel_in(root_dir, path, allowed_rels) for path in paths}
    if len(rels) != 1 or None in rels:
        return None
    rel = rels.pop()
    full = regular_file_under(root_dir, rel)
    if full is None or full not in scanned_abs:
        return None
    info = read_raw_lines(full)
    if info is None:
        return None
    # type[1] and spans are two encodings of the same diagnostic. Their
    # order can differ, but their locations and multiplicities must agree.
    gaps = None
    for group in groups:
        locations = Counter(canonical_span(span, *info) for span in group)
        if None in locations or (gaps is not None and gaps != locations):
            return None
        gaps = locations
    return rel, kind, gaps

def parse_diff_hunks(diff_bytes):
    if not diff_bytes:
        return None
    saw_diff_header = False
    file_headers = []
    in_header = True
    rem_old = 0
    rem_new = 0
    hunks = []
    diff_lines = diff_bytes.splitlines()
    for raw_line in diff_lines:
        if not in_header and (rem_old > 0 or rem_new > 0):
            if raw_line.startswith(b"-") and rem_old > 0:
                rem_old -= 1
                continue
            if raw_line.startswith(b"+") and rem_new > 0:
                rem_new -= 1
                continue
            if raw_line.startswith(b"\\"):
                continue
            return None
        if not in_header and raw_line.startswith(b"\\"):
            continue
        if in_header:
            if raw_line.startswith(b"diff --git "):
                if saw_diff_header:
                    return None
                saw_diff_header = True
                continue
            if raw_line.startswith(b"Binary files ") or raw_line == b"GIT binary patch":
                return None
            if raw_line.startswith(b"--- ") or raw_line.startswith(b"+++ "):
                file_headers.append(raw_line[:4])
                continue
        m = HUNK_RE.match(raw_line)
        if m:
            if not saw_diff_header or file_headers != [b"--- ", b"+++ "]:
                return None
            in_header = False
            os_ = int(m.group(1))
            oc = 1 if m.group(2) is None else int(m.group(2))
            ns = int(m.group(3))
            nc = 1 if m.group(4) is None else int(m.group(4))
            if hunks:
                prev_ns, prev_nc = hunks[-1][2], hunks[-1][3]
                prev_end = prev_ns + prev_nc if prev_nc > 0 else prev_ns
                if ns < prev_end:
                    return None
            hunks.append((os_, oc, ns, nc))
            rem_old = oc
            rem_new = nc
            continue
        if in_header:
            if raw_line.startswith((b"index ", b"old mode ", b"new mode ", b"new file mode ", b"deleted file mode ")):
                continue
            return None
        return None
    if rem_old != 0 or rem_new != 0 or not saw_diff_header:
        return None
    if not hunks and diff_lines[1:] not in (
        [b"old mode 100644", b"new mode 100755"],
        [b"old mode 100755", b"new mode 100644"],
    ):
        return None
    return hunks

def unchanged_runs(hunks, base_lines, head_lines):
    # A successful diff can still be truncated. Verify every unchanged run,
    # including the tail (the entire file for a mode-only diff), byte for byte.
    runs = []
    old = new = 0
    for os_, oc, ns, nc in hunks:
        # A zero-count range names the line BEFORE the insertion/deletion.
        left = os_ - 1 if oc else os_
        right = ns - 1 if nc else ns
        if (not (oc or nc) or left < old or right < new
                or left + oc > len(base_lines) or right + nc > len(head_lines)
                or base_lines[old:left] != head_lines[new:right]):
            return None
        if right > new:
            runs.append((new + 1, right, old - new))
        old, new = left + oc, right + nc
    if base_lines[old:] != head_lines[new:]:
        return None
    if new < len(head_lines):
        runs.append((new + 1, len(head_lines), old - new))
    return runs

git_bin = os.environ.get("SG_GIT_BIN", "")
range_base_sha = os.environ.get("SG_RANGE_BASE", "")
range_head_sha = os.environ.get("SG_RANGE_HEAD", "")

run_cache = {}

def file_runs(rel):
    if not git_bin or not range_base_sha or not range_head_sha:
        return None
    try:
        proc = subprocess.run(
            [git_bin, "-C", root, "--literal-pathspecs", "diff", "-U0",
             "--no-ext-diff", "--no-textconv", "--no-color", "--no-renames",
             f"{range_base_sha}..{range_head_sha}", "--", rel],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            check=False,
        )
    except OSError:
        return None
    hunks = parse_diff_hunks(proc.stdout) if proc.returncode == 0 else None
    if hunks is None:
        return None
    base_path = regular_file_under(base_root, rel)
    head_path = regular_file_under(root, rel)
    if not base_path or not head_path:
        return None
    base = read_raw_lines(base_path)
    head = read_raw_lines(head_path)
    if base is None or head is None:
        return None
    return unchanged_runs(hunks, base[0], head[0])

def map_head_to_base(rel, start, end):
    if rel not in run_cache:
        run_cache[rel] = file_runs(rel)
    for first, last, delta in run_cache[rel] or ():
        if first <= start <= end <= last:
            return start + delta
    return None

# Compare touched files against their RANGE_BASE regular blobs. Any failure in
# staging or parsing the base scan fails closed: nothing is suppressed.
base_state = os.environ.get("SG_BASE_STATE", "unavailable")
base_unavailable = False
base_rel_set = set()
base_line_counts = Counter()
base_errors = Counter()
base_gaps = Counter()
if base_state == "scanned":
    base_root = os.path.abspath(os.environ.get("SG_BASE_TREE", ""))
    try:
        with open(os.environ["SG_BASE_SCOPE"], "rb") as fh:
            base_rel_set = {os.fsdecode(p) for p in fh.read().split(b"\0") if p}
    except OSError:
        base_unavailable = True
    if not base_rel_set or os.environ.get("SG_BASE_RC") != "0":
        base_unavailable = True
    base_data = None
    if not base_unavailable:
        try:
            with open(os.environ["SG_BASE_RAW"]) as fh:
                base_data = json.load(fh)
        except (OSError, ValueError):
            base_unavailable = True
    if not base_unavailable:
        base_paths = base_data.get("paths", {}) if isinstance(base_data, dict) else None
        if (not isinstance(base_data, dict)
                or not isinstance(base_data.get("results"), list)
                or not all(isinstance(r, dict) for r in base_data["results"])
                or not isinstance(base_data.get("errors", []), list)
                or not all(isinstance(e, dict) for e in base_data.get("errors", []))
                or not isinstance(base_paths, dict)
                or not isinstance(base_paths.get("scanned"), list)
                or not all(isinstance(p, str) for p in base_paths["scanned"])):
            base_unavailable = True
        else:
            base_scanned = {os.path.abspath(os.path.join(base_root, p)) for p in base_paths["scanned"]}
            if any(rel.endswith(tuple(covered)) and os.path.abspath(os.path.join(base_root, rel)) not in base_scanned
                   for rel in base_rel_set):
                base_unavailable = True
            if not base_unavailable:
                for err in base_data.get("errors", []):
                    parsed = scoped_parse_error(base_root, err, base_rel_set, base_scanned)
                    if parsed is None:
                        base_unavailable = True
                        break
                    rel, kind, gaps = parsed
                    base_errors[rel, kind] += 1
                    for gap, count in gaps.items():
                        base_gaps[rel, kind, gap] += count
            if not base_unavailable:
                for r in base_data["results"]:
                    key, start_ln, _, ok = finding_span_key(base_root, r, base_rel_set)
                    if not ok:
                        base_unavailable = True
                        break
                    if key is not None:
                        base_line_counts[(key, start_ln)] += 1
    if base_unavailable:
        base_line_counts.clear()
        base_errors.clear()
        base_gaps.clear()
elif base_state != "empty":
    base_unavailable = True

# Keep scanning these targets: partial results may still yield findings. Only
# waive the known parser diagnostic, not a missing scan receipt or other error.
# dist/ and build/ must be actual directory components of a JS/CSS asset path.
def is_bundle(relpath):
    return (relpath.endswith((".min.js", ".min.mjs", ".min.cjs", ".umd.js", ".bundle.js", ".min.css"))
            or (relpath.endswith((".js", ".mjs", ".cjs", ".css"))
                and {"dist", "build"}.intersection(relpath.split(os.sep)[:-1])))

bundle_paths = {}
for target in targets & scanned:
    rel = os.path.relpath(target, root)
    if is_bundle(rel):
        for spelling in (target, rel, "./" + rel):
            bundle_paths[spelling] = target

suppressed_findings = 0
emitted = 0
for r in data["results"]:
    audit_eligible = False
    if base_state == "scanned" and not base_unavailable:
        key, start_ln, end_ln, _ = finding_span_key(root, r, base_rel_set)
        if key is not None:
            mapped = map_head_to_base(key[1], start_ln, end_ln)
            if mapped is not None and base_line_counts[(key, mapped)] > 0:
                base_line_counts[(key, mapped)] -= 1
                suppressed_findings += 1
                continue
            # A scan of this file outranks any older audit, including after
            # consuming all matching occurrences. An audit uses fixed lines.
            audit_eligible = (mapped == start_ln and
                              os.path.join(base_root, key[1]) not in base_scanned)
    emitted += 1
    sev = sev_map.get((r.get("extra", {}).get("severity") or "").upper(), "low")
    path = r.get("path") or ""
    if path.startswith(root + os.sep): path = path[len(root) + 1:]
    print(json.dumps({
        "id": f"semgrep-diff-{emitted:04d}",
        "audit_eligible": audit_eligible,
        "tool": "semgrep",
        "rule": r.get("check_id", "unknown"),
        "severity": sev,
        "file": path,
        "line": (r.get("start") or {}).get("line", 0),
        "message": (r.get("extra", {}).get("message") or "").splitlines()[0][:280],
    }, ensure_ascii=False))
reasons = []
with open(os.environ["SG_SHELL_SCOPE"], "rb") as fh:
    shell_scope = {os.path.abspath(os.fsdecode(path))
                   for path in fh.read().split(b'\0') if path}
shell_parse_errors = 0
bundle_parse_paths = set()
base_parse_paths = set()
unmatched_parse_paths = set()
types = set()
def error_in_shell_scope(err_path, raw_kind):
    if not shell_scope:
        return False
    if isinstance(raw_kind, list):
        if (len(raw_kind) != 2 or raw_kind[0] != "PartialParsing"
                or not isinstance(raw_kind[1], list)):
            return False
        spans = raw_kind[1]
        if spans:
            if isinstance(err_path, str) and err_path:
                if os.path.abspath(os.path.join(root, err_path)) not in shell_scope:
                    return False
            elif err_path is not None and err_path != "":
                return False
            return all(
                isinstance(span, dict) and isinstance(span.get("path"), str) and span["path"]
                and os.path.abspath(os.path.join(root, span["path"])) in shell_scope
                for span in spans
            )
        return (isinstance(err_path, str) and bool(err_path)
                and os.path.abspath(os.path.join(root, err_path)) in shell_scope)
    return (isinstance(err_path, str) and bool(err_path)
            and os.path.abspath(os.path.join(root, err_path)) in shell_scope)

def matches_base_error(rel, kind, gaps):
    # Consume each diagnostic and span at most once. Per-kind limits also
    # bound the file total. One byte-identical run must cover the entire gap.
    if base_errors[rel, kind] <= 0:
        return False
    base_errors[rel, kind] -= 1
    for (first, last, left, right), count in gaps.items():
        mapped = map_head_to_base(rel, first, last)
        if mapped is None:
            return False
        key = rel, kind, (mapped, mapped + last - first, left, right)
        if base_gaps[key] < count:
            return False
        base_gaps[key] -= count
    return True

for error in data.get("errors", []):
    raw_kind = error.get("type") if isinstance(error, dict) else None
    path = error.get("path") if isinstance(error, dict) else None
    # Semgrep can encode PartialParsing as a string or [tag, spans]. Do not
    # infer it from the message or waive an error with inconsistent scope.
    bundle = bundle_paths.get(path) if isinstance(path, str) else None
    if bundle and (raw_kind == "PartialParsing" or (
        isinstance(raw_kind, list) and len(raw_kind) == 2
        and raw_kind[0] == "PartialParsing" and isinstance(raw_kind[1], list)
        and all(isinstance(span, dict) and isinstance(span.get("path"), str)
                and bundle_paths.get(span["path"]) == bundle for span in raw_kind[1])
    )):
        bundle_parse_paths.add(bundle)
        continue
    kind = raw_kind[0] if isinstance(raw_kind, list) and raw_kind else raw_kind
    kind = " ".join(kind.split()) if isinstance(kind, str) else "unknown"
    if kind in parse_types and error_in_shell_scope(path, raw_kind):
        shell_parse_errors += 1
        continue
    if base_errors:
        parsed = scoped_parse_error(root, error, base_rel_set, scanned)
        if parsed is not None:
            if matches_base_error(*parsed):
                base_parse_paths.add(parsed[0])
                continue
            unmatched_parse_paths.add(parsed[0])
    types.add(kind[:64] or "unknown")
notices = []
if base_unavailable:
    notices.append("semgrep: base comparison unavailable; pre-existing findings not filtered\n")
if suppressed_findings:
    notices.append(f"semgrep: {suppressed_findings} finding(s) also present at base, not counted\n")
base_parse_paths -= unmatched_parse_paths
if base_parse_paths:
    notices.append(f"semgrep: parse error also present at base (pre-existing parser gap): {len(base_parse_paths)} target(s)\n")
if shell_parse_errors:
    notices.append(f"semgrep: {shell_parse_errors} shell parse errors not counted (shellcheck is the shell SAST)\n")
if bundle_parse_paths:
    notices.append(f"semgrep: PartialParsing skipped (minified/generated bundle): {len(bundle_parse_paths)} target(s)\n")
if notices:
    with open(os.environ["SG_PARSE_NOTICE"], "w") as fh:
        fh.writelines(notices)
if types:
    reasons.append("JSON errors non-empty (" + ", ".join(sorted(types)) + ")")
for path in missing:
    reasons.append("target not scanned: " + json.dumps(path, ensure_ascii=False))
open(__import__("os").environ["SG_PARSE_DONE"], "w").close()
if reasons:
    with open(sys.argv[5], "w") as fh: fh.write("partial scan: " + "; ".join(reasons) + "\n")
    sys.exit(3)
PY
  PARSE_RC=$?
  if [ -f "$WORK/semgrep.done" ] && [ -f "$WORK/semgrep.parse-notice" ]; then
    while IFS= read -r line; do printf '%s\n' "$line"; done < "$WORK/semgrep.parse-notice"
  fi
  [ -f "$WORK/semgrep.done" ] || PARSE_RC=2
  case "$PARSE_RC" in
    0) PARSED=1 ;;
    3) PARSED=1; read -r PARSE_REASON < "$WORK/semgrep.reason"
       REASON="${REASON:+$REASON; }$PARSE_REASON" ;;
    *) [ -n "$REASON" ] || REASON="missing or malformed JSON" ;;
  esac
  [ "$PARSED" -eq 0 ] || read -r SCANNED < "$WORK/semgrep.scanned"
fi
scanner_status semgrep "$RAN" "$RC" "$PARSED" "$SCANNED" "$REASON"

# ShellCheck — the actual SAST for shell. Semgrep's registry has no bash ruleset
# (`p/bash` 404s) and a canary proves it detects neither `eval "$x"` nor a
# hardcoded AWS secret in a .sh file, so scoping shell in without this engine
# would put shell files in `paths.scanned` and still see nothing. Findings join
# the semgrep stream because they populate the same SAST row.
#
# The stage is opt-in per project rather than fleet-wide, and the default tracks
# the profile only as a convenience. It cannot simply be on everywhere: the
# baseline engine does not run ShellCheck, so on a tree whose shell has never
# been linted every finding is permanently new and unbaselineable, and turning
# this on would block every push over pre-existing debt. `SECURITY_GATE_SHELLCHECK=1`
# in a project's `security-gate-local/local.config.sh` is the opt-in; `=0` is the
# opt-out for a `shell-tooling` project that is not ready yet.
RAN=0; RC=not-run; PARSED=0; SCANNED=0; REASON=""
if [ "$SHELLCHECK_ENABLED" = true ] && [ "${#SHELL_SCOPE_FILES[@]}" -gt 0 ]; then
  [ -z "$SHELLCHECK_BIN" ] || RAN=1
  # ShellCheck's documented return values: 0 clean, 1 issues, 2+ incomplete.
  # Per file (started above): any status other than 0 or 1, or a missing one,
  # is the stage's status; otherwise 1 when any file had issues. No binary is
  # the 127 a direct call would have returned.
  SC_RAWS=()
  if [ "$RAN" -eq 1 ]; then
    [ -z "$SC_PID" ] || wait "$SC_PID"
    SC_PID=""
    RC=0
    sc_index=0
    while [ "$sc_index" -lt "${#SHELL_SCOPE_FILES[@]}" ]; do
      SC_RAWS+=("$WORK/shellcheck.raw.$sc_index.json")
      sc_rc=missing
      [ ! -f "$WORK/shellcheck.rc.$sc_index" ] || IFS= read -r sc_rc < "$WORK/shellcheck.rc.$sc_index" || sc_rc=missing
      case "$sc_rc" in
        0) ;;
        1) [ "$RC" != 0 ] || RC=1 ;;
        *) case "$RC" in 0|1) RC="$sc_rc" ;; esac ;;
      esac
      sc_index=$((sc_index + 1))
    done
  else
    RC=127
  fi
  case "$RC" in 0|1) ;; *) REASON="scanner exit $RC" ;; esac
  [ "$RAN" -eq 1 ] || REASON="binary not installed"
  SG_PARSE_DONE="$WORK/shellcheck.done" "$PYTHON3_BIN" -I - "$PROJECT_DIR" ${SC_RAWS[@]+"${SC_RAWS[@]}"} >>"$SEMGREP_OUT" 2>/dev/null <<'SCPY'
import json, sys, os
root = os.path.abspath(sys.argv[1])
sev_map = {"error": "high", "warning": "medium", "info": "low", "style": "low"}
if len(sys.argv) < 3: sys.exit(2)
data = []
for raw in sys.argv[2:]:
    try:
        with open(raw) as fh: part = json.load(fh)
    except (OSError, ValueError):
        sys.exit(2)
    if not isinstance(part, list) or not all(isinstance(r, dict) for r in part): sys.exit(2)
    data.extend(part)
for i, r in enumerate(data, 1):
    path = r.get("file") or ""
    if path.startswith(root + os.sep): path = path[len(root) + 1:]
    print(json.dumps({
        "id": f"shellcheck-diff-{i:04d}",
        "tool": "shellcheck",
        "rule": f"SC{r.get('code', 0)}",
        "severity": sev_map.get((r.get("level") or "").lower(), "low"),
        "file": path,
        "line": r.get("line", 0),
        "message": (r.get("message") or "")[:280],
    }, ensure_ascii=False))
open(__import__("os").environ["SG_PARSE_DONE"], "w").close()
SCPY
  if [ "$?" -eq 0 ] && [ -f "$WORK/shellcheck.done" ]; then
    PARSED=1
    [ -n "$REASON" ] || SCANNED="${#SHELL_SCOPE_FILES[@]}"
  else
    [ -n "$REASON" ] || REASON="missing or malformed JSON"
  fi
fi
scanner_status shellcheck "$RAN" "$RC" "$PARSED" "$SCANNED" "$REASON"

# OSV — only if a manifest changed (deps changed).
:>"$OSV_OUT"
DEPS_CHANGED=0
MANIFEST_LIST="$WORK/manifests.list"
: > "$MANIFEST_LIST"
while IFS= read -r -d '' f; do
  case "$f" in
    *pnpm-lock.yaml|*package-lock.json|*npm-shrinkwrap.json|*yarn.lock|*bun.lock|*bun.lockb|*Cargo.lock|*go.sum|*poetry.lock|*uv.lock|*Pipfile.lock|*Gemfile.lock|*requirements*.txt|*package.json|*Cargo.toml|*go.mod|*pyproject.toml)
      DEPS_CHANGED=1
      printf '%s\0' "$f" >> "$MANIFEST_LIST"
      ;;
  esac
done < "$CHANGED_LIST"
if [ "$DEPS_CHANGED" = "1" ]; then
  TRACKED_LIST="$WORK/tracked.list"
  if git -C "$PROJECT_DIR" ls-files -z --recurse-submodules > "$TRACKED_LIST" 2>/dev/null; then
    "$SG_BASH" -p "$SKILL_DIR/scripts/lib/osv.sh" "$PROJECT_DIR" "$OSV_OUT" \
      --status "$WORK/osv.status" --changed-manifests "$MANIFEST_LIST" --tracked "$TRACKED_LIST" \
      --config "$OSV_CONFIG_FILE"
    [ "$?" -eq 0 ] || DEPS_INCOMPLETE=1
    [ ! -f "$WORK/osv.status" ] || while IFS= read -r line; do printf '%s\n' "$line"; done < "$WORK/osv.status"
  else
    scanner_status osv-scanner 0 not-run 0 0 "could not list tracked files"
  fi
else
  scanner_status osv-scanner 0 not-run 0 0 ""
fi

# Gitleaks — scoped to the diff range via --log-opts. Every non-empty range
# requires this engine, even if no changed file is in the SAST or deps scopes.
:>"$GITLEAKS_OUT"
RAN=0; RC=not-run; PARSED=0; SCANNED=0; REASON=""
if [ -n "$GITLEAKS_BIN" ]; then
  RAN=1
  RAW="$WORK/gitleaks.raw.json"
  # Config, ignore set and source are the base-tree ones prepared above.
  if [ -n "$GL_PID" ]; then
    wait "$GL_PID"
    GL_PID=""
    RC=2
    [ ! -f "$WORK/gitleaks.rc" ] || IFS= read -r RC < "$WORK/gitleaks.rc" || RC=2
  else
    "$GITLEAKS_BIN" detect \
      --source "$GL_SOURCE" \
      --config "$GL_CONFIG_FILE" \
      --gitleaks-ignore-path "$GL_IGNORE_DIR" \
      --log-opts="$RANGE" \
      --report-format json \
      --report-path "$RAW" \
      --redact \
      --no-banner \
      >/dev/null 2>&1
    RC=$?
  fi
  # Gitleaks uses 1 for leaks found (lib/gitleaks.sh), not a scanner failure.
  case "$RC" in 0|1) ;; *) REASON="scanner exit $RC" ;; esac
  SG_PARSE_DONE="$WORK/gitleaks.done" "$PYTHON3_BIN" -I - "$RAW" >"$GITLEAKS_OUT" 2>/dev/null <<'PY'
import json, sys
raw = sys.argv[1]
try:
    with open(raw) as fh: data = json.load(fh)
except (OSError, ValueError):
    sys.exit(2)
if not isinstance(data, list) or not all(isinstance(leak, dict) for leak in data): sys.exit(2)
for i, leak in enumerate(data, 1):
    commit = (leak.get("Commit") or "")[:8]
    rule = leak.get("RuleID") or "unknown"
    desc = leak.get("Description") or rule
    print(json.dumps({
        "id": f"gitleaks-diff-{i:04d}",
        "tool": "gitleaks",
        "rule": rule,
        "severity": "high",
        "file": leak.get("File") or "",
        "line": leak.get("StartLine") or 0,
        "message": f"{desc} (commit={commit})" if commit else desc,
    }, ensure_ascii=False))
open(__import__("os").environ["SG_PARSE_DONE"], "w").close()
PY
  if [ "$?" -eq 0 ] && [ -f "$WORK/gitleaks.done" ]; then
    PARSED=1
    # Gitleaks JSON lists leaks, not all inspected files. Record the scanned
    # range rather than inventing a file count from an empty findings list.
    [ -n "$REASON" ] || SCANNED="range:$RANGE"
  else
    [ -n "$REASON" ] || REASON="missing or malformed JSON report"
  fi
else
  REASON="binary not installed"
fi
scanner_status gitleaks "$RAN" "$RC" "$PARSED" "$SCANNED" "$REASON"

# --- dedupe vs baseline ---------------------------------------------------
NEW_FINDINGS="$WORK/new.jsonl"
SG_PARSE_DONE="$WORK/dedupe.done" "$PYTHON3_BIN" -I - "$BASELINE" "$SEMGREP_OUT" "$OSV_OUT" "$GITLEAKS_OUT" >"$NEW_FINDINGS" <<'PY'
import json, sys, os
baseline_p, *parts = sys.argv[1:]
def load_jsonl(p):
    out = []
    if not os.path.exists(p): return out
    with open(p) as fh:
        for ln in fh:
            ln = ln.strip()
            if not ln: continue
            try: out.append(json.loads(ln))
            except json.JSONDecodeError: continue
    return out
known = set()
try:
    with open(baseline_p) as fh: doc = json.load(fh)
    # v2 historical_findings are deliberately excluded: only current-tree
    # findings form the dedupe/pass-fail baseline for a new diff.
    for f in doc.get("findings", []):
        if f.get("triage") == "dropped": continue
        known.add((f.get("tool",""), f.get("rule",""), f.get("file",""), f.get("line", 0)))
except Exception:
    pass
for p in parts:
    for f in load_jsonl(p):
        key = (f.get("tool",""), f.get("rule",""), f.get("file",""), f.get("line", 0))
        audit_eligible = f.pop("audit_eligible", False)
        if key in known and (f.get("tool") != "semgrep" or audit_eligible):
            continue
        print(json.dumps(f, ensure_ascii=False))
open(__import__("os").environ["SG_PARSE_DONE"], "w").close()
PY
# Without its completion marker the dedupe produced no trustworthy list, and an
# empty list would read as "no new findings".
DEDUPE_INCOMPLETE=0
[ -f "$WORK/dedupe.done" ] || DEDUPE_INCOMPLETE=1

# --- verdict --------------------------------------------------------------
SAST_NEW=0; DEPS_NEW=0; SECRETS_NEW=0
SAST_WORST="pass"; DEPS_WORST="pass"; SECRETS_WORST="pass"
HIGH_OR_CRIT=0
LOW_MED=0
declare -a NEW_LINES=()
while IFS= read -r line; do
  [ -z "$line" ] && continue
  NEW_LINES+=("$line")
  tool="$(printf "%s" "$line" | "$PYTHON3_BIN" -I -c 'import json,sys;print(json.loads(sys.stdin.read()).get("tool",""))')"
  sev="$(printf "%s" "$line"  | "$PYTHON3_BIN" -I -c 'import json,sys;print(json.loads(sys.stdin.read()).get("severity",""))')"
  # A finding whose tool or severity cannot be read is counted, never dropped.
  if [ -z "$tool" ] || [ -z "$sev" ]; then DEDUPE_INCOMPLETE=1; continue; fi
  case "$sev" in
    critical|high) HIGH_OR_CRIT=$((HIGH_OR_CRIT+1)); WORST="fail" ;;
    medium|low)    LOW_MED=$((LOW_MED+1));            WORST="warn" ;;
    *)             WORST="warn" ;;
  esac
  case "$tool" in
    # ShellCheck rides the same SAST row as semgrep — it is the SAST engine for
    # shell, and semgrep is blind to it. Without this arm every ShellCheck
    # finding fell through the case, updated no *_WORST, and a new high-severity
    # shell defect returned MERGEABLE/0 on a repository that is mostly Bash.
    # Kept as its own arm rather than relabelling the tool so the printed
    # provenance (`shellcheck/SC1072`) stays truthful.
    semgrep|shellcheck) SAST_NEW=$((SAST_NEW+1)); [ "$WORST" = "fail" ] && SAST_WORST="fail";    [ "$WORST" = "warn" ] && [ "$SAST_WORST" = "pass" ] && SAST_WORST="warn" ;;
    osv)      DEPS_NEW=$((DEPS_NEW+1));    [ "$WORST" = "fail" ] && DEPS_WORST="fail";    [ "$WORST" = "warn" ] && [ "$DEPS_WORST" = "pass" ] && DEPS_WORST="warn" ;;
    gitleaks) SECRETS_NEW=$((SECRETS_NEW+1)); SECRETS_WORST="fail" ;;
  esac
done < "$NEW_FINDINGS"

glyph() {
  case "$1" in
    pass) printf "✅ pass" ;;
    warn) printf "⚠️  warn" ;;
    fail) printf "❌ fail" ;;
  esac
}

[ "$SAST_INCOMPLETE" -eq 0 ] || SAST_WORST="fail"
[ "$DEPS_INCOMPLETE" -eq 0 ] || DEPS_WORST="fail"
[ "$SECRETS_INCOMPLETE" -eq 0 ] || SECRETS_WORST="fail"
if [ "$DEDUPE_INCOMPLETE" -ne 0 ]; then
  printf 'security-gate: the baseline dedupe did not complete; no verdict can be trusted\n'
  SAST_WORST="fail"; DEPS_WORST="fail"; SECRETS_WORST="fail"
fi

OVERALL="MERGEABLE"
[ "$SAST_WORST" = "warn" ] || [ "$DEPS_WORST" = "warn" ] || [ "$SECRETS_WORST" = "warn" ] && OVERALL="NEEDS CHANGES"
[ "$SAST_WORST" = "fail" ] || [ "$DEPS_WORST" = "fail" ] || [ "$SECRETS_WORST" = "fail" ] && OVERALL="BLOCKED"

apply_baseline_block
apply_config_block

print_verdict "$(glyph "$SAST_WORST")" "$(glyph "$DEPS_WORST")" "$(glyph "$SECRETS_WORST")" "$OVERALL"

if [ "${#NEW_LINES[@]}" -gt 0 ]; then
  printf "## New findings vs baseline\n\n"
  printf "_Baseline: \`%s\`_\n\n" "$(basename "$BASELINE")"
  printf "_Range:    \`%s\`_\n\n" "$RANGE"
  for ln in "${NEW_LINES[@]}"; do
    printf "%s\n" "$ln" | "$PYTHON3_BIN" -I -c '
import json, sys
f = json.loads(sys.stdin.read())
loc = f.get("file","(no path)")
line = f.get("line")
if line: loc += ":" + str(line)
print("- **" + f.get("severity","") + "** `" + f.get("tool","") + "/" + f.get("rule","") + "` @ `" + loc + "` — " + f.get("message",""))
'
  done
  printf "\n"
fi

case "$OVERALL" in
  MERGEABLE)        exit 0 ;;
  "NEEDS CHANGES")  exit 2 ;;
  BLOCKED)          exit 1 ;;
esac
