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
REQUIRE_BASELINE=false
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
    --require-baseline) REQUIRE_BASELINE=true ;;
    --*)        echo "unknown flag: $arg" >&2; exit 64 ;;
    *)            PROJECT_DIR="$arg" ;;
  esac
done

VERDICT_MODE="diff"
SCAN_COST=""
print_verdict() {
  local sast="$1" deps="$2" secrets="$3" overall="$4" stack="${5:-➖ n/a}"
  printf "## security-gate verdict (%s)\n\n" "$VERDICT_MODE"
  # A refusal before the diff base resolves has no receipt to print.
  [ -z "${DIFF_BASE_RECEIPT:-}" ] || printf "%s\n\n" "$DIFF_BASE_RECEIPT"
  # Set once the baseline is read; a refusal before that has none.
  [ -z "${BASELINE_RECEIPT:-}" ] || printf "%-18s %s\n" "Baseline:" "$BASELINE_RECEIPT"
  printf "%-18s %s\n" "SAST:"            "$sast"
  printf "%-18s %s\n" "Deps:"            "$deps"
  printf "%-18s %s\n" "Secrets:"         "$secrets"
  printf "%-18s %s\n" "Stack-specific:"  "$stack"
  # What the scan cost. Set once the scanners have run; a refusal has none.
  [ -z "${SCAN_COST:-}" ] || printf "%-18s %s\n" "Scan cost:" "$SCAN_COST"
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
sg_vet_helpers "$PROJECT_DIR" bash git basename dirname mktemp mkdir rm cat head awk cut sed grep tr jq ls sort tail date \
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
SC_PID=""
GL_PID=""
SG_HEAD_PID=""
SG_RESCAN_PID=""
SG_BASE_PID=""
stop_bg_jobs() {
  local pid
  # Signal every live job before waiting so multi-job shutdown runs in parallel.
  for pid in "$@"; do
    [ -n "$pid" ] || continue
    kill -TERM "$pid" 2>/dev/null || true
  done
  for pid in "$@"; do
    [ -n "$pid" ] || continue
    wait "$pid" 2>/dev/null || true
  done
}
cleanup_work() {
  stop_bg_jobs "$SG_HEAD_PID" "$SG_RESCAN_PID" "$SG_BASE_PID" "$SC_PID" "$GL_PID"
  SG_HEAD_PID=""; SG_RESCAN_PID=""; SG_BASE_PID=""; SC_PID=""; GL_PID=""
  [ -z "${WORK:-}" ] || rm -rf "$WORK"
}
cleanup_signal() {
  local sig="$1" code="$2"
  # Ignore further signals while stopping jobs and removing $WORK so a second
  # Ctrl-C cannot abandon scanners or leave the temp folder behind.
  trap '' INT TERM HUP QUIT
  trap - EXIT
  cleanup_work
  trap - INT TERM HUP QUIT
  kill "-$sig" "$$" 2>/dev/null || true
  # Bash 3.2 runs wait-interrupted traps with the signal blocked in the signal
  # mask, and non-interactive bash 5.3 leaves QUIT ignored on reset; execing
  # python3 keeps $$ and unblocks, resets, and re-raises the signal directly.
  if [ -n "${PYTHON3_BIN:-}" ] && [ -x "${PYTHON3_BIN:-}" ]; then
    exec "$PYTHON3_BIN" -I -c 'import os, signal, sys; s = getattr(signal, "SIG" + sys.argv[1]); signal.signal(s, signal.SIG_DFL); signal.pthread_sigmask(signal.SIG_UNBLOCK, {s}); os.kill(os.getpid(), s)' "$sig"
  fi
  exit "$code"
}
trap 'cleanup_work' EXIT
trap 'cleanup_signal INT 130' INT
trap 'cleanup_signal TERM 143' TERM
trap 'cleanup_signal HUP 129' HUP
trap 'cleanup_signal QUIT 131' QUIT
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
RANGE_EMPTY_TREE="$(git -C "$PROJECT_DIR" hash-object -t tree /dev/null 2>/dev/null || printf '')"
if [ "$RANGE_SYMMETRIC" -eq 0 ] && [ -n "$RANGE_EMPTY_TREE" ] && [ "$RANGE_BASE_SPEC" = "$RANGE_EMPTY_TREE" ]; then
  RANGE_BASE="$RANGE_EMPTY_TREE"
else
  RANGE_BASE="$(resolve_commit "$RANGE_BASE_SPEC")" \
    || config_refuse "cannot resolve the range base and head of '$RANGE'"
fi
if ! RANGE_HEAD="$(resolve_commit "$RANGE_HEAD_SPEC")"; then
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
# the real project). Re-apply after the load so the file's own intent holds; an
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
# shellcheck disable=SC2034  # vetted before lib/osv.sh runs on a materialized bootstrap tree
resolve_engine OSV_BIN osv-scanner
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
  _sg_base_ls="$WORK/base-audits.ls"
  if ! git -C "$PROJECT_DIR" ls-tree -z --name-only "$RANGE_BASE" -- "$AUDIT_DIR_REL/" >"$_sg_base_ls" 2>/dev/null; then
    printf 'security-gate: could not inspect base audit directory %s at %s — refusing to enter bootstrap\n' \
      "$AUDIT_DIR_REL" "$RANGE_BASE" >&2
    print_verdict "❌ fail" "❌ fail" "❌ fail" "BLOCKED"
    exit 1
  fi
  _sg_base_baseline=""
  while IFS= builtin read -r -d '' _sg_path; do
    case "${_sg_path##*/}" in *-baseline-"$PROJECT_NAME".json) _sg_base_baseline="$_sg_path" ;; esac
  done < "$_sg_base_ls"
  if [ -n "$_sg_base_baseline" ]; then
    mkdir -p "$WORK/baseline"
    BASELINE="$WORK/baseline/${_sg_base_baseline##*/}"
    base_copy "$_sg_base_baseline" "$BASELINE"
  fi
  builtin unset _sg_base_ls _sg_base_baseline _sg_path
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
  --ignore-submodules=none "$RANGE_BASE" "$RANGE_HEAD" -- >"$WORK/range-paths.z" 2>/dev/null \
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

# `-C` changes the working directory only; it does NOT override an inherited
# GIT_DIR, so git queries could be routed at a repository that is not
# PROJECT_DIR. Assert the resolution landed where we intended before trusting
# either a bootstrap full scan or a diff.
RESOLVED_TOP="$(git -C "$PROJECT_DIR" rev-parse --show-toplevel 2>/dev/null || printf '')"
if [ -z "$RESOLVED_TOP" ] || [ "$(cd "$RESOLVED_TOP" 2>/dev/null && pwd -P)" != "$(cd "$PROJECT_DIR" 2>/dev/null && pwd -P)" ]; then
  printf 'security-gate: diff resolved to %s, expected %s — refusing to report a verdict\n' \
    "${RESOLVED_TOP:-<unresolvable>}" "$PROJECT_DIR" >&2
  print_verdict "❌ fail" "❌ fail" "❌ fail" "BLOCKED"
  exit 1
fi

if [ -z "$BASELINE" ] || [ ! -f "$BASELINE" ]; then
  if [ -n "$BASELINE_REL" ] || [ "$REQUIRE_BASELINE" = true ]; then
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

  # --- bootstrap mode (no baseline at range base) ---------------------------
  # When the range base has no baseline for this project, run a full baseline
  # scan of RANGE_HEAD across all profile engines under the same completeness
  # rules as run-baseline.sh, with zero dedupe against head's baseline JSON.
  # On a feature-branch push ONLY (never in merge mode — owner
  # gate-config-approved lifts only the config-change block), narrow
  # head-supplied false-positive handling (.gitleaks.toml narrow allowlists,
  # .gitleaksignore exact fingerprints, and head baseline triage=dropped
  # dispositions) may suppress only those exact findings with a visible NOTICE
  # naming each suppressed finding's matched identity.
  VERDICT_MODE="bootstrap"
  BS_LABEL="${RANGE_HEAD:0:12} ($PROFILE)"
  HEAD_FP_ALLOWED=0
  if [ "$MODE" = push ] && [ "$TARGET_MAIN" != true ]; then
    HEAD_FP_ALLOWED=1
  fi

  BS_SHELLCHECK_EXCLUDE_GLOBS=()
  if [ -n "${SECURITY_GATE_SHELLCHECK_EXCLUDE_GLOBS:-}" ]; then
    set -f
    # shellcheck disable=SC2206  # word splitting is the point; globbing is off
    BS_SHELLCHECK_EXCLUDE_GLOBS=(${SECURITY_GATE_SHELLCHECK_EXCLUDE_GLOBS})
    set +f
  fi
  case "${SECURITY_GATE_SHELLCHECK:-}" in
    1|true|on|yes)  BS_SHELLCHECK_ENABLED=true ;;
    0|false|off|no) BS_SHELLCHECK_ENABLED=false ;;
    "")             if [ "$PROFILE" = "shell-tooling" ]; then BS_SHELLCHECK_ENABLED=true; else BS_SHELLCHECK_ENABLED=false; fi ;;
    *)              echo "warn: unrecognized SECURITY_GATE_SHELLCHECK value — treating as unset" >&2
                    if [ "$PROFILE" = "shell-tooling" ]; then BS_SHELLCHECK_ENABLED=true; else BS_SHELLCHECK_ENABLED=false; fi ;;
  esac

  BS_HEAD_DIR="$WORK/bootstrap-head"
  mkdir -p "$BS_HEAD_DIR"
  if ! git -C "$PROJECT_DIR" ls-tree -r -z "$RANGE_HEAD" >"$WORK/bootstrap-tree.ls" 2>/dev/null; then
    printf 'security-gate: bootstrap could not read range head tree %s\n' "$RANGE_HEAD" >&2
    print_verdict "❌ fail" "❌ fail" "❌ fail" "BLOCKED"
    exit 1
  fi
  SG_PARSE_DONE="$WORK/bootstrap-ls.done" "$PYTHON3_BIN" -I - \
    "$WORK/bootstrap-tree.ls" "$WORK/bootstrap-oids.txt" "$WORK/bootstrap-manifest.z" "$WORK/bootstrap-tracked.list" <<'PY' 2>/dev/null
import os, sys
ls_p, oids_p, man_p, tracked_p = sys.argv[1:5]
with open(ls_p, "rb") as fh:
    raw = fh.read()
seen = set()
entries = []
for item in raw.split(b"\0"):
    if not item:
        continue
    tab = item.find(b"\t")
    if tab < 0:
        sys.exit(2)
    meta = item[:tab].decode("ascii", "strict").split()
    rel_b = item[tab + 1:]
    if len(meta) != 3 or not rel_b:
        sys.exit(2)
    mode, kind, oid = meta
    if kind != "blob" or mode not in ("100644", "100755"):
        continue
    rel = os.fsdecode(rel_b)
    parts = rel.split("/")
    if rel.startswith("/") or any(p in ("", ".", "..") for p in parts):
        sys.exit(2)
    if rel in seen:
        sys.exit(2)
    seen.add(rel)
    # Never extract head's .semgrepignore; base's copy is restored separately.
    if parts[-1].lower() == ".semgrepignore":
        continue
    entries.append((mode, oid, rel_b))
with open(oids_p, "w", encoding="ascii") as fo, \
     open(man_p, "wb") as fm, \
     open(tracked_p, "wb") as ft:
    for mode, oid, rel_b in entries:
        fo.write(oid + "\n")
        fm.write(mode.encode("ascii") + b"\0" + oid.encode("ascii") + b"\0" + rel_b + b"\0")
        ft.write(rel_b + b"\0")
open(os.environ["SG_PARSE_DONE"], "w").close()
PY
  if [ "$?" -ne 0 ] || [ ! -f "$WORK/bootstrap-ls.done" ]; then
    printf 'security-gate: bootstrap could not validate range head tree %s\n' "$RANGE_HEAD" >&2
    print_verdict "❌ fail" "❌ fail" "❌ fail" "BLOCKED"
    exit 1
  fi
  if [ -s "$WORK/bootstrap-oids.txt" ]; then
    if ! git -C "$PROJECT_DIR" cat-file --batch <"$WORK/bootstrap-oids.txt" >"$WORK/bootstrap-blobs.bin" 2>/dev/null; then
      printf 'security-gate: bootstrap could not read range head objects %s\n' "$RANGE_HEAD" >&2
      print_verdict "❌ fail" "❌ fail" "❌ fail" "BLOCKED"
      exit 1
    fi
    SG_PARSE_DONE="$WORK/bootstrap-extract.done" "$PYTHON3_BIN" -I - \
      "$WORK/bootstrap-manifest.z" "$WORK/bootstrap-blobs.bin" "$BS_HEAD_DIR" <<'PY' 2>/dev/null
import os, sys
man_p, blobs_p, dst = sys.argv[1:4]
with open(man_p, "rb") as fh:
    parts = fh.read().split(b"\0")
if parts and parts[-1] == b"":
    parts.pop()
if len(parts) % 3 != 0:
    sys.exit(2)
with open(blobs_p, "rb") as stream:
    for i in range(0, len(parts), 3):
        mode = parts[i].decode("ascii")
        oid = parts[i + 1].decode("ascii")
        rel = os.fsdecode(parts[i + 2])
        header = stream.readline()
        toks = header.rstrip(b"\r\n").split()
        if len(toks) != 3 or toks[0].decode("ascii", "replace") != oid or toks[1] != b"blob":
            sys.exit(2)
        size = int(toks[2])
        body = stream.read(size)
        if len(body) != size:
            sys.exit(2)
        nl = stream.read(1)
        if nl != b"\n":
            sys.exit(2)
        full = os.path.join(dst, rel)
        parent = os.path.dirname(full)
        if parent:
            os.makedirs(parent, exist_ok=True)
        if os.path.lexists(full):
            sys.exit(2)
        with open(full, "wb") as out:
            out.write(body)
        if mode == "100755":
            os.chmod(full, 0o755)
    if stream.read(1):
        sys.exit(2)
open(os.environ["SG_PARSE_DONE"], "w").close()
PY
    if [ "$?" -ne 0 ] || [ ! -f "$WORK/bootstrap-extract.done" ]; then
      printf 'security-gate: bootstrap could not materialize range head %s\n' "$RANGE_HEAD" >&2
      print_verdict "❌ fail" "❌ fail" "❌ fail" "BLOCKED"
      exit 1
    fi
    rm -f "$WORK/bootstrap-blobs.bin"
  fi

  BS_SEMGREP_OUT="$WORK/bootstrap-semgrep.jsonl"
  BS_SHELLCHECK_OUT="$WORK/bootstrap-shellcheck.jsonl"
  BS_OSV_OUT="$WORK/bootstrap-osv.jsonl"
  BS_GITLEAKS_OUT="$WORK/bootstrap-gitleaks.jsonl"
  BS_GARAK_OUT="$WORK/bootstrap-garak.jsonl"
  BS_SUPPRESSED="$WORK/bootstrap-suppressed.jsonl"
  # Never precreate engine output files: a wrapper exiting 0 without writing
  # its output must fail closed as invalid_output rather than look clean.
  rm -f "$BS_SEMGREP_OUT" "$BS_SHELLCHECK_OUT" "$BS_OSV_OUT" "$BS_GITLEAKS_OUT" "$BS_GARAK_OUT"
  : > "$BS_SUPPRESSED"
  : > "$WORK/bootstrap-semgrep.err"
  : > "$WORK/bootstrap-shellcheck.err"
  : > "$WORK/bootstrap-osv.err"
  : > "$WORK/bootstrap-gitleaks.err"
  : > "$WORK/bootstrap-garak.err"

  # --- Bootstrap Gitleaks (current tree at RANGE_HEAD + range commits) ------
  # Run BEFORE initializing .git inside BS_HEAD_DIR so --no-git never sees .git.
  BS_GITLEAKS_RC=0
  BS_GL_CUR_RAW="$WORK/bootstrap-gl-cur.json"
  BS_GL_RNG_RAW="$WORK/bootstrap-gl-rng.json"
  BS_RANGE_COMMITS="$(git -C "$PROJECT_DIR" rev-list --count "$RANGE" 2>/dev/null)" || BS_RANGE_COMMITS=""
  if [ -z "$GITLEAKS_BIN" ]; then
    echo "gitleaks did not complete: binary not installed" > "$WORK/bootstrap-gitleaks.err"
    BS_GITLEAKS_RC=2
  elif [ -z "$BS_RANGE_COMMITS" ]; then
    echo "gitleaks did not complete: could not resolve commit range $RANGE" > "$WORK/bootstrap-gitleaks.err"
    BS_GITLEAKS_RC=2
  else
    BS_GL_CUR_RC=0
    (
      builtin cd -- "$BS_HEAD_DIR" &&
      "$GITLEAKS_BIN" detect \
        --source . \
        --no-git \
        --config "$GL_CONFIG_FILE" \
        --gitleaks-ignore-path "$GL_IGNORE_DIR" \
        --report-format json \
        --report-path "$BS_GL_CUR_RAW" \
        --redact \
        --no-banner
    ) >/dev/null 2>"$WORK/bootstrap-gl-cur.err" || BS_GL_CUR_RC=$?
    BS_GL_RNG_RC=0
    if [ "$BS_RANGE_COMMITS" -gt 0 ]; then
      "$GITLEAKS_BIN" detect \
        --source "$GL_SOURCE" \
        --config "$GL_CONFIG_FILE" \
        --gitleaks-ignore-path "$GL_IGNORE_DIR" \
        --log-opts="$RANGE" \
        --report-format json \
        --report-path "$BS_GL_RNG_RAW" \
        --redact \
        --no-banner \
        >/dev/null 2>"$WORK/bootstrap-gl-rng.err" || BS_GL_RNG_RC=$?
    else
      printf '[]\n' > "$BS_GL_RNG_RAW"
    fi
    case "$BS_GL_CUR_RC:$BS_GL_RNG_RC" in
      0:0|0:1|1:0|1:1)
        SG_PARSE_DONE="$WORK/bootstrap-gl-p1.done" "$PYTHON3_BIN" -I - \
          "$BS_GL_CUR_RAW" "$BS_GL_RNG_RAW" "$WORK/bootstrap-gl-p1-cur.jsonl" "$WORK/bootstrap-gl-p1-rng.jsonl" <<'PY' 2>/dev/null
import json, os, sys
cur_p, rng_p, cur_out, rng_out = sys.argv[1:5]

def load_leaks(path):
    with open(path) as fh:
        data = json.load(fh)
    if not isinstance(data, list) or not all(isinstance(x, dict) for x in data):
        sys.exit(2)
    return data

def norm_path(p):
    p = (p or "").replace("\\", "/")
    return p[2:] if p.startswith("./") else p

def emit(leaks, out_p, prefix, is_range):
    with open(out_p, "w") as out:
        for i, leak in enumerate(leaks, 1):
            commit = (leak.get("Commit") or "")
            rule = leak.get("RuleID") or "unknown"
            desc = leak.get("Description") or rule
            file_p = norm_path(leak.get("File"))
            line = leak.get("StartLine") or 0
            if is_range:
                fp = leak.get("Fingerprint") or (f"{commit}:{file_p}:{rule}:{line}" if commit else f"{file_p}:{rule}:{line}")
                msg = f"{desc} (commit={commit[:8]})" if commit else desc
            else:
                fp = leak.get("Fingerprint") or f"{file_p}:{rule}:{line}"
                msg = desc
            out.write(json.dumps({
                "id": f"gitleaks-{prefix}-{i:04d}",
                "tool": "gitleaks",
                "rule": rule,
                "severity": "high",
                "file": file_p,
                "line": line,
                "message": msg,
                "fingerprint": fp,
            }, ensure_ascii=False) + "\n")

try:
    cur = load_leaks(cur_p)
    rng = load_leaks(rng_p)
except (OSError, ValueError):
    sys.exit(2)
emit(cur, cur_out, "bootstrap-cur", False)
emit(rng, rng_out, "bootstrap-rng", True)
open(os.environ["SG_PARSE_DONE"], "w").close()
PY
        if [ "$?" -ne 0 ] || [ ! -f "$WORK/bootstrap-gl-p1.done" ]; then
          echo "gitleaks did not complete: missing or malformed JSON report" > "$WORK/bootstrap-gitleaks.err"
          BS_GITLEAKS_RC=2
        fi ;;
      *)
        echo "gitleaks did not complete: scanner exit current=$BS_GL_CUR_RC range=$BS_GL_RNG_RC" > "$WORK/bootstrap-gitleaks.err"
        BS_GITLEAKS_RC=2 ;;
    esac
  fi

  # Head-supplied narrow .gitleaks.toml allowlist (Pass 2): validate whenever
  # HEAD_FP_ALLOWED=1 and RANGE_HEAD has a root .gitleaks.toml that differs
  # from RANGE_BASE — even on clean scans. Broad allowlists (path-only, path
  # with OR, catch-all/wildcard regex, missing targetRules, regexTarget=line,
  # commits, stopwords, [extend] path) and mixed-invalid configurations are
  # rejected wholesale and block the push.
  BS_HEAD_GL_REJECTED=0
  if [ "$BS_GITLEAKS_RC" -eq 0 ]; then
    BS_GL_CUR_ACTIVE="$WORK/bootstrap-gl-p1-cur.jsonl"
    BS_GL_RNG_ACTIVE="$WORK/bootstrap-gl-p1-rng.jsonl"
    if [ "$HEAD_FP_ALLOWED" -eq 1 ] \
       && git -C "$PROJECT_DIR" cat-file -e "$RANGE_HEAD:.gitleaks.toml" 2>/dev/null \
       && ! git -C "$PROJECT_DIR" diff --quiet "$RANGE_BASE" "$RANGE_HEAD" -- .gitleaks.toml 2>/dev/null; then
      if ! git -C "$PROJECT_DIR" show "$RANGE_HEAD:.gitleaks.toml" >"$WORK/head-gitleaks.toml" 2>/dev/null; then
        printf 'security-gate: head .gitleaks.toml rejected: could not read from %s\n' "$RANGE_HEAD"
        BS_HEAD_GL_REJECTED=1
      else
        BS_HEAD_GL_CFG="$WORK/gitleaks-head-narrow.toml"
        rm -f "$BS_HEAD_GL_CFG" "$WORK/head-gitleaks.notes"
        _sg_gl_val_rc=0
        "$PYTHON3_BIN" -I - "$GL_CONFIG_FILE" "$WORK/head-gitleaks.toml" "$BS_HEAD_GL_CFG" "$WORK/head-gitleaks.notes" <<'PY' 2>/dev/null || _sg_gl_val_rc=$?
import json, re, sys
try:
    import tomllib
except ImportError:
    with open(sys.argv[4], "w") as fh:
        fh.write("security-gate: head .gitleaks.toml rejected: python3 has no tomllib\n")
    sys.exit(10)

try:
    import re._parser as rx_parser
except ImportError:
    import sre_parse as rx_parser

base_p, head_p, out_p, notes_p = sys.argv[1:5]
notes = []

def reject(msg_list):
    with open(notes_p, "w") as fh:
        fh.writelines(msg_list)
    sys.exit(10)

try:
    with open(base_p, "rb") as fh:
        base_raw = fh.read()
    base_doc = tomllib.loads(base_raw.decode("utf-8"))
except (OSError, ValueError):
    reject(["security-gate: head .gitleaks.toml rejected: could not parse base gitleaks config\n"])

if any(k.lower() == "allowlist" for k in base_doc):
    notes.append("security-gate: head .gitleaks.toml allowlist skipped: base config uses legacy [allowlist]\n")
    with open(notes_p, "w") as fh:
        fh.writelines(notes)
    sys.exit(0)

try:
    with open(head_p, "rb") as fh:
        head_doc = tomllib.loads(fh.read().decode("utf-8"))
except (OSError, ValueError):
    reject(["security-gate: head .gitleaks.toml rejected: invalid TOML\n"])

for k, v in head_doc.items():
    if k.lower() == "extend" and isinstance(v, dict):
        if any(ek.lower() == "path" for ek in v):
            reject(["security-gate: head .gitleaks.toml rejected: [extend] path is not allowed\n"])
        for ek, ev in v.items():
            if ek.lower() == "usedefault" and ev is not True:
                reject(["security-gate: head .gitleaks.toml rejected: [extend] useDefault must be true\n"])

# Synthetic secret and generic-string canaries assembled at runtime so no
# secret-shaped literal appears in source. Any regex matching any canary is
# treated as broad/catch-all and rejected.
CANARIES = [
    "", "a", "x", "test", "secret", "password", "token", "api_key", "generic", "key",
    "a" * 16, "a" * 20, "a" * 32, "a" * 40, "a" * 64,
    "0" * 32, "0" * 40, "0" * 64, "x" * 32, "A" * 32, "k" * 64,
    "a1b2c3d4e5f60718293a4b5c6d7e8f90",
    "a1b2c3d4e5f60718293a4b5c6d7e8f90" * 2,
    "AbCdEf1234567890GhIjKlMnOpQrStUv",
    "AbCdEf1234567890GhIjKlMnOpQrStUv" * 2,
    "dGhpcy1pcy1hLXN5bnRoZXRpYy1rZXktdmFsdWUxMjM=",
    "550e8400-e29b-41d4-a716-446655440000",
    "my_random_api_key_value_12345",
    "some-arbitrary-token-value-9999",
    "key-abcdef1234567890",
    "ab-1234567890abcdef",
    "xy_1234567890abcdef",
    "ab1234567890abcdef",
    "gh" + "p_" + ("a" * 36),
    "gh" + "o_" + ("a" * 36),
    "gh" + "u_" + ("a" * 36),
    "gh" + "s_" + ("a" * 36),
    "gh" + "r_" + ("a" * 36),
    "github_" + "pat_" + ("a" * 22) + "_" + ("b" * 59),
    "AK" + "IA" + ("0" * 16),
    "AS" + "IA" + ("0" * 16),
    "sk_" + "live_" + ("a1B2" * 8),
    "sk_" + "test_" + ("a1B2" * 8),
    "sk-" + "proj-" + ("a1B2" * 12),
    "xo" + "xb-" + ("1234-" * 3) + "abcd",
    "xo" + "xp-" + ("1234-" * 3) + "abcd",
    "AI" + "za" + ("0123456789AbCdEf" * 2) + "XYZ",
    "eyJ" + "hbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9." + "eyJzdWIiOiIxMjM0NTY3ODkwIn0." + "abc123def456",
    "-----BEGIN " + "PRIVATE KEY-----\nMIIE\n-----END " + "PRIVATE KEY-----",
    'api_' + 'key = "' + 'AbCdEf1234567890' + 'GhIjKlMnOpQrStUv"',
    'tok' + 'en: "' + 'some-arbitrary-' + 'token-value-9999"',
]

RULE_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*$")
ALLOWED_KEYS = {"description", "condition", "paths", "regexes", "regextarget", "targetrules"}
INLINE_FLAG_RE = re.compile(r"(?<!\\)\(\?[A-Za-z-]*[A-Za-z]")
BROAD_CATEGORIES = {
    rx_parser.CATEGORY_NOT_DIGIT,
    rx_parser.CATEGORY_NOT_SPACE,
    rx_parser.CATEGORY_NOT_WORD,
    rx_parser.CATEGORY_SPACE,
}


def unescaped_suffix(s, suf):
    if not s.endswith(suf):
        return False
    bs = 0
    idx = len(s) - len(suf) - 1
    while idx >= 0 and s[idx] == "\\":
        bs += 1
        idx -= 1
    return (bs % 2) == 0


def analyze_seq(parsed):
    """Return (ok, reason, best_literal_run) for a parsed regex sequence.
    Every branch must avoid wildcards/negated classes and carry a positively
    constrained mandatory literal run (>= 3 chars with >= 2 alphanumeric chars).
    """
    runs = []
    cur = []

    def flush():
        nonlocal cur
        if cur:
            runs.append("".join(cur))
            cur = []

    for op, av in parsed:
        if op == rx_parser.LITERAL:
            cur.append(chr(av))
        elif op == rx_parser.ANY:
            return False, "catch-all or overly broad regex (wildcard '.' is not allowed)", ""
        elif op == rx_parser.NOT_LITERAL:
            return False, "catch-all or overly broad regex (negated literal is not allowed)", ""
        elif op == rx_parser.AT:
            return False, "embedded anchor is not allowed in narrow regex", ""
        elif op in (rx_parser.GROUPREF, rx_parser.GROUPREF_EXISTS, rx_parser.ASSERT, rx_parser.ASSERT_NOT):
            return False, "lookaround or backreference is not allowed in narrow regex", ""
        elif op == rx_parser.IN:
            if av and av[0][0] == rx_parser.NEGATE:
                return False, "catch-all or overly broad regex (negated character class is not allowed)", ""
            for iop, iav in av:
                if iop == rx_parser.CATEGORY and iav in BROAD_CATEGORIES:
                    return False, "catch-all or overly broad regex (broad shorthand class is not allowed)", ""
            if len(av) == 1 and av[0][0] == rx_parser.LITERAL:
                cur.append(chr(av[0][1]))
            else:
                flush()
        elif op == rx_parser.CATEGORY:
            if av in BROAD_CATEGORIES:
                return False, "catch-all or overly broad regex (broad shorthand class is not allowed)", ""
            flush()
        elif op in (rx_parser.MAX_REPEAT, rx_parser.MIN_REPEAT):
            lo, hi, sub = av
            ok, why, sub_best = analyze_seq(sub)
            if not ok:
                return False, why, ""
            if lo == 0:
                flush()
            elif len(sub) == 1 and sub[0][0] == rx_parser.LITERAL:
                cur.extend([chr(sub[0][1])] * min(lo, 64))
                if hi != lo:
                    flush()
            else:
                flush()
                if sub_best:
                    runs.append(sub_best)
        elif op == rx_parser.SUBPATTERN:
            _, add_flags, del_flags, sub = av
            if add_flags or del_flags:
                return False, "inline regex flags are not allowed in narrow regex", ""
            ok, why, sub_best = analyze_seq(sub)
            if not ok:
                return False, why, ""
            if len(sub) > 0 and all(sop == rx_parser.LITERAL for sop, _ in sub):
                cur.extend(chr(sav) for _, sav in sub)
            else:
                flush()
                if sub_best:
                    runs.append(sub_best)
        elif op == rx_parser.BRANCH:
            flush()
            _, branches = av
            branch_bests = []
            for br in branches:
                ok, why, b_best = analyze_seq(br)
                if not ok:
                    return False, why, ""
                branch_bests.append(b_best)
            # An alternation is only as constrained as its weakest branch.
            weakest = min(branch_bests, key=lambda r: (sum(c.isalnum() for c in r), len(r))) if branch_bests else ""
            if weakest:
                runs.append(weakest)
        else:
            return False, "unsupported regex construct in narrow regex", ""
    flush()
    best = max(runs, key=lambda r: (sum(c.isalnum() for c in r), len(r))) if runs else ""
    return True, "", best


def is_narrow_regex(pat):
    if not isinstance(pat, str) or not pat or len(pat) > 512:
        return False, "empty or oversized regex"
    if INLINE_FLAG_RE.search(pat):
        return False, "inline regex flags are not allowed"
    body = pat
    if body.startswith("^"):
        body = body[1:]
    elif body.startswith("\\A"):
        body = body[2:]
    else:
        return False, "unanchored regex (must start with ^ or \\A)"
    if unescaped_suffix(body, "$"):
        body = body[:-1]
    elif unescaped_suffix(body, "\\z") or unescaped_suffix(body, "\\Z"):
        body = body[:-2]
    else:
        return False, "unanchored regex (must end with $ or \\z)"
    if not body:
        return False, "empty anchored regex"
    py_body = re.sub(r"(?<!\\)\\z", r"\\Z", body)
    py_pat = re.sub(r"(?<!\\)\\z", r"\\Z", pat)
    try:
        parsed = rx_parser.parse(py_body)
        rx = re.compile(py_pat)
    except re.error:
        return False, "unparseable regex"
    # Verify every top-level branch (if body is a BRANCH, every branch must
    # individually carry a mandatory constrained literal).
    if len(parsed) == 1 and parsed[0][0] == rx_parser.BRANCH:
        branches = parsed[0][1][1]
    else:
        branches = [parsed]
    for br in branches:
        ok, why, best_lit = analyze_seq(br)
        if not ok:
            return False, why
        alnum_count = sum(1 for ch in best_lit if ch.isalnum())
        if len(best_lit) < 3 or alnum_count < 2:
            return False, "catch-all or overly broad regex (missing positively constrained literal >= 3 chars, >= 2 alnum)"
    for sample in CANARIES:
        if rx.search(sample):
            return False, "catch-all or overly broad regex"
    return True, ""


candidates = []
for k, v in head_doc.items():
    low = k.lower()
    if low == "allowlists":
        if not isinstance(v, list):
            reject(["security-gate: head .gitleaks.toml rejected: allowlists must be an array of tables\n"])
        candidates.extend(v)
    elif low == "allowlist":
        if not isinstance(v, dict):
            reject(["security-gate: head .gitleaks.toml rejected: allowlist must be a table\n"])
        candidates.append(v)

accepted = []
rejected_any = False
for idx, tbl in enumerate(candidates, 1):
    if not isinstance(tbl, dict):
        notes.append(f"security-gate: head .gitleaks.toml allowlist #{idx} rejected: not a table\n")
        rejected_any = True
        continue
    low = {k.lower(): v for k, v in tbl.items()}
    unknown_keys = sorted(set(low) - ALLOWED_KEYS)
    if "commits" in low and low.get("commits"):
        notes.append(f"security-gate: head .gitleaks.toml allowlist #{idx} rejected: commits allowlist is broad\n")
        rejected_any = True
        continue
    if "stopwords" in low and low.get("stopwords"):
        notes.append(f"security-gate: head .gitleaks.toml allowlist #{idx} rejected: stopwords allowlist is broad\n")
        rejected_any = True
        continue
    if unknown_keys:
        notes.append(f"security-gate: head .gitleaks.toml allowlist #{idx} rejected: unsupported allowlist key(s): {', '.join(unknown_keys)}\n")
        rejected_any = True
        continue
    regexes = low.get("regexes")
    if not isinstance(regexes, list) or not regexes:
        notes.append(f"security-gate: head .gitleaks.toml allowlist #{idx} rejected: path-only or empty allowlist (narrow regexes required)\n")
        rejected_any = True
        continue
    paths = low.get("paths")
    cond = low.get("condition")
    if paths is not None:
        if not isinstance(paths, list) or not all(isinstance(p, str) and p for p in paths):
            notes.append(f"security-gate: head .gitleaks.toml allowlist #{idx} rejected: invalid paths\n")
            rejected_any = True
            continue
        if paths:
            if not isinstance(cond, str) or cond.strip().lower() != "and":
                notes.append(f"security-gate: head .gitleaks.toml allowlist #{idx} rejected: paths allowlist requires condition = \"AND\" with narrow regexes\n")
                rejected_any = True
                continue
            bad_path = False
            for p in paths:
                try:
                    re.compile(re.sub(r"(?<!\\)\\z", r"\\Z", p))
                except re.error:
                    bad_path = True
                    break
            if bad_path:
                notes.append(f"security-gate: head .gitleaks.toml allowlist #{idx} rejected: invalid path regex\n")
                rejected_any = True
                continue
    trules = low.get("targetrules")
    if not isinstance(trules, list) or not trules or not all(isinstance(r, str) and RULE_ID_RE.fullmatch(r) for r in trules):
        notes.append(f"security-gate: head .gitleaks.toml allowlist #{idx} rejected: targetRules is required and must list valid rule IDs\n")
        rejected_any = True
        continue
    rtarget = low.get("regextarget")
    if rtarget is not None:
        if not isinstance(rtarget, str) or rtarget.strip().lower() not in ("secret", "match"):
            notes.append(f"security-gate: head .gitleaks.toml allowlist #{idx} rejected: regexTarget must be secret or match\n")
            rejected_any = True
            continue
        rtarget = rtarget.strip().lower()
    bad_rx = ""
    for rx_s in regexes:
        ok, why = is_narrow_regex(rx_s)
        if not ok:
            bad_rx = why
            break
    if bad_rx:
        notes.append(f"security-gate: head .gitleaks.toml allowlist #{idx} rejected: {bad_rx}\n")
        rejected_any = True
        continue
    entry = {"regexes": regexes, "targetRules": trules}
    if isinstance(low.get("description"), str) and low["description"].strip():
        entry["description"] = low["description"].strip()[:200]
    if paths:
        entry["condition"] = "AND"
        entry["paths"] = paths
    if rtarget:
        entry["regexTarget"] = rtarget
    accepted.append(entry)

if rejected_any:
    reject(notes)

if notes:
    with open(notes_p, "w") as fh:
        fh.writelines(notes)

if accepted:
    blocks = []
    for entry in accepted:
        lines = ["[[allowlists]]"]
        if "description" in entry:
            lines.append("description = " + json.dumps(entry["description"]))
        if "condition" in entry:
            lines.append("condition = " + json.dumps(entry["condition"]))
        if "targetRules" in entry:
            lines.append("targetRules = [" + ", ".join(json.dumps(x) for x in entry["targetRules"]) + "]")
        if "regexTarget" in entry:
            lines.append("regexTarget = " + json.dumps(entry["regexTarget"]))
        if "paths" in entry:
            lines.append("paths = [" + ", ".join(json.dumps(x) for x in entry["paths"]) + "]")
        lines.append("regexes = [" + ", ".join(json.dumps(x) for x in entry["regexes"]) + "]")
        blocks.append("\n".join(lines) + "\n")
    combined = base_raw + (b"" if base_raw.endswith(b"\n") else b"\n") + ("\n" + "\n".join(blocks)).encode("utf-8")
    tomllib.loads(combined.decode("utf-8"))
    with open(out_p, "wb") as fh:
        fh.write(combined)
PY
        if [ -f "$WORK/head-gitleaks.notes" ]; then
          while IFS= read -r _sg_note; do printf '%s\n' "$_sg_note"; done < "$WORK/head-gitleaks.notes"
          builtin unset _sg_note
        fi
        if [ "$_sg_gl_val_rc" -ne 0 ]; then
          rm -f "$BS_HEAD_GL_CFG"
          BS_HEAD_GL_REJECTED=1
          [ -f "$WORK/head-gitleaks.notes" ] || printf 'security-gate: head .gitleaks.toml rejected: allowlist validation failed (exit %s)\n' "$_sg_gl_val_rc"
        fi
        builtin unset _sg_gl_val_rc
        if [ "$BS_HEAD_GL_REJECTED" -eq 0 ] && [ -f "$BS_HEAD_GL_CFG" ] && { [ -s "$BS_GL_CUR_ACTIVE" ] || [ -s "$BS_GL_RNG_ACTIVE" ]; }; then
          BS_GL_P2_CUR_RAW="$WORK/bootstrap-gl-p2-cur.json"
          BS_GL_P2_RNG_RAW="$WORK/bootstrap-gl-p2-rng.json"
          BS_GL_P2_CUR_RC=0
          BS_GL_P2_RNG_RC=0
          if [ -s "$BS_GL_CUR_ACTIVE" ]; then
            (
              builtin cd -- "$BS_HEAD_DIR" &&
              "$GITLEAKS_BIN" detect \
                --source . \
                --no-git \
                --config "$BS_HEAD_GL_CFG" \
                --gitleaks-ignore-path "$GL_IGNORE_DIR" \
                --report-format json \
                --report-path "$BS_GL_P2_CUR_RAW" \
                --redact \
                --no-banner
            ) >/dev/null 2>/dev/null || BS_GL_P2_CUR_RC=$?
          else
            printf '[]\n' > "$BS_GL_P2_CUR_RAW"
          fi
          if [ -s "$BS_GL_RNG_ACTIVE" ] && [ "$BS_RANGE_COMMITS" -gt 0 ]; then
            "$GITLEAKS_BIN" detect \
              --source "$GL_SOURCE" \
              --config "$BS_HEAD_GL_CFG" \
              --gitleaks-ignore-path "$GL_IGNORE_DIR" \
              --log-opts="$RANGE" \
              --report-format json \
              --report-path "$BS_GL_P2_RNG_RAW" \
              --redact \
              --no-banner \
              >/dev/null 2>/dev/null || BS_GL_P2_RNG_RC=$?
          else
            printf '[]\n' > "$BS_GL_P2_RNG_RAW"
          fi
          case "$BS_GL_P2_CUR_RC:$BS_GL_P2_RNG_RC" in
            0:0|0:1|1:0|1:1)
              SG_PARSE_DONE="$WORK/bootstrap-gl-p2.done" "$PYTHON3_BIN" -I - \
                "$BS_GL_CUR_ACTIVE" "$BS_GL_RNG_ACTIVE" \
                "$BS_GL_P2_CUR_RAW" "$BS_GL_P2_RNG_RAW" \
                "$WORK/bootstrap-gl-p2-cur.jsonl" "$WORK/bootstrap-gl-p2-rng.jsonl" \
                "$BS_SUPPRESSED" <<'PY' 2>/dev/null
from collections import Counter
import json, os, sys
p1_cur, p1_rng, p2_cur_raw, p2_rng_raw, out_cur, out_rng, sup_p = sys.argv[1:8]

def norm_path(p):
    p = (p or "").replace("\\", "/")
    return p[2:] if p.startswith("./") else p

def load_jsonl(path):
    out = []
    if not os.path.exists(path):
        return out
    with open(path) as fh:
        for ln in fh:
            ln = ln.strip()
            if ln:
                out.append(json.loads(ln))
    return out

def load_p2_keys(path, is_range):
    with open(path) as fh:
        data = json.load(fh)
    if not isinstance(data, list) or not all(isinstance(x, dict) for x in data):
        sys.exit(2)
    counts = Counter()
    for leak in data:
        commit = leak.get("Commit") or ""
        rule = leak.get("RuleID") or "unknown"
        file_p = norm_path(leak.get("File"))
        line = leak.get("StartLine") or 0
        if is_range:
            fp = leak.get("Fingerprint") or (f"{commit}:{file_p}:{rule}:{line}" if commit else f"{file_p}:{rule}:{line}")
        else:
            fp = leak.get("Fingerprint") or f"{file_p}:{rule}:{line}"
        counts[(rule, file_p, line, fp)] += 1
    return counts

try:
    keep_cur = load_p2_keys(p2_cur_raw, False)
    keep_rng = load_p2_keys(p2_rng_raw, True)
except (OSError, ValueError):
    sys.exit(2)

suppressed = []
def filter_pass(p1_path, out_path, keep):
    with open(out_path, "w") as out:
        for f in load_jsonl(p1_path):
            k = (f.get("rule", ""), f.get("file", ""), f.get("line", 0), f.get("fingerprint", ""))
            if keep[k] > 0:
                keep[k] -= 1
                out.write(json.dumps(f, ensure_ascii=False) + "\n")
            else:
                f["suppressed_by"] = "head .gitleaks.toml narrow allowlist"
                suppressed.append(f)

filter_pass(p1_cur, out_cur, keep_cur)
filter_pass(p1_rng, out_rng, keep_rng)
if suppressed:
    seen_sup = set()
    with open(sup_p, "a") as out:
        for f in suppressed:
            fp = f.get("fingerprint") or ""
            sk = (f.get("tool", ""), f.get("rule", ""), f.get("file", ""), f.get("line", 0), fp)
            if sk in seen_sup:
                continue
            seen_sup.add(sk)
            f["matched_identity"] = fp or f"{f.get('tool', '')}/{f.get('rule', '')} @ {f.get('file', '')}:{f.get('line', 0)}"
            out.write(json.dumps(f, ensure_ascii=False) + "\n")
open(os.environ["SG_PARSE_DONE"], "w").close()
PY
              if [ "$?" -eq 0 ] && [ -f "$WORK/bootstrap-gl-p2.done" ]; then
                BS_GL_CUR_ACTIVE="$WORK/bootstrap-gl-p2-cur.jsonl"
                BS_GL_RNG_ACTIVE="$WORK/bootstrap-gl-p2-rng.jsonl"
              else
                printf 'security-gate: head .gitleaks.toml narrow allowlist re-scan could not be parsed; keeping base-config findings\n'
              fi ;;
            *)
              printf 'security-gate: head .gitleaks.toml narrow allowlist re-scan failed; keeping base-config findings\n' ;;
          esac
        fi
      fi
    fi
    # Preserve individual current-tree and range-history Gitleaks occurrences
    # with their exact fingerprints so filtering happens BEFORE any grouping.
    "$PYTHON3_BIN" -I - "$BS_GL_CUR_ACTIVE" "$BS_GL_RNG_ACTIVE" >"$BS_GITLEAKS_OUT" 2>/dev/null <<'PY' || BS_GITLEAKS_RC=2
import json, os, sys
seen = set()
for path in sys.argv[1:3]:
    if not os.path.exists(path):
        continue
    with open(path) as fh:
        for ln in fh:
            ln = ln.strip()
            if not ln:
                continue
            f = json.loads(ln)
            key = (f.get("rule", ""), f.get("file", ""), f.get("line", 0), f.get("fingerprint") or "")
            if key in seen:
                continue
            seen.add(key)
            print(json.dumps(f, ensure_ascii=False))
PY
  fi
  if [ -s "$WORK/bootstrap-gitleaks.err" ]; then
    cat "$WORK/bootstrap-gitleaks.err" >&2
  fi

  # Restore trusted base .semgrepignore (if any) into BS_HEAD_DIR before Semgrep.
  if base_has .semgrepignore; then
    base_copy .semgrepignore "$BS_HEAD_DIR/.semgrepignore"
  fi

  # --- Bootstrap ShellCheck (opt-in / shell-tooling) ------------------------
  BS_SHELLCHECK_RC=0
  BS_SHELL_SCOPE=""
  if [ "$BS_SHELLCHECK_ENABLED" = true ]; then
    BS_SC_LIST="$WORK/bootstrap-shellcheck.files"
    rm -f "$BS_SC_LIST" "$WORK/bootstrap-sc-enum.done" "$WORK/bootstrap-semgrep.shell-scope"
    _sg_sc_enum_rc=0
    SG_PARSE_DONE="$WORK/bootstrap-sc-enum.done" "$PYTHON3_BIN" -I - "$BS_HEAD_DIR" "$WORK/bootstrap-tracked.list" "$BS_SC_LIST" <<'PY' 2>/dev/null || _sg_sc_enum_rc=$?
import os, re, sys
root, tracked_p, out_p = sys.argv[1:4]
excluded_dirs = {"node_modules", ".next", "dist", "build", ".turbo", "test-results", "coverage", "audits", "playwright-report", ".git"}
shebang_re = re.compile(rb"^#![ \t]*([^\r\n]+)")

def is_shell_shebang(full):
    try:
        with open(full, "rb") as fh:
            head = fh.read(256)
    except OSError:
        return False
    m = shebang_re.match(head)
    if not m:
        return False
    parts = m.group(1).split()
    if not parts:
        return False
    interp = os.path.basename(parts[0])
    if interp == b"env":
        interp = b""
        for tok in parts[1:]:
            if not tok.startswith(b"-"):
                interp = os.path.basename(tok)
                break
    return interp in (b"sh", b"bash", b"dash", b"ksh")

rels = []
if not os.path.isfile(tracked_p):
    sys.exit(2)
if os.path.getsize(tracked_p) > 0:
    with open(tracked_p, "rb") as fh:
        for raw in fh.read().split(b"\0"):
            if raw:
                rels.append(os.fsdecode(raw))
kept = []
for rel in sorted(set(rels)):
    parts = rel.split(os.sep)
    if any(p in excluded_dirs for p in parts[:-1]):
        continue
    full = os.path.join(root, rel)
    if not os.path.isfile(full) or os.path.islink(full):
        continue
    base = os.path.basename(rel)
    if base.endswith((".sh", ".bash")):
        kept.append(rel)
    elif "." not in base and is_shell_shebang(full):
        kept.append(rel)
with open(out_p, "wb") as fh:
    for rel in kept:
        fh.write(os.fsencode(rel) + b"\0")
open(os.environ["SG_PARSE_DONE"], "w").close()
PY
    if [ "$_sg_sc_enum_rc" -ne 0 ] || [ ! -f "$WORK/bootstrap-sc-enum.done" ] || [ ! -f "$BS_SC_LIST" ]; then
      echo "shellcheck did not complete: failed to enumerate shell files" > "$WORK/bootstrap-shellcheck.err"
      BS_SHELLCHECK_RC=2
    else
      : > "$WORK/bootstrap-semgrep.shell-scope"
      BS_SHELL_FILES=()
      while IFS= read -r -d '' _sg_sf; do
        [ -z "$_sg_sf" ] && continue
        _sg_excl=false
        for _sg_glob in ${BS_SHELLCHECK_EXCLUDE_GLOBS[@]+"${BS_SHELLCHECK_EXCLUDE_GLOBS[@]}"}; do
          # shellcheck disable=SC2254  # config value is a glob pattern by design
          case "$_sg_sf" in $_sg_glob) _sg_excl=true; break ;; esac
        done
        if [ "$_sg_excl" = false ]; then
          BS_SHELL_FILES+=("$BS_HEAD_DIR/$_sg_sf")
          printf '%s\0' "$BS_HEAD_DIR/$_sg_sf" >> "$WORK/bootstrap-semgrep.shell-scope"
        fi
      done < "$BS_SC_LIST"
      if [ -z "$SHELLCHECK_BIN" ]; then
        echo "shellcheck did not complete: binary not installed" > "$WORK/bootstrap-shellcheck.err"
        BS_SHELLCHECK_RC=2
      elif [ "${#BS_SHELL_FILES[@]}" -eq 0 ]; then
        # Validated empty shell scope: write explicit empty findings stream.
        : > "$BS_SHELLCHECK_OUT"
      else
        sc_index=0
        sc_pids=()
        for _sg_sf in "${BS_SHELL_FILES[@]}"; do
          if [ "${#sc_pids[@]}" -ge 4 ]; then
            wait "${sc_pids[0]}" || true
            sc_pids=(${sc_pids[@]+"${sc_pids[@]:1}"})
          fi
          (
            "$SHELLCHECK_BIN" --severity=warning --format=json "$_sg_sf" >"$WORK/bs-sc.raw.$sc_index.json" 2>/dev/null
            printf '%s\n' "$?" >"$WORK/bs-sc.rc.$sc_index"
          ) &
          sc_pids+=("$!")
          sc_index=$((sc_index + 1))
        done
        wait || true
        BS_SC_RAWS=()
        BS_SC_SCAN_RC=0
        sc_index=0
        while [ "$sc_index" -lt "${#BS_SHELL_FILES[@]}" ]; do
          BS_SC_RAWS+=("$WORK/bs-sc.raw.$sc_index.json")
          _sc_rc=missing
          [ ! -f "$WORK/bs-sc.rc.$sc_index" ] || IFS= read -r _sc_rc < "$WORK/bs-sc.rc.$sc_index" || _sc_rc=missing
          case "$_sc_rc" in
            0) ;;
            1) [ "$BS_SC_SCAN_RC" != 0 ] || BS_SC_SCAN_RC=1 ;;
            *) case "$BS_SC_SCAN_RC" in 0|1) BS_SC_SCAN_RC="$_sc_rc" ;; esac ;;
          esac
          sc_index=$((sc_index + 1))
        done
        case "$BS_SC_SCAN_RC" in
          0|1)
            if ! "$PYTHON3_BIN" -I - "$BS_HEAD_DIR" "${BS_SC_RAWS[@]}" > "$BS_SHELLCHECK_OUT" 2>/dev/null <<'SCPY'
import json, os, sys
root = os.path.abspath(sys.argv[1])
sev_map = {"error": "high", "warning": "medium", "info": "low", "style": "low"}
data = []
for raw in sys.argv[2:]:
    try:
        with open(raw) as fh: part = json.load(fh)
    except (OSError, ValueError):
        sys.exit(2)
    if not isinstance(part, list) or not all(isinstance(r, dict) for r in part):
        sys.exit(2)
    data.extend(part)
for i, r in enumerate(data, 1):
    path = r.get("file") or ""
    if path.startswith(root + os.sep): path = path[len(root) + 1:]
    print(json.dumps({
        "id": f"shellcheck-{i:04d}",
        "tool": "shellcheck",
        "rule": f"SC{r.get('code', 0)}",
        "severity": sev_map.get((r.get("level") or "").lower(), "low"),
        "file": path,
        "line": r.get("line", 0),
        "message": (r.get("message") or "")[:280],
    }, ensure_ascii=False))
SCPY
            then
              echo "shellcheck did not complete: missing or malformed JSON" > "$WORK/bootstrap-shellcheck.err"
              rm -f "$BS_SHELLCHECK_OUT"
              BS_SHELLCHECK_RC=2
            fi ;;
          *)
            echo "shellcheck did not complete: scanner exit $BS_SC_SCAN_RC" > "$WORK/bootstrap-shellcheck.err"
            rm -f "$BS_SHELLCHECK_OUT"
            BS_SHELLCHECK_RC=2 ;;
        esac
      fi
    fi
    builtin unset _sg_sc_enum_rc
    if [ -s "$WORK/bootstrap-shellcheck.err" ]; then
      cat "$WORK/bootstrap-shellcheck.err" >&2
    fi
    if [ "$BS_SHELLCHECK_RC" -eq 0 ] && [ -s "$WORK/bootstrap-semgrep.shell-scope" ]; then
      BS_SHELL_SCOPE="$WORK/bootstrap-semgrep.shell-scope"
    fi
  fi

  # --- Bootstrap Semgrep (full tree of RANGE_HEAD, profile rules) -----------
  BS_SEMGREP_RC=0
  BS_SEMGREP_ARGS=("$BS_HEAD_DIR" "$PROFILE" "$BS_SEMGREP_OUT" --timeout "$SEMGREP_RULE_TIMEOUT" --no-git-ignore --changed-paths "$WORK/range-paths.z")
  [ -z "$BS_SHELL_SCOPE" ] || BS_SEMGREP_ARGS+=(--shell-scope "$BS_SHELL_SCOPE")
  "$SG_BASH" -p "$SKILL_DIR/scripts/lib/semgrep.sh" "${BS_SEMGREP_ARGS[@]}" 2>"$WORK/bootstrap-semgrep.err" || BS_SEMGREP_RC=$?
  if [ -s "$WORK/bootstrap-semgrep.err" ]; then
    cat "$WORK/bootstrap-semgrep.err" >&2
  fi

  # --- Bootstrap OSV-scanner (full baseline mode, base config) --------------
  # Stage the exact RANGE_HEAD tracked blobs into an isolated throwaway git
  # index inside BS_HEAD_DIR (unsetting all inherited GIT_* repository/index
  # vars so a caller's GIT_INDEX_FILE can never be touched) and pass --tracked
  # unconditionally (including the empty-manifest case).
  BS_OSV_RC=0
  if (
    builtin unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR \
      GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES
    git -C "$BS_HEAD_DIR" init -q 2>/dev/null \
      && { [ ! -s "$WORK/bootstrap-tracked.list" ] \
           || git -C "$BS_HEAD_DIR" add -f --pathspec-from-file="$WORK/bootstrap-tracked.list" --pathspec-file-nul 2>/dev/null; }
  ); then
    BS_OSV_ARGS=("$BS_HEAD_DIR" "$BS_OSV_OUT" --status "$WORK/bootstrap-osv.status" --config "$OSV_CONFIG_FILE" --tracked "$WORK/bootstrap-tracked.list")
    (
      builtin unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR \
        GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES
      "$SG_BASH" -p "$SKILL_DIR/scripts/lib/osv.sh" "${BS_OSV_ARGS[@]}"
    ) 2>"$WORK/bootstrap-osv.err" || BS_OSV_RC=$?
  else
    echo "osv-scanner did not complete: could not index materialized range head" > "$WORK/bootstrap-osv.err"
    BS_OSV_RC=2
  fi
  if [ -s "$WORK/bootstrap-osv.err" ]; then
    cat "$WORK/bootstrap-osv.err" >&2
  fi
  if [ "$BS_OSV_RC" -eq 3 ] && [ "$(cat "$WORK/bootstrap-osv.status" 2>/dev/null)" = "osv-scanner: ran=1 exit=128 parsed=0 scanned=0
osv-scanner: not-applicable: scanner found no package sources and scanned nothing" ]; then
    BS_OSV_RC=not-applicable
  fi

  # --- Bootstrap Garak (web-rag-llm profile only) ---------------------------
  BS_GARAK_RC=0
  BS_GARAK_USED=0
  if [ "$PROFILE" = "web-rag-llm" ]; then
    BS_GARAK_USED=1
    # shellcheck disable=SC2034  # vetted before lib/garak.sh runs
    resolve_engine GARAK_BIN garak
    SECURITY_GATE_GARAK_TARGET="${SECURITY_GATE_GARAK_TARGET:-}" \
    SECURITY_GATE_GARAK_PROBES="${SECURITY_GATE_GARAK_PROBES:-}" \
    SECURITY_GATE_GARAK_TIMEOUT="${SECURITY_GATE_GARAK_TIMEOUT:-}" \
      "$SG_BASH" -p "$SKILL_DIR/scripts/lib/garak.sh" "$PROJECT_DIR" "$BS_GARAK_OUT" 2>"$WORK/bootstrap-garak.err" || BS_GARAK_RC=$?
    if [ -s "$WORK/bootstrap-garak.err" ]; then
      cat "$WORK/bootstrap-garak.err" >&2
    fi
  fi

  # --- Head-supplied .gitleaksignore & head baseline FP dispositions --------
  # Only collected when HEAD_FP_ALLOWED=1 (feature-branch push only; never in
  # merge mode). Head baseline entries with triage != "dropped" (kept,
  # no-llm-pass, untriaged) are NEVER used.
  BS_HEAD_GL_IGNORE=""
  BS_HEAD_BASELINE=""
  BS_HEAD_BASELINE_NAME=""
  if [ "$HEAD_FP_ALLOWED" -eq 1 ]; then
    if git -C "$PROJECT_DIR" cat-file -e "$RANGE_HEAD:.gitleaksignore" 2>/dev/null \
       && ! git -C "$PROJECT_DIR" diff --quiet "$RANGE_BASE" "$RANGE_HEAD" -- .gitleaksignore 2>/dev/null; then
      if git -C "$PROJECT_DIR" show "$RANGE_HEAD:.gitleaksignore" >"$WORK/head-gitleaksignore" 2>/dev/null; then
        BS_HEAD_GL_IGNORE="$WORK/head-gitleaksignore"
      fi
    fi
    _sg_head_ls="$WORK/head-audits.ls"
    _sg_head_baseline=""
    if git -C "$PROJECT_DIR" ls-tree -z --name-only "$RANGE_HEAD" -- "$AUDIT_DIR_REL/" >"$_sg_head_ls" 2>/dev/null; then
      while IFS= builtin read -r -d '' _sg_path; do
        case "${_sg_path##*/}" in *-baseline-"$PROJECT_NAME".json) _sg_head_baseline="$_sg_path" ;; esac
      done < "$_sg_head_ls"
    fi
    if [ -n "$_sg_head_baseline" ]; then
      if git -C "$PROJECT_DIR" show "$RANGE_HEAD:$_sg_head_baseline" >"$WORK/head-baseline.json" 2>/dev/null; then
        BS_HEAD_BASELINE="$WORK/head-baseline.json"
        BS_HEAD_BASELINE_NAME="${_sg_head_baseline##*/}"
      fi
    fi
    builtin unset _sg_head_ls _sg_head_baseline _sg_path
  fi

  # --- Aggregate engines, completeness & head FP suppressions ---------------
  BS_ENGINES=(semgrep "$BS_SEMGREP_RC" "$BS_SEMGREP_OUT" "$WORK/bootstrap-semgrep.err"
              osv-scanner "$BS_OSV_RC" "$BS_OSV_OUT" "$WORK/bootstrap-osv.err"
              gitleaks "$BS_GITLEAKS_RC" "$BS_GITLEAKS_OUT" "$WORK/bootstrap-gitleaks.err")
  [ "$BS_SHELLCHECK_ENABLED" = true ] && BS_ENGINES+=(shellcheck "$BS_SHELLCHECK_RC" "$BS_SHELLCHECK_OUT" "$WORK/bootstrap-shellcheck.err")
  [ "$BS_GARAK_USED" = "1" ] && BS_ENGINES+=(garak "$BS_GARAK_RC" "$BS_GARAK_OUT" "$WORK/bootstrap-garak.err")

  BS_RECORD="$WORK/bootstrap-record.json"
  BS_ACTIVE="$WORK/bootstrap-active.jsonl"
  BS_VERDICT_ENV="$WORK/bootstrap-verdict.env"
  SG_PARSE_DONE="$WORK/bootstrap-agg.done" "$PYTHON3_BIN" -I - \
    "$PROFILE" "$BS_RECORD" "$BS_ACTIVE" "$BS_SUPPRESSED" "$BS_VERDICT_ENV" \
    "$BS_HEAD_GL_IGNORE" "$BS_HEAD_BASELINE" "$BS_HEAD_BASELINE_NAME" "${BS_ENGINES[@]}" <<'PY' 2>/dev/null
import json, os, re, sys

profile, rec_p, active_p, sup_p, env_p, head_ig_p, head_bl_p, head_bl_name = sys.argv[1:9]
args = sys.argv[9:]


def reason(err_p, prefix, limit=200):
    found = ""
    try:
        with open(err_p, encoding="utf-8", errors="replace") as fh:
            for ln in fh:
                if ln.startswith(prefix):
                    found = ln[len(prefix):].strip()[:limit]
    except OSError:
        pass
    return found


engines = {}
findings = []
for name, rc, out_p, err_p in zip(args[0::4], args[1::4], args[2::4], args[3::4]):
    if rc == "not-applicable":
        engines[name] = {"status": "not_applicable", "exit": 3,
                         "detail": reason(err_p, f"{name}: not applicable: ") or "nothing to scan"}
        continue
    engine = {"status": "ok", "exit": int(rc)}
    parsed_rows = []
    if engine["exit"] != 0:
        engine["status"] = "failed"
        detail = reason(err_p, f"{name} did not complete: ", None if name == "semgrep" else 200)
        if detail:
            engine["detail"] = detail
    elif not os.path.isfile(out_p):
        engine.update(status="invalid_output", detail="no output file")
    else:
        with open(out_p, encoding="utf-8", errors="replace") as fh:
            for n, ln in enumerate(fh, 1):
                if not ln.strip():
                    continue
                try:
                    row = json.loads(ln)
                except json.JSONDecodeError:
                    row = None
                if not isinstance(row, dict) or not isinstance(row.get("id"), str):
                    engine.update(status="invalid_output", detail=f"line {n} is not a finding object")
                    parsed_rows = []
                    break
                parsed_rows.append(row)
    if name == "semgrep":
        bundle_notice = "PartialParsing skipped (minified/generated bundle): "
        waived = reason(err_p, "semgrep: " + bundle_notice, None)
        if waived:
            engine["notice"] = bundle_notice + waived
        untouched_warn = "PartialParsing warning (untouched by PR): "
        untouched = reason(err_p, "semgrep: " + untouched_warn, None)
        if untouched:
            engine["warning"] = untouched_warn + untouched
    engines[name] = engine
    findings.extend(parsed_rows)

partial = [n for n, e in engines.items() if e.get("notice")]
complete = all(e["status"] in ("ok", "not_applicable") for e in engines.values()) and not partial
with open(rec_p, "w") as fh:
    json.dump({"profile": profile, "complete": complete, "engines": engines}, fh)

# Exact head .gitleaksignore fingerprints (3-part file:rule:line or 4-part commit:file:rule:line).
ig_fps = set()
commit_re = re.compile(r"^[0-9a-fA-F]{7,64}$")
if head_ig_p and os.path.isfile(head_ig_p):
    try:
        with open(head_ig_p, encoding="utf-8", errors="replace") as fh:
            for raw_ln in fh:
                ln = raw_ln.strip()
                if not ln or ln.startswith("#"):
                    continue
                parts = ln.split(":")
                if len(parts) == 3 and parts[0] and parts[1] and parts[2].isdigit() and int(parts[2]) >= 1:
                    ig_fps.add(ln)
                elif len(parts) == 4 and commit_re.fullmatch(parts[0]) and parts[1] and parts[2] and parts[3].isdigit() and int(parts[3]) >= 1:
                    ig_fps.add(ln)
    except OSError:
        pass

# Explicit head baseline false-positive dispositions ONLY (triage == "dropped"
# with a non-empty triage_reason). Entries with triage == "kept",
# "no-llm-pass", or missing triage are NEVER trusted for dedupe. Store all
# dispositions per (tool, rule, file, line) so distinct fingerprints never
# overwrite each other.
fp_dispositions = {}
if head_bl_p and os.path.isfile(head_bl_p):
    try:
        with open(head_bl_p, encoding="utf-8") as fh:
            doc = json.load(fh)
        if isinstance(doc, dict) and isinstance(doc.get("findings"), list):
            for item in doc["findings"]:
                if not isinstance(item, dict):
                    continue
                if item.get("triage") != "dropped":
                    continue
                tr = item.get("triage_reason")
                if not isinstance(tr, str) or not tr.strip():
                    continue
                tool = item.get("tool")
                rule = item.get("rule")
                file_p = item.get("file")
                line = item.get("line")
                if not all(isinstance(x, str) and x for x in (tool, rule, file_p)):
                    continue
                if isinstance(line, bool) or not isinstance(line, int):
                    continue
                if (tool == "osv" and line < 0) or (tool != "osv" and line < 1):
                    continue
                raw_fp = item.get("fingerprint")
                if raw_fp is not None and not isinstance(raw_fp, str):
                    continue
                fp_dispositions.setdefault((tool, rule, file_p, line), []).append((
                    (raw_fp or "").strip(),
                    tr.strip()[:160],
                ))
    except (OSError, ValueError):
        pass

# Filter individual occurrences BEFORE any grouping, requiring exact unambiguous
# identity:
# - .gitleaksignore matches only an occurrence whose exact single fingerprint is
#   present in ig_fps (never suppressing sibling commits or current-tree hits).
# - Head baseline FP dispositions match an occurrence with a fingerprint ONLY on
#   exact fingerprint equality (non-empty == non-empty), and an occurrence
#   without a fingerprint ONLY when the disposition also specifies no fingerprint.
active = []
seen_active = set()
new_suppressed = []
for f in findings:
    tool = f.get("tool", "")
    rule = f.get("rule", "")
    file_p = f.get("file", "")
    line = f.get("line", 0)
    occ_fp = f.get("fingerprint") or ""
    if not isinstance(occ_fp, str):
        occ_fp = ""
    if tool == "gitleaks" and ig_fps and occ_fp and occ_fp in ig_fps:
        f["suppressed_by"] = "head .gitleaksignore fingerprint"
        f["matched_identity"] = occ_fp
        new_suppressed.append(f)
        continue
    matched_disp = None
    for disp_fp, disp_reason in fp_dispositions.get((tool, rule, file_p, line), ()):
        if occ_fp:
            if disp_fp and disp_fp == occ_fp:
                matched_disp = (disp_fp, disp_reason)
                break
        else:
            if not disp_fp:
                matched_disp = ("", disp_reason)
                break
    if matched_disp is not None:
        disp_fp, disp_reason = matched_disp
        f["suppressed_by"] = f"head baseline FP disposition ({head_bl_name}: {disp_reason})"
        f["matched_identity"] = occ_fp if occ_fp else f"{tool}/{rule} @ {file_p}:{line}"
        new_suppressed.append(f)
        continue
    ak = (tool, rule, file_p, line, occ_fp)
    if ak not in seen_active:
        seen_active.add(ak)
        active.append(f)

with open(active_p, "w") as out:
    for f in active:
        out.write(json.dumps(f, ensure_ascii=False) + "\n")
if new_suppressed:
    with open(sup_p, "a") as out:
        for f in new_suppressed:
            out.write(json.dumps(f, ensure_ascii=False) + "\n")

def engine_ok(name):
    e = engines.get(name)
    return bool(e and e.get("status") in ("ok", "not_applicable") and not e.get("notice"))

sast_w = "pass" if engine_ok("semgrep") and (not ("shellcheck" in engines) or engine_ok("shellcheck")) else "fail"
deps_w = "pass" if engine_ok("osv-scanner") else "fail"
secrets_w = "pass" if engine_ok("gitleaks") else "fail"
stack_w = "na" if "garak" not in engines else ("pass" if engine_ok("garak") else "fail")

for f in active:
    tool = f.get("tool", "")
    sev = f.get("severity", "")
    if not tool or not sev:
        sast_w = deps_w = secrets_w = "fail"
        if stack_w != "na":
            stack_w = "fail"
        continue
    worst = "fail" if sev in ("critical", "high") else "warn"
    if tool in ("semgrep", "shellcheck"):
        if worst == "fail":
            sast_w = "fail"
        elif worst == "warn" and sast_w == "pass":
            sast_w = "warn"
    elif tool == "osv":
        if worst == "fail":
            deps_w = "fail"
        elif worst == "warn" and deps_w == "pass":
            deps_w = "warn"
    elif tool == "gitleaks":
        secrets_w = "fail"
    elif tool == "garak":
        if worst == "fail":
            stack_w = "fail"
        elif worst == "warn" and stack_w == "pass":
            stack_w = "warn"

with open(env_p, "w") as out:
    out.write(f"{sast_w}\t{deps_w}\t{secrets_w}\t{stack_w}\n")
open(os.environ["SG_PARSE_DONE"], "w").close()
PY

  SAST_WORST="fail"; DEPS_WORST="fail"; SECRETS_WORST="fail"; STACK_WORST="na"
  [ "$BS_GARAK_USED" != "1" ] || STACK_WORST="fail"
  if [ -f "$WORK/bootstrap-agg.done" ] && [ -f "$BS_VERDICT_ENV" ]; then
    IFS=$'\t' read -r SAST_WORST DEPS_WORST SECRETS_WORST STACK_WORST < "$BS_VERDICT_ENV"
  else
    printf 'security-gate: bootstrap aggregation did not complete; no verdict can be trusted\n'
  fi

  BASELINE_STATE=""
  _sg_state="$("$PYTHON3_BIN" -I "$SKILL_DIR/scripts/lib/baseline_state.py" --bootstrap "$BS_RECORD" "$BS_LABEL" 2>/dev/null)" \
    && BASELINE_STATE="${_sg_state%%$'\t'*}" && BASELINE_RECEIPT="${_sg_state#*$'\t'}"
  case "$BASELINE_STATE" in
    complete|incomplete:*) ;;
    *) BASELINE_STATE="unreadable"; BASELINE_RECEIPT="❌ bootstrap unreadable — $BS_LABEL" ;;
  esac
  builtin unset _sg_state

  BS_NOTICE_FAILED=0
  if [ -s "$BS_SUPPRESSED" ]; then
    BS_NOTICE_OUT="$WORK/bootstrap-notice.txt"
    BS_NOTICE_COUNT="$WORK/bootstrap-notice.count"
    rm -f "$BS_NOTICE_OUT" "$BS_NOTICE_COUNT" "$WORK/bootstrap-notice.done"
    _sg_notice_rc=0
    SG_PARSE_DONE="$WORK/bootstrap-notice.done" "$PYTHON3_BIN" -I - \
      "$BS_SUPPRESSED" "$RANGE_HEAD" "$BS_NOTICE_OUT" "$BS_NOTICE_COUNT" <<'PY' || _sg_notice_rc=$?
import json, os, sys
sup_p, head, out_p, count_p = sys.argv[1:5]
rows = []
with open(sup_p) as fh:
    for ln in fh:
        ln = ln.strip()
        if ln:
            rows.append(json.loads(ln))
lines = []
emitted = 0
if rows:
    lines.append(f"security-gate: NOTICE: bootstrap suppressed {len(rows)} finding(s) via head-supplied false-positive config; merge requires gate-config-approved: {head}")
    for f in rows:
        loc = f.get("file") or "(no path)"
        if f.get("line"):
            loc += f":{f['line']}"
        by = f.get("suppressed_by") or "head false-positive config"
        ident = f.get("matched_identity") or f.get("fingerprint") or f"{f.get('tool','')}/{f.get('rule','')} @ {loc}"
        lines.append(f"security-gate: NOTICE:   suppressed {f.get('tool','')}/{f.get('rule','')} @ {loc} (via {by}) [identity: {ident}]")
        emitted += 1
with open(out_p, "w") as out:
    for ln in lines:
        out.write(ln + "\n")
with open(count_p, "w") as out:
    out.write(f"{len(rows)}\t{emitted}\n")
open(os.environ["SG_PARSE_DONE"], "w").close()
PY
    if [ "$_sg_notice_rc" -ne 0 ] || [ ! -f "$WORK/bootstrap-notice.done" ] || [ ! -f "$BS_NOTICE_OUT" ] || [ ! -f "$BS_NOTICE_COUNT" ]; then
      BS_NOTICE_FAILED=1
    else
      IFS=$'\t' read -r _sg_sup_total _sg_sup_emitted < "$BS_NOTICE_COUNT" || BS_NOTICE_FAILED=1
      _sg_sup_lines="$(grep -c '^security-gate: NOTICE:   suppressed ' "$BS_NOTICE_OUT" 2>/dev/null || printf '0')"
      if [ "$BS_NOTICE_FAILED" -eq 0 ] \
         && [ -n "${_sg_sup_total:-}" ] && [ "${_sg_sup_total:-0}" -gt 0 ] \
         && [ "$_sg_sup_total" = "${_sg_sup_emitted:-}" ] \
         && [ "$_sg_sup_total" = "$_sg_sup_lines" ]; then
        cat "$BS_NOTICE_OUT" || BS_NOTICE_FAILED=1
      else
        BS_NOTICE_FAILED=1
      fi
      builtin unset _sg_sup_total _sg_sup_emitted _sg_sup_lines
    fi
    builtin unset _sg_notice_rc
    if [ "$BS_NOTICE_FAILED" -ne 0 ]; then
      printf 'security-gate: bootstrap suppression NOTICE rendering failed; refusing to suppress findings without disclosure\n' >&2
    fi
  fi

  if [ "${BS_HEAD_GL_REJECTED:-0}" -ne 0 ]; then
    SECRETS_WORST="fail"
  fi
  if [ "$BS_NOTICE_FAILED" -ne 0 ]; then
    SECRETS_WORST="fail"
  fi

  glyph() {
    case "$1" in
      pass) printf "✅ pass" ;;
      warn) printf "⚠️  warn" ;;
      fail) printf "❌ fail" ;;
      na)   printf "➖ n/a" ;;
    esac
  }

  OVERALL="MERGEABLE"
  if [ "$SAST_WORST" = "warn" ] || [ "$DEPS_WORST" = "warn" ] || [ "$SECRETS_WORST" = "warn" ] || [ "$STACK_WORST" = "warn" ]; then
    OVERALL="NEEDS CHANGES"
  fi
  if [ "$SAST_WORST" = "fail" ] || [ "$DEPS_WORST" = "fail" ] || [ "$SECRETS_WORST" = "fail" ] || [ "$STACK_WORST" = "fail" ]; then
    OVERALL="BLOCKED"
  fi
  case "$BASELINE_STATE" in
    complete) ;;
    incomplete:*)
      printf 'security-gate: bootstrap scan is incomplete (%s): every profile engine must complete before bootstrap can pass.\n' \
        "${BASELINE_STATE#incomplete: }"
      OVERALL="BLOCKED" ;;
    *)
      printf 'security-gate: bootstrap scan completeness could not be verified; refusing to pass\n'
      OVERALL="BLOCKED" ;;
  esac
  apply_config_block

  print_verdict "$(glyph "$SAST_WORST")" "$(glyph "$DEPS_WORST")" "$(glyph "$SECRETS_WORST")" "$OVERALL" "$(glyph "$STACK_WORST")"

  if [ -s "$BS_ACTIVE" ]; then
    printf "## Findings (bootstrap full scan)\n\n"
    printf "_Mode:     bootstrap (no base baseline; full scan of \`%s\`)_\n\n" "${RANGE_HEAD:0:12}"
    printf "_Range:    \`%s\`_\n\n" "$RANGE"
    "$PYTHON3_BIN" -I - "$BS_ACTIVE" <<'PY'
import json, sys
with open(sys.argv[1]) as fh:
    for ln in fh:
        ln = ln.strip()
        if not ln:
            continue
        f = json.loads(ln)
        loc = f.get("file", "(no path)")
        line = f.get("line")
        if line:
            loc += ":" + str(line)
        print("- **" + f.get("severity", "") + "** `" + f.get("tool", "") + "/" + f.get("rule", "") + "` @ `" + loc + "` — " + f.get("message", ""))
PY
    printf "\n"
  fi

  case "$OVERALL" in
    MERGEABLE)        exit 0 ;;
    "NEEDS CHANGES")  exit 2 ;;
    BLOCKED)          exit 1 ;;
  esac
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
git -C "$PROJECT_DIR" -c core.quotePath=false diff -z --name-only --diff-filter=ACMRT \
  --ignore-submodules=none "$RANGE" >"$CHANGED_LIST" 2>"$CHANGED_ERR"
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

# Without a limit semgrep starts 0.85 workers per processor, next to the four
# ShellChecks here and whatever else the machine runs. Its per-rule limit
# is wall time, so crowded workers time out on rules that take seconds alone.
# 138 files, 14 processors, load 42 to 98, three runs each: 2 workers took a
# median 43 s with no timeout, 4 took 50 s with none, 12 took 110 s and timed
# out in all three runs.
SEMGREP_JOBS=2
# On small ranges (at most this many in-scope head files), start the base scan
# beside the head scan, as 1.10.0 did. Running them one after the other roughly
# doubles wall time when the head needs the base, while skipping the base on
# small ranges saves very few file scans. Larger ranges stay head-first.
SEMGREP_PARALLEL_BASE_MAX=8

# Whole seconds per scanner, load and processor count, for the "Scan cost:" row.
# Information only: nothing below reads them to decide a verdict. A stage that
# did not run stays "-". The 1-minute load comes from the vetted python3.
COST_SEMGREP=-; COST_RESCAN=-; COST_BASE=-; COST_SHELLCHECK=-; COST_OSV=-; COST_GITLEAKS=-
SEMGREP_TIMED_OUT=0; SEMGREP_RESCUED=0
machine_load() {
  "$PYTHON3_BIN" -I -c 'import os; print("%.1f/%d" % (os.getloadavg()[0], os.cpu_count() or 1))' 2>/dev/null \
    || printf 'unknown'
}
read_cost() {
  local value=-
  [ ! -f "$2" ] || IFS= read -r value < "$2" || value=-
  builtin printf -v "$1" '%s' "$value"
}
LOAD_START="$(machine_load)"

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

# Helper that runs a scanner command in its own process group so stopping an
# unnecessary base scan, handling a signal, or losing the gate to SIGKILL
# terminates the scanner's entire process tree cleanly before exit.
cat > "$WORK/run-pgrp.py" <<'PY'
import os, select, signal, subprocess, sys, time


def pgrp_alive(pgid):
    try:
        os.killpg(pgid, 0)
        return True
    except PermissionError:
        return True
    except OSError:
        return False


def drain(fd):
    try:
        while os.read(fd, 64):
            pass
    except OSError:
        pass


def main():
    ppid = int(sys.argv[1])
    work_dir, out_p, rc_p, sec_p = sys.argv[2:6]
    cmd = sys.argv[6:]
    os.setpgrp()
    t0 = time.monotonic()
    env = dict(os.environ)
    # A stopped scanner leaves its own temp files behind; keep them in $WORK.
    env["TMPDIR"] = os.path.join(os.path.dirname(os.path.abspath(__file__)), "scan-tmp")
    os.makedirs(env["TMPDIR"], exist_ok=True)
    if work_dir:
        os.chdir(work_dir)
        env["PWD"] = os.path.abspath(work_dir)

    r_fd, w_fd = os.pipe()
    os.set_blocking(r_fd, False)
    os.set_blocking(w_fd, False)
    signal.set_wakeup_fd(w_fd, warn_on_full_buffer=False)

    stop_sig = 0

    def on_stop(signum, _frame):
        nonlocal stop_sig
        if not stop_sig:
            stop_sig = signum

    stop_sigs = (signal.SIGTERM, signal.SIGINT, signal.SIGHUP, signal.SIGQUIT)
    for sig in stop_sigs:
        signal.signal(sig, on_stop)
    signal.signal(signal.SIGCHLD, lambda *_: None)

    if stop_sig or os.getppid() != ppid:
        os._exit(128 + (stop_sig or signal.SIGTERM))

    out_fh = open(out_p, "wb") if out_p else open(os.devnull, "wb")
    err_fh = open(os.devnull, "wb")
    try:
        try:
            proc = subprocess.Popen(
                cmd, stdout=out_fh, stderr=err_fh, env=env, preexec_fn=os.setpgrp,
            )
        except PermissionError:
            rc = 126
        except OSError:
            rc = 127
        else:
            cpgid = proc.pid
            reaped = False

            def wait_gone(timeout):
                nonlocal reaped
                deadline = time.monotonic() + timeout
                while True:
                    if not reaped:
                        try:
                            pid, _ = os.waitpid(proc.pid, os.WNOHANG)
                            if pid:
                                reaped = True
                        except ChildProcessError:
                            reaped = True
                    if reaped and not pgrp_alive(cpgid):
                        return True
                    rem = deadline - time.monotonic()
                    if rem <= 0:
                        return False
                    try:
                        select.select([r_fd], [], [], min(0.01, rem))
                    except InterruptedError:
                        pass
                    drain(r_fd)

            while True:
                pid, status = os.waitpid(proc.pid, os.WNOHANG)
                if pid:
                    reaped = True
                    if os.WIFSIGNALED(status):
                        rc = 128 + os.WTERMSIG(status)
                    elif os.WIFEXITED(status):
                        rc = os.WEXITSTATUS(status)
                    else:
                        rc = 1
                    proc.returncode = rc
                    break
                if stop_sig or os.getppid() != ppid:
                    for sig in stop_sigs:
                        signal.signal(sig, signal.SIG_IGN)
                    try:
                        os.killpg(cpgid, signal.SIGTERM)
                    except OSError:
                        pass
                    if not wait_gone(1.5):
                        try:
                            os.killpg(cpgid, signal.SIGKILL)
                        except OSError:
                            pass
                        wait_gone(1.0)
                    os._exit(128 + (stop_sig or signal.SIGTERM))
                try:
                    select.select([r_fd], [], [], 0.1)
                except InterruptedError:
                    pass
                drain(r_fd)
    finally:
        out_fh.close()
        err_fh.close()
        signal.set_wakeup_fd(-1)
        os.close(r_fd)
        os.close(w_fd)

    if rc_p:
        with open(rc_p, "w") as fh:
            fh.write(f"{rc}\n")
    if sec_p:
        with open(sec_p, "w") as fh:
            fh.write(f"{int(time.monotonic() - t0)}\n")


main()
PY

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
  cat > "$WORK/run-shellcheck.sh" <<'SC_SH'
set -u
sc_bin="$1"; sc_work="$2"; sc_parallel="$3"; shift 3
sc_index=0
sc_pids=()
for f in "$@"; do
  if [ "${#sc_pids[@]}" -ge "$sc_parallel" ]; then
    wait "${sc_pids[0]}"
    sc_pids=(${sc_pids[@]+"${sc_pids[@]:1}"})
  fi
  (
    "$sc_bin" --severity=warning --format=json "$f" >"$sc_work/shellcheck.raw.$sc_index.json" 2>/dev/null
    printf '%s\n' "$?" >"$sc_work/shellcheck.rc.$sc_index"
  ) &
  sc_pids+=("$!")
  sc_index=$((sc_index + 1))
done
wait
SC_SH
  "$PYTHON3_BIN" -I "$WORK/run-pgrp.py" "$$" "" "" "" "$WORK/shellcheck.seconds" \
    "$SG_BASH" -p "$WORK/run-shellcheck.sh" "$SHELLCHECK_BIN" "$WORK" "$SC_PARALLEL" "${SHELL_SCOPE_FILES[@]}" \
    </dev/null >/dev/null 2>&1 &
  SC_PID=$!
fi
# Gitleaks writes only to $WORK/gitleaks.raw.json and reads the immutable base
# config + git dir, so overlap it with semgrep whenever SAST files will run.
if [ "${#SCOPE_FILES[@]}" -gt 0 ] && [ -n "$SEMGREP_BIN" ] && [ -n "$GITLEAKS_BIN" ]; then
  "$PYTHON3_BIN" -I "$WORK/run-pgrp.py" "$$" "" "" "$WORK/gitleaks.rc" "$WORK/gitleaks.seconds" \
    "$GITLEAKS_BIN" detect \
      --source "$GL_SOURCE" \
      --config "$GL_CONFIG_FILE" \
      --gitleaks-ignore-path "$GL_IGNORE_DIR" \
      --log-opts="$RANGE" \
      --report-format json \
      --report-path "$WORK/gitleaks.raw.json" \
      --redact \
      --no-banner \
    </dev/null >/dev/null 2>&1 &
  GL_PID=$!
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
  BASE_PARALLEL=0
  _sg_base_begin=""
  stage_base() {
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
  }
  start_base_scan() {
    stage_base
    if [ "$BASE_STATE" != unavailable ] && [ "${#BASE_TARGETS[@]}" -gt 0 ]; then
      BASE_STATE="scanned"
      _sg_base_begin=$SECONDS
      rm -f "$WORK/semgrep.base.rc" "$WORK/semgrep.base.seconds"
      "$PYTHON3_BIN" -I "$WORK/run-pgrp.py" "$$" "$BASE_TREE" "$BASE_RAW" "$WORK/semgrep.base.rc" "$WORK/semgrep.base.seconds" \
        "$SEMGREP_BIN" scan --json --metrics=off --quiet --jobs "$SEMGREP_JOBS" --timeout "$SEMGREP_RULE_TIMEOUT" \
        "${CONFIGS[@]}" "${EXCLUDES[@]}" "${BASE_TARGETS[@]}" </dev/null >/dev/null 2>&1 &
      SG_BASE_PID=$!
    fi
  }
  wait_base_scan() {
    [ -n "$SG_BASE_PID" ] || return 0
    wait "$SG_BASE_PID"
    SG_BASE_PID=""
    BASE_RC=missing
    [ ! -f "$WORK/semgrep.base.rc" ] || IFS= read -r BASE_RC < "$WORK/semgrep.base.rc" || BASE_RC=missing
    read_cost COST_BASE "$WORK/semgrep.base.seconds"
  }
  stop_base_scan() {
    [ -n "$SG_BASE_PID" ] || return 0
    stop_bg_jobs "$SG_BASE_PID"
    SG_BASE_PID=""
    if [ -f "$WORK/semgrep.base.seconds" ]; then
      read_cost COST_BASE "$WORK/semgrep.base.seconds"
    elif [ -n "${_sg_base_begin:-}" ]; then
      COST_BASE=$((SECONDS - _sg_base_begin))
    fi
  }
  build_base_diffs() {
    rm -rf "$WORK/semgrep.diffs"
    mkdir -p "$WORK/semgrep.diffs"
    : > "$WORK/semgrep.diffs.index"
    if [ "$BASE_STATE" = scanned ] && [ -n "$GIT_BIN" ] && [ -n "$RANGE_BASE" ] && [ -n "$RANGE_HEAD" ]; then
      _sg_di=0
      for f in ${SCOPE_REL_FILES[@]+"${SCOPE_REL_FILES[@]}"}; do
        _sg_di=$((_sg_di + 1))
        _sg_df="$WORK/semgrep.diffs/$_sg_di.diff"
        _sg_drc=0
        "$GIT_BIN" -C "$PROJECT_DIR" --literal-pathspecs diff -U0 \
          --no-ext-diff --no-textconv --no-color --no-renames \
          "$RANGE_BASE..$RANGE_HEAD" -- "$f" > "$_sg_df" 2>/dev/null || _sg_drc=$?
        printf '%s\0%s\0%s\0' "$f" "$_sg_drc" "$_sg_df" >> "$WORK/semgrep.diffs.index"
      done
    fi
  }
  if [ "$RAN" -eq 1 ] && [ "${#SCOPE_FILES[@]}" -le "$SEMGREP_PARALLEL_BASE_MAX" ]; then
    BASE_PARALLEL=1
    start_base_scan
  fi
  # Without --error, semgrep scan returns 0 even with findings (see
  # lib/semgrep.sh). Exit 1 is findings only WITH --error, not in this mode.
  if [ "$RAN" -eq 1 ]; then
    rm -f "$WORK/semgrep.head.rc" "$WORK/semgrep.head.seconds"
    "$PYTHON3_BIN" -I "$WORK/run-pgrp.py" "$$" "" "$RAW" "$WORK/semgrep.head.rc" "$WORK/semgrep.head.seconds" \
      "$SEMGREP_BIN" scan --json --metrics=off --quiet --jobs "$SEMGREP_JOBS" --timeout "$SEMGREP_RULE_TIMEOUT" \
      "${CONFIGS[@]}" "${EXCLUDES[@]}" "${SCOPE_FILES[@]}" </dev/null >/dev/null 2>&1 &
    SG_HEAD_PID=$!
    wait "$SG_HEAD_PID"
    SG_HEAD_PID=""
    RC=2
    [ ! -f "$WORK/semgrep.head.rc" ] || IFS= read -r RC < "$WORK/semgrep.head.rc" || RC=2
    read_cost COST_SEMGREP "$WORK/semgrep.head.seconds"
  else
    RC=127
  fi
  # Rescan the files on which a rule timed out, once, without the crowd:
  # ShellCheck and any parallel base scan are waited for first and semgrep gets
  # one worker (gitleaks is not waited for: usually about a second, 6 to 9 at
  # load near 200). The rules and the per-rule limit are the same. A file is
  # given up at its first timeout, but the rules before that add up and there
  # is no limit on the whole rescan: 4 files took 242 s at load near 200 with a
  # 30 s limit. A file that the rescan covers with no error but a parse error
  # loses its Timeout entries; every finding and every other error of BOTH
  # scans is kept. Anything else (too many files, a failed or malformed rescan,
  # a second timeout) leaves the Timeout, and it still blocks.
  if [ "$RAN" -eq 1 ] && [ "$RC" -eq 0 ]; then
    RESCAN_FILES=()
    "$PYTHON3_BIN" -I - "$RAW" "$PROJECT_DIR" "${SCOPE_FILES[@]}" >"$WORK/semgrep.rescan-files" 2>/dev/null <<'PY'
import json, os, sys
raw, root = sys.argv[1], os.path.abspath(sys.argv[2])
targets = {os.path.abspath(path): path for path in sys.argv[3:]}
with open(raw) as fh: data = json.load(fh)
slow = set()
for error in data["errors"]:
    if error.get("type") == "Timeout":
        path = error.get("path")
        if isinstance(path, str) and path and "\0" not in path:
            slow.add(os.path.abspath(os.path.join(root, path)))
for path in sorted(slow & set(targets)):
    sys.stdout.buffer.write(os.fsencode(targets[path]) + b"\0")
PY
    while IFS= builtin read -r -d '' f; do RESCAN_FILES+=("$f"); done < "$WORK/semgrep.rescan-files"
    # More files than this means the machine is overloaded, not the files.
    if [ "${#RESCAN_FILES[@]}" -gt 0 ] && [ "${#RESCAN_FILES[@]}" -le 8 ]; then
      [ -z "$SC_PID" ] || wait "$SC_PID"
      SC_PID=""
      wait_base_scan
      COST_RESCAN=$SECONDS
      rm -f "$WORK/semgrep.rescan.rc" "$WORK/semgrep.rescan.seconds"
      "$PYTHON3_BIN" -I "$WORK/run-pgrp.py" "$$" "" "$WORK/semgrep.rescan.json" "$WORK/semgrep.rescan.rc" "$WORK/semgrep.rescan.seconds" \
        "$SEMGREP_BIN" scan --json --metrics=off --quiet --jobs 1 --timeout "$SEMGREP_RULE_TIMEOUT" --timeout-threshold 1 \
        "${CONFIGS[@]}" "${EXCLUDES[@]}" "${RESCAN_FILES[@]}" </dev/null >/dev/null 2>&1 &
      SG_RESCAN_PID=$!
      wait "$SG_RESCAN_PID"
      SG_RESCAN_PID=""
      _sg_rescan_rc=2
      [ ! -f "$WORK/semgrep.rescan.rc" ] || IFS= read -r _sg_rescan_rc < "$WORK/semgrep.rescan.rc" || _sg_rescan_rc=2
      if [ "$_sg_rescan_rc" -eq 0 ] \
         && "$PYTHON3_BIN" -I - "$RAW" "$WORK/semgrep.rescan.json" "$WORK/semgrep.merged.json" "$PROJECT_DIR" "${RESCAN_FILES[@]}" >"$WORK/semgrep.rescued" 2>/dev/null <<'PY'
from collections import Counter
import json, os, sys
first_p, second_p, out_p, root = sys.argv[1:4] + [os.path.abspath(sys.argv[4])]
retried = {os.path.abspath(path) for path in sys.argv[5:]}

def load(path):
    with open(path) as fh: data = json.load(fh)
    assert isinstance(data, dict)
    assert isinstance(data["paths"], dict) and isinstance(data["paths"]["scanned"], list)
    for key in ("results", "errors"):
        assert isinstance(data[key], list) and all(isinstance(x, dict) for x in data[key])
    assert all(isinstance(p, str) for p in data["paths"]["scanned"])
    return data

def where(path):
    ok = isinstance(path, str) and path and "\0" not in path
    return os.path.abspath(os.path.join(root, path)) if ok else None

def union(first, second, key):
    # Multiset union: an item both scans report counts once, and a repeat that
    # either scan reports stays a repeat.
    have = Counter(key(x) for x in first)
    out = list(first)
    for x in second:
        if have[key(x)] > 0: have[key(x)] -= 1
        else: out.append(x)
    return out

first, second = load(first_p), load(second_p)
cleared = retried & {where(p) for p in second["paths"]["scanned"]}
for error in second["errors"]:
    kind = error.get("type")
    kind = kind[0] if isinstance(kind, list) and kind else kind
    if kind not in ("PartialParsing", "Syntax error", "Lexical error"):
        path = where(error.get("path"))
        # An error that names no file could be about any of them.
        cleared = cleared - {path} if path else set()
kept = [e for e in first["errors"]
        if not (e.get("type") == "Timeout" and where(e.get("path")) in cleared)]
def finding(r):
    x = r.get("extra") or {}
    return json.dumps([r.get("check_id"), where(r.get("path")), r.get("start"), r.get("end"),
                       x.get("severity"), x.get("message")], sort_keys=True)
first["results"] = union(first["results"], second["results"], finding)
first["errors"] = union(kept, second["errors"], lambda e: json.dumps(e, sort_keys=True))
with open(out_p, "w") as fh: json.dump(first, fh)
print(len(cleared))
PY
      then
        RAW="$WORK/semgrep.merged.json"
        read_cost SEMGREP_RESCUED "$WORK/semgrep.rescued"
        printf 'semgrep: rescanned %s timed-out file(s) alone; %s completed\n' "${#RESCAN_FILES[@]}" "$SEMGREP_RESCUED"
      fi
      COST_RESCAN=$((SECONDS - COST_RESCAN))
    fi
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
  # The head is parsed first, without base data. Base data has one use: to drop a
  # head finding or head parse error that the base already had. When the head has
  # neither, no base result can change this stage, so on large ranges the base is
  # never scanned and on small ranges any parallel base scan is stopped cleanly.
  # Otherwise the first pass is thrown away and the head is parsed again against
  # a scan of every touched file at the base, exactly as before.
  parse_semgrep() {
    local parse_base_state="$1"
    rm -f "$WORK/semgrep.done" "$WORK/semgrep.parse-notice" "$WORK/semgrep.reason" "$WORK/semgrep.scanned" "$WORK/semgrep.scanned.timed-out"
    SG_SHELL_SCOPE="$WORK/semgrep.shell-scope" SG_PARSE_NOTICE="$WORK/semgrep.parse-notice" \
    SG_BASE_STATE="$parse_base_state" SG_BASE_RC="$BASE_RC" SG_BASE_RAW="$BASE_RAW" \
    SG_BASE_TREE="$BASE_TREE" SG_BASE_SCOPE="$BASE_SCOPE_FILE" \
    SG_DIFF_INDEX="$WORK/semgrep.diffs.index" SG_BASE_NEED="$WORK/semgrep.base-need" \
    SG_PARSE_DONE="$WORK/semgrep.done" "$PYTHON3_BIN" -I - "$RAW" "$PROJECT_DIR" "$WORK/semgrep.scanned" "$COVERED_EXTENSIONS" "$WORK/semgrep.reason" "${SCOPE_FILES[@]}" >"$SEMGREP_OUT" 2>/dev/null <<'PY'
from collections import Counter
import json, os, re, sys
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

diff_map = {}
diff_index_path = os.environ.get("SG_DIFF_INDEX", "")
if diff_index_path:
    try:
        raw_index = open(diff_index_path, "rb").read()
        parts = raw_index.split(b"\0")
        for idx in range(0, len(parts) - 2, 3):
            rel_k = os.fsdecode(parts[idx])
            rc_v = parts[idx + 1].decode("ascii", "replace")
            df_v = os.fsdecode(parts[idx + 2])
            if rel_k:
                diff_map[rel_k] = (rc_v, df_v)
    except OSError:
        diff_map = {}

run_cache = {}

def file_runs(rel):
    entry = diff_map.get(rel)
    if not entry or entry[0] != "0":
        return None
    try:
        with open(entry[1], "rb") as fh:
            raw_diff = fh.read()
    except OSError:
        return None
    hunks = parse_diff_hunks(raw_diff)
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

def note_base_need():
    # Written at once, not at the end: a crash later in this pass must not hide
    # that the base could have changed the outcome.
    with open(os.environ["SG_BASE_NEED"], "w") as fh: fh.write("1\n")

# These two loops are the only readers of base data. Everything that can reach
# a base lookup calls note_base_need() first.
if data["results"]:
    note_base_need()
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
diagnostics = set()
timed_out = set()

def diagnostic_display_paths(err_obj, raw_kind):
    candidates = []
    if isinstance(err_obj, dict):
        p = err_obj.get("path")
        if isinstance(p, str) and p and "\0" not in p:
            candidates.append(p)
        spans = err_obj.get("spans")
        if isinstance(spans, list):
            for sp in spans:
                if isinstance(sp, dict):
                    for k in ("path", "file"):
                        sp_p = sp.get(k)
                        if isinstance(sp_p, str) and sp_p and "\0" not in sp_p:
                            candidates.append(sp_p)
    if isinstance(raw_kind, list) and len(raw_kind) == 2 and isinstance(raw_kind[1], list):
        for sp in raw_kind[1]:
            if isinstance(sp, dict):
                for k in ("path", "file"):
                    sp_p = sp.get(k)
                    if isinstance(sp_p, str) and sp_p and "\0" not in sp_p:
                        candidates.append(sp_p)
    out = set()
    for c in candidates:
        abs_p = os.path.abspath(os.path.join(root, c))
        out.add(json.dumps(os.path.relpath(abs_p, root)))
    return sorted(out)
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
    if kind in parse_types:
        note_base_need()
    if base_errors:
        parsed = scoped_parse_error(root, error, base_rel_set, scanned)
        if parsed is not None:
            if matches_base_error(*parsed):
                base_parse_paths.add(parsed[0])
                continue
            unmatched_parse_paths.add(parsed[0])
    kind = kind[:64] if kind and kind.isprintable() else "unknown"
    types.add(kind)
    err_disp_paths = diagnostic_display_paths(error, raw_kind)
    if kind == "Timeout":
        timed_out.update(err_disp_paths or ["(path unavailable)"])
    if err_disp_paths:
        diagnostics.update(f"{kind} at {dp}" for dp in err_disp_paths)
    elif kind == "Timeout":
        diagnostics.add(f"{kind} (path unavailable)")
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
    reasons.extend(sorted(diagnostics))
for path in missing:
    reasons.append("target not scanned: " + json.dumps(path, ensure_ascii=False))
with open(sys.argv[3] + ".timed-out", "w") as fh: fh.write(str(len(timed_out)) + "\n")
open(__import__("os").environ["SG_PARSE_DONE"], "w").close()
if reasons:
    with open(sys.argv[5], "w") as fh: fh.write("partial scan: " + "; ".join(reasons) + "\n")
    sys.exit(3)
PY
  }
  : > "$WORK/semgrep.diffs.index"
  : > "$WORK/semgrep.base-need"
  parse_semgrep empty
  PARSE_RC=$?
  if [ -s "$WORK/semgrep.base-need" ]; then
    if [ "$BASE_PARALLEL" -eq 1 ]; then
      wait_base_scan
    else
      start_base_scan
      wait_base_scan
    fi
    build_base_diffs
    parse_semgrep "$BASE_STATE"
    PARSE_RC=$?
  else
    stop_base_scan
  fi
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
  read_cost SEMGREP_TIMED_OUT "$WORK/semgrep.scanned.timed-out"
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
_sg_begin=$SECONDS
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
[ "$DEPS_CHANGED" != 1 ] || COST_OSV=$((SECONDS - _sg_begin))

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
    gl_begin=$SECONDS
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
    printf '%s\n' "$((SECONDS - gl_begin))" >"$WORK/gitleaks.seconds"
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

read_cost COST_SHELLCHECK "$WORK/shellcheck.seconds"
read_cost COST_GITLEAKS "$WORK/gitleaks.seconds"
SCAN_COST="semgrep ${COST_SEMGREP}s (jobs $SEMGREP_JOBS), rescan ${COST_RESCAN}s, base ${COST_BASE}s, shellcheck ${COST_SHELLCHECK}s, osv ${COST_OSV}s, gitleaks ${COST_GITLEAKS}s; load ${LOAD_START} to $(machine_load) cpus; semgrep files still timed out: $SEMGREP_TIMED_OUT, completed on rescan: $SEMGREP_RESCUED"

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

# Unfixed medium OSV advisories already present on RANGE_BASE stay visible in
# the report but do not bump DEPS_WORST to warn (NEEDS CHANGES). Only run the
# base lockfile scan when at least one unfixed medium OSV finding exists.
UNFIXED_MED_FILES="$WORK/unfixed-med.z"
: > "$UNFIXED_MED_FILES"
if [ "$DEDUPE_INCOMPLETE" -eq 0 ] && [ -s "$NEW_FINDINGS" ] && [ -n "${RANGE_BASE:-}" ]; then
  "$PYTHON3_BIN" -I - "$NEW_FINDINGS" > "$UNFIXED_MED_FILES" 2>/dev/null <<'PY' || true
import json, os, sys
seen = set()
with open(sys.argv[1]) as fh:
    for ln in fh:
        ln = ln.strip()
        if not ln: continue
        try: f = json.loads(ln)
        except Exception: continue
        if f.get("tool") == "osv" and f.get("severity") == "medium" and f.get("has_fix") is False:
            fp = f.get("file", "")
            if fp and "\0" not in fp and fp not in seen:
                seen.add(fp)
                sys.stdout.buffer.write(os.fsencode(fp) + b"\0")
PY
fi
if [ -s "$UNFIXED_MED_FILES" ] && [ -n "${OSV_BIN:-}" ]; then
  OSV_BASE_DIR="$WORK/osv-base"
  mkdir -p "$OSV_BASE_DIR"
  OSV_BASE_EXTRACTED=0
  while IFS= builtin read -r -d '' rel_f; do
    [ -n "$rel_f" ] || continue
    case "/$rel_f/" in //|*/../*|*/./*|*//*) continue ;; esac
    # Preserve npm lockfile precedence: if RANGE_BASE has any sibling
    # npm-shrinkwrap.json beside package-lock.json (or lookup fails), decline
    # downgrading package-lock.json findings.
    if [ "${rel_f##*/}" = "package-lock.json" ]; then
      case "$rel_f" in
        */*) _sg_sw="${rel_f%/*}/npm-shrinkwrap.json" ;;
        *)   _sg_sw="npm-shrinkwrap.json" ;;
      esac
      _sg_sw_out="$WORK/osv-base-sw.ls"
      if ! git -C "$PROJECT_DIR" --literal-pathspecs ls-tree -z "$RANGE_BASE" -- "$_sg_sw" >"$_sg_sw_out" 2>/dev/null; then
        continue
      fi
      [ ! -s "$_sg_sw_out" ] || continue
    fi
    _sg_base_entry="$(git -C "$PROJECT_DIR" --literal-pathspecs ls-tree -z "$RANGE_BASE" -- "$rel_f" 2>/dev/null | tr '\0' '\n' | head -n 1 || true)"
    case "$_sg_base_entry" in
      '100644 blob '*|'100755 blob '*) ;;
      *) continue ;;
    esac
    case "$rel_f" in
      */*) mkdir -p "$OSV_BASE_DIR/${rel_f%/*}" || continue ;;
    esac
    if [ ! -e "$OSV_BASE_DIR/$rel_f" ] && [ ! -L "$OSV_BASE_DIR/$rel_f" ] &&
       git -C "$PROJECT_DIR" show "$RANGE_BASE:$rel_f" > "$OSV_BASE_DIR/$rel_f" 2>/dev/null; then
      OSV_BASE_EXTRACTED=1
    fi
  done < "$UNFIXED_MED_FILES"
  if [ "$OSV_BASE_EXTRACTED" -eq 1 ]; then
    OSV_BASE_RAW="$WORK/osv-base.raw.json"
    OSV_BASE_ERR="$WORK/osv-base.err"
    OSV_BASE_ARGS=(--format=json --recursive --no-ignore)
    [ -z "${OSV_CONFIG_FILE:-}" ] || [ ! -f "$OSV_CONFIG_FILE" ] || OSV_BASE_ARGS+=(--config "$OSV_CONFIG_FILE")
    OSV_BASE_RC=0
    "$OSV_BIN" "${OSV_BASE_ARGS[@]}" "$OSV_BASE_DIR" >"$OSV_BASE_RAW" 2>"$OSV_BASE_ERR" || OSV_BASE_RC=$?
    case "$OSV_BASE_RC" in
      0|1)
        NEW_MARKED="$WORK/new-marked.jsonl"
        if "$PYTHON3_BIN" -I - "$OSV_BASE_RAW" "$OSV_BASE_ERR" "$OSV_BASE_DIR" "$NEW_FINDINGS" >"$NEW_MARKED" 2>/dev/null <<'PY'
import json, os, re, sys
raw_p, err_p, base_root, new_p = sys.argv[1], sys.argv[2], os.path.abspath(sys.argv[3]), sys.argv[4]
benign = re.compile(r"^(Scanning dir |Starting filesystem walk for root: |End status: |Scanned .+ file)")
err_re = re.compile(r"(?i)\b(error|errors|failed|failure|unable|cannot|denied|panic)\b")
scanned_rel = set()
with open(err_p, encoding="utf-8", errors="replace") as fh:
    for line in fh:
        ln = line.rstrip("\r\n")
        if ln.strip() and not benign.match(ln) and err_re.search(ln):
            sys.exit(2)
        m = re.match(r"^Scanned (.+) file(?: and found .*)?$", ln)
        if m and os.path.isabs(m.group(1)):
            ap = os.path.normpath(m.group(1))
            if ap.startswith(base_root + os.sep):
                scanned_rel.add(ap[len(base_root) + 1:])
with open(raw_p) as fh:
    data = json.load(fh)
base_keys = set()
for res in data.get("results") or []:
    src = (res.get("source") or {}).get("path", "")
    if src.startswith(base_root + os.sep):
        src = src[len(base_root) + 1:]
    if src not in scanned_rel:
        continue
    for pkg in res.get("packages") or []:
        for vuln in pkg.get("vulnerabilities") or []:
            vid = vuln.get("id")
            if vid and src:
                base_keys.add((vid, src))
with open(new_p) as fh:
    for ln in fh:
        ln = ln.strip()
        if not ln: continue
        f = json.loads(ln)
        if (f.get("tool") == "osv" and f.get("severity") == "medium"
                and f.get("has_fix") is False
                and (f.get("rule", ""), f.get("file", "")) in base_keys):
            f["base_unfixed_info"] = True
        print(json.dumps(f, ensure_ascii=False))
PY
        then
          mv "$NEW_MARKED" "$NEW_FINDINGS"
        fi
        ;;
    esac
  fi
fi

# --- verdict --------------------------------------------------------------
SAST_NEW=0; DEPS_NEW=0; SECRETS_NEW=0
SAST_WORST="pass"; DEPS_WORST="pass"; SECRETS_WORST="pass"
HIGH_OR_CRIT=0
LOW_MED=0
BASE_UNFIXED_INFO_COUNT=0
declare -a NEW_LINES=()
while IFS= read -r line; do
  [ -z "$line" ] && continue
  NEW_LINES+=("$line")
  tool="$(printf "%s" "$line" | "$PYTHON3_BIN" -I -c 'import json,sys;print(json.loads(sys.stdin.read()).get("tool",""))')"
  sev="$(printf "%s" "$line"  | "$PYTHON3_BIN" -I -c 'import json,sys;print(json.loads(sys.stdin.read()).get("severity",""))')"
  base_info="$(printf "%s" "$line" | "$PYTHON3_BIN" -I -c 'import json,sys;print("1" if json.loads(sys.stdin.read()).get("base_unfixed_info") is True else "0")')"
  # A finding whose tool or severity cannot be read is counted, never dropped.
  if [ -z "$tool" ] || [ -z "$sev" ]; then DEDUPE_INCOMPLETE=1; continue; fi
  if [ "$base_info" = "1" ] && [ "$tool" = "osv" ] && [ "$sev" = "medium" ]; then
    BASE_UNFIXED_INFO_COUNT=$((BASE_UNFIXED_INFO_COUNT + 1))
    continue
  fi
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

if [ "$BASE_UNFIXED_INFO_COUNT" -gt 0 ]; then
  printf 'security-gate: OSV medium advisory with no fix already on base (informational): %d finding(s)\n' "$BASE_UNFIXED_INFO_COUNT"
fi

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
suffix = " (no fix available; already on base — informational)" if f.get("base_unfixed_info") is True else ""
print("- **" + f.get("severity","") + "** `" + f.get("tool","") + "/" + f.get("rule","") + "` @ `" + loc + "` — " + f.get("message","") + suffix)
'
  done
  printf "\n"
fi

case "$OVERALL" in
  MERGEABLE)        exit 0 ;;
  "NEEDS CHANGES")  exit 2 ;;
  BLOCKED)          exit 1 ;;
esac
