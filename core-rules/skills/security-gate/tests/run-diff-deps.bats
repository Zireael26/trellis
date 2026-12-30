#!/usr/bin/env bats
# Coverage for run-diff.sh dependency-change gating (DEPS_CHANGED).
#
# A uv.lock refresh must select the OSV dependency scan the same way every
# other lockfile does: the fleet is uv-only, so a uv.lock change that skips
# OSV is an unscanned dependency change. These tests drive the real script end
# to end with stubbed scanners — a uv.lock-only change must trigger OSV (a
# stubbed HIGH finding blocks the push), while a change to a non-dependency
# path must not (the same stub stays silent because osv.sh never runs).

setup() {
  TEST_ROOT="$(mktemp -d)"
  PROJECT="$TEST_ROOT/project"
  BIN="$TEST_ROOT/bin"
  OSV_FIXTURE_FILE="$TEST_ROOT/osv.json"
  mkdir -p "$PROJECT" "$BIN"
  unset SECURITY_GATE_SHELLCHECK

  git -C "$PROJECT" init -q
  git -C "$PROJECT" config user.email "security-gate@trellis.test"
  git -C "$PROJECT" config user.name "trellis test"

  mkdir -p "$PROJECT/audits"
  cat > "$PROJECT/audits/2026-01-01-baseline-project.json" <<'JSON'
{"schema":"security-gate.baseline.v2","findings":[],"historical_findings":[]}
JSON
  git -C "$PROJECT" add -A
  git -C "$PROJECT" commit -qm "seed"

  # Semgrep and gitleaks stay silent so the only thing that can move a row is
  # the OSV stage, which runs only when a manifest/lockfile is in the diff.
  cat > "$BIN/semgrep" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then echo "1.157.0"; else echo '{"results":[],"errors":[],"paths":{"scanned":[]}}'; fi
SH
  cat > "$BIN/gitleaks" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = "version" ]; then echo "8.30.1"; exit 0; fi
report=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --report-path) report="$2"; shift 2 ;;
    *) shift ;;
  esac
done
[ -n "$report" ] && printf '[]' > "$report"
exit 0
SH
  chmod +x "$BIN/semgrep" "$BIN/gitleaks"

  # OSV reports one HIGH finding against uv.lock. It is reachable only when
  # run-diff.sh classifies the changed path as a dependency file.
  cat > "$OSV_FIXTURE_FILE" <<'JSON'
{
  "results": [{
    "source": {"path": "PROJECT_PATH/uv.lock", "type": "lockfile"},
    "packages": [{
      "package": {"name": "fixture", "version": "1.0.0", "ecosystem": "PyPI"},
      "vulnerabilities": [
        {"id": "UV-LOCK-HIGH", "summary": "fixture high", "database_specific": {"severity": "HIGH"}}
      ],
      "groups": []
    }]
  }]
}
JSON
  python3 - "$OSV_FIXTURE_FILE" "$PROJECT" <<'PY'
import sys
path, project = sys.argv[1:]
with open(path) as fh:
    data = fh.read().replace("PROJECT_PATH", project)
with open(path, "w") as fh:
    fh.write(data)
PY
  export OSV_FIXTURE_FILE

  cat > "$BIN/osv-scanner" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
  echo "osv-scanner version 2.4.0"
  exit 0
fi
cat "$OSV_FIXTURE_FILE"
root="${!#}"
printf 'Scanned %s/uv.lock file and found 1 packages\n' "$root" >&2
# OSV-Scanner uses 1 to mean vulnerabilities were found.
exit 1
SH
  chmod +x "$BIN/osv-scanner"

  SCRIPT_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
}

teardown() {
  rm -rf "$TEST_ROOT"
}

# The web-next profile keeps the ShellCheck stage off, so OSV is the only
# stage a lockfile change can move.
run_diff() {
  run env PATH="$BIN:$PATH" \
    SECURITY_GATE_STACK_PROFILE=web-next \
    SECURITY_GATE_PROJECT_NAME=project \
    bash "$SCRIPT_ROOT/scripts/run-diff.sh" "$PROJECT" --range=HEAD~1..HEAD --no-llm
}

@test "a uv.lock change triggers the OSV dependency scan" {
  printf '# uv lock\n' > "$PROJECT/uv.lock"
  for i in $(seq 1 50); do echo "# pin $i" >> "$PROJECT/uv.lock"; done
  git -C "$PROJECT" add uv.lock
  git -C "$PROJECT" commit -qm "chore: refresh uv.lock"
  run_diff

  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"osv/UV-LOCK-HIGH"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Deps:"*"❌ fail"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: BLOCKED"* ]] || { echo "$output"; false; }
}

@test "a non-dependency change does not trigger the OSV dependency scan" {
  printf '# docs\n' > "$PROJECT/README.md"
  git -C "$PROJECT" add README.md
  git -C "$PROJECT" commit -qm "docs: tweak readme"
  run_diff

  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" != *"osv/"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: MERGEABLE"* ]] || { echo "$output"; false; }
}

@test "unfixed medium OSV advisory on base is informational unless base has sibling npm-shrinkwrap.json" {
  cat > "$BIN/osv-scanner" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then echo "osv-scanner version 2.6.0"; exit 0; fi
root="${!#}"
if [ -f "$root/package-lock.json" ]; then
  printf '{"results":[{"source":{"path":"%s/package-lock.json","type":"lockfile"},"packages":[{"package":{"name":"fixture","version":"1.0.0","ecosystem":"npm"},"vulnerabilities":[{"id":"UNFIXED-BASE-MED","summary":"no fix yet","database_specific":{"severity":"MODERATE"},"affected":[{"ranges":[{"type":"ECOSYSTEM","events":[{"introduced":"0"}]}]}]}],"groups":[]}]}]}\n' "$root"
  printf 'Scanned %s/package-lock.json file and found 1 packages\n' "$root" >&2
  exit 1
fi
printf '{"results":[]}\n'
exit 0
SH
  chmod +x "$BIN/osv-scanner"

  # Case 1: package-lock.json on base (no shrinkwrap) -> unfixed medium is informational (MERGEABLE).
  printf '{"lockfileVersion":3,"packages":{"a":1}}\n' > "$PROJECT/package-lock.json"
  git -C "$PROJECT" add package-lock.json
  git -C "$PROJECT" commit -qm "seed package-lock on base"
  printf '{"lockfileVersion":3,"packages":{"a":2}}\n' > "$PROJECT/package-lock.json"
  git -C "$PROJECT" add package-lock.json
  git -C "$PROJECT" commit -qm "touch package-lock"
  run_diff
  [ "$status" -eq 0 ] || { echo "case 1 rc=$status; $output"; false; }
  [[ "$output" == *"OSV medium advisory with no fix already on base (informational): 1 finding(s)"* ]] || { echo "$output"; false; }
  [[ "$output" == *"no fix available; already on base — informational"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Overall: MERGEABLE"* ]] || { echo "$output"; false; }

  # Case 2: base has BOTH npm-shrinkwrap.json and package-lock.json; head drops shrinkwrap -> declines downgrade (NEEDS CHANGES).
  printf '{"lockfileVersion":3,"packages":{}}\n' > "$PROJECT/npm-shrinkwrap.json"
  git -C "$PROJECT" add npm-shrinkwrap.json
  git -C "$PROJECT" commit -qm "add shrinkwrap on base"
  git -C "$PROJECT" rm -q npm-shrinkwrap.json
  printf '{"lockfileVersion":3,"packages":{"a":3}}\n' > "$PROJECT/package-lock.json"
  git -C "$PROJECT" add package-lock.json
  git -C "$PROJECT" commit -qm "drop shrinkwrap and update package-lock"
  run_diff
  [ "$status" -eq 2 ] || { echo "case 2 rc=$status; $output"; false; }
  [[ "$output" == *"Overall: NEEDS CHANGES"* ]] || { echo "$output"; false; }
  [[ "$output" != *"already on base — informational"* ]] || { echo "$output"; false; }

  # Case 3: base has a non-regular (symlink) npm-shrinkwrap.json alongside package-lock.json -> fail closed (NEEDS CHANGES).
  ln -s package-lock.json "$PROJECT/npm-shrinkwrap.json"
  git -C "$PROJECT" add npm-shrinkwrap.json
  git -C "$PROJECT" commit -qm "add symlink shrinkwrap on base"
  git -C "$PROJECT" rm -q npm-shrinkwrap.json
  printf '{"lockfileVersion":3,"packages":{"a":4}}\n' > "$PROJECT/package-lock.json"
  git -C "$PROJECT" add package-lock.json
  git -C "$PROJECT" commit -qm "drop symlink shrinkwrap and update package-lock"
  run_diff
  [ "$status" -eq 2 ] || { echo "case 3 rc=$status; $output"; false; }
  [[ "$output" == *"Overall: NEEDS CHANGES"* ]] || { echo "$output"; false; }
  [[ "$output" != *"already on base — informational"* ]] || { echo "$output"; false; }
}
