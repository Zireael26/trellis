#!/usr/bin/env bash
# Semgrep scanner — emits normalized findings JSONL.
# Usage: semgrep.sh <project-dir> <profile> <out-jsonl>
# Exit 0: completed (including findings); exit 2: incomplete.

# Inherited shell functions never answer for a tool. Every command name can be
# shadowed, `builtin` included, but an assignment cannot: POSIXLY_CORRECT turns
# on POSIX mode, where the special builtins `unset` and `set` are found before
# functions, so the first purge cannot be intercepted (see run-diff.sh).
POSIXLY_CORRECT=y
unset -f builtin command type set unset compgen
set +o posix
builtin unset POSIXLY_CORRECT
for _sg_fn in $(builtin compgen -A function 2>/dev/null); do builtin unset -f "$_sg_fn"; done
builtin unset -f semgrep python3
builtin unset _sg_fn

set -euo pipefail

PROJECT_DIR="${1:?project-dir required}"
PROFILE="${2:?profile required}"
OUT="${3:?out-jsonl required}"
shift 3

SEMGREP_RULE_TIMEOUT=30
TIMEOUT_ARG=""
SHELL_SCOPE_FILE=""
CHANGED_PATHS_FILE=""
NO_GIT_IGNORE=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --timeout)
      TIMEOUT_ARG="${2:?--timeout requires seconds}"
      shift 2
      ;;
    --timeout=*)
      TIMEOUT_ARG="${1#--timeout=}"
      shift
      ;;
    --shell-scope)
      SHELL_SCOPE_FILE="${2:?--shell-scope requires path}"
      shift 2
      ;;
    --shell-scope=*)
      SHELL_SCOPE_FILE="${1#--shell-scope=}"
      shift
      ;;
    --changed-paths)
      CHANGED_PATHS_FILE="${2:?--changed-paths requires path}"
      shift 2
      ;;
    --changed-paths=*)
      CHANGED_PATHS_FILE="${1#--changed-paths=}"
      shift
      ;;
    --no-git-ignore)
      NO_GIT_IGNORE=1
      shift
      ;;
    *)
      echo "semgrep did not complete: unknown option: $1" >&2
      : > "$OUT"
      exit 2
      ;;
  esac
done

_sg_timeout_raw="${TIMEOUT_ARG:-${SECURITY_GATE_SEMGREP_TIMEOUT:-}}"
case "$_sg_timeout_raw" in
  '') ;;
  *[!0-9]*|0*) echo "warn: SECURITY_GATE_SEMGREP_TIMEOUT must be 1-600 seconds; using $SEMGREP_RULE_TIMEOUT" >&2 ;;
  *) if [ "$_sg_timeout_raw" -le 600 ]; then
       SEMGREP_RULE_TIMEOUT="$_sg_timeout_raw"
     else
       echo "warn: SECURITY_GATE_SEMGREP_TIMEOUT must be 1-600 seconds; using $SEMGREP_RULE_TIMEOUT" >&2
     fi ;;
esac
builtin unset _sg_timeout_raw

case "$0" in */*) _sg_lib_dir="${0%/*}" ;; *) _sg_lib_dir=. ;; esac
builtin source "$_sg_lib_dir/engine.sh"
SEMGREP_BIN="$(sg_resolve_engine semgrep "$PROJECT_DIR")" || SEMGREP_BIN=""
# The real python3 behind any shim, never one the project picks (engine.sh).
PYTHON3_BIN="$(sg_resolve_python "$PROJECT_DIR")" || PYTHON3_BIN=""
if [ -z "$SEMGREP_BIN" ] || [ -z "$PYTHON3_BIN" ]; then
  echo "warn: semgrep or python3 unavailable or unsafe — skipping SAST stage" >&2
  : > "$OUT"
  exit 2
fi
if ! sg_path_sanitize "$PROJECT_DIR" || ! sg_vet_helpers "$PROJECT_DIR" bash dirname mktemp rm; then
  echo "semgrep did not complete: unsafe helper" >&2
  : > "$OUT"
  exit 2
fi
builtin unset BASH_ENV ENV PYTHONPATH PYTHONHOME

SKILL_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

case "$PROFILE" in
  web-next)
    CONFIGS=(--config=p/owasp-top-ten --config=p/javascript --config=p/typescript --config=p/nextjs --config=p/react)
    ;;
  web-static)
    CONFIGS=(--config=p/owasp-top-ten --config=p/javascript --config=p/typescript)
    ;;
  web-rag-llm)
    CONFIGS=(--config=p/owasp-top-ten --config=p/javascript --config=p/typescript --config=p/nextjs --config=p/react)
    if [ -d "$SKILL_ROOT/rulesets/web-rag-llm" ]; then
      CONFIGS+=("--config=$SKILL_ROOT/rulesets/web-rag-llm")
    fi
    ;;
  monorepo-saas)
    CONFIGS=(--config=p/owasp-top-ten --config=p/javascript --config=p/typescript --config=p/nextjs --config=p/react)
    ;;
  shell-tooling)
    # Semgrep's registry has no bash ruleset (`p/bash` 404s). These are the two
    # packs whose rules can fire on shell at all. Real shell SAST for this repo is
    # ShellCheck, gated by .github/workflows/shellcheck.yml at severity=warning,
    # not by this engine — see SKILL.md "Shell coverage".
    CONFIGS=(--config=p/owasp-top-ten --config=p/command-injection --config=p/secrets)
    ;;
  unity-game)
    CONFIGS=(--config=p/owasp-top-ten --config=p/csharp)
    if [ -d "$SKILL_ROOT/rulesets/unity-game" ]; then
      CONFIGS+=("--config=$SKILL_ROOT/rulesets/unity-game")
    fi
    ;;
  *)
    CONFIGS=(--config=p/owasp-top-ten)
    ;;
esac

EXCLUDES=(--exclude=node_modules --exclude=.next --exclude=dist --exclude=build --exclude=.turbo --exclude=test-results --exclude=coverage --exclude=audits --exclude=playwright-report)

RAW="$(mktemp)"
trap 'rm -f "$RAW"' EXIT

# Without --error, semgrep exits 0 even with findings, so any other exit is an
# error. Its partial output is still normalized; the stage is incomplete.
# --metrics off: no telemetry.
SCAN_RC=0
SCAN_FLAGS=(--json --metrics=off --quiet --timeout "$SEMGREP_RULE_TIMEOUT")
[ "$NO_GIT_IGNORE" -ne 1 ] || SCAN_FLAGS+=(--no-git-ignore)
"$SEMGREP_BIN" scan "${SCAN_FLAGS[@]}" "${CONFIGS[@]}" "${EXCLUDES[@]}" "$PROJECT_DIR" >"$RAW" 2>/dev/null || SCAN_RC=$?

# Normalize → JSONL of {tool, rule, severity, file, line, message}
# A report that parses can still be partial: semgrep exits 0 with a Timeout or a
# partial parse listed in errors[]. Those findings are kept, but the stage did
# not complete (exit 4 here), the same rule run-diff.sh applies. Until 1.4.2
# this wrapper ignored errors[], the rc-0 discard recorded in decisions-log.md
# on 2026-10-10.
PARSE_RC=0
SG_SHELL_SCOPE="$SHELL_SCOPE_FILE" SG_CHANGED_PATHS="$CHANGED_PATHS_FILE" "$PYTHON3_BIN" -I - "$RAW" "$PROJECT_DIR" "$SCAN_RC" >"$OUT" <<'PY' || PARSE_RC=$?
import json, sys, os
raw, root = sys.argv[1], os.path.abspath(sys.argv[2])
scan_rc = int(sys.argv[3])
sev_map = {"ERROR": "high", "WARNING": "medium", "INFO": "low"}
try:
    with open(raw) as fh: data = json.load(fh)
except Exception:
    sys.exit(3)
if not isinstance(data, dict) or not isinstance(data.get("results"), list):
    sys.exit(3)
if not isinstance(data.get("errors", []), list):
    sys.exit(3)
for i, r in enumerate(data["results"], 1):
    sev = sev_map.get((r.get("extra", {}).get("severity") or "").upper(), "low")
    path = r.get("path") or ""
    if path.startswith(root + os.sep): path = path[len(root) + 1:]
    out = {
        "id": f"semgrep-{i:04d}",
        "tool": "semgrep",
        "rule": r.get("check_id", "unknown"),
        "severity": sev,
        "file": path,
        "line": (r.get("start") or {}).get("line", 0),
        "message": (r.get("extra", {}).get("message") or "").splitlines()[0][:280],
    }
    print(json.dumps(out, ensure_ascii=False))

shell_scope = set()
scope_path = os.environ.get("SG_SHELL_SCOPE", "")
if scope_path:
    try:
        with open(scope_path, "rb") as fh:
            shell_scope = {os.path.abspath(os.fsdecode(p))
                           for p in fh.read().split(b'\0') if p}
    except OSError:
        sys.exit(3)

changed_paths = None
changed_file = os.environ.get("SG_CHANGED_PATHS", "")
if changed_file:
    try:
        with open(changed_file, "rb") as fh:
            changed_paths = {os.path.abspath(os.path.join(root, os.fsdecode(p)))
                             for p in fh.read().split(b'\0') if p}
    except OSError:
        sys.exit(3)

parse_types = {"Syntax error", "PartialParsing", "Lexical error"}

def absolute_path(path):
    if isinstance(path, str) and path and "\0" not in path:
        return os.path.abspath(os.path.join(root, path))
    return None

def diagnostic_paths(path, raw_kind):
    candidates = [] if path in (None, "") else [path]
    valid = True
    if isinstance(raw_kind, list):
        if (len(raw_kind) != 2 or raw_kind[0] != "PartialParsing"
                or not isinstance(raw_kind[1], list)):
            valid = False
        else:
            candidates.extend(span.get("path") if isinstance(span, dict) else None for span in raw_kind[1])
    paths = {absolute_path(candidate) for candidate in candidates}
    return paths - {None}, valid and None not in paths

def is_bundle(path):
    # Match diff mode's generated asset patterns, keeping `dist` and `build`
    # directory components distinct from similarly named source directories.
    rel = os.path.relpath(path, root)
    return (rel.endswith((".min.js", ".min.mjs", ".min.cjs", ".umd.js", ".bundle.js", ".min.css"))
            or (rel.endswith((".js", ".mjs", ".cjs", ".css"))
                and {"dist", "build"}.intersection(rel.split(os.sep)[:-1])))

def display_path(path):
    # JSON escaping keeps control characters in a filename off the terminal.
    return json.dumps(os.path.relpath(path, root))

paths = data.get("paths", {})
scanned = paths.get("scanned") if isinstance(paths, dict) else None
scanned_paths = {absolute_path(path) for path in scanned} if isinstance(scanned, list) else set()
if None in scanned_paths:
    scanned_paths.clear()
physical_root = os.path.realpath(root)

# Waive only verified parser diagnostics. The scanner still runs on the
# affected targets and its findings were emitted above.
shell_parse_errors = 0
bundle_parse_paths = set()
untouched_partial_paths = set()
types = set()
diagnostics = set()
for error in data.get("errors", []):
    raw_kind = error.get("type") if isinstance(error, dict) else None
    path = error.get("path") if isinstance(error, dict) else None
    error_paths, scoped = diagnostic_paths(path, raw_kind)
    kind = raw_kind[0] if isinstance(raw_kind, list) and raw_kind else raw_kind
    kind = " ".join(kind.split()) if isinstance(kind, str) else "unknown"
    if scoped and error_paths and kind in parse_types and error_paths <= shell_scope:
        shell_parse_errors += 1
        continue
    if scoped and len(error_paths) == 1 and error_paths <= scanned_paths and (
        raw_kind == "PartialParsing" or (isinstance(raw_kind, list) and kind == "PartialParsing")
    ):
        target = next(iter(error_paths))
        if (os.path.commonpath((root, target)) == root
                and os.path.commonpath((physical_root, os.path.realpath(target))) == physical_root):
            if is_bundle(target):
                bundle_parse_paths.add(target)
                continue
            if changed_paths is not None and target not in changed_paths:
                untouched_partial_paths.add(target)
                continue
    kind = kind[:64] if kind and kind.isprintable() else "unknown"
    types.add(kind)
    if error_paths:
        diagnostics.update(f"{kind} at {display_path(path)}" for path in error_paths)
    else:
        span_paths = set()
        if isinstance(error, dict) and isinstance(error.get("spans"), list):
            for sp in error["spans"]:
                if isinstance(sp, dict):
                    for k in ("path", "file"):
                        ap = absolute_path(sp.get(k))
                        if ap:
                            span_paths.add(ap)
        if span_paths:
            diagnostics.update(f"{kind} at {display_path(path)}" for path in span_paths)
        else:
            diagnostics.add(f"{kind} (path unavailable)")
if shell_parse_errors:
    print(f"semgrep: {shell_parse_errors} shell parse errors not counted (shellcheck is the shell SAST)", file=sys.stderr)
if bundle_parse_paths:
    bundles = ", ".join(display_path(path) for path in sorted(bundle_parse_paths))
    print(f"semgrep: PartialParsing skipped (minified/generated bundle): {len(bundle_parse_paths)} target(s): {bundles}", file=sys.stderr)
if untouched_partial_paths:
    sorted_untouched = sorted(untouched_partial_paths)
    sample = ", ".join(display_path(path) for path in sorted_untouched[:10])
    extra = f" (+{len(sorted_untouched) - 10} more)" if len(sorted_untouched) > 10 else ""
    print(f"semgrep: PartialParsing warning (untouched by PR): {len(sorted_untouched)} target(s)", file=sys.stderr)
    print(f"semgrep: PartialParsing untouched files: {sample}{extra}", file=sys.stderr)
if types:
    summary = "partial scan: JSON errors non-empty (" + ", ".join(sorted(types)) + ")"
    if scan_rc:
        summary = f"scanner exit {scan_rc}; {summary}"
    print("semgrep did not complete: " + "; ".join([summary, *sorted(diagnostics)]), file=sys.stderr)
    sys.exit(4)
PY

if [ "$SCAN_RC" -ne 0 ] && [ "$PARSE_RC" -ne 4 ]; then
  echo "semgrep did not complete: scanner exit $SCAN_RC" >&2
  exit 2
fi
case "$PARSE_RC" in
  0) ;;
  4) exit 2 ;;
  *) echo "semgrep did not complete: missing or malformed JSON" >&2; exit 2 ;;
esac
