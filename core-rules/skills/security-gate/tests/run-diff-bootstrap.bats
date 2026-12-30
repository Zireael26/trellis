#!/usr/bin/env bats
# Bootstrap mode in run-diff.sh: when the range base has no baseline JSON for
# the project (and no explicit --baseline was passed), run a full baseline scan
# of RANGE_HEAD across all profile engines under baseline completeness rules.
#
# - Clean head passes as a bootstrap verdict (accepted by check-security-diff.sh).
# - Seeded findings and incomplete engines block.
# - Base baseline present keeps normal diff behaviour (never falls back).
# - Head-committed baseline is ignored for dedupe (kept / no-llm-pass / untriaged).
# - Head-supplied narrow FP handling (.gitleaks.toml narrow allowlists,
#   .gitleaksignore fingerprints, head baseline triage=dropped dispositions)
#   applies on feature-branch push with a NOTICE naming each suppressed finding
#   and the merge gate-config-approved requirement, and never applies in merge
#   mode without verified owner approval. Broad allowlists (path or catch-all
#   regex) are always rejected and block.

setup() {
  TEST_ROOT="$(mktemp -d)"
  PROJECT="$TEST_ROOT/project"
  BIN="$TEST_ROOT/bin"
  mkdir -p "$PROJECT" "$BIN"
  unset CODEX_PROJECT_DIR CLAUDE_PROJECT_DIR SECURITY_GATE_SHELLCHECK
  unset SECURITY_GATE_SHELLCHECK_EXCLUDE_GLOBS SECURITY_GATE_SKIP PG_MODE
  unset SECURITY_GATE_STACK_PROFILE SECURITY_GATE_GARAK_TARGET
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR

  SCRIPT_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
  ADAPTER="$SCRIPT_ROOT/../process-gate/scripts/check-security-diff.sh"
  export SCANNER_FIXTURES="$TEST_ROOT"
  export SEMGREP_MODE=clean
  export OSV_MODE=clean
  export GITLEAKS_MODE=real_stub
  export REAL_PY
  REAL_PY="$(python3 -I -c 'import os, sys; print(os.path.realpath(sys.executable))')"

  for cmd in bash git basename dirname mktemp mkdir readlink ls sort tail rm head awk cat sed grep jq tr wc cut; do
    if command -v "$cmd" >/dev/null 2>&1; then
      ln -s "$(command -v "$cmd")" "$BIN/$cmd"
    fi
  done
  ln -s "$REAL_PY" "$BIN/python3"

  # Semgrep stub: supports full-tree scan and reports findings when configured.
  cat > "$BIN/semgrep" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = "--version" ] && { echo "1.157.0"; exit 0; }
[ "${SEMGREP_FAIL:-0}" = "1" ] && exit 42
target=""
for a in "$@"; do
  case "$a" in --*|scan) ;; *) target="$a" ;; esac
done
if [ -n "${SEMGREP_STDOUT:-}" ]; then
  printf '%s\n' "$SEMGREP_STDOUT"
  exit "${SEMGREP_EXIT:-0}"
fi
if [ "${SEMGREP_MODE:-clean}" = "partial" ]; then
  file="${SEMGREP_PARTIAL_FILE:-artwork/old.html}"
  path="$file"
  if [ -d "$target" ]; then
    path="$target/$file"
  fi
  printf '{"results":[],"errors":[{"type":"PartialParsing","path":"%s"}],"paths":{"scanned":["%s"]}}\n' \
    "$path" "$path"
  exit 0
fi
if [ "${SEMGREP_MODE:-clean}" = "detect" ]; then
  file="${SEMGREP_FINDING_FILE:-src/app.ts}"
  rule="${SEMGREP_FINDING_RULE:-javascript.lang.security.audit.xss}"
  sev="${SEMGREP_FINDING_SEV:-ERROR}"
  path="$file"
  if [ -d "$target" ]; then
    path="$target/$file"
  fi
  printf '{"results":[{"check_id":"%s","path":"%s","start":{"line":1},"extra":{"severity":"%s","message":"seeded semgrep finding"}}],"errors":[],"paths":{"scanned":["%s"]}}\n' \
    "$rule" "$path" "$sev" "$path"
  exit 0
fi
if [ -f "$target" ]; then
  printf '{"results":[],"errors":[],"paths":{"scanned":["%s"]}}\n' "$target"
else
  printf '{"results":[],"errors":[],"paths":{"scanned":[]}}\n'
fi
SH

  # OSV-scanner stub: speaks 2.6.0 dialect, emits receipts for tracked lockfiles
  # or failure-free no-source exit 128 when none exist.
  cat > "$BIN/osv-scanner" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = "--version" ] && { printf '%s\n' "${OSV_VERSION_LINE-osv-scanner version: 2.6.0}"; exit 0; }
[ "${OSV_FAIL:-0}" = "1" ] && exit 42
config="" dir=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --config) config="$2"; shift 2 ;;
    --*) shift ;;
    *) dir="$1"; shift ;;
  esac
done
root="$(cd "$dir" && pwd)" || exit 2
printf 'Scanning dir %s\nStarting filesystem walk for root: /\n' "$root" >&2
locks=()
while IFS= read -r -d '' f; do
  case "${f##*/}" in
    package-lock.json|pnpm-lock.yaml|yarn.lock|uv.lock|Cargo.lock|go.sum|requirements*.txt)
      locks+=("$f") ;;
  esac
done < <(git -C "$root" ls-files -z 2>/dev/null)
if [ "${#locks[@]}" -eq 0 ]; then
  printf 'End status: 2 dirs visited, 5 inodes visited, 0 Extract calls, 1ms elapsed, 1ms wall time\n' >&2
  printf 'No package sources found, --help for usage information.\n' >&2
  exit 128
fi
for lock in "${locks[@]}"; do
  printf 'Scanned %s/%s file and found 1 packages\n' "$root" "$lock" >&2
done
if [ "${OSV_MODE:-clean}" = "vuln" ] && ! { [ -n "$config" ] && grep -q FIXTURE-HIGH "$config"; }; then
  printf '{"results":[{"source":{"path":"%s/%s","type":"lockfile"},"packages":[{"package":{"name":"fixture","version":"1.0","ecosystem":"npm"},"groups":[],"vulnerabilities":[{"id":"FIXTURE-HIGH","summary":"seeded advisory","database_specific":{"severity":"HIGH"}}]}]}]}\n' \
    "$root" "${locks[0]}"
  exit 1
fi
printf '{"results":[]}\n'
exit 0
SH

  # Gitleaks stub: evaluates TOML [[allowlists]] (targetRules, regexTarget,
  # paths, condition, regexes) and .gitleaksignore against real file/commit
  # content so both narrow and broad allowlists are tested faithfully.
  cat > "$BIN/gitleaks" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = "version" ] && { echo "8.30.1"; exit 0; }
[ "${GITLEAKS_FAIL:-0}" = "1" ] && exit 42
source_dir="." config="" ignore_dir="" report="" log_opts="" no_git=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --source) source_dir="$2"; shift 2 ;;
    --config) config="$2"; shift 2 ;;
    --gitleaks-ignore-path) ignore_dir="$2"; shift 2 ;;
    --report-path) report="$2"; shift 2 ;;
    --log-opts=*) log_opts="${1#--log-opts=}"; shift ;;
    --no-git) no_git=1; shift ;;
    *) shift ;;
  esac
done
exec "$REAL_PY" -I - "$source_dir" "$config" "$ignore_dir" "$report" "$log_opts" "$no_git" <<'PY'
import json, os, re, subprocess, sys, tomllib

source_dir, config_p, ignore_dir, report_p, log_opts, no_git_s = sys.argv[1:7]
no_git = no_git_s == "1"

allowlists = []
if config_p and os.path.isfile(config_p):
    with open(config_p, "rb") as fh:
        doc = tomllib.loads(fh.read().decode("utf-8"))
    for k, v in doc.items():
        if k.lower() == "allowlists" and isinstance(v, list):
            allowlists.extend(v)
        elif k.lower() == "allowlist" and isinstance(v, dict):
            allowlists.append(v)

ignores = set()
if ignore_dir:
    ig_file = os.path.join(ignore_dir, ".gitleaksignore") if os.path.isdir(ignore_dir) else ignore_dir
    if os.path.isfile(ig_file):
        with open(ig_file) as fh:
            for ln in fh:
                ln = ln.strip()
                if ln and not ln.startswith("#"):
                    ignores.add(ln)

# Rules detected by this fixture:
# 1) github-pat: ghp_<36 alnum>
# 2) generic-api-key: key/token/api_key/episode_id assignment with 16+ char value
PAT_RE = re.compile(r"(gh" + r"p_[0-9A-Za-z]{36})")
GENERIC_RE = re.compile(r'(?i)(?:api[_-]?key|secret|token|episode[_-]?key)\s*[:=]\s*["\']([A-Za-z0-9_./-]{12,})["\']')


def is_allowed(rule_id, file_p, secret, full_match, line_text):
    for al in allowlists:
        low = {k.lower(): v for k, v in al.items()}
        tr = low.get("targetrules")
        if tr and rule_id not in tr:
            continue
        cond = (low.get("condition") or "OR").upper()
        paths = low.get("paths") or []
        regexes = low.get("regexes") or []
        rtarget = (low.get("regextarget") or "secret").lower()
        target_str = secret if rtarget == "secret" else (full_match if rtarget == "match" else line_text)
        path_ok = any(re.search(p, file_p) for p in paths) if paths else None
        rx_ok = any(re.search(re.sub(r"(?<!\\)\\z", r"\\Z", r), target_str) for r in regexes) if regexes else None
        checks = [c for c in (path_ok, rx_ok) if c is not None]
        if not checks:
            continue
        if cond == "AND":
            if all(checks):
                return True
        else:
            if any(checks):
                return True
    return False


leaks = []


def scan_lines(file_p, lines, commit=""):
    for lineno, text in enumerate(lines, 1):
        for rule_id, rx, desc in (
            ("github-pat", PAT_RE, "GitHub Personal Access Token"),
            ("generic-api-key", GENERIC_RE, "Detected a Generic API Key"),
        ):
            for m in rx.finditer(text):
                secret = m.group(1)
                if is_allowed(rule_id, file_p, secret, m.group(0), text):
                    continue
                fp = f"{commit}:{file_p}:{rule_id}:{lineno}" if commit else f"{file_p}:{rule_id}:{lineno}"
                if fp in ignores:
                    continue
                leaks.append({
                    "RuleID": rule_id,
                    "Description": desc,
                    "File": file_p,
                    "StartLine": lineno,
                    "Commit": commit,
                    "Secret": "REDACTED",
                    "Match": "REDACTED",
                    "Fingerprint": fp,
                })


if no_git:
    root = os.path.abspath(source_dir)
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = sorted(d for d in dirnames if d != ".git")
        for fn in sorted(filenames):
            full = os.path.join(dirpath, fn)
            rel = os.path.relpath(full, root).replace("\\", "/")
            try:
                with open(full, encoding="utf-8", errors="replace") as fh:
                    scan_lines(rel, fh.read().splitlines(), "")
            except OSError:
                pass
else:
    cmd = ["git", "-C", source_dir, "rev-list", log_opts] if log_opts else ["git", "-C", source_dir, "rev-list", "--all"]
    commits = subprocess.check_output(cmd, text=True).splitlines()
    for c in commits:
        diff = subprocess.check_output(
            ["git", "-C", source_dir, "show", "--format=", "-U0", c], text=True, errors="replace"
        )
        cur_file = ""
        cur_line = 0
        for raw_ln in diff.splitlines():
            if raw_ln.startswith("+++ b/"):
                cur_file = raw_ln[6:]
            elif raw_ln.startswith("@@ "):
                hm = re.search(r"\+(\d+)", raw_ln)
                cur_line = int(hm.group(1)) - 1 if hm else 0
            elif raw_ln.startswith("+") and not raw_ln.startswith("+++"):
                cur_line += 1
                if cur_file:
                    for rule_id, rx, desc in (
                        ("github-pat", PAT_RE, "GitHub Personal Access Token"),
                        ("generic-api-key", GENERIC_RE, "Detected a Generic API Key"),
                    ):
                        for m in rx.finditer(raw_ln[1:]):
                            secret = m.group(1)
                            if is_allowed(rule_id, cur_file, secret, m.group(0), raw_ln[1:]):
                                continue
                            fp = f"{c}:{cur_file}:{rule_id}:{cur_line}"
                            if fp in ignores:
                                continue
                            leaks.append({
                                "RuleID": rule_id,
                                "Description": desc,
                                "File": cur_file,
                                "StartLine": cur_line,
                                "Commit": c,
                                "Secret": "REDACTED",
                                "Match": "REDACTED",
                                "Fingerprint": fp,
                            })

with open(report_p, "w") as fh:
    json.dump(leaks, fh)
sys.exit(1 if leaks else 0)
PY
SH

  # gh stub for merge-mode gate-config-approved tests.
  cat > "$BIN/gh" <<'SH'
#!/usr/bin/env bash
case "$1 $2" in
  "repo view")
    printf '{"owner":{"login":"repo-owner","type":"User"},"nameWithOwner":"repo-owner/project"}\n'
    exit 0 ;;
  "pr list")
    sep=""
    printf '['
    for f in "$SCANNER_FIXTURES"/gh-pr-*.json; do
      [ -e "$f" ] || continue
      printf '%s' "$sep"; cat "$f"; sep=","
    done
    printf ']\n'
    exit 0 ;;
  "pr view")
    f="$SCANNER_FIXTURES/gh-pr-$3.json"
    [ -f "$f" ] || exit 1
    cat "$f"
    exit 0 ;;
esac
exit 1
SH

  chmod +x "$BIN/semgrep" "$BIN/osv-scanner" "$BIN/gitleaks" "$BIN/gh"

  # Initialize repository WITHOUT any baseline on the base commit.
  git -C "$PROJECT" init -q -b main
  git -C "$PROJECT" config user.email "security-gate@trellis.test"
  git -C "$PROJECT" config user.name "trellis test"
  mkdir -p "$PROJECT/src"
  printf 'export const base = 1;\n' > "$PROJECT/src/base.ts"
  git -C "$PROJECT" add -A
  git -C "$PROJECT" commit -qm "initial pre-trellis commit"

  # Runtime-assembled synthetic token (no literal token in test source).
  TOKEN="ghp_$(printf '%s' 0123456789abcdefghij ABCDEFGHIJ 012345)"
  EPISODE_KEY="$(printf '%s' ep-2026 -s01e04 -pilot)"
}

teardown() {
  rm -rf "$TEST_ROOT"
}

commit_all() {
  git -C "$PROJECT" add -A
  git -C "$PROJECT" commit -qm "${1:-change}"
}

head_sha() {
  git -C "$PROJECT" rev-parse HEAD
}

add_pr() {
  local num="$1" head="$2" author="${3:-}" body="${4:-}" comments="[]"
  if [ -n "$author" ]; then
    comments="$(jq -cn --arg a "$author" --arg b "$body" '[{author:{login:$a},body:$b}]')"
  fi
  jq -cn --argjson n "$num" --arg h "$head" --argjson c "$comments" \
    '{number:$n,state:"OPEN",headRefOid:$h,baseRefName:"main",comments:$c,reviews:[]}' \
    > "$SCANNER_FIXTURES/gh-pr-$num.json"
}

run_diff() {
  run env PATH="$BIN" SECURITY_GATE_PROJECT_NAME=project "$@" \
    bash "$SCRIPT_ROOT/scripts/run-diff.sh" "$PROJECT" --range=main..HEAD --no-llm "${DIFF_ARGS[@]}"
}

# --- core bootstrap behaviour -----------------------------------------------

@test "no base baseline + clean head passes as bootstrap (and adapter accepts it)" {
  git -C "$PROJECT" checkout -qb feat/clean
  printf 'export const app = 2;\n' > "$PROJECT/src/app.ts"
  commit_all "add app"
  DIFF_ARGS=(--mode=push)
  run_diff
  [ "$status" -eq 0 ] || { echo "rc=$status; $output"; false; }
  [[ "$output" == *"## security-gate verdict (bootstrap)"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Baseline:          bootstrap (full scan of head; complete) — "* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: MERGEABLE"* ]] || { echo "$output"; false; }

  # The process-gate adapter accepts the complete bootstrap Baseline row.
  run env PATH="$BIN:/usr/bin:/bin" CLAUDE_PROJECT_DIR="$PROJECT" \
    PG_MODE=push SECURITY_GATE_PROJECT_NAME=project \
    bash "$ADAPTER" --range=main..HEAD
  [ "$status" -eq 0 ] || { echo "adapter rc=$status; $output"; false; }
  [[ "$output" == *"Overall: MERGEABLE"* ]] || { echo "$output"; false; }
}

@test "no base baseline + seeded finding blocks (semgrep, osv, gitleaks)" {
  git -C "$PROJECT" checkout -qb feat/findings
  printf '{"lockfileVersion":3,"packages":{}}\n' > "$PROJECT/package-lock.json"
  printf 'export const app = 2;\n' > "$PROJECT/src/app.ts"
  commit_all "add app and lockfile"

  DIFF_ARGS=(--mode=push)
  run_diff SEMGREP_MODE=detect
  [ "$status" -eq 1 ] || { echo "semgrep rc=$status; $output"; false; }
  [[ "$output" == *"## security-gate verdict (bootstrap)"* ]] || { echo "$output"; false; }
  [[ "$output" == *"SAST:              ❌ fail"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }
  [[ "$output" == *"semgrep/javascript.lang.security.audit.xss"* ]] || { echo "$output"; false; }

  run_diff OSV_MODE=vuln
  [ "$status" -eq 1 ] || { echo "osv rc=$status; $output"; false; }
  [[ "$output" == *"Deps:              ❌ fail"* ]] || { echo "$output"; false; }
  [[ "$output" == *"osv/FIXTURE-HIGH"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }

  printf 'const tok = "%s";\n' "$TOKEN" > "$PROJECT/src/leak.ts"
  commit_all "add secret"
  run_diff
  [ "$status" -eq 1 ] || { echo "gitleaks rc=$status; $output"; false; }
  [[ "$output" == *"Secrets:           ❌ fail"* ]] || { echo "$output"; false; }
  [[ "$output" == *"gitleaks/github-pat"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }
}

@test "incomplete engine blocks in bootstrap mode (semgrep, osv, gitleaks, garak)" {
  git -C "$PROJECT" checkout -qb feat/incomplete
  printf 'export const app = 2;\n' > "$PROJECT/src/app.ts"
  commit_all "add app"
  DIFF_ARGS=(--mode=push)

  run_diff SEMGREP_FAIL=1
  [ "$status" -eq 1 ] || { echo "semgrep fail rc=$status; $output"; false; }
  [[ "$output" == *"Baseline:          ❌ bootstrap incomplete (semgrep failed)"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }

  run_diff OSV_FAIL=1
  [ "$status" -eq 1 ] || { echo "osv fail rc=$status; $output"; false; }
  [[ "$output" == *"Baseline:          ❌ bootstrap incomplete (osv-scanner failed)"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }

  run_diff GITLEAKS_FAIL=1
  [ "$status" -eq 1 ] || { echo "gitleaks fail rc=$status; $output"; false; }
  [[ "$output" == *"Baseline:          ❌ bootstrap incomplete (gitleaks failed)"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }

  # web-rag-llm requires Garak; without SECURITY_GATE_GARAK_TARGET it is incomplete and blocks.
  run_diff SECURITY_GATE_STACK_PROFILE=web-rag-llm
  [ "$status" -eq 1 ] || { echo "garak fail rc=$status; $output"; false; }
  [[ "$output" == *"Baseline:          ❌ bootstrap incomplete (garak failed)"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Stack-specific:    ❌ fail"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }
}

@test "base baseline present keeps current diff behaviour and never falls back to bootstrap" {
  mkdir -p "$PROJECT/audits"
  cat > "$PROJECT/audits/2026-01-01-baseline-project.json" <<'JSON'
{
  "schema": "security-gate.baseline.v2",
  "profile": "web-next",
  "complete": true,
  "engines": {
    "semgrep": {"status": "ok", "exit": 0},
    "osv-scanner": {"status": "not_applicable", "exit": 3},
    "gitleaks": {"status": "ok", "exit": 0}
  },
  "findings": [],
  "historical_findings": []
}
JSON
  commit_all "commit base baseline"

  git -C "$PROJECT" checkout -qb feat/with-base-baseline
  printf '# docs\n' > "$PROJECT/README.md"
  commit_all "docs change"
  DIFF_ARGS=(--mode=push)
  run_diff
  [ "$status" -eq 0 ] || { echo "rc=$status; $output"; false; }
  [[ "$output" == *"## security-gate verdict (diff)"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Baseline:          complete — 2026-01-01-baseline-project.json"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: MERGEABLE"* ]] || { echo "$output"; false; }

  # An incomplete base baseline still blocks in diff mode; never bootstraps around it.
  git -C "$PROJECT" checkout -q main
  cat > "$PROJECT/audits/2026-01-01-baseline-project.json" <<'JSON'
{
  "schema": "security-gate.baseline.v2",
  "profile": "web-next",
  "complete": false,
  "engines": {
    "semgrep": {"status": "failed", "exit": 2},
    "osv-scanner": {"status": "not_applicable", "exit": 3},
    "gitleaks": {"status": "ok", "exit": 0}
  },
  "findings": [],
  "historical_findings": []
}
JSON
  commit_all "incomplete base baseline"
  git -C "$PROJECT" checkout -qb feat/with-incomplete-base
  printf '# docs2\n' > "$PROJECT/README2.md"
  commit_all "docs2"
  run_diff
  [ "$status" -eq 1 ] || { echo "rc=$status; $output"; false; }
  [[ "$output" == *"## security-gate verdict (diff)"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Baseline:          ❌ incomplete (semgrep failed)"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }
}

@test "head-committed baseline is ignored for dedupe (kept and no-llm-pass entries still block)" {
  git -C "$PROJECT" checkout -qb feat/head-baseline-dedupe
  printf 'export const app = 2;\n' > "$PROJECT/src/app.ts"
  mkdir -p "$PROJECT/audits"
  cat > "$PROJECT/audits/2026-12-15-baseline-project.json" <<'JSON'
{
  "schema": "security-gate.baseline.v2",
  "profile": "web-next",
  "complete": true,
  "engines": {
    "semgrep": {"status": "ok", "exit": 0},
    "osv-scanner": {"status": "not_applicable", "exit": 3},
    "gitleaks": {"status": "ok", "exit": 0}
  },
  "findings": [
    {
      "id": "semgrep-0001",
      "tool": "semgrep",
      "rule": "javascript.lang.security.audit.xss",
      "severity": "high",
      "file": "src/app.ts",
      "line": 1,
      "message": "seeded semgrep finding",
      "triage": "kept",
      "triage_reason": "Known finding"
    }
  ],
  "historical_findings": []
}
JSON
  commit_all "commit head baseline with kept finding"
  DIFF_ARGS=(--mode=push)
  run_diff SEMGREP_MODE=detect
  [ "$status" -eq 1 ] || { echo "rc=$status; $output"; false; }
  [[ "$output" == *"## security-gate verdict (bootstrap)"* ]] || { echo "$output"; false; }
  [[ "$output" == *"semgrep/javascript.lang.security.audit.xss"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }

  # Same with no-llm-pass: still ignored for dedupe and blocks.
  sed 's/"kept"/"no-llm-pass"/' "$PROJECT/audits/2026-12-15-baseline-project.json" > "$PROJECT/audits/tmp.json"
  mv "$PROJECT/audits/tmp.json" "$PROJECT/audits/2026-12-15-baseline-project.json"
  commit_all "switch to no-llm-pass"
  run_diff SEMGREP_MODE=detect
  [ "$status" -eq 1 ] || { echo "rc=$status; $output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }
}

# --- head-supplied false-positive handling in bootstrap mode ----------------

@test "generic-api-key on episode-id suppressed by narrow head allowlist passes push with notice" {
  git -C "$PROJECT" checkout -qb feat/episode-ids
  mkdir -p "$PROJECT/content"
  printf 'export const episode_key = "%s";\n' "$EPISODE_KEY" > "$PROJECT/content/episodes.ts"
  cat > "$PROJECT/.gitleaks.toml" <<'TOML'
[extend]
useDefault = true

[[allowlists]]
description = "Episode identifiers"
targetRules = ["generic-api-key"]
regexTarget = "secret"
regexes = ['''^ep-[0-9]{4}-[a-z0-9-]+$''']
TOML
  commit_all "add episode identifiers and narrow allowlist"
  local head
  head="$(head_sha)"

  DIFF_ARGS=(--mode=push)
  run_diff
  [ "$status" -eq 0 ] || { echo "rc=$status; $output"; false; }
  [[ "$output" == *"## security-gate verdict (bootstrap)"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: MERGEABLE"* ]] || { echo "$output"; false; }
  [[ "$output" == *"NOTICE: bootstrap suppressed 2 finding(s) via head-supplied false-positive config; merge requires gate-config-approved: $head"* ]] || { echo "$output"; false; }
  [[ "$output" == *"suppressed gitleaks/generic-api-key @ content/episodes.ts:1 (via head .gitleaks.toml narrow allowlist) [identity: content/episodes.ts:generic-api-key:1]"* ]] || { echo "$output"; false; }
  [[ "$output" == *"suppressed gitleaks/generic-api-key @ content/episodes.ts:1 (via head .gitleaks.toml narrow allowlist) [identity: $head:content/episodes.ts:generic-api-key:1]"* ]] || { echo "$output"; false; }

  # Any unsuppressed secret alongside the allowlisted episode-id still blocks.
  printf 'const tok = "%s";\n' "$TOKEN" > "$PROJECT/content/real-leak.ts"
  commit_all "add real secret"
  run_diff
  [ "$status" -eq 1 ] || { echo "real leak rc=$status; $output"; false; }
  [[ "$output" == *"gitleaks/github-pat"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }
}

@test "narrow head allowlist in merge mode blocks without approval; approval lifts only config block" {
  git -C "$PROJECT" checkout -qb feat/episode-ids-merge
  mkdir -p "$PROJECT/content"
  printf 'export const episode_key = "%s";\n' "$EPISODE_KEY" > "$PROJECT/content/episodes.ts"
  cat > "$PROJECT/.gitleaks.toml" <<'TOML'
[extend]
useDefault = true

[[allowlists]]
description = "Episode identifiers"
targetRules = ["generic-api-key"]
regexTarget = "secret"
regexes = ['''^ep-[0-9]{4}-[a-z0-9-]+$''']
TOML
  commit_all "add episode identifiers and narrow allowlist"
  local head
  head="$(head_sha)"

  # Open PR without owner approval: merge mode MUST NOT apply head allowlist and blocks.
  add_pr 12 "$head"
  DIFF_ARGS=(--mode=merge)
  run_diff
  [ "$status" -eq 1 ] || { echo "unapproved merge rc=$status; $output"; false; }
  [[ "$output" == *"Secrets:           ❌ fail"* ]] || { echo "$output"; false; }
  [[ "$output" == *"gitleaks/generic-api-key"* ]] || { echo "$output"; false; }
  [[ "$output" == *"security config changed: needs human review"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }

  # Owner posts gate-config-approved for exact head SHA: approval lifts ONLY
  # the config-change block; merge mode NEVER applies head suppressions (L1),
  # so the finding remains active and merge stays BLOCKED.
  add_pr 12 "$head" "repo-owner" "gate-config-approved: $head"
  run_diff
  [ "$status" -eq 1 ] || { echo "approved merge with finding rc=$status; $output"; false; }
  [[ "$output" != *"security config changed: needs human review"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Secrets:           ❌ fail"* ]] || { echo "$output"; false; }
  [[ "$output" == *"gitleaks/generic-api-key"* ]] || { echo "$output"; false; }
  [[ "$output" != *"NOTICE: bootstrap suppressed"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }

  # On a clean head (no active findings), owner approval lifts the config block
  # and merge passes.
  git -C "$PROJECT" checkout -qb feat/config-only-approved main
  cat > "$PROJECT/.gitleaks.toml" <<'TOML'
[extend]
useDefault = true

[[allowlists]]
description = "Episode identifiers"
targetRules = ["generic-api-key"]
regexTarget = "secret"
regexes = ['''^ep-[0-9]{4}-[a-z0-9-]+$''']
TOML
  commit_all "add narrow allowlist with clean code"
  head="$(head_sha)"
  add_pr 13 "$head" "repo-owner" "gate-config-approved: $head"
  run_diff
  [ "$status" -eq 0 ] || { echo "approved clean merge rc=$status; $output"; false; }
  [[ "$output" == *"Overall: MERGEABLE"* ]] || { echo "$output"; false; }
}

@test "broad head allowlist (path or catch-all regex) does not count and blocks even on push" {
  git -C "$PROJECT" checkout -qb feat/broad-allowlists
  mkdir -p "$PROJECT/content"
  printf 'export const episode_key = "%s";\n' "$EPISODE_KEY" > "$PROJECT/content/episodes.ts"
  DIFF_ARGS=(--mode=push)

  # Case 1: path-only allowlist.
  cat > "$PROJECT/.gitleaks.toml" <<'TOML'
[extend]
useDefault = true

[[allowlists]]
description = "Ignore episodes file"
paths = ['''content/episodes\.ts''']
TOML
  commit_all "path-only allowlist"
  run_diff
  [ "$status" -eq 1 ] || { echo "path-only rc=$status; $output"; false; }
  [[ "$output" == *"rejected: path-only or empty allowlist"* ]] || { echo "$output"; false; }
  [[ "$output" == *"gitleaks/generic-api-key"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }

  # Case 2: paths + regexes with default OR condition (still broad by path).
  cat > "$PROJECT/.gitleaks.toml" <<'TOML'
[extend]
useDefault = true

[[allowlists]]
description = "Path OR regex"
paths = ['''content/''']
regexes = ['''^ep-[0-9]{4}-[a-z0-9-]+$''']
TOML
  commit_all "path OR regex allowlist"
  run_diff
  [ "$status" -eq 1 ] || { echo "path-or rc=$status; $output"; false; }
  [[ "$output" == *'requires condition = "AND"'* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }

  # Case 3: catch-all wildcard regex (.*).
  cat > "$PROJECT/.gitleaks.toml" <<'TOML'
[extend]
useDefault = true

[[allowlists]]
description = "Catch-all"
targetRules = ["generic-api-key"]
regexes = ['''^.*$''']
TOML
  commit_all "catch-all regex allowlist"
  run_diff
  [ "$status" -eq 1 ] || { echo "catch-all rc=$status; $output"; false; }
  [[ "$output" == *"catch-all or overly broad regex"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }

  # Case 4: overly broad character-class regex that matches arbitrary API keys.
  cat > "$PROJECT/.gitleaks.toml" <<'TOML'
[extend]
useDefault = true

[[allowlists]]
description = "Broad alnum"
targetRules = ["generic-api-key"]
regexes = ['''^[a-z0-9-]+$''']
TOML
  commit_all "broad char-class regex allowlist"
  run_diff
  [ "$status" -eq 1 ] || { echo "broad char-class rc=$status; $output"; false; }
  [[ "$output" == *"catch-all or overly broad regex"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }
}

@test "head .gitleaksignore fingerprint and head baseline dropped FP suppress only exact findings on push and never on merge" {
  git -C "$PROJECT" checkout -qb feat/head-ignore-and-fp
  mkdir -p "$PROJECT/content" "$PROJECT/audits"
  printf 'export const episode_key = "%s";\n' "$EPISODE_KEY" > "$PROJECT/content/episodes.ts"
  commit_all "add episode key"
  local ep_commit
  ep_commit="$(head_sha)"
  printf 'content/episodes.ts:generic-api-key:1\n%s:content/episodes.ts:generic-api-key:1\n' "$ep_commit" > "$PROJECT/.gitleaksignore"
  cat > "$PROJECT/audits/2026-12-15-baseline-project.json" <<'JSON'
{
  "schema": "security-gate.baseline.v2",
  "profile": "web-next",
  "complete": true,
  "engines": {
    "semgrep": {"status": "ok", "exit": 0},
    "osv-scanner": {"status": "not_applicable", "exit": 3},
    "gitleaks": {"status": "ok", "exit": 0}
  },
  "findings": [
    {
      "id": "semgrep-0001",
      "tool": "semgrep",
      "rule": "javascript.lang.security.audit.xss",
      "severity": "high",
      "file": "src/base.ts",
      "line": 1,
      "message": "seeded semgrep finding",
      "triage": "dropped",
      "triage_reason": "Static constant, no user input"
    }
  ],
  "historical_findings": []
}
JSON
  commit_all "add .gitleaksignore and dropped FP disposition"
  local head
  head="$(head_sha)"

  # Push mode: exact occurrences are suppressed with NOTICE naming each identity.
  DIFF_ARGS=(--mode=push)
  run_diff SEMGREP_MODE=detect SEMGREP_FINDING_FILE=src/base.ts
  [ "$status" -eq 0 ] || { echo "push rc=$status; $output"; false; }
  [[ "$output" == *"Overall: MERGEABLE"* ]] || { echo "$output"; false; }
  [[ "$output" == *"NOTICE: bootstrap suppressed 3 finding(s) via head-supplied false-positive config; merge requires gate-config-approved: $head"* ]] || { echo "$output"; false; }
  [[ "$output" == *"suppressed gitleaks/generic-api-key @ content/episodes.ts:1 (via head .gitleaksignore fingerprint) [identity: content/episodes.ts:generic-api-key:1]"* ]] || { echo "$output"; false; }
  [[ "$output" == *"suppressed gitleaks/generic-api-key @ content/episodes.ts:1 (via head .gitleaksignore fingerprint) [identity: $ep_commit:content/episodes.ts:generic-api-key:1]"* ]] || { echo "$output"; false; }
  [[ "$output" == *"suppressed semgrep/javascript.lang.security.audit.xss @ src/base.ts:1 (via head baseline FP disposition (2026-12-15-baseline-project.json: Static constant, no user input)) [identity: semgrep/javascript.lang.security.audit.xss @ src/base.ts:1]"* ]] || { echo "$output"; false; }

  # Merge mode without approval: neither suppression applies and both block.
  add_pr 19 "$head"
  DIFF_ARGS=(--mode=merge)
  run_diff SEMGREP_MODE=detect SEMGREP_FINDING_FILE=src/base.ts
  [ "$status" -eq 1 ] || { echo "unapproved merge rc=$status; $output"; false; }
  [[ "$output" == *"SAST:              ❌ fail"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Secrets:           ❌ fail"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }

  # Merge mode with owner approval (L1): config-change block is lifted, but
  # head suppressions NEVER apply in merge mode, so both findings remain active.
  add_pr 19 "$head" "repo-owner" "gate-config-approved: $head"
  run_diff SEMGREP_MODE=detect SEMGREP_FINDING_FILE=src/base.ts
  [ "$status" -eq 1 ] || { echo "approved merge rc=$status; $output"; false; }
  [[ "$output" != *"security config changed: needs human review"* ]] || { echo "$output"; false; }
  [[ "$output" == *"SAST:              ❌ fail"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Secrets:           ❌ fail"* ]] || { echo "$output"; false; }
  [[ "$output" != *"NOTICE: bootstrap suppressed"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }
}

@test "L2: exact commit ignore retains other occurrences on the same rule/file/line and rejects mismatched disposition fingerprints" {
  git -C "$PROJECT" checkout -qb feat/l2-exact-identity
  mkdir -p "$PROJECT/content" "$PROJECT/audits"
  printf 'export const episode_key = "%s";\n' "ep-2026-s01e01-first-commit" > "$PROJECT/content/episodes.ts"
  commit_all "first commit with episode key"
  local c1
  c1="$(head_sha)"

  printf 'export const episode_key = "%s";\n' "ep-2026-s01e02-second-commit" > "$PROJECT/content/episodes.ts"
  printf '%s:content/episodes.ts:generic-api-key:1\n' "$c1" > "$PROJECT/.gitleaksignore"
  commit_all "second commit at same rule/file/line with only c1 ignored"

  # Commit c1 is ignored, but commit c2 and current-tree at the same rule/file/line
  # MUST remain active and block.
  DIFF_ARGS=(--mode=push)
  run_diff
  [ "$status" -eq 1 ] || { echo "l2 rc=$status; $output"; false; }
  [[ "$output" == *"Secrets:           ❌ fail"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }
  [[ "$output" == *"suppressed gitleaks/generic-api-key @ content/episodes.ts:1 (via head .gitleaksignore fingerprint) [identity: $c1:content/episodes.ts:generic-api-key:1]"* ]] || { echo "$output"; false; }

  # A head baseline FP disposition that specifies a fingerprint MUST NOT suppress
  # a Semgrep finding that has no fingerprint, and a disposition with no fingerprint
  # MUST NOT suppress a fingerprinted Gitleaks finding.
  git -C "$PROJECT" checkout -qb feat/l2-disp-fp main
  mkdir -p "$PROJECT/content" "$PROJECT/audits"
  printf 'export const episode_key = "%s";\n' "$EPISODE_KEY" > "$PROJECT/content/episodes.ts"
  cat > "$PROJECT/audits/2026-12-15-baseline-project.json" <<'JSON'
{
  "schema": "security-gate.baseline.v2",
  "profile": "web-next",
  "complete": true,
  "engines": {
    "semgrep": {"status": "ok", "exit": 0},
    "osv-scanner": {"status": "not_applicable", "exit": 3},
    "gitleaks": {"status": "ok", "exit": 0}
  },
  "findings": [
    {
      "id": "semgrep-0001",
      "tool": "semgrep",
      "rule": "javascript.lang.security.audit.xss",
      "severity": "high",
      "file": "src/base.ts",
      "line": 1,
      "fingerprint": "nonexistent-scanner-fp",
      "triage": "dropped",
      "triage_reason": "Disposition supplies a fingerprint the scanner does not emit"
    },
    {
      "id": "gitleaks-0001",
      "tool": "gitleaks",
      "rule": "generic-api-key",
      "severity": "high",
      "file": "content/episodes.ts",
      "line": 1,
      "triage": "dropped",
      "triage_reason": "Disposition omits fingerprint for fingerprinted gitleaks finding"
    }
  ],
  "historical_findings": []
}
JSON
  commit_all "add mismatched fingerprint dispositions"
  run_diff SEMGREP_MODE=detect SEMGREP_FINDING_FILE=src/base.ts
  [ "$status" -eq 1 ] || { echo "l2 disp fp rc=$status; $output"; false; }
  [[ "$output" == *"SAST:              ❌ fail"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Secrets:           ❌ fail"* ]] || { echo "$output"; false; }
  [[ "$output" != *"NOTICE: bootstrap suppressed"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }
}

@test "L3: broad allowlists (^.{64}$, missing targetRules) and mixed-invalid configs are rejected even on clean scans" {
  DIFF_ARGS=(--mode=push)

  # Case A: fixed-length wildcard ^.{64}$ must be rejected.
  git -C "$PROJECT" checkout -qb feat/l3-dot64 main
  mkdir -p "$PROJECT/content"
  local s64
  s64="$(printf 'k%.0s' {1..64})"
  printf 'export const api_key = "%s";\n' "$s64" > "$PROJECT/content/keys.ts"
  cat > "$PROJECT/.gitleaks.toml" <<'TOML'
[extend]
useDefault = true

[[allowlists]]
description = "64-char wildcard"
targetRules = ["generic-api-key"]
regexTarget = "secret"
regexes = ['''^.{64}$''']
TOML
  commit_all "add dot-64 allowlist"
  run_diff
  [ "$status" -eq 1 ] || { echo "dot64 rc=$status; $output"; false; }
  [[ "$output" == *"rejected:"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }

  # Case B: missing targetRules must be rejected even with a narrow literal regex.
  git -C "$PROJECT" checkout -qb feat/l3-no-rules main
  mkdir -p "$PROJECT/content"
  printf 'export const episode_key = "%s";\n' "$EPISODE_KEY" > "$PROJECT/content/episodes.ts"
  cat > "$PROJECT/.gitleaks.toml" <<'TOML'
[extend]
useDefault = true

[[allowlists]]
description = "Missing targetRules"
regexTarget = "secret"
regexes = ['''^ep-[0-9]{4}-[a-z0-9-]+$''']
TOML
  commit_all "add allowlist without targetRules"
  run_diff
  [ "$status" -eq 1 ] || { echo "no-rules rc=$status; $output"; false; }
  [[ "$output" == *"targetRules"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }

  # Case C: mixed valid + invalid config rejects the entire config (valid entry does NOT apply).
  git -C "$PROJECT" checkout -qb feat/l3-mixed main
  mkdir -p "$PROJECT/content"
  printf 'export const episode_key = "%s";\n' "$EPISODE_KEY" > "$PROJECT/content/episodes.ts"
  cat > "$PROJECT/.gitleaks.toml" <<'TOML'
[extend]
useDefault = true

[[allowlists]]
description = "Valid narrow episode id"
targetRules = ["generic-api-key"]
regexTarget = "secret"
regexes = ['''^ep-[0-9]{4}-[a-z0-9-]+$''']

[[allowlists]]
description = "Broad wildcard"
targetRules = ["generic-api-key"]
regexTarget = "secret"
regexes = ['''^.{64}$''']
TOML
  commit_all "add mixed valid and invalid allowlists"
  run_diff
  [ "$status" -eq 1 ] || { echo "mixed rc=$status; $output"; false; }
  [[ "$output" == *"rejected:"* ]] || { echo "$output"; false; }
  [[ "$output" == *"gitleaks/generic-api-key"* ]] || { echo "$output"; false; }
  [[ "$output" != *"NOTICE: bootstrap suppressed"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }

  # Case D: broad allowlist is validated and rejected even on a clean scan with zero findings.
  git -C "$PROJECT" checkout -qb feat/l3-clean-broad main
  cat > "$PROJECT/.gitleaks.toml" <<'TOML'
[extend]
useDefault = true

[[allowlists]]
description = "Broad on clean scan"
targetRules = ["generic-api-key"]
regexTarget = "secret"
regexes = ['''^.{64}$''']
TOML
  commit_all "add broad allowlist with clean code"
  run_diff
  [ "$status" -eq 1 ] || { echo "clean-broad rc=$status; $output"; false; }
  [[ "$output" == *"rejected:"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }
}

@test "L4: wrapper exiting 0 without writing output and failed ShellCheck enumeration block bootstrap" {
  git -C "$PROJECT" checkout -qb feat/l4-empty-output
  printf '#!/usr/bin/env bash\necho ok\n' > "$PROJECT/helper.sh"
  commit_all "add shell script"
  DIFF_ARGS=(--mode=push)

  # Copy skill tree to inject a silent-exit-0 semgrep.sh wrapper without modifying source.
  local skill_copy="$TEST_ROOT/skill-copy"
  cp -R "$SCRIPT_ROOT" "$skill_copy"
  cat > "$skill_copy/scripts/lib/semgrep.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$skill_copy/scripts/lib/semgrep.sh"
  run env PATH="$BIN" SECURITY_GATE_PROJECT_NAME=project \
    bash "$skill_copy/scripts/run-diff.sh" "$PROJECT" --range=main..HEAD --no-llm --mode=push
  [ "$status" -eq 1 ] || { echo "silent semgrep rc=$status; $output"; false; }
  [[ "$output" == *"semgrep"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }

  # Fault-inject ShellCheck file enumeration failure with shellcheck installed.
  cat > "$BIN/shellcheck" <<'SH'
#!/usr/bin/env bash
printf '[]\n'
exit 0
SH
  chmod +x "$BIN/shellcheck"
  local skill_sc="$TEST_ROOT/skill-sc"
  cp -R "$SCRIPT_ROOT" "$skill_sc"
  # Force the ShellCheck list generator to fail reading bootstrap-tracked.list.
  "$REAL_PY" -I - "$skill_sc/scripts/run-diff.sh" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
needle = 'with open(tracked_p, "rb") as fh:'
assert needle in s, "needle not found"
s = s.replace(needle, 'raise OSError("injected tracked list read failure")\n' + needle, 1)
open(p, "w").write(s)
PY
  run env PATH="$BIN" SECURITY_GATE_PROJECT_NAME=project SECURITY_GATE_SHELLCHECK=1 \
    bash "$skill_sc/scripts/run-diff.sh" "$PROJECT" --range=main..HEAD --no-llm --mode=push
  [ "$status" -eq 1 ] || { echo "sc enum fail rc=$status; $output"; false; }
  [[ "$output" == *"shellcheck"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }
}

@test "L5: failed git ls-tree during base baseline lookup blocks instead of entering bootstrap" {
  git -C "$PROJECT" checkout -qb feat/l5-ls-tree-fail
  printf 'export const app = 2;\n' > "$PROJECT/src/app.ts"
  commit_all "add app"

  local real_git
  real_git="$(readlink "$BIN/git")"
  rm -f "$BIN/git"
  cat > "$BIN/git" <<SH
#!/usr/bin/env bash
for arg in "\$@"; do
  if [ "\$arg" = "audits/" ]; then
    exit 128
  fi
done
exec "$real_git" "\$@"
SH
  chmod +x "$BIN/git"

  DIFF_ARGS=(--mode=push)
  run_diff
  [ "$status" -eq 1 ] || { echo "l5 rc=$status; $output"; false; }
  [[ "$output" != *"## security-gate verdict (bootstrap)"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }
}

@test "L6: bootstrap OSV preparation preserves caller GIT_INDEX_FILE byte-for-byte" {
  git -C "$PROJECT" checkout -qb feat/l6-index
  printf 'export const app = 2;\n' > "$PROJECT/src/app.ts"
  commit_all "add app"

  local alt_index="$TEST_ROOT/caller.index"
  GIT_INDEX_FILE="$alt_index" git -C "$PROJECT" read-tree HEAD
  printf 'export const staged_only = 99;\n' > "$PROJECT/src/staged-only.ts"
  GIT_INDEX_FILE="$alt_index" git -C "$PROJECT" add src/staged-only.ts
  rm -f "$PROJECT/src/staged-only.ts"

  local before_sha after_sha
  before_sha="$("$REAL_PY" -I -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$alt_index")"

  DIFF_ARGS=(--mode=push)
  run_diff GIT_INDEX_FILE="$alt_index"
  [ "$status" -eq 0 ] || { echo "l6 rc=$status; $output"; false; }

  after_sha="$("$REAL_PY" -I -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$alt_index")"
  [ "$before_sha" = "$after_sha" ] || { echo "caller index modified: $before_sha -> $after_sha"; false; }
}

@test "L7: failed NOTICE rendering blocks instead of silently suppressing findings" {
  git -C "$PROJECT" checkout -qb feat/l7-notice-fail
  mkdir -p "$PROJECT/content"
  printf 'export const episode_key = "%s";\n' "$EPISODE_KEY" > "$PROJECT/content/episodes.ts"
  cat > "$PROJECT/.gitleaks.toml" <<'TOML'
[extend]
useDefault = true

[[allowlists]]
description = "Episode identifiers"
targetRules = ["generic-api-key"]
regexTarget = "secret"
regexes = ['''^ep-[0-9]{4}-[a-z0-9-]+$''']
TOML
  commit_all "add episode key and narrow allowlist"

  local skill_copy="$TEST_ROOT/skill-notice"
  cp -R "$SCRIPT_ROOT" "$skill_copy"
  "$REAL_PY" -I - "$skill_copy/scripts/run-diff.sh" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
needle = 'with open(sup_p) as fh:'
assert needle in s, "needle not found"
s = s.replace(needle, 'raise OSError("injected NOTICE render failure")\n' + needle, 1)
open(p, "w").write(s)
PY
  run env PATH="$BIN" SECURITY_GATE_PROJECT_NAME=project \
    bash "$skill_copy/scripts/run-diff.sh" "$PROJECT" --range=main..HEAD --no-llm --mode=push
  [ "$status" -eq 1 ] || { echo "l7 rc=$status; $output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }
}

@test "empty-tree range (first push to empty remote) runs bootstrap cleanly" {
  local empty_tree
  empty_tree="$(git -C "$PROJECT" hash-object -t tree /dev/null)"
  run env PATH="$BIN" SECURITY_GATE_PROJECT_NAME=project \
    bash "$SCRIPT_ROOT/scripts/run-diff.sh" "$PROJECT" --range="$empty_tree..HEAD" --no-llm --mode=merge
  [ "$status" -eq 0 ] || { echo "empty-tree rc=$status; $output"; false; }
  [[ "$output" == *"## security-gate verdict (bootstrap)"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: MERGEABLE"* ]] || { echo "$output"; false; }
}

@test "bootstrap run-diff warns on PartialParsing for untouched files and blocks on touched files" {
  git -C "$PROJECT" checkout -qb feat/pp-untouched main
  mkdir -p "$PROJECT/artwork" "$PROJECT/src"
  printf '<div>old</div>\n' > "$PROJECT/artwork/old.html"
  commit_all "seed artwork on base"
  local base_sha
  base_sha="$(git -C "$PROJECT" rev-parse HEAD)"

  printf 'export const clean = 1;\n' > "$PROJECT/src/new.ts"
  commit_all "touch unrelated ts file"

  # Untouched PartialParsing file: real run-diff.sh bootstrap succeeds with count-only warning.
  run env PATH="$BIN" SECURITY_GATE_PROJECT_NAME=project SEMGREP_MODE=partial SEMGREP_PARTIAL_FILE=artwork/old.html \
    bash "$SCRIPT_ROOT/scripts/run-diff.sh" "$PROJECT" --range="$base_sha..HEAD" --no-llm --mode=merge
  [ "$status" -eq 0 ] || { echo "untouched rc=$status; $output"; false; }
  [[ "$output" == *"semgrep: PartialParsing warning (untouched by PR): 1 target(s)"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: MERGEABLE"* ]] || { echo "$output"; false; }

  # PR touches the PartialParsing file: real run-diff.sh bootstrap MUST block.
  printf '<div>changed</div>\n' > "$PROJECT/artwork/old.html"
  commit_all "touch partial-parsing html"
  run env PATH="$BIN" SECURITY_GATE_PROJECT_NAME=project SEMGREP_MODE=partial SEMGREP_PARTIAL_FILE=artwork/old.html \
    bash "$SCRIPT_ROOT/scripts/run-diff.sh" "$PROJECT" --range="$base_sha..HEAD" --no-llm --mode=merge
  [ "$status" -eq 1 ] || { echo "touched rc=$status; $output"; false; }
  [[ "$output" == *"semgrep did not complete: partial scan: JSON errors non-empty (PartialParsing)"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }
}
