#!/usr/bin/env bash
# Gate 4: Tests & coverage — runs project-declared typecheck/lint/test commands.
# Usage: check-tests.sh [--range=<gitspec> | --base=<ref>] [--mode=push|merge|checks]

set -euo pipefail
# Only this gate may populate the Tests command's interface.
unset PG_TESTS_BASE PG_TESTS_HEAD PG_TESTS_RECEIPT_FILE
unset PROCESS_GATE_TEST_MAP # Only tracked base-side config may opt into selection.

SKILL_DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=lib/common.sh
. "$SKILL_DIR/scripts/lib/common.sh"

pg_unshadow
PROJECT_DIR="$(pg_project_dir)"
RANGE="$(pg_parse_range "$@")"
# PG_SUBCHECK_RECEIPT (set by scripts/merge-check.sh only): where this run
# records each sub-check's own result. Hidden from every command it runs.
pg_subcheck_receipt="${PG_SUBCHECK_RECEIPT:-}"
unset PG_SUBCHECK_RECEIPT
# PROCESS_GATE_TOOLCHAIN_PATH (set by trellis merge): the caller's PATH, for the
# typecheck, lint and test commands only, never for the gate's own tools.
pg_toolchain_path="${PROCESS_GATE_TOOLCHAIN_PATH:-}"
unset PROCESS_GATE_TOOLCHAIN_PATH
pg_subcheck_rows=()
pg_tests_failure_file=""
pg_tests_output_truncated=0
pg_tests_total=0
# Freeze endpoints before either base config or the docs classifier reads Git.
docs_base=""; docs_head=""; config_range="$RANGE"
if docs_base="$(pg_range_base "$PROJECT_DIR" "$RANGE")" &&
   docs_head="$(pg_range_head "$PROJECT_DIR" "$RANGE")"; then
  config_range="$docs_base..$docs_head"
fi

# Push scope controls this gate only, never any command or nested fixture gate.
pg_push_scope="${PG_PUSH_TEST_SCOPE:-}"
unset PG_PUSH_TEST_SCOPE
tag_push=0
protected_push=0
docs_default_range=0
fast_push_arg=0
fast_cap_arg=""
split_base_arg=""
policy_rev_arg=""
release_tag=""
release_tag_count=0
for arg in "$@"; do
  case "$arg" in
    --tag-push) tag_push=1 ;;
    --target=main) protected_push=1 ;;
    --docs-policy-default-range) docs_default_range=1 ;;
    --fast-push) fast_push_arg=1 ;;
    --fast-cap=*) fast_cap_arg="${arg#--fast-cap=}" ;;
    --split-base=*) split_base_arg="${arg#--split-base=}" ;;
    --policy-rev=*) policy_rev_arg="${arg#--policy-rev=}" ;;
    --force-full-tests) pg_push_scope=full ;;
    --release-tag=*) tag_push=1; release_tag="${arg#--release-tag=}"; release_tag_count=$((release_tag_count + 1)) ;;
  esac
done
[ "$release_tag_count" -eq 1 ] || release_tag=""
[ "$tag_push" -eq 0 ] || pg_push_scope=full
[ "$(pg_parse_mode "$@")" != checks ] || pg_push_scope=full

# Doubt runs the full battery: when the range base does not resolve there is no
# base-side config to load, so fall back to defaults with a notice instead of
# failing closed. Every other config failure still exits: a range must not
# loosen the gate that judges it.
# Only the trusted policy revision (default tip on push updates, else range base)
# may supply config; load it ONCE into clean state so a prior feature push can
# never leak test/typecheck/lint/map/exclusion/fast settings into the next push.
unset PROCESS_GATE_SPLIT PROCESS_GATE_FAST_TEST_CMD PROCESS_GATE_FAST_TYPECHECK_CMD PROCESS_GATE_FAST_LINT_CMD PROCESS_GATE_PUSH_CAP_SECONDS PROCESS_GATE_SUITE_EXCLUDE_PATHS PROCESS_GATE_TEST_MIN_SECONDS
PROCESS_GATE_TEST_COVERS_STATIC=()
effective_policy_rev="${policy_rev_arg:-$split_base_arg}"
if [ -n "$effective_policy_rev" ]; then
  pg_load_config --range="$config_range" --policy-rev="$effective_policy_rev" >/dev/null || exit 1
else
  if ! pg_load_config --range="$config_range"; then
    case "${PG_CONFIG_ERROR:-}" in
      *"cannot resolve the base of range "*)
        printf 'process-gate: notice (docs-only: full tests — %s)\n' "${PG_CONFIG_ERROR:-unresolvable range}" >&2
        ;;
      *) exit 1 ;;
    esac
  fi
fi

pg_fast_push=0
pg_fast_test_override=0
pg_fast_cap=120
pg_fast_cap_start=""
pg_fast_cap_deferred=0
if [ "$fast_push_arg" -eq 1 ] && [ "${PROCESS_GATE_SPLIT:-1}" = "1" ] &&
   [ -n "$effective_policy_rev" ] &&
   [ "$(pg_parse_mode "$@")" = push ] && [ "$tag_push" -eq 0 ] && [ "$protected_push" -eq 0 ]; then
  pg_fast_push=1
  pg_fast_cap="${fast_cap_arg:-${PROCESS_GATE_PUSH_CAP_SECONDS:-120}}"
  case "$pg_fast_cap" in
    [1-9]|[1-9][0-9]|1[01][0-9]|120) ;;
    *) pg_fast_cap=120 ;;
  esac
  pg_fast_cap_start="$(python3 -I -c 'import time; print(f"{time.time():.3f}")' 2>/dev/null || date +%s)"
fi
cd "$PROJECT_DIR"

# Only explicit push scope is eligible. run-all supplies its immutable snapshot;
# direct callers also resolve their argv, never inherited interface variables.
_pg_tests_base=""; _pg_tests_head=""; pg_tests_receipt_file=""
tests_scope='not run'
if [ "$(pg_parse_mode "$@")" = push ]; then
  for arg in "$@"; do
    case "$arg" in
      --range=*|--base=*)
        if [ -n "$docs_base" ] && [ -n "$docs_head" ]; then
          _pg_tests_base="$docs_base"; _pg_tests_head="$docs_head"
        fi
        break ;;
    esac
  done
fi
pg_verdict_inputs=""
pg_check_scratch=""
pg_suite_inventory=""
mutation_work=""
pg_check_pids=()
pg_cleanup_check_tests() {
  local _pid
  for _pid in ${pg_check_pids[@]+"${pg_check_pids[@]}"}; do
    pkill -TERM -P "$_pid" 2>/dev/null || true
    kill "$_pid" 2>/dev/null || true
    wait "$_pid" 2>/dev/null || true
  done
  [ -z "${pg_tests_receipt_file:-}" ] || rm -f "$pg_tests_receipt_file"
  [ -z "${pg_verdict_inputs:-}" ] || rm -f "$pg_verdict_inputs"
  [ -z "${pg_check_scratch:-}" ] || rm -rf "$pg_check_scratch"
  [ -z "${pg_suite_inventory:-}" ] || rm -f "$pg_suite_inventory"
  [ -z "${mutation_work:-}" ] || rm -rf "$mutation_work"
}
trap 'pg_cleanup_check_tests' EXIT

# Git exports repository-local routing variables to hooks. The configured test
# command is a fixture suite, not an extension of the hook's Git process: if it
# inherits GIT_DIR, even `git -C "$fixture"` continues to target the checkout
# that launched pre-push. Resolve the intended project first, cd there, then
# remove every local routing override before typecheck/lint/tests (and their
# descendants) run. scripts/run-tests.sh adds a second, fail-loud mutation
# fence; this clearing is what makes the ordinary fixture path resolve normally.
# Keep this list explicit and mirrored in scripts/run-tests.sh.
unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE
unset GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX
unset GIT_IMPLICIT_WORK_TREE GIT_GRAFT_FILE GIT_REPLACE_REF_BASE
unset GIT_SHALLOW_FILE GIT_CEILING_DIRECTORIES
unset GIT_DISCOVERY_ACROSS_FILESYSTEM GIT_NAMESPACE
unset GIT_CONFIG GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM GIT_CONFIG_NOSYSTEM
unset GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT
unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_AUTHOR_DATE
unset GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL GIT_COMMITTER_DATE
while IFS= read -r git_config_var; do
  [ -n "$git_config_var" ] && unset "$git_config_var"
done < <(compgen -A variable GIT_CONFIG_KEY_ || true)
while IFS= read -r git_config_var; do
  [ -n "$git_config_var" ] && unset "$git_config_var"
done < <(compgen -A variable GIT_CONFIG_VALUE_ || true)
GIT_OPTIONAL_LOCKS=0
export GIT_OPTIONAL_LOCKS

# pg_mypy_config_files  (cwd is PROJECT_DIR)
#   Returns 0 when mypy's own config section declares files. The nearest INI
#   config wins over pyproject.toml, as in mypy and the Stop hook's twin.
pg_mypy_config_files() {
  local config section
  for config in mypy.ini .mypy.ini pyproject.toml setup.cfg; do
    [ -f "$config" ] || continue
    case "$config" in pyproject.toml) section='tool[.]mypy' ;; *) section=mypy ;; esac
    awk -v section="$section" '
    /^[[:space:]]*\[/ { in_mypy = ($0 ~ ("^[[:space:]]*\\[[[:space:]]*" section "[[:space:]]*\\]")); next }
    in_mypy && /^[[:space:]]*files[[:space:]]*=/ { found = 1 }
    END { exit (found ? 0 : 1) }
    ' "$config"
    return
  done
  return 1
}

# pg_has_npm_script <script-name>  (cwd is PROJECT_DIR)
#   Returns 0 only when package.json declares the named script. Portable across
#   jq → node → a grep fallback on .scripts. Used to keep an undeclared script's
#   command EMPTY rather than constructing `$PM run <name>` which exits nonzero
#   ("Missing script") and would wrongly BLOCK repos without that script.
pg_has_npm_script() {
  [ -f package.json ] || return 1
  if command -v jq >/dev/null 2>&1; then
    jq -e --arg s "$1" '.scripts[$s] != null' package.json >/dev/null 2>&1
  elif command -v node >/dev/null 2>&1; then
    node -e 'var s=(require("./package.json").scripts)||{};process.exit(s[process.argv[1]]?0:1)' "$1" 2>/dev/null
  else
    # Last-resort grep tier: best-effort (COARSE) — only the jq and node tiers
    # above are exact. Scope the match to the .scripts object region first (the
    # "scripts" key to the next closing brace) so a non-script key of the same
    # name (e.g. a devDependency literally named "test") cannot false-positive
    # into building `$PM run <name>` for a script that doesn't exist → BLOCK.
    # Terminate on a closing brace ALONE on its line (DL-P7-10): a `,/}/` range
    # stops at the FIRST line containing ANY `}`, so a .scripts VALUE that itself
    # contains a literal `}` (e.g. "lint": "eslint --rule '{...}'") before the
    # target script would truncate the region → MISS a genuinely-declared later
    # script → warn-skip a real test (fail-OPEN). `/^[[:space:]]*}/` ends only on
    # a sole-`}` line, so an in-value brace no longer closes the region.
    # STILL COARSE: a multi-line script value with its own sole-`}` line could
    # truncate, and nested script maps are not parsed — only the jq and node
    # tiers are exact. (No JSON parser here — that is what those tiers are for.)
    sed -n '/"scripts"[[:space:]]*:/,/^[[:space:]]*}/p' package.json 2>/dev/null \
      | grep -Eq "\"$1\"[[:space:]]*:" 2>/dev/null
  fi
}

worst="pass"
findings=()
pg_typecheck_passed=0
pg_lint_passed=0
auto_test_language=""
auto_missing_suites=""
auto_inventory_unavailable=0
auto_cargo_clippy=0
pg_deferral_finding=""
gate_config_only_push=0

# Stop deferral guard (option A, 2026-12-08). A Stop whose only gap was a
# by-design deferral passes with an unverified record in
# <git-dir>/trellis-local/last-verified.json naming what it deferred here
# (shapes: core-rules/hooks/lib/deps-heavy.sh). When that record speaks for
# the pushed head (tree_clean, same head), this gate refuses unless it ran
# what was deferred, in this run or as a reused verdict of its own for the
# same tree, and saw it pass: tests for a suite, build or scope deferral,
# typecheck or lint for theirs (or a battery declared to cover them).
# pg_stop_deferred_names <head> prints the deferred names, one per line;
# status 1 when no record applies. A record that claims a deferral for <head>
# but breaks the shape binds the gate as one generic deferral. When
# last-verified.json exists, a missing or failing python3 falls back to jq and
# fails closed as unreadable if neither can parse it.
pg_stop_deferred_names() {
  local head="$1" range_base="${2:-}" gdir tl dh_dir dh lv py_out py_rc=0 jq_out jq_rc=0 sz
  [ -n "$head" ] || return 1
  if ! gdir="$(git -C "$PROJECT_DIR" rev-parse --path-format=absolute --git-dir 2>/dev/null)" || [ -z "$gdir" ]; then
    printf '%s\n' 'checks (unreadable deferred record)'
    return 0
  fi
  tl="$gdir/trellis-local"
  if [ -L "$tl" ] || { [ -e "$tl" ] && [ ! -d "$tl" ]; }; then
    printf '%s\n' 'checks (unreadable deferred record)'
    return 0
  fi
  dh_dir="$tl/deferred-heads"
  if [ -L "$dh_dir" ] || { [ -e "$dh_dir" ] && [ ! -d "$dh_dir" ]; }; then
    printf '%s\n' 'checks (unreadable deferred record)'
    return 0
  fi
  dh="$dh_dir/$head.json"
  if [ -L "$dh" ] || { [ -e "$dh" ] && { [ ! -f "$dh" ] || [ ! -r "$dh" ]; }; }; then
    printf '%s\n' 'checks (unreadable deferred record)'
    return 0
  fi
  lv="$tl/last-verified.json"
  if [ -L "$lv" ] || { [ -e "$lv" ] && { [ ! -f "$lv" ] || [ ! -r "$lv" ]; }; }; then
    printf '%s\n' 'checks (unreadable deferred record)'
    return 0
  fi
  [ -d "$dh_dir" ] || [ -f "$lv" ] || return 1
  if command -v python3 >/dev/null 2>&1; then
    py_out="$(python3 -I -B -c '
import json, os, re, subprocess, sys
DEFERRED = "deferred to the push gate"
dh_dir, dh_path, lv_path, head, project_dir, range_base = sys.argv[1:7]
HEX_SHA = re.compile(r"^(?:[0-9a-f]{40}|[0-9a-f]{64})$")
HEX_FILE = re.compile(r"^([0-9a-f]{40}|[0-9a-f]{64})\.json$")

def integer(value):
    return isinstance(value, int) and not isinstance(value, bool)

def plain(name):
    return isinstance(name, str) and name != "" and not any(ord(c) < 32 or ord(c) == 127 for c in name)

def is_shaped(doc, expected_head=None):
    fp = doc.get("tree_fingerprint")
    names = doc.get("deferred")
    rec_head = doc.get("head")
    if "committed_code" in doc and not isinstance(doc.get("committed_code"), bool):
        return False
    if not (integer(doc.get("schema_version")) and doc.get("schema_version") == 1
        and isinstance(fp, str) and fp != "" and isinstance(rec_head, str) and rec_head == fp.split(" ", 1)[0]
        and integer(doc.get("checks_run")) and doc.get("checks_run") == 0
        and doc.get("unverified") == DEFERRED and doc.get("commands") == []
        and isinstance(names, list) and len(names) > 0 and all(plain(n) for n in names)
        and isinstance(doc.get("tree_clean"), bool)):
        return False
    if expected_head is not None and rec_head != expected_head:
        return False
    return True

def is_head_bound(doc):
    return doc.get("tree_clean") is True or doc.get("committed_code") is True

def is_doc_path(p):
    if not p:
        return True
    parts = p.split("/")
    if any(seg.startswith(("requirements", "constraints")) for seg in parts[:-1]) and p.endswith(".txt"):
        return False
    base = parts[-1]
    if base == "CMakeLists.txt":
        return False
    if base.endswith(".txt") and (
        base.startswith(("requirements", "constraints"))
        or base.endswith(("-requirements.txt", "_requirements.txt"))
    ):
        return False
    return any(base.endswith(ext) and len(base) > len(ext) for ext in (".md", ".mdx", ".rst", ".txt"))

def ancestry_status(anc_ref, desc_ref):
    try:
        res = subprocess.run(
            ["git", "-C", project_dir, "merge-base", "--is-ancestor", anc_ref, desc_ref],
            capture_output=True, check=False,
        )
    except Exception:
        return "error"
    if res.returncode == 0:
        return "ancestor"
    if res.returncode == 1:
        return "not_ancestor"
    return "error"

def diff_has_code(base_ref, target_ref):
    try:
        diff = subprocess.run(
            ["git", "-C", project_dir, "diff", "--no-ext-diff", "--no-renames", "--name-only", "-z", base_ref, target_ref],
            capture_output=True, check=False,
        )
    except Exception:
        return "error"
    if diff.returncode != 0:
        return "error"
    for raw_p in diff.stdout.split(b"\0"):
        if not raw_p:
            continue
        try:
            p = raw_p.decode("utf-8")
        except UnicodeDecodeError:
            return "code"
        if not is_doc_path(p):
            return "code"
    return "docs_only"

def dirty_ancestor_transfer(rec_head, committed_code):
    if rec_head == head:
        return "no"
    if rec_head == "unborn":
        try:
            empty = subprocess.run(
                ["git", "-C", project_dir, "hash-object", "-t", "tree", "/dev/null"],
                capture_output=True, text=True, check=False,
            )
        except Exception:
            return "error"
        if empty.returncode != 0:
            return "error"
        base_ref = empty.stdout.strip()
    elif isinstance(rec_head, str) and HEX_SHA.match(rec_head):
        anc = ancestry_status(rec_head, head)
        if anc == "not_ancestor":
            return "no"
        if anc != "ancestor":
            return "error"
        base_ref = rec_head
    else:
        return "malformed"
    diff_kind = diff_has_code(base_ref, head)
    if diff_kind == "error":
        return "error"
    if diff_kind == "code":
        return "yes"
    if committed_code and isinstance(rec_head, str) and HEX_SHA.match(rec_head):
        if range_base:
            in_base = ancestry_status(rec_head, range_base)
            if in_base == "error":
                return "error"
            if in_base == "not_ancestor":
                return "yes"
        else:
            return "yes"
    return "no"

def load_json(path):
    try:
        if os.path.islink(path) or not os.path.isfile(path):
            return None, "unreadable"
        with open(path, "rb") as handle:
            raw = handle.read((1 << 20) + 1)
        if len(raw) > (1 << 20):
            return None, "unreadable"
        return json.loads(raw), None
    except Exception:
        return None, "unreadable"

collected = []
def add_name(n):
    if n not in collected:
        collected.append(n)

def collect_dh_file(path, expected_sha):
    doc, err = load_json(path)
    if err is not None:
        add_name("checks (unreadable deferred record)")
    elif not isinstance(doc, dict) or not is_shaped(doc, expected_head=expected_sha) or not is_head_bound(doc):
        add_name("checks (malformed deferred record)")
    else:
        for name in doc["deferred"]:
            add_name(name)

# 1. Per-head obligations (exact head and unverified ancestors in push range / docs-only descendants).
if os.path.exists(dh_path):
    collect_dh_file(dh_path, head)

if os.path.isdir(dh_dir):
    try:
        dh_entries = sorted(os.listdir(dh_dir))
    except Exception:
        add_name("checks (unreadable deferred record)")
        dh_entries = []
    for fname in dh_entries:
        m = HEX_FILE.match(fname)
        if not m:
            continue
        sha = m.group(1)
        if sha == head:
            continue
        anc = ancestry_status(sha, head)
        if anc == "not_ancestor":
            continue
        entry_path = os.path.join(dh_dir, fname)
        if anc != "ancestor":
            add_name("checks (indeterminate deferred transfer)")
            doc, err = load_json(entry_path)
            if err is None and isinstance(doc, dict) and is_shaped(doc, expected_head=sha) and is_head_bound(doc):
                for name in doc["deferred"]:
                    add_name(name)
            continue
        if range_base:
            in_base = ancestry_status(sha, range_base)
            if in_base == "ancestor":
                continue
            if in_base != "not_ancestor":
                add_name("checks (indeterminate deferred transfer)")
                collect_dh_file(entry_path, sha)
                continue
            collect_dh_file(entry_path, sha)
        else:
            diff_kind = diff_has_code(sha, head)
            if diff_kind == "error":
                add_name("checks (indeterminate deferred transfer)")
                collect_dh_file(entry_path, sha)
            elif diff_kind == "docs_only":
                collect_dh_file(entry_path, sha)

# 2. Latest worktree decision (direct head match, malformed head/unbound deferral,
#    or validated transfer from a dirty ancestor whose code changes were committed).
if os.path.exists(lv_path):
    doc, err = load_json(lv_path)
    if err is not None:
        add_name("checks (unreadable deferred record)")
    elif isinstance(doc, dict) and (doc.get("unverified") == DEFERRED or "deferred" in doc):
        rec_head = doc.get("head")
        fp = doc.get("tree_fingerprint")
        fp_head = fp.split(" ", 1)[0] if isinstance(fp, str) and fp else ""
        shaped = is_shaped(doc)
        if rec_head == head or fp_head == head or not isinstance(rec_head, str) or rec_head == "":
            if not shaped:
                add_name("checks (malformed deferred record)")
            elif is_head_bound(doc):
                for name in doc["deferred"]:
                    add_name(name)
        elif doc.get("tree_clean") is False or (not shaped and doc.get("tree_clean") is not True):
            status = dirty_ancestor_transfer(rec_head, doc.get("committed_code") is True)
            if status == "error":
                add_name("checks (indeterminate deferred transfer)")
                if shaped:
                    for name in doc["deferred"]:
                        add_name(name)
            elif status == "malformed":
                add_name("checks (malformed deferred record)")
            elif status == "yes":
                if not shaped:
                    add_name("checks (malformed deferred record)")
                else:
                    for name in doc["deferred"]:
                        add_name(name)

if not collected:
    sys.exit(3)
for name in collected:
    print(name)
' "$dh_dir" "$dh" "$lv" "$head" "$PROJECT_DIR" "$range_base" 2>/dev/null)" || py_rc=$?
    if [ "$py_rc" -eq 3 ]; then
      return 1
    elif [ "$py_rc" -eq 0 ] && [ -n "$py_out" ]; then
      printf '%s\n' "$py_out"
      return 0
    fi
  fi
  if command -v jq >/dev/null 2>&1; then
    local collected="" line rec_head rec_committed base_ref anc_rc=0 base_rc=0 diff_rc=0
    _pg_jq_read_dh() {
      local fpath="$1" fsha="$2" fsz fout
      if [ -L "$fpath" ] || [ ! -f "$fpath" ] || [ ! -r "$fpath" ]; then
        printf '%s\n' 'checks (unreadable deferred record)'
        return 0
      fi
      if fsz="$(wc -c < "$fpath" 2>/dev/null)" && [ "${fsz//[[:space:]]/}" -le 1048576 ] 2>/dev/null; then
        fout="$(jq -r --arg head "$fsha" '
          def plain: type == "string" and length > 0 and (explode | all(. >= 32 and . != 127));
          if type != "object" then "BIND\nchecks (malformed deferred record)"
          else
            ((.schema_version | type == "number" and . == 1)
              and (.head | type == "string" and . == $head)
              and (.tree_fingerprint | type == "string" and length > 0 and (split(" ")[0] == $head))
              and (.checks_run | type == "number" and . == 0)
              and (.unverified == "deferred to the push gate")
              and (.commands | type == "array" and length == 0)
              and (.deferred | type == "array" and length > 0 and all(plain))
              and (.tree_clean | type == "boolean")
              and ((has("committed_code") | not) or (.committed_code | type == "boolean"))
              and ((.tree_clean == true) or (.committed_code == true))) as $ok |
            if ($ok | not) then "BIND\nchecks (malformed deferred record)"
            else "BIND\n" + (.deferred | join("\n"))
            end
          end
        ' "$fpath" 2>/dev/null)" || fout=$'BIND\nchecks (unreadable deferred record)'
      else
        fout=$'BIND\nchecks (unreadable deferred record)'
      fi
      if [[ "$fout" == $'BIND\n'* ]]; then
        printf '%s\n' "${fout#$'BIND\n'}"
      else
        printf '%s\n' 'checks (unreadable deferred record)'
      fi
    }
    _pg_jq_diff_code() {
      local dbase="$1" dhead="$2" dp="" hc=0 drc="" state=paths
      # Separate paths from the trailing exit status with an empty NUL record
      # (no valid Git path is empty), and fail closed on any framing error.
      while IFS= read -r -d '' dp; do
        case "$state" in
          paths)
            if [ -z "$dp" ]; then
              state=status
              continue
            fi
            [ "$hc" -eq 0 ] || continue
            case "$dp" in
              requirements*/*.txt|*/requirements*/*.txt|constraints*/*.txt|*/constraints*/*.txt) hc=1; continue ;;
            esac
            case "${dp##*/}" in
              requirements*.txt|*-requirements.txt|*_requirements.txt|constraints*.txt|CMakeLists.txt) hc=1; continue ;;
              ?*.md|?*.mdx|?*.rst|?*.txt) ;;
              *) hc=1; continue ;;
            esac
            ;;
          status)
            case "$dp" in
              ''|*[!0-9]*) state=bad ;;
              *) drc="$dp"; state="done" ;;
            esac
            ;;
          *)
            state=bad
            ;;
        esac
      done < <(git -C "$PROJECT_DIR" diff --no-ext-diff --no-renames --name-only -z "$dbase" "$dhead" 2>/dev/null; printf '\0%s\0' "$?")
      if [ -n "$dp" ] || [ "$state" != "done" ] || [ "$drc" != "0" ]; then
        return 2
      elif [ "$hc" -eq 1 ]; then
        return 0
      else
        return 1
      fi
    }
    if [ -f "$dh" ]; then
      jq_out="$(_pg_jq_read_dh "$dh" "$head")"
      collected="${collected}${collected:+$'\n'}${jq_out}"
    fi
    if [ -d "$dh_dir" ]; then
      local fpath fname fsha
      for fpath in "$dh_dir"/*.json; do
        [ -e "$fpath" ] || [ -L "$fpath" ] || continue
        fname="${fpath##*/}"
        fsha="${fname%.json}"
        case "$fsha" in *[!0-9a-f]*|'') continue ;; esac
        [ "${#fsha}" -eq 40 ] || [ "${#fsha}" -eq 64 ] || continue
        [ "$fsha" != "$head" ] || continue
        anc_rc=0
        git -C "$PROJECT_DIR" merge-base --is-ancestor "$fsha" "$head" 2>/dev/null || anc_rc=$?
        if [ "$anc_rc" -eq 1 ]; then
          continue
        elif [ "$anc_rc" -ne 0 ]; then
          collected="${collected}${collected:+$'\n'}checks (indeterminate deferred transfer)"
          jq_out="$(_pg_jq_read_dh "$fpath" "$fsha")"
          collected="${collected}${collected:+$'\n'}${jq_out}"
          continue
        fi
        if [ -n "$range_base" ]; then
          base_rc=0
          git -C "$PROJECT_DIR" merge-base --is-ancestor "$fsha" "$range_base" 2>/dev/null || base_rc=$?
          if [ "$base_rc" -eq 0 ]; then
            continue
          elif [ "$base_rc" -ne 1 ]; then
            collected="${collected}${collected:+$'\n'}checks (indeterminate deferred transfer)"
          fi
          jq_out="$(_pg_jq_read_dh "$fpath" "$fsha")"
          collected="${collected}${collected:+$'\n'}${jq_out}"
        else
          diff_rc=0
          _pg_jq_diff_code "$fsha" "$head" || diff_rc=$?
          if [ "$diff_rc" -eq 2 ]; then
            collected="${collected}${collected:+$'\n'}checks (indeterminate deferred transfer)"
            jq_out="$(_pg_jq_read_dh "$fpath" "$fsha")"
            collected="${collected}${collected:+$'\n'}${jq_out}"
          elif [ "$diff_rc" -eq 1 ]; then
            jq_out="$(_pg_jq_read_dh "$fpath" "$fsha")"
            collected="${collected}${collected:+$'\n'}${jq_out}"
          fi
        fi
      done
    fi
    if [ -f "$lv" ]; then
      if sz="$(wc -c < "$lv" 2>/dev/null)" && [ "${sz//[[:space:]]/}" -le 1048576 ] 2>/dev/null; then
        jq_rc=0
        jq_out="$(jq -r --arg head "$head" '
          def plain: type == "string" and length > 0 and (explode | all(. >= 32 and . != 127));
          if type != "object" then "NONE"
          elif (.unverified != "deferred to the push gate") and (has("deferred") | not) then "NONE"
          else
            .head as $rh |
            ((.tree_fingerprint | type == "string" and length > 0) and ((.tree_fingerprint | split(" ")[0]) == $head)) as $fp_match |
            ((.schema_version | type == "number" and . == 1)
              and ($rh | type == "string" and length > 0)
              and (.tree_fingerprint | type == "string" and length > 0 and (split(" ")[0] == $rh))
              and (.checks_run | type == "number" and . == 0)
              and (.unverified == "deferred to the push gate")
              and (.commands | type == "array" and length == 0)
              and (.deferred | type == "array" and length > 0 and all(plain))
              and (.tree_clean | type == "boolean")
              and ((has("committed_code") | not) or (.committed_code | type == "boolean"))) as $shaped |
            if ($rh == $head) or $fp_match or (($rh | type) != "string") or ($rh == "") then
              if ($shaped | not) then "BIND\nchecks (malformed deferred record)"
              elif (.tree_clean != true) and (.committed_code != true) then "NONE"
              else "BIND\n" + (.deferred | join("\n"))
              end
            elif (.tree_clean == false) or (($shaped | not) and (.tree_clean != true)) then
              (if .committed_code == true then "true" else "false" end) as $cc |
              if ($shaped | not) then "TRANSFER\n" + $rh + "\n" + $cc + "\nchecks (malformed deferred record)"
              else "TRANSFER\n" + $rh + "\n" + $cc + "\n" + (.deferred | join("\n"))
              end
            else "NONE"
            end
          end
        ' "$lv" 2>/dev/null)" || jq_rc=$?
        if [ "$jq_rc" -ne 0 ]; then
          collected="${collected}${collected:+$'\n'}checks (unreadable deferred record)"
        elif [[ "$jq_out" == $'BIND\n'* ]]; then
          collected="${collected}${collected:+$'\n'}${jq_out#$'BIND\n'}"
        elif [[ "$jq_out" == $'TRANSFER\n'* ]]; then
          jq_out="${jq_out#$'TRANSFER\n'}"
          rec_head="${jq_out%%$'\n'*}"
          jq_out="${jq_out#*$'\n'}"
          rec_committed="${jq_out%%$'\n'*}"
          jq_out="${jq_out#*$'\n'}"
          base_ref=""
          local transfer_state="none"
          if [ "$rec_head" = "unborn" ]; then
            if base_ref="$(git -C "$PROJECT_DIR" hash-object -t tree /dev/null 2>/dev/null)" && [ -n "$base_ref" ]; then
              transfer_state="check"
            else
              transfer_state="error"
            fi
          else
            local sha_ok=0
            case "$rec_head" in
              *[!0-9a-f]*|'') sha_ok=0 ;;
              *) [ "${#rec_head}" -eq 40 ] || [ "${#rec_head}" -eq 64 ] && sha_ok=1 ;;
            esac
            if [ "$sha_ok" -eq 0 ]; then
              transfer_state="malformed"
            else
              anc_rc=0
              git -C "$PROJECT_DIR" merge-base --is-ancestor "$rec_head" "$head" 2>/dev/null || anc_rc=$?
              if [ "$anc_rc" -eq 0 ]; then
                base_ref="$rec_head"
                transfer_state="check"
              elif [ "$anc_rc" -eq 1 ]; then
                transfer_state="none"
              else
                transfer_state="error"
              fi
            fi
          fi
          if [ "$transfer_state" = "error" ]; then
            collected="${collected}${collected:+$'\n'}checks (indeterminate deferred transfer)"
            collected="${collected}${collected:+$'\n'}${jq_out}"
          elif [ "$transfer_state" = "malformed" ]; then
            collected="${collected}${collected:+$'\n'}checks (malformed deferred record)"
          elif [ "$transfer_state" = "check" ]; then
            diff_rc=0
            _pg_jq_diff_code "$base_ref" "$head" || diff_rc=$?
            if [ "$diff_rc" -eq 2 ]; then
              collected="${collected}${collected:+$'\n'}checks (indeterminate deferred transfer)"
              collected="${collected}${collected:+$'\n'}${jq_out}"
            elif [ "$diff_rc" -eq 0 ]; then
              collected="${collected}${collected:+$'\n'}${jq_out}"
            elif [ "$rec_committed" = "true" ] && [ "$rec_head" != "unborn" ]; then
              if [ -n "$range_base" ]; then
                base_rc=0
                git -C "$PROJECT_DIR" merge-base --is-ancestor "$rec_head" "$range_base" 2>/dev/null || base_rc=$?
                if [ "$base_rc" -eq 1 ]; then
                  collected="${collected}${collected:+$'\n'}${jq_out}"
                elif [ "$base_rc" -ne 0 ]; then
                  collected="${collected}${collected:+$'\n'}checks (indeterminate deferred transfer)"
                  collected="${collected}${collected:+$'\n'}${jq_out}"
                fi
              else
                collected="${collected}${collected:+$'\n'}${jq_out}"
              fi
            fi
          fi
        elif [ "$jq_out" != "NONE" ]; then
          collected="${collected}${collected:+$'\n'}checks (unreadable deferred record)"
        fi
      else
        collected="${collected}${collected:+$'\n'}checks (unreadable deferred record)"
      fi
    fi
    if [ -n "$collected" ]; then
      printf '%s\n' "$collected" | awk 'NF && !seen[$0]++'
      return 0
    fi
    return 1
  fi
  printf '%s\n' 'checks (unreadable deferred record)'
  return 0
}

pg_stop_deferral_guard() {
  local head names name need_tests=0 need_typecheck=0 need_lint=0 tests_ok=0 tc_ok=0 lint_ok=0 unmet="" list="" scope="${tests_scope:-not run}"
  local need_tc_js=0 need_tc_python=0 need_tc_go=0
  local need_lint_js=0 need_lint_python=0 need_lint_go=0 need_lint_rust=0
  pg_deferral_finding=""
  head="${docs_head:-$(git -C "$PROJECT_DIR" rev-parse -q --verify 'HEAD^{commit}' 2>/dev/null || true)}"
  names="$(pg_stop_deferred_names "$head" "${docs_base:-}")" || return 0
  [ -n "$names" ] || return 0
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    list="${list:+$list, }$name"
    case "$name" in
      'typecheck (tsc)'|'typecheck (tsgo)'|'typecheck (tsrs)') need_typecheck=1; need_tc_js=1 ;;
      'typecheck (mypy)') need_typecheck=1; need_tc_python=1 ;;
      'typecheck (go vet)') need_typecheck=1; need_tc_go=1 ;;
      'typecheck ('*) need_typecheck=1 ;;
      'lint (oxlint)'|'lint (biome)'|'lint (eslint)') need_lint=1; need_lint_js=1 ;;
      'lint (ruff)') need_lint=1; need_lint_python=1 ;;
      'lint (golangci-lint)') need_lint=1; need_lint_go=1 ;;
      'lint ('*) need_lint=1 ;;
      'cargo clippy') need_lint=1; need_lint_rust=1 ;;
      'Go vet and golangci-lint') need_typecheck=1; need_tc_go=1; need_lint=1; need_lint_go=1 ;;
      'Go vet and tests') need_typecheck=1; need_tc_go=1; need_tests=1 ;;
      *) need_tests=1 ;;
    esac
  done <<< "$names"
  # A docs-only or release-metadata range ran no project suite, whatever the
  # targeted command reported. Partial, unknown or not-run scopes miss suites.
  # Under PROCESS_GATE_SPLIT=1, a passing fast-push test command satisfies the
  # push leg (merge/checks requires Tests: full); a gate-config-only push
  # changed no project code from the base.
  if [ -z "${docs_only_files:-}" ] && [ -z "${release_metadata_class:-}" ] && [ "${pg_autodetect_complete:-1}" -eq 1 ]; then
    case "$scope" in
      full|'narrowed: '*) [ "${pg_tests_passed:-0}" -eq 1 ] && tests_ok=1 ;;
      'affected (fast-push)') [ "${pg_fast_push:-0}" -eq 1 ] && [ "${pg_tests_passed:-0}" -eq 1 ] && tests_ok=1 ;;
      'deferred: gate-config-only push (merge runs the suite)')
        [ "${gate_config_only_push:-0}" -eq 1 ] && [ "${pg_push_mode:-0}" -eq 1 ] && tests_ok=1 ;;
      'reused: configured command') { [ "${pg_tests_passed:-0}" -eq 1 ] || [ -n "${PG_REUSED_VERDICT:-}" ]; } && tests_ok=1 ;;
    esac
  fi
  [ "$need_tests" -eq 0 ] || [ "$tests_ok" -eq 1 ] || unmet="tests"
  if [ "$pg_typecheck_passed" -eq 1 ] || { [ -n "${static_checks_in_battery:-}" ] && [ "$tests_ok" -eq 1 ]; }; then
    tc_ok=1
    if [ "${pg_typecheck_stage_supplied:-1}" -eq 0 ] && [ -z "${static_checks_in_battery:-}" ]; then
      if { [ "$need_tc_js" -eq 1 ] && [ "${auto_typecheck_language:-}" != js ]; } ||
         { [ "$need_tc_python" -eq 1 ] && [ "${auto_typecheck_language:-}" != python ]; } ||
         { [ "$need_tc_go" -eq 1 ] && [ "${auto_typecheck_language:-}" != go ]; }; then
        tc_ok=0
      fi
    fi
  fi
  if [ "$need_typecheck" -eq 1 ] && [ "$tc_ok" -ne 1 ]; then
    unmet="${unmet:+$unmet, }typecheck"
  fi
  if [ "$pg_lint_passed" -eq 1 ] || { [ -n "${static_checks_in_battery:-}" ] && [ "$tests_ok" -eq 1 ]; }; then
    lint_ok=1
    if [ "${pg_lint_stage_supplied:-1}" -eq 0 ] && [ -z "${static_checks_in_battery:-}" ]; then
      if { [ "$need_lint_js" -eq 1 ] && [ "${auto_lint_language:-}" != js ]; } ||
         { [ "$need_lint_python" -eq 1 ] && [ "${auto_lint_language:-}" != python ]; } ||
         { [ "$need_lint_go" -eq 1 ] && [ "${auto_lint_language:-}" != go ]; } ||
         { [ "$need_lint_rust" -eq 1 ] && [ "${auto_lint_language:-}" != rust ]; }; then
        lint_ok=0
      fi
    fi
  fi
  if [ "$need_lint" -eq 1 ] && [ "$lint_ok" -ne 1 ]; then
    unmet="${unmet:+$unmet, }lint"
  fi
  [ -n "$unmet" ] || return 0
  pg_deferral_finding="tests: stop deferral: the last Stop on ${head:0:12} deferred ${list} to the push gate, and this gate did not run and pass ${unmet} for that head (Tests: ${scope}); declare the project's commands (PROCESS_GATE_TEST_CMD, PROCESS_GATE_TYPECHECK_CMD, PROCESS_GATE_LINT_CMD) so the gate runs them, then push again"
  findings+=("$pg_deferral_finding")
  worst=fail
}

# Stop escape guard (B-ESC). A Stop let through on its second consecutive
# block of the same file set writes an escaped record ("unverified" starting
# "escaped", shape: core-rules/hooks/lib/deps-heavy.sh). Clean escapes persist
# independently under <git-dir>/trellis-local/escaped-heads/<head>.json so later
# dirty Stops and ordinary deferrals cannot erase the refusal. Every push
# refuses a head such a record speaks for before any check runs; only a later
# clean Stop that verifies that exact head clears it.
# A symlinked, unreadable, oversized or unparseable record fails closed.
# pg_stop_escaped_record <head> prints the reason; status 1 when none applies.
pg_stop_escaped_record() {
  local head="$1" gdir tl eh_dir eh lv out rc=0 jq_rc=0 sz
  [ -n "$head" ] || return 1
  if ! gdir="$(git -C "$PROJECT_DIR" rev-parse --path-format=absolute --git-dir 2>/dev/null)" || [ -z "$gdir" ]; then
    printf '%s\n' "escaped (unreadable git directory)"
    return 0
  fi
  tl="$gdir/trellis-local"
  eh_dir="$tl/escaped-heads"
  eh="$eh_dir/$head.json"
  lv="$tl/last-verified.json"
  # A trellis-local or escaped-heads that is a symlink or not a directory hides
  # the record Stop meant to write there: refuse rather than read it as absent.
  if [ -L "$tl" ] || { [ -e "$tl" ] && [ ! -d "$tl" ]; }; then
    printf '%s\n' "escaped (unreadable trellis-local directory)"
    return 0
  fi
  if [ -L "$eh_dir" ] || { [ -e "$eh_dir" ] && [ ! -d "$eh_dir" ]; }; then
    printf '%s\n' "escaped (unreadable escaped-heads directory)"
    return 0
  fi
  if [ -L "$eh" ] || { [ -e "$eh" ] && { [ ! -f "$eh" ] || [ ! -r "$eh" ]; }; }; then
    printf '%s\n' "escaped (unreadable escaped-head record)"
    return 0
  fi
  if [ -L "$lv" ]; then
    printf '%s\n' "escaped (unreadable last-verified.json symlink)"
    return 0
  fi
  if [ -e "$lv" ] && { [ ! -f "$lv" ] || [ ! -r "$lv" ]; }; then
    printf '%s\n' "escaped (unreadable last-verified.json)"
    return 0
  fi
  [ -e "$eh" ] || [ -e "$lv" ] || return 1
  if command -v python3 >/dev/null 2>&1; then
    out="$(python3 -I -B -c '
import json, os, sys
eh_path, lv_path, head = sys.argv[1], sys.argv[2], sys.argv[3]

def load(path, label):
    try:
        with open(path, "rb") as handle:
            raw = handle.read((1 << 20) + 1)
        if len(raw) > (1 << 20):
            return None, f"escaped (oversized {label})"
        doc = json.loads(raw)
    except Exception:
        return None, f"escaped (unreadable {label})"
    if not isinstance(doc, dict):
        return None, f"escaped (unreadable {label})"
    return doc, None

def head_bound_escape_ok(doc):
    if not isinstance(doc.get("tree_clean"), bool):
        return False
    if "committed_code" in doc and not isinstance(doc.get("committed_code"), bool):
        return False
    return doc.get("tree_clean") is True or doc.get("committed_code") is True

if os.path.exists(eh_path):
    doc, err = load(eh_path, "escaped-head record")
    if err is not None:
        print(err)
        sys.exit(0)
    unv = doc.get("unverified")
    if doc.get("head") != head or not head_bound_escape_ok(doc) or not (isinstance(unv, str) and unv.startswith("escaped")):
        print("escaped (malformed escaped-head record)")
        sys.exit(0)
    print(unv)
    sys.exit(0)

if os.path.exists(lv_path):
    doc, err = load(lv_path, "last-verified.json")
    if err is not None:
        print(err)
        sys.exit(0)
    if doc.get("head") == head:
        unv = doc.get("unverified")
        if isinstance(unv, str) and unv.startswith("escaped"):
            cc = doc.get("committed_code")
            if "committed_code" in doc and not isinstance(cc, bool):
                print("escaped (malformed last-verified.json)")
                sys.exit(0)
            if doc.get("tree_clean") is not False or cc is True:
                print(unv)
                sys.exit(0)
sys.exit(3)
' "$eh" "$lv" "$head" 2>/dev/null)" || rc=$?
    if [ "$rc" -eq 3 ]; then
      return 1
    elif [ "$rc" -eq 0 ] && [ -n "$out" ]; then
      printf '%s\n' "$out"
      return 0
    fi
  fi
  if command -v jq >/dev/null 2>&1; then
    if [ -e "$eh" ]; then
      if sz="$(wc -c < "$eh" 2>/dev/null)" && [ "${sz//[[:space:]]/}" -le 1048576 ] 2>/dev/null; then
        jq_rc=0
        out="$(jq -r --arg head "$head" '
          if type != "object" then "ESC\nescaped (unreadable escaped-head record)"
          elif .head != $head
            or (.tree_clean | type != "boolean")
            or (has("committed_code") and (.committed_code | type != "boolean"))
            or ((.tree_clean != true) and (.committed_code != true))
          then "ESC\nescaped (malformed escaped-head record)"
          elif (.unverified | type == "string" and startswith("escaped")) then "ESC\n" + .unverified
          else "ESC\nescaped (malformed escaped-head record)" end
        ' "$eh" 2>/dev/null)" || jq_rc=$?
        if [ "$jq_rc" -eq 0 ] && [[ "$out" == $'ESC\n'* ]]; then
          printf '%s\n' "${out#$'ESC\n'}"
          return 0
        fi
      fi
      printf '%s\n' "escaped (unreadable escaped-head record)"
      return 0
    fi
    if [ -e "$lv" ]; then
      if sz="$(wc -c < "$lv" 2>/dev/null)" && [ "${sz//[[:space:]]/}" -le 1048576 ] 2>/dev/null; then
        jq_rc=0
        out="$(jq -r --arg head "$head" '
          if type != "object" then "ESC\nescaped (unreadable last-verified.json)"
          elif .head != $head then "NONE"
          elif (.unverified | type == "string" and startswith("escaped")) then
            if has("committed_code") and (.committed_code | type != "boolean") then "ESC\nescaped (malformed last-verified.json)"
            elif (.tree_clean != false) or (.committed_code == true) then "ESC\n" + .unverified
            else "NONE" end
          else "NONE" end
        ' "$lv" 2>/dev/null)" || jq_rc=$?
        if [ "$jq_rc" -eq 0 ]; then
          if [ "$out" = "NONE" ]; then
            return 1
          elif [[ "$out" == $'ESC\n'* ]]; then
            printf '%s\n' "${out#$'ESC\n'}"
            return 0
          fi
        fi
      fi
      printf '%s\n' "escaped (unreadable last-verified.json)"
      return 0
    fi
    return 1
  fi
  printf '%s\n' "escaped (unreadable last-verified.json)"
  return 0
}

pg_stop_escape_guard() {
  [ "$pg_push_mode" -eq 1 ] || return 0
  local head reason
  head="${docs_head:-$(git -C "$PROJECT_DIR" rev-parse -q --verify 'HEAD^{commit}' 2>/dev/null || true)}"
  reason="$(pg_stop_escaped_record "$head")" || return 0
  pg_log fail "Tests & coverage"
  pg_finding "tests: stop escape: the last Stop on ${head:0:12} recorded unverified status '${reason}'; fix the failing checks and verify cleanly before pushing"
  pg_finding "Tests: not run"
  exit 1
}
pg_push_mode=0
[ "$(pg_parse_mode "$@")" != push ] || pg_push_mode=1
pg_stop_escape_guard

pg_pytest_config() {
  [ -f "$1" ] || return 1
  case "${1##*/}" in
    pytest.ini|.pytest.ini) return 0 ;;
    pyproject.toml) grep -Eq '^[[:space:]]*\[[[:space:]]*tool\.pytest(\.ini_options)?[[:space:]]*\]' "$1" ;;
    setup.cfg) grep -Eq '^[[:space:]]*\[tool:pytest\]' "$1" ;;
    tox.ini) grep -Eq '^[[:space:]]*\[pytest\]' "$1" ;;
  esac
}

pg_add_missing_suite() {
  auto_missing_suites="${auto_missing_suites:+$auto_missing_suites, }$1"
}

pg_add_nested_pytest_root() {
  local root="$1" known
  for known in ${nested_pytest_roots[@]+"${nested_pytest_roots[@]}"}; do
    [ "$known" != "$root" ] || return 0
  done
  nested_pytest_roots+=("$root")
}

# Match the Stop hook's npm-init placeholder exclusion. This inventory
# cannot use the root script detector's coarse grep fallback: an unreadable
# or unparseable manifest cannot establish that the nested package has no test.
pg_nested_js_test() {
  local status=0
  [ -f "$1" ] && [ ! -L "$1" ] || return 2
  jq -es --arg placeholder 'echo "Error: no test specified" && exit 1' '
    if length == 1 and (.[0] | type == "object") then
      .[0].scripts.test | type == "string" and length > 0 and . != $placeholder
    else
      error("expected one package object")
    end
  ' "$1" >/dev/null 2>&1 || status=$?
  case "$status" in 0|1) return "$status" ;; *) return 2 ;; esac
}

# Segment-aware glob matcher for PROCESS_GATE_SUITE_EXCLUDE_PATHS (Bash 3.2 safe).
pg_suite_path_glob_matches() {
  local path="$1" pattern="$2" part="${1%%/*}" glob="${2%%/*}"
  if [ "$glob" = '**' ]; then
    [ "$pattern" != '**' ] || return 0
    pg_suite_path_glob_matches "$path" "${pattern#*/}" && return 0
    case "$path" in */*) pg_suite_path_glob_matches "${path#*/}" "$pattern" && return 0 ;; esac
    return 1
  fi
  # shellcheck disable=SC2053 # $glob is deliberately an unquoted pattern
  [[ "$part" == $glob ]] || return 1
  case "$pattern" in
    */*) case "$path" in */*) pg_suite_path_glob_matches "${path#*/}" "${pattern#*/}" ;; *) return 1 ;; esac ;;
    *) [[ "$path" != */* ]] ;;
  esac
}

# Workspace-only glob matcher with pnpm/npm dot:false semantics: a wildcard
# segment (`*`, `?`, `**`) never matches a dot-prefixed directory unless the
# pattern segment itself begins with `.`. Base-approved PROCESS_GATE_SUITE_EXCLUDE_PATHS
# continues to use pg_suite_path_glob_matches unchanged.
pg_suite_ws_glob_matches() {
  local path="$1" pattern="$2" part="${1%%/*}" glob="${2%%/*}"
  if [ "$glob" = '**' ]; then
    if [ "$pattern" = '**' ]; then
      case "/$path" in */.*) return 1 ;; esac
      return 0
    fi
    pg_suite_ws_glob_matches "$path" "${pattern#*/}" && return 0
    case "$part" in .*) return 1 ;; esac
    case "$path" in */*) pg_suite_ws_glob_matches "${path#*/}" "$pattern" && return 0 ;; esac
    return 1
  fi
  case "$part" in
    .*) case "$glob" in .*) ;; *) return 1 ;; esac ;;
  esac
  # shellcheck disable=SC2053 # $glob is deliberately an unquoted pattern
  [[ "$part" == $glob ]] || return 1
  case "$pattern" in
    */*) case "$path" in */*) pg_suite_ws_glob_matches "${path#*/}" "${pattern#*/}" ;; *) return 1 ;; esac ;;
    *) [[ "$path" != */* ]] ;;
  esac
}
# Check whether <dir> is an explicit first-party workspace member declared in
# root package.json, pnpm-workspace.yaml, Cargo.toml or go.work.
pg_suite_workspace_patterns=()
pg_suite_workspace_uncertain=0
pg_suite_workspace_nonjs_uncertain=0
pg_suite_base_workspace_patterns=()
pg_suite_base_workspace_uncertain=0
pg_suite_base_workspace_nonjs_uncertain=0
pg_suite_moved_paths=()
pg_suite_workspace_loaded=0
pg_suite_base_workspace_loaded=0

pg_suite_workspace_helper() {
  local skill_real
  skill_real="$(unset CDPATH; cd -P -- "$SKILL_DIR" 2>/dev/null && pwd -P)" || return 1
  if [ -f "$skill_real/../../../scripts/lib/suite_workspace.py" ]; then
    printf '%s\n' "$skill_real/../../../scripts/lib/suite_workspace.py"
    return 0
  fi
  return 1
}

pg_read_workspace_patterns() {
  local mode="$1" target="$2" rev="${3:-}" helper="" out="" rc=0 line saw_meta=0
  _pg_ws_out_patterns=()
  _pg_ws_out_uncertain=0
  _pg_ws_out_nonjs_uncertain=0
  if helper="$(pg_suite_workspace_helper)" && command -v python3 >/dev/null 2>&1; then
    if [ "$mode" = root ]; then
      out="$(python3 -I -B "$helper" --tagged --root "$target" 2>/dev/null)" || rc=$?
    else
      out="$(python3 -I -B "$helper" --tagged --git-dir "$target" --rev "$rev" 2>/dev/null)" || rc=$?
    fi
    while IFS= read -r line; do
      [ -z "$line" ] && continue
      case "$line" in
        $'meta\tuncertain:js') saw_meta=1; _pg_ws_out_uncertain=1 ;;
        $'meta\tuncertain:other') saw_meta=1; _pg_ws_out_uncertain=1; _pg_ws_out_nonjs_uncertain=1 ;;
        *) _pg_ws_out_patterns+=("$line") ;;
      esac
    done <<< "$out"
    if [ "$rc" -ne 0 ] && [ "$saw_meta" -eq 0 ]; then
      _pg_ws_out_uncertain=1
      _pg_ws_out_nonjs_uncertain=1
    fi
    return 0
  fi
  if [ "$mode" = root ]; then
    if [ -e "$target/pnpm-workspace.yaml" ] || [ -L "$target/pnpm-workspace.yaml" ]; then
      _pg_ws_out_uncertain=1
    fi
    if [ -e "$target/Cargo.toml" ] || [ -L "$target/Cargo.toml" ] ||
       [ -e "$target/go.work" ] || [ -L "$target/go.work" ]; then
      _pg_ws_out_uncertain=1
      _pg_ws_out_nonjs_uncertain=1
    fi
    if [ -e "$target/package.json" ] || [ -L "$target/package.json" ]; then
      if [ -f "$target/package.json" ] && [ ! -L "$target/package.json" ] && command -v jq >/dev/null 2>&1 &&
         out="$(jq -r '
           def safe_list:
             if any(contains("\n") or contains("\r") or contains("\u0000") or test("^\\s|\\s$")) then error("unsafe workspace entry")
             else .[] end;
           if type != "object" then error("not object")
           elif .workspaces == null then empty
           elif (.workspaces | type == "array") and (.workspaces | all(type == "string")) then (.workspaces | safe_list)
           elif (.workspaces | type == "object") and ((.workspaces.packages == null) or ((.workspaces.packages | type == "array") and (.workspaces.packages | all(type == "string")))) then ((.workspaces.packages // []) | safe_list)
           else error("unsupported workspaces")
           end
         ' "$target/package.json" 2>/dev/null)"; then
        local bs='\' seen_neg=0 chk=""
        while IFS= read -r line; do
          [ -z "$line" ] || {
            case "$line" in
              '!!'*) _pg_ws_out_uncertain=1; continue ;;
              '!'*) seen_neg=1; chk="${line#!}" ;;
              *)
                if [ "$seen_neg" -eq 1 ]; then
                  _pg_ws_out_uncertain=1
                  continue
                fi
                chk="$line"
                ;;
            esac
            case "$chk" in
              /*) _pg_ws_out_uncertain=1; continue ;;
            esac
            while [ "${chk%/}" != "$chk" ]; do chk="${chk%/}"; done
            case "$chk" in
              ''|'.'|*'/.'|'**'|*'/**'|*'!'*|*'?'*|*'{'*|*'}'*|*'('*|*')'*|*'['*|*']'*|*"$bs"*|*'"'*|*"'"*|*'|'*|*'`'*|*'$'*|*'//'*|*'/./'*|*'..'*)
                _pg_ws_out_uncertain=1 ;;
              *) _pg_ws_out_patterns+=("js	$line") ;;
            esac
          }
        done <<< "$out"
      else
        _pg_ws_out_uncertain=1
      fi
    fi
  else
    _pg_ws_out_uncertain=1
    local c_rc=0 g_rc=0
    pg_base_entry "$target" "$rev" Cargo.toml || c_rc=$?
    pg_base_entry "$target" "$rev" go.work || g_rc=$?
    if [ "$c_rc" -ne 1 ] || [ "$g_rc" -ne 1 ]; then
      _pg_ws_out_nonjs_uncertain=1
    fi
  fi
  return 0
}

pg_load_suite_workspace_patterns() {
  [ "$pg_suite_workspace_loaded" -eq 0 ] || return 0
  pg_suite_workspace_loaded=1
  local -a _pg_ws_out_patterns=()
  local _pg_ws_out_uncertain=0 _pg_ws_out_nonjs_uncertain=0
  pg_read_workspace_patterns root "$PROJECT_DIR"
  pg_suite_workspace_patterns=(${_pg_ws_out_patterns[@]+"${_pg_ws_out_patterns[@]}"})
  pg_suite_workspace_uncertain="$_pg_ws_out_uncertain"
  pg_suite_workspace_nonjs_uncertain="$_pg_ws_out_nonjs_uncertain"
}

pg_load_suite_base_workspace_patterns() {
  [ "$pg_suite_base_workspace_loaded" -eq 0 ] || return 0
  pg_suite_base_workspace_loaded=1
  pg_suite_base_workspace_patterns=()
  pg_suite_base_workspace_uncertain=0
  pg_suite_base_workspace_nonjs_uncertain=0
  [ -n "$docs_base" ] || { pg_suite_base_workspace_uncertain=1; pg_suite_base_workspace_nonjs_uncertain=1; return 0; }
  local -a _pg_ws_out_patterns=()
  local _pg_ws_out_uncertain=0 _pg_ws_out_nonjs_uncertain=0
  pg_read_workspace_patterns git "$PROJECT_DIR" "$docs_base"
  pg_suite_base_workspace_patterns=(${_pg_ws_out_patterns[@]+"${_pg_ws_out_patterns[@]}"})
  pg_suite_base_workspace_uncertain="$_pg_ws_out_uncertain"
  pg_suite_base_workspace_nonjs_uncertain="$_pg_ws_out_nonjs_uncertain"
}

_pg_suite_dir_has_member_manifest() {
  local mode="$1" dir="$2" kind="$3"
  if [ "$mode" = base ]; then
    if [ "$kind" = js ]; then
      pg_base_entry "$PROJECT_DIR" "$docs_base" "$dir/package.json" && return 0
      return 1
    fi
    pg_base_entry "$PROJECT_DIR" "$docs_base" "$dir/go.mod" && return 0
    pg_base_entry "$PROJECT_DIR" "$docs_base" "$dir/Cargo.toml" && return 0
    return 1
  fi
  if [ "$kind" = js ]; then
    [ -f "$PROJECT_DIR/$dir/package.json" ] && return 0
    return 1
  fi
  [ -f "$PROJECT_DIR/$dir/go.mod" ] || [ -f "$PROJECT_DIR/$dir/Cargo.toml" ]
}

_pg_suite_cargo_prefix_covers() {
  local mode="$1" prefix="$2" path="$3" rev="${4:-$docs_base}" helper="" manifest=""
  [ -n "$prefix" ] || return 1
  if [ "$prefix" = "." ]; then
    manifest="Cargo.toml"
  else
    manifest="$prefix/Cargo.toml"
  fi
  if [ "$mode" = base ]; then
    pg_base_entry "$PROJECT_DIR" "$rev" "$manifest" || return 1
    if helper="$(pg_suite_workspace_helper)" && command -v python3 >/dev/null 2>&1; then
      python3 -I -B "$helper" --git-dir "$PROJECT_DIR" --rev "$rev" --cargo-prefix="$prefix" --cargo-vendor-path="$path" >/dev/null 2>&1 && return 0
    fi
    return 1
  fi
  [ -f "$PROJECT_DIR/$manifest" ] || return 1
  if helper="$(pg_suite_workspace_helper)" && command -v python3 >/dev/null 2>&1; then
    python3 -I -B "$helper" --root "$PROJECT_DIR" --cargo-prefix="$prefix" --cargo-vendor-path="$path" >/dev/null 2>&1 && return 0
  fi
  return 1
}

_pg_suite_vendor_prefix_established() {
  local mode="$1" prefix="$2" path="$3" rev="${4:-$docs_base}" rc=0
  [ -n "$prefix" ] || return 1
  if [ "$mode" = base ]; then
    if pg_base_entry "$PROJECT_DIR" "$rev" "$prefix/go.mod" &&
       pg_base_entry "$PROJECT_DIR" "$rev" "$prefix/vendor/modules.txt"; then
      return 0
    fi
    if pg_base_entry "$PROJECT_DIR" "$rev" "$prefix/composer.json"; then
      if pg_base_entry "$PROJECT_DIR" "$rev" "$prefix/vendor/autoload.php"; then
        return 0
      fi
      rc=0
      pg_base_entry "$PROJECT_DIR" "$rev" "$prefix/vendor/composer" || rc=$?
      [ "$rc" -ne 3 ] || return 0
    fi
    if pg_base_entry "$PROJECT_DIR" "$rev" "$prefix/Gemfile"; then
      rc=0
      pg_base_entry "$PROJECT_DIR" "$rev" "$prefix/vendor/bundle" || rc=$?
      [ "$rc" -ne 3 ] || return 0
    fi
    _pg_suite_cargo_prefix_covers base "$prefix" "$path" "$rev" && return 0
    return 1
  fi
  if [ -f "$PROJECT_DIR/$prefix/go.mod" ] && [ -f "$PROJECT_DIR/$prefix/vendor/modules.txt" ]; then
    return 0
  fi
  if [ -f "$PROJECT_DIR/$prefix/composer.json" ] && {
    [ -f "$PROJECT_DIR/$prefix/vendor/autoload.php" ] || [ -d "$PROJECT_DIR/$prefix/vendor/composer" ];
  }; then
    return 0
  fi
  if [ -f "$PROJECT_DIR/$prefix/Gemfile" ] && [ -d "$PROJECT_DIR/$prefix/vendor/bundle" ]; then
    return 0
  fi
  _pg_suite_cargo_prefix_covers head "$prefix" "$path" && return 0
  return 1
}

_pg_suite_cargo_any_ancestor_covers() {
  local mode="$1" anc="$2" path="$3" rev="${4:-$docs_base}"
  while [ -n "$anc" ]; do
    _pg_suite_cargo_prefix_covers "$mode" "$anc" "$path" "$rev" && return 0
    case "$anc" in
      */*) anc="${anc%/*}" ;;
      *) break ;;
    esac
  done
  _pg_suite_cargo_prefix_covers "$mode" "." "$path" "$rev" && return 0
  return 1
}

_pg_suite_vendor_boundary_established() {
  local mode="$1" vendor_dir="$2" path="$3" rev="${4:-$docs_base}"
  local immediate="${vendor_dir%/vendor}"
  _pg_suite_vendor_prefix_established "$mode" "$immediate" "$path" "$rev" && return 0
  case "$immediate" in
    */*) _pg_suite_cargo_any_ancestor_covers "$mode" "${immediate%/*}" "$path" "$rev" && return 0 ;;
    *) _pg_suite_cargo_prefix_covers "$mode" "." "$path" "$rev" && return 0 ;;
  esac
  return 1
}

# Evaluates JS and non-JS workspace patterns independently for a single directory.
# Sets _pg_ws_matched_js, _pg_ws_negated_js, _pg_ws_matched_other, _pg_ws_negated_other.
_pg_suite_dir_matches_workspace_patterns() {
  local dir="$1" is_nm="$2" raw_pat kind pat neg
  _pg_ws_matched_js=0
  _pg_ws_negated_js=0
  _pg_ws_matched_other=0
  _pg_ws_negated_other=0
  shift 2
  for raw_pat in "$@"; do
    kind="other"
    pat="$raw_pat"
    case "$raw_pat" in
      $'\t'*) pat="${raw_pat#$'\t'}" ;;
      *$'\t'*) kind="${raw_pat%%$'\t'*}"; pat="${raw_pat#*$'\t'}" ;;
    esac
    neg=0
    case "$pat" in
      '!'*) neg=1; pat="${pat#!}" ;;
    esac
    while [ "${pat#./}" != "$pat" ]; do pat="${pat#./}"; done
    while [ "${pat%/}" != "$pat" ]; do pat="${pat%/}"; done
    [ -n "$pat" ] || continue
    # pnpm and npm workspace discovery ignores **/node_modules/**; never let a JS
    # workspace pattern promote tracked node_modules dependencies.
    if [ "$is_nm" -eq 1 ] && [ "$kind" = js ]; then
      continue
    fi
    if pg_suite_ws_glob_matches "$dir" "$pat"; then
      if [ "$kind" = js ]; then
        if [ "$neg" -eq 1 ]; then
          _pg_ws_matched_js=0
          _pg_ws_negated_js=1
        else
          _pg_ws_matched_js=1
          _pg_ws_negated_js=0
        fi
      else
        if [ "$neg" -eq 1 ]; then
          _pg_ws_matched_other=0
          _pg_ws_negated_other=1
        else
          _pg_ws_matched_other=1
          _pg_ws_negated_other=0
        fi
      fi
    fi
  done
}

pg_suite_matches_workspace_patterns() {
  local mode="$1" path="$2" dir seg is_nm=0 js_blocked=0 other_blocked=0
  local _pg_ws_matched_js=0 _pg_ws_negated_js=0 _pg_ws_matched_other=0 _pg_ws_negated_other=0
  shift 2
  case "$path" in
    */*) dir="${path%/*}" ;;
    *) return 1 ;;
  esac
  case "$path" in
    node_modules/*|*/node_modules/*) is_nm=1 ;;
  esac
  while :; do
    _pg_suite_dir_matches_workspace_patterns "$dir" "$is_nm" "$@"
    if [ "$js_blocked" -eq 0 ]; then
      if [ "$_pg_ws_matched_js" -eq 1 ] && _pg_suite_dir_has_member_manifest "$mode" "$dir" js; then
        return 0
      fi
      if [ "$_pg_ws_negated_js" -eq 1 ] && _pg_suite_dir_has_member_manifest "$mode" "$dir" js; then
        js_blocked=1
      fi
    fi
    if [ "$other_blocked" -eq 0 ]; then
      if [ "$_pg_ws_matched_other" -eq 1 ] && _pg_suite_dir_has_member_manifest "$mode" "$dir" other; then
        return 0
      fi
      if [ "$_pg_ws_negated_other" -eq 1 ] && _pg_suite_dir_has_member_manifest "$mode" "$dir" other; then
        other_blocked=1
      fi
    fi
    seg="${dir##*/}"
    case "$seg" in
      node_modules|third_party) return 1 ;;
      vendor)
        case "$dir" in
          */vendor)
            _pg_suite_vendor_boundary_established "$mode" "$dir" "$path" && return 1 ;;
          *) return 1 ;;
        esac
        ;;
    esac
    case "$dir" in
      */*) dir="${dir%/*}" ;;
      *) return 1 ;;
    esac
  done
}

pg_suite_is_workspace_member() {
  pg_suite_matches_workspace_patterns head "$1" \
    ${pg_suite_workspace_patterns[@]+"${pg_suite_workspace_patterns[@]}"}
}

# Shared manifest and pytest configuration names (aligned with
# scripts/lib/gate_verdict.py PYTEST_CONFIGS and RUNNER_CONFIGS).
pg_is_manifest_or_pytest_config() {
  case "${1##*/}" in
    package.json|go.mod|go.work|Cargo.toml|pytest.ini|.pytest.ini|pyproject.toml|setup.cfg|tox.ini|conftest.py)
      return 0 ;;
    *) return 1 ;;
  esac
}

pg_suite_is_manifest_path() {
  pg_is_manifest_or_pytest_config "$1" && return 0
  case "${1##*/}" in
    test_*.py|*_test.py) return 0 ;;
    *) return 1 ;;
  esac
}

pg_suite_has_vendor_segment() {
  case "$1" in
    vendor/*|*/vendor/*|third_party/*|*/third_party/*|node_modules/*|*/node_modules/*) return 0 ;;
    *) return 1 ;;
  esac
}

pg_suite_is_excluded_by_config() {
  local path="$1" pat
  for pat in ${PROCESS_GATE_SUITE_EXCLUDE_PATHS[@]+"${PROCESS_GATE_SUITE_EXCLUDE_PATHS[@]}"}; do
    while [ "${pat#./}" != "$pat" ]; do pat="${pat#./}"; done
    while [ "${pat%/}" != "$pat" ]; do pat="${pat%/}"; done
    [ -n "$pat" ] || continue
    case "$pat" in
      *[*?\[]*)
        pg_suite_path_glob_matches "$path" "$pat" && return 0
        case "$pat" in
          *'/**') ;;
          *) pg_suite_path_glob_matches "$path" "$pat/**" && return 0 ;;
        esac
        ;;
      *)
        case "$path" in
          "$pat"|"$pat"/*) return 0 ;;
        esac
        ;;
    esac
  done
  return 1
}

pg_suite_is_established_nested_vendor_at_rev() {
  local rev="$1" path="$2" rest="$2" prefix="" head_part=""
  case "$path" in
    */vendor/*)
      _pg_suite_cargo_any_ancestor_covers base "${path%/vendor/*}" "$path" "$rev" && return 0
      ;;
    *) return 1 ;;
  esac
  while :; do
    if [ -n "$prefix" ]; then
      case "$rest" in
        vendor/*)
          prefix="$prefix/vendor"
          _pg_suite_vendor_prefix_established base "$prefix" "$path" "$rev" && return 0
          rest="${rest#vendor/}"
          continue
          ;;
      esac
    fi
    case "$rest" in
      */vendor/*)
        head_part="${rest%%/vendor/*}"
        if [ -n "$prefix" ]; then
          prefix="$prefix/vendor/$head_part"
        else
          prefix="$head_part"
        fi
        _pg_suite_vendor_prefix_established base "$prefix" "$path" "$rev" && return 0
        rest="${rest#*/vendor/}"
        ;;
      *) break ;;
    esac
  done
  return 1
}

# Classify a move/delete source path strictly against the base tree's
# workspace declarations, dependency markers, and approved exclusions.
# Returns 0 only when the source was demonstrably excluded at base; returns 1
# for included or uncertain sources so they are preserved across moves.
pg_suite_path_excluded_at_base() {
  local path="$1"
  pg_suite_is_excluded_by_config "$path" && return 0
  pg_load_suite_base_workspace_patterns
  pg_suite_matches_workspace_patterns base "$path" \
    ${pg_suite_base_workspace_patterns[@]+"${pg_suite_base_workspace_patterns[@]}"} && return 1
  case "$path" in
    node_modules/*|*/node_modules/*)
      [ "$pg_suite_base_workspace_nonjs_uncertain" -eq 1 ] && return 1
      return 0 ;;
    vendor/*|third_party/*|*/third_party/*)
      [ "$pg_suite_base_workspace_uncertain" -eq 1 ] && return 1
      return 0 ;;
    */vendor/*)
      [ "$pg_suite_base_workspace_uncertain" -eq 1 ] && return 1
      pg_suite_is_established_nested_vendor_at_rev "$docs_base" "$path" && return 0
      return 1
      ;;
  esac
  return 1
}

pg_suite_move_names_match() {
  local a="$1" b="$2"
  [ "$a" = "$b" ] && return 0
  # Pair default pytest forms (test_<stem>.py <-> <stem>_test.py) in either
  # direction so filenames matching both forms (e.g. test_api_test.py) pair
  # with both test_test_api.py and api_test_test.py.
  case "$a" in
    test_*.py)
      [ "${b%_test.py}" != "$b" ] && [ "${a#test_}" = "${b%_test.py}.py" ] && return 0 ;;
  esac
  case "$b" in
    test_*.py)
      [ "${a%_test.py}" != "$a" ] && [ "${b#test_}" = "${a%_test.py}.py" ] && return 0 ;;
  esac
  return 1
}

# Detect first-party suites moved under vendor/, third_party/ or node_modules/
# between docs_base and docs_head so a rename cannot silently hide a suite.
pg_load_suite_moved_paths() {
  pg_suite_moved_paths=()
  [ -n "$docs_base" ] && [ -n "$docs_head" ] && [ "$docs_base" != "$docs_head" ] || return 0
  local empty_tree
  empty_tree="$(git -C "$PROJECT_DIR" hash-object -t tree /dev/null 2>/dev/null || true)"
  local st old_p new_p
  local -a deleted_names=() added_vendor=()
  while IFS= read -r -d '' st; do
    case "$st" in
      R*|C*)
        IFS= read -r -d '' old_p || break
        IFS= read -r -d '' new_p || break
        if pg_suite_is_manifest_path "$new_p" && pg_suite_has_vendor_segment "$new_p"; then
          if [ "$docs_base" = "$empty_tree" ] || ! pg_suite_path_excluded_at_base "$old_p"; then
            pg_suite_moved_paths+=("$new_p")
          fi
        fi
        ;;
      D)
        IFS= read -r -d '' old_p || break
        if pg_suite_is_manifest_path "$old_p"; then
          if [ "$docs_base" != "$empty_tree" ] && ! pg_suite_path_excluded_at_base "$old_p"; then
            deleted_names+=("${old_p##*/}")
          fi
        fi
        ;;
      A)
        IFS= read -r -d '' new_p || break
        if pg_suite_is_manifest_path "$new_p" && pg_suite_has_vendor_segment "$new_p"; then
          added_vendor+=("$new_p")
        fi
        ;;
      *)
        IFS= read -r -d '' _ || break
        ;;
    esac
  done < <(git -C "$PROJECT_DIR" diff --name-status -M --find-renames -z "$docs_base" "$docs_head" -- 2>/dev/null)
  local dname aname ap
  for ap in ${added_vendor[@]+"${added_vendor[@]}"}; do
    aname="${ap##*/}"
    for dname in ${deleted_names[@]+"${deleted_names[@]}"}; do
      if pg_suite_move_names_match "$dname" "$aname"; then
        pg_suite_moved_paths+=("$ap")
        break
      fi
    done
  done
}

pg_suite_is_moved_first_party() {
  local path="$1" mp
  for mp in ${pg_suite_moved_paths[@]+"${pg_suite_moved_paths[@]}"}; do
    [ "$path" != "$mp" ] || return 0
  done
  return 1
}

# An established nested <prefix>/vendor/ tree carries concrete dependency-manager
# markers beside it; an unmarked nested domain directory like services/vendor/portal
# is ambiguous and must stay in inventory unless classified in base config.
pg_suite_is_established_nested_vendor() {
  local path="$1" rest="$1" prefix="" head_part=""
  case "$path" in
    */vendor/*)
      _pg_suite_cargo_any_ancestor_covers head "${path%/vendor/*}" "$path" && return 0
      ;;
    *) return 1 ;;
  esac
  while :; do
    if [ -n "$prefix" ]; then
      case "$rest" in
        vendor/*)
          prefix="$prefix/vendor"
          _pg_suite_vendor_prefix_established head "$prefix" "$path" && return 0
          rest="${rest#vendor/}"
          continue
          ;;
      esac
    fi
    case "$rest" in
      */vendor/*)
        head_part="${rest%%/vendor/*}"
        if [ -n "$prefix" ]; then
          prefix="$prefix/vendor/$head_part"
        else
          prefix="$head_part"
        fi
        _pg_suite_vendor_prefix_established head "$prefix" "$path" && return 0
        rest="${rest#*/vendor/}"
        ;;
      *) break ;;
    esac
  done
  return 1
}

# Exclude base-approved PROCESS_GATE_SUITE_EXCLUDE_PATHS and established vendored
# dependency trees, while retaining moved first-party suites, explicit workspace
# members, uncertain workspace manifests, and ambiguous nested */vendor/* domain directories.
pg_suite_path_excluded() {
  local path="$1"
  pg_suite_is_excluded_by_config "$path" && return 0
  pg_suite_is_moved_first_party "$path" && return 1
  pg_suite_is_workspace_member "$path" && return 1
  case "$path" in
    node_modules/*|*/node_modules/*)
      [ "$pg_suite_workspace_nonjs_uncertain" -eq 1 ] && return 1
      return 0 ;;
    vendor/*|third_party/*|*/third_party/*)
      [ "$pg_suite_workspace_uncertain" -eq 1 ] && return 1
      return 0 ;;
    */vendor/*)
      [ "$pg_suite_workspace_uncertain" -eq 1 ] && return 1
      pg_suite_is_established_nested_vendor "$path" && return 0
      return 1
      ;;
  esac
  return 1
}

# Read the complete listing before interpreting it. A short-reading probe
# under pipefail can report SIGPIPE from Git as though no suite were present.
pg_inventory_suites() {
  local path dir config root_label status
  pg_load_suite_workspace_patterns
  pg_load_suite_moved_paths
  for config in pytest.ini .pytest.ini pyproject.toml setup.cfg tox.ini; do
    if pg_pytest_config "$config"; then root_pytest=1; fi
  done
  if [ -f conftest.py ]; then root_pytest=1; fi

  if ! pg_suite_inventory="$(umask 077; mktemp "${TMPDIR:-/tmp}/pg-suite-inventory.XXXXXXXX")" ||
    ! git ls-files -z -- Cargo.lock ':(glob)**/Cargo.toml' \
      ':(glob)**/go.mod' ':(glob)**/go.work' ':(glob)**/package.json' \
      ':(glob)**/pytest.ini' ':(glob)**/.pytest.ini' ':(glob)**/pyproject.toml' \
      ':(glob)**/setup.cfg' ':(glob)**/tox.ini' ':(glob)**/conftest.py' \
      ':(glob)**/test_*.py' ':(glob)**/*_test.py' \
      > "$pg_suite_inventory" 2>/dev/null; then
    auto_inventory_unavailable=1
    return 0
  fi
  while IFS= read -r -d '' path; do
    pg_suite_is_excluded_by_config "$path" && continue
    case "$path" in
      conftest.py|test_*.py|*_test.py|*/conftest.py|*/test_*.py)
        # Default test names can live in ordinary subdirectories below an
        # explicit workspace member (e.g. vendor/portal/tests/test_app.py).
        # Walk up to the nearest package/pytest boundary before applying the
        # dependency default, without letting a parent rescue tests inside an
        # intervening nested dependency subtree.
        dir="$path"
        local found_boundary=0 bfile="" rel_under=""
        while [[ "$dir" = */* ]]; do
          dir="${dir%/*}"
          for bfile in pyproject.toml setup.cfg pytest.ini .pytest.ini tox.ini; do
            if [ -f "./$dir/$bfile" ]; then
              found_boundary=1
              break 2
            fi
          done
        done
        if [ "$found_boundary" -eq 1 ]; then
          pg_suite_is_excluded_by_config "$dir/$bfile" && continue
          rel_under="${path#"$dir"/}"
          case "$rel_under" in
            node_modules/*|*/node_modules/*|vendor/*|*/vendor/*|third_party/*|*/third_party/*)
              pg_suite_path_excluded "$path" && continue ;;
            *)
              if pg_suite_path_excluded "$path" && pg_suite_path_excluded "$dir/$bfile"; then
                continue
              fi ;;
          esac
          pg_add_nested_pytest_root "$dir"
          continue
        fi
        pg_suite_path_excluded "$path" && continue
        root_pytest=1
        continue
        ;;
    esac
    pg_suite_path_excluded "$path" && continue
    case "$path" in
      Cargo.lock) root_cargo_lock=1 ;;
      Cargo.toml) root_cargo=1 ;;
      */Cargo.toml) nested_cargo_manifests+=("$path") ;;
      */go.mod|*/go.work)
        # A root go test ./... stops at module boundaries. An autodetected
        # Makefile target does not establish which modules or workspaces ran.
        printf -v root_label '%q' "${path%/*}"
        case "$path" in
          */go.mod) pg_add_missing_suite "Go (go test at $root_label)" ;;
          */go.work) pg_add_missing_suite "Go workspace (go test at $root_label)" ;;
        esac
        ;;
      */package.json)
        # A root package test script can run arbitrary commands. Package
        # manager workspace membership alone does not prove test coverage.
        status=0
        pg_nested_js_test "./$path" || status=$?
        case "$status" in
          0)
            printf -v root_label '%q' "${path%/*}"
            pg_add_missing_suite "JavaScript (package.json test at $root_label)"
            ;;
          2) auto_inventory_unavailable=1 ;;
        esac
        ;;
      */pytest.ini|*/.pytest.ini|*/pyproject.toml|*/setup.cfg|*/tox.ini)
        if pg_pytest_config "./$path"; then pg_add_nested_pytest_root "${path%/*}"; fi
        ;;
    esac
  done < "$pg_suite_inventory"
}

# Cargo itself knows the workspace members, including glob and auto-members.
# Ask for metadata only when it can prove that a root run covers nested crates.
pg_cargo_workspace_members() {
  cargo metadata --format-version 1 --no-deps --locked --offline 2>/dev/null |
    python3 -I -c '
import json
import os
import sys

metadata = json.load(sys.stdin)
members = set(metadata["workspace_members"])
packages = {package["id"]: package["manifest_path"] for package in metadata["packages"]}
for member in members:
    path = os.path.relpath(packages[member])
    sys.stdout.buffer.write(os.fsencode(path) + b"\0")
' > "$pg_suite_inventory" 2>/dev/null
}

# Record whether all ordinary commands were unset before applying fast-push
# overrides. Fast overrides apply per-stage first so self-contained fast
# commands never depend on package-manager availability, while any remaining
# unset stages still autodetect independently.
pg_ordinary_unset=0
if [ -z "${PROCESS_GATE_TYPECHECK_CMD:-}${PROCESS_GATE_LINT_CMD:-}${PROCESS_GATE_TEST_CMD:-}" ]; then
  pg_ordinary_unset=1
fi
pg_ordinary_test_declared=0
[ -z "${PROCESS_GATE_TEST_CMD:-}" ] || pg_ordinary_test_declared=1

if [ "$pg_fast_push" -eq 1 ]; then
  # Under fast push (split=1), standalone typecheck and lint always run
  # directly rather than relying on a full battery that may be narrowed or
  # stopped at the push cap. Apply each fast override only to its own stage.
  PROCESS_GATE_TEST_COVERS_STATIC=()
  [ -z "${PROCESS_GATE_FAST_TYPECHECK_CMD:-}" ] || PROCESS_GATE_TYPECHECK_CMD="$PROCESS_GATE_FAST_TYPECHECK_CMD"
  [ -z "${PROCESS_GATE_FAST_LINT_CMD:-}" ] || PROCESS_GATE_LINT_CMD="$PROCESS_GATE_FAST_LINT_CMD"
  if [ -n "${PROCESS_GATE_FAST_TEST_CMD:-}" ]; then
    PROCESS_GATE_TEST_CMD="$PROCESS_GATE_FAST_TEST_CMD"
    pg_fast_test_override=1
  fi
fi

pg_missing_pm=""
pg_pm_missing_typecheck=0
pg_pm_missing_lint=0
pg_pm_missing_tests=0
pg_typecheck_stage_supplied=1
pg_lint_stage_supplied=1
auto_typecheck_language=""
auto_lint_language=""

# Auto-detect only for stages not already supplied (skipping package-manager
# detection completely when every stage is already configured).
if [ "$pg_ordinary_unset" -eq 1 ] && {
  [ -z "${PROCESS_GATE_TYPECHECK_CMD:-}" ] ||
  [ -z "${PROCESS_GATE_LINT_CMD:-}" ] ||
  [ -z "${PROCESS_GATE_TEST_CMD:-}" ];
}; then
  pg_typecheck_stage_supplied=0
  [ -z "${PROCESS_GATE_TYPECHECK_CMD:-}" ] || pg_typecheck_stage_supplied=1
  pg_lint_stage_supplied=0
  [ -z "${PROCESS_GATE_LINT_CMD:-}" ] || pg_lint_stage_supplied=1
  pg_test_stage_supplied=0
  [ -z "${PROCESS_GATE_TEST_CMD:-}" ] || pg_test_stage_supplied=1
  root_pytest=0
  root_cargo=0
  root_cargo_lock=0
  nested_pytest_roots=()
  nested_cargo_manifests=()
  if [ "$pg_test_stage_supplied" -eq 0 ]; then
    pg_inventory_suites
  else
    [ ! -f Cargo.toml ] || root_cargo=1
    [ ! -f Cargo.lock ] || root_cargo_lock=1
  fi
  PM="$(pg_resolve_pm "$PROJECT_DIR")"
  pg_pm_available=0
  if [ -n "$PM" ] && [ -f "package.json" ]; then
    if command -v "$PM" >/dev/null 2>&1; then
      pg_pm_available=1
    else
      pg_missing_pm="$PM"
    fi
  fi
  # `$PM run <script>` is the portable form across pnpm/npm/yarn/bun — bare
  # `npm typecheck`/`npm lint` are invalid (npm only aliases test/start/stop).
  # Only build the command when package.json actually declares the script and
  # the resolved package manager is on PATH; otherwise leave the cmd EMPTY so
  # only stages that need the missing tool warn while runnable stages execute.
  if [ "$pg_pm_available" -eq 1 ]; then
    if pg_has_npm_script typecheck && [ -z "${PROCESS_GATE_TYPECHECK_CMD:-}" ]; then
      PROCESS_GATE_TYPECHECK_CMD="$PM run typecheck"
      auto_typecheck_language=js
    fi
    if pg_has_npm_script lint && [ -z "${PROCESS_GATE_LINT_CMD:-}" ]; then
      PROCESS_GATE_LINT_CMD="$PM run lint"
      auto_lint_language=js
    fi
    if pg_has_npm_script test && [ -z "${PROCESS_GATE_TEST_CMD:-}" ]; then
      PROCESS_GATE_TEST_CMD="$PM run test"
      auto_test_language=js
    fi
  fi

  # Fast local JS/TS binary fallback when package.json omits scripts.typecheck /
  # scripts.lint (or PM is absent) and dependencies are installed in node_modules/.bin.
  if [ -z "${PROCESS_GATE_TYPECHECK_CMD:-}" ] && [ -f "tsconfig.json" ] && [ -d "node_modules" ]; then
    if [ -x "node_modules/.bin/tsrs" ]; then
      PROCESS_GATE_TYPECHECK_CMD="node_modules/.bin/tsrs --noEmit"
      auto_typecheck_language=js
    elif [ -x "node_modules/.bin/tsgo" ]; then
      PROCESS_GATE_TYPECHECK_CMD="node_modules/.bin/tsgo --noEmit"
      auto_typecheck_language=js
    elif [ -x "node_modules/.bin/tsc" ]; then
      PROCESS_GATE_TYPECHECK_CMD="node_modules/.bin/tsc --noEmit"
      auto_typecheck_language=js
    fi
  fi
  if [ -z "${PROCESS_GATE_LINT_CMD:-}" ] && [ -d "node_modules" ]; then
    if [ -x "node_modules/.bin/oxlint" ] && {
      [ -f ".oxlintrc.json" ] || compgen -G "oxlint.config.*" >/dev/null ||
      grep -q '"oxlint"' package.json 2>/dev/null;
    }; then
      PROCESS_GATE_LINT_CMD="node_modules/.bin/oxlint"
      auto_lint_language=js
    elif [ -x "node_modules/.bin/biome" ] && { [ -f "biome.json" ] || [ -f "biome.jsonc" ]; }; then
      PROCESS_GATE_LINT_CMD="node_modules/.bin/biome check ."
      auto_lint_language=js
    elif [ -x "node_modules/.bin/eslint" ] && {
      compgen -G ".eslintrc*" >/dev/null || compgen -G "eslint.config.*" >/dev/null;
    }; then
      PROCESS_GATE_LINT_CMD="node_modules/.bin/eslint . --quiet"
      auto_lint_language=js
    fi
  fi

  # Record per-stage missing-PM status only for stages still empty that
  # declare the corresponding package.json script.
  if [ -n "$pg_missing_pm" ]; then
    if [ -z "${PROCESS_GATE_TYPECHECK_CMD:-}" ] && pg_has_npm_script typecheck; then
      pg_pm_missing_typecheck=1
    fi
    if [ -z "${PROCESS_GATE_LINT_CMD:-}" ] && pg_has_npm_script lint; then
      pg_pm_missing_lint=1
    fi
    if [ -z "${PROCESS_GATE_TEST_CMD:-}" ] && pg_has_npm_script test; then
      pg_pm_missing_tests=1
    fi
  fi

  # Python toolchain detection (order: uv → pdm → bare pyproject). A project
  # configured by mypy.ini alone is a Python project too.
  if [ -z "${PM:-}" ] && { [ -f "pyproject.toml" ] || [ -f "mypy.ini" ] || [ -f ".mypy.ini" ] || [ "$root_pytest" -eq 1 ]; }; then
    if   [ -f "uv.lock" ];     then PY_RUN="uv run"
    elif [ -f "pdm.lock" ];    then PY_RUN="pdm run"
    else PY_RUN="python -m"
    fi

    # Default typecheck: mypy if configured (pyproject [tool.mypy] or mypy.ini).
    # Pyright is opt-in via explicit PROCESS_GATE_TYPECHECK_CMD override.
    # Config-presence is NOT enough (DL-P7-07): also probe that the tool is
    # RUNNABLE in its own env via the EXACT `$PY_RUN <tool>` invocation form
    # (so `python -m mypy`, `uv run mypy` each resolve a
    # venv/uv-managed tool; `--version` is fast and side-effect-free). A
    # configured-but-not-installed tool leaves the cmd EMPTY → run_check WARNs
    # (couldn't-run), instead of failing at runtime → BLOCK.
    # A files list in mypy's config is its target set (Stop defers it here);
    # a positional . would replace that list, so it is passed only without one.
    if { grep -q '^\[tool\.mypy\]' pyproject.toml 2>/dev/null || [ -f "mypy.ini" ] || [ -f ".mypy.ini" ]; } && $PY_RUN mypy --version >/dev/null 2>&1; then
      if [ -z "${PROCESS_GATE_TYPECHECK_CMD:-}" ]; then
        if pg_mypy_config_files; then
          PROCESS_GATE_TYPECHECK_CMD="$PY_RUN mypy"
        else
          PROCESS_GATE_TYPECHECK_CMD="$PY_RUN mypy ."
        fi
        auto_typecheck_language=python
      fi
    fi

    # Default lint: ruff if configured and runnable.
    if { grep -q '^\[tool\.ruff\]' pyproject.toml 2>/dev/null || [ -f "ruff.toml" ]; } && $PY_RUN ruff --version >/dev/null 2>&1; then
      if [ -z "${PROCESS_GATE_LINT_CMD:-}" ]; then
        PROCESS_GATE_LINT_CMD="$PY_RUN ruff check ."
        auto_lint_language=python
      fi
    fi

    # Default tests: pytest if Stop would defer it and it is runnable.
    if [ "$root_pytest" -eq 1 ] && $PY_RUN pytest --version >/dev/null 2>&1; then
      if [ -z "${PROCESS_GATE_TEST_CMD:-}" ]; then
        PROCESS_GATE_TEST_CMD="$PY_RUN pytest"
        auto_test_language=python
      fi
    fi
  fi

  # Go toolchain detection (workspaces or single module).
  # Require `go` on PATH for the ENTIRE branch (DL-P7-07): a configured Go repo
  # with `go` off PATH would make `go vet`/`go test` (and any make target that
  # drives go) exit 127 at runtime → worst=fail → BLOCK. go-absent is
  # "couldn't-run", which the bright line maps to WARN, not fail — so when go
  # is absent we build NO go commands (all three downgrade to warn). This guard
  # also covers the make-target arm: a `make vet/test` that shells out to go
  # needs go present too.
  if [ -z "${PM:-}" ] && { [ -f "go.work" ] || [ -f "go.mod" ]; } && command -v go >/dev/null 2>&1; then
    # Go workspaces break `go vet ./...` and `go test ./...` from the repo
    # root — prefer a Makefile orchestrator if one exposes vet/lint/test
    # targets. Multi-language monorepos commonly use this pattern.
    if [ -f "Makefile" ] && grep -qE '^(vet|lint|test):' Makefile 2>/dev/null; then
      # PER-TARGET guard (DL-P7-09): the branch enters on ANY ONE of
      # vet/lint/test being a Makefile target, but each `make <target>` command
      # is built ONLY when that SPECIFIC target is declared. A Makefile that
      # declares only a subset (e.g. just `test:`) previously ran `make vet` /
      # `make lint` anyway — each exits 2 ("No rule to make target") → worst=fail
      # → BLOCK. A missing make target is "couldn't-run", which the bright line
      # maps to WARN: leave its cmd EMPTY so run_check downgrades it. A DECLARED
      # target whose recipe genuinely fails (`make test` exits 1) still hard-fails.
      if grep -qE '^vet:'  Makefile 2>/dev/null && [ -z "${PROCESS_GATE_TYPECHECK_CMD:-}" ]; then
        PROCESS_GATE_TYPECHECK_CMD="make vet"
        auto_typecheck_language=go
      fi
      if grep -qE '^lint:' Makefile 2>/dev/null && [ -z "${PROCESS_GATE_LINT_CMD:-}" ]; then
        PROCESS_GATE_LINT_CMD="make lint"
        auto_lint_language=go
      fi
      if grep -qE '^test:' Makefile 2>/dev/null && [ -z "${PROCESS_GATE_TEST_CMD:-}" ]; then
        PROCESS_GATE_TEST_CMD="make test"
        auto_test_language=go
      fi
    elif [ -f "go.work" ]; then
      # go.work workspace ROOT with no Makefile vet/lint/test target: the
      # root-level `go vet ./...` / `go test ./...` are BROKEN here (they exit
      # nonzero with "directory prefix . does not contain modules listed in
      # go.work") → would BLOCK. Leave typecheck/test UNDECLARED so they
      # downgrade to warn; do NOT build the broken root-level commands.
      # golangci-lint is still safe to declare (module-aware) when present.
      if command -v golangci-lint >/dev/null 2>&1 && [ -z "${PROCESS_GATE_LINT_CMD:-}" ]; then
        PROCESS_GATE_LINT_CMD="golangci-lint run ./..."
        auto_lint_language=go
      fi
    else
      # Single-module go.mod (no go.work, no Makefile targets): `go vet ./...`
      # and `go test ./...` are valid from the module root.
      if [ -z "${PROCESS_GATE_TYPECHECK_CMD:-}" ]; then
        PROCESS_GATE_TYPECHECK_CMD="go vet ./..."
        auto_typecheck_language=go
      fi
      if command -v golangci-lint >/dev/null 2>&1 && [ -z "${PROCESS_GATE_LINT_CMD:-}" ]; then
        PROCESS_GATE_LINT_CMD="golangci-lint run ./..."
        auto_lint_language=go
      fi
      if [ -z "${PROCESS_GATE_TEST_CMD:-}" ]; then
        PROCESS_GATE_TEST_CMD="go test ./..."
        auto_test_language=go
      fi
    fi
  fi

  # Rust: Stop defers cargo check, clippy and cargo test here. One command
  # covers a crate and a workspace; it runs only against a tracked lockfile,
  # so the gate neither resolves nor rewrites dependencies.
  if [ "$root_cargo" -eq 1 ] && [ "$root_cargo_lock" -eq 1 ] && command -v cargo >/dev/null 2>&1; then
    if [ -z "${PROCESS_GATE_TEST_CMD:-}" ]; then
      PROCESS_GATE_TEST_CMD="cargo test --workspace --locked"
      auto_test_language=rust
    fi
    if [ -z "${PROCESS_GATE_LINT_CMD:-}" ] && cargo clippy --version >/dev/null 2>&1; then
      PROCESS_GATE_LINT_CMD="cargo clippy --workspace --locked -- -D warnings"
      auto_cargo_clippy=1
      auto_lint_language=rust
    fi
  fi

  # Autodetection chooses one command; it cannot prove that command dispatches
  # the other detected languages. Every suite Stop defers that this command
  # does not run is named, so the scope is partial or not run, never full.
  # A base-declared command (or supplied fast test override) remains authoritative.
  if [ "$pg_test_stage_supplied" -eq 0 ]; then
    if [ -f package.json ] && pg_has_npm_script test; then
      if [ "$auto_test_language" != js ] && { [ "$pg_pm_missing_tests" -eq 0 ] || [ -n "${PROCESS_GATE_TEST_CMD:-}" ]; }; then
        pg_add_missing_suite 'JavaScript (package.json test)'
      fi
    fi
    if [ "$root_pytest" -eq 1 ] && [ "$auto_test_language" != python ]; then
      pg_add_missing_suite 'Python (pytest)'
    fi
    for pytest_root in ${nested_pytest_roots[@]+"${nested_pytest_roots[@]}"}; do
      printf -v pytest_root_label '%q' "$pytest_root"
      pg_add_missing_suite "Python (pytest at $pytest_root_label)"
    done
    if [ -f go.mod ] || [ -f go.work ]; then
      [ "$auto_test_language" = go ] || pg_add_missing_suite 'Go (go test)'
    fi
    if [ "$root_cargo" -eq 1 ] && [ "$auto_test_language" != rust ]; then
      pg_add_missing_suite 'Rust (cargo test --workspace --locked)'
    fi
    cargo_members=()
    if [ "$auto_test_language" = rust ] && [ "${nested_cargo_manifests[0]+present}" = present ] &&
      pg_cargo_workspace_members; then
      while IFS= read -r -d '' cargo_member; do
        cargo_members+=("$cargo_member")
      done < "$pg_suite_inventory"
    fi
    for cargo_manifest in ${nested_cargo_manifests[@]+"${nested_cargo_manifests[@]}"}; do
      cargo_covered=0
      for cargo_member in ${cargo_members[@]+"${cargo_members[@]}"}; do
        if [ "$cargo_manifest" = "$cargo_member" ]; then cargo_covered=1; break; fi
      done
      if [ "$cargo_covered" -eq 0 ]; then
        printf -v cargo_root_label '%q' "${cargo_manifest%/*}"
        pg_add_missing_suite "Rust (cargo test --workspace --locked at $cargo_root_label)"
      fi
    done
  fi
fi

# Docs-only Tests path (C08, Sol's FOLD-GATE rule). The test battery is
# narrowed only when every path touched by every commit in the range is a
# passive Markdown record that the project's docs-only policy allows and does
# not deny, and that clears the built-in floor below. The policy is read from
# Git objects at the range's base, never from the range or the checkout: a
# candidate cannot widen its own exemption. Doubt runs the full battery: an
# unresolvable range, a non-ancestor start, a merge commit, an empty range, an
# unreadable or malformed policy, or any unknown path. Typecheck and lint still
# run; the battery is replaced by the policy's optional `tests` command.
PG_DOCS_POLICY_PATHS=(
  ".agents/skills/process-gate-local/docs-only-tests.policy"
  ".claude/skills/process-gate-local/docs-only-tests.policy"
)
docs_only_files=""
docs_only_cmd=""
docs_only_reason=""
docs_policy_oid=""
docs_policy_record=""
docs_policy_scope=legacy
docs_child_scope=0
docs_policy_helper="$SKILL_DIR/scripts/lib/docs-policy.py"
release_metadata_manifest=""
release_metadata_class=""
DOCS_ALLOW=()
DOCS_DENY=()

# Built-in floor, applied before and regardless of any policy. A path must be
# made of ordinary components (no dot-directories, spaces, controls or leading
# dashes), end in .md, and name no behaviour-bearing file or namespace. The
# deny half matches case-insensitively, so case aliases cannot slip through.
PG_DOCS_SAFE_RE='^[A-Za-z0-9_][A-Za-z0-9_.-]*(/[A-Za-z0-9_][A-Za-z0-9_.-]*)*$'
PG_DOCS_FLOOR_RE=(
  '(^|/)(core-rules|scripts|bin|hooks|skills|commands|agents|prompts|templates|tests?|__tests__|fixtures?|__fixtures__|testdata|__snapshots__|baselines?|spec|secrets?|credentials?)/'
  '(^|/)(SKILL|CLAUDE|AGENTS|GEMINI|CODEX|README|SETUP|INSTALL|prompt|targets)\.md$'
  '(^|/)[^/]*(VERSION|UPGRADING|secret|credential)[^/]*$'
)

PG_DOCS_PUSH_FLOOR='(^|/)(configs?|schemas?|workflows?|specs?|site|content|content-collections|generated|dist|build|examples?|notebooks?|manifests?|locks?)(/|\.md$)'

# Independently check the literal scope of a rule: ERE alternation must not
# broaden it. Contract-bearing implementation docs require exact paths.
pg_docs_push_anchor() {
  local re="$1" literal subtree subtree_re='^\^docs/([A-Za-z0-9_][A-Za-z0-9_-]*)/'
  literal="${re#^}"; literal="${literal%\$}"; literal="${literal//\\./.}"
  if [[ "$literal" =~ $PG_DOCS_SAFE_RE && "$literal" == docs/*.md && "$re" == "^${literal//./\\.}\$" ]]; then
    [[ "$2" == "$literal" ]]
  elif [[ "$re" =~ $subtree_re ]]; then
    subtree="${BASH_REMATCH[1]}"
    shopt -s nocasematch
    if [[ "$subtree" == implementation ]]; then shopt -u nocasematch; return 1; fi
    shopt -u nocasematch
    [[ "$2" == "docs/$subtree/"* ]]
  else
    return 1
  fi
}

pg_docs_denied() (
  local p="$1" re
  shopt -s nocasematch
  for re in ${DOCS_DENY[@]+"${DOCS_DENY[@]}"}; do
    if [[ "$p" =~ $re ]]; then return 0; fi
  done
  return 1
)

pg_docs_path_ok() {
  local p="$1" re rc=0
  [[ "$p" == *.md ]] || { docs_only_reason="$p: not a .md record"; return 1; }
  shopt -s nocasematch
  for re in "${PG_DOCS_FLOOR_RE[@]}"; do
    if [[ "$p" =~ $re ]]; then rc=1; break; fi
  done
  if [ "$docs_policy_scope" = push ] && [[ "$p" =~ $PG_DOCS_PUSH_FLOOR ]]; then rc=1; fi
  shopt -u nocasematch
  [ "$rc" -eq 0 ] || { docs_only_reason="$p: behaviour-bearing path"; return 1; }
  rc=1
  for re in ${DOCS_ALLOW[@]+"${DOCS_ALLOW[@]}"}; do
    if [[ "$p" =~ $re ]] && { [ "$docs_policy_scope" != push ] || pg_docs_push_anchor "$re" "$p"; }; then
      rc=0; break
    fi
  done
  [ "$rc" -eq 0 ] || { docs_only_reason="$p: not on the docs-only allowlist"; return 1; }
  if pg_docs_denied "$p"; then
    docs_only_reason="$p: denied by the docs-only policy"; return 1
  fi
}

# pg_docs_read_policy <base> -> 0 loaded, 1 unreadable/malformed, 3 absent.
pg_docs_read_policy() {
  local base="$1" body line kw rest n=0 rc=0 found='docs-only-tests.policy'
  docs_policy_oid="$(python3 -I -B "$docs_policy_helper" base "$base" "${PG_DOCS_POLICY_PATHS[@]}")" || rc=$?
  case "$rc" in
    0) ;;
    3) return 3 ;;
    *) docs_only_reason="${docs_policy_oid:-cannot verify base project manifest or policy}"; return 1 ;;
  esac
  body="$(git --no-replace-objects cat-file blob "$docs_policy_oid" 2>/dev/null)" ||
    { docs_only_reason="cannot read policy blob at the base"; return 1; }
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    line="${line%$'\r'}"
    line="${line#"${line%%[![:space:]]*}"}"
    case "$line" in ""|\#*) continue ;; esac
    kw="${line%%[[:space:]]*}"
    rest="${line#"$kw"}"
    rest="${rest#"${rest%%[![:space:]]*}"}"
    case "$kw" in
      allow|deny)
        if [ -z "$rest" ]; then
          docs_only_reason="policy $found: line $n: empty pattern"; return 1
        fi
        if [ "$kw" = allow ] && [[ "$rest" != ^*\$ ]]; then
          docs_only_reason="policy $found: line $n: allow pattern must be anchored ^...\$"; return 1
        fi
        # =~ itself returns 2 for a regex that does not compile.
        rc=0
        # shellcheck disable=SC2319
        [[ "" =~ $rest ]] || rc=$?
        if [ "$rc" -eq 2 ]; then
          docs_only_reason="policy $found: line $n: invalid regex"; return 1
        fi
        if [ "$kw" = allow ]; then DOCS_ALLOW+=("$rest"); else DOCS_DENY+=("$rest"); fi
        ;;
      scope)
        if [ "$rest" != push ] || [ "$docs_policy_scope" != legacy ]; then
          docs_only_reason="policy $found: line $n: invalid or duplicate scope"; return 1
        fi
        docs_policy_scope=push
        ;;
      class)
        if [[ "$rest" =~ ^release-metadata[[:space:]]+([A-Za-z0-9_./-]+\.json)$ ]] && [ -z "$release_metadata_manifest" ]; then
          release_metadata_manifest="${BASH_REMATCH[1]}"
        else
          docs_only_reason="policy $found: line $n: invalid or duplicate class"; return 1
        fi
        ;;
      tests)
        if [ -z "$rest" ] || [ -n "$docs_only_cmd" ]; then
          docs_only_reason="policy $found: line $n: one non-empty tests command allowed"; return 1
        fi
        docs_only_cmd="$rest"
        ;;
      *) docs_only_reason="policy $found: line $n: unknown keyword '$kw'"; return 1 ;;
    esac
  done <<<"$body"
  if [ "$docs_policy_scope" = push ] && [ -n "$release_metadata_manifest" ]; then
    docs_only_reason="policy $found: release-metadata class is not supported with scope push"; return 1
  fi
}

# Sets docs_only_files (the net changed-path count) when the range narrows.
# Silent when no range or no base policy; a notice for every other fallback.
pg_docs_only_eval() {
  local base="$docs_base" head="$docs_head" history paths path n rc=0
  [ -n "$base" ] && [ -n "$head" ] && [ "$base" = "$PG_CONFIG_BASE" ] || return 1
  pg_docs_read_policy "$base" || rc=$?
  case "$rc" in
    0) ;;
    3) return 1 ;;
    *) docs_only_note "$docs_only_reason"; return 1 ;;
  esac
  if [ "$docs_policy_scope" = push ] &&
    { [ -z "$_pg_tests_base" ] || [ "$pg_push_scope" != branch ] || [ "$protected_push" -eq 1 ] || [ "$docs_default_range" -eq 1 ]; }; then
    docs_only_note 'scope push requires an explicit branch-only, unprotected push range'; return 1
  fi
  if ! history="$(python3 -I -B "$docs_policy_helper" history "$base" "$head" "$docs_policy_scope")"; then
    docs_only_note "${history:-cannot verify docs-only history}"; return 1
  fi
  n="${history%%$'\n'*}"
  paths="${history#*$'\n'}"
  [[ "$n" =~ ^[1-9][0-9]*$ && "$paths" != "$history" ]] || { docs_only_note 'invalid path inventory'; return 1; }
  if [ -n "$release_metadata_manifest" ]; then
    local metadata_result metadata_only=1 metadata_rc=0
    local metadata_allowed='^(VERSION|core-rules/VERSION|CHANGELOG\.md|docs/adr/[A-Za-z0-9][A-Za-z0-9._-]*\.md)$'
    while IFS= read -r path; do
      [[ "$path" =~ $metadata_allowed ]] || metadata_only=0
      if pg_docs_denied "$path"; then
        docs_only_note "$path: denied by the base policy"; return 1
      fi
    done <<<"$paths"
    if [ "$metadata_only" -eq 1 ]; then
      # Freeze the helper and all local imports at the policy's trusted base.
      metadata_result="$(
        metadata_work="$(umask 077; mktemp -d "${TMPDIR:-/tmp}/trellis-metadata.XXXXXX")" || exit 1
        metadata_work="$(cd "$metadata_work" && pwd -P)" || exit 1
        trap 'rm -rf "$metadata_work"' EXIT
        # Keep the checkout layout: gate_verdict.py loads the native Cargo
        # helper from ../tests/helpers/ relative to itself.
        mkdir -p "$metadata_work/scripts/lib" "$metadata_work/scripts/tests/helpers" || exit 1
        for metadata_module in release_metadata.py gate_verdict.py gate_receipts.py receipt_provenance.py; do
          metadata_source="scripts/lib/$metadata_module"
          [ "$(git ls-tree "$base" -- "$metadata_source" | awk '{print $1}')" = 100644 ] || exit 1
          (umask 077; git show "$base:$metadata_source" > "$metadata_work/$metadata_source") || exit 1
        done
        # A base that predates the helper has no native identity to bind.
        # No case statement here: Bash 3.2 would end this command substitution
        # at the closing paren of a case pattern.
        metadata_source=scripts/tests/helpers/native-cargo-home.py
        metadata_mode="$(git ls-tree "$base" -- "$metadata_source" | awk '{print $1}')"
        if [ "$metadata_mode" = 100644 ] || [ "$metadata_mode" = 100755 ]; then
          (umask 077; git show "$base:$metadata_source" > "$metadata_work/$metadata_source") || exit 1
        elif [ -n "$metadata_mode" ]; then
          exit 1
        fi
        python3 -I -B "$metadata_work/scripts/lib/release_metadata.py" "$base" "$head" "$release_metadata_manifest"
      )" || metadata_rc=$?
      case "$metadata_rc" in
        0)
          docs_only_cmd="${metadata_result#*$'\t'}"
          if [ "${metadata_result%%$'\t'*}" != "$n" ] || [ "$docs_only_cmd" = "$metadata_result" ] || [ -z "$docs_only_cmd" ]; then
            docs_only_note 'invalid release-metadata result'; return 1
          fi
          docs_only_files="$n"
          release_metadata_class=1
          return 0
          ;;
        2) ;; # No release metadata changed; apply the ordinary docs class.
        *) docs_only_note "release-metadata requires a complete audit and full green base verdict"; return 1 ;;
      esac
    fi
  fi
  while IFS= read -r path; do
    pg_docs_path_ok "$path" || { docs_only_note "$docs_only_reason"; return 1; }
  done <<<"$paths"
  docs_only_files="$n"
}

docs_only_note() {
  printf 'process-gate: notice (docs-only: full tests — %s)\n' "$1" >&2
}

if [ -n "${PROCESS_GATE_TEST_CMD:-}" ]; then
  if [ "$tag_push" -eq 0 ] && [ "$pg_push_scope" != full ]; then pg_docs_only_eval || true; fi
  if [ -n "$docs_only_files" ]; then
    docs_battery=not-required
    [ -z "$docs_only_cmd" ] || docs_battery=targeted
    docs_policy_record="tests: docs-policy v1 base=$docs_base head=$docs_head policy=$docs_policy_oid paths=$docs_only_files battery=$docs_battery"
    PROCESS_GATE_TEST_CMD="$docs_only_cmd"
    if [ -n "$_pg_tests_base" ] && [ -z "$docs_only_cmd" ]; then
      tests_scope='no-tests: docs-only'
    fi
  fi
fi

# Gate-config-only push path. When an unprotected, non-tag push range changes
# only process-gate data files (local.config.sh and/or quarantine.tsv in the
# two harness twins) over a linear ancestor history and any file name present
# at head in both twins has the same blob ID, skip the test battery at push and
# warn: the base config itself may be what the PR fixes, the code at head is
# the base code, and merge/checks runs the full suite. Doubt runs full.
pg_gate_config_only_eval() {
  local base="$docs_base" head="$docs_head"
  [ "$pg_push_mode" -eq 1 ] && [ "$tag_push" -eq 0 ] && [ "$protected_push" -eq 0 ] &&
    [ "$pg_push_scope" != full ] && [ -z "$docs_only_files" ] &&
    [ -n "$base" ] && [ -n "$head" ] && [ "$base" = "${PG_CONFIG_BASE:-}" ] &&
    [ "$base" != "$head" ] || return 1
  command -v python3 >/dev/null 2>&1 || return 1
  python3 -I -B -c '
import os, re, subprocess, sys, unicodedata
from pathlib import Path

OID = re.compile(rb"[0-9a-f]{40}(?:[0-9a-f]{24})?\Z")
ALLOWED = {
    b".claude/skills/process-gate-local/local.config.sh",
    b".agents/skills/process-gate-local/local.config.sh",
    b".claude/skills/process-gate-local/quarantine.tsv",
    b".agents/skills/process-gate-local/quarantine.tsv",
}
NAMES = ("local.config.sh", "quarantine.tsv")

def refuse():
    sys.exit(1)

def git(*args, cwd=None):
    res = subprocess.run(
        ("git", "--no-replace-objects", "--literal-pathspecs", *args),
        cwd=cwd, env={**os.environ, "GIT_NO_LAZY_FETCH": "1"},
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False,
    )
    if res.returncode or res.stderr:
        refuse()
    return res.stdout

def records(data):
    if not data:
        return []
    parts = data.split(b"\0")
    if parts.pop() or not all(parts):
        refuse()
    return parts

def text_blob(oid):
    try:
        text = git("cat-file", "blob", oid).decode("utf-8")
    except UnicodeError:
        refuse()
    if any(unicodedata.category(c) == "Cc" and c not in "\t\r\n" for c in text):
        refuse()
    if text.lstrip("\ufeff").startswith(("version https://git-lfs", "version https://hawser.github.com/spec/")):
        refuse()

def changed_paths(parent, commit, checked):
    entries = records(git("diff-tree", "-r", "-z", "--raw", "--no-abbrev", "--no-renames",
                          "--no-commit-id", "--no-ext-diff", "--ignore-submodules=none",
                          parent, commit, "--"))
    if len(entries) % 2:
        refuse()
    paths = set()
    for meta, path in zip(entries[::2], entries[1::2]):
        if path not in ALLOWED or path in paths:
            refuse()
        paths.add(path)
        src, dst, old, new, status = meta.split(b" ")
        if status == b"A":
            if src != b":000000" or dst not in (b"100644", b"100755"):
                refuse()
        elif status == b"M":
            if src not in (b":100644", b":100755") or dst not in (b"100644", b"100755"):
                refuse()
        elif status == b"D":
            if src not in (b":100644", b":100755") or dst != b"000000":
                refuse()
        else:
            refuse()
        for mode, oid in ((src, old), (dst, new)):
            if not OID.fullmatch(oid) or len(oid) != len(commit) or (not oid.strip(b"0")) != mode.endswith(b"000000"):
                refuse()
            if oid.strip(b"0") and oid not in checked:
                text_blob(oid)
                checked.add(oid)
    return paths

def twin_blobs_at_head(head, twin):
    current_oid = head
    for step in (twin, "skills", "process-gate-local"):
        found_oid = None
        for entry in records(git("ls-tree", "-z", current_oid)):
            meta, sep, name_b = entry.partition(b"\t")
            if not sep:
                refuse()
            name = name_b.decode("utf-8", errors="surrogateescape")
            if name.casefold() == step.casefold():
                if name != step:
                    refuse()
                mode, kind, oid = meta.split(b" ")
                if (mode, kind) != (b"040000", b"tree") or not OID.fullmatch(oid):
                    refuse()
                found_oid = oid
        if found_oid is None:
            return None
        current_oid = found_oid
    blobs = {}
    wanted = {n.casefold(): n for n in NAMES}
    for entry in records(git("ls-tree", "-z", current_oid)):
        meta, sep, name_b = entry.partition(b"\t")
        if not sep:
            refuse()
        name = name_b.decode("utf-8", errors="surrogateescape")
        canonical = wanted.get(name.casefold())
        if canonical is not None:
            if name != canonical:
                refuse()
            mode, kind, oid = meta.split(b" ")
            if kind != b"blob" or mode not in (b"100644", b"100755") or not OID.fullmatch(oid):
                refuse()
            blobs[canonical] = oid
    return blobs

try:
    base = sys.argv[1].encode("ascii")
    head = sys.argv[2].encode("ascii")
    if not OID.fullmatch(base) or not OID.fullmatch(head) or len(base) != len(head) or base == head:
        refuse()
    root = Path.cwd()
    top = git("rev-parse", "--show-toplevel", cwd=root).removesuffix(b"\n")
    if Path(os.fsdecode(top)).resolve(strict=True) != root:
        refuse()
    if git("for-each-ref", "--format=%(refname)", "refs/replace/"):
        refuse()
    grafts = Path(os.fsdecode(git("rev-parse", "--git-path", "info/grafts").removesuffix(b"\n")))
    if os.path.lexists(grafts) and grafts.read_bytes():
        refuse()

    commits = [head]
    current = head
    touched, checked = set(), set()
    while current != base:
        header, sep, _body = git("cat-file", "commit", current).partition(b"\n\n")
        parents = [line[7:] for line in header.split(b"\n") if line.startswith(b"parent ")]
        if not sep or len(parents) != 1 or not OID.fullmatch(parents[0]) or len(parents[0]) != len(head):
            refuse()
        parent = parents[0]
        if parent in commits:
            refuse()
        touched.update(changed_paths(parent, current, checked))
        commits.append(parent)
        current = parent
    net = changed_paths(base, head, checked)
    if not net or not net <= touched:
        refuse()

    claude_blobs = twin_blobs_at_head(head, ".claude")
    agents_blobs = twin_blobs_at_head(head, ".agents")
    # Where both twin dirs exist at head, they must hold the same files with
    # the same blobs: a one-sided add or delete is drift, not config.
    if claude_blobs is not None and agents_blobs is not None and claude_blobs != agents_blobs:
        refuse()
except Exception:
    refuse()
' "$base" "$head" >/dev/null 2>&1
}

if pg_gate_config_only_eval; then
  gate_config_only_push=1
  tests_scope='deferred: gate-config-only push (merge runs the suite)'
  findings+=("tests: gate-config-only push — test battery deferred to merge")
  [ "$worst" != pass ] && [ "$worst" != notice ] || worst=warn
fi

# Shared clean-tree and exact-head check for both PROCESS_GATE_TEST_MAP and
# affected-test derivation: never narrow against a dirty checkout or a different HEAD.
pg_selector_checkout_matches_head() {
  local target_head="$1"
  [ -n "$target_head" ] || return 1
  if [ "$(git -C "$PROJECT_DIR" rev-parse HEAD 2>/dev/null || true)" != "$target_head" ]; then
    printf 'process-gate: full tests — HEAD differs from pushed range head\n' >&2
    return 1
  fi
  if ! git -C "$PROJECT_DIR" diff --quiet -- 2>/dev/null ||
     ! git -C "$PROJECT_DIR" diff --cached --quiet HEAD -- 2>/dev/null; then
    printf 'process-gate: full tests — tracked tree is dirty or unreadable\n' >&2
    return 1
  fi
  return 0
}

# Runner configuration and manifest guard (aligned with
# scripts/lib/gate_verdict.py REPORTER_CONFIGS/PYTEST_CONFIGS and
# references/tests.md): any match forces the full test suite.
pg_is_config_or_manifest_file() {
  local base="${1##*/}"
  pg_is_manifest_or_pytest_config "$base" && return 0
  case "$base" in
    *.config.*|*.conf.*|config.js|config.jsx|config.ts|config.tsx|config.mjs|config.cjs|\
    vitest.workspace.*|vitest.projects.*|\
    jest.setup.*|vitest.setup.*|setupTests.*|test-setup.*|test_setup.*|\
    setup.py|manage.py|noxfile.py|fabfile.py|\
    pnpm-workspace.yaml|tsconfig*.json|jsconfig*.json)
      return 0 ;;
  esac
  return 1
}

# Optional selector is trusted BASE code, used only for explicit branch pushes
# (or verified fast-push runs under PROCESS_GATE_SPLIT=1).
# Its diagnostic header is not a receipt: the command reports through the
# gate-range interface. An absent or undecidable map leaves the command full.
diff_tests_count=0
if [ -z "$docs_only_files" ] && [ "$gate_config_only_push" -eq 0 ] && [ -n "$_pg_tests_base" ] &&
   { [ "$pg_push_scope" = branch ] || [ "$pg_fast_push" -eq 1 ]; } && [ -n "${PROCESS_GATE_TEST_MAP:-}" ] &&
   [ "$pg_fast_test_override" -eq 0 ]; then
  if pg_selector_checkout_matches_head "$_pg_tests_head"; then
    if pg_base_path "$PROJECT_DIR" "$PG_CONFIG_BASE" "$PROCESS_GATE_TEST_MAP" &&
       selection="$(git show "$PG_CONFIG_BASE:$PROCESS_GATE_TEST_MAP" | PROCESS_GATE_TEST_SELECTION="${PROCESS_GATE_TEST_SELECTION:-auto}" python3 -I - "$RANGE")"; then
      while IFS= read -r test_file; do
        printf -v test_arg '%q' "--test-file=$test_file"
        PROCESS_GATE_TEST_CMD+=" $test_arg"
        diff_tests_count=$((diff_tests_count + 1))
      done <<< "${selection#*$'\n'}"
    else
      printf 'process-gate: full tests — selector unavailable or range not mapped\n' >&2
    fi
  fi
fi

# When fast push is active and neither PROCESS_GATE_FAST_TEST_CMD nor
# PROCESS_GATE_TEST_MAP narrowed tests, conservatively derive affected tests
# for standard autodetected runners (Go packages, Python pytest modules,
# local Vitest/Jest suites). Any config/manifest change, dirty tree, mismatched
# HEAD, uncertain inventory or unmapped file falls back to the full test command
# under the push cap. Merge/checks never call this.
pg_derive_fast_affected_tests() {
  [ "$pg_fast_push" -eq 1 ] && [ "$pg_fast_test_override" -eq 0 ] && [ "$diff_tests_count" -eq 0 ] &&
    [ -z "$docs_only_files" ] && [ "$gate_config_only_push" -eq 0 ] &&
    [ -n "$docs_base" ] && [ -n "$docs_head" ] && [ "$docs_base" != "$docs_head" ] &&
    [ -n "$auto_test_language" ] && [ "$auto_inventory_unavailable" -eq 0 ] && [ -z "$auto_missing_suites" ] || return 1

  pg_selector_checkout_matches_head "$docs_head" || return 1
  pg_load_suite_workspace_patterns
  pg_load_suite_moved_paths

  local changed_raw f dir rel_dir base stem cand quoted matched has_tracked_test
  local -a changed=() targets=() tracked_tests=() head_tree_files=()
  changed_raw="$(git -C "$PROJECT_DIR" diff --name-only --no-renames "$docs_base" "$docs_head" -- 2>/dev/null)" || return 1
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    changed+=("$f")
  done <<< "$changed_raw"
  [ "${#changed[@]}" -gt 0 ] || return 1

  # Any configuration or manifest edit forces the full suite under the push cap.
  for f in "${changed[@]}"; do
    pg_is_config_or_manifest_file "$f" && return 1
  done

  # Read tracked files strictly from the pushed commit ($docs_head), never from
  # untracked worktree files or a different checkout HEAD.
  while IFS= read -r -d '' cand; do
    [ -n "$cand" ] && head_tree_files+=("$cand")
  done < <(git -C "$PROJECT_DIR" ls-tree -r --name-only -z "$docs_head" 2>/dev/null)
  [ "${#head_tree_files[@]}" -gt 0 ] || return 1

  case "$auto_test_language" in
    go)
      [ "${PROCESS_GATE_TEST_CMD:-}" = "go test ./..." ] || return 1
      for f in "${changed[@]}"; do
        case "$f" in
          *.go) ;;
          *) return 1 ;;
        esac
        pg_suite_path_excluded "$f" && return 1
        case "$f" in
          */*) rel_dir="${f%/*}"; dir="./$rel_dir" ;;
          *) rel_dir="."; dir="." ;;
        esac
        has_tracked_test=0
        for cand in "${head_tree_files[@]}"; do
          case "$cand" in
            *_test.go)
              if [ "$rel_dir" = "." ]; then
                case "$cand" in */*) ;; *) has_tracked_test=1; break ;; esac
              else
                case "$cand" in
                  "$rel_dir"/*)
                    case "${cand#"$rel_dir"/}" in */*) ;; *) has_tracked_test=1; break ;; esac
                    ;;
                esac
              fi
              ;;
          esac
        done
        [ "$has_tracked_test" -eq 1 ] || return 1
        matched=0
        for cand in ${targets[@]+"${targets[@]}"}; do
          if [ "$cand" = "$dir" ]; then matched=1; break; fi
        done
        [ "$matched" -eq 1 ] || targets+=("$dir")
      done
      [ "${#targets[@]}" -gt 0 ] || return 1
      PROCESS_GATE_TEST_CMD="go test"
      for cand in "${targets[@]}"; do
        printf -v quoted '%q' "$cand"
        PROCESS_GATE_TEST_CMD+=" $quoted"
      done
      pg_fast_test_override=1
      return 0
      ;;
    python)
      case "${PROCESS_GATE_TEST_CMD:-}" in
        *' pytest') ;;
        *) return 1 ;;
      esac
      for cand in "${head_tree_files[@]}"; do
        case "${cand##*/}" in
          test_*.py|*_test.py)
            pg_suite_path_excluded "$cand" && continue
            tracked_tests+=("$cand")
            ;;
        esac
      done
      [ "${#tracked_tests[@]}" -gt 0 ] || return 1
      for f in "${changed[@]}"; do
        case "$f" in
          conftest.py|*/conftest.py) return 1 ;;
          *.py) ;;
          *) return 1 ;;
        esac
        pg_suite_path_excluded "$f" && return 1
        base="${f##*/}"
        matched=0
        case "$base" in
          test_*.py|*_test.py)
            for cand in "${tracked_tests[@]}"; do
              if [ "$cand" = "$f" ]; then
                targets+=("$f")
                matched=1
                break
              fi
            done
            ;;
          *)
            stem="${base%.py}"
            for cand in "${tracked_tests[@]}"; do
              case "${cand##*/}" in
                "test_${stem}.py"|"${stem}_test.py")
                  targets+=("$cand")
                  matched=1
                  ;;
              esac
            done
            ;;
        esac
        [ "$matched" -eq 1 ] || return 1
      done
      [ "${#targets[@]}" -gt 0 ] || return 1
      local -a uniq_targets=()
      while IFS= read -r cand; do
        [ -n "$cand" ] && uniq_targets+=("$cand")
      done < <(printf '%s\n' "${targets[@]}" | LC_ALL=C sort -u)
      for cand in "${uniq_targets[@]}"; do
        printf -v quoted '%q' "$cand"
        PROCESS_GATE_TEST_CMD+=" $quoted"
      done
      pg_fast_test_override=1
      return 0
      ;;
    js)
      local js_runner="" test_script=""
      if command -v jq >/dev/null 2>&1 && git -C "$PROJECT_DIR" cat-file -e "$docs_head:package.json" 2>/dev/null; then
        test_script="$(git -C "$PROJECT_DIR" show "$docs_head:package.json" 2>/dev/null | jq -r '.scripts.test // empty' 2>/dev/null || true)"
      fi
      case "$test_script" in
        vitest|'vitest run')
          [ -x "node_modules/.bin/vitest" ] && js_runner="node_modules/.bin/vitest run"
          ;;
        jest)
          [ -x "node_modules/.bin/jest" ] && js_runner="node_modules/.bin/jest"
          ;;
      esac
      [ -n "$js_runner" ] || return 1
      for cand in "${head_tree_files[@]}"; do
        case "${cand##*/}" in
          *.test.*|*.spec.*)
            pg_suite_path_excluded "$cand" && continue
            tracked_tests+=("$cand")
            ;;
        esac
      done
      [ "${#tracked_tests[@]}" -gt 0 ] || return 1
      for f in "${changed[@]}"; do
        case "$f" in
          *.js|*.jsx|*.ts|*.tsx|*.mjs|*.cjs) ;;
          *) return 1 ;;
        esac
        pg_suite_path_excluded "$f" && return 1
        base="${f##*/}"
        matched=0
        case "$base" in
          *.test.*|*.spec.*)
            for cand in "${tracked_tests[@]}"; do
              if [ "$cand" = "$f" ]; then
                targets+=("$f")
                matched=1
                break
              fi
            done
            ;;
          *)
            stem="${base%.*}"
            for cand in "${tracked_tests[@]}"; do
              case "${cand##*/}" in
                "${stem}.test."*|"${stem}.spec."*)
                  targets+=("$cand")
                  matched=1
                  ;;
              esac
            done
            ;;
        esac
        [ "$matched" -eq 1 ] || return 1
      done
      [ "${#targets[@]}" -gt 0 ] || return 1
      local -a uniq_js=()
      while IFS= read -r cand; do
        [ -n "$cand" ] && uniq_js+=("$cand")
      done < <(printf '%s\n' "${targets[@]}" | LC_ALL=C sort -u)
      PROCESS_GATE_TEST_CMD="$js_runner"
      for cand in "${uniq_js[@]}"; do
        printf -v quoted '%q' "$cand"
        PROCESS_GATE_TEST_CMD+=" $quoted"
      done
      pg_fast_test_override=1
      return 0
      ;;
    *) return 1 ;;
  esac
}
pg_derive_fast_affected_tests || true

# A passing verdict for the same committed tree, test command, runner,
# toolchain and platform replaces the Tests run (references/tests.md). The
# canonical local runner writes its own verdicts; any other project command is
# recorded here after a passing full run. A narrowed or docs-only range, a dirty
# checkout, a different gated HEAD, a tag push or `.trellis.json`
# gate.verdict_reuse=false misses and runs the command.
pg_autodetect_complete=1
if [ -z "$docs_only_files" ] && [ "$gate_config_only_push" -eq 0 ]; then
  if [ -n "$pg_missing_pm" ]; then
    if [ "$pg_pm_missing_typecheck" -eq 1 ] && [ -n "${PROCESS_GATE_TYPECHECK_CMD:-}" ]; then
      findings+=("typecheck: package manager '$pg_missing_pm' not on PATH — skipped JavaScript (package.json typecheck) (install $pg_missing_pm, or set PROCESS_GATE_TYPECHECK_CMD in local.config.sh)")
      if [ "$worst" = pass ] || [ "$worst" = notice ]; then worst=warn; fi
    fi
    if [ "$pg_pm_missing_lint" -eq 1 ] && [ -n "${PROCESS_GATE_LINT_CMD:-}" ]; then
      findings+=("lint: package manager '$pg_missing_pm' not on PATH — skipped JavaScript (package.json lint) (install $pg_missing_pm, or set PROCESS_GATE_LINT_CMD in local.config.sh)")
      if [ "$worst" = pass ] || [ "$worst" = notice ]; then worst=warn; fi
    fi
    if [ "$pg_pm_missing_tests" -eq 1 ] && [ -n "${PROCESS_GATE_TEST_CMD:-}" ]; then
      findings+=("tests: package manager '$pg_missing_pm' not on PATH — skipped JavaScript (package.json test) (install $pg_missing_pm, or set PROCESS_GATE_TEST_CMD in local.config.sh)")
      if [ "$worst" = pass ] || [ "$worst" = notice ]; then worst=warn; fi
    fi
  fi
  if [ "$auto_inventory_unavailable" -eq 1 ]; then
    pg_autodetect_complete=0
    findings+=("tests: tracked suite inventory unavailable; autodetection could not determine project-wide coverage")
  fi
  if [ -n "$auto_missing_suites" ]; then
    pg_autodetect_complete=0
    findings+=("tests: autodetection did not run $auto_missing_suites; declare PROCESS_GATE_TEST_CMD in process-gate-local/local.config.sh as a project-wide command")
  fi
  if [ "$pg_autodetect_complete" -eq 0 ] && [ "$worst" = pass ]; then worst=warn; fi
fi
PG_REUSED_VERDICT=""
PG_TAG_VERDICT=""
pg_verdict_helper="$SKILL_DIR/../../../scripts/lib/gate_verdict.py"
pg_verdict_args=()
pg_tests_passed=0
pg_tests_output=""
pg_is_local_runner() {
  [ "${PROCESS_GATE_TEST_CMD:-}" = 'python3 scripts/run-tests-local.py' ] ||
    [ "${PROCESS_GATE_TEST_CMD:-}" = 'python3 -I scripts/run-tests-local.py' ]
}
if [ "$tag_push" -eq 1 ] && [ -n "$release_tag" ] && [ "$(pg_parse_mode "$@")" = push ] && pg_is_local_runner; then
  if tag_result="$(python3 -I -B "$SKILL_DIR/../../../scripts/lib/tag_push_reuse.py" "$release_tag" "$RANGE")"; then
    PG_TAG_VERDICT="${tag_result%%$'\n'*}"
    PROCESS_GATE_TEST_CMD="${tag_result#*$'\n'}"
  fi
fi
# A forced-full run (PG_PUSH_TEST_SCOPE=full) or a run with incomplete
# autodetection never reuses a pass. The lookup still persists the run's
# intent so a failure invalidates passes for the same tree and command.
# Tag pushes keep their own verified path.
pg_verdict_reuse=0
if [ "$pg_push_scope" != full ] && [ "$pg_autodetect_complete" -eq 1 ] && [ "$pg_fast_push" -eq 0 ] && [ "$gate_config_only_push" -eq 0 ]; then
  pg_verdict_reuse=1
fi
pg_verdict_errors=()
pg_verdict_untracked=""
if [ "$pg_fast_push" -eq 0 ] && [ "$tag_push" -eq 0 ] && [ "$diff_tests_count" -eq 0 ] && [ -z "$docs_only_files" ] &&
  [ "$gate_config_only_push" -eq 0 ] && [ -n "${PROCESS_GATE_TEST_CMD:-}" ]; then
  # shellcheck source=lib/diff-base.sh
  . "$SKILL_DIR/scripts/lib/diff-base.sh"
  if db_resolve --range="$RANGE" >/dev/null 2>&1 && [ -n "$DB_HEAD_SHA" ]; then
    if pg_is_local_runner; then
      if [ "$pg_verdict_reuse" -eq 1 ] && [ -f scripts/lib/gate_verdict.py ]; then
        PG_REUSED_VERDICT="$(python3 -I -B scripts/run-tests-local.py --verdict-status "--head=$DB_HEAD_SHA" 2>/dev/null)" || PG_REUSED_VERDICT=""
      fi
    elif [ -f "$pg_verdict_helper" ] &&
      pg_verdict_inputs="$(umask 077; mktemp "${TMPDIR:-/tmp}/pg-verdict-inputs.XXXXXXXX")"; then
      pg_verdict_args=("--head=$DB_HEAD_SHA" "--command=$PROCESS_GATE_TEST_CMD" "--save=$pg_verdict_inputs"
        "--runner=$SKILL_DIR/scripts/check-tests.sh" "--runner=$SKILL_DIR/scripts/lib/common.sh")
      pg_verdict_lookup=("--owner-pid=$$")
      [ "$pg_verdict_reuse" -eq 1 ] || pg_verdict_lookup+=(--no-reuse)
      pg_verdict_status=0
      pg_verdict_out="$(python3 -I -B "$pg_verdict_helper" lookup "${pg_verdict_args[@]}" "${pg_verdict_lookup[@]}" 2>&1)" ||
        pg_verdict_status=$?
      case $pg_verdict_status in
        0) PG_REUSED_VERDICT="$pg_verdict_out" ;;
        1) [ -z "$pg_verdict_out" ] || pg_verdict_errors+=("$pg_verdict_out") ;;
        # No durable intent: running untracked could let a store repair revive
        # passes this run's failure supersedes, so the command does not run.
        3) pg_verdict_untracked="${pg_verdict_out:-lookup could not track the run}" ;;
        *) pg_verdict_errors+=("${pg_verdict_out:-lookup failed}") ;;
      esac
    fi
    # A reuse repeats the configured command's verdict; it claims nothing
    # about whether that command is the project's full suite.
    [ -z "$PG_REUSED_VERDICT" ] || tests_scope='reused: configured command'
  fi
fi

# Two ceilings, because `run_check` drives typecheck, lint AND tests through one
# code path. A project whose battery legitimately runs for hours has to raise the
# test ceiling, and while there was only one variable that raise silently removed
# the guard from typecheck and lint too — the two checks that should never take
# more than a few minutes and whose runaway is exactly what a timeout is for.
# Bound runaway test runs, not legitimate full suites: allow 90 minutes,
# including a shared database-lock wait (up to 900 s). Config loads from BASE,
# so a project cannot raise a too-short default in the same push that needs it.
PROCESS_GATE_TEST_TIMEOUT="${PROCESS_GATE_TEST_TIMEOUT:-5400}"
PROCESS_GATE_CHECK_TIMEOUT="${PROCESS_GATE_CHECK_TIMEOUT:-300}"

# Portable hard ceiling for every bounded command in this script -- the main
# checks and the optional mutation probe alike. GNU `timeout` is normally absent
# on macOS, so a `command -v timeout` guard with no fallback runs UNBOUNDED
# there: measured 2026-09-04, two `git push` runs sat in this file's test leg for
# 3h17m and 3h45m against a half-dead Docker daemon whose client calls never
# returned. The perl process-group pattern matches the reviewer/propose-rules
# guards; 125 means no bounded runner is available, 124/142 mean it timed out.
run_with_timeout() {
  local secs="$1"; shift
  if command -v timeout >/dev/null 2>&1; then
    local _t_rc=0
    timeout -k 5 "$secs" "$@" || _t_rc=$?
    [ "$_t_rc" -eq 137 ] && return 124
    return "$_t_rc"
  elif command -v gtimeout >/dev/null 2>&1; then
    local _t_rc=0
    gtimeout -k 5 "$secs" "$@" || _t_rc=$?
    [ "$_t_rc" -eq 137 ] && return 124
    return "$_t_rc"
  elif command -v perl >/dev/null 2>&1; then
    perl -e '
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
    return 125
  fi
}

# Which bounded runner this host actually has, resolved once. Empty means none
# is reachable on this PATH, which is a reportable condition rather than a
# reason to skip the check -- see run_check.
if command -v timeout >/dev/null 2>&1; then
  PG_TIMEOUT_RUNNER=timeout
elif command -v gtimeout >/dev/null 2>&1; then
  PG_TIMEOUT_RUNNER=gtimeout
elif command -v perl >/dev/null 2>&1; then
  PG_TIMEOUT_RUNNER=perl
else
  PG_TIMEOUT_RUNNER=""
fi
pg_unbounded_warned=no

# Machine-wide heavy-slot gate (spec 054). The test battery waits for a
# `trellis heavy` slot so parallel lanes on one host do not starve each other;
# the timeout starts once the slot is held, not while waiting for it. Only a
# known cap-1 installation (or no machine home) may use the legacy timer on a
# failed preflight. The battery is never retried outside the gate after launch.
PG_HEAVY_LAUNCHER=""
PG_HEAVY_PROTOCOL=""

pg_heavy_machine_cap() {
  local home="$1" path="$1/config.json" permissions config_permissions
  [ -d "$home" ] && [ ! -L "$home" ] && [ -f "$path" ] && [ ! -L "$path" ] || return 1
  # Mirror the stable launcher's private path checks, including Darwin ACLs
  # (an xattr can otherwise hide the ACL marker). Do not read project policy.
  case "$OSTYPE" in
    darwin*) permissions="$(/usr/bin/env LC_ALL=C /bin/ls -lde "$home" "$path" 2>/dev/null)" || return 1 ;;
    *)       permissions="$(/usr/bin/env LC_ALL=C /bin/ls -ld "$home" "$path" 2>/dev/null)" || return 1 ;;
  esac
  [[ "$permissions" == *$'\n'* && "${permissions#*$'\n'}" != *$'\n'* ]] || return 1
  config_permissions="${permissions#*$'\n'}"
  case "${permissions%% *}:${config_permissions%% *}" in *+*) return 1 ;; esac
  # Match the supervisor's JSON number typing. Invalid values normalize to 1
  # but still need a v2 runtime: they must not cause an ungated run.
  /usr/bin/env -i /usr/bin/perl -MFcntl=:DEFAULT -MJSON::PP -e '
    my ($home, $path) = @ARGV;
    my @dir = lstat($home);
    exit 1 unless @dir && -d _ && $dir[4] == $> && !($dir[2] & 0077);
    sysopen(my $fh, $path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) or exit 1;
    my @file = stat($fh);
    exit 1 unless @file && -f _ && $file[4] == $> && ($file[2] & 0400) && !($file[2] & 07077);
    my ($text, $chunk) = (q{}, q{});
    while (1) {
      my $n = read($fh, $chunk, 65536);
      exit 1 unless defined $n;
      last if $n == 0;
      $text .= $chunk;
    }
    close($fh) or exit 1;
    my $json = JSON::PP->new->utf8->allow_bignum;
    my $data = eval { $json->decode($text) };
    exit 1 unless ref($data) eq "HASH";
    my $raw = $data->{process_gate_slots};
    if (!exists $data->{process_gate_slots}) {
      print "1\n";
    } elsif (!ref($raw) && $json->allow_nonref->encode($raw) =~ /\A[12]\z/) {
      print "$raw\n";
    } else {
      print "normalized-1\n";
    }
  ' "$home" "$path" 2>/dev/null
}

pg_heavy_block() {
  pg_log fail "Tests & coverage"
  pg_finding "tests: heavy-gate-incompatible: $1"
  pg_finding "Repair the private machine config and install a matching launcher and release with trellis configure; verify with trellis heavy --check."
  pg_finding "Tests: not run"
  exit 1
}

pg_heavy_preflight() {
  local launcher="${PROCESS_GATE_HEAVY_LAUNCHER:-}" out rc reason cap line advertised="" count=0
  local user_home="${HOME:-}" home
  [ -n "${TRELLIS_HOME:-$user_home}" ] || pg_heavy_block 'HOME is required when TRELLIS_HOME is unset'
  home="${TRELLIS_HOME:-${user_home%/}/.trellis}"
  local ok_v2='^trellis heavy: ok \(heavy_slots=[1-9][0-9]*, heavy_light_slots=[1-9][0-9]*, process_gate_slots=([12]), process_gate_protocol=2, slots in /[^[:cntrl:]]+\)$'
  while [ "${home%/}" != "$home" ] && [ "$home" != / ]; do home="${home%/}"; done
  case "$home" in
    /|*$'\t'*|*$'\r'*|*$'\n'*|*/../*|*/..|*/./*|*/.|*//*|[!/]*)
      pg_heavy_block "invalid machine home: $home" ;;
  esac
  if [ ! -e "$home" ] && [ ! -L "$home" ]; then
    cap=1 # A conventional unmanaged host (or fenced test sandbox) has no machine home yet.
  elif ! cap="$(pg_heavy_machine_cap "$home")"; then
    pg_heavy_block "cannot establish process_gate_slots from $home/config.json"
  fi

  if [ -z "$launcher" ]; then
    launcher="$(command -v trellis 2>/dev/null || true)"
  fi
  if [ -z "$launcher" ] || [ ! -x "$launcher" ]; then
    reason="trellis launcher not found${launcher:+: $launcher}"
  elif out="$("$launcher" heavy --check 2>&1)"; then
    while IFS= read -r line; do
      if [[ "$line" =~ $ok_v2 ]]; then
        advertised="${BASH_REMATCH[1]}"
        count=$((count + 1))
      fi
    done <<< "$out"
    if { [ "$cap" = 1 ] && [ "$count" -eq 0 ]; } ||
      { [ "$count" -eq 1 ] && [ "$advertised" = "${cap#normalized-}" ]; }; then
      PG_HEAVY_LAUNCHER="$launcher"
      # Installed --check can be served by the launcher itself. Make the
      # actual payload prove support as well, before it starts the workload.
      [ "$cap" = 1 ] || PG_HEAVY_PROTOCOL=2
      return 0
    fi
    pg_heavy_block "trellis heavy --check did not advertise one matching process_gate_protocol=2 result for process_gate_slots=${cap#normalized-}"
  else
    rc=$?
    reason="trellis heavy --check exited $rc: $(printf '%s\n' "$out" | tail -n 1)"
  fi
  [ "$cap" = 1 ] || pg_heavy_block "$reason (process_gate_slots=${cap#normalized-} requires process_gate_protocol=2)"
  printf 'process-gate: notice (heavy-gate-unavailable: %s)\n' "$reason" >&2
}
# A narrowed range's tests command or the fast push profile is light: it never
# waits for a heavy slot.
if [ "$pg_fast_push" -eq 0 ] && [ -n "${PROCESS_GATE_TEST_CMD:-}" ] && [ -z "$docs_only_files" ] &&
  [ "$gate_config_only_push" -eq 0 ] && [ -z "$PG_REUSED_VERDICT" ] && [ -z "$PG_TAG_VERDICT" ]; then
  pg_heavy_preflight
fi

# Preserve complete failed-check output beside failed local-gate shard evidence.
# Keep only owner-private process-gate directories here; run-tests-local owns
# its separate token directories under the same failed-shards parent.
pg_failure_dir_mtime() {
  local dir="$1" stamp
  if [ "$(uname -s)" = Darwin ]; then
    stamp="$(stat -f '%m' "$dir" 2>/dev/null)" || return 1
  else
    stamp="$(stat -c '%Y' "$dir" 2>/dev/null)" || return 1
  fi
  case "$stamp" in ""|*[!0-9]*) return 1 ;; esac
  printf '%s\n' "$stamp"
}

pg_prune_failure_outputs() {
  local root="$1" uid candidate stamp best_index i kept=0
  local -a dirs=() mtimes=()
  uid="$(id -u)" || return 1
  find "$root" -mindepth 1 -maxdepth 1 -type d -name 'process-gate-failure.*' \
    -uid "$uid" -perm 0700 -mmin +10080 -exec rm -rf {} + 2>/dev/null || true
  while IFS= read -r -d '' candidate; do
    stamp="$(pg_failure_dir_mtime "$candidate" 2>/dev/null || true)"
    case "$stamp" in ""|*[!0-9]*) stamp=0 ;; esac
    dirs+=("$candidate")
    mtimes+=("$stamp")
  done < <(find "$root" -mindepth 1 -maxdepth 1 -type d -name 'process-gate-failure.*' \
    -uid "$uid" -perm 0700 -print0 2>/dev/null)
  [ "${#dirs[@]}" -gt 0 ] || return 0

  while [ "$kept" -lt 7 ]; do
    best_index=-1
    for i in "${!dirs[@]}"; do
      [ -n "${dirs[$i]}" ] || continue
      if [ "$best_index" -lt 0 ] || [ "${mtimes[$i]}" -gt "${mtimes[$best_index]}" ]; then
        best_index="$i"
      fi
    done
    [ "$best_index" -ge 0 ] || break
    dirs[$best_index]=""
    mtimes[$best_index]=""
    kept=$((kept + 1))
  done
  for candidate in "${dirs[@]}"; do
    [ -z "$candidate" ] || rm -rf "$candidate" 2>/dev/null || true
  done
}

pg_private_directory() {
  local path="$1" owner mode info
  [ -d "$path" ] && [ ! -L "$path" ] || return 1
  if [ "$(uname -s)" = Darwin ]; then
    info="$(stat -f '%u %Lp' "$path" 2>/dev/null)" || return 1
  else
    info="$(stat -c '%u %a' "$path" 2>/dev/null)" || return 1
  fi
  read -r owner mode <<<"$info"
  [ "$owner" = "$(id -u)" ] && [ "$mode" = 700 ]
}

# The managed push check runs with a private HOME inside its command scratch,
# which is deleted when the push ends. What it saves for the reader goes beside
# the check's other lasting files under TRELLIS_HOME instead.
pg_gate_state_root() (
  local path="${HOME:-}/.local/state/trellis-gate" ancestor suffix="" part
  case "${TRELLIS_HOME:-}" in
    /*) case "${HOME:-}" in
      "$TRELLIS_HOME"/state/scratch/.cmd.*/gate-home) path="$TRELLIS_HOME/state/gate-xdg/state/trellis-gate" ;;
    esac ;;
  esac
  path="${TRELLIS_GATE_STATE_DIR-$path}"
  [ -n "${TRELLIS_GATE_STATE_DIR+x}" ] || [ -n "${HOME:-}" ] || return 1
  case "$path" in /*) ;; *) return 1 ;; esac
  ancestor="$path"
  while [ ! -d "$ancestor" ]; do
    [ ! -e "$ancestor" ] && [ ! -L "$ancestor" ] || return 1
    part="${ancestor##*/}"
    case "$part" in .|..) return 1 ;; esac
    suffix="/$part$suffix"
    ancestor="${ancestor%/*}"
    [ -n "$ancestor" ] || ancestor=/
  done
  ancestor="$(cd "$ancestor" && pwd -P)$suffix" || return 1
  while :; do
    [ ! -e "$ancestor/.git" ] && [ ! -L "$ancestor/.git" ] || return 1
    [ "$ancestor" != / ] || break
    ancestor="${ancestor%/*}"
    [ -n "$ancestor" ] || ancestor=/
  done
  printf '%s\n' "$path"
)

pg_add_failure_output() {
  local label="$1" output="$2" state_root failure_root failure_dir failure_file line
  state_root="$(pg_gate_state_root)" || state_root=""
  failure_root="$state_root/failed-shards"
  if [ -z "$state_root" ] || [ -L "$state_root" ] || [ -L "$failure_root" ] ||
    ! (umask 077; mkdir -p "$failure_root" 2>/dev/null) ||
    ! pg_private_directory "$state_root" || ! pg_private_directory "$failure_root"; then
    findings+=("$label: full output could not be saved in an owner-private failed-shards directory")
    return 0
  fi

  pg_prune_failure_outputs "$failure_root" || true
  if ! failure_dir="$(umask 077; mktemp -d "$failure_root/process-gate-failure.XXXXXXXXXXXX" 2>/dev/null)"; then
    findings+=("$label: full output could not be saved under $failure_root")
    return 0
  fi
  failure_file="$failure_dir/output.txt"
  if ! pg_private_directory "$failure_dir" ||
    ! (umask 077; printf '%s' "${output:0:5242880}" > "$failure_file") ||
    ! chmod 0600 "$failure_file" 2>/dev/null; then
    rm -rf "$failure_dir" 2>/dev/null || true
    findings+=("$label: full output could not be saved privately under $failure_root")
    return 0
  fi

  [ "$label" != tests ] || pg_tests_failure_file="$failure_file"
  [ "$label" != tests ] || [ "${#output}" -le 5242880 ] || pg_tests_output_truncated=1
  if [ "${#output}" -gt 5242880 ]; then
    printf '\n[check-tests: output truncated at 5 MiB]\n' >> "$failure_file"
    findings+=("$label: full output saved at $failure_file (truncated at 5 MiB)")
  else
    findings+=("$label: full output saved at $failure_file")
  fi
  while IFS= read -r line; do
    findings+=("    $line")
  done < <(printf '%s\n' "$output" | grep '^not ok ' | head -n 20 || true)
}

pg_host_cores() {
  local n=""
  if command -v getconf >/dev/null 2>&1; then
    n="$(getconf _NPROCESSORS_ONLN 2>/dev/null || true)"
  elif [ -x /usr/sbin/sysctl ]; then
    n="$(/usr/sbin/sysctl -n hw.ncpu 2>/dev/null || true)"
  elif [ -x /usr/bin/getconf ]; then
    n="$(/usr/bin/getconf _NPROCESSORS_ONLN 2>/dev/null || true)"
  fi
  case "$n" in
    ''|0|*[!0-9]*) n=2 ;;
  esac
  printf '%s\n' "$n"
}

pg_check_limit() {
  if [ "$pg_fast_push" -eq 1 ]; then
    local now rem
    now="$(python3 -I -c 'import time; print(f"{time.time():.3f}")' 2>/dev/null || date +%s)"
    rem="$(python3 -I -c 'import math, sys; r = max(1, int(math.floor(float(sys.argv[1]) - (float(sys.argv[2]) - float(sys.argv[3]))))); print(r)' "$pg_fast_cap" "$now" "$pg_fast_cap_start" 2>/dev/null || printf '%s' "$pg_fast_cap")"
    printf '%s\n' "$rem"
    return 0
  fi
  case "$1" in
    tests) printf '%s\n' "$PROCESS_GATE_TEST_TIMEOUT" ;;
    *)     printf '%s\n' "$PROCESS_GATE_CHECK_TIMEOUT" ;;
  esac
}

# Execute one check command, setting _pg_exec_out, _pg_exec_rc, _pg_exec_unbounded.
# Keep the exact PG_TIMEOUT_RUNNER / run_with_timeout "$limit" shape pinned by check-tests.bats.
pg_exec_check_cmd() {
  local label="$1" cmd="$2" limit="$3" receipt_path="${4:-}"
  local out="" rc=0 unbounded=0 out_file="" t0=$SECONDS
  local heavy_marker_file="" heavy_nonce="" heavy_marker_out="" heavy_unexecuted=0
  local -a command_env=()
  if [ -n "$receipt_path" ]; then
    command_env=(env "PG_TESTS_BASE=$_pg_tests_base" "PG_TESTS_HEAD=$_pg_tests_head"
      "PG_TESTS_RECEIPT_FILE=$receipt_path")
  fi
  # trellis merge runs the gate on a trusted PATH and hands the caller's
  # toolchain PATH to the checked commands alone.
  if [ -n "$pg_toolchain_path" ]; then
    [ "${#command_env[@]}" -gt 0 ] || command_env=(env)
    command_env+=("PATH=$pg_toolchain_path:$PATH")
  fi
  out_file="$(umask 077; mktemp "${TMPDIR:-/tmp}/pg-exec-out.XXXXXXXX" 2>/dev/null || mktemp -t pg-exec-out)" || out_file=""
  if [ "$label" = tests ] && [ -n "$PG_HEAVY_LAUNCHER" ]; then
    heavy_marker_file="$(umask 077; mktemp "${TMPDIR:-/tmp}/pg-heavy-marker.XXXXXXXX" 2>/dev/null || mktemp -t pg-heavy-marker)" || heavy_marker_file=""
    heavy_nonce="$$-$SECONDS-$(od -An -N8 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n' || printf '%s' "${RANDOM:-0}")"
  fi
  set +e
  if [ -n "$out_file" ]; then
    if [ "$label" = tests ] && [ -n "$PG_HEAVY_LAUNCHER" ]; then
      if [ -n "$heavy_marker_file" ]; then
        "$PG_HEAVY_LAUNCHER" heavy ${PG_HEAVY_PROTOCOL:+"--require-gate-protocol=$PG_HEAVY_PROTOCOL"} \
          --lane process-gate --timeout "$limit" -- ${command_env[@]+"${command_env[@]}"} bash -c \
          '__pg_cmd="$1"; __pg_nonce="$2"; __pg_marker="$3"; __pg_rc=0; bash -c "$__pg_cmd" || __pg_rc=$?; printf "%s %s\n" "$__pg_nonce" "$__pg_rc" > "$__pg_marker"; exit "$__pg_rc"' \
          _ "$cmd" "$heavy_nonce" "$heavy_marker_file" >"$out_file" 2>&1
        rc=$?
      else
        "$PG_HEAVY_LAUNCHER" heavy ${PG_HEAVY_PROTOCOL:+"--require-gate-protocol=$PG_HEAVY_PROTOCOL"} \
          --lane process-gate --timeout "$limit" -- ${command_env[@]+"${command_env[@]}"} bash -c "$cmd" >"$out_file" 2>&1
        rc=$?
      fi
    elif [ -n "$PG_TIMEOUT_RUNNER" ]; then
      run_with_timeout "$limit" ${command_env[@]+"${command_env[@]}"} bash -c "$cmd" >"$out_file" 2>&1
      rc=$?
    else
      # No bounded runner reachable on this PATH. Still RUN the check -- refusing
      # would turn the gate into a silent skip, which is a worse hole than an
      # unbounded run -- but say so once, so an unbounded wait is never invisible.
      ${command_env[@]+"${command_env[@]}"} bash -c "$cmd" >"$out_file" 2>&1
      rc=$?
      unbounded=1
    fi
    out="$(tr -d '\0' < "$out_file")"
    rm -f "$out_file"
  else
    if [ "$label" = tests ] && [ -n "$PG_HEAVY_LAUNCHER" ]; then
      if [ -n "$heavy_marker_file" ]; then
        out="$("$PG_HEAVY_LAUNCHER" heavy ${PG_HEAVY_PROTOCOL:+"--require-gate-protocol=$PG_HEAVY_PROTOCOL"} \
          --lane process-gate --timeout "$limit" -- ${command_env[@]+"${command_env[@]}"} bash -c \
          '__pg_cmd="$1"; __pg_nonce="$2"; __pg_marker="$3"; __pg_rc=0; bash -c "$__pg_cmd" || __pg_rc=$?; printf "%s %s\n" "$__pg_nonce" "$__pg_rc" > "$__pg_marker"; exit "$__pg_rc"' \
          _ "$cmd" "$heavy_nonce" "$heavy_marker_file" 2>&1)"; rc=$?
      else
        out="$("$PG_HEAVY_LAUNCHER" heavy ${PG_HEAVY_PROTOCOL:+"--require-gate-protocol=$PG_HEAVY_PROTOCOL"} \
          --lane process-gate --timeout "$limit" -- ${command_env[@]+"${command_env[@]}"} bash -c "$cmd" 2>&1)"; rc=$?
      fi
    elif [ -n "$PG_TIMEOUT_RUNNER" ]; then
      out="$(run_with_timeout "$limit" ${command_env[@]+"${command_env[@]}"} bash -c "$cmd" 2>&1)"; rc=$?
    else
      out="$(${command_env[@]+"${command_env[@]}"} bash -c "$cmd" 2>&1)"; rc=$?
      unbounded=1
    fi
  fi
  if [ "$label" = tests ] && [ -n "$PG_HEAVY_LAUNCHER" ] && [ -n "$heavy_marker_file" ]; then
    [ ! -s "$heavy_marker_file" ] || heavy_marker_out="$(< "$heavy_marker_file")"
    rm -f "$heavy_marker_file"
    if [ "$rc" -eq 0 ] && [ "$heavy_marker_out" != "$heavy_nonce 0" ]; then
      heavy_unexecuted=1
      rc=1
    fi
  fi
  set -e
  _pg_exec_out="$out"
  _pg_exec_rc="$rc"
  _pg_exec_unbounded="$unbounded"
  _pg_exec_elapsed=$((SECONDS - t0))
  _pg_exec_heavy_unexecuted="$heavy_unexecuted"
}

pg_finalize_check_result() {
  local label="$1" cmd="$2" limit="$3" rc="$4" unbounded="$5" out="$6" elapsed="${7:-0}" heavy_unexecuted="${8:-0}"
  local receipt receipt_failed=0 line
  if [ "$heavy_unexecuted" -eq 1 ]; then
    findings+=("tests: heavy launcher exited 0 without executing the test command")
    tests_scope='not run'
    worst=fail
    return 0
  fi
  if [ "$unbounded" -eq 1 ] && [ "$pg_unbounded_warned" = no ]; then
    pg_unbounded_warned=yes
    findings+=("checks ran UNBOUNDED: no timeout, gtimeout or perl on PATH — a hung command will not be killed")
    if [ "$worst" = "pass" ]; then
      worst="warn"
    fi
  fi
  [ "$label" != tests ] || pg_tests_output="$out"

  if [ "$label" = tests ] && [ -s "$pg_tests_receipt_file" ]; then
    receipt=""
    if [ "$(wc -c < "$pg_tests_receipt_file")" -le 128 ] &&
      [ "$(wc -l < "$pg_tests_receipt_file")" -eq 1 ]; then
      receipt="$(< "$pg_tests_receipt_file")"
    fi
    if [ "$receipt" = 'PG_TESTS_RECEIPT full' ]; then
      tests_scope=full
    elif [[ "$receipt" =~ ^PG_TESTS_RECEIPT\ narrowed\ ([1-9][0-9]*)$ ]]; then
      tests_scope="narrowed: ${BASH_REMATCH[1]} selected"
    elif [ "$receipt" = 'PG_TESTS_RECEIPT no-tests docs-only' ]; then
      tests_scope='no-tests: docs-only'
      docs_child_scope=1
    else
      findings+=("invalid Tests receipt: expected one PG_TESTS_RECEIPT line")
      receipt_failed=1
      worst=fail
    fi
  fi
  if [ "$label" = tests ] && [ "$diff_tests_count" -gt 0 ]; then
    if [ "$rc" -ne 0 ]; then
      # Failed selected runs need no success receipt; report their real failure.
      tests_scope=unknown
    elif [ "$tests_scope" != "narrowed: $diff_tests_count selected" ]; then
      findings+=("invalid Tests receipt: selected command must report narrowed $diff_tests_count")
      tests_scope=unknown
      receipt_failed=1
      worst=fail
    fi
  fi
  if [ "$label" = tests ] && [ -n "$pg_tests_receipt_file" ]; then
    rm -f "$pg_tests_receipt_file"
    pg_tests_receipt_file=""
  fi

  # A legacy payload refuses the required flag even if installed --check
  # advertised v2. This is a deployment failure, not a failing battery.
  if [ "$label" = tests ] && [ "$PG_HEAVY_PROTOCOL" = 2 ] && [ "$rc" -eq 2 ] &&
    [[ "$out" == 'trellis heavy: unexpected argument: --require-gate-protocol=2 (put the command after --)'$'\n'* ]]; then
    findings+=("tests: heavy-gate-incompatible: the heavy payload does not support process_gate_protocol=2; install a matching launcher and release with trellis configure")
    tests_scope='not run'
    worst=fail
    return 0
  fi

  # A cooperating test runner can distinguish database-lock starvation from a
  # failing assertion with this exact marker. Keep the gate blocking, but name
  # the failure as infrastructure; the tests did not complete.
  if [ "$label" = tests ] && {
    printf '%s\n' "$out" | grep -Fxq 'process-gate-infra: test-database lock wait timed out' ||
    printf '%s\n' "$out" | grep -Eiq 'timed out.*(test[- ]?postgres|test[- ]?database).*lock|(test[- ]?postgres|test[- ]?database).*lock.*timed out';
  }; then
    findings+=("tests: infrastructure failure: test-database lock wait timed out — battery did not complete; retry after the lock is available")
    pg_add_failure_output "$label" "$out"
    worst="fail"
    return 0
  fi

  # 124 (GNU timeout) and 142 (the perl fallback's SIGALRM path) both mean the
  # ceiling fired. Say so: "exited 124" reads like a test failure and sends the
  # operator hunting for a bug that is not there. Only meaningful when a runner
  # was actually used -- unbounded, those are the command's own exit codes.
  if { [ -n "$PG_TIMEOUT_RUNNER" ] || { [ "$label" = tests ] && [ -n "$PG_HEAVY_LAUNCHER" ]; }; } &&
    { [ "$rc" -eq 124 ] || [ "$rc" -eq 142 ]; }; then
    if [ "$pg_fast_push" -eq 1 ]; then
      if [ "$elapsed" -ge $((limit - 1)) ]; then
        pg_fast_cap_deferred=1
        tests_scope='deferred (push-cap)'
        findings+=("$label: \`$cmd\` reached the ${pg_fast_cap}s fast-push cap — stopped and deferred to the merge check")
        if [ "$worst" = "pass" ]; then
          worst="warn"
        fi
        return 0
      fi
      findings+=("$label: \`$cmd\` exited $rc")
      pg_add_failure_output "$label" "$out"
      while IFS= read -r line; do
        findings+=("    $line")
      done < <(printf "%s\n" "$out" | tail -n 10)
      worst="fail"
      return 0
    fi
    findings+=("$label: \`$cmd\` exceeded ${limit}s and was killed")
    pg_add_failure_output "$label" "$out"
    while IFS= read -r line; do
      findings+=("    $line")
    done < <(printf "%s\n" "$out" | tail -n 10)
    worst="fail"
    return 0
  fi

  if [ "$rc" -ne 0 ]; then
    findings+=("$label: \`$cmd\` exited $rc")
    pg_add_failure_output "$label" "$out"
    # Last 10 lines of output for context
    while IFS= read -r line; do
      findings+=("    $line")
    done < <(printf "%s\n" "$out" | tail -n 10)
    worst="fail"
  elif [ "$label" = tests ] && [ "$receipt_failed" -eq 0 ]; then
    pg_tests_passed=1
  elif [ "$label" = typecheck ]; then
    pg_typecheck_passed=1
  elif [ "$label" = lint ]; then
    pg_lint_passed=1
  fi
}

# pg_finalize_tracked: pg_finalize_check_result, recording what this one
# sub-check alone contributed (its own worst, and the findings it added) for
# PG_SUBCHECK_RECEIPT, so a consumer can tell a failing test run apart from
# a failing typecheck, lint or any other row cause.
pg_finalize_tracked() {
  local _pg_w="$worst" _pg_n="${#findings[@]}" _pg_lw
  worst=pass
  pg_finalize_check_result "$@"
  _pg_lw="$worst"
  case "$_pg_w:$_pg_lw" in
    fail:*|*:fail) worst=fail ;;
    warn:*|*:warn) worst=warn ;;
    notice:*|*:notice) worst=notice ;;
    *) worst=pass ;;
  esac
  pg_subcheck_rows+=("$1"$'\t'"$4"$'\t'"$_pg_lw"$'\t'"$_pg_n"$'\t'"${#findings[@]}")
  if [ "$1" = tests ]; then
    # Bash only: this runs under minimal toolboxes, where awk may be absent.
    local _pg_line
    pg_tests_total=0
    while IFS= read -r _pg_line; do
      case "$_pg_line" in
        1..*[!0-9]*|1..) ;;
        1..*) pg_tests_total=$((pg_tests_total + 10#${_pg_line#1..})) ;;
      esac
    done <<< "$6"
  fi
}

pg_skip_empty_stage() {
  local label="$1" missing=0 var_hint=""
  case "$label" in
    typecheck) missing="$pg_pm_missing_typecheck"; var_hint="PROCESS_GATE_TYPECHECK_CMD" ;;
    lint)      missing="$pg_pm_missing_lint";      var_hint="PROCESS_GATE_LINT_CMD" ;;
    tests)     missing="$pg_pm_missing_tests";     var_hint="PROCESS_GATE_TEST_CMD" ;;
  esac
  if [ "$missing" -eq 1 ] && [ -n "$pg_missing_pm" ]; then
    findings+=("$label: package manager '$pg_missing_pm' not on PATH — skipped (install $pg_missing_pm, or set $var_hint in local.config.sh)")
    case "$worst" in pass|notice) worst="warn" ;; esac
  else
    findings+=("$label: not declared/detected — skipped")
    if [ "$label" != tests ] && [ "${pg_ordinary_test_declared:-0}" -eq 1 ] && [ -n "${PROCESS_GATE_TEST_CMD:-}" ]; then
      if [ "$worst" = "pass" ]; then
        worst="notice"
      fi
    else
      case "$worst" in pass|notice) worst="warn" ;; esac
    fi
  fi
}

run_check() {
  local label="$1" cmd="$2" limit
  limit="$(pg_check_limit "$label")"
  # Bright line: ABSENT/UNDECLARED check → WARN, never a fail. A check that is
  # declared/detected and FAILS at runtime (rc nonzero, below) stays a hard
  # fail. An empty cmd means the check was never declared or auto-detected, so
  # it must not BLOCK — every label downgrades to warn (was: typecheck→fail).
  if [ -z "$cmd" ]; then
    pg_skip_empty_stage "$label"
    return 0
  fi
  # A reuse-tracked command never gets the range interface: its verdict is
  # keyed without the range, so committed code that narrowed on
  # PG_TESTS_BASE would publish a pass another range then reuses. A project
  # that selects through it sets gate.verdict_reuse=false.
  if [ "$label" = tests ] && [ -z "$docs_only_files" ] && [ -z "$PG_TAG_VERDICT" ] &&
    [ -n "$_pg_tests_base" ] && [ -n "$_pg_tests_head" ] && [ ! -s "$pg_verdict_inputs" ]; then
    pg_tests_receipt_file="$(umask 077; mktemp "${TMPDIR:-/tmp}/pg-tests-receipt.XXXXXXXX")"
  fi
  if [ "$label" = tests ]; then
    if [ "$pg_fast_test_override" -eq 1 ]; then
      tests_scope='affected (fast-push)'
    else
      tests_scope=full
    fi
  fi
  pg_exec_check_cmd "$label" "$cmd" "$limit" "${pg_tests_receipt_file:-}"
  pg_finalize_tracked "$label" "$cmd" "$limit" "$_pg_exec_rc" "$_pg_exec_unbounded" "$_pg_exec_out" "$_pg_exec_elapsed" "${_pg_exec_heavy_unexecuted:-0}"
}

pg_spawn_check_stage() {
  local label="$1" cmd="$2" limit="$3" receipt_path="${4:-}"
  (
    pg_exec_check_cmd "$label" "$cmd" "$limit" "$receipt_path"
    printf '%s\n' "$limit" > "$pg_check_scratch/$label.limit"
    printf '%s\n' "$_pg_exec_elapsed" > "$pg_check_scratch/$label.elapsed"
    printf '%s\n' "$_pg_exec_rc" > "$pg_check_scratch/$label.rc"
    printf '%s\n' "$_pg_exec_unbounded" > "$pg_check_scratch/$label.unbounded"
    printf '%s\n' "${_pg_exec_heavy_unexecuted:-0}" > "$pg_check_scratch/$label.heavy_unexecuted"
    printf '%s.' "$_pg_exec_out" > "$pg_check_scratch/$label.out"
  ) &
  pg_check_pids+=("$!")
}

pg_collect_check_stage() {
  local label="$1" cmd="$2" limit rc=1 unbounded=0 elapsed=0 heavy_unexecuted=0 raw=""
  limit="$(pg_check_limit "$label")"
  if [ -z "$cmd" ]; then
    pg_skip_empty_stage "$label"
    return 0
  fi
  if [ ! -s "$pg_check_scratch/$label.rc" ] || [ ! -s "$pg_check_scratch/$label.out" ]; then
    findings+=("$label: check runner exited unexpectedly without recording status")
    worst="fail"
    return 0
  fi
  [ ! -s "$pg_check_scratch/$label.limit" ] || IFS= read -r limit < "$pg_check_scratch/$label.limit"
  [ ! -s "$pg_check_scratch/$label.elapsed" ] || IFS= read -r elapsed < "$pg_check_scratch/$label.elapsed"
  [ ! -s "$pg_check_scratch/$label.heavy_unexecuted" ] || IFS= read -r heavy_unexecuted < "$pg_check_scratch/$label.heavy_unexecuted"
  IFS= read -r rc < "$pg_check_scratch/$label.rc"
  IFS= read -r unbounded < "$pg_check_scratch/$label.unbounded"
  raw="$(< "$pg_check_scratch/$label.out")"
  pg_finalize_tracked "$label" "$cmd" "$limit" "$rc" "${unbounded:-0}" "${raw%.}" "${elapsed:-0}" "${heavy_unexecuted:-0}"
}

# Deduplicate only an exact base-declared tuple after test selection. A docs
# policy can even name the same command, but a narrowed run keeps local checks.
static_checks_in_battery=""
run_tests_stage=0
if [ "$gate_config_only_push" -eq 0 ] && [ -z "$pg_verdict_untracked" ] && [ -z "$PG_REUSED_VERDICT" ] &&
  { [ -z "$docs_only_files" ] || [ -n "${PROCESS_GATE_TEST_CMD:-}" ]; }; then
  run_tests_stage=1
fi

# Fast push: do not start a full suite that cannot finish. The base config may
# declare the least time a full PROCESS_GATE_TEST_CMD run can take; above this
# push's cap the run could only be killed at the cap and deferred, so defer now.
# Narrowed, affected-only and docs-only commands still run. Merge never gets here.
pg_test_floor="${PROCESS_GATE_TEST_MIN_SECONDS:-0}"
case "$pg_test_floor" in ''|0*|*[!0-9]*|??????*) pg_test_floor=0 ;; esac
if [ "$pg_fast_push" -eq 1 ] && [ "$run_tests_stage" -eq 1 ] && [ -n "${PROCESS_GATE_TEST_CMD:-}" ] &&
   [ "$pg_fast_test_override" -eq 0 ] && [ "$diff_tests_count" -eq 0 ] && [ -z "$docs_only_files" ] &&
   [ "$pg_test_floor" -gt "$pg_fast_cap" ]; then
  run_tests_stage=0
  pg_fast_cap_deferred=1
  findings+=("tests: full suite needs at least ${pg_test_floor}s and ${pg_fast_cap}s remain under the fast-push cap — not started, deferred to the merge check")
  [ "$worst" != pass ] && [ "$worst" != notice ] || worst=warn
fi

if [ -z "$docs_only_files" ] && [ "$gate_config_only_push" -eq 0 ] && [ "${#PROCESS_GATE_TEST_COVERS_STATIC[@]}" -eq 3 ] &&
  [ -n "${PROCESS_GATE_TEST_CMD:-}" ] &&
  [ "$PROCESS_GATE_TEST_CMD" = "${PROCESS_GATE_TEST_COVERS_STATIC[0]}" ] &&
  [ "${PROCESS_GATE_TYPECHECK_CMD:-}" = "${PROCESS_GATE_TEST_COVERS_STATIC[1]}" ] &&
  [ "${PROCESS_GATE_LINT_CMD:-}" = "${PROCESS_GATE_TEST_COVERS_STATIC[2]}" ]; then
  static_checks_in_battery="typecheck and lint: included in full test battery"
  if [ -n "$pg_verdict_untracked" ]; then
    findings+=("tests: not run: ${pg_verdict_untracked//$'\n'/ }; repair or remove the verdict store, or set gate.verdict_reuse=false")
    worst=fail
  elif [ "$run_tests_stage" -eq 1 ]; then
    run_check "tests" "${PROCESS_GATE_TEST_CMD:-}"
    if [ -n "$PG_TAG_VERDICT" ] && [ "$tests_scope" = full ]; then tests_scope='reused: configured command'; fi
  fi
else
  _nonempty_stages=0
  [ -z "${PROCESS_GATE_TYPECHECK_CMD:-}" ] || _nonempty_stages=$((_nonempty_stages + 1))
  [ -z "${PROCESS_GATE_LINT_CMD:-}" ] || _nonempty_stages=$((_nonempty_stages + 1))
  if [ "$run_tests_stage" -eq 1 ] && [ -n "${PROCESS_GATE_TEST_CMD:-}" ]; then
    _nonempty_stages=$((_nonempty_stages + 1))
  fi
  _max_parallel="$(pg_host_cores)"
  # Both autodetected Cargo commands build in the same directory. Let lint
  # finish before tests so the shorter check timeout does not count its lock wait.
  if [ "${PROCESS_GATE_SERIAL_CHECKS:-0}" = "1" ] || [ "$_max_parallel" -le 1 ] || [ "$_nonempty_stages" -le 1 ] ||
    { [ "$auto_cargo_clippy" -eq 1 ] && [ "$auto_test_language" = rust ] &&
      [ "$run_tests_stage" -eq 1 ] && [ -z "$docs_only_files" ]; } ||
    ! pg_check_scratch="$(umask 077; mktemp -d "${TMPDIR:-/tmp}/pg-checks.XXXXXXXX" 2>/dev/null || mktemp -d -t pg-checks)"; then
    pg_check_scratch=""
    run_check "typecheck" "${PROCESS_GATE_TYPECHECK_CMD:-}"
    run_check "lint"      "${PROCESS_GATE_LINT_CMD:-}"
    if [ -n "$pg_verdict_untracked" ]; then
      findings+=("tests: not run: ${pg_verdict_untracked//$'\n'/ }; repair or remove the verdict store, or set gate.verdict_reuse=false")
      worst=fail
    elif [ "$run_tests_stage" -eq 1 ]; then
      run_check "tests"   "${PROCESS_GATE_TEST_CMD:-}"
      if [ -n "$PG_TAG_VERDICT" ] && [ "$tests_scope" = full ]; then tests_scope='reused: configured command'; fi
    fi
  else
    pg_check_pids=()
    trap 'pg_cleanup_check_tests; exit 130' INT
    trap 'pg_cleanup_check_tests; exit 143' TERM
    if [ -n "${PROCESS_GATE_TYPECHECK_CMD:-}" ]; then
      pg_spawn_check_stage "typecheck" "$PROCESS_GATE_TYPECHECK_CMD" "$(pg_check_limit typecheck)" ""
    fi
    if [ -n "${PROCESS_GATE_LINT_CMD:-}" ]; then
      if [ "${#pg_check_pids[@]}" -ge "$_max_parallel" ]; then
        wait "${pg_check_pids[0]}"
        pg_check_pids=("${pg_check_pids[@]:1}")
      fi
      pg_spawn_check_stage "lint" "$PROCESS_GATE_LINT_CMD" "$(pg_check_limit lint)" ""
    fi
    if [ "$run_tests_stage" -eq 1 ] && [ -n "${PROCESS_GATE_TEST_CMD:-}" ]; then
      if [ -z "$docs_only_files" ] && [ -z "$PG_TAG_VERDICT" ] &&
        [ -n "$_pg_tests_base" ] && [ -n "$_pg_tests_head" ] && [ ! -s "$pg_verdict_inputs" ]; then
        pg_tests_receipt_file="$(umask 077; mktemp "${TMPDIR:-/tmp}/pg-tests-receipt.XXXXXXXX")"
      fi
      if [ "$pg_fast_test_override" -eq 1 ]; then
        tests_scope='affected (fast-push)'
      else
        tests_scope=full
      fi
      if [ "${#pg_check_pids[@]}" -ge "$_max_parallel" ]; then
        wait "${pg_check_pids[0]}"
        pg_check_pids=("${pg_check_pids[@]:1}")
      fi
      pg_spawn_check_stage "tests" "$PROCESS_GATE_TEST_CMD" "$(pg_check_limit tests)" "${pg_tests_receipt_file:-}"
    fi
    for _check_pid in ${pg_check_pids[@]+"${pg_check_pids[@]}"}; do
      wait "$_check_pid"
    done
    pg_check_pids=()
    trap - INT TERM
    pg_collect_check_stage "typecheck" "${PROCESS_GATE_TYPECHECK_CMD:-}"
    pg_collect_check_stage "lint"      "${PROCESS_GATE_LINT_CMD:-}"
    if [ -n "$pg_verdict_untracked" ]; then
      findings+=("tests: not run: ${pg_verdict_untracked//$'\n'/ }; repair or remove the verdict store, or set gate.verdict_reuse=false")
      worst=fail
    elif [ "$run_tests_stage" -eq 1 ]; then
      pg_collect_check_stage "tests"   "${PROCESS_GATE_TEST_CMD:-}"
      if [ -n "$PG_TAG_VERDICT" ] && [ "$tests_scope" = full ]; then tests_scope='reused: configured command'; fi
    fi
    rm -rf "$pg_check_scratch"
    pg_check_scratch=""
  fi
fi
if [ "$pg_fast_cap_deferred" -eq 1 ]; then
  tests_scope='deferred (push-cap)'
elif [ "$pg_autodetect_complete" -eq 0 ]; then
  case "$tests_scope" in
    'not run'|unknown) ;;
    *) tests_scope=partial ;;
  esac
fi
# Record a project command's pass only for a full run whose inputs the lookup
# saved and the run left unchanged; the helper recaptures and compares, and
# retains the run's output as the verdict's execution log. A failing run drops
# every pass for the same tree and command; a pass that publishes nothing
# releases its intent.
if [ -z "$PG_REUSED_VERDICT" ] && [ -s "$pg_verdict_inputs" ]; then
  if [ "$pg_tests_passed" -eq 1 ] && [ "$tests_scope" = full ]; then
    pg_verdict_out="$(printf '%s\n' "$pg_tests_output" |
      python3 -I -B "$pg_verdict_helper" record "${pg_verdict_args[@]}" --log=- 2>&1 >/dev/null)" || true
  elif [ "$pg_tests_passed" -eq 1 ]; then
    pg_verdict_out="$(python3 -I -B "$pg_verdict_helper" release "${pg_verdict_args[@]}" 2>&1 >/dev/null)" || true
  else
    pg_verdict_out="$(python3 -I -B "$pg_verdict_helper" forget "${pg_verdict_args[@]}" 2>&1 >/dev/null)" || true
  fi
  [ -z "$pg_verdict_out" ] || pg_verdict_errors+=("$pg_verdict_out")
fi
for pg_verdict_error in ${pg_verdict_errors[@]+"${pg_verdict_errors[@]}"}; do
  findings+=("tests: verdict store: ${pg_verdict_error//$'\n'/ }")
  if [ "$worst" = pass ] || [ "$worst" = notice ]; then worst=warn; fi
done
# Optional: coverage. Routed through run_with_timeout at the check ceiling like
# the declared checks above — a hung reporter must be killed, never unbounded —
# and its status is captured: the old `|| true` swallowed a failing reporter
# into a silent pass. Coverage is a reporter, not the test battery, so it
# shares PROCESS_GATE_CHECK_TIMEOUT, not PROCESS_GATE_TEST_TIMEOUT.
# SAFETY: the coverage command always runs under the CHECK_TIMEOUT ceiling (or
# the once-only unbounded warn when no runner exists), so a hung reporter is
# killed at the ceiling exactly like a hung declared check. A narrowed range
# skips it with the battery it reports on.
if [ "$pg_fast_push" -eq 0 ] && [ -n "${PROCESS_GATE_COVERAGE_CMD:-}" ] && [ -z "$docs_only_files" ] && [ "$gate_config_only_push" -eq 0 ]; then
  set +e
  if [ -n "$PG_TIMEOUT_RUNNER" ]; then
    cov_out="$(run_with_timeout "$PROCESS_GATE_CHECK_TIMEOUT" bash -c "$PROCESS_GATE_COVERAGE_CMD" 2>&1)"; cov_rc=$?
  else
    cov_out="$(bash -c "$PROCESS_GATE_COVERAGE_CMD" 2>&1)"; cov_rc=$?
    if [ "$pg_unbounded_warned" = no ]; then
      pg_unbounded_warned=yes
      findings+=("checks ran UNBOUNDED: no timeout, gtimeout or perl on PATH — a hung command will not be killed")
      if [ "$worst" = "pass" ] || [ "$worst" = "notice" ]; then
        worst="warn"
      fi
    fi
  fi
  set -e
  if [ -n "$PG_TIMEOUT_RUNNER" ] && { [ "$cov_rc" -eq 124 ] || [ "$cov_rc" -eq 142 ]; }; then
    findings+=("coverage: \`$PROCESS_GATE_COVERAGE_CMD\` exceeded ${PROCESS_GATE_CHECK_TIMEOUT}s and was killed")
    while IFS= read -r line; do
      findings+=("    $line")
    done < <(printf "%s\n" "$cov_out" | tail -n 10)
    if [ "$worst" = "pass" ] || [ "$worst" = "notice" ]; then worst="warn"; fi
  elif [ "$cov_rc" -ne 0 ]; then
    findings+=("coverage: \`$PROCESS_GATE_COVERAGE_CMD\` exited $cov_rc")
    while IFS= read -r line; do
      findings+=("    $line")
    done < <(printf "%s\n" "$cov_out" | tail -n 10)
    if [ "$worst" = "pass" ] || [ "$worst" = "notice" ]; then worst="warn"; fi
  else
    pct="$(printf "%s" "$cov_out" | grep -oE 'All files[^|]*\|[[:space:]]*[0-9]+(\.[0-9]+)?' | grep -oE '[0-9]+(\.[0-9]+)?$' | head -1 || true)"
    floor="${PROCESS_GATE_COVERAGE_FLOOR:-0}"
    if [ -n "$pct" ] && [ "$(printf '%.0f' "$pct")" -lt "$floor" ]; then
      findings+=("coverage: ${pct}% < floor ${floor}%")
      if [ "$worst" = "pass" ] || [ "$worst" = "notice" ]; then worst="warn"; fi
    fi
  fi
fi

# A conservative signal, not a verdict on whether absence is a live contract.
# The candidate may change the Bats source, but never its own exemptions.
pg_check_tombstone_tests() {
  [ "$tag_push" -eq 0 ] && [ -n "$docs_base" ] && [ -n "$docs_head" ] &&
    [ "$docs_base" != "$docs_head" ] || return 0
  if git --no-replace-objects diff --quiet --no-ext-diff --no-textconv "$docs_base" "$docs_head" -- '*.bats'; then
    return 0
  fi
  local directory policy excluded="" locations location
  for directory in .claude .agents; do
    policy="$directory/skills/process-gate-local/tombstone-tests.denylist"
    if GIT_NO_REPLACE_OBJECTS=1 pg_base_path "$PROJECT_DIR" "$docs_base" "$policy"; then
      excluded+="$(git --no-replace-objects show "$docs_base:./$policy" 2>/dev/null || true)"$'\n'
    fi
  done
  locations="$(python3 -I -B "$SKILL_DIR/scripts/lib/tombstone-scan.py" "$docs_base" "$docs_head" \
    <<< "$excluded" 2>/dev/null)" || return 0
  [ -n "$locations" ] || return 0
  while IFS= read -r location; do
    findings+=("possible tombstone test at $location: only checks absence in tracked source; prefer a live behavioral check")
  done <<< "$locations"
  if [ "$worst" = pass ] || [ "$worst" = notice ]; then worst=warn; fi
}

pg_check_tombstone_tests

# Optional report-only mutation spot-check. It considers at most the first 25
# supported changed test files (C-locale path order), flips exactly one
# assertion in a disposable local clone, verifies the clone's unmodified control
# first, then runs the same test command under a short hard ceiling. The caller's
# checkout is never edited. Unsupported/inconclusive/surviving probes WARN; they
# never turn a passing baseline into a hard failure.
mutation_result=""
if [ "$pg_fast_push" -eq 0 ] && [ "${PROCESS_GATE_MUTATION_SPOTCHECK:-0}" = "1" ] && [ "$worst" != "fail" ] && [ -z "$docs_only_files" ] && [ "$gate_config_only_push" -eq 0 ]; then
  mutation_timeout="${PROCESS_GATE_MUTATION_TIMEOUT:-30}"
  mutation_skip=""
  mutation_target=""
  mutation_kind=""

  # Scratch operations must not inherit repository-local routing from a hook
  # caller. In particular, GIT_DIR can make `git -C <scratch> checkout` move the
  # caller's HEAD instead of the disposable clone's HEAD.
  mutation_clean_env=(
    env
    -u GIT_DIR
    -u GIT_WORK_TREE
    -u GIT_COMMON_DIR
    -u GIT_INDEX_FILE
    -u GIT_OBJECT_DIRECTORY
    -u GIT_ALTERNATE_OBJECT_DIRECTORIES
    -u GIT_PREFIX
    -u GIT_IMPLICIT_WORK_TREE
    -u GIT_GRAFT_FILE
    -u GIT_REPLACE_REF_BASE
    -u GIT_SHALLOW_FILE
    -u GIT_CEILING_DIRECTORIES
    -u GIT_DISCOVERY_ACROSS_FILESYSTEM
    -u GIT_NAMESPACE
  )

  case "$mutation_timeout" in
    ""|0|*[!0-9]*) mutation_skip="invalid PROCESS_GATE_MUTATION_TIMEOUT '$mutation_timeout' — skipped" ;;
  esac
  if [ -z "$mutation_skip" ] && [ -z "${PROCESS_GATE_TEST_CMD:-}" ]; then
    mutation_skip="test command unavailable — skipped"
  fi
  case "$RANGE" in
    -*) [ -n "$mutation_skip" ] || mutation_skip="unsafe diff range '$RANGE' — skipped" ;;
  esac

  if [ -z "$mutation_skip" ]; then
    if ! tracked_dirty="$(git status --porcelain --untracked-files=no 2>/dev/null)"; then
      mutation_skip="project is not a readable git worktree — skipped"
    elif [ -n "$tracked_dirty" ]; then
      mutation_skip="tracked working tree is dirty — skipped to keep the clone/control exact"
    fi
  fi

  if [ -z "$mutation_skip" ]; then
    if ! mutation_work="$(mktemp -d 2>/dev/null || mktemp -d -t check-tests-mutation)" \
      || [ -z "$mutation_work" ] || [ ! -d "$mutation_work" ]; then
      mutation_work=""
      mutation_skip="unable to create mutation scratch directory — skipped"
    fi

    if [ -z "$mutation_skip" ]; then
    if ! pg_diff_files "$RANGE" > "$mutation_work/changed"; then
      mutation_skip="unable to enumerate changed files for range '$RANGE' — skipped"
    else
      LC_ALL=C sort -u "$mutation_work/changed" > "$mutation_work/changed.sorted"
      mutation_scanned=0
      while IFS= read -r mutation_file; do
        mutation_file_kind=""
        case "$mutation_file" in
          *.test.js|*.test.jsx|*.test.ts|*.test.tsx|*.spec.js|*.spec.jsx|*.spec.ts|*.spec.tsx|__tests__/*.js|__tests__/*.jsx|__tests__/*.ts|__tests__/*.tsx|test/*.js|test/*.jsx|test/*.ts|test/*.tsx|tests/*.js|tests/*.jsx|tests/*.ts|tests/*.tsx|*/__tests__/*.js|*/__tests__/*.jsx|*/__tests__/*.ts|*/__tests__/*.tsx|*/test/*.js|*/test/*.jsx|*/test/*.ts|*/test/*.tsx|*/tests/*.js|*/tests/*.jsx|*/tests/*.ts|*/tests/*.tsx)
            mutation_file_kind="js"
            ;;
          test_*.py|*_test.py|*/test_*.py|test/*.py|tests/*.py|*/test/*.py|*/tests/*.py)
            mutation_file_kind="python"
            ;;
          *_test.go)
            mutation_file_kind="go"
            ;;
        esac
        [ -n "$mutation_file_kind" ] || continue
        [ -f "$PROJECT_DIR/$mutation_file" ] || continue
        [ ! -L "$PROJECT_DIR/$mutation_file" ] || continue
        mutation_scanned=$((mutation_scanned + 1))
        [ "$mutation_scanned" -le 25 ] || break

        mutation_bytes="$(wc -c < "$PROJECT_DIR/$mutation_file" | tr -d '[:space:]')"
        case "$mutation_bytes" in
          ""|*[!0-9]*) continue ;;
        esac
        [ "$mutation_bytes" -le 262144 ] || continue

        set +e
        case "$mutation_file_kind" in
          js)
            awk '
              BEGIN {
                # Deliberately bounded to core Jest/Vitest matchers. Custom
                # matchers and arbitrary `.to*` methods are unsupported rather
                # than risking a runtime-error mutant that looks assertion-killed.
                expect_matchers = "(Be|Equal|StrictEqual|BeCloseTo|BeDefined|BeFalsy|BeGreaterThan|BeGreaterThanOrEqual|BeInstanceOf|BeLessThan|BeLessThanOrEqual|BeNaN|BeNull|BeTruthy|BeUndefined|Contain|ContainEqual|HaveBeenCalled|HaveBeenCalledTimes|HaveBeenCalledWith|HaveBeenLastCalledWith|HaveBeenNthCalledWith|HaveLastReturnedWith|HaveLength|HaveNthReturnedWith|HaveProperty|HaveReturned|HaveReturnedTimes|HaveReturnedWith|Match|MatchObject|MatchSnapshot|MatchInlineSnapshot|Throw|ThrowError|ThrowErrorMatchingSnapshot|ThrowErrorMatchingInlineSnapshot)"
                expect_modifier = "([.](resolves|rejects))?"
                expect_not = "^[[:space:]]*" expect_modifier "[.]not[.]to" expect_matchers "[[:space:]]*[(]"
                expect_positive = "^[[:space:]]*" expect_modifier "[.]to" expect_matchers "[[:space:]]*[(]"
              }
              function flip_expect(line,    scan, segment, open, i, c, depth, quote, escaped, closing, suffix, at) {
                scan = 1
                while (scan <= length(line)) {
                  segment = substr(line, scan)
                  if (!match(segment, /(^|[^[:alnum:]_$])expect[[:space:]]*[(]/)) return line
                  open = scan + RSTART + RLENGTH - 2
                  depth = 1
                  quote = ""
                  escaped = 0
                  closing = 0
                  for (i = open + 1; i <= length(line); i++) {
                    c = substr(line, i, 1)
                    if (quote != "") {
                      if (escaped) {
                        escaped = 0
                      } else if (c == "\\") {
                        escaped = 1
                      } else if (c == quote) {
                        quote = ""
                      }
                    } else if (c == "\"" || c == "\047" || c == "`") {
                      quote = c
                    } else if (c == "(") {
                      depth++
                    } else if (c == ")") {
                      depth--
                      if (depth == 0) {
                        closing = i
                        break
                      }
                    }
                  }
                  if (!closing) return line

                  suffix = substr(line, closing + 1)
                  if (suffix ~ expect_not) {
                    match(suffix, /[.]not[.]to/)
                    at = RSTART
                    return substr(line, 1, closing) substr(suffix, 1, at - 1) ".to" substr(suffix, at + 7)
                  }
                  if (suffix ~ expect_positive) {
                    match(suffix, "[.]to" expect_matchers)
                    at = RSTART
                    return substr(line, 1, closing) substr(suffix, 1, at - 1) ".not.to" substr(suffix, at + 3)
                  }
                  scan = closing + 1
                }
                return line
              }
              {
                line = $0
                if (!done && line ~ /expect[[:space:]]*[(]/) {
                  flipped = flip_expect(line)
                  if (flipped != line) {
                    line = flipped
                    done = 1
                  }
                }
                if (!done && line ~ /assert[.]/) {
                  if (line ~ /assert[.]notDeepStrictEqual[[:space:]]*[(]/) {
                    sub(/assert[.]notDeepStrictEqual/, "assert.deepStrictEqual", line); done = 1
                  } else if (line ~ /assert[.]deepStrictEqual[[:space:]]*[(]/) {
                    sub(/assert[.]deepStrictEqual/, "assert.notDeepStrictEqual", line); done = 1
                  } else if (line ~ /assert[.]notStrictEqual[[:space:]]*[(]/) {
                    sub(/assert[.]notStrictEqual/, "assert.strictEqual", line); done = 1
                  } else if (line ~ /assert[.]strictEqual[[:space:]]*[(]/) {
                    sub(/assert[.]strictEqual/, "assert.notStrictEqual", line); done = 1
                  } else if (line ~ /assert[.]notEqual[[:space:]]*[(]/) {
                    sub(/assert[.]notEqual/, "assert.equal", line); done = 1
                  } else if (line ~ /assert[.]equal[[:space:]]*[(]/) {
                    sub(/assert[.]equal/, "assert.notEqual", line); done = 1
                  }
                }
                print line
              }
              END { if (!done) exit 3 }
            ' "$PROJECT_DIR/$mutation_file" > "$mutation_work/mutated"
            mutation_rc=$?
            ;;
          python)
            awk '
              {
                line = $0
                if (!done && line ~ /^[[:space:]]*assert[[:space:]]+/) {
                  if (line ~ /^[[:space:]]*assert[[:space:]]+not[[:space:]]+/) {
                    sub(/assert[[:space:]]+not[[:space:]]+/, "assert ", line)
                  } else {
                    sub(/assert[[:space:]]+/, "assert not ", line)
                  }
                  done = 1
                }
                print line
              }
              END { if (!done) exit 3 }
            ' "$PROJECT_DIR/$mutation_file" > "$mutation_work/mutated"
            mutation_rc=$?
            ;;
          go)
            awk '
              { lines[NR] = $0 }
              END {
                for (i = 1; i <= NR && !done; i++) {
                  if (lines[i] ~ /(assert|require)[.]NotEqual[[:space:]]*[(]/) {
                    sub(/[.]NotEqual/, ".Equal", lines[i]); done = 1
                  } else if (lines[i] ~ /(assert|require)[.]Equal[[:space:]]*[(]/) {
                    sub(/[.]Equal/, ".NotEqual", lines[i]); done = 1
                  } else if (lines[i] ~ /(assert|require)[.]False[[:space:]]*[(]/) {
                    sub(/[.]False/, ".True", lines[i]); done = 1
                  } else if (lines[i] ~ /(assert|require)[.]True[[:space:]]*[(]/) {
                    sub(/[.]True/, ".False", lines[i]); done = 1
                  } else if (lines[i] ~ /^[[:space:]]*if[[:space:]]+.*(==|!=).*[{][[:space:]]*$/) {
                    assertion = 0
                    for (j = i + 1; j <= NR && j <= i + 5; j++) {
                      if (lines[j] ~ /[.](Error|Fatal)(f|ln)?[[:space:]]*[(]/) assertion = 1
                    }
                    if (assertion && lines[i] ~ /!=/) {
                      sub(/!=/, "==", lines[i]); done = 1
                    } else if (assertion && lines[i] ~ /==/) {
                      sub(/==/, "!=", lines[i]); done = 1
                    }
                  }
                }
                for (i = 1; i <= NR; i++) print lines[i]
                if (!done) exit 3
              }
            ' "$PROJECT_DIR/$mutation_file" > "$mutation_work/mutated"
            mutation_rc=$?
            ;;
        esac
        set -e

        if [ "$mutation_rc" -eq 0 ]; then
          mutation_target="$mutation_file"
          mutation_kind="$mutation_file_kind"
          break
        fi
      done < "$mutation_work/changed.sorted"

      if [ -z "$mutation_target" ]; then
        mutation_skip="no flippable assertion in the first 25 supported changed test files — skipped"
      fi
    fi
    fi
  fi

  if [ -z "$mutation_skip" ]; then
    mutation_repo="$mutation_work/repo"
    mutation_head="$(git rev-parse --verify HEAD 2>/dev/null || true)"
    set +e
    clone_out="$(run_with_timeout "$mutation_timeout" "${mutation_clean_env[@]}" git clone --quiet --shared --no-checkout "$PROJECT_DIR" "$mutation_repo" 2>&1)"
    clone_rc=$?
    if [ "$clone_rc" -eq 0 ]; then
      checkout_out="$(run_with_timeout "$mutation_timeout" "${mutation_clean_env[@]}" git -C "$mutation_repo" checkout --quiet --detach "$mutation_head" 2>&1)"
      checkout_rc=$?
    else
      # No checkout ran: leave checkout_out empty so the setup tail below
      # carries the clone output once, not duplicated.
      checkout_out=""
      checkout_rc="$clone_rc"
    fi
    set -e
    if [ "$clone_rc" -ne 0 ] || [ "$checkout_rc" -ne 0 ]; then
      mutation_skip="isolated clone/control setup failed or timed out — skipped"
      # The setup verbs run --quiet, so anything captured here is git's own
      # error text; carry it into the warning instead of /dev/null so the
      # operator can see WHY the isolated setup failed.
      mutation_setup_tail="$(printf "%s\n%s" "$clone_out" "$checkout_out" | grep -v '^$' | tail -n 5 | tr '\n' ';' || true)"
      if [ -n "$mutation_setup_tail" ]; then
        mutation_skip="$mutation_skip (clone/checkout output: ${mutation_setup_tail%;})"
      fi
    fi
  fi

  if [ -z "$mutation_skip" ]; then
    mutation_cmd="$PROCESS_GATE_TEST_CMD"
    printf -v mutation_quoted_target '%q' "$mutation_target"
    case "$mutation_kind:$mutation_cmd" in
      js:"npm run test"|js:"pnpm run test"|js:"yarn run test"|js:"bun run test")
        mutation_cmd="$mutation_cmd -- $mutation_quoted_target"
        ;;
      python:*" pytest")
        mutation_cmd="$mutation_cmd $mutation_quoted_target"
        ;;
      go:"go test ./...")
        mutation_package="${mutation_target%/*}"
        if [ "$mutation_package" = "$mutation_target" ]; then
          mutation_package="."
        else
          mutation_package="./$mutation_package"
        fi
        printf -v mutation_quoted_package '%q' "$mutation_package"
        mutation_cmd="go test $mutation_quoted_package"
        ;;
    esac

    set +e
    control_out="$(run_with_timeout "$mutation_timeout" "${mutation_clean_env[@]}" bash -c 'cd "$1" && exec bash -c "$2"' _ "$mutation_repo" "$mutation_cmd" 2>&1)"
    control_rc=$?
    set -e
    if [ "$control_rc" -ne 0 ]; then
      case "$control_rc" in
        124|142) mutation_skip="isolated control timed out after ${mutation_timeout}s — skipped" ;;
        125)     mutation_skip="no bounded timeout runner available — skipped" ;;
        *)       mutation_skip="isolated control exited $control_rc — skipped (mutation result would be ambiguous)" ;;
      esac
      # A control that fails for an environmental reason must say why: carry
      # its output into the warning instead of /dev/null.
      control_tail="$(printf "%s" "$control_out" | grep -v '^$' | tail -n 5 | tr '\n' ';' || true)"
      if [ -n "$control_tail" ]; then
        mutation_skip="$mutation_skip (control output: ${control_tail%;})"
      fi
    fi
  fi

  if [ -z "$mutation_skip" ]; then
    mkdir -p "$mutation_repo/$(dirname "$mutation_target")"
    cp "$mutation_work/mutated" "$mutation_repo/$mutation_target"
    set +e
    mutant_out="$(run_with_timeout "$mutation_timeout" "${mutation_clean_env[@]}" bash -c 'cd "$1" && exec bash -c "$2"' _ "$mutation_repo" "$mutation_cmd" 2>&1)"
    mutant_rc=$?
    set -e
    case "$mutant_rc" in
      0)
        mutation_skip="assertion flip survived in $mutation_target"
        ;;
      124|142)
        mutation_skip="assertion flip timed out after ${mutation_timeout}s in $mutation_target — result inconclusive"
        ;;
      125)
        mutation_skip="no bounded timeout runner available — skipped"
        ;;
      *)
        mutation_result="mutation spot-check: assertion flip killed in $mutation_target"
        ;;
    esac
    case "$mutant_rc" in
      0|124|142)
        # An inconclusive or surviving probe that printed must say what it
        # printed: carry the mutant output into the warning.
        mutant_tail="$(printf "%s" "$mutant_out" | grep -v '^$' | tail -n 5 | tr '\n' ';' || true)"
        if [ -n "$mutant_tail" ]; then
          mutation_skip="$mutation_skip (mutant output: ${mutant_tail%;})"
        fi
        ;;
    esac
  fi

  if [ -n "$mutation_skip" ]; then
    findings+=("mutation spot-check: $mutation_skip")
    if [ "$worst" = "pass" ] || [ "$worst" = "notice" ]; then worst="warn"; fi
  fi
fi

if [ "$pg_fast_push" -eq 0 ] || [ "$pg_fast_cap_deferred" -eq 0 ]; then
  pg_stop_deferral_guard
fi

# The flaky-test quarantine list (Spec 087 W15) is gate config. In merge and
# checks mode it changes only in a PR of its own and the version it proposes
# must be valid; a release tag refuses an invalid list or an expired entry. The
# 2% cap uses the suite size this run counted (TAP plans), when it ran tests.
# The date is the system clock, never the caller's.
pg_quarantine_gate() {
  local mode head base changed path listed=0 other=0 qpath qtmp qout today
  mode="$(pg_parse_mode "$@")"
  [ "$tag_push" -eq 1 ] || [ "$mode" = merge ] || [ "$mode" = checks ] || return 0
  # Fail closed: the list is judged at the head, so an unresolvable head fails
  # every protected run. A release tag needs only the head; merge and checks
  # also need the base to see what changed. (A plain push never gets here.)
  if ! head="$(pg_range_head "$PROJECT_DIR" "$RANGE")"; then
    findings+=("tests: quarantine list: cannot resolve the head of $RANGE")
    worst=fail
    return 0
  fi
  if [ "$tag_push" -eq 0 ]; then
    if ! base="$(pg_range_base "$PROJECT_DIR" "$RANGE")"; then
      findings+=("tests: quarantine list: cannot resolve the base of $RANGE")
      worst=fail
      return 0
    fi
    if ! changed="$(git -C "$PROJECT_DIR" diff --name-only --no-renames "$base" "$head" --)"; then
      findings+=("tests: quarantine list: cannot list the paths changed in $RANGE")
      worst=fail
      return 0
    fi
    while IFS= read -r path; do
      [ -n "$path" ] || continue
      case "$path" in
        .claude/skills/process-gate-local/quarantine.tsv|.agents/skills/process-gate-local/quarantine.tsv) listed=1 ;;
        *) other=1 ;;
      esac
    done <<< "$changed"
    [ "$listed" -eq 1 ] || return 0
    if [ "$other" -eq 1 ]; then
      findings+=("tests: quarantine list must change in its own PR")
      worst=fail
      return 0
    fi
  fi
  # Only reached when a list is to be judged: a missing tool fails closed.
  if ! today="$(date -u +%Y-%m-%d)" || ! command -v python3 >/dev/null 2>&1; then
    findings+=("tests: quarantine list: cannot read the system date or run python3")
    worst=fail
    return 0
  fi
  for qpath in .claude/skills/process-gate-local/quarantine.tsv .agents/skills/process-gate-local/quarantine.tsv; do
    git -C "$PROJECT_DIR" cat-file -e "$head:$qpath" 2>/dev/null || continue
    qtmp="$(mktemp)"
    if git -C "$PROJECT_DIR" show "$head:$qpath" > "$qtmp" 2>/dev/null &&
       ! qout="$(python3 -I "$SKILL_DIR/scripts/lib/quarantine.py" validate --list "$qtmp" --today "$today" --total "$pg_tests_total")"; then
      if [ "$tag_push" -eq 1 ]; then
        findings+=("tests: quarantine list $qpath blocks the release tag: $(python3 -I -c 'import json, sys; d = json.loads(sys.argv[1]); print("; ".join(d.get("errors", []) + ["expired: " + e["id"] + " (" + e["expires"] + ")" for e in d.get("expired", [])]))' "$qout")")
      else
        findings+=("tests: quarantine list $qpath is invalid: $(python3 -I -c 'import json, sys; d = json.loads(sys.argv[1]); print("; ".join(d.get("errors", []) + ["expired: " + e["id"] for e in d.get("expired", [])]))' "$qout")")
      fi
      worst=fail
    fi
    rm -f "$qtmp"
  done
}
pg_quarantine_gate "$@"

# Reserve exact two-space protocol lines for the checker itself. A multiline
# diagnostic never gets to create a sibling finding.
pg_check_finding() { pg_finding "${1//$'\n'/$'\n    '}"; }
case "$worst" in
  pass)
    pg_log pass "Tests & coverage"
    [ -z "$mutation_result" ] || pg_check_finding "$mutation_result"
    ;;
  notice)
    pg_log notice "Tests & coverage"
    for f in ${findings[@]+"${findings[@]}"}; do pg_check_finding "$f"; done
    [ -z "$mutation_result" ] || pg_check_finding "$mutation_result"
    ;;
  warn)
    pg_log warn "Tests & coverage"
    for f in ${findings[@]+"${findings[@]}"}; do pg_check_finding "$f"; done
    [ -z "$mutation_result" ] || pg_check_finding "$mutation_result"
    ;;
  fail)
    pg_log fail "Tests & coverage"
    for f in ${findings[@]+"${findings[@]}"}; do pg_check_finding "$f"; done
    ;;
esac
[ -z "$PG_REUSED_VERDICT" ] || pg_check_finding "tests: $PG_REUSED_VERDICT"
if [ -n "$PG_TAG_VERDICT" ]; then
  pg_check_finding "tests: $PG_TAG_VERDICT"
  pg_finding "tests: tag-reading suites executed"
fi
[ -z "$static_checks_in_battery" ] || pg_finding "$static_checks_in_battery"
# run-all.sh carries these checker-owned lines into the verdict.
[ -z "$docs_policy_record" ] || pg_finding "$docs_policy_record"
[ "$docs_child_scope" -eq 0 ] || pg_finding 'tests: no-tests scope reported by configured command'
if [ "$pg_fast_cap_deferred" -eq 1 ]; then
  pg_finding "Tests: deferred (push-cap)"
elif [ -n "$release_metadata_class" ]; then
  pg_finding "Tests: narrowed (release-metadata: $docs_only_files files)"
elif [ -n "$docs_only_files" ] && { [ "$tests_scope" = full ] || [ "$tests_scope" = 'not run' ]; }; then
  pg_finding "Tests: narrowed (docs-only: $docs_only_files files)"
else
  pg_finding "Tests: $tests_scope"
fi


if [ -n "$pg_subcheck_receipt" ]; then
  python3 -I -c '
import json, sys
path, worst, total, tests_file, truncated, covers_static, test_cmd = sys.argv[1:8]
rows = []
for raw in sys.argv[8:]:
    label, rc, own, start, end = raw.split("\t")
    rows.append({"label": label, "rc": int(rc), "worst": own, "findings": [int(start), int(end)]})
covered = sum(r["findings"][1] - r["findings"][0] for r in rows)
# A single runner: no list, pipe, background, substitution or redirection, so
# the output and the exit status both come from that one runner.
simple = not any(c in test_cmd for c in ";&|<>`$()\n")
doc = {"worst": worst, "findings": int(total), "findings_outside_subchecks": int(total) - covered,
       "subchecks": rows, "tests_output": tests_file, "tests_output_truncated": truncated == "1",
       "tests_cover_static_checks": covers_static != "", "tests_single_command": simple}
with open(path, "w", encoding="utf-8") as fh:
    json.dump(doc, fh)
' "$pg_subcheck_receipt" "$worst" "${#findings[@]}" "$pg_tests_failure_file" "$pg_tests_output_truncated" \
    "${static_checks_in_battery:-}" "${PROCESS_GATE_TEST_CMD:-}" ${pg_subcheck_rows[@]+"${pg_subcheck_rows[@]}"} ||
    rm -f "$pg_subcheck_receipt"
fi
pg_exit_code "$worst"
