#!/usr/bin/env bash
# Gitleaks — current-tree gate plus separately bucketed git-history visibility.
# Emits normalized JSONL with bucket=findings|historical_findings.
# Usage: gitleaks.sh <project-dir> <out-jsonl>

# Inherited shell functions never answer for a tool. Every command name can be
# shadowed, `builtin` included, but an assignment cannot: POSIXLY_CORRECT turns
# on POSIX mode, where the special builtins `unset` and `set` are found before
# functions, so the first purge cannot be intercepted (see run-diff.sh).
POSIXLY_CORRECT=y
unset -f builtin command type set unset compgen
set +o posix
builtin unset POSIXLY_CORRECT
for _sg_fn in $(builtin compgen -A function 2>/dev/null); do builtin unset -f "$_sg_fn"; done
builtin unset -f gitleaks python3
builtin unset _sg_fn

set -euo pipefail

PROJECT_DIR="${1:?project-dir required}"
OUT="${2:?out-jsonl required}"

case "$0" in */*) _sg_lib_dir="${0%/*}" ;; *) _sg_lib_dir=. ;; esac
builtin source "$_sg_lib_dir/engine.sh"
GITLEAKS_BIN="$(sg_resolve_engine gitleaks "$PROJECT_DIR")" || GITLEAKS_BIN=""
# The real python3 behind any shim, never one the project picks (engine.sh).
PYTHON3_BIN="$(sg_resolve_python "$PROJECT_DIR")" || PYTHON3_BIN=""
if [ -z "$GITLEAKS_BIN" ] || [ -z "$PYTHON3_BIN" ]; then
  echo "warn: gitleaks or python3 unavailable or unsafe — skipping secrets stage" >&2
  : > "$OUT"
  exit 2
fi
if ! sg_path_sanitize "$PROJECT_DIR" || ! sg_vet_helpers "$PROJECT_DIR" bash mktemp rm git mkdir tar cat mv; then
  echo "gitleaks did not complete: unsafe helper" >&2
  : > "$OUT"
  exit 2
fi
builtin unset BASH_ENV ENV PYTHONPATH PYTHONHOME CDPATH

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
WORK="$(builtin cd -- "$WORK" && builtin pwd)" || { echo "warn: could not resolve the scratch directory" >&2; : > "$OUT"; exit 2; }

RAW_CURRENT="$WORK/current.json"
RAW_HISTORY="$WORK/history.json"
CURRENT_ERR="$WORK/current.err"
HISTORY_ERR="$WORK/history.err"
CURRENT_SOURCE="$PROJECT_DIR"
GL_CONFIG_FILE="$WORK/gitleaks.toml"

# Copy any project .gitleaks.toml into WORK so --config stays absolute after the
# subshell cd below and any Trellis allowlist injection never touches the repo.
# When the effective config extends the gitleaks defaults (no project config, or
# [extend] useDefault = true parsed case-insensitively with tomllib), append a
# narrow generic-api-key secret allowlist for lowercase slash-joined prose words.
if [ -f "$PROJECT_DIR/.gitleaks.toml" ]; then
  if ! cat "$PROJECT_DIR/.gitleaks.toml" > "$GL_CONFIG_FILE" 2>/dev/null; then
    echo "warn: could not read .gitleaks.toml" >&2
    : > "$OUT"
    exit 2
  fi
  GL_CFG_RC=0
  "$PYTHON3_BIN" -I - "$GL_CONFIG_FILE" <<'PY' || GL_CFG_RC=$?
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
        for k, v in value.items():
            if k.lower() == "usedefault":
                use_defaults.append(v)

# Gitleaks rejects mixing deprecated [allowlist] with [[allowlists]]; skip
# injection rather than break a valid project config, failing closed on prose.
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
PY
  case "$GL_CFG_RC" in
    0) ;;
    3)
      echo "warn: cannot verify .gitleaks.toml: python3 has no tomllib" >&2
      : > "$OUT"
      exit 2
      ;;
    4)
      echo "warn: could not write working gitleaks config" >&2
      : > "$OUT"
      exit 2
      ;;
    *)
      echo "warn: .gitleaks.toml is not valid TOML" >&2
      : > "$OUT"
      exit 2
      ;;
  esac
else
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
CONFIG_ARGS=(--config "$GL_CONFIG_FILE")

# --no-git scans do not honor .gitignore and can descend into dependency/build
# trees. Materialize the current Git-visible tree (tracked plus non-ignored
# untracked files) so the scan represents today's checkout without scanning
# node_modules, nested worktrees, or other ignored artifacts.
if git -C "$PROJECT_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  CURRENT_SOURCE="$WORK/current-tree"
  mkdir -p "$CURRENT_SOURCE"
  git -C "$PROJECT_DIR" ls-files --cached --others --exclude-standard -z > "$WORK/all-current-files"
  "$PYTHON3_BIN" -I - "$PROJECT_DIR" "$WORK/all-current-files" "$WORK/current-files" <<'PY'
import os, sys
root, source_path, output_path = sys.argv[1:]
with open(source_path, "rb") as source, open(output_path, "wb") as output:
    for path in source.read().split(b"\0"):
        if not path:
            continue
        decoded = os.fsdecode(path)
        if os.path.lexists(os.path.join(root, decoded)):
            output.write(path + b"\0")
PY
  if [ -s "$WORK/current-files" ]; then
    tar -C "$PROJECT_DIR" --null -T "$WORK/current-files" -cf - | tar -C "$CURRENT_SOURCE" -xf -
  fi
fi

# Gitleaks exits 1 when leaks are found; that is a successful scanner run.
# Run --no-git from inside CURRENT_SOURCE with --source . so File paths in
# findings are repo-relative and anchored allowlist paths (^dir/...) match.
CURRENT_RC=0
(
  builtin cd -- "$CURRENT_SOURCE" &&
  "$GITLEAKS_BIN" detect \
    --source . \
    --no-git \
    --report-format json \
    --report-path "$RAW_CURRENT" \
    --redact \
    --no-banner \
    "${CONFIG_ARGS[@]}"
) >/dev/null 2>"$CURRENT_ERR" || CURRENT_RC=$?

HISTORY_RC=0
"$GITLEAKS_BIN" detect \
  --source "$PROJECT_DIR" \
  --report-format json \
  --report-path "$RAW_HISTORY" \
  --redact \
  --no-banner \
  "${CONFIG_ARGS[@]}" \
  >/dev/null 2>"$HISTORY_ERR" || HISTORY_RC=$?

if [ -s "$CURRENT_ERR" ]; then
  echo "warn: gitleaks current-tree scanner stderr:" >&2
  cat "$CURRENT_ERR" >&2
fi
if [ -s "$HISTORY_ERR" ]; then
  echo "warn: gitleaks history scanner stderr:" >&2
  cat "$HISTORY_ERR" >&2
fi

STATUS=0
case "$CURRENT_RC" in
  0|1) ;;
  *) echo "warn: gitleaks current-tree scan failed (rc=$CURRENT_RC)" >&2; STATUS=2 ;;
esac
case "$HISTORY_RC" in
  0|1) ;;
  *) echo "warn: gitleaks history scan failed (rc=$HISTORY_RC)" >&2; STATUS=2 ;;
esac

REPORTS_PRESENT=1
if [ ! -f "$RAW_CURRENT" ]; then
  echo "warn: gitleaks current-tree report is missing" >&2
  REPORTS_PRESENT=0
fi
if [ ! -f "$RAW_HISTORY" ]; then
  echo "warn: gitleaks history report is missing" >&2
  REPORTS_PRESENT=0
fi
if [ "$REPORTS_PRESENT" -eq 0 ]; then
  : > "$OUT"
  exit 2
fi

NORMALIZED="$WORK/normalized.jsonl"
NORMALIZE_RC=0
"$PYTHON3_BIN" -I - "$RAW_CURRENT" "$RAW_HISTORY" "$CURRENT_SOURCE" >"$NORMALIZED" <<'PY' || NORMALIZE_RC=$?
import hashlib
import json
import os
import sys

current_path, history_path, current_root = sys.argv[1:]


def load(path, label):
    try:
        with open(path) as fh:
            data = json.load(fh)
    # SAFETY: Scanner reports are untrusted I/O; read or parse exceptions make the stage indeterminate.
    except (OSError, json.JSONDecodeError) as error:
        print(f"warn: gitleaks {label} report is malformed: {error}", file=sys.stderr)
        raise SystemExit(2)
    if not isinstance(data, list):
        print(f"warn: gitleaks {label} report must be a JSON list", file=sys.stderr)
        raise SystemExit(2)
    if not all(isinstance(leak, dict) for leak in data):
        print(f"warn: gitleaks {label} report contains a non-object finding", file=sys.stderr)
        raise SystemExit(2)
    return data


def normalized_path(value, root=None):
    value = (value or "").replace("\\", "/")
    if root and value:
        root = os.path.abspath(root)
        absolute = os.path.abspath(os.path.join(root, value))
        try:
            relative = os.path.relpath(absolute, root)
        except ValueError:
            relative = value
        if relative != ".." and not relative.startswith("../"):
            value = relative
    return value[2:] if value.startswith("./") else value


def stable_id(prefix, fingerprint):
    digest = hashlib.sha256(fingerprint.encode("utf-8")).hexdigest()[:12]
    return f"gitleaks-{prefix}-{digest}"


def normalize(leak, bucket, root=None):
    commit = leak.get("Commit") or ""
    rule = leak.get("RuleID") or "unknown"
    desc = leak.get("Description") or rule
    file = normalized_path(leak.get("File"), root)
    line = leak.get("StartLine") or 0
    if bucket == "findings":
        fingerprint = f"{file}:{rule}:{line}"
        prefix = "current"
    else:
        fingerprint = leak.get("Fingerprint") or f"{commit}:{file}:{rule}:{line}"
        prefix = "history"
    return {
        "id": stable_id(prefix, fingerprint),
        "tool": "gitleaks",
        "rule": rule,
        "severity": "high",
        "file": file,
        "line": line,
        "message": f"{desc} (commit={commit[:8]})" if commit else desc,
        "fingerprint": fingerprint,
        "bucket": bucket,
    }


current_leaks = load(current_path, "current-tree")
history_leaks = load(history_path, "history")
current = [normalize(leak, "findings", current_root) for leak in current_leaks]
# Git-mode reports the line at the introducing commit while --no-git reports
# today's line. Suppress history by rule+file so line drift cannot double-bucket
# a secret that is still present in the current tree.
current_identities = {(f["rule"], f["file"]) for f in current}

seen = set()
historical = []
for leak in history_leaks:
    finding = normalize(leak, "historical_findings")
    identity = (finding["rule"], finding["file"])
    if identity in current_identities or finding["fingerprint"] in seen:
        continue
    seen.add(finding["fingerprint"])
    historical.append(finding)

for finding in current + historical:
    print(json.dumps(finding, ensure_ascii=False))
PY

if [ "$NORMALIZE_RC" -ne 0 ]; then
  : > "$OUT"
  exit 2
fi
mv "$NORMALIZED" "$OUT"
exit "$STATUS"
