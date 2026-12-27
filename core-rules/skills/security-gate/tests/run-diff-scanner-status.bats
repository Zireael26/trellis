#!/usr/bin/env bats
# Required scanners must complete, independently of the normalized findings.
# An isolated PATH makes absence deterministic even on a scanner-equipped host.

setup() {
  TEST_ROOT="$(mktemp -d)"
  PROJECT="$TEST_ROOT/project"
  BIN="$TEST_ROOT/bin"
  mkdir -p "$PROJECT/audits" "$BIN"
  unset CODEX_PROJECT_DIR CLAUDE_PROJECT_DIR SECURITY_GATE_SHELLCHECK
  unset SECURITY_GATE_SHELLCHECK_EXCLUDE_GLOBS SECURITY_GATE_SKIP
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
  unset SEMGREP_BASE_MODE
  export SEMGREP_MODE=clean GITLEAKS_MODE=clean OSV_MODE=clean SHELLCHECK_MODE=clean
  export SCANNER_FIXTURES="$TEST_ROOT"

  # Only infrastructure commands are inherited; never a real scanner.
  for cmd in bash git basename dirname mktemp mkdir readlink ls sort tail rm head awk cat sed grep cut tr; do
    ln -s "$(command -v "$cmd")" "$BIN/$cmd"
  done
  ln -s "$(python3 -c 'import sys; print(sys.executable)')" "$BIN/python3"

  git -C "$PROJECT" init -q
  git -C "$PROJECT" config user.email "security-gate@trellis.test"
  git -C "$PROJECT" config user.name "trellis test"
  printf '%s\n' '{"schema":"security-gate.baseline.v2","findings":[],"historical_findings":[]}' \
    > "$PROJECT/audits/2026-01-01-baseline-project.json"
  git -C "$PROJECT" add -A
  git -C "$PROJECT" commit -qm "seed"

  printf '%s\n' '{"results":[],"errors":[],"paths":{"scanned":["changed.ts"]}}' > "$TEST_ROOT/semgrep.json"
  printf '%s\n' '{"results":[]}' > "$TEST_ROOT/osv-scanner.json"
  printf '%s\n' '[]' > "$TEST_ROOT/gitleaks.json"
  printf '%s\n' '[]' > "$TEST_ROOT/shellcheck.json"
  cat > "$BIN/scanner" <<'SH'
#!/usr/bin/env bash
engine="$(basename "$0")"
# The baseline OSV helper checks osv-scanner's major version first.
[ "$engine:${1:-}" != osv-scanner:--version ] || { echo "osv-scanner version: 2.6.0"; exit 0; }
case "$engine" in
  semgrep)
    mode="$SEMGREP_MODE"
    fixture="$SCANNER_FIXTURES/semgrep.json"
    if [ "${PWD##*/}" = base-tree ]; then
      printf '%s\n' "$@" > "$SCANNER_FIXTURES/semgrep.base.args"
      mode="${SEMGREP_BASE_MODE:-$SEMGREP_MODE}"
      [ ! -f "$SCANNER_FIXTURES/semgrep.base.json" ] || fixture="$SCANNER_FIXTURES/semgrep.base.json"
    fi
    case " $* " in *" --timeout-threshold 1 "*)
      printf '%s\n' "$@" > "$SCANNER_FIXTURES/semgrep.rescan.args"
      echo once >> "$SCANNER_FIXTURES/semgrep.rescan.count"
      [ ! -f "$SCANNER_FIXTURES/semgrep.rescan.json" ] || fixture="$SCANNER_FIXTURES/semgrep.rescan.json" ;;
    esac ;;
  gitleaks) mode="$GITLEAKS_MODE"; fixture="$SCANNER_FIXTURES/$engine.json" ;;
  osv-scanner) mode="$OSV_MODE"; fixture="$SCANNER_FIXTURES/$engine.json" ;;
  shellcheck) mode="$SHELLCHECK_MODE"; fixture="$SCANNER_FIXTURES/$engine.json" ;;
esac
case "$mode" in
  crash) exit 2 ;;
  crash127) exit 127 ;;
  no-sources) exit 128 ;;
  missing) exit 0 ;;
esac
if [ "$engine" = osv-scanner ]; then
  root="${!#}"
  no_ignore=0
  for arg in "$@"; do [ "$arg" != --no-ignore ] || no_ignore=1; done
  if [ "$mode" = needs-config ]; then
    config=""; previous=""
    for arg in "$@"; do
      [ "$previous" != --config ] || config="$arg"
      previous="$arg"
    done
    [ "$config" = "$SCANNER_FIXTURES/empty.config" ] && [ "$no_ignore" -eq 1 ] || exit 2
  fi
  if [ "$mode" = unrelated ]; then
    printf 'Scanned %s/other/package-lock.json file and found 1 packages\n' "$root" >&2
  elif [ "$mode" = first-only ]; then
    printf 'Scanned %s/package-lock.json file and found 1 packages\n' "$root" >&2
  elif [ "$mode" = relative ]; then
    printf 'Scanned package-lock.json file and found 1 packages\n' >&2
  elif [ "$mode" != omitted ] && { [ "$mode" != needs-no-ignore ] || [ "$no_ignore" -eq 1 ]; }; then
    git -C "$root" ls-files -z --recurse-submodules | python3 -c '
import os, sys
root = sys.argv[1]
locks = {"package-lock.json", "npm-shrinkwrap.json", "pnpm-lock.yaml", "yarn.lock", "bun.lock", "bun.lockb", "Cargo.lock", "go.mod", "poetry.lock", "uv.lock", "Pipfile.lock", "Gemfile.lock"}
for path in sys.stdin.buffer.read().split(b"\0"):
    name = os.path.basename(os.fsdecode(path))
    if name in locks or (name.startswith("requirements") and name.endswith(".txt")):
        print("Scanned " + os.path.join(root, os.fsdecode(path)) + " file and found 1 packages", file=sys.stderr)
' "$root"
  fi
  if [ "$mode" = local-findings ]; then
    printf 'Scanned %s/.claude/worktrees/other/package-lock.json file and found 1 packages\n' "$root" >&2
  fi
fi
report=""
if [ "$engine" = gitleaks ]; then
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --report-path) report="$2"; shift 2 ;;
      *) shift ;;
    esac
  done
  exec > "$report"
fi
if [ "$mode" = malformed ]; then
  printf '%s\n' '{not-json'
else
  cat "$fixture"
fi
case "$mode" in findings|local-findings) exit 1 ;; esac
[ "$mode" != valid-error ] || exit 2
exit 0
SH
  chmod +x "$BIN/scanner"
  for engine in semgrep gitleaks osv-scanner shellcheck; do
    ln -s scanner "$BIN/$engine"
  done
  SCRIPT_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
}

teardown() {
  rm -rf "$TEST_ROOT"
}

commit_change() {
  case "${1:-ts}" in
    ts) printf '%s\n' 'export const changed = true;' > "$PROJECT/changed.ts" ;;
    deps) printf '%s\n' '{"dependencies":{}}' > "$PROJECT/package.json"
          printf '%s\n' '{"lockfileVersion":3,"packages":{}}' > "$PROJECT/package-lock.json" ;;
    shell) printf '#!/usr/bin/env bash\ntrue\n' > "$PROJECT/changed.sh" ;;
    docs) printf '# changed\n' > "$PROJECT/README.md" ;;
  esac
  git -C "$PROJECT" add -A
  git -C "$PROJECT" commit -qm "change ${1:-ts}"
}

run_diff() {
  run env PATH="$BIN" SECURITY_GATE_STACK_PROFILE=web-next \
    SECURITY_GATE_PROJECT_NAME=project "$@" \
    bash "$SCRIPT_ROOT/scripts/run-diff.sh" "$PROJECT" --range=HEAD~1..HEAD --no-llm
}

assert_blocked() {
  [ "$status" -eq 1 ] || { echo "rc=$status; $output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }
  [[ "$output" == *"$1 did not complete:"* ]] || { echo "$output"; false; }
  [[ "$output" == *"$2:"*"❌ fail"* ]] || { echo "$output"; false; }
}

assert_mergeable() {
  [ "$status" -eq 0 ] || { echo "rc=$status; $output"; false; }
  [[ "$output" == *"Overall: MERGEABLE"* ]] || { echo "$output"; false; }
  [[ "$output" != *"did not complete:"* ]] || { echo "$output"; false; }
}

@test "semgrep absent with TypeScript in range blocks SAST" {
  rm "$BIN/semgrep"
  commit_change
  run_diff
  assert_blocked semgrep SAST
}

@test "semgrep exit 2 with no output blocks SAST" {
  commit_change
  run_diff SEMGREP_MODE=crash
  assert_blocked semgrep SAST
}

@test "semgrep malformed JSON blocks SAST" {
  commit_change
  run_diff SEMGREP_MODE=malformed
  assert_blocked semgrep SAST
}

@test "semgrep non-empty errors makes an otherwise valid scan partial" {
  printf '%s\n' '{"results":[],"errors":[{"message":"partial scan","type":"PartialParsing"}],"paths":{"scanned":["changed.ts"]}}' > "$TEST_ROOT/semgrep.json"
  commit_change
  run_diff
  assert_blocked semgrep SAST
  [[ "$output" == *"semgrep did not complete:"*"PartialParsing"* ]] || false
}

stub_semgrep_error() {
  python3 - "$1" "$2" "$TEST_ROOT/semgrep.json" <<'PY'
import json, sys
path, kind, out = sys.argv[1:]
if kind == 'PartialParsing':
    kind = ['PartialParsing', []]
with open(out, 'w') as fh:
    json.dump({'results': [], 'errors': [{'type': kind, 'path': path}],
               'paths': {'scanned': [path]}}, fh)
PY
}

@test "semgrep reports PartialParsing skipped on scanned bundles but keeps findings" {
  local path
  for path in vendor/widget.min.js vendor/widget.min.mjs vendor/widget.min.cjs \
              vendor/widget.umd.js vendor/widget.bundle.js dist/assets/widget.js nested/build/widget.cjs; do
    mkdir -p "$PROJECT/$(dirname "$path")"
    printf 'var widget = 1;\n' > "$PROJECT/$path"
  done
  commit_change
  python3 - "$PROJECT" "$TEST_ROOT/semgrep.json" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
paths = sorted(str(path) for path in root.rglob('*') if path.suffix in {'.js', '.mjs', '.cjs'})
errors = [{'path': path, 'type': ['PartialParsing', [{'path': path}]]} for path in paths]
# Distinct targets, even when Semgrep reports more than one diagnostic per file.
errors.append({'path': './dist/assets/widget.js', 'type': 'PartialParsing'})
clean = {'paths': {'scanned': paths + ['changed.ts']}, 'errors': errors, 'results': []}
with open(sys.argv[2], 'w') as fh:
    json.dump(clean, fh)
clean['results'].append({'path': paths[0], 'check_id': 'bundle-finding', 'start': {'line': 1},
                         'extra': {'severity': 'ERROR', 'message': 'fixture finding'}})
with open(sys.argv[2] + '.findings', 'w') as fh:
    json.dump(clean, fh)
PY
  run_diff
  assert_mergeable
  [[ "$output" == *"semgrep: PartialParsing skipped (minified/generated bundle): 7 target(s)"* ]] || false
  [[ "$output" == *"semgrep: ran=1 exit=0 parsed=1 scanned=8"* ]] || false
  [[ "$output" == *"gitleaks: ran=1 exit=0 parsed=1"* ]] || false

  run_diff SEMGREP_MODE=valid-error
  assert_blocked semgrep SAST
  [[ "$output" == *"semgrep did not complete: scanner exit 2"* ]] || false

  mv "$TEST_ROOT/semgrep.json.findings" "$TEST_ROOT/semgrep.json"
  run_diff
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* && "$output" == *"semgrep/bundle-finding"* ]] || false
  [[ "$output" != *"did not complete:"* ]] || false
}

@test "semgrep bundle exception does not hide other diagnostics or a missing source receipt" {
  printf 'var widget = 1;\n' > "$PROJECT/widget.min.js"
  commit_change
  printf '%s\n' '{"results":[],"errors":[{"path":"widget.min.js","type":["PartialParsing",[]]},{"path":"widget.min.js","type":"Timeout"},{"path":"widget.min.js","type":"UnexpectedError"}],"paths":{"scanned":["widget.min.js"]}}' > "$TEST_ROOT/semgrep.json"
  run_diff
  assert_blocked semgrep SAST
  [[ "$output" == *"PartialParsing skipped (minified/generated bundle): 1 target(s)"* ]] || false
  [[ "$output" == *"JSON errors non-empty (Timeout, UnexpectedError)"* ]] || false
  [[ "$output" == *'target not scanned: "changed.ts"'* ]] || false
}

@test "semgrep requires an exact PartialParsing tag and a scanned bundle target" {
  commit_path widget.min.js
  local report
  for report in \
    '{"results":[],"errors":[{"path":"widget.min.js","type":["PartialParsing",null]}],"paths":{"scanned":["widget.min.js"]}}' \
    '{"results":[],"errors":[{"path":"widget.min.js","type":["PartialParsing",[{"path":"changed.ts"}]]}],"paths":{"scanned":["widget.min.js"]}}' \
    '{"results":[],"errors":[{"path":"widget.min.js","type":"PartialParsing"}],"paths":{"scanned":[]}}' \
    '{"results":[],"errors":[{"path":"unrelated.min.js","type":"PartialParsing"}],"paths":{"scanned":["widget.min.js","unrelated.min.js"]}}'; do
    printf '%s\n' "$report" > "$TEST_ROOT/semgrep.json"
    run_diff
    assert_blocked semgrep SAST
    [[ "$output" == *"JSON errors non-empty (PartialParsing)"* ]] || false
    [[ "$output" != *"skipped (minified/generated bundle)"* ]] || false
  done
}

@test "semgrep does not exempt source paths resembling generated bundles" {
  local path
  for path in distributor/widget.js build-tools/widget.js widget.min.js.ts dist/source.ts; do
    commit_path "$path"
    stub_semgrep_error "$path" PartialParsing
    run_diff
    assert_blocked semgrep SAST
    [[ "$output" == *"JSON errors non-empty (PartialParsing)"* ]] || false
    [[ "$output" != *"skipped (minified/generated bundle)"* ]] || false
  done
}

@test "semgrep shell parse errors defer to ShellCheck with a visible count" {
  commit_change shell
  for kind in 'Syntax error' PartialParsing 'Lexical error'; do
    stub_semgrep_error changed.sh "$kind"
    run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
    assert_mergeable
    [[ "$output" == *"semgrep: 1 shell parse errors not counted (shellcheck is the shell SAST)"* ]] || false
    [[ "$output" == *"shellcheck: ran=1 exit=0 parsed=1 scanned=1"* ]] || false
  done
}

@test "semgrep shell parse errors block when ShellCheck is disabled" {
  commit_change shell
  stub_semgrep_error changed.sh 'Syntax error'
  # Both an explicit opt-out and a profile whose default is off are covered.
  local mode failures=0
  for mode in explicit default; do
    if [ "$mode" = explicit ]; then
      run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling SECURITY_GATE_SHELLCHECK=0
    else
      run_diff SECURITY_GATE_STACK_PROFILE=web-next
    fi
    [ "$status" -eq 1 ] && [[ "$output" == *"Overall: BLOCKED"* ]] \
      && [[ "$output" == *"SAST:"*"❌ fail"* ]] \
      && [[ "$output" == *"JSON errors non-empty (Syntax error)"* ]] \
      && [[ "$output" != *"shell parse errors not counted"* ]] \
      || { echo "$mode: rc=$status; $output"; failures=1; }
  done
  [ "$failures" -eq 0 ]
}

@test "semgrep .bash and extensionless shell parse errors use exact shell scope" {
  for path in changed.bash pre-push; do
    printf '#!/usr/bin/env -S bash\ntrue\n' > "$PROJECT/$path"
    git -C "$PROJECT" add -A
    git -C "$PROJECT" commit -qm "shell target"
    stub_semgrep_error "$PROJECT/$path" PartialParsing
    run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
    assert_mergeable
    [[ "$output" == *"semgrep: 1 shell parse errors not counted"* ]] || false
  done
}

@test "semgrep Python parse errors remain partial and BLOCKED" {
  commit_path changed.py
  for kind in 'Syntax error' PartialParsing 'Lexical error'; do
    stub_semgrep_error changed.py "$kind"
    run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
    assert_blocked semgrep SAST
    [[ "$output" == *"JSON errors non-empty"* ]] || false
    [[ "$output" != *"shell parse errors not counted"* ]] || false
  done
}

@test "semgrep shell non-parse errors remain partial and BLOCKED" {
  commit_change shell
  for kind in Timeout 'Rule parse error' unknown; do
    stub_semgrep_error changed.sh "$kind"
    run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
    assert_blocked semgrep SAST
    [[ "$output" == *"JSON errors non-empty"* ]] || false
    [[ "$output" != *"shell parse errors not counted"* ]] || false
  done
}

@test "semgrep shell parse exemption preserves non-shell errors in a mixed scan" {
  commit_change shell
  commit_path changed.py
  printf '%s\n' '{"results":[],"errors":[{"type":"Syntax error","path":"changed.sh"},{"type":"Syntax error","path":"changed.py"}],"paths":{"scanned":["changed.sh","changed.py"]}}' > "$TEST_ROOT/semgrep.json"
  run env PATH="$BIN" SECURITY_GATE_STACK_PROFILE=shell-tooling \
    SECURITY_GATE_PROJECT_NAME=project bash "$SCRIPT_ROOT/scripts/run-diff.sh" \
    "$PROJECT" --range=HEAD~2..HEAD --no-llm
  assert_blocked semgrep SAST
  [[ "$output" == *"semgrep: 1 shell parse errors not counted"* ]] || false
  [[ "$output" == *"JSON errors non-empty (Syntax error)"* ]] || false
}

@test "semgrep shell parse exemption does not excuse missing covered targets" {
  commit_change shell
  commit_path changed.py
  stub_semgrep_error changed.sh 'Syntax error'
  run env PATH="$BIN" SECURITY_GATE_STACK_PROFILE=shell-tooling \
    SECURITY_GATE_PROJECT_NAME=project bash "$SCRIPT_ROOT/scripts/run-diff.sh" \
    "$PROJECT" --range=HEAD~2..HEAD --no-llm
  assert_blocked semgrep SAST
  [[ "$output" == *"semgrep: 1 shell parse errors not counted"* ]] || false
  [[ "$output" == *"target not scanned"*"changed.py"* ]] || false
}

@test "semgrep excluded shell parse errors receive no ShellCheck exemption" {
  commit_change shell
  stub_semgrep_error changed.sh 'Syntax error'
  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling SECURITY_GATE_SHELLCHECK_EXCLUDE_GLOBS='*.sh'
  assert_blocked semgrep SAST
  [[ "$output" != *"shell parse errors not counted"* ]] || false
}

@test "a shell shebang on a file with another extension earns no parse exemption" {
  # Inversion (security review): a shebang alone classified evil.cgi as shell,
  # so a crafted file's parse errors were exempt and the scan passed complete.
  for path in evil.cgi evil.ts; do
    printf '#!/bin/sh\nexport const x = 1;\n' > "$PROJECT/$path"
    git -C "$PROJECT" add -A
    git -C "$PROJECT" commit -qm "shebang $path"
    stub_semgrep_error "$path" PartialParsing
    run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
    assert_blocked semgrep SAST
    [[ "$output" != *"shell parse errors not counted"* ]] || { echo "$path: $output"; false; }
  done
}

@test "a dotted or dotfile name with a shell shebang earns no parse exemption" {
  # Inversion (security review): the exemption scope and the baseline
  # classifier disagreed on names like .foo and ..ts; any '.' in the basename
  # now means not shell, unless it ends in .sh or .bash.
  for path in .x.ts ..ts a.b .foo; do
    printf '#!/bin/sh\ntrue\n' > "$PROJECT/$path"
    git -C "$PROJECT" add -A
    git -C "$PROJECT" commit -qm "shebang $path"
    stub_semgrep_error "$path" PartialParsing
    run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
    assert_blocked semgrep SAST
    [[ "$output" == *"JSON errors non-empty (PartialParsing)"* ]] || { echo "$path: $output"; false; }
    [[ "$output" != *"shell parse errors not counted"* ]] || { echo "$path: $output"; false; }
  done
}

@test "semgrep zsh parse errors receive no ShellCheck exemption" {
  commit_path changed.zsh
  stub_semgrep_error changed.zsh 'Lexical error'
  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  assert_blocked semgrep SAST
  [[ "$output" != *"shell parse errors not counted"* ]] || false
}

@test "semgrep parse errors without a path remain fatal" {
  commit_change shell
  printf '%s\n' '{"results":[],"errors":[{"type":"Syntax error"}],"paths":{"scanned":["changed.sh"]}}' > "$TEST_ROOT/semgrep.json"
  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  assert_blocked semgrep SAST
  [[ "$output" != *"shell parse errors not counted"* ]] || false
}

@test "semgrep missing JSON at exit 0 blocks SAST" {
  commit_change
  run_diff SEMGREP_MODE=missing
  assert_blocked semgrep SAST
}

@test "semgrep wrong JSON shape blocks SAST" {
  printf '%s\n' '{}' > "$TEST_ROOT/semgrep.json"
  commit_change
  run_diff
  assert_blocked semgrep SAST
}

@test "semgrep findings at exit 0 retain the existing medium verdict" {
  printf '%s\n' '{"results":[{"check_id":"fixture","path":"changed.ts","start":{"line":1},"extra":{"severity":"WARNING","message":"fixture warning"}}],"errors":[],"paths":{"scanned":["changed.ts"]}}' > "$TEST_ROOT/semgrep.json"
  commit_change
  run_diff
  [ "$status" -eq 2 ] || { echo "$output"; false; }
  [[ "$output" == *"Overall: NEEDS CHANGES"* ]] || false
  [[ "$output" == *"semgrep/fixture"* ]] || false
  [[ "$output" != *"did not complete:"* ]] || false
}

# lib/semgrep.sh documents findings as exit 0 without --error. This invocation
# does not use --error, so exit 1 is not a findings-success code here.
@test "semgrep unexpected exit 1 is not confused with another tool's findings code" {
  commit_change
  run_diff SEMGREP_MODE=findings
  assert_blocked semgrep SAST
}

@test "gitleaks absent blocks Secrets" {
  rm "$BIN/gitleaks"
  commit_change
  run_diff
  assert_blocked gitleaks Secrets
}

@test "gitleaks exit 2 with no report blocks Secrets" {
  commit_change
  run_diff GITLEAKS_MODE=crash
  assert_blocked gitleaks Secrets
}

@test "gitleaks exit 2 with a valid report blocks Secrets on the overlapped path" {
  commit_change
  run_diff GITLEAKS_MODE=valid-error
  assert_blocked gitleaks Secrets
  [[ "$output" == *"gitleaks did not complete: scanner exit 2"* ]] || { echo "$output"; false; }
}

@test "gitleaks malformed report blocks Secrets" {
  commit_change
  run_diff GITLEAKS_MODE=malformed
  assert_blocked gitleaks Secrets
}

@test "gitleaks missing report at exit 0 blocks Secrets" {
  commit_change
  run_diff GITLEAKS_MODE=missing
  assert_blocked gitleaks Secrets
}

@test "gitleaks non-list report blocks Secrets" {
  printf '%s\n' '{"results":[]}' > "$TEST_ROOT/gitleaks.json"
  commit_change
  run_diff
  assert_blocked gitleaks Secrets
}

@test "osv-scanner absent with a changed manifest blocks Deps" {
  rm "$BIN/osv-scanner"
  commit_change deps
  run_diff
  assert_blocked osv-scanner Deps
}

@test "osv-scanner exit 127 blocks Deps" {
  commit_change deps
  run_diff OSV_MODE=crash127
  assert_blocked osv-scanner Deps
}

@test "osv-scanner exit 2 blocks Deps" {
  commit_change deps
  run_diff OSV_MODE=crash
  assert_blocked osv-scanner Deps
}

@test "osv-scanner malformed JSON blocks Deps" {
  commit_change deps
  run_diff OSV_MODE=malformed
  assert_blocked osv-scanner Deps
}

@test "osv-scanner missing JSON at exit 0 blocks Deps" {
  commit_change deps
  run_diff OSV_MODE=missing
  assert_blocked osv-scanner Deps
}

@test "osv-scanner wrong JSON shape blocks Deps" {
  printf '%s\n' '{}' > "$TEST_ROOT/osv-scanner.json"
  commit_change deps
  run_diff
  assert_blocked osv-scanner Deps
}

@test "enabled ShellCheck absent blocks SAST" {
  rm "$BIN/shellcheck"
  commit_change shell
  run_diff SECURITY_GATE_SHELLCHECK=1
  assert_blocked shellcheck SAST
}

@test "ShellCheck exit 2 in the shell-tooling profile blocks SAST" {
  commit_change shell
  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling SHELLCHECK_MODE=crash
  assert_blocked shellcheck SAST
}

@test "enabled ShellCheck malformed JSON blocks SAST" {
  commit_change shell
  run_diff SECURITY_GATE_SHELLCHECK=1 SHELLCHECK_MODE=malformed
  assert_blocked shellcheck SAST
}

@test "enabled ShellCheck missing JSON at exit 0 blocks SAST" {
  commit_change shell
  run_diff SECURITY_GATE_SHELLCHECK=1 SHELLCHECK_MODE=missing
  assert_blocked shellcheck SAST
}

@test "CONTROL all required engines with valid empty JSON are MERGEABLE" {
  printf '#!/usr/bin/env bash\ntrue\n' > "$PROJECT/changed.sh"
  printf '%s\n' '{"dependencies":{}}' > "$PROJECT/package.json"
  printf '%s\n' '{"lockfileVersion":3,"packages":{}}' > "$PROJECT/package-lock.json"
  commit_change
  run_diff SECURITY_GATE_SHELLCHECK=1
  assert_mergeable
  [[ "$output" == *"semgrep: ran=1 exit=0 parsed=1 scanned=1"* ]] || false
  [[ "$output" == *"shellcheck: ran=1 exit=0 parsed=1 scanned=1"* ]] || false
  [[ "$output" == *"osv-scanner: ran=1 exit=0 parsed=1 scanned=1"* ]] || false
  [[ "$output" == *"gitleaks: ran=1 exit=0 parsed=1 scanned=range:HEAD~1..HEAD"* ]] || false
}

@test "CONTROL gitleaks exit 1 with a valid leak report retains findings verdict" {
  printf '%s\n' '[{"RuleID":"fixture-leak","Description":"fixture leak","File":"changed.ts","StartLine":1,"Commit":"abc12345"}]' > "$TEST_ROOT/gitleaks.json"
  commit_change
  run_diff GITLEAKS_MODE=findings
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || false
  [[ "$output" == *"gitleaks/fixture-leak"* ]] || false
  [[ "$output" != *"did not complete:"* ]] || false
}

@test "CONTROL no dependency changes do not require osv-scanner" {
  rm "$BIN/osv-scanner"
  commit_change
  run_diff
  assert_mergeable
}

@test "CONTROL disabled ShellCheck remains optional for shell files" {
  rm "$BIN/shellcheck"
  commit_change shell
  run_diff SECURITY_GATE_SHELLCHECK=0
  assert_mergeable
}

@test "CONTROL excluded shell paths do not require ShellCheck" {
  rm "$BIN/shellcheck"
  commit_change shell
  run_diff SECURITY_GATE_SHELLCHECK=1 SECURITY_GATE_SHELLCHECK_EXCLUDE_GLOBS='*.sh'
  assert_mergeable
}

@test "CONTROL documentation-only changes do not require semgrep" {
  rm "$BIN/semgrep"
  commit_change docs
  run_diff
  assert_mergeable
}

@test "valid JSON does not excuse any engine's failure exit" {
  printf '#!/usr/bin/env bash\ntrue\n' > "$PROJECT/changed.sh"
  printf '%s\n' '{"dependencies":{}}' > "$PROJECT/package.json"
  printf '%s\n' '{"lockfileVersion":3,"packages":{}}' > "$PROJECT/package-lock.json"
  commit_change
  for engine in semgrep shellcheck osv-scanner gitleaks; do
    case "$engine" in
      semgrep) mode=SEMGREP_MODE; row=SAST ;;
      shellcheck) mode=SHELLCHECK_MODE; row=SAST ;;
      osv-scanner) mode=OSV_MODE; row=Deps ;;
      gitleaks) mode=GITLEAKS_MODE; row=Secrets ;;
    esac
    run_diff SECURITY_GATE_SHELLCHECK=1 "$mode=valid-error"
    assert_blocked "$engine" "$row"
  done
}

@test "gitleaks remains required for commits with no net file changes" {
  rm "$BIN/gitleaks"
  git -C "$PROJECT" commit --allow-empty -qm "empty change"
  run_diff
  assert_blocked gitleaks Secrets
}

@test "CONTROL an empty commit range requires no scanners" {
  rm "$BIN/semgrep" "$BIN/gitleaks" "$BIN/osv-scanner" "$BIN/shellcheck"
  run env PATH="$BIN" SECURITY_GATE_PROJECT_NAME=project \
    bash "$SCRIPT_ROOT/scripts/run-diff.sh" "$PROJECT" --range=HEAD..HEAD --no-llm
  assert_mergeable
}

# Round 2: coverage receipts, literal paths, and type changes.
commit_path() {
  mkdir -p "$PROJECT/$(dirname "$1")"
  printf '%s\n' 'fixture change' > "$PROJECT/$1"
  git -C "$PROJECT" add -f -- "$1"
  git -C "$PROJECT" commit -qm "change path"
}

stub_semgrep_finding() {
  python3 - "$1" "$TEST_ROOT/semgrep.json" <<'PY'
import json, sys
path, out = sys.argv[1:]
with open(out, "w") as fh:
    json.dump({"results": [{"check_id": "literal-path", "path": path, "start": {"line": 1},
                           "extra": {"severity": "ERROR", "message": "fixture high"}}],
               "errors": [], "paths": {"scanned": [path]}}, fh)
PY
}

@test "semgrep missing paths.scanned is malformed rather than unknown coverage" {
  printf '%s\n' '{"results":[],"errors":[]}' > "$TEST_ROOT/semgrep.json"
  commit_change
  run_diff
  assert_blocked semgrep SAST
  [[ "$output" == *"semgrep: ran=1 exit=0 parsed=0"* ]] || false
}

@test "semgrep empty paths.scanned is partial for a covered TypeScript target" {
  printf '%s\n' '{"results":[],"errors":[],"paths":{"scanned":[]}}' > "$TEST_ROOT/semgrep.json"
  commit_change
  run_diff
  assert_blocked semgrep SAST
  [[ "$output" == *"semgrep did not complete:"*"target not scanned"*"changed.ts"* ]] || false
}

@test "semgrep must cover each target, not merely return a nonzero scanned count" {
  commit_path other.ts
  commit_change
  printf '%s\n' '{"results":[],"errors":[],"paths":{"scanned":["other.ts"]}}' > "$TEST_ROOT/semgrep.json"
  run_diff
  assert_blocked semgrep SAST
  [[ "$output" == *"target not scanned"*"changed.ts"* ]] || false
}

assert_missing_covered_target() {
  printf '%s\n' '{"results":[],"errors":[],"paths":{"scanned":[]}}' > "$TEST_ROOT/semgrep.json"
  commit_change
  run_diff SECURITY_GATE_STACK_PROFILE="$1"
  assert_blocked semgrep SAST
  [[ "$output" == *"target not scanned"*"changed.ts"* ]] || false
}

@test "web-next blocks a covered scoped language missing from paths.scanned" {
  assert_missing_covered_target web-next
}

@test "web-static blocks a covered scoped language missing from paths.scanned" {
  assert_missing_covered_target web-static
}

@test "shell-tooling blocks a covered scoped language missing from paths.scanned" {
  assert_missing_covered_target shell-tooling
}

@test "default blocks a covered scoped language missing from paths.scanned" {
  assert_missing_covered_target default
}

@test "CONTROL web profiles do not demand coverage for Python or shell targets" {
  printf '%s\n' '{"results":[],"errors":[],"paths":{"scanned":[]}}' > "$TEST_ROOT/semgrep.json"
  for path in changed.py changed.sh; do
    commit_path "$path"
    for profile in web-next web-static; do
      run_diff SECURITY_GATE_STACK_PROFILE="$profile"
      assert_mergeable
    done
  done
}

@test "default and shell-tooling profiles require coverage for Python targets" {
  printf '%s\n' '{"results":[],"errors":[],"paths":{"scanned":[]}}' > "$TEST_ROOT/semgrep.json"
  commit_path changed.py
  for profile in default shell-tooling; do
    run_diff SECURITY_GATE_STACK_PROFILE="$profile"
    assert_blocked semgrep SAST
  done
}

@test "CONTROL semgrep absolute telemetry paths match the scoped target" {
  python3 - "$PROJECT/changed.ts" "$TEST_ROOT/semgrep.json" <<'PY'
import json, sys
with open(sys.argv[2], "w") as fh:
    json.dump({"results": [], "errors": [], "paths": {"scanned": [sys.argv[1]]}}, fh)
PY
  commit_change
  run_diff
  assert_mergeable
}

@test "OSV must report the changed lockfile even if another source was scanned" {
  commit_path package-lock.json
  run_diff OSV_MODE=unrelated
  assert_blocked osv-scanner Deps
  [[ "$output" == *"changed manifest not scanned: package-lock.json"* ]] || false
}

@test "OSV must report every changed lockfile" {
  printf '%s\n' 'fixture' > "$PROJECT/uv.lock"
  git -C "$PROJECT" add uv.lock
  commit_path package-lock.json
  run_diff OSV_MODE=first-only
  assert_blocked osv-scanner Deps
  [[ "$output" == *"changed manifest not scanned: uv.lock"* ]] || false
}

@test "OSV uses --no-ignore for a tracked manifest in a gitignored directory" {
  printf 'vendor/\n' > "$PROJECT/.gitignore"
  git -C "$PROJECT" add .gitignore
  git -C "$PROJECT" commit -qm "ignore vendor"
  commit_path vendor/requirements.txt
  run_diff OSV_MODE=needs-no-ignore
  assert_mergeable
  [[ "$output" == *"osv-scanner: ran=1 exit=0 parsed=1 scanned=1"* ]] || false
}

@test "OSV cannot treat a manifests-only change as covered by an unrelated lockfile" {
  for manifest in js/package.json rust/Cargo.toml python/pyproject.toml; do
    commit_path "$manifest"
    run_diff OSV_MODE=unrelated
    assert_blocked osv-scanner Deps
    [[ "$output" == *"no lockfile osv-scanner can read"*"$manifest"* ]] || false
  done
}

@test "CONTROL each project manifest accepts a scanned sibling lockfile" {
  for pair in js/package.json:package-lock.json rust/Cargo.toml:Cargo.lock python/pyproject.toml:uv.lock; do
    manifest="${pair%:*}"; lock="${pair#*:}"
    mkdir -p "$PROJECT/$(dirname "$manifest")"
    printf '%s\n' 'fixture' > "$PROJECT/$(dirname "$manifest")/$lock"
    git -C "$PROJECT" add -A
    git -C "$PROJECT" commit -qm "seed sibling lock"
    commit_path "$manifest"
    run_diff
    assert_mergeable
  done
}

@test "OSV exit 128 explains that there is no readable lockfile" {
  commit_path package.json
  run_diff OSV_MODE=no-sources
  assert_blocked osv-scanner Deps
  [[ "$output" == *"osv-scanner did not complete: no lockfile osv-scanner can read"* ]] || false
}

@test "a non-ASCII TypeScript filename reaches the detector" {
  stub_semgrep_finding évil.ts
  commit_path évil.ts
  run_diff
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"semgrep/literal-path"*"évil.ts"* ]] || false
  [[ "$output" != *"did not complete:"* ]] || false
}

@test "a non-ASCII dependency directory requires an OSV scan" {
  commit_path é/package-lock.json
  run_diff OSV_MODE=crash127
  assert_blocked osv-scanner Deps
}

@test "CONTROL non-ASCII dependency paths match the OSV coverage receipt" {
  commit_path é/package-lock.json
  run_diff
  assert_mergeable
  [[ "$output" == *"osv-scanner: ran=1 exit=0 parsed=1 scanned=1"* ]] || false
}

@test "a symlink to regular TypeScript file type change reaches the detector" {
  ln -s missing "$PROJECT/app.ts"
  git -C "$PROJECT" add app.ts
  git -C "$PROJECT" commit -qm "seed symlink"
  rm "$PROJECT/app.ts"
  stub_semgrep_finding app.ts
  commit_path app.ts
  run_diff
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"semgrep/literal-path"*"app.ts"* ]] || false
  [[ "$output" != *"did not complete:"* ]] || false
}

@test "literal quotes, tabs and newlines in source paths reach the detector" {
  for path in 'quote".ts' $'tab\t.ts' $'line\n.ts'; do
    stub_semgrep_finding "$path"
    commit_path "$path"
    run_diff
    [ "$status" -eq 1 ] || { echo "$output"; false; }
    [[ "$output" == *"semgrep/literal-path"* ]] || false
    [[ "$output" != *"did not complete:"* ]] || false
  done
}

# Round 3: Git-visible dependencies, workspace locks and ambiguous names.
stub_osv_findings() {
  python3 - "$TEST_ROOT/osv-scanner.json" "$@" <<'PY'
import json, sys
results = []
for i, path in enumerate(sys.argv[2:], 1):
    results.append({"source": {"path": path}, "packages": [{
        "package": {"name": "fixture", "version": "1.0", "ecosystem": "npm"},
        "vulnerabilities": [{"id": f"fixture-vuln-{i}", "summary": "fixture high",
                             "database_specific": {"severity": "HIGH"}}], "groups": []}]})
with open(sys.argv[1], "w") as fh: json.dump({"results": results}, fh)
PY
}

seed_untracked_worktree_lock() {
  printf '.claude/worktrees/\n' > "$PROJECT/.gitignore"
  git -C "$PROJECT" add .gitignore
  git -C "$PROJECT" commit -qm "ignore local worktrees"
  mkdir -p "$PROJECT/.claude/worktrees/other"
  printf '%s\n' 'local fixture' > "$PROJECT/.claude/worktrees/other/package-lock.json"
}

@test "OSV ignores untracked ignored worktree findings and coverage receipts" {
  seed_untracked_worktree_lock
  commit_path package-lock.json
  stub_osv_findings "$PROJECT/.claude/worktrees/other/package-lock.json"
  run_diff OSV_MODE=local-findings
  assert_mergeable
  [[ "$output" == *"osv-scanner: ran=1 exit=1 parsed=1 scanned=1"* ]] || false
  [[ "$output" != *"fixture-vuln-1"* ]] || false
}

@test "OSV drops untracked findings without dropping tracked high findings" {
  seed_untracked_worktree_lock
  commit_path package-lock.json
  stub_osv_findings "$PROJECT/.claude/worktrees/other/package-lock.json" "$PROJECT/package-lock.json"
  run_diff OSV_MODE=local-findings
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || false
  [[ "$output" == *"osv/fixture-vuln-2"* ]] || false
  [[ "$output" != *"fixture-vuln-1"* ]] || false
  [[ "$output" != *"did not complete:"* ]] || false
}

@test "the two-argument OSV helper also drops untracked baseline findings" {
  seed_untracked_worktree_lock
  commit_path package-lock.json
  stub_osv_findings "$PROJECT/.claude/worktrees/other/package-lock.json"
  run env PATH="$BIN" OSV_MODE=local-findings \
    bash "$SCRIPT_ROOT/scripts/lib/osv.sh" "$PROJECT" "$TEST_ROOT/normalized.jsonl"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run python3 -c 'import sys; assert not open(sys.argv[1]).read().strip()' "$TEST_ROOT/normalized.jsonl"
  [ "$status" -eq 0 ]
}

@test "OSV cannot silently drop a finding whose source path is malformed" {
  commit_path package-lock.json
  stub_osv_findings ""
  run_diff OSV_MODE=local-findings
  assert_blocked osv-scanner Deps
  [[ "$output" == *"missing or malformed JSON"* ]] || false
}

@test "an untracked lockfile receipt cannot cover a changed tracked manifest" {
  printf '%s\n' 'untracked lock' > "$PROJECT/package-lock.json"
  commit_path package.json
  run_diff OSV_MODE=first-only
  assert_blocked osv-scanner Deps
  [[ "$output" == *"no lockfile osv-scanner can read: package.json"* ]] || false
}

seed_workspace_lock() {
  local ecosystem="$1" member="${2:-member}" rel="members/component"
  [ "$member" = member ] || rel="members/other"
  WORKSPACE_MANIFEST=package.json
  case "$ecosystem" in
    npm)
      WORKSPACE_LOCK=package-lock.json
      printf '{"lockfileVersion":3,"packages":{"":{"name":"root"},"%s":{"name":"component"}},"description":"members/component"}\n' "$rel" > "$PROJECT/$WORKSPACE_LOCK"
      ;;
    pnpm)
      WORKSPACE_LOCK=pnpm-lock.yaml
      printf 'lockfileVersion: "9.0"\nimporters:\n  .: {}\n  "%s": {}\npackages:\n  "members/component": {}\n' "$rel" > "$PROJECT/$WORKSPACE_LOCK"
      ;;
    bun)
      WORKSPACE_LOCK=bun.lock
      # Bun's text lock is JSONC: comments/trailing commas must not hide a key.
      printf '{\n  // workspace lock\n  "lockfileVersion": 1,\n  "workspaces": {"": {"name": "root"}, "%s": {"name": "component"},},\n  "packages": {"members/component": []},\n}\n' "$rel" > "$PROJECT/$WORKSPACE_LOCK"
      ;;
    yarn)
      WORKSPACE_LOCK=yarn.lock
      printf '__metadata:\n  version: 8\n  cacheKey: "component@workspace:members/component"\n\n"component@workspace:%s":\n  version: 0.0.0-use.local\n  resolution: "component@workspace:%s"\n' "$rel" "$rel" > "$PROJECT/$WORKSPACE_LOCK"
      ;;
    uv)
      WORKSPACE_MANIFEST=pyproject.toml; WORKSPACE_LOCK=uv.lock
      printf 'version = 1\n[[package]]\nname = "component"\nversion = "1.0.0"\nsource = { editable = "%s" }\n' "$rel" > "$PROJECT/$WORKSPACE_LOCK"
      ;;
    cargo)
      WORKSPACE_MANIFEST=Cargo.toml; WORKSPACE_LOCK=Cargo.lock
      local name=component
      [ "$member" = member ] || name=other
      printf '[workspace]\nmembers = ["%s"]\n' "$rel" > "$PROJECT/Cargo.toml"
      git -C "$PROJECT" add -- Cargo.toml
      printf 'version = 3\n[[package]]\nname = "%s"\nversion = "1.0.0"\n[[package]]\nname = "component"\nversion = "2.0.0"\nsource = "registry+https://example.invalid/index"\n' "$name" > "$PROJECT/$WORKSPACE_LOCK"
      ;;
    *) return 1 ;;
  esac
  git -C "$PROJECT" add -- "$WORKSPACE_LOCK"
  git -C "$PROJECT" commit -qm "seed $ecosystem workspace lock"
}

commit_workspace_manifest() {
  mkdir -p "$PROJECT/members/component"
  case "$WORKSPACE_MANIFEST" in
    package.json) printf '%s\n' '{"name":"component","dependencies":{"minimist":"0.0.8"}}' > "$PROJECT/members/component/$WORKSPACE_MANIFEST" ;;
    Cargo.toml) printf '[package]\nname = "component"\nversion = "1.0.0"\n' > "$PROJECT/members/component/$WORKSPACE_MANIFEST" ;;
    pyproject.toml) printf '[project]\nname = "component"\nversion = "1.0.0"\n' > "$PROJECT/members/component/$WORKSPACE_MANIFEST" ;;
  esac
  git -C "$PROJECT" add -- "members/component/$WORKSPACE_MANIFEST"
  git -C "$PROJECT" commit -qm "change workspace manifest"
}

@test "CONTROL workspace members accept a scanned tracked root ecosystem lock" {
  for ecosystem in npm cargo uv; do
    seed_workspace_lock "$ecosystem" member
    commit_workspace_manifest
    run_diff
    assert_mergeable
  done
}

@test "workspace members block when their tracked root lock is not scanned" {
  for pair in package.json:package-lock.json Cargo.toml:Cargo.lock pyproject.toml:uv.lock; do
    manifest="${pair%:*}"; lock="${pair#*:}"
    commit_path "$lock"
    commit_path "members/component/$manifest"
    run_diff OSV_MODE=omitted
    assert_blocked osv-scanner Deps
    [[ "$output" == *"no lockfile osv-scanner can read"*"members/component/$manifest"* ]] || false
  done
}

@test "a scanned root lock cannot excuse an unscanned nearer tracked lock" {
  commit_path package-lock.json
  commit_path members/package-lock.json
  commit_path members/package.json
  run_diff OSV_MODE=first-only
  assert_blocked osv-scanner Deps
  [[ "$output" == *"no lockfile osv-scanner can read: members/package.json"* ]] || false
}

@test "suffix-only source filenames still require Semgrep coverage" {
  printf '%s\n' '{"results":[],"errors":[],"paths":{"scanned":[]}}' > "$TEST_ROOT/semgrep.json"
  commit_path .ts
  run_diff
  assert_blocked semgrep SAST
  [[ "$output" == *"target not scanned"*".ts"* ]] || false
}

@test "CONTROL a suffix-only source filename with a valid receipt is mergeable" {
  printf '%s\n' '{"results":[],"errors":[],"paths":{"scanned":[".ts"]}}' > "$TEST_ROOT/semgrep.json"
  commit_path .ts
  run_diff
  assert_mergeable
}

@test "changed manifest paths with control characters or percent are blocked" {
  for path in 'bad%0Aname/package-lock.json' $'bad\tname/package-lock.json' \
    $'bad\nname/package-lock.json' $'bad\rname/package-lock.json' $'bad\177name/package-lock.json'; do
    commit_path "$path"
    run_diff
    assert_blocked osv-scanner Deps
    [[ "$output" == *"changed manifest path contains control character or %"* ]] || false
  done
}

@test "relative OSV receipts do not prove coverage of a tracked manifest" {
  commit_path package-lock.json
  run_diff OSV_MODE=relative
  assert_blocked osv-scanner Deps
  [[ "$output" == *"changed manifest not scanned: package-lock.json"* ]] || false
}

# Round 4: prove ancestor membership, retain submodule/directory sources,
# and separate optional helper inputs by name (including B0-3's config file).

assert_nonmember_blocked() {
  seed_workspace_lock "$1" nonmember
  commit_workspace_manifest
  run_diff
  assert_blocked osv-scanner Deps
  [[ "$output" == *"ancestor lockfile does not name member: members/component/$WORKSPACE_MANIFEST"* ]] || false
}

assert_member_covered() {
  seed_workspace_lock "$1" member
  commit_workspace_manifest
  run_diff
  assert_mergeable
}

@test "npm ancestor lock cannot cover a non-member package.json" {
  assert_nonmember_blocked npm
}

@test "pnpm ancestor lock cannot cover a non-member package.json" {
  assert_nonmember_blocked pnpm
}

@test "bun ancestor lock cannot cover a non-member package.json" {
  assert_nonmember_blocked bun
}

@test "yarn ancestor lock cannot cover a non-member package.json" {
  assert_nonmember_blocked yarn
}

@test "uv ancestor lock cannot cover a non-member pyproject.toml" {
  assert_nonmember_blocked uv
}

@test "Cargo ancestor lock cannot cover a registry-only package with a matching member glob" {
  seed_workspace_lock cargo member
  printf 'version = 3\n[[package]]\nname = "component"\nversion = "1.0.0"\nsource = "registry+https://example.invalid/index"\n' > "$PROJECT/Cargo.lock"
  git -C "$PROJECT" add Cargo.lock
  git -C "$PROJECT" commit -qm "registry-only lock"
  commit_workspace_manifest
  run_diff
  assert_blocked osv-scanner Deps
  [[ "$output" == *"ancestor lockfile does not name member: members/component/Cargo.toml"* ]] || false
}

@test "CONTROL npm packages entry proves ancestor workspace membership" {
  assert_member_covered npm
}

@test "CONTROL pnpm importers entry proves ancestor workspace membership" {
  assert_member_covered pnpm
}

@test "a pnpm 12 project document covers changed workspace manifests" {
  # Representative pnpm 12 multi-document lockfiles, each keeping the
  # bootstrap header and one project importer shape.
  for fixture in app-a:packages/modules/catalog-commerce \
    app-b:libs/typescript/shared-common app-c:apps/web.example app-d:packages/types; do
    cp "$SCRIPT_ROOT/tests/fixtures/pnpm12-${fixture%%:*}.yaml" "$PROJECT/pnpm-lock.yaml"
    git -C "$PROJECT" add pnpm-lock.yaml
    commit_path "${fixture#*:}/package.json"
    run_diff
    assert_mergeable
  done
}

@test "a pnpm 12 bootstrap importer does not cover a missing project member" {
  awk '/^---$/ && ++documents == 2 { print "  apps/bootstrap-only: {}"; print "" } { print }' \
    "$SCRIPT_ROOT/tests/fixtures/pnpm12-app-d.yaml" > "$PROJECT/pnpm-lock.yaml"
  git -C "$PROJECT" add pnpm-lock.yaml
  commit_path apps/bootstrap-only/package.json
  run_diff
  assert_blocked osv-scanner Deps
  [[ "$output" == *"ancestor lockfile does not name member: apps/bootstrap-only/package.json"* ]] || false
}

@test "two pnpm project documents cannot prove workspace membership" {
  sed 's/^    packageManagerDependencies:/    devDependencies:/' \
    "$SCRIPT_ROOT/tests/fixtures/pnpm12-app-d.yaml" > "$PROJECT/pnpm-lock.yaml"
  git -C "$PROJECT" add pnpm-lock.yaml
  commit_path packages/types/package.json
  run_diff
  assert_blocked osv-scanner Deps
  [[ "$output" == *"ancestor lockfile does not name member: packages/types/package.json"* ]] || false
}

@test "duplicate root keys in a pnpm 12 document cannot prove workspace membership" {
  cp "$SCRIPT_ROOT/tests/fixtures/pnpm12-app-d.yaml" "$PROJECT/pnpm-lock.yaml"
  printf '\nimporters: {}\n' >> "$PROJECT/pnpm-lock.yaml"
  git -C "$PROJECT" add pnpm-lock.yaml
  commit_path packages/types/package.json
  run_diff
  assert_blocked osv-scanner Deps
  [[ "$output" == *"ancestor lockfile does not name member: packages/types/package.json"* ]] || false
}

@test "CONTROL bun JSONC workspaces entry proves ancestor workspace membership" {
  assert_member_covered bun
}

@test "CONTROL yarn workspace descriptor proves ancestor workspace membership" {
  assert_member_covered yarn
}

@test "CONTROL uv editable source proves ancestor workspace membership" {
  assert_member_covered uv
}

@test "CONTROL Cargo source-less package name proves ancestor workspace membership" {
  assert_member_covered cargo
}

@test "CONTROL uv virtual source also proves ancestor workspace membership" {
  seed_workspace_lock uv member
  printf 'version = 1\n[[package]]\nname = "component"\nversion = "1.0.0"\nsource = { virtual = "members/component" }\n' > "$PROJECT/uv.lock"
  git -C "$PROJECT" add uv.lock
  git -C "$PROJECT" commit -qm "virtual workspace member"
  commit_workspace_manifest
  run_diff
  assert_mergeable
}

@test "a pnpm importer string is not a workspace mapping" {
  seed_workspace_lock pnpm nonmember
  printf 'lockfileVersion: "9.0"\nimporters:\n  "members/component": "{}"\n' > "$PROJECT/pnpm-lock.yaml"
  git -C "$PROJECT" add pnpm-lock.yaml
  git -C "$PROJECT" commit -qm "scalar importer decoy"
  commit_workspace_manifest
  run_diff
  assert_blocked osv-scanner Deps
  [[ "$output" == *"ancestor lockfile does not name member"* ]] || false
}

@test "a yarn descriptor string is not a workspace package mapping" {
  seed_workspace_lock yarn nonmember
  printf '"component@workspace:members/component": "{}"\n' > "$PROJECT/yarn.lock"
  git -C "$PROJECT" add yarn.lock
  git -C "$PROJECT" commit -qm "scalar descriptor decoy"
  commit_workspace_manifest
  run_diff
  assert_blocked osv-scanner Deps
  [[ "$output" == *"ancestor lockfile does not name member"* ]] || false
}

@test "a malformed ancestor lock cannot prove workspace membership" {
  seed_workspace_lock npm member
  printf '%s\n' '{not-json members/component' > "$PROJECT/package-lock.json"
  git -C "$PROJECT" add package-lock.json
  git -C "$PROJECT" commit -qm "malformed workspace lock"
  commit_workspace_manifest
  run_diff
  assert_blocked osv-scanner Deps
  [[ "$output" == *"ancestor lockfile does not name member"* ]] || false
}

seed_submodule_lock() {
  local source="$TEST_ROOT/submodule-source"
  mkdir -p "$source"
  git -C "$source" init -q
  git -C "$source" config user.email "security-gate@trellis.test"
  git -C "$source" config user.name "trellis test"
  printf '%s\n' '{"lockfileVersion":3,"packages":{}}' > "$source/package-lock.json"
  git -C "$source" add package-lock.json
  git -C "$source" commit -qm "submodule lock"
  git -C "$PROJECT" -c protocol.file.allow=always submodule add -q "$source" vendor/deps
  git -C "$PROJECT" commit -qam "track dependency submodule"
}

assert_normalized_high() {
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run python3 -c 'import json, sys; rows = [json.loads(line) for line in open(sys.argv[1])]; assert len(rows) == 1; assert rows[0]["file"] == sys.argv[2]; assert rows[0]["severity"] == "high"' \
    "$TEST_ROOT/normalized.jsonl" "$1"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "OSV baseline helper retains a tracked submodule lockfile finding" {
  seed_submodule_lock
  stub_osv_findings "$PROJECT/vendor/deps/package-lock.json"
  run env PATH="$BIN" OSV_MODE=findings \
    bash "$SCRIPT_ROOT/scripts/lib/osv.sh" "$PROJECT" "$TEST_ROOT/normalized.jsonl"
  assert_normalized_high vendor/deps/package-lock.json
}

@test "OSV diff helper's named tracked list includes submodule lockfiles" {
  seed_submodule_lock
  commit_path package-lock.json
  stub_osv_findings "$PROJECT/vendor/deps/package-lock.json"
  run_diff OSV_MODE=findings
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"osv/fixture-vuln-1"*"vendor/deps/package-lock.json"* ]] || false
  [[ "$output" != *"did not complete:"* ]] || false
}

@test "OSV retains a directory source containing tracked dependency files" {
  commit_path vendor/deps/package-lock.json
  stub_osv_findings "$PROJECT/vendor/deps"
  run env PATH="$BIN" OSV_MODE=findings \
    bash "$SCRIPT_ROOT/scripts/lib/osv.sh" "$PROJECT" "$TEST_ROOT/normalized.jsonl"
  assert_normalized_high vendor/deps
}

@test "OSV does not confuse a directory prefix with tracked descendants" {
  commit_path vendor/deps-other/package-lock.json
  stub_osv_findings "$PROJECT/vendor/deps"
  run env PATH="$BIN" OSV_MODE=findings \
    bash "$SCRIPT_ROOT/scripts/lib/osv.sh" "$PROJECT" "$TEST_ROOT/normalized.jsonl"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run python3 -c 'import sys; assert not open(sys.argv[1]).read().strip()' "$TEST_ROOT/normalized.jsonl"
  [ "$status" -eq 0 ]
}

prepare_named_osv_inputs() {
  commit_path package-lock.json
  printf 'package-lock.json\0' > "$TEST_ROOT/changed.list"
  git -C "$PROJECT" ls-files -z --recurse-submodules > "$TEST_ROOT/tracked.list"
  : > "$TEST_ROOT/empty.config"
  # Against the old positional interface, named flags can become status paths.
  # Keep those intentionally failing-first artifacts inside the scratch repo.
  cd "$TEST_ROOT" || return 1
}

@test "an empty named config never disables changed-manifest coverage" {
  prepare_named_osv_inputs
  run env PATH="$BIN" OSV_MODE=omitted \
    bash "$SCRIPT_ROOT/scripts/lib/osv.sh" "$PROJECT" "$TEST_ROOT/normalized.jsonl" \
    --config "$TEST_ROOT/empty.config" --changed-manifests "$TEST_ROOT/changed.list" \
    --tracked "$TEST_ROOT/tracked.list" --status "$TEST_ROOT/helper.status"
  [ "$status" -eq 2 ] || { echo "$output"; false; }
  [[ "$output" == *"changed manifest not scanned: package-lock.json"* ]] || false
}

@test "CONTROL named optional files preserve tracked coverage and status" {
  prepare_named_osv_inputs
  run env PATH="$BIN" OSV_MODE=needs-config \
    bash "$SCRIPT_ROOT/scripts/lib/osv.sh" "$PROJECT" "$TEST_ROOT/normalized.jsonl" \
    --tracked "$TEST_ROOT/tracked.list" --status "$TEST_ROOT/helper.status" \
    --changed-manifests "$TEST_ROOT/changed.list" --config "$TEST_ROOT/empty.config"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run python3 -c 'import sys; assert open(sys.argv[1]).read().strip() == "osv-scanner: ran=1 exit=0 parsed=1 scanned=1"' "$TEST_ROOT/helper.status"
  [ "$status" -eq 0 ]
}

@test "missing named config cannot empty the changed-manifest list" {
  prepare_named_osv_inputs
  run env PATH="$BIN" \
    bash "$SCRIPT_ROOT/scripts/lib/osv.sh" "$PROJECT" "$TEST_ROOT/normalized.jsonl" \
    --config "$TEST_ROOT/missing.config" --changed-manifests "$TEST_ROOT/changed.list"
  [ "$status" -eq 2 ] || { echo "$output"; false; }
  [[ "$output" == *"config file is missing or unreadable"* ]] || false
}

@test "missing or empty named input files fail closed rather than disable coverage" {
  prepare_named_osv_inputs
  : > "$TEST_ROOT/empty.list"
  for flag in --changed-manifests --tracked; do
    args=()
    [ "$flag" != --tracked ] || args=(--changed-manifests "$TEST_ROOT/changed.list")
    for file in missing.list empty.list; do
      run env PATH="$BIN" \
        bash "$SCRIPT_ROOT/scripts/lib/osv.sh" "$PROJECT" "$TEST_ROOT/normalized.jsonl" \
        "${args[@]+"${args[@]}"}" "$flag" "$TEST_ROOT/$file"
      [ "$status" -eq 2 ] || { echo "$output"; false; }
      [[ "$output" == *"osv-scanner did not complete:"* ]] || false
      [[ "$output" == *"$flag file is missing, unreadable or empty"* ]] || false
    done
  done
}

@test "legacy positional optional files cannot silently turn off coverage" {
  prepare_named_osv_inputs
  run env PATH="$BIN" \
    bash "$SCRIPT_ROOT/scripts/lib/osv.sh" "$PROJECT" "$TEST_ROOT/normalized.jsonl" \
    "$TEST_ROOT/helper.status" "$TEST_ROOT/empty.config" "$TEST_ROOT/tracked.list"
  [ "$status" -eq 2 ] || { echo "$output"; false; }
  [[ "$output" == *"unknown option or positional argument"* ]] || false
}

# Round 5: Cargo names establish identity, not workspace membership.
seed_cargo_membership_workspace() {
  mkdir -p "$PROJECT/core"
  printf '[workspace]\nmembers = %s\nexclude = %s\nresolver = "2"\n' "$1" "$2" > "$PROJECT/Cargo.toml"
  printf 'version = 4\n[[package]]\nname = "core-lib"\nversion = "0.1.0"\n' > "$PROJECT/Cargo.lock"
  printf '[package]\nname = "core-lib"\nversion = "0.1.0"\nedition = "2021"\n' > "$PROJECT/core/Cargo.toml"
  git -C "$PROJECT" add -- Cargo.toml Cargo.lock core/Cargo.toml
  git -C "$PROJECT" commit -qm "seed Cargo workspace membership"
}

commit_same_name_cargo_manifest() {
  mkdir -p "$PROJECT/$(dirname "$1")"
  printf '[package]\nname = "core-lib"\nversion = "0.1.0"\nedition = "2021"\n[dependencies]\nsmallvec = "=0.6.9"\n' > "$PROJECT/$1"
  [ "${2:-}" != own-workspace ] || printf '[workspace]\n' >> "$PROJECT/$1"
  git -C "$PROJECT" add -- "$1"
  git -C "$PROJECT" commit -qm "change same-name Cargo manifest"
}

assert_cargo_membership_blocked() {
  run_diff
  assert_blocked osv-scanner Deps
  [[ "$output" == *"ancestor lockfile does not name member: $1"* ]] || false
}

@test "Cargo literal exclude overrides a matching member glob" {
  seed_cargo_membership_workspace '["members/*/*"]' '["members/old"]'
  commit_same_name_cargo_manifest members/old/fuzz/Cargo.toml
  assert_cargo_membership_blocked members/old/fuzz/Cargo.toml
}

@test "Cargo same-name non-member cannot borrow an ancestor lock without an exclude" {
  seed_cargo_membership_workspace '["core"]' '[]'
  commit_same_name_cargo_manifest fuzz/Cargo.toml
  assert_cargo_membership_blocked fuzz/Cargo.toml
}

@test "Cargo declared member with its own workspace cannot borrow an ancestor lock" {
  seed_cargo_membership_workspace '["members/*"]' '[]'
  commit_same_name_cargo_manifest members/component/Cargo.toml own-workspace
  assert_cargo_membership_blocked members/component/Cargo.toml
}

@test "Cargo exclude glob overrides a matching members glob for the same crate name" {
  seed_cargo_membership_workspace '["members/**"]' '["members/*"]'
  commit_same_name_cargo_manifest members/component/Cargo.toml
  assert_cargo_membership_blocked members/component/Cargo.toml
}

@test "Cargo single-component member glob cannot authorize a deeper same-name crate" {
  seed_cargo_membership_workspace '["members/*"]' '[]'
  commit_same_name_cargo_manifest members/group/component/Cargo.toml
  assert_cargo_membership_blocked members/group/component/Cargo.toml
}

@test "Cargo malformed exclude list cannot authorize a same-name workspace member" {
  seed_cargo_membership_workspace '["members/*"]' '"members/component"'
  commit_same_name_cargo_manifest members/component/Cargo.toml
  assert_cargo_membership_blocked members/component/Cargo.toml
}

@test "Cargo untracked root workspace cannot authorize a same-name crate" {
  printf 'version = 4\n[[package]]\nname = "core-lib"\nversion = "0.1.0"\n' > "$PROJECT/Cargo.lock"
  git -C "$PROJECT" add Cargo.lock
  git -C "$PROJECT" commit -qm "seed Cargo lock only"
  printf '[workspace]\nmembers = ["members/*"]\n' > "$PROJECT/Cargo.toml"
  commit_same_name_cargo_manifest members/component/Cargo.toml
  assert_cargo_membership_blocked members/component/Cargo.toml
}

@test "CONTROL Cargo root members glob authorizes a scanned ancestor lock" {
  seed_cargo_membership_workspace '["members/*"]' '[]'
  commit_same_name_cargo_manifest members/component/Cargo.toml
  run_diff
  assert_mergeable
  [[ "$output" == *"osv-scanner: ran=1 exit=0 parsed=1 scanned=1"* ]] || false
}

@test "CONTROL Cargo recursive members glob authorizes a nested member" {
  seed_cargo_membership_workspace '["members/**"]' '[]'
  commit_same_name_cargo_manifest members/group/component/Cargo.toml
  run_diff
  assert_mergeable
}

@test "CONTROL Cargo workspace-root change retains scanned sibling lock coverage" {
  seed_cargo_membership_workspace '["core"]' '["fuzz"]'
  printf '# changed root workspace\n' >> "$PROJECT/Cargo.toml"
  git -C "$PROJECT" add Cargo.toml
  git -C "$PROJECT" commit -qm "change workspace root"
  run_diff
  assert_mergeable
  [[ "$output" == *"osv-scanner: ran=1 exit=0 parsed=1 scanned=1"* ]] || false
}

# Round 6: literal Cargo excludes cover descendants, not same-prefix siblings.
@test "Cargo literal exclude prefix blocks a nested same-name workspace crate" {
  seed_cargo_membership_workspace '["crates/*/*"]' '["crates/old"]'
  commit_same_name_cargo_manifest crates/old/x/Cargo.toml
  assert_cargo_membership_blocked crates/old/x/Cargo.toml
}

@test "Cargo normalizes dot and trailing slash in literal exclude prefixes" {
  seed_cargo_membership_workspace '["crates/*/*"]' '["./crates/old/"]'
  commit_same_name_cargo_manifest crates/old/x/Cargo.toml
  assert_cargo_membership_blocked crates/old/x/Cargo.toml
}

@test "CONTROL Cargo literal exclude prefix does not exclude same-prefix siblings" {
  seed_cargo_membership_workspace '["crates/*/*"]' '["crates/old"]'
  commit_same_name_cargo_manifest crates/older/x/Cargo.toml
  run_diff
  assert_mergeable
  [[ "$output" == *"osv-scanner: ran=1 exit=0 parsed=1 scanned=1"* ]] || false
}

# Round 8: OSV receipts Go modules, not checksum files; all JS locks trigger it.
seed_go_module() {
  mkdir -p "$PROJECT/$1"
  printf 'module example.com/fixture\n\ngo 1.23\n' > "$PROJECT/$1/go.mod"
  git -C "$PROJECT" add -- "$1/go.mod"
  git -C "$PROJECT" commit -qm "seed Go module"
}

@test "a changed go.sum is covered by its scanned sibling go.mod" {
  seed_go_module g
  commit_path g/go.sum
  run_diff
  assert_mergeable
  [[ "$output" == *"osv-scanner: ran=1 exit=0 parsed=1 scanned=1"* ]] || false
}

@test "a changed go.sum blocks when its sibling go.mod has no receipt" {
  seed_go_module g
  commit_path g/go.sum
  run_diff OSV_MODE=omitted
  assert_blocked osv-scanner Deps
  [[ "$output" == *"changed manifest not scanned: g/go.sum"* ]] || false
}

@test "a go.mod receipt in another directory cannot cover a changed go.sum" {
  seed_go_module other
  commit_path g/go.sum
  run_diff
  assert_blocked osv-scanner Deps
  [[ "$output" == *"changed manifest not scanned: g/go.sum"* ]] || false
}

@test "Bun and npm shrinkwrap lockfile-only changes require osv-scanner" {
  mv "$BIN/osv-scanner" "$BIN/osv-scanner.disabled"
  for lock in bun.lock bun.lockb npm-shrinkwrap.json; do
    commit_path "$lock"
    run_diff
    assert_blocked osv-scanner Deps
    [[ "$output" == *"osv-scanner did not complete: binary not installed"* ]] || false
  done
}

@test "process-gate adapter surfaces the scanner failure reason and rc" {
  commit_change
  run env PATH="$BIN" CODEX_PROJECT_DIR="$PROJECT" CLAUDE_PROJECT_DIR="$PROJECT" \
    SECURITY_GATE_STACK_PROFILE=web-next SECURITY_GATE_PROJECT_NAME=project \
    SEMGREP_MODE=crash PG_MODE=push \
    bash "$SCRIPT_ROOT/../process-gate/scripts/check-security-diff.sh" --range=HEAD~1..HEAD
  assert_blocked semgrep SAST
  [[ "$output" == *"semgrep did not complete: scanner exit 2"* ]] || { echo "$output"; false; }
}

record_semgrep_args() {
  rm "$BIN/semgrep"
  mkdir -p "$BIN/.inner"
  ln -s ../scanner "$BIN/.inner/semgrep"
  cat > "$BIN/semgrep" <<'SH'
#!/usr/bin/env bash
[ "${PWD##*/}" = base-tree ] || printf '%s\n' "$@" > "$SCANNER_FIXTURES/semgrep.args"
exec "$(dirname "$0")/.inner/semgrep" "$@"
SH
  chmod +x "$BIN/semgrep"
}

semgrep_timeout_arg() {
  awk 'prev == "--timeout" { print; exit } { prev = $0 }' "$TEST_ROOT/semgrep.args"
}

@test "semgrep gets a per-file rule timeout, 30 s by default" {
  record_semgrep_args
  commit_change
  run_diff
  assert_mergeable
  [ "$(semgrep_timeout_arg)" = 30 ] || { cat "$TEST_ROOT/semgrep.args"; false; }
}

@test "SECURITY_GATE_SEMGREP_TIMEOUT sets the semgrep rule timeout" {
  record_semgrep_args
  commit_change
  run_diff SECURITY_GATE_SEMGREP_TIMEOUT=90
  assert_mergeable
  [ "$(semgrep_timeout_arg)" = 90 ]
}

@test "an invalid or zero semgrep timeout falls back to the default, never to no timeout" {
  record_semgrep_args
  commit_change
  for value in 0 abc 601 -5; do
    run_diff SECURITY_GATE_SEMGREP_TIMEOUT="$value"
    assert_mergeable
    [ "$(semgrep_timeout_arg)" = 30 ] || { echo "value=$value"; cat "$TEST_ROOT/semgrep.args"; false; }
    [[ "$output" == *"SECURITY_GATE_SEMGREP_TIMEOUT"* ]] || { echo "no warning for $value: $output"; false; }
  done
}

@test "a semgrep rule timeout still blocks SAST" {
  printf '%s\n' '{"results":[],"errors":[{"message":"Timeout","type":"Timeout","path":"changed.ts"}],"paths":{"scanned":["changed.ts"]}}' > "$TEST_ROOT/semgrep.json"
  commit_change
  run_diff SECURITY_GATE_SEMGREP_TIMEOUT=90
  assert_blocked semgrep SAST
}

@test "the verdict records what the scan cost" {
  commit_change
  run_diff
  assert_mergeable
  [ "$(printf '%s\n' "$output" | grep -c '^Scan cost: ')" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"semgrep files still timed out: 0, completed on rescan: 0"* ]] || { echo "$output"; false; }
  printf '%s\n' '{"results":[],"errors":[{"type":"Timeout","path":"changed.ts"},{"type":"Timeout","path":"changed.ts"}],"paths":{"scanned":["changed.ts"]}}' > "$TEST_ROOT/semgrep.json"
  run_diff
  assert_blocked semgrep SAST
  [[ "$output" == *"semgrep files still timed out: 1, completed on rescan: 0"* ]] || { echo "$output"; false; }

  # "-" means the scanner did not run; gitleaks runs even with nothing to lint.
  commit_change docs
  run_diff
  assert_mergeable
  [[ "$output" == *"semgrep -s (jobs 2), rescan -s, base -s, shellcheck -s, osv -s, gitleaks "[0-9]*"s;"* ]] || { echo "$output"; false; }
}

seed_touched_python() {
  printf 'curve = 1\n' > "$PROJECT/app.py"
  printf 'other = 1\n' > "$PROJECT/other.py"
  git -C "$PROJECT" add -A
  git -C "$PROJECT" commit -qm "seed base files"
  printf 'curve = 1\n# touched\n' > "$PROJECT/app.py"
  printf 'other = 1\n# touched\n' > "$PROJECT/other.py"
  git -C "$PROJECT" add -A
  git -C "$PROJECT" commit -qm "touch files"
  rm -f "$TEST_ROOT/semgrep.base.args"
}

@test "semgrep does not scan the base when the head has nothing to compare" {
  seed_touched_python_n 9
  write_n_semgrep_json 9 "$TEST_ROOT/semgrep.json" clean
  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  assert_mergeable
  [ ! -f "$TEST_ROOT/semgrep.base.args" ] || { echo "base was scanned"; false; }

  # A Timeout is never compared with the base, so it does not start a base scan.
  write_n_semgrep_json 9 "$TEST_ROOT/semgrep.json" timeout
  write_n_semgrep_json 9 "$TEST_ROOT/semgrep.rescan.json" timeout
  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  assert_blocked semgrep SAST
  [ ! -f "$TEST_ROOT/semgrep.base.args" ] || { echo "base was scanned"; false; }
}

@test "semgrep scans every touched file at the base when one file has a head finding" {
  seed_touched_python
  printf '%s\n' '{"results":[{"check_id":"r.x","path":"app.py","start":{"line":1},"end":{"line":1},"extra":{"severity":"ERROR","message":"weak"}}],"errors":[],"paths":{"scanned":["app.py","other.py"]}}' > "$TEST_ROOT/semgrep.json"
  cp "$TEST_ROOT/semgrep.json" "$TEST_ROOT/semgrep.base.json"
  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  assert_mergeable
  grep -Fxq app.py "$TEST_ROOT/semgrep.base.args" && grep -Fxq other.py "$TEST_ROOT/semgrep.base.args" \
    || { cat "$TEST_ROOT/semgrep.base.args"; false; }

  # A base failure in a file without a head finding still drops the comparison.
  printf '%s\n' '{"results":[{"check_id":"r.x","path":"app.py","start":{"line":1},"end":{"line":1},"extra":{"severity":"ERROR","message":"weak"}}],"errors":[{"type":"Timeout","path":"other.py"}],"paths":{"scanned":["app.py","other.py"]}}' > "$TEST_ROOT/semgrep.base.json"
  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  [ "$status" -eq 1 ] || { echo "rc=$status; $output"; false; }
  [[ "$output" == *"semgrep/r.x"* ]] || { echo "$output"; false; }
  [[ "$output" == *"base comparison unavailable"* ]] || { echo "$output"; false; }
}

@test "semgrep head and base scans run with two workers" {
  record_semgrep_args
  seed_touched_python
  printf '%s\n' '{"results":[],"errors":[],"paths":{"scanned":["app.py","other.py"]}}' > "$TEST_ROOT/semgrep.json"
  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  assert_mergeable
  printf '%s\n' '{"results":[{"check_id":"r.x","path":"app.py","start":{"line":1},"end":{"line":1},"extra":{"severity":"ERROR","message":"weak"}}],"errors":[],"paths":{"scanned":["app.py","other.py"]}}' > "$TEST_ROOT/semgrep.json"
  mv "$TEST_ROOT/semgrep.args" "$TEST_ROOT/semgrep.head.args"
  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  assert_mergeable
  for scan in head base; do
    [ "$(awk 'prev == "--jobs" { print; exit } { prev = $0 }' "$TEST_ROOT/semgrep.$scan.args")" = 2 ] \
      || { echo "$scan:"; cat "$TEST_ROOT/semgrep.$scan.args"; false; }
  done
}

@test "a timed-out file is rescanned once, alone, and nothing it reports is lost" {
  commit_change
  printf '%s\n' '{"results":[],"errors":[{"type":"Timeout","path":"changed.ts"}],"paths":{"scanned":["changed.ts"]}}' > "$TEST_ROOT/semgrep.json"

  # Completed and clean: the scan is complete.
  printf '%s\n' '{"results":[],"errors":[],"paths":{"scanned":["changed.ts"]}}' > "$TEST_ROOT/semgrep.rescan.json"
  run_diff
  assert_mergeable
  [ "$(awk 'prev == "--jobs" { print; exit } { prev = $0 }' "$TEST_ROOT/semgrep.rescan.args")" = 1 ] || { cat "$TEST_ROOT/semgrep.rescan.args"; false; }
  [ "$(wc -l < "$TEST_ROOT/semgrep.rescan.count")" -eq 1 ] || { echo "more than one rescan"; false; }
  [[ "$output" == *"completed on rescan: 1"* ]] || { echo "$output"; false; }

  # Completed with a finding: the finding blocks.
  printf '%s\n' '{"results":[{"check_id":"r.late","path":"changed.ts","start":{"line":1},"end":{"line":1},"extra":{"severity":"ERROR","message":"late"}}],"errors":[],"paths":{"scanned":["changed.ts"]}}' > "$TEST_ROOT/semgrep.rescan.json"
  run_diff
  [ "$status" -eq 1 ] || { echo "rc=$status; $output"; false; }
  [[ "$output" == *"semgrep/r.late"* ]] || { echo "$output"; false; }

  # A first-scan finding stays even when the rescan does not repeat it.
  printf '%s\n' '{"results":[{"check_id":"r.early","path":"changed.ts","start":{"line":1},"end":{"line":1},"extra":{"severity":"ERROR","message":"early"}}],"errors":[{"type":"Timeout","path":"changed.ts"}],"paths":{"scanned":["changed.ts"]}}' > "$TEST_ROOT/semgrep.json"
  printf '%s\n' '{"results":[],"errors":[],"paths":{"scanned":["changed.ts"]}}' > "$TEST_ROOT/semgrep.rescan.json"
  run_diff
  [ "$status" -eq 1 ] || { echo "rc=$status; $output"; false; }
  [[ "$output" == *"semgrep/r.early"* ]] || { echo "$output"; false; }
}

@test "more than eight timed-out files are not rescanned" {
  local n errors="" names=""
  for n in 1 2 3 4 5 6 7 8 9; do
    printf 'export const x = %s;\n' "$n" > "$PROJECT/f$n.ts"
    errors="$errors${errors:+,}{\"type\":\"Timeout\",\"path\":\"f$n.ts\"}"
    names="$names${names:+,}\"f$n.ts\""
  done
  git -C "$PROJECT" add -A
  git -C "$PROJECT" commit -qm "nine files"
  printf '{"results":[],"errors":[%s],"paths":{"scanned":[%s]}}\n' "$errors" "$names" > "$TEST_ROOT/semgrep.json"
  printf '{"results":[],"errors":[],"paths":{"scanned":[%s]}}\n' "$names" > "$TEST_ROOT/semgrep.rescan.json"
  run_diff
  assert_blocked semgrep SAST
  [ ! -f "$TEST_ROOT/semgrep.rescan.count" ] || { echo "rescanned over the cap"; false; }
  # The cost row must not claim a rescan that did not run.
  [[ "$output" == *"rescan -s,"*"semgrep files still timed out: 9, completed on rescan: 0"* && "$output" != *"after rescan"* ]] \
    || { echo "$output"; false; }
}

@test "a rescan that does not complete the file leaves the Timeout blocking" {
  commit_change
  printf '%s\n' '{"results":[],"errors":[{"type":"Timeout","path":"changed.ts"}],"paths":{"scanned":["changed.ts"]}}' > "$TEST_ROOT/semgrep.json"
  for second in \
    '{"results":[],"errors":[{"type":"Timeout","path":"changed.ts"}],"paths":{"scanned":["changed.ts"]}}' \
    '{"results":[],"errors":[{"type":"Timeout"}],"paths":{"scanned":["changed.ts"]}}' \
    '{"results":[],"errors":[{"type":["FixpointTimeout",1],"path":"changed.ts"}],"paths":{"scanned":["changed.ts"]}}' \
    '{"results":[],"errors":[],"paths":{"scanned":[]}}' \
    '{"results":[],"errors":[]}' \
    '{not-json'; do
    printf '%s\n' "$second" > "$TEST_ROOT/semgrep.rescan.json"
    rm -f "$TEST_ROOT/semgrep.rescan.count"
    run_diff
    assert_blocked semgrep SAST
    [ -f "$TEST_ROOT/semgrep.rescan.count" ] || { echo "no rescan was tried: $second"; false; }
    [[ "$output" == *'Timeout at "changed.ts"'* ]] || { echo "$second: $output"; false; }
  done
}

@test "the rescan waits until ShellCheck has finished" {
  rm -f "$BIN/shellcheck"
  cat > "$BIN/shellcheck" <<'SH'
#!/usr/bin/env bash
/bin/sleep 3
: > "$SCANNER_FIXTURES/shellcheck.finished"
printf '[]\n'
SH
  record_semgrep_args
  cat > "$BIN/semgrep" <<'SH'
#!/usr/bin/env bash
case " $* " in *" --timeout-threshold 1 "*)
  [ -f "$SCANNER_FIXTURES/shellcheck.finished" ] || : > "$SCANNER_FIXTURES/rescan.crowded" ;;
esac
exec "$(dirname "$0")/.inner/semgrep" "$@"
SH
  chmod +x "$BIN/shellcheck"
  commit_change shell
  printf '%s\n' '{"results":[],"errors":[{"type":"Timeout","path":"changed.sh"}],"paths":{"scanned":["changed.sh"]}}' > "$TEST_ROOT/semgrep.json"
  printf '%s\n' '{"results":[],"errors":[],"paths":{"scanned":["changed.sh"]}}' > "$TEST_ROOT/semgrep.rescan.json"
  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  assert_mergeable
  [ -f "$TEST_ROOT/semgrep.rescan.count" ] || { echo "no rescan: $output"; false; }
  [ ! -f "$TEST_ROOT/rescan.crowded" ] || { echo "rescan started before ShellCheck ended"; false; }
}

@test "gitleaks overlaps concurrently with semgrep while keeping deterministic status order" {
  rm -f "$BIN/semgrep" "$BIN/gitleaks"
  cat > "$BIN/gitleaks" <<'SH'
#!/usr/bin/env bash
: > "$SCANNER_FIXTURES/gitleaks.started"
report=""
while [ "$#" -gt 0 ]; do
  case "$1" in --report-path) report="$2"; shift 2 ;; *) shift ;; esac
done
printf '[]\n' > "$report"
SH
  cat > "$BIN/semgrep" <<'SH'
#!/usr/bin/env bash
python3 -c '
import os, sys, time
p, out = sys.argv[1], sys.argv[2]
t0 = time.monotonic()
while time.monotonic() - t0 < 2.0:
    if os.path.exists(p):
        open(out, "w").close()
        break
    time.sleep(0.02)
' "$SCANNER_FIXTURES/gitleaks.started" "$SCANNER_FIXTURES/overlapped"
cat "$SCANNER_FIXTURES/semgrep.json"
SH
  chmod +x "$BIN/gitleaks" "$BIN/semgrep"
  commit_change
  run_diff
  assert_mergeable
  [ -f "$TEST_ROOT/overlapped" ] || { echo "gitleaks did not overlap with semgrep: $output"; false; }
  local sg_ln gl_ln
  sg_ln="$(printf '%s\n' "$output" | awk '/^semgrep: ran=1/{print NR; exit}')"
  gl_ln="$(printf '%s\n' "$output" | awk '/^gitleaks: ran=1/{print NR; exit}')"
  [ -n "$sg_ln" ] && [ -n "$gl_ln" ] && [ "$sg_ln" -lt "$gl_ln" ] || { echo "$output"; false; }
}

# Round 9: Semgrep diff compares findings and parse gaps against RANGE_BASE.

@test "semgrep suppresses a pre-existing finding on a touched file and prints a notice" {
  mkdir -p "$PROJECT/src"
  printf 'def helper():\n    curve = ec.SECP256R1()\n' > "$PROJECT/src/app.py"
  git -C "$PROJECT" add src/app.py
  git -C "$PROJECT" commit -qm "seed pre-existing finding"

  # Line shifts as unrelated lines are added; unchanged finding line lies outside changed hunks.
  printf 'import os\n\n\ndef helper():\n    curve = ec.SECP256R1()\n    return curve\n' > "$PROJECT/src/app.py"
  git -C "$PROJECT" add src/app.py
  git -C "$PROJECT" commit -qm "touch unrelated lines"

  printf '%s\n' '{"results":[{"check_id":"crypto.weak-curve","path":"src/app.py","start":{"line":2},"end":{"line":2},"extra":{"severity":"ERROR","message":"weak curve"}}],"errors":[],"paths":{"scanned":["src/app.py"]}}' \
    > "$TEST_ROOT/semgrep.base.json"
  python3 - "$PROJECT/src/app.py" "$TEST_ROOT/semgrep.json" <<'PY'
import json, sys
p, out = sys.argv[1:]
with open(out, "w") as fh:
    json.dump({"results": [{"check_id": "crypto.weak-curve", "path": p,
                            "start": {"line": 5}, "end": {"line": 5},
                            "extra": {"severity": "ERROR", "message": "weak curve"}}],
               "errors": [], "paths": {"scanned": [p]}}, fh)
PY

  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  assert_mergeable
  [ -f "$TEST_ROOT/semgrep.base.args" ] || { echo "base scan did not run in base-tree"; false; }
  grep -Fxq 'src/app.py' "$TEST_ROOT/semgrep.base.args" || { cat "$TEST_ROOT/semgrep.base.args"; false; }
  [[ "$output" == *"semgrep: 1 finding(s) also present at base, not counted"* ]] || { echo "$output"; false; }
  [[ "$output" != *"semgrep/crypto.weak-curve"* ]] || { echo "$output"; false; }
}

@test "semgrep keeps a new or altered finding on a touched or renamed file" {
  printf 'def f(a):\n    curve = ec.SECP256R1()\n    return eval(a)\n' > "$PROJECT/app.py"
  git -C "$PROJECT" add app.py
  git -C "$PROJECT" commit -qm "seed base file"

  # Pre-existing line 2 stays, line 3 expression changes (eval(a) -> eval(b)),
  # and a brand-new rule fires on line 4.
  printf 'def f(a, b):\n    curve = ec.SECP256R1()\n    x = eval(b)\n    os.system(b)\n' > "$PROJECT/app.py"
  git -C "$PROJECT" add app.py
  git -C "$PROJECT" commit -qm "touch with new and altered findings"

  printf '%s\n' '{"results":[{"check_id":"crypto.weak-curve","path":"app.py","start":{"line":2},"end":{"line":2},"extra":{"severity":"ERROR","message":"weak curve"}},{"check_id":"python.eval","path":"app.py","start":{"line":3},"end":{"line":3},"extra":{"severity":"ERROR","message":"eval"}}],"errors":[],"paths":{"scanned":["app.py"]}}' \
    > "$TEST_ROOT/semgrep.base.json"
  printf '%s\n' '{"results":[{"check_id":"crypto.weak-curve","path":"app.py","start":{"line":2},"end":{"line":2},"extra":{"severity":"ERROR","message":"weak curve"}},{"check_id":"python.eval","path":"app.py","start":{"line":3},"end":{"line":3},"extra":{"severity":"ERROR","message":"eval"}},{"check_id":"python.system","path":"app.py","start":{"line":4},"end":{"line":4},"extra":{"severity":"ERROR","message":"system"}}],"errors":[],"paths":{"scanned":["app.py"]}}' \
    > "$TEST_ROOT/semgrep.json"

  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  [ "$status" -eq 1 ] || { echo "rc=$status; $output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }
  [[ "$output" == *"semgrep: 1 finding(s) also present at base, not counted"* ]] || { echo "$output"; false; }
  [[ "$output" != *"semgrep/crypto.weak-curve"* ]] || { echo "$output"; false; }
  [[ "$output" == *"semgrep/python.eval"* ]] || { echo "$output"; false; }
  [[ "$output" == *"semgrep/python.system"* ]] || { echo "$output"; false; }

  # Renamed files get no suppression even when the line is unchanged.
  rm -f "$TEST_ROOT/semgrep.base.args" "$TEST_ROOT/semgrep.base.json"
  git -C "$PROJECT" mv app.py renamed.py
  printf '# touched\n' >> "$PROJECT/renamed.py"
  git -C "$PROJECT" add -A
  git -C "$PROJECT" commit -qm "rename file"
  printf '%s\n' '{"results":[{"check_id":"crypto.weak-curve","path":"renamed.py","start":{"line":2},"end":{"line":2},"extra":{"severity":"ERROR","message":"weak curve"}}],"errors":[],"paths":{"scanned":["renamed.py"]}}' \
    > "$TEST_ROOT/semgrep.json"

  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  [ "$status" -eq 1 ] || { echo "rc=$status; $output"; false; }
  [ ! -f "$TEST_ROOT/semgrep.base.args" ] || { echo "renamed-only diff should have no base blob"; false; }
  [[ "$output" == *"semgrep/crypto.weak-curve"* ]] || { echo "$output"; false; }
  [[ "$output" != *"also present at base, not counted"* ]] || { echo "$output"; false; }

  # A symlink at RANGE_BASE (mode 120000) replaced by a regular file gets no base suppression.
  ln -s 'curve = ec.SECP256R1()' "$PROJECT/sym.py"
  git -C "$PROJECT" add sym.py
  git -C "$PROJECT" commit -qm "seed symlink at base"
  rm "$PROJECT/sym.py"
  printf 'curve = ec.SECP256R1()\n' > "$PROJECT/sym.py"
  git -C "$PROJECT" add sym.py
  git -C "$PROJECT" commit -qm "replace symlink with regular file"
  printf '%s\n' '{"results":[{"check_id":"crypto.weak-curve","path":"sym.py","start":{"line":1},"end":{"line":1},"extra":{"severity":"ERROR","message":"weak curve"}}],"errors":[],"paths":{"scanned":["sym.py"]}}' \
    > "$TEST_ROOT/semgrep.json"

  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  [ "$status" -eq 1 ] || { echo "rc=$status; $output"; false; }
  [ ! -f "$TEST_ROOT/semgrep.base.args" ] || { echo "symlink at base must not be staged"; false; }
  [[ "$output" == *"semgrep/crypto.weak-curve"* ]] || { echo "$output"; false; }
  [[ "$output" != *"also present at base, not counted"* ]] || { echo "$output"; false; }
}

@test "semgrep base multiset suppresses one and keeps one when a touched file duplicates a finding" {
  printf '# placeholder\ndef f():\n    return ec.SECP256R1()\n' > "$PROJECT/app.py"
  git -C "$PROJECT" add app.py
  git -C "$PROJECT" commit -qm "seed one finding at line 3"

  # Duplicate added at line 1 while the original line 3 shifts to line 4.
  printf '    return ec.SECP256R1()\n# extra\ndef f():\n    return ec.SECP256R1()\n' > "$PROJECT/app.py"
  git -C "$PROJECT" add app.py
  git -C "$PROJECT" commit -qm "duplicate finding with empty baseline"

  printf '%s\n' '{"results":[{"check_id":"crypto.weak-curve","path":"app.py","start":{"line":3},"end":{"line":3},"extra":{"severity":"ERROR","message":"weak curve"}}],"errors":[],"paths":{"scanned":["app.py"]}}' \
    > "$TEST_ROOT/semgrep.base.json"
  printf '%s\n' '{"results":[{"check_id":"crypto.weak-curve","path":"app.py","start":{"line":1},"end":{"line":1},"extra":{"severity":"ERROR","message":"weak curve"}},{"check_id":"crypto.weak-curve","path":"app.py","start":{"line":4},"end":{"line":4},"extra":{"severity":"ERROR","message":"weak curve"}}],"errors":[],"paths":{"scanned":["app.py"]}}' \
    > "$TEST_ROOT/semgrep.json"

  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  [ "$status" -eq 1 ] || { echo "rc=$status; $output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }
  [[ "$output" == *"semgrep: 1 finding(s) also present at base, not counted"* ]] || { echo "$output"; false; }
  [ "$(printf '%s\n' "$output" | grep -c 'semgrep/crypto.weak-curve')" -eq 1 ] || { echo "$output"; false; }

  # When the original line is also in baseline.json at line 4, exact-line matching
  # consumes line 4 against base so the new line 1 is never double-deduped away.
  printf '%s\n' '{"schema":"security-gate.baseline.v2","findings":[{"tool":"semgrep","rule":"crypto.weak-curve","file":"app.py","line":4,"severity":"high"}],"historical_findings":[]}' \
    > "$PROJECT/audits/2026-01-01-baseline-project.json"
  printf '# placeholder\n# extra\ndef f():\n    return ec.SECP256R1()\n' > "$PROJECT/app.py"
  git -C "$PROJECT" add app.py audits/2026-01-01-baseline-project.json
  git -C "$PROJECT" commit -qm "seed baselined finding at line 4"

  printf '    return ec.SECP256R1()\n# extra\ndef f():\n    return ec.SECP256R1()\n' > "$PROJECT/app.py"
  git -C "$PROJECT" add app.py
  git -C "$PROJECT" commit -qm "duplicate finding above baselined line 4"

  printf '%s\n' '{"results":[{"check_id":"crypto.weak-curve","path":"app.py","start":{"line":4},"end":{"line":4},"extra":{"severity":"ERROR","message":"weak curve"}}],"errors":[],"paths":{"scanned":["app.py"]}}' \
    > "$TEST_ROOT/semgrep.base.json"
  printf '%s\n' '{"results":[{"check_id":"crypto.weak-curve","path":"app.py","start":{"line":1},"end":{"line":1},"extra":{"severity":"ERROR","message":"weak curve"}},{"check_id":"crypto.weak-curve","path":"app.py","start":{"line":4},"end":{"line":4},"extra":{"severity":"ERROR","message":"weak curve"}}],"errors":[],"paths":{"scanned":["app.py"]}}' \
    > "$TEST_ROOT/semgrep.json"

  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  [ "$status" -eq 1 ] || { echo "rc=$status; $output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }
  [[ "$output" == *"semgrep: 1 finding(s) also present at base, not counted"* ]] || { echo "$output"; false; }
  [[ "$output" == *'`semgrep/crypto.weak-curve` @ `app.py:1`'* ]] || { echo "$output"; false; }
  [ "$(printf '%s\n' "$output" | grep -c 'semgrep/crypto.weak-curve')" -eq 1 ] || { echo "$output"; false; }
}

@test "semgrep waives a parse error also present at base with the same kind" {
  printf 'package core\nfunc f[T int | string](v T) T { return v }\n' > "$PROJECT/posting.go"
  git -C "$PROJECT" add posting.go
  git -C "$PROJECT" commit -qm "seed base file with parser gap"
  printf '// comment\n' >> "$PROJECT/posting.go"
  git -C "$PROJECT" add posting.go
  git -C "$PROJECT" commit -qm "touch unrelated line"

  local kind
  for kind in 'Syntax error' PartialParsing 'Lexical error'; do
    python3 - "$kind" "$TEST_ROOT/semgrep.base.json" "$TEST_ROOT/semgrep.json" "$PROJECT/posting.go" <<'PY'
import json, sys
kind, base_out, head_out, head_p = sys.argv[1:]
for out, path in ((base_out, "posting.go"), (head_out, head_p)):
    span = {"path": path, "start": {"line": 2, "col": 7}, "end": {"line": 2, "col": 14}}
    error = {"type": kind, "path": path, "spans": [span]}
    if kind == "PartialParsing":
        error["type"] = [kind, [span]]
    with open(out, "w") as fh:
        json.dump({"results": [], "errors": [error], "paths": {"scanned": [path]}}, fh)
PY
    run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
    assert_mergeable
    [[ "$output" == *"semgrep: parse error also present at base (pre-existing parser gap): 1 target(s)"* ]] \
      || { echo "$kind: $output"; false; }
  done

  # Clean at base -> head parse error still fails.
  printf '%s\n' '{"results":[],"errors":[],"paths":{"scanned":["posting.go"]}}' > "$TEST_ROOT/semgrep.base.json"
  stub_semgrep_error "$PROJECT/posting.go" 'Syntax error'
  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  assert_blocked semgrep SAST
  [[ "$output" == *"JSON errors non-empty (Syntax error)"* ]] || { echo "$output"; false; }
  [[ "$output" != *"pre-existing parser gap"* ]] || { echo "$output"; false; }

  # Different parse error kind at base vs head -> head parse error still fails.
  printf '%s\n' '{"results":[],"errors":[{"type":["PartialParsing",[]],"path":"posting.go"}],"paths":{"scanned":["posting.go"]}}' \
    > "$TEST_ROOT/semgrep.base.json"
  stub_semgrep_error "$PROJECT/posting.go" 'Syntax error'
  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  assert_blocked semgrep SAST
  [[ "$output" == *"JSON errors non-empty (Syntax error)"* ]] || { echo "$output"; false; }
  [[ "$output" != *"pre-existing parser gap"* ]] || { echo "$output"; false; }
}

@test "semgrep parse error on a new file still blocks SAST alongside a clean base file" {
  printf 'x = 1\n' > "$PROJECT/existing.py"
  git -C "$PROJECT" add existing.py
  git -C "$PROJECT" commit -qm "seed clean base file"

  printf 'x = 2\n' > "$PROJECT/existing.py"
  printf 'type Alias = int\n' > "$PROJECT/new_types.py"
  git -C "$PROJECT" add existing.py new_types.py
  git -C "$PROJECT" commit -qm "touch existing and add new file with parse error"

  printf '%s\n' '{"results":[],"errors":[],"paths":{"scanned":["existing.py"]}}' > "$TEST_ROOT/semgrep.base.json"
  printf '%s\n' '{"results":[],"errors":[{"type":["PartialParsing",[]],"path":"new_types.py"}],"paths":{"scanned":["existing.py","new_types.py"]}}' \
    > "$TEST_ROOT/semgrep.json"

  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  assert_blocked semgrep SAST
  [ -f "$TEST_ROOT/semgrep.base.args" ] || { echo "base scan did not run on existing.py"; false; }
  [[ "$output" == *"JSON errors non-empty (PartialParsing)"* ]] || { echo "$output"; false; }
  [[ "$output" != *"pre-existing parser gap"* ]] || { echo "$output"; false; }
}

@test "semgrep base scan failure suppresses nothing and reports base comparison unavailable" {
  printf 'curve = ec.SECP256R1()\n' > "$PROJECT/app.py"
  git -C "$PROJECT" add app.py
  git -C "$PROJECT" commit -qm "seed base file"
  printf 'curve = ec.SECP256R1()\n# touched\n' > "$PROJECT/app.py"
  git -C "$PROJECT" add app.py
  git -C "$PROJECT" commit -qm "touch file"

  printf '%s\n' '{"results":[{"check_id":"crypto.weak-curve","path":"app.py","start":{"line":1},"end":{"line":1},"extra":{"severity":"ERROR","message":"weak curve"}}],"errors":[],"paths":{"scanned":["app.py"]}}' \
    > "$TEST_ROOT/semgrep.base.json"
  cp "$TEST_ROOT/semgrep.base.json" "$TEST_ROOT/semgrep.json"

  local bmode
  for bmode in crash missing malformed; do
    run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling SEMGREP_BASE_MODE="$bmode"
    [ "$status" -eq 1 ] || { echo "$bmode: rc=$status; $output"; false; }
    [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$bmode: $output"; false; }
    [[ "$output" == *"semgrep/crypto.weak-curve"* ]] || { echo "$bmode: $output"; false; }
    [[ "$output" == *"semgrep: base comparison unavailable; pre-existing findings not filtered"* ]] \
      || { echo "$bmode: $output"; false; }
    [[ "$output" != *"also present at base, not counted"* ]] || { echo "$bmode: $output"; false; }
  done

  # Non-parse error or missing target receipt in base JSON also fails closed.
  local bad_base
  for bad_base in \
    '{"results":[{"check_id":"crypto.weak-curve","path":"app.py","start":{"line":1},"end":{"line":1},"extra":{"severity":"ERROR","message":"weak curve"}}],"errors":[{"type":"Timeout","path":"app.py"}],"paths":{"scanned":["app.py"]}}' \
    '{"results":[{"check_id":"crypto.weak-curve","path":"app.py","start":{"line":1},"end":{"line":1},"extra":{"severity":"ERROR","message":"weak curve"}}],"errors":[],"paths":{"scanned":[]}}'; do
    printf '%s\n' "$bad_base" > "$TEST_ROOT/semgrep.base.json"
    run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
    [ "$status" -eq 1 ] || { echo "rc=$status; $output"; false; }
    [[ "$output" == *"semgrep/crypto.weak-curve"* ]] || { echo "$output"; false; }
    [[ "$output" == *"semgrep: base comparison unavailable; pre-existing findings not filtered"* ]] \
      || { echo "$output"; false; }
    [[ "$output" != *"also present at base, not counted"* ]] || { echo "$output"; false; }
  done

  # Pre-existing parse error is not waived either when base scan fails.
  stub_semgrep_error "$PROJECT/app.py" PartialParsing
  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling SEMGREP_BASE_MODE=crash
  assert_blocked semgrep SAST
  [[ "$output" == *"JSON errors non-empty (PartialParsing)"* ]] || { echo "$output"; false; }
  [[ "$output" == *"semgrep: base comparison unavailable; pre-existing findings not filtered"* ]] \
    || { echo "$output"; false; }
  [[ "$output" != *"pre-existing parser gap"* ]] || { echo "$output"; false; }

  # A clean head has nothing to compare, so a broken base scan leaves it MERGEABLE.
  printf '%s\n' '{"results":[],"errors":[],"paths":{"scanned":["app.py"]}}' > "$TEST_ROOT/semgrep.json"
  rm -f "$TEST_ROOT/semgrep.base.args"
  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling SEMGREP_BASE_MODE=crash
  assert_mergeable
  [[ "$output" != *"base comparison unavailable"* ]] || { echo "$output"; false; }
}

@test "semgrep parse-error waiver allows equal-or-smaller sets and blocks a new or grown region" {
  printf 'package core\nfunc a[T int](v T) T { return v }\nvar ok = 1\nfunc b[T string](v T) T {\n\treturn v\n}\n' > "$PROJECT/posting.go"
  git -C "$PROJECT" add posting.go
  git -C "$PROJECT" commit -qm "seed base file with two parser gaps"

  printf '// header comment\npackage core\nfunc a[T int](v T) T { return v }\nvar ok = 1\nfunc b[T string](v T) T {\n\treturn v\n}\n' > "$PROJECT/posting.go"
  git -C "$PROJECT" add posting.go
  git -C "$PROJECT" commit -qm "shift lines down without growing parser gaps"

  # Equal parse-error count and span size (shifted down by 1 line) IS waived.
  python3 - "$TEST_ROOT/semgrep.base.json" "$TEST_ROOT/semgrep.json" "$PROJECT/posting.go" <<'PY'
import json, sys
base_out, head_out, head_p = sys.argv[1:]
base_spans = [
    {"path": "posting.go", "start": {"line": 2, "col": 1}, "end": {"line": 2, "col": 34}},
    {"path": "posting.go", "start": {"line": 4, "col": 1}, "end": {"line": 6, "col": 2}},
]
head_spans = [
    {"path": head_p, "start": {"line": 3, "col": 1}, "end": {"line": 3, "col": 34}},
    {"path": head_p, "start": {"line": 5, "col": 1}, "end": {"line": 7, "col": 2}},
]
with open(base_out, "w") as fh:
    json.dump({"results": [], "errors": [{"type": ["PartialParsing", base_spans], "path": "posting.go"}],
               "paths": {"scanned": ["posting.go"]}}, fh)
with open(head_out, "w") as fh:
    json.dump({"results": [], "errors": [{"type": ["PartialParsing", head_spans], "path": head_p}],
               "paths": {"scanned": [head_p]}}, fh)
PY
  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  assert_mergeable
  [[ "$output" == *"semgrep: parse error also present at base (pre-existing parser gap): 1 target(s)"* ]] \
    || { echo "equal set: $output"; false; }

  # Smaller parse-error set (1 span instead of 2) IS waived.
  python3 - "$TEST_ROOT/semgrep.json" "$PROJECT/posting.go" <<'PY'
import json, sys
head_out, head_p = sys.argv[1:]
head_spans = [
    {"path": head_p, "start": {"line": 3, "col": 1}, "end": {"line": 3, "col": 34}},
]
with open(head_out, "w") as fh:
    json.dump({"results": [], "errors": [{"type": ["PartialParsing", head_spans], "path": head_p}],
               "paths": {"scanned": [head_p]}}, fh)
PY
  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  assert_mergeable
  [[ "$output" == *"semgrep: parse error also present at base (pre-existing parser gap): 1 target(s)"* ]] \
    || { echo "smaller set: $output"; false; }

  # A new parse error region in a file that already had one (1 span -> 2 spans) is NOT waived.
  python3 - "$TEST_ROOT/semgrep.base.json" "$TEST_ROOT/semgrep.json" "$PROJECT/posting.go" <<'PY'
import json, sys
base_out, head_out, head_p = sys.argv[1:]
base_spans = [
    {"path": "posting.go", "start": {"line": 2, "col": 1}, "end": {"line": 2, "col": 34}},
]
head_spans = [
    {"path": head_p, "start": {"line": 3, "col": 1}, "end": {"line": 3, "col": 34}},
    {"path": head_p, "start": {"line": 5, "col": 1}, "end": {"line": 7, "col": 2}},
]
with open(base_out, "w") as fh:
    json.dump({"results": [], "errors": [{"type": ["PartialParsing", base_spans], "path": "posting.go"}],
               "paths": {"scanned": ["posting.go"]}}, fh)
with open(head_out, "w") as fh:
    json.dump({"results": [], "errors": [{"type": ["PartialParsing", head_spans], "path": head_p}],
               "paths": {"scanned": [head_p]}}, fh)
PY
  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  assert_blocked semgrep SAST
  [[ "$output" == *"JSON errors non-empty (PartialParsing)"* ]] || { echo "new region: $output"; false; }
  [[ "$output" != *"pre-existing parser gap"* ]] || { echo "new region wrongly waived: $output"; false; }

  # Same span count (1 -> 1) but grown unparsed span size is NOT waived.
  python3 - "$TEST_ROOT/semgrep.json" "$PROJECT/posting.go" <<'PY'
import json, sys
head_out, head_p = sys.argv[1:]
head_spans = [
    {"path": head_p, "start": {"line": 3, "col": 1}, "end": {"line": 7, "col": 2}},
]
with open(head_out, "w") as fh:
    json.dump({"results": [], "errors": [{"type": ["PartialParsing", head_spans], "path": head_p}],
               "paths": {"scanned": [head_p]}}, fh)
PY
  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  assert_blocked semgrep SAST
  [[ "$output" == *"JSON errors non-empty (PartialParsing)"* ]] || { echo "grown span: $output"; false; }
  [[ "$output" != *"pre-existing parser gap"* ]] || { echo "grown span wrongly waived: $output"; false; }

  # The same two measured gaps split into two diagnostics still grow the error count.
  cat > "$TEST_ROOT/semgrep.base.json" <<'JSON'
{"results":[],"paths":{"scanned":["posting.go"]},"errors":[
  {"type":"Syntax error","path":"posting.go","spans":[{"start":{"line":2},"end":{"line":2}},{"start":{"line":4},"end":{"line":4}}]}]}
JSON
  cat > "$TEST_ROOT/semgrep.json" <<'JSON'
{"results":[],"paths":{"scanned":["posting.go"]},"errors":[
  {"type":"Syntax error","path":"posting.go","spans":[{"start":{"line":3},"end":{"line":3}}]},
  {"type":"Syntax error","path":"posting.go","spans":[{"start":{"line":5},"end":{"line":5}}]}]}
JSON
  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  assert_blocked semgrep SAST
  [[ "$output" == *"JSON errors non-empty (Syntax error)"* ]] || { echo "extra count: $output"; false; }
  [[ "$output" != *"pre-existing parser gap"* ]] || { echo "extra count wrongly waived: $output"; false; }
}

@test "semgrep suppresses unchanged-line findings but keeps an identical finding added in a changed hunk" {
  # Pre-existing finding in an unchanged (shifted) line IS suppressed.
  printf 'def keep():\n    return ec.SECP256R1()\n' > "$PROJECT/unchanged.py"
  git -C "$PROJECT" add unchanged.py
  git -C "$PROJECT" commit -qm "seed unchanged finding"

  printf 'import os\n\ndef keep():\n    return ec.SECP256R1()\n# tail\n' > "$PROJECT/unchanged.py"
  git -C "$PROJECT" add unchanged.py
  git -C "$PROJECT" commit -qm "insert lines around unchanged finding"

  printf '%s\n' '{"results":[{"check_id":"crypto.weak-curve","path":"unchanged.py","start":{"line":2},"end":{"line":2},"extra":{"severity":"ERROR","message":"weak curve"}}],"errors":[],"paths":{"scanned":["unchanged.py"]}}' \
    > "$TEST_ROOT/semgrep.base.json"
  printf '%s\n' '{"results":[{"check_id":"crypto.weak-curve","path":"unchanged.py","start":{"line":4},"end":{"line":4},"extra":{"severity":"ERROR","message":"weak curve"}}],"errors":[],"paths":{"scanned":["unchanged.py"]}}' \
    > "$TEST_ROOT/semgrep.json"

  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  assert_mergeable
  [[ "$output" == *"semgrep: 1 finding(s) also present at base, not counted"* ]] || { echo "unchanged: $output"; false; }
  [[ "$output" != *"semgrep/crypto.weak-curve"* ]] || { echo "unchanged: $output"; false; }

  # Identical finding added in a changed hunk while an old copy is removed elsewhere is NOT suppressed.
  printf 'def old():\n    return ec.SECP256R1()\n\ndef target():\n    return None\n' > "$PROJECT/moved.py"
  git -C "$PROJECT" add moved.py
  git -C "$PROJECT" commit -qm "seed old finding copy"

  printf 'def old():\n    return None\n\ndef target():\n    return ec.SECP256R1()\n' > "$PROJECT/moved.py"
  git -C "$PROJECT" add moved.py
  git -C "$PROJECT" commit -qm "remove old copy and add identical finding in changed hunk"

  printf '%s\n' '{"results":[{"check_id":"crypto.weak-curve","path":"moved.py","start":{"line":2},"end":{"line":2},"extra":{"severity":"ERROR","message":"weak curve"}}],"errors":[],"paths":{"scanned":["moved.py"]}}' \
    > "$TEST_ROOT/semgrep.base.json"
  printf '%s\n' '{"results":[{"check_id":"crypto.weak-curve","path":"moved.py","start":{"line":5},"end":{"line":5},"extra":{"severity":"ERROR","message":"weak curve"}}],"errors":[],"paths":{"scanned":["moved.py"]}}' \
    > "$TEST_ROOT/semgrep.json"

  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  [ "$status" -eq 1 ] || { echo "moved rc=$status; $output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "moved: $output"; false; }
  [[ "$output" == *"semgrep/crypto.weak-curve"* ]] || { echo "moved: $output"; false; }
  [[ "$output" != *"also present at base, not counted"* ]] || { echo "moved wrongly suppressed: $output"; false; }
}

stub_hunk_diff() {
  local real_git
  real_git="$(readlink "$BIN/git")"
  rm "$BIN/git"
  cat > "$BIN/git" <<SH
#!/usr/bin/env bash
for arg in "\$@"; do
  if [ "\$arg" = "-U0" ]; then
    case "\${HUNK_FAIL_MODE:-error}" in
      error) exit 1 ;;
      truncated) printf 'diff --git a/changed.ts b/changed.ts\n'; exit 0 ;;
      mode) printf 'diff --git a/changed.ts b/changed.ts\nold mode 100644\nnew mode 100755\n'; exit 0 ;;
      binary) printf 'diff --git a/hunkfail.py b/hunkfail.py\nBinary files a/hunkfail.py and b/hunkfail.py differ\n'; exit 0 ;;
    esac
  fi
done
exec "$real_git" "\$@"
SH
  chmod +x "$BIN/git"
}

@test "semgrep suppresses nothing for a file when its diff hunk map cannot be computed" {
  printf 'def keep():\n    return ec.SECP256R1()\n' > "$PROJECT/hunkfail.py"
  git -C "$PROJECT" add hunkfail.py
  git -C "$PROJECT" commit -qm "seed finding for hunk failure test"

  printf 'def keep():\n    return ec.SECP256R1()\n# touched\n' > "$PROJECT/hunkfail.py"
  git -C "$PROJECT" add hunkfail.py
  git -C "$PROJECT" commit -qm "touch line below unchanged finding"

  printf '%s\n' '{"results":[{"check_id":"crypto.weak-curve","path":"hunkfail.py","start":{"line":2},"end":{"line":2},"extra":{"severity":"ERROR","message":"weak curve"}}],"errors":[],"paths":{"scanned":["hunkfail.py"]}}' \
    > "$TEST_ROOT/semgrep.base.json"
  cp "$TEST_ROOT/semgrep.base.json" "$TEST_ROOT/semgrep.json"

  stub_hunk_diff
  local mode
  for mode in error binary; do
    run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling HUNK_FAIL_MODE="$mode"
    [ "$status" -eq 1 ] || { echo "$mode: rc=$status; $output"; false; }
    [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$mode: $output"; false; }
    [[ "$output" == *"semgrep/crypto.weak-curve"* ]] || { echo "$mode: $output"; false; }
    [[ "$output" != *"also present at base, not counted"* ]] || { echo "$mode wrongly suppressed: $output"; false; }
  done
}

commit_ts_edit() {
  printf '%s\n' "${1:-export const changed  = true;}" > "$PROJECT/changed.ts"
  git -C "$PROJECT" add -A
  git -C "$PROJECT" commit -qm "seed changed.ts"
  commit_change ts
}

assert_parse_gap_blocked() {
  assert_blocked semgrep SAST
  [[ "$output" == *"JSON errors non-empty ($1)"* ]] || { echo "$output"; false; }
  [[ "$output" != *"pre-existing parser gap"* ]] || { echo "$output"; false; }
}

assert_demo_blocked() {
  [ "$status" -eq 1 ] || { echo "rc=$status; $output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* && "$output" == *"semgrep/demo"* ]] || { echo "$output"; false; }
  [[ "$output" != *"also present at base, not counted"* ]] || { echo "$output"; false; }
}

stub_demo_finding() {
  printf '{"results":[{"check_id":"demo","path":"changed.ts","start":{"line":%s},"end":{"line":%s},"extra":{"severity":"ERROR","message":"sample"}}],"errors":[],"paths":{"scanned":["changed.ts"]}}\n' \
    "${1:-1}" "${2:-1}" > "$TEST_ROOT/semgrep.json"
}

@test "semgrep A1 duplicate diagnostic encodings cannot cover a larger span" {
  commit_ts_edit
  cat > "$TEST_ROOT/semgrep.base.json" <<'JSON'
{"results":[],"paths":{"scanned":["changed.ts"]},"errors":[{"type":["PartialParsing",[{"path":"changed.ts","start":{"line":1,"col":1},"end":{"line":1,"col":3}}]],"path":"changed.ts","spans":[{"file":"changed.ts","start":{"line":1,"col":1},"end":{"line":1,"col":3}}]}]}
JSON
  cat > "$TEST_ROOT/semgrep.json" <<'JSON'
{"results":[],"paths":{"scanned":["changed.ts"]},"errors":[{"type":"PartialParsing","spans":[{"file":"changed.ts","start":{"line":1,"col":1},"end":{"line":1,"col":5}}]}]}
JSON
  run_diff
  assert_parse_gap_blocked PartialParsing
}

@test "semgrep A2 a missing head span cannot shrink a measured gap to zero" {
  commit_ts_edit
  printf '%s\n' '{"results":[],"paths":{"scanned":["changed.ts"]},"errors":[{"type":"Syntax error","path":"changed.ts","spans":[{"file":"changed.ts","start":{"line":1,"col":1},"end":{"line":1,"col":3}}]}]}' > "$TEST_ROOT/semgrep.base.json"
  printf '%s\n' '{"results":[],"paths":{"scanned":["changed.ts"]},"errors":[{"type":"Syntax error","path":"changed.ts"}]}' > "$TEST_ROOT/semgrep.json"
  run_diff
  assert_parse_gap_blocked 'Syntax error'
}

@test "semgrep A3 a header-only diff cannot prove a line unchanged" {
  commit_ts_edit
  stub_demo_finding
  cp "$TEST_ROOT/semgrep.json" "$TEST_ROOT/semgrep.base.json"
  stub_hunk_diff
  run_diff HUNK_FAIL_MODE=truncated
  assert_demo_blocked
  run_diff HUNK_FAIL_MODE=mode
  assert_demo_blocked
}

audit_demo_line() {
  cat > "$PROJECT/audits/2026-01-01-baseline-project.json" <<JSON
{"schema":"security-gate.baseline.v2","profile":"web-next","complete":true,
 "engines":{"semgrep":{"status":"ok","exit":0},"osv-scanner":{"status":"ok","exit":0},"gitleaks":{"status":"ok","exit":0}},
 "findings":[{"tool":"semgrep","rule":"demo","file":"changed.ts","line":$1}],"historical_findings":[]}
JSON
  cp "$TEST_ROOT/semgrep.json" "$TEST_ROOT/semgrep.base.json"
}

commit_demo_pair() {
  printf '%s\n' "$1" > "$PROJECT/changed.ts"
  git -C "$PROJECT" add -A
  git -C "$PROJECT" commit -qm "seed demo"
  printf '%s\n' "$2" > "$PROJECT/changed.ts"
  git -C "$PROJECT" commit -qam "edit demo"
}

@test "semgrep A4 an edited interior line invalidates a multiline audit match" {
  audit_demo_line 1
  commit_demo_pair $'export function f() {\n  return safe();\n}' $'export function f() {\n  return evil();\n}'
  stub_demo_finding 1 3
  run_diff
  assert_demo_blocked
}

@test "semgrep A4 shifting onto a deleted line cannot inherit its audit entry" {
  audit_demo_line 2
  commit_demo_pair $'sink(x);\nconst old = 2;' $'const x = req.query.q;\nsink(x);'
  stub_demo_finding 2 2
  run_diff
  assert_demo_blocked
}

@test "semgrep A4 normalized text cannot hide a changed final line from the base comparison" {
  commit_demo_pair $'if (ready) {\n  sink(x);\n}' $'if (ready) {\nsink(x);\n}'
  stub_demo_finding 1 2
  cp "$TEST_ROOT/semgrep.json" "$TEST_ROOT/semgrep.base.json"
  run_diff
  assert_demo_blocked
}

@test "semgrep A4 equal normalized text must also match the mapped end line" {
  commit_demo_pair $'sink(x);\n\n// before' $'sink(x);\n\n// after'
  stub_demo_finding 1 1
  cp "$TEST_ROOT/semgrep.json" "$TEST_ROOT/semgrep.base.json"
  stub_demo_finding 1 2
  run_diff
  assert_demo_blocked
}

@test "semgrep A4 an audit entry cannot hide a changed-line finding with a clean range base" {
  audit_demo_line 1
  commit_ts_edit 'export const changed = false;'
  stub_demo_finding
  run_diff
  [[ "$output" == *"complete — 2026-01-01-baseline-project.json"* ]] || { echo "$output"; false; }
  assert_demo_blocked

  # Even an unchanged line cannot override a clean range-base scan.
  echo '// unrelated' >> "$PROJECT/changed.ts"
  git -C "$PROJECT" commit -qam "touch unrelated line"
  run_diff
  assert_demo_blocked

  # A matching finding at the range base still counts with a valid map.
  cp "$TEST_ROOT/semgrep.json" "$TEST_ROOT/semgrep.base.json"
  run_diff
  assert_mergeable
  [[ "$output" == *"1 finding(s) also present at base"* ]] || false
  stub_hunk_diff
  run_diff HUNK_FAIL_MODE=error
  assert_demo_blocked
}

@test "semgrep A5 an equal-sized replacement parser gap is new" {
  printf 'x = 1\nthis is !! bad\nprint(3)\n' > "$PROJECT/a.py"
  git -C "$PROJECT" add a.py
  git -C "$PROJECT" commit -qm "seed Python parser gap"
  printf 'x = 1\nprint(2)\nprint(3)\nthat is $$ bad\n' > "$PROJECT/a.py"
  git -C "$PROJECT" commit -qam "replace parser gap"
  printf '%s\n' '{"results":[],"paths":{"scanned":["a.py"]},"errors":[{"type":["PartialParsing",[{"path":"a.py","start":{"line":2,"col":9},"end":{"line":2,"col":11}}]]}]}' > "$TEST_ROOT/semgrep.base.json"
  printf '%s\n' '{"results":[],"paths":{"scanned":["a.py"]},"errors":[{"type":["PartialParsing",[{"path":"a.py","start":{"line":4,"col":9},"end":{"line":4,"col":11}}]]}]}' > "$TEST_ROOT/semgrep.json"
  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  assert_parse_gap_blocked PartialParsing
}

@test "semgrep A1 compares both encodings once and rejects contradictory spans" {
  commit_change ts
  echo '// unrelated' >> "$PROJECT/changed.ts"
  git -C "$PROJECT" commit -qam "touch unrelated line"
  local span other
  span='{"path":"changed.ts","start":{"line":1,"col":1},"end":{"line":1,"col":3}}'
  other='{"file":"changed.ts","start":{"line":1,"col":4},"end":{"line":1,"col":6}}'
  printf '{"results":[],"paths":{"scanned":["changed.ts"]},"errors":[{"type":["PartialParsing",[%s]]}]}\n' "$span" > "$TEST_ROOT/semgrep.base.json"
  printf '{"results":[],"paths":{"scanned":["changed.ts"]},"errors":[{"type":["PartialParsing",[%s]],"spans":[%s]}]}\n' "$span" "$span" > "$TEST_ROOT/semgrep.json"
  run_diff
  assert_mergeable
  [[ "$output" == *"pre-existing parser gap"* ]] || false
  # A different interval on that same unchanged line is still a new gap.
  printf '{"results":[],"paths":{"scanned":["changed.ts"]},"errors":[{"type":"PartialParsing","spans":[%s]}]}\n' "$other" > "$TEST_ROOT/semgrep.json"
  run_diff
  assert_parse_gap_blocked PartialParsing
  # Even a matching interval cannot be trusted if the base encodings disagree.
  printf '{"results":[],"paths":{"scanned":["changed.ts"]},"errors":[{"type":["PartialParsing",[%s]],"spans":[%s]}]}\n' "$span" "$other" > "$TEST_ROOT/semgrep.base.json"
  run_diff
  assert_parse_gap_blocked PartialParsing
}

@test "semgrep A2 unlocated diagnostics on both sides are not evidence of an unchanged gap" {
  commit_change ts
  echo '// unrelated' >> "$PROJECT/changed.ts"
  git -C "$PROJECT" commit -qam "touch unrelated line"
  printf '%s\n' '{"results":[],"paths":{"scanned":["changed.ts"]},"errors":[{"type":"Syntax error","path":"changed.ts"}]}' > "$TEST_ROOT/semgrep.json"
  run_diff
  assert_parse_gap_blocked 'Syntax error'
}

@test "semgrep A3 a real mode-only change preserves unchanged findings" {
  commit_change ts
  git -C "$PROJECT" update-index --chmod=+x changed.ts
  git -C "$PROJECT" commit -qm "change only executable bit"
  stub_demo_finding
  run_diff
  assert_mergeable
  [[ "$output" == *"1 finding(s) also present at base, not counted"* ]] || { echo "$output"; false; }
  stub_hunk_diff
  run_diff HUNK_FAIL_MODE=truncated
  assert_demo_blocked
}

@test "semgrep A5 every line of a multiline gap must map to contiguous unchanged lines" {
  printf 'start\nold\nend\n' > "$PROJECT/changed.ts"
  git -C "$PROJECT" add changed.ts
  git -C "$PROJECT" commit -qm "seed multiline parser gap"
  printf 'start\nnew\nend\n' > "$PROJECT/changed.ts"
  git -C "$PROJECT" commit -qam "edit middle of parser gap"
  printf '%s\n' '{"results":[],"paths":{"scanned":["changed.ts"]},"errors":[{"type":"Syntax error","path":"changed.ts","spans":[{"start":{"line":1},"end":{"line":3}}]}]}' > "$TEST_ROOT/semgrep.json"
  run_diff
  assert_parse_gap_blocked 'Syntax error'
}

@test "semgrep Timeout error prints the timed-out file paths" {
  mkdir -p "$PROJECT/src"
  printf 'export const a = 1;\n' > "$PROJECT/src/slow-one.ts"
  printf 'export const b = 2;\n' > "$PROJECT/src/slow-two.ts"
  git -C "$PROJECT" add -A
  git -C "$PROJECT" commit -qm "add slow files"
  printf '{"results":[],"errors":[{"type":"Timeout","path":"src/slow-one.ts"},{"type":"Timeout","path":"%s/src/slow-two.ts"}],"paths":{"scanned":["src/slow-one.ts","src/slow-two.ts"]}}\n' "$PROJECT" > "$TEST_ROOT/semgrep.json"
  run_diff
  assert_blocked semgrep SAST
  [[ "$output" == *"JSON errors non-empty (Timeout)"* ]] || { echo "$output"; false; }
  [[ "$output" == *'Timeout at "src/slow-one.ts"'* ]] || { echo "$output"; false; }
  [[ "$output" == *'Timeout at "src/slow-two.ts"'* ]] || { echo "$output"; false; }
}

seed_touched_python_n() {
  local count="$1" i
  for ((i = 1; i <= count; i++)); do
    printf 'curve_%s = 1\n' "$i" > "$PROJECT/f$i.py"
  done
  git -C "$PROJECT" add -A
  git -C "$PROJECT" commit -qm "seed $count base files"
  for ((i = 1; i <= count; i++)); do
    printf 'curve_%s = 1\n# touched\n' "$i" > "$PROJECT/f$i.py"
  done
  git -C "$PROJECT" add -A
  git -C "$PROJECT" commit -qm "touch $count files"
  rm -f "$TEST_ROOT/semgrep.base.args"
}

write_n_semgrep_json() {
  local count="$1" out="$2" mode="${3:-clean}"
  python3 - "$count" "$out" "$mode" <<'PY'
import json, sys
count, out, mode = int(sys.argv[1]), sys.argv[2], sys.argv[3]
scanned = [f"f{i}.py" for i in range(1, count + 1)]
results = []
errors = []
if mode == "finding":
    results.append({
        "check_id": "r.x", "path": "f1.py",
        "start": {"line": 1}, "end": {"line": 1},
        "extra": {"severity": "ERROR", "message": "weak"},
    })
elif mode == "timeout":
    errors.append({"type": "Timeout", "path": "f1.py"})
with open(out, "w") as fh:
    json.dump({"results": results, "errors": errors, "paths": {"scanned": scanned}}, fh)
PY
}

assert_pids_dead() {
  local pid_file="$1" pid
  [ -s "$pid_file" ] || { echo "missing pid file: $pid_file"; return 1; }
  while IFS= read -r pid; do
    [ -n "$pid" ] || continue
    if kill -0 "$pid" 2>/dev/null; then
      echo "process still alive: $pid"
      return 1
    fi
  done < "$pid_file"
}

cleanup_recorded_pids() {
  local f pid
  for f in "$@"; do
    [ -f "$f" ] || continue
    while IFS= read -r pid; do
      [ -n "$pid" ] || continue
      kill -KILL "$pid" 2>/dev/null || true
    done < "$f"
  done
}

@test "small range: eight files starts base beside head and stops unused base cleanly" {
  seed_touched_python_n 8
  write_n_semgrep_json 8 "$TEST_ROOT/semgrep.json" finding
  cp "$TEST_ROOT/semgrep.json" "$TEST_ROOT/semgrep.base.json"

  rm -f "$BIN/semgrep"
  mkdir -p "$BIN/.inner"
  ln -sf ../scanner "$BIN/.inner/semgrep"
  cat > "$BIN/semgrep" <<'SH'
#!/usr/bin/env bash
if [ "${PWD##*/}" = base-tree ]; then
  : > "$SCANNER_FIXTURES/base.started"
else
  python3 - "$SCANNER_FIXTURES/base.started" "$SCANNER_FIXTURES/overlapped" <<'PY'
import os, sys, time
marker, out = sys.argv[1:3]
deadline = time.monotonic() + 3.0
while time.monotonic() < deadline:
    if os.path.exists(marker):
        open(out, "w").close()
        break
    time.sleep(0.02)
PY
fi
exec "$(dirname "$0")/.inner/semgrep" "$@"
SH
  chmod +x "$BIN/semgrep"

  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  assert_mergeable
  [ -f "$TEST_ROOT/overlapped" ] || { echo "base did not start beside head on 8 files: $output"; false; }
  [[ "$output" == *"semgrep: 1 finding(s) also present at base, not counted"* ]] || { echo "$output"; false; }
  for i in 1 2 3 4 5 6 7 8; do
    grep -Fxq "f$i.py" "$TEST_ROOT/semgrep.base.args" || { cat "$TEST_ROOT/semgrep.base.args"; false; }
  done

  # When the head scan is clean, the running base scan and its children are
  # stopped cleanly and no temporary work folder is left behind.
  write_n_semgrep_json 8 "$TEST_ROOT/semgrep.json" clean
  rm -f "$TEST_ROOT/base.started" "$TEST_ROOT/base.pids" "$TEST_ROOT/base.work"
  cat > "$BIN/semgrep" <<'SH'
#!/usr/bin/env bash
if [ "${PWD##*/}" = base-tree ]; then
  printf '%s\n' "$PWD" > "$SCANNER_FIXTURES/base.work"
  python3 -c 'import signal; signal.alarm(20); signal.pause()' &
  child=$!
  printf '%s\n%s\n' "$$" "$child" > "$SCANNER_FIXTURES/base.pids"
  : > "$SCANNER_FIXTURES/base.started"
  wait "$child"
  exit 0
else
  python3 - "$SCANNER_FIXTURES/base.started" <<'PY'
import os, sys, time
deadline = time.monotonic() + 3.0
while time.monotonic() < deadline and not os.path.exists(sys.argv[1]):
    time.sleep(0.02)
PY
  exec "$(dirname "$0")/.inner/semgrep" "$@"
fi
SH
  chmod +x "$BIN/semgrep"

  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  local check_rc=0
  if [ "$status" -ne 0 ] || [[ "$output" != *"Overall: MERGEABLE"* ]] \
     || [ ! -f "$TEST_ROOT/base.started" ] \
     || [[ "$output" == *"base comparison unavailable"* ]]; then
    check_rc=1
  fi
  if [ "$check_rc" -eq 0 ] && ! assert_pids_dead "$TEST_ROOT/base.pids"; then
    check_rc=1
  fi
  if [ "$check_rc" -eq 0 ]; then
    local base_tree work_dir
    base_tree="$(cat "$TEST_ROOT/base.work")"
    work_dir="$(dirname "$base_tree")"
    if [ -e "$base_tree" ] || [ -e "$work_dir" ]; then
      echo "leftover temp dir: $work_dir"
      check_rc=1
    fi
  fi
  cleanup_recorded_pids "$TEST_ROOT/base.pids"
  [ "$check_rc" -eq 0 ] || { echo "rc=$status; $output"; false; }
}

@test "small range: nine files keeps head-first behaviour" {
  seed_touched_python_n 9
  write_n_semgrep_json 9 "$TEST_ROOT/semgrep.json" clean
  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  assert_mergeable
  [ ! -f "$TEST_ROOT/semgrep.base.args" ] || { echo "base started on 9 clean files"; false; }
  [[ "$output" == *"base -s,"* ]] || { echo "$output"; false; }

  # With a head finding on 9 files, the base scan runs AFTER the head scan, not beside it.
  write_n_semgrep_json 9 "$TEST_ROOT/semgrep.json" finding
  cp "$TEST_ROOT/semgrep.json" "$TEST_ROOT/semgrep.base.json"
  rm -f "$BIN/semgrep"
  mkdir -p "$BIN/.inner"
  ln -sf ../scanner "$BIN/.inner/semgrep"
  cat > "$BIN/semgrep" <<'SH'
#!/usr/bin/env bash
if [ "${PWD##*/}" = base-tree ]; then
  [ -f "$SCANNER_FIXTURES/head.done" ] || : > "$SCANNER_FIXTURES/base.ran.early"
  exec "$(dirname "$0")/.inner/semgrep" "$@"
else
  python3 -c 'import time; time.sleep(0.15)'
  : > "$SCANNER_FIXTURES/head.done"
  exec "$(dirname "$0")/.inner/semgrep" "$@"
fi
SH
  chmod +x "$BIN/semgrep"

  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  assert_mergeable
  [ ! -f "$TEST_ROOT/base.ran.early" ] || { echo "base ran beside head on 9 files"; false; }
  [ -f "$TEST_ROOT/semgrep.base.args" ] || { echo "base did not run for 9-file finding"; false; }
  for i in 1 2 3 4 5 6 7 8 9; do
    grep -Fxq "f$i.py" "$TEST_ROOT/semgrep.base.args" || { cat "$TEST_ROOT/semgrep.base.args"; false; }
  done
  [[ "$output" == *"semgrep: 1 finding(s) also present at base, not counted"* ]] || { echo "$output"; false; }
}

@test "small range: parallel base failure fails closed on findings and stays clean on clean head" {
  seed_touched_python_n 8
  write_n_semgrep_json 8 "$TEST_ROOT/semgrep.json" finding
  cp "$TEST_ROOT/semgrep.json" "$TEST_ROOT/semgrep.base.json"

  local bmode
  for bmode in crash missing malformed; do
    run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling SEMGREP_BASE_MODE="$bmode"
    [ "$status" -eq 1 ] || { echo "$bmode: rc=$status; $output"; false; }
    [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$bmode: $output"; false; }
    [[ "$output" == *"semgrep/r.x"* ]] || { echo "$bmode: $output"; false; }
    [[ "$output" == *"semgrep: base comparison unavailable; pre-existing findings not filtered"* ]] \
      || { echo "$bmode: $output"; false; }
  done

  # Clean head with crashing parallel base keeps the 1.10.0 MERGEABLE verdict.
  write_n_semgrep_json 8 "$TEST_ROOT/semgrep.json" clean
  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling SEMGREP_BASE_MODE=crash
  assert_mergeable

  # Crashing head stops a still-running parallel base scan cleanly.
  rm -f "$BIN/semgrep"
  mkdir -p "$BIN/.inner"
  ln -sf ../scanner "$BIN/.inner/semgrep"
  cat > "$BIN/semgrep" <<'SH'
#!/usr/bin/env bash
if [ "${PWD##*/}" = base-tree ]; then
  printf '%s\n' "$PWD" > "$SCANNER_FIXTURES/base.work"
  python3 -c 'import signal; signal.alarm(20); signal.pause()' &
  child=$!
  printf '%s\n%s\n' "$$" "$child" > "$SCANNER_FIXTURES/base.pids"
  : > "$SCANNER_FIXTURES/base.started"
  wait "$child"
  exit 0
else
  python3 - "$SCANNER_FIXTURES/base.started" <<'PY'
import os, sys, time
deadline = time.monotonic() + 3.0
while time.monotonic() < deadline and not os.path.exists(sys.argv[1]):
    time.sleep(0.02)
PY
  exit 2
fi
SH
  chmod +x "$BIN/semgrep"

  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  local check_rc=0
  if [ "$status" -ne 1 ] || [[ "$output" != *"semgrep did not complete: scanner exit 2"* ]] \
     || [ ! -f "$TEST_ROOT/base.started" ]; then
    check_rc=1
  fi
  if [ "$check_rc" -eq 0 ] && ! assert_pids_dead "$TEST_ROOT/base.pids"; then
    check_rc=1
  fi
  if [ "$check_rc" -eq 0 ]; then
    local base_tree work_dir
    base_tree="$(cat "$TEST_ROOT/base.work")"
    work_dir="$(dirname "$base_tree")"
    [ ! -e "$work_dir" ] || { echo "leftover temp dir: $work_dir"; check_rc=1; }
  fi
  cleanup_recorded_pids "$TEST_ROOT/base.pids"
  [ "$check_rc" -eq 0 ] || { echo "rc=$status; $output"; false; }
}

@test "small range: timeout in head waits for parallel base before rescan, and timeout in base fails closed" {
  seed_touched_python_n 2

  # Head times out on f1.py; parallel base finishes with a pre-existing finding;
  # rescan waits for the parallel base scan and finds the same pre-existing finding.
  write_n_semgrep_json 2 "$TEST_ROOT/semgrep.json" timeout
  write_n_semgrep_json 2 "$TEST_ROOT/semgrep.rescan.json" finding
  write_n_semgrep_json 2 "$TEST_ROOT/semgrep.base.json" finding

  rm -f "$BIN/semgrep"
  mkdir -p "$BIN/.inner"
  ln -sf ../scanner "$BIN/.inner/semgrep"
  cat > "$BIN/semgrep" <<'SH'
#!/usr/bin/env bash
if [ "${PWD##*/}" = base-tree ]; then
  : > "$SCANNER_FIXTURES/base.started"
  python3 -c 'import time; time.sleep(0.3)'
  : > "$SCANNER_FIXTURES/base.finished"
  exec "$(dirname "$0")/.inner/semgrep" "$@"
fi
case " $* " in *" --timeout-threshold 1 "*)
  [ -f "$SCANNER_FIXTURES/base.finished" ] || : > "$SCANNER_FIXTURES/rescan.crowded"
  exec "$(dirname "$0")/.inner/semgrep" "$@" ;;
esac
python3 - "$SCANNER_FIXTURES/base.started" "$SCANNER_FIXTURES/overlapped" <<'PY'
import os, sys, time
deadline = time.monotonic() + 3.0
while time.monotonic() < deadline:
    if os.path.exists(sys.argv[1]):
        open(sys.argv[2], "w").close()
        break
    time.sleep(0.02)
PY
exec "$(dirname "$0")/.inner/semgrep" "$@"
SH
  chmod +x "$BIN/semgrep"

  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  assert_mergeable
  [ -f "$TEST_ROOT/overlapped" ] || { echo "base did not start beside head: $output"; false; }
  [ -f "$TEST_ROOT/semgrep.rescan.count" ] || { echo "rescan did not run: $output"; false; }
  [ ! -f "$TEST_ROOT/rescan.crowded" ] || { echo "rescan started before parallel base finished"; false; }
  [[ "$output" == *"completed on rescan: 1"* ]] || { echo "$output"; false; }
  [[ "$output" == *"semgrep: 1 finding(s) also present at base, not counted"* ]] || { echo "$output"; false; }

  # Restore standard scanner symlink for the remaining timeout cases.
  rm -f "$BIN/semgrep"
  ln -s scanner "$BIN/semgrep"

  # Head timeout + rescan still timing out -> BLOCKED with Timeout.
  write_n_semgrep_json 2 "$TEST_ROOT/semgrep.rescan.json" timeout
  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  assert_blocked semgrep SAST
  [[ "$output" == *'Timeout at "f1.py"'* ]] || { echo "$output"; false; }

  # Base timeout while head has a finding -> fails closed, finding not suppressed.
  write_n_semgrep_json 2 "$TEST_ROOT/semgrep.json" finding
  printf '%s\n' '{"results":[{"check_id":"r.x","path":"f1.py","start":{"line":1},"end":{"line":1},"extra":{"severity":"ERROR","message":"weak"}}],"errors":[{"type":"Timeout","path":"f2.py"}],"paths":{"scanned":["f1.py","f2.py"]}}' \
    > "$TEST_ROOT/semgrep.base.json"
  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  [ "$status" -eq 1 ] || { echo "rc=$status; $output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }
  [[ "$output" == *"semgrep/r.x"* ]] || { echo "$output"; false; }
  [[ "$output" == *"semgrep: base comparison unavailable; pre-existing findings not filtered"* ]] \
    || { echo "$output"; false; }

  # Base timeout while head is clean -> MERGEABLE.
  write_n_semgrep_json 2 "$TEST_ROOT/semgrep.json" clean
  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  assert_mergeable
}

@test "small range: interrupt stops head and base scans cleanly and removes temp folder" {
  seed_touched_python_n 2
  rm -f "$BIN/semgrep"
  cat > "$BIN/semgrep" <<'SH'
#!/usr/bin/env bash
python3 -c 'import signal; signal.alarm(20); signal.pause()' &
child=$!
if [ "${PWD##*/}" = base-tree ]; then
  printf '%s\n' "$PWD" > "$SCANNER_FIXTURES/base.work"
  printf '%s\n%s\n' "$$" "$child" > "$SCANNER_FIXTURES/base.pids"
  : > "$SCANNER_FIXTURES/base.started"
else
  printf '%s\n%s\n' "$$" "$child" > "$SCANNER_FIXTURES/head.pids"
  : > "$SCANNER_FIXTURES/head.started"
fi
wait "$child"
exit 0
SH
  chmod +x "$BIN/semgrep"

  local sig
  for sig in INT TERM; do
    rm -f "$TEST_ROOT/base.started" "$TEST_ROOT/head.started" \
          "$TEST_ROOT/base.pids" "$TEST_ROOT/head.pids" "$TEST_ROOT/base.work"
    local result
    result="$(python3 - "$sig" "$BIN" "$PROJECT" "$SCRIPT_ROOT/scripts/run-diff.sh" "$TEST_ROOT" <<'PY'
import os, signal, subprocess, sys, time
sig_name, bin_dir, project, script, root = sys.argv[1:6]
sig = getattr(signal, "SIG" + sig_name)
env = dict(os.environ)
env["PATH"] = bin_dir
env["SECURITY_GATE_STACK_PROFILE"] = "shell-tooling"
env["SECURITY_GATE_PROJECT_NAME"] = "project"
p = subprocess.Popen(
    ["bash", script, project, "--range=HEAD~1..HEAD", "--no-llm"],
    env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
)
head_m = os.path.join(root, "head.started")
base_m = os.path.join(root, "base.started")
deadline = time.monotonic() + 5.0
while time.monotonic() < deadline:
    if os.path.exists(head_m) and os.path.exists(base_m):
        break
    if p.poll() is not None:
        break
    time.sleep(0.02)
started = os.path.exists(head_m) and os.path.exists(base_m)
if not started:
    p.kill()
    p.wait()
    print(f"not-started head={os.path.exists(head_m)} base={os.path.exists(base_m)}")
    sys.exit(0)
t0 = time.monotonic()
p.send_signal(sig)
try:
    rc = p.wait(timeout=5.0)
    dt = time.monotonic() - t0
    print(f"exited rc={rc} dt={dt:.2f}")
except subprocess.TimeoutExpired:
    p.kill()
    p.wait()
    print("timeout")
PY
)"
    local check_rc=0
    case "$result" in
      exited\ rc=*) ;;
      *) echo "$sig: $result"; check_rc=1 ;;
    esac
    if [ "$check_rc" -eq 0 ]; then
      assert_pids_dead "$TEST_ROOT/head.pids" || check_rc=1
      assert_pids_dead "$TEST_ROOT/base.pids" || check_rc=1
      local base_tree work_dir
      base_tree="$(cat "$TEST_ROOT/base.work")"
      work_dir="$(dirname "$base_tree")"
      if [ -e "$base_tree" ] || [ -e "$work_dir" ]; then
        echo "$sig: leftover temp dir $work_dir"
        check_rc=1
      fi
    fi
    cleanup_recorded_pids "$TEST_ROOT/head.pids" "$TEST_ROOT/base.pids"
    [ -z "${work_dir:-}" ] || [ ! -e "$work_dir" ] || rm -rf "$work_dir"
    [ "$check_rc" -eq 0 ] || false
  done
}

seed_four_live_jobs() {
  printf 'x = 1\n' > "$PROJECT/f1.py"
  printf '#!/usr/bin/env bash\necho ok\n' > "$PROJECT/s1.sh"
  git -C "$PROJECT" add -A
  git -C "$PROJECT" commit -qm "seed py and sh base"
  printf 'x = 1\n# touched\n' > "$PROJECT/f1.py"
  printf '#!/usr/bin/env bash\necho ok\n# touched\n' > "$PROJECT/s1.sh"
  git -C "$PROJECT" add -A
  git -C "$PROJECT" commit -qm "touch py and sh"
  rm -f "$TEST_ROOT/semgrep.base.args"
}

install_four_live_scanners() {
  cat > "$BIN/live-scanner.py" <<'PY'
import os, signal, subprocess, sys, time

role = sys.argv[1]
root = os.environ["SCANNER_FIXTURES"]
slow_roles = set(os.environ.get("SLOW_TERM_ROLES", "").split())
ignore_roles = set(os.environ.get("IGNORE_TERM_ROLES", "").split())

if role == "base":
    with open(os.path.join(root, "base.work"), "w") as fh:
        fh.write(os.getcwd() + "\n")

started = os.path.join(root, f"{role}.started")
pids_p = os.path.join(root, f"{role}.pids")
ready_code = (
    f"with open({pids_p!r}, 'w') as fh:\n"
    f"    fh.write(f'{{os.getppid()}}\\n{{os.getpid()}}\\n')\n"
    f"open({started!r}, 'w').close()\n"
)
if role in ignore_roles:
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    child_code = (
        f"import os, signal\n"
        f"signal.signal(signal.SIGTERM, signal.SIG_IGN)\n"
        f"{ready_code}"
        f"signal.alarm(30)\n"
        f"signal.pause()\n"
    )
elif role in slow_roles:
    term_seen = os.path.join(root, f"{role}.term_seen")
    term_done = os.path.join(root, f"{role}.term_done")
    child_code = (
        f"import os, signal, sys, time\n"
        f"def h(s, f):\n"
        f"    open({term_seen!r}, 'w').close()\n"
        f"    time.sleep(0.35)\n"
        f"    open({term_done!r}, 'w').close()\n"
        f"    sys.exit(0)\n"
        f"signal.signal(signal.SIGTERM, h)\n"
        f"{ready_code}"
        f"signal.alarm(30)\n"
        f"signal.pause()\n"
    )
    signal.signal(signal.SIGTERM, lambda s, f: None)
else:
    child_code = (
        f"import os, signal\n"
        f"{ready_code}"
        f"signal.alarm(30)\n"
        f"signal.pause()\n"
    )

child = subprocess.Popen([sys.executable, "-c", child_code])
signal.alarm(30)
child.wait()
PY

  rm -f "$BIN/semgrep" "$BIN/shellcheck" "$BIN/gitleaks"
  cat > "$BIN/semgrep" <<'SH'
#!/usr/bin/env bash
role="head"
[ "${PWD##*/}" != base-tree ] || role="base"
exec python3 "$(dirname "$0")/live-scanner.py" "$role"
SH
  cat > "$BIN/shellcheck" <<'SH'
#!/usr/bin/env bash
exec python3 "$(dirname "$0")/live-scanner.py" shellcheck
SH
  cat > "$BIN/gitleaks" <<'SH'
#!/usr/bin/env bash
exec python3 "$(dirname "$0")/live-scanner.py" gitleaks
SH
  chmod +x "$BIN/semgrep" "$BIN/shellcheck" "$BIN/gitleaks"
}

cleanup_four_live_jobs() {
  cleanup_recorded_pids \
    "$TEST_ROOT/head.pids" "$TEST_ROOT/base.pids" \
    "$TEST_ROOT/shellcheck.pids" "$TEST_ROOT/gitleaks.pids"
  if [ -f "$TEST_ROOT/base.work" ]; then
    local work_dir
    work_dir="$(dirname "$(cat "$TEST_ROOT/base.work")")"
    [ -z "$work_dir" ] || [ ! -e "$work_dir" ] || rm -rf "$work_dir"
  fi
}

@test "small range: stopping four live jobs finishes well under one second" {
  seed_four_live_jobs
  install_four_live_scanners

  local sig
  for sig in INT TERM; do
    rm -f "$TEST_ROOT"/*.started "$TEST_ROOT"/*.pids "$TEST_ROOT/base.work"
    local result
    result="$(python3 - "$sig" "$BIN" "$PROJECT" "$SCRIPT_ROOT/scripts/run-diff.sh" "$TEST_ROOT" <<'PY'
import os, signal, subprocess, sys, time
sig_name, bin_dir, project, script, root = sys.argv[1:6]
sig = getattr(signal, "SIG" + sig_name)
env = dict(os.environ)
env["PATH"] = bin_dir
env["SECURITY_GATE_STACK_PROFILE"] = "shell-tooling"
env["SECURITY_GATE_PROJECT_NAME"] = "project"
p = subprocess.Popen(
    ["bash", script, project, "--range=HEAD~1..HEAD", "--no-llm"],
    env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
)
roles = ("head", "base", "shellcheck", "gitleaks")
deadline = time.monotonic() + 10.0
while time.monotonic() < deadline:
    if all(os.path.exists(os.path.join(root, f"{r}.started")) for r in roles):
        break
    if p.poll() is not None:
        break
    time.sleep(0.02)
if not all(os.path.exists(os.path.join(root, f"{r}.started")) for r in roles):
    p.kill()
    p.wait()
    seen = {r: os.path.exists(os.path.join(root, f"{r}.started")) for r in roles}
    print(f"not-started {seen}")
    sys.exit(0)
t0 = time.monotonic()
p.send_signal(sig)
try:
    rc = p.wait(timeout=10.0)
    dt = time.monotonic() - t0
    print(f"exited rc={rc} expected={-sig} dt={dt:.3f}")
except subprocess.TimeoutExpired:
    p.kill()
    p.wait()
    print("timeout")
PY
)"
    local check_rc=0
    case "$result" in
      exited\ rc=*)
        local ok
        ok="$(python3 - "$result" <<'PY'
import re, sys
m = re.match(r"exited rc=(-?\d+) expected=(-?\d+) dt=([0-9.]+)", sys.argv[1])
if not m:
    print("bad-format")
else:
    rc, exp, dt = int(m.group(1)), int(m.group(2)), float(m.group(3))
    errs = []
    if rc != exp:
        errs.append(f"rc={rc}!=expected={exp}")
    if dt >= 0.8:
        errs.append(f"dt={dt:.3f}s>=0.8s")
    print("OK" if not errs else " ".join(errs))
PY
)"
        [ "$ok" = OK ] || { echo "$sig: $ok ($result)"; check_rc=1; } ;;
      *) echo "$sig: $result"; check_rc=1 ;;
    esac
    if [ "$check_rc" -eq 0 ]; then
      local r
      for r in head base shellcheck gitleaks; do
        assert_pids_dead "$TEST_ROOT/$r.pids" || check_rc=1
      done
      local work_dir
      work_dir="$(dirname "$(cat "$TEST_ROOT/base.work")")"
      [ ! -e "$work_dir" ] || { echo "$sig: leftover temp dir $work_dir"; check_rc=1; }
    fi
    cleanup_four_live_jobs
    [ "$check_rc" -eq 0 ] || false
  done
}

@test "small range: pressing Ctrl-C twice leaves no process and no temp folder" {
  seed_four_live_jobs
  install_four_live_scanners

  local result
  result="$(python3 - "$BIN" "$PROJECT" "$SCRIPT_ROOT/scripts/run-diff.sh" "$TEST_ROOT" <<'PY'
import fcntl, os, pty, select, signal, subprocess, sys, termios, time
bin_dir, project, script, root = sys.argv[1:5]
env = dict(os.environ)
env["PATH"] = bin_dir
env["SECURITY_GATE_STACK_PROFILE"] = "shell-tooling"
env["SECURITY_GATE_PROJECT_NAME"] = "project"
env["SLOW_TERM_ROLES"] = "head"
master, slave = pty.openpty()
def setup_ctty():
    os.setsid()
    fcntl.ioctl(0, termios.TIOCSCTTY, 0)
p = subprocess.Popen(
    ["bash", script, project, "--range=HEAD~1..HEAD", "--no-llm"],
    env=env, stdin=slave, stdout=slave, stderr=slave, preexec_fn=setup_ctty,
)
os.close(slave)
roles = ("head", "base", "shellcheck", "gitleaks")
deadline = time.monotonic() + 10.0
while time.monotonic() < deadline:
    if all(os.path.exists(os.path.join(root, f"{r}.started")) for r in roles):
        break
    if p.poll() is not None:
        break
    time.sleep(0.02)
if not all(os.path.exists(os.path.join(root, f"{r}.started")) for r in roles):
    p.kill()
    p.wait()
    os.close(master)
    print("not-started")
    sys.exit(0)
os.write(master, b"\x03")
seen_path = os.path.join(root, "head.term_seen")
deadline = time.monotonic() + 2.0
while time.monotonic() < deadline and not os.path.exists(seen_path):
    if p.poll() is not None:
        break
    time.sleep(0.01)
os.write(master, b"\x03")
deadline = time.monotonic() + 6.0
while time.monotonic() < deadline:
    r, _, _ = select.select([master], [], [], 0.05)
    if r:
        try:
            if not os.read(master, 4096):
                break
        except OSError:
            break
    if p.poll() is not None:
        break
os.close(master)
if p.poll() is None:
    p.kill()
    rc = p.wait()
    print("timeout")
else:
    rc = p.wait()
    print(f"exited rc={rc} seen={os.path.exists(seen_path)} done={os.path.exists(os.path.join(root, 'head.term_done'))}")
PY
)"
  local check_rc=0
  case "$result" in
    "exited rc=-2 seen=True done=True") ;;
    *) echo "double Ctrl-C: $result"; check_rc=1 ;;
  esac
  local r
  for r in head base shellcheck gitleaks; do
    assert_pids_dead "$TEST_ROOT/$r.pids" || check_rc=1
  done
  if [ -f "$TEST_ROOT/base.work" ]; then
    local work_dir
    work_dir="$(dirname "$(cat "$TEST_ROOT/base.work")")"
    [ ! -e "$work_dir" ] || { echo "leftover temp dir: $work_dir"; check_rc=1; }
  else
    echo "missing base.work"
    check_rc=1
  fi
  cleanup_four_live_jobs
  [ "$check_rc" -eq 0 ] || false
}

@test "small range: base scan slower than a clean head adds no noticeable time" {
  seed_touched_python_n 2
  write_n_semgrep_json 2 "$TEST_ROOT/semgrep.json" clean

  rm -f "$BIN/semgrep"
  mkdir -p "$BIN/.inner"
  ln -sf ../scanner "$BIN/.inner/semgrep"
  cat > "$BIN/semgrep" <<'SH'
#!/usr/bin/env bash
if [ "${PWD##*/}" = base-tree ]; then
  exec python3 - "$SCANNER_FIXTURES" <<'PY'
import os, signal, subprocess, sys
root = sys.argv[1]
with open(os.path.join(root, "base.work"), "w") as fh:
    fh.write(os.getcwd() + "\n")
child = subprocess.Popen([sys.executable, "-c", "import signal; signal.alarm(20); signal.pause()"])
with open(os.path.join(root, "base.pids"), "w") as fh:
    fh.write(f"{os.getpid()}\n{child.pid}\n")
open(os.path.join(root, "base.started"), "w").close()
signal.alarm(20)
child.wait()
PY
fi
python3 - "$SCANNER_FIXTURES/base.started" "$SCANNER_FIXTURES/head.done_ts" <<'PY'
import os, sys, time
deadline = time.monotonic() + 5.0
while time.monotonic() < deadline and not os.path.exists(sys.argv[1]):
    time.sleep(0.02)
time.sleep(0.2)
with open(sys.argv[2], "w") as fh:
    fh.write(f"{time.monotonic():.6f}\n")
PY
exec "$(dirname "$0")/.inner/semgrep" "$@"
SH
  chmod +x "$BIN/semgrep"

  local result
  result="$(python3 - "$BIN" "$PROJECT" "$SCRIPT_ROOT/scripts/run-diff.sh" "$TEST_ROOT" <<'PY'
import os, subprocess, sys, time
bin_dir, project, script, root = sys.argv[1:5]
env = dict(os.environ)
env["PATH"] = bin_dir
env["SECURITY_GATE_STACK_PROFILE"] = "shell-tooling"
env["SECURITY_GATE_PROJECT_NAME"] = "project"
p = subprocess.run(
    ["bash", script, project, "--range=HEAD~1..HEAD", "--no-llm"],
    env=env, capture_output=True, text=True, timeout=20.0,
)
t_end = time.monotonic()
ts_p = os.path.join(root, "head.done_ts")
after_head = t_end - float(open(ts_p).read().strip()) if os.path.exists(ts_p) else 999.0
ok = (p.returncode == 0 and "Overall: MERGEABLE" in p.stdout
      and "base comparison unavailable" not in p.stdout
      and os.path.exists(os.path.join(root, "base.started")))
print(f"ok={ok} rc={p.returncode} after_head={after_head:.3f}")
if not ok:
    print(p.stdout)
    print(p.stderr)
PY
)"
  local check_rc=0
  local parsed
  parsed="$(python3 - "$result" <<'PY'
import re, sys
m = re.match(r"ok=(True|False) rc=(-?\d+) after_head=([0-9.]+)", sys.argv[1].splitlines()[0])
if not m:
    print("bad-format")
elif m.group(1) != "True":
    print("gate-failed")
elif float(m.group(3)) >= 0.8:
    print(f"slow after_head={float(m.group(3)):.3f}s>=0.8s")
else:
    print("OK")
PY
)"
  [ "$parsed" = OK ] || { echo "$parsed ($result)"; check_rc=1; }
  assert_pids_dead "$TEST_ROOT/base.pids" || check_rc=1
  if [ -f "$TEST_ROOT/base.work" ]; then
    local work_dir
    work_dir="$(dirname "$(cat "$TEST_ROOT/base.work")")"
    [ ! -e "$work_dir" ] || { echo "leftover temp dir: $work_dir"; check_rc=1; }
  else
    check_rc=1
  fi
  cleanup_recorded_pids "$TEST_ROOT/base.pids"
  [ -z "${work_dir:-}" ] || [ ! -e "$work_dir" ] || rm -rf "$work_dir"
  [ "$check_rc" -eq 0 ] || false
}

@test "small range: parent script stops on Ctrl-C through a pty" {
  seed_four_live_jobs
  install_four_live_scanners

  local result
  result="$(python3 - "$BIN" "$PROJECT" "$SCRIPT_ROOT/scripts/run-diff.sh" "$TEST_ROOT" <<'PY'
import fcntl, os, pty, select, signal, subprocess, sys, termios, time
bin_dir, project, script, root = sys.argv[1:5]
env = dict(os.environ)
env["PATH"] = bin_dir
env["SECURITY_GATE_STACK_PROFILE"] = "shell-tooling"
env["SECURITY_GATE_PROJECT_NAME"] = "project"
master, slave = pty.openpty()
def setup_ctty():
    os.setsid()
    fcntl.ioctl(0, termios.TIOCSCTTY, 0)
p = subprocess.Popen(
    ["bash", "-c", '"$1" "$2" --range=HEAD~1..HEAD --no-llm; printf "PARENT_CONTINUED rc=%s\\n" "$?"',
     "_", script, project],
    env=env, stdin=slave, stdout=slave, stderr=slave, preexec_fn=setup_ctty,
)
os.close(slave)
roles = ("head", "base", "shellcheck", "gitleaks")
deadline = time.monotonic() + 10.0
while time.monotonic() < deadline:
    if all(os.path.exists(os.path.join(root, f"{r}.started")) for r in roles):
        break
    if p.poll() is not None:
        break
    time.sleep(0.02)
if not all(os.path.exists(os.path.join(root, f"{r}.started")) for r in roles):
    p.kill()
    p.wait()
    os.close(master)
    print("not-started")
    sys.exit(0)
t0 = time.monotonic()
os.write(master, b"\x03")
out = bytearray()
deadline = time.monotonic() + 10.0
while time.monotonic() < deadline:
    r, _, _ = select.select([master], [], [], 0.05)
    if r:
        try:
            chunk = os.read(master, 4096)
            if not chunk:
                break
            out.extend(chunk)
        except OSError:
            break
    if p.poll() is not None:
        # Drain any trailing output written right before exit.
        while True:
            r, _, _ = select.select([master], [], [], 0.05)
            if not r:
                break
            try:
                chunk = os.read(master, 4096)
                if not chunk:
                    break
                out.extend(chunk)
            except OSError:
                break
        break
os.close(master)
if p.poll() is None:
    p.kill()
    p.wait()
    print("timeout")
else:
    rc = p.wait()
    dt = time.monotonic() - t0
    txt = out.decode("utf-8", "replace")
    continued = "PARENT_CONTINUED" in txt
    print(f"exited rc={rc} continued={continued} dt={dt:.3f}")
    if continued:
        print(txt.strip())
PY
)"
  local check_rc=0
  local parsed
  parsed="$(python3 - "$result" <<'PY'
import re, sys
m = re.match(r"exited rc=(-?\d+) continued=(True|False) dt=([0-9.]+)", sys.argv[1].splitlines()[0])
if not m:
    print("bad-format")
else:
    rc, cont, dt = int(m.group(1)), m.group(2) == "True", float(m.group(3))
    errs = []
    if cont:
        errs.append("parent-continued")
    if rc != -2:
        errs.append(f"parent_rc={rc}!=-2")
    if dt >= 1.0:
        errs.append(f"dt={dt:.3f}s>=1.0s")
    print("OK" if not errs else " ".join(errs))
PY
)"
  [ "$parsed" = OK ] || { echo "$parsed ($result)"; check_rc=1; }
  local r
  for r in head base shellcheck gitleaks; do
    assert_pids_dead "$TEST_ROOT/$r.pids" || check_rc=1
  done
  if [ -f "$TEST_ROOT/base.work" ]; then
    local work_dir
    work_dir="$(dirname "$(cat "$TEST_ROOT/base.work")")"
    [ ! -e "$work_dir" ] || { echo "leftover temp dir: $work_dir"; check_rc=1; }
  else
    check_rc=1
  fi
  cleanup_four_live_jobs
  [ "$check_rc" -eq 0 ] || false
}

@test "small range: scanners that ignore TERM are still killed" {
  seed_four_live_jobs
  install_four_live_scanners

  local result
  result="$(python3 - "$BIN" "$PROJECT" "$SCRIPT_ROOT/scripts/run-diff.sh" "$TEST_ROOT" <<'PY'
import os, signal, subprocess, sys, time
bin_dir, project, script, root = sys.argv[1:5]
env = dict(os.environ)
env["PATH"] = bin_dir
env["SECURITY_GATE_STACK_PROFILE"] = "shell-tooling"
env["SECURITY_GATE_PROJECT_NAME"] = "project"
env["IGNORE_TERM_ROLES"] = "head base"
p = subprocess.Popen(
    ["bash", script, project, "--range=HEAD~1..HEAD", "--no-llm"],
    env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
)
roles = ("head", "base", "shellcheck", "gitleaks")
deadline = time.monotonic() + 10.0
while time.monotonic() < deadline:
    if all(os.path.exists(os.path.join(root, f"{r}.started")) for r in roles):
        break
    if p.poll() is not None:
        break
    time.sleep(0.02)
if not all(os.path.exists(os.path.join(root, f"{r}.started")) for r in roles):
    p.kill()
    p.wait()
    print("not-started")
    sys.exit(0)
t0 = time.monotonic()
p.send_signal(signal.SIGTERM)
try:
    rc = p.wait(timeout=10.0)
    dt = time.monotonic() - t0
    print(f"exited rc={rc} dt={dt:.3f}")
except subprocess.TimeoutExpired:
    p.kill()
    p.wait()
    print("timeout")
PY
)"
  local check_rc=0
  local parsed
  parsed="$(python3 - "$result" <<'PY'
import re, sys
m = re.match(r"exited rc=(-?\d+) dt=([0-9.]+)", sys.argv[1])
if not m:
    print("bad-format")
else:
    rc, dt = int(m.group(1)), float(m.group(2))
    errs = []
    if rc != -15:
        errs.append(f"rc={rc}!=-15")
    if dt >= 2.6:
        errs.append(f"dt={dt:.3f}s>=2.6s")
    print("OK" if not errs else " ".join(errs))
PY
)"
  [ "$parsed" = OK ] || { echo "$parsed ($result)"; check_rc=1; }
  local r
  for r in head base shellcheck gitleaks; do
    assert_pids_dead "$TEST_ROOT/$r.pids" || check_rc=1
  done
  if [ -f "$TEST_ROOT/base.work" ]; then
    local work_dir
    work_dir="$(dirname "$(cat "$TEST_ROOT/base.work")")"
    [ ! -e "$work_dir" ] || { echo "leftover temp dir: $work_dir"; check_rc=1; }
  else
    check_rc=1
  fi
  cleanup_four_live_jobs
  [ "$check_rc" -eq 0 ] || false

  # Clean head also kills a TERM-ignoring parallel base scan via SIGKILL.
  rm -f "$TEST_ROOT"/*.started "$TEST_ROOT"/*.pids "$TEST_ROOT/base.work"
  printf '%s\n' '{"results":[],"errors":[],"paths":{"scanned":["f1.py","s1.sh"]}}' > "$TEST_ROOT/semgrep.json"
  rm -f "$BIN/semgrep" "$BIN/shellcheck" "$BIN/gitleaks"
  ln -s scanner "$BIN/shellcheck"
  ln -s scanner "$BIN/gitleaks"
  mkdir -p "$BIN/.inner"
  ln -sf ../scanner "$BIN/.inner/semgrep"
  cat > "$BIN/semgrep" <<'SH'
#!/usr/bin/env bash
if [ "${PWD##*/}" = base-tree ]; then
  IGNORE_TERM_ROLES=base exec python3 "$(dirname "$0")/live-scanner.py" base
fi
python3 - "$SCANNER_FIXTURES/base.started" <<'PY'
import os, sys, time
deadline = time.monotonic() + 5.0
while time.monotonic() < deadline and not os.path.exists(sys.argv[1]):
    time.sleep(0.02)
PY
exec "$(dirname "$0")/.inner/semgrep" "$@"
SH
  chmod +x "$BIN/semgrep"

  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  check_rc=0
  if [ "$status" -ne 0 ] || [[ "$output" != *"Overall: MERGEABLE"* ]] \
     || [ ! -f "$TEST_ROOT/base.started" ]; then
    check_rc=1
  fi
  if [ "$check_rc" -eq 0 ] && ! assert_pids_dead "$TEST_ROOT/base.pids"; then
    check_rc=1
  fi
  if [ "$check_rc" -eq 0 ] && [ -f "$TEST_ROOT/base.work" ]; then
    local work_dir
    work_dir="$(dirname "$(cat "$TEST_ROOT/base.work")")"
    [ ! -e "$work_dir" ] || { echo "leftover temp dir: $work_dir"; check_rc=1; }
  fi
  cleanup_four_live_jobs
  [ "$check_rc" -eq 0 ] || { echo "rc=$status; $output"; false; }
}

@test "small range: killing the gate process group with SIGKILL stops all scanners" {
  seed_four_live_jobs
  install_four_live_scanners

  local result
  result="$(python3 - "$BIN" "$PROJECT" "$SCRIPT_ROOT/scripts/run-diff.sh" "$TEST_ROOT" <<'PY'
import os, signal, subprocess, sys, time
bin_dir, project, script, root = sys.argv[1:5]
env = dict(os.environ)
env["PATH"] = bin_dir
env["SECURITY_GATE_STACK_PROFILE"] = "shell-tooling"
env["SECURITY_GATE_PROJECT_NAME"] = "project"
p = subprocess.Popen(
    ["bash", script, project, "--range=HEAD~1..HEAD", "--no-llm"],
    env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    preexec_fn=os.setpgrp,
)
roles = ("head", "base", "shellcheck", "gitleaks")
deadline = time.monotonic() + 10.0
while time.monotonic() < deadline:
    if all(os.path.exists(os.path.join(root, f"{r}.started")) for r in roles):
        break
    if p.poll() is not None:
        break
    time.sleep(0.02)
if not all(os.path.exists(os.path.join(root, f"{r}.started")) for r in roles):
    p.kill()
    p.wait()
    print("not-started")
    sys.exit(0)
os.killpg(p.pid, signal.SIGKILL)
p.wait()
pids = []
for r in roles:
    for ln in open(os.path.join(root, f"{r}.pids")):
        if ln.strip():
            pids.append(int(ln.strip()))
deadline = time.monotonic() + 2.5
while time.monotonic() < deadline:
    alive = []
    for pid in pids:
        try:
            os.kill(pid, 0)
            alive.append(pid)
        except OSError:
            pass
    if not alive:
        break
    time.sleep(0.05)
print(f"alive={len(alive)}")
PY
)"
  local check_rc=0
  [ "$result" = "alive=0" ] || { echo "after gate SIGKILL: $result"; check_rc=1; }
  local r
  for r in head base shellcheck gitleaks; do
    assert_pids_dead "$TEST_ROOT/$r.pids" || check_rc=1
  done
  cleanup_four_live_jobs
  [ "$check_rc" -eq 0 ] || false
}

@test "small range: SIGQUIT stops all four live jobs cleanly and removes temp folder" {
  seed_four_live_jobs
  install_four_live_scanners

  local result
  result="$(python3 - "$BIN" "$PROJECT" "$SCRIPT_ROOT/scripts/run-diff.sh" "$TEST_ROOT" <<'PY'
import fcntl, os, pty, resource, select, signal, subprocess, sys, termios, time
bin_dir, project, script, root = sys.argv[1:5]
env = dict(os.environ)
env["PATH"] = bin_dir
env["SECURITY_GATE_STACK_PROFILE"] = "shell-tooling"
env["SECURITY_GATE_PROJECT_NAME"] = "project"
master, slave = pty.openpty()
vquit = termios.tcgetattr(slave)[6][termios.VQUIT]
if isinstance(vquit, int):
    vquit = bytes([vquit])
def setup_ctty():
    os.setsid()
    fcntl.ioctl(0, termios.TIOCSCTTY, 0)
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
p = subprocess.Popen(
    ["bash", script, project, "--range=HEAD~1..HEAD", "--no-llm"],
    env=env, stdin=slave, stdout=slave, stderr=slave, preexec_fn=setup_ctty,
)
os.close(slave)
roles = ("head", "base", "shellcheck", "gitleaks")
deadline = time.monotonic() + 10.0
while time.monotonic() < deadline:
    if all(os.path.exists(os.path.join(root, f"{r}.started")) for r in roles):
        break
    if p.poll() is not None:
        break
    time.sleep(0.02)
if not all(os.path.exists(os.path.join(root, f"{r}.started")) for r in roles):
    p.kill()
    p.wait()
    os.close(master)
    print("not-started")
    sys.exit(0)
t0 = time.monotonic()
os.write(master, vquit)
deadline = time.monotonic() + 10.0
while time.monotonic() < deadline:
    r, _, _ = select.select([master], [], [], 0.05)
    if r:
        try:
            if not os.read(master, 4096):
                break
        except OSError:
            break
    if p.poll() is not None:
        break
os.close(master)
if p.poll() is None:
    p.kill()
    p.wait()
    print("timeout")
else:
    rc = p.wait()
    dt = time.monotonic() - t0
    print(f"exited rc={rc} dt={dt:.3f}")
PY
)"
  local check_rc=0
  local parsed
  parsed="$(python3 - "$result" <<'PY'
import re, sys
m = re.match(r"exited rc=(-?\d+) dt=([0-9.]+)", sys.argv[1])
if not m:
    print("bad-format")
else:
    rc, dt = int(m.group(1)), float(m.group(2))
    errs = []
    if rc != -3:
        errs.append(f"rc={rc}!=-3")
    if dt >= 0.8:
        errs.append(f"dt={dt:.3f}s>=0.8s")
    print("OK" if not errs else " ".join(errs))
PY
)"
  [ "$parsed" = OK ] || { echo "SIGQUIT: $parsed ($result)"; check_rc=1; }
  local r
  for r in head base shellcheck gitleaks; do
    assert_pids_dead "$TEST_ROOT/$r.pids" || check_rc=1
  done
  if [ -f "$TEST_ROOT/base.work" ]; then
    local work_dir
    work_dir="$(dirname "$(cat "$TEST_ROOT/base.work")")"
    [ ! -e "$work_dir" ] || { echo "SIGQUIT: leftover temp dir $work_dir"; check_rc=1; }
  else
    check_rc=1
  fi
  cleanup_four_live_jobs
  [ "$check_rc" -eq 0 ] || false
}

@test "small range: scanner killed by signal reports 128+signal exit code" {
  seed_touched_python_n 1
  rm -f "$BIN/semgrep"
  mkdir -p "$BIN/.inner"
  ln -sf ../scanner "$BIN/.inner/semgrep"
  cat > "$BIN/semgrep" <<'SH'
#!/usr/bin/env bash
if [ "${PWD##*/}" = base-tree ]; then
  exec "$(dirname "$0")/.inner/semgrep" "$@"
fi
kill -KILL "$$"
SH
  chmod +x "$BIN/semgrep"

  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling
  assert_blocked semgrep SAST
  [[ "$output" == *"semgrep: ran=1 exit=137 "* ]] || { echo "$output"; false; }
  [[ "$output" == *"semgrep did not complete: scanner exit 137"* ]] || { echo "$output"; false; }
}

@test "small range: a stopped scanner leaves nothing in the caller's TMPDIR" {
  seed_touched_python_n 2
  write_n_semgrep_json 2 "$TEST_ROOT/semgrep.json" clean
  mkdir -p "$BIN/.inner" "$TEST_ROOT/caller-tmp"
  rm -f "$BIN/semgrep"
  ln -sf ../scanner "$BIN/.inner/semgrep"
  # Like semgrep, the mock dies on TERM without removing its temp file.
  cat > "$BIN/semgrep" <<'SH'
#!/usr/bin/env bash
role=head
[ "${PWD##*/}" != base-tree ] || role=base
printf 'rules\n' > "$TMPDIR/semgrep-$role.json" || exit 2
printf '%s\n' "$TMPDIR/semgrep-$role.json" > "$SCANNER_FIXTURES/$role.tmpfile"
if [ "$role:$HEAD_HANGS" = head:0 ]; then
  python3 - "$SCANNER_FIXTURES/base.tmpfile" <<'PY'
import os, sys, time
deadline = time.monotonic() + 5.0
while time.monotonic() < deadline and not os.path.exists(sys.argv[1]):
    time.sleep(0.02)
PY
  rm -f "$TMPDIR/semgrep-head.json"
  exec "$(dirname "$0")/.inner/semgrep" "$@"
fi
exec python3 -c 'import signal; signal.alarm(20); signal.pause()'
SH
  chmod +x "$BIN/semgrep"

  # A clean head stops the base scan on an ordinary passing run.
  run_diff SECURITY_GATE_STACK_PROFILE=shell-tooling HEAD_HANGS=0 TMPDIR="$TEST_ROOT/caller-tmp"
  assert_mergeable
  [ -s "$TEST_ROOT/base.tmpfile" ] || { echo "base did not start: $output"; false; }
  [ ! -e "$(cat "$TEST_ROOT/base.tmpfile")" ] || { echo "clean head left $(cat "$TEST_ROOT/base.tmpfile")"; false; }
  [ -z "$(ls -A "$TEST_ROOT/caller-tmp")" ] || { ls -A "$TEST_ROOT/caller-tmp"; false; }

  # Ctrl-C stops both scans.
  rm -f "$TEST_ROOT"/*.tmpfile
  run env PATH="$BIN" HEAD_HANGS=1 TMPDIR="$TEST_ROOT/caller-tmp" \
    SECURITY_GATE_STACK_PROFILE=shell-tooling SECURITY_GATE_PROJECT_NAME=project \
    python3 - "$PROJECT" "$SCRIPT_ROOT/scripts/run-diff.sh" "$TEST_ROOT" <<'PY'
import os, signal, subprocess, sys, time
project, script, root = sys.argv[1:4]
p = subprocess.Popen(
    ["bash", script, project, "--range=HEAD~1..HEAD", "--no-llm"],
    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
)
marks = [os.path.join(root, r + ".tmpfile") for r in ("head", "base")]
deadline = time.monotonic() + 10.0
while time.monotonic() < deadline and p.poll() is None and not all(map(os.path.exists, marks)):
    time.sleep(0.02)
print("started" if all(map(os.path.exists, marks)) else "not-started")
p.send_signal(signal.SIGINT)
print("rc", p.wait(timeout=10.0))
PY
  [ "$output" = "started"$'\n'"rc -2" ] || { echo "$output"; false; }
  [ -z "$(ls -A "$TEST_ROOT/caller-tmp")" ] || { echo "Ctrl-C left:"; ls -A "$TEST_ROOT/caller-tmp"; false; }
}
