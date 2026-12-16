#!/usr/bin/env bats
# 1.8.0 lane C: multi-suite test-command check in trellis attach and trellis doctor.
#
# When a project's tracked inventory has more than one first-party test suite
# (excluding vendor/, third_party/, node_modules/ and PROCESS_GATE_SUITE_EXCLUDE_PATHS)
# and no PROCESS_GATE_TEST_CMD is declared in process-gate-local/local.config.sh,
# trellis attach prints one actionable warning line (never blocking attach) and
# trellis doctor emits one WARN-class row naming the suites.

REPO_ROOT="$(CDPATH= cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
HEALTH_CHECKS="$REPO_ROOT/scripts/lib/health-checks.sh"
DOCTOR="$REPO_ROOT/scripts/doctor.sh"
ATTACH="$REPO_ROOT/scripts/attach-project.sh"
load helpers/release-fixture
load helpers/t25-portable

setup() {
  PROJ="$BATS_TEST_TMPDIR/project"
  mkdir -p "$PROJ"
  git init -q -b main "$PROJ"
  git -C "$PROJ" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit --allow-empty -qm init
}

teardown() {
  [ -z "${T25_SANDBOX:-}" ] || t25_teardown_sandbox
}

commit_proj() {
  git -C "$PROJ" add -A
  git -C "$PROJ" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -qm "${1:-fixture}"
}

run_hc() {
  run bash --noprofile --norc -c \
    '. "$1"; hc_multi_suite_test_cmd "$2"' _ "$HEALTH_CHECKS" "$PROJ"
}

@test "multi-suite check: single-suite repo is silent and returns HC_OK" {
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/package.json"
  commit_proj
  run_hc
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -z "$output" ] || { echo "$output"; false; }
}

@test "multi-suite check: vendor, third_party and node_modules do not count as extra suites" {
  mkdir -p "$PROJ/vendor/three" "$PROJ/vendor/broken" "$PROJ/third_party/godep" "$PROJ/node_modules/dep"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/package.json"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/vendor/three/package.json"
  printf '%s\n' '{"scripts":' > "$PROJ/vendor/broken/package.json"
  printf 'module example.invalid/tp\n' > "$PROJ/third_party/godep/go.mod"
  printf '%s\n' '{"scripts":{"test":"jest"}}' > "$PROJ/node_modules/dep/package.json"
  commit_proj
  run_hc
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -z "$output" ] || { echo "$output"; false; }
}

@test "multi-suite check: >1 first-party suites without PROCESS_GATE_TEST_CMD returns HC_WARN with one actionable line" {
  mkdir -p "$PROJ/apps/web" "$PROJ/apps/studio" "$PROJ/services/api"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/apps/web/package.json"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/apps/studio/package.json"
  printf '[tool.pytest.ini_options]\n' > "$PROJ/services/api/pyproject.toml"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] || { echo "expected HC_WARN (2), got $status: $output"; false; }
  [ "$(printf '%s\n' "$output" | wc -l | tr -d ' ')" -eq 1 ] || { echo "expected 1 line: $output"; false; }
  [[ "$output" == *'apps/web'* && "$output" == *'apps/studio'* && "$output" == *'services/api'* ]] || { echo "$output"; false; }
  [[ "$output" == *'PROCESS_GATE_TEST_CMD'* ]] || { echo "$output"; false; }
}

@test "multi-suite check: PROCESS_GATE_SUITE_EXCLUDE_PATHS and declared PROCESS_GATE_TEST_CMD silence the warning without executing config" {
  local pwn="$BATS_TEST_TMPDIR/pwned"
  mkdir -p "$PROJ/apps/web" "$PROJ/assets/three" "$PROJ/.claude/skills/process-gate-local"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/apps/web/package.json"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/assets/three/package.json"
  # Non-data command must never execute.
  printf 'touch %q\nPROCESS_GATE_SUITE_EXCLUDE_PATHS=("assets/three/**")\n' "$pwn" \
    > "$PROJ/.claude/skills/process-gate-local/local.config.sh"
  commit_proj
  run_hc
  [ ! -e "$pwn" ] || { echo "config was executed!"; false; }

  # Valid data exclude leaves only 1 suite -> silent HC_OK.
  printf 'PROCESS_GATE_SUITE_EXCLUDE_PATHS=("assets/three/**")\n' \
    > "$PROJ/.claude/skills/process-gate-local/local.config.sh"
  commit_proj
  run_hc
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -z "$output" ] || { echo "$output"; false; }

  # With a second first-party suite and PROCESS_GATE_TEST_CMD declared -> silent HC_OK.
  mkdir -p "$PROJ/apps/studio"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/apps/studio/package.json"
  printf 'PROCESS_GATE_TEST_CMD="pnpm -r test"\n' \
    > "$PROJ/.claude/skills/process-gate-local/local.config.sh"
  commit_proj
  run_hc
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -z "$output" ] || { echo "$output"; false; }
}

install_minimal_release() {
  local version=1.8.0 repo="$T25_SANDBOX/release-src"
  mkdir -p "$repo/core-rules/skills/fixture-skill" "$repo/core-rules/githooks" "$repo/scripts"
  cp "$REPO_ROOT/scripts/seed-inheritance-symlinks.sh" "$repo/scripts/seed-inheritance-symlinks.sh"
  cp "$REPO_ROOT/scripts/attach-project.sh" "$repo/scripts/attach-project.sh"
  cp "$REPO_ROOT/scripts/trellis-launcher.sh" "$repo/scripts/trellis-launcher.sh"
  cp -R "$REPO_ROOT/scripts/lib" "$repo/scripts/lib"
  chmod 755 "$repo/scripts/seed-inheritance-symlinks.sh" "$repo/scripts/attach-project.sh"
  printf '{"schema_version":2}\n' > "$repo/trellis.config.json"
  printf '# fixture policy\n' > "$repo/core-rules/CLAUDE.md"
  printf '%s\n' "$version" > "$repo/core-rules/VERSION"
  printf '%s\n' '#!/usr/bin/env bash' 'exit 0' > "$repo/core-rules/githooks/pre-push"
  chmod 755 "$repo/core-rules/githooks/pre-push"
  printf '%s\n' '---' 'name: fixture-skill' 'description: fixture skill' '---' > \
    "$repo/core-rules/skills/fixture-skill/SKILL.md"
  cat > "$repo/core-rules/inheritance-manifest.json" <<'JSON'
{
  "schema_version": 1,
  "harnesses": {
    "claude": {
      "links": [
        {"source_children":"core-rules/skills","destination_dir":".claude/skills","entry_type":"directory","required_file":"SKILL.md"}
      ],
      "render": []
    },
    "codex": {
      "links": [
        {"source_children":"core-rules/skills","destination_dir":".agents/skills","entry_type":"directory","required_file":"SKILL.md"}
      ],
      "render": []
    }
  }
}
JSON
  release_fixture_install "$T25_USER_HOME" "$T25_TRELLIS_HOME" "$version" "$repo" || return 1
  T25_RELEASE="$version"
  T25_PAYLOAD="$T25_TRELLIS_HOME/releases/$version/payload"
  T25_MANIFEST="$T25_PAYLOAD/core-rules/inheritance-manifest.json"
}

@test "trellis attach and trellis doctor flag multi-suite project without PROCESS_GATE_TEST_CMD and never block attach" {
  t25_setup_attachment_fixture
  install_minimal_release
  mkdir -p "$T25_PROJECT/apps/site-a" "$T25_PROJECT/apps/site-b" "$T25_PROJECT/vendor/three"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$T25_PROJECT/apps/site-a/package.json"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$T25_PROJECT/apps/site-b/package.json"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$T25_PROJECT/vendor/three/package.json"
  git -C "$T25_PROJECT" add apps vendor
  git -C "$T25_PROJECT" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -qm "add two sites and vendored three"

  # Attach MUST succeed (exit 0) and print one actionable warning naming the two first-party suites (not vendor/three).
  run t25_attach
  [ "$status" -eq 0 ] || { echo "attach blocked: $output"; false; }
  [[ "$output" == *'attached:'* ]] || { echo "$output"; false; }
  [[ "$output" == *'apps/site-a'* && "$output" == *'apps/site-b'* && "$output" == *'PROCESS_GATE_TEST_CMD'* ]] || { echo "$output"; false; }
  [[ "$output" != *'vendor/three'* ]] || { echo "$output"; false; }

  # Doctor reports WARN-class row (⚠) naming the suites without adding any error.
  local errs_warn errs_clean
  run t25_attachment_env bash "$DOCTOR" --home "$T25_TRELLIS_HOME" --project t25-fixture-project
  [[ "$output" == *'⚠ process-gate test command:'*'apps/site-a'*'apps/site-b'*'PROCESS_GATE_TEST_CMD'* ]] || { echo "$output"; false; }
  [[ "$output" != *'vendor/three'* ]] || { echo "$output"; false; }
  errs_warn="$(printf '%s\n' "$output" | sed -n 's/^✗ \([0-9]*\) error(s).*/\1/p')"

  # Declaring PROCESS_GATE_TEST_CMD clears the doctor warning while error count stays identical (WARN-class).
  mkdir -p "$T25_PROJECT/.claude/skills/process-gate-local"
  printf 'PROCESS_GATE_TEST_CMD="pnpm -r test"\n' \
    > "$T25_PROJECT/.claude/skills/process-gate-local/local.config.sh"
  run t25_attachment_env bash "$DOCTOR" --home "$T25_TRELLIS_HOME" --project t25-fixture-project
  [[ "$output" != *'process-gate test command:'* ]] || { echo "$output"; false; }
  errs_clean="$(printf '%s\n' "$output" | sed -n 's/^✗ \([0-9]*\) error(s).*/\1/p')"
  [ "$errs_warn" = "$errs_clean" ] || { echo "warn row changed error count: $errs_warn vs $errs_clean"; false; }
}

@test "F4: multi-suite check flags nested domain vendor dir and workspace member under vendor, while excluding real vendored libs" {
  mkdir -p "$PROJ/services/vendor/portal" "$PROJ/vendor/three"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/package.json"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/services/vendor/portal/package.json"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/vendor/three/package.json"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] || { echo "expected HC_WARN for services/vendor/portal, got $status: $output"; false; }
  [[ "$output" == *'services/vendor/portal'* && "$output" != *'vendor/three'* ]] || { echo "$output"; false; }

  # Base-approved classification silences the ambiguous root.
  mkdir -p "$PROJ/.claude/skills/process-gate-local"
  printf 'PROCESS_GATE_SUITE_EXCLUDE_PATHS=("services/vendor/portal/**")\n' \
    > "$PROJ/.claude/skills/process-gate-local/local.config.sh"
  commit_proj
  run_hc
  [ "$status" -eq 0 ] || { echo "$output"; false; }

  # Explicit workspace membership under top-level vendor/ is first-party and warns.
  rm -rf "$PROJ/.claude" "$PROJ/services"
  mkdir -p "$PROJ/vendor/portal"
  printf '%s\n' '{"workspaces":["vendor/portal"],"scripts":{"test":"vitest run"}}' > "$PROJ/package.json"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/vendor/portal/package.json"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] || { echo "expected HC_WARN for workspace member vendor/portal, got $status: $output"; false; }
  [[ "$output" == *'vendor/portal'* && "$output" != *'vendor/three'* ]] || { echo "$output"; false; }
}

@test "R3 F4: multi-suite check honors pnpm-workspace.yaml flow and block sequences and retains ambiguous suites when uncertain" {
  mkdir -p "$PROJ/vendor/portal" "$PROJ/vendor/three"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/package.json"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/vendor/portal/package.json"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/vendor/three/package.json"

  # 1. Inline YAML flow sequence: vendor/portal retained, unrelated vendor/three excluded.
  printf "packages: ['vendor/portal']\n" > "$PROJ/pnpm-workspace.yaml"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] || { echo "expected HC_WARN for flow pnpm-workspace.yaml, got $status: $output"; false; }
  [[ "$output" == *'vendor/portal'* && "$output" != *'vendor/three'* ]] || { echo "$output"; false; }

  # 2. Inline YAML flow sequence with glob + negation.
  printf "packages: ['vendor/*', '!vendor/three']\n" > "$PROJ/pnpm-workspace.yaml"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] || { echo "expected HC_WARN for flow glob pnpm-workspace.yaml, got $status: $output"; false; }
  [[ "$output" == *'vendor/portal'* && "$output" != *'vendor/three'* ]] || { echo "$output"; false; }

  # 3. Block sequence spelling: vendor/portal retained, unrelated vendor/three excluded.
  printf "packages:\n  - 'vendor/portal'\n" > "$PROJ/pnpm-workspace.yaml"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] || { echo "expected HC_WARN for block pnpm-workspace.yaml, got $status: $output"; false; }
  [[ "$output" == *'vendor/portal'* && "$output" != *'vendor/three'* ]] || { echo "$output"; false; }

  # 4. Unparseable pnpm-workspace.yaml retains ambiguous vendor suites.
  printf "packages: ['vendor/*'\n" > "$PROJ/pnpm-workspace.yaml"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] || { echo "expected HC_WARN for unparseable pnpm-workspace.yaml, got $status: $output"; false; }
  [[ "$output" == *'vendor/portal'* ]] || { echo "$output"; false; }
}

@test "R4 F4: multi-suite check handles indented YAML, doc-start flow, brace patterns, and parsed Cargo vendor configs" {
  mkdir -p "$PROJ/vendor/portal" "$PROJ/vendor/three"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/package.json"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/vendor/portal/package.json"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/vendor/three/package.json"

  # 1. Uniformly indented YAML root mapping.
  printf "  packages: ['vendor/*']\n" > "$PROJ/pnpm-workspace.yaml"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal'* ]] || { echo "$output"; false; }

  # 2. Document-start flow mapping treated as uncertain -> retains vendor/portal.
  printf -- "--- {packages: ['vendor/*']}\n" > "$PROJ/pnpm-workspace.yaml"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal'* ]] || { echo "$output"; false; }

  # 3. Brace alternatives in leaf position: retains vendor/portal, excludes vendor/three.
  printf "packages: ['vendor/{portal,billing}']\n" > "$PROJ/pnpm-workspace.yaml"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal'* && "$output" != *'vendor/three'* ]] || { echo "$output"; false; }

  # 4. Brace alternatives in leading position + negation control.
  printf "packages: ['{packages,vendor}/*', '!vendor/three']\n" > "$PROJ/pnpm-workspace.yaml"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal'* && "$output" != *'vendor/three'* ]] || { echo "$output"; false; }

  # 5. Cargo config comment '# no vendoring' retains services/vendor/portal; real vendored source excludes it.
  rm -rf "$PROJ/vendor" "$PROJ/pnpm-workspace.yaml" "$PROJ/package.json"
  mkdir -p "$PROJ/services/.cargo" "$PROJ/services/vendor/portal"
  printf '[package]\nname = "svc"\nversion = "0.1.0"\n' > "$PROJ/services/Cargo.toml"
  printf '# no vendoring\n' > "$PROJ/services/.cargo/config.toml"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/services/vendor/portal/package.json"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'services/vendor/portal'* ]] || { echo "$output"; false; }

  printf '[source.crates-io]\nreplace-with = "vendored-sources"\n[source.vendored-sources]\ndirectory = "vendor"\n' \
    > "$PROJ/services/.cargo/config.toml"
  commit_proj
  run_hc
  if python3 -c 'import tomllib' 2>/dev/null; then
    [ "$status" -eq 0 ] || { echo "expected HC_OK for real Cargo vendor dir, got $status: $output"; false; }
  else
    [ "$status" -eq 2 ] || { echo "expected conservative HC_WARN without tomllib, got $status: $output"; false; }
  fi
}

@test "R5 F4: multi-suite check handles trailing globstar, escaped YAML key, char-class braces, jq backslash, and Cargo precedence" {
  mkdir -p "$PROJ/vendor/portal" "$PROJ/vendor/portal/sub" "$PROJ/vendor/three"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/package.json"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/vendor/portal/package.json"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/vendor/portal/sub/package.json"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/vendor/three/package.json"

  # 1. Trailing /** matches both direct and nested members, excludes vendor/three.
  printf "packages: ['vendor/{portal,billing}/**']\n" > "$PROJ/pnpm-workspace.yaml"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal'* && "$output" == *'vendor/portal/sub'* && "$output" != *'vendor/three'* ]] || { echo "$output"; false; }

  # 2. Escaped double-quoted YAML key "pack\u0061ges".
  printf '"pack\\u0061ges": ["vendor/portal"]\n' > "$PROJ/pnpm-workspace.yaml"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal'* && "$output" != *'vendor/three'* ]] || { echo "$output"; false; }

  # 3. Character class combined with braces fails closed and retains vendor/portal.
  printf "packages: ['vendor/{[p,t]ortal,billing}']\n" > "$PROJ/pnpm-workspace.yaml"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal'* ]] || { echo "$output"; false; }

  # 4. jq fallback with single backslash in package.json workspaces when python3 is absent.
  rm -rf "$PROJ/pnpm-workspace.yaml" "$PROJ/vendor/portal/sub"
  printf '%s\n' '{"workspaces":["vendor\\portal"],"scripts":{"test":"vitest run"}}' > "$PROJ/package.json"
  commit_proj
  local no_py="$BATS_TEST_TMPDIR/r5-hc-nopy"
  mkdir -p "$no_py"
  local cmd src
  for cmd in bash sh env git jq awk sed tr grep sort uniq cut head tail cat rm mv cp mkdir mktemp chmod dirname basename find xargs true false printf echo; do
    src="$(command -v "$cmd" 2>/dev/null || true)"
    [ -n "$src" ] && ln -sf "$src" "$no_py/$cmd"
  done
  [ ! -e "$no_py/python3" ]
  PATH="$no_py" run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal'* ]] || { echo "doctor jq fallback missed single backslash: status=$status output=$output"; false; }

  # 5. Cargo extensionless .cargo/config takes precedence over .cargo/config.toml.
  rm -rf "$PROJ/vendor" "$PROJ/package.json"
  mkdir -p "$PROJ/services/.cargo" "$PROJ/services/vendor/portal"
  printf '[package]\nname = "svc"\nversion = "0.1.0"\n' > "$PROJ/services/Cargo.toml"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/services/vendor/portal/package.json"
  printf '# no vendoring\n' > "$PROJ/services/.cargo/config"
  printf '[source.crates-io]\nreplace-with = "vendored-sources"\n[source.vendored-sources]\ndirectory = "vendor"\n' \
    > "$PROJ/services/.cargo/config.toml"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'services/vendor/portal'* ]] || { echo "$output"; false; }
}

@test "R6 F4: multi-suite check handles jq trailing/leading/dot globs, npm negation, literal brackets, and bare CR" {
  local no_py="$BATS_TEST_TMPDIR/r6-hc-nopy"
  mkdir -p "$no_py"
  local cmd src
  for cmd in bash sh env git jq awk sed tr grep sort uniq cut head tail cat rm mv cp mkdir mktemp chmod dirname basename find xargs true false printf echo; do
    src="$(command -v "$cmd" 2>/dev/null || true)"
    [ -n "$src" ] && ln -sf "$src" "$no_py/$cmd"
  done
  [ ! -e "$no_py/python3" ]

  mkdir -p "$PROJ/vendor/portal"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/vendor/portal/package.json"
  local ws_pat
  for ws_pat in 'vendor/portal/**/' 'vendor/portal/.' '/vendor/portal'; do
    printf '{"workspaces":["%s"],"scripts":{"test":"vitest run"}}\n' "$ws_pat" > "$PROJ/package.json"
    commit_proj
    PATH="$no_py" run_hc
    [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal'* ]] || { echo "doctor jq missed $ws_pat: $output"; false; }
  done

  mkdir -p "$PROJ/vendor/billing"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/vendor/billing/package.json"
  for ws_json in '["vendor/*","!vendor/*","vendor/billing"]' '["!!vendor/portal"]'; do
    printf '{"workspaces":%s,"scripts":{"test":"vitest run"}}\n' "$ws_json" > "$PROJ/package.json"
    commit_proj
    PATH="$no_py" run_hc
    [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal'* ]] || { echo "doctor jq missed $ws_json: $output"; false; }
    run_hc
    [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal'* ]] || { echo "doctor python missed $ws_json: $output"; false; }
  done

  rm -rf "$PROJ/vendor"
  mkdir -p "$PROJ/vendor/[id]"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/package.json"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/vendor/[id]/package.json"
  printf "packages: ['vendor/[id]/**']\n" > "$PROJ/pnpm-workspace.yaml"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'vendor/[id]'* ]] || { echo "doctor lost vendor/[id]: $output"; false; }

  rm -rf "$PROJ/vendor" "$PROJ/package.json" "$PROJ/pnpm-workspace.yaml"
  mkdir -p "$PROJ/services/.cargo" "$PROJ/services/vendor/portal"
  printf '[package]\nname = "svc"\nversion = "0.1.0"\n' > "$PROJ/services/Cargo.toml"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/services/vendor/portal/package.json"
  python3 -c 'open("'"$PROJ"'/services/.cargo/config.toml","wb").write(b"# example only\r[source.demo]\rdirectory = \"vendor\"\n")'
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'services/vendor/portal'* ]] || { echo "doctor accepted bare CR: $output"; false; }
}

@test "R7 F4: multi-suite check handles neg dot, cross-manifest neg, edge whitespace, jq LF, and dot-dir wildcard neg" {
  local no_py="$BATS_TEST_TMPDIR/r7-hc-nopy"
  mkdir -p "$no_py"
  local cmd src
  for cmd in bash sh env git jq awk sed tr grep sort uniq cut head tail cat rm mv cp mkdir mktemp chmod dirname basename find xargs true false printf echo; do
    src="$(command -v "$cmd" 2>/dev/null || true)"
    [ -n "$src" ] && ln -sf "$src" "$no_py/$cmd"
  done
  [ ! -e "$no_py/python3" ]

  mkdir -p "$PROJ/vendor/portal"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/vendor/portal/package.json"

  # 1. Negative terminal dot and edge whitespace fail closed and retain vendor/portal.
  local ws_json
  for ws_json in '["vendor/*","!vendor/*/."]' '["vendor/*","!vendor/portal "]' '["vendor/*"," !vendor/portal"]'; do
    printf '{"workspaces":%s,"scripts":{"test":"vitest run"}}\n' "$ws_json" > "$PROJ/package.json"
    commit_proj
    run_hc
    [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal'* ]] || { echo "doctor dropped portal ($ws_json): $output"; false; }
  done

  # 2. Cross-manifest negation fails closed and retains vendor/portal.
  printf '{"workspaces":["vendor/portal"],"scripts":{"test":"vitest run"}}\n' > "$PROJ/package.json"
  printf "packages: ['apps/*', '!vendor/**']\n" > "$PROJ/pnpm-workspace.yaml"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal'* ]] || { echo "doctor cross-manifest dropped portal: $output"; false; }
  rm -f "$PROJ/pnpm-workspace.yaml"

  # 3. jq fallback rejects trailing LF inside JSON entry.
  printf '{"workspaces":["vendor/*","!vendor/portal\\n"],"scripts":{"test":"vitest run"}}\n' > "$PROJ/package.json"
  commit_proj
  PATH="$no_py" run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal'* ]] || { echo "doctor jq LF dropped portal: $output"; false; }

  # 4. Wildcard negation does not clear explicit dot directory vendor/.hidden; explicit !vendor/.hidden does.
  rm -rf "$PROJ/vendor"
  mkdir -p "$PROJ/vendor/.hidden"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/package.json"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/vendor/.hidden/package.json"
  printf "packages: ['vendor/.hidden', '!vendor/*']\n" > "$PROJ/pnpm-workspace.yaml"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'vendor/.hidden'* ]] || { echo "doctor wildcard neg dropped .hidden: $output"; false; }
  printf "packages: ['vendor/.hidden', '!vendor/.hidden']\n" > "$PROJ/pnpm-workspace.yaml"
  commit_proj
  run_hc
  [ "$status" -eq 0 ] || { echo "doctor explicit !vendor/.hidden should return HC_OK: $output"; false; }
}

@test "R8 F4: multi-suite check fails closed on wildcard braces, ./! entries, and ? globs" {
  local no_py="$BATS_TEST_TMPDIR/r8-hc-nopy"
  mkdir -p "$no_py"
  local cmd src
  for cmd in bash sh env git jq awk sed tr grep sort uniq cut head tail cat rm mv cp mkdir mktemp chmod dirname basename find xargs true false printf echo; do
    src="$(command -v "$cmd" 2>/dev/null || true)"
    [ -n "$src" ] && ln -sf "$src" "$no_py/$cmd"
  done
  [ ! -e "$no_py/python3" ]

  mkdir -p "$PROJ/vendor/.hidden"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/package.json"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/vendor/.hidden/package.json"
  printf "packages: ['vendor/{*,*/*}']\n" > "$PROJ/pnpm-workspace.yaml"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'vendor/.hidden'* ]] || { echo "doctor wildcard brace dropped .hidden: $output"; false; }

  rm -rf "$PROJ/vendor" "$PROJ/pnpm-workspace.yaml"
  mkdir -p "$PROJ/vendor/portal"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/vendor/portal/package.json"
  printf '{"workspaces":["vendor/*","./!vendor/portal"],"scripts":{"test":"vitest run"}}\n' > "$PROJ/package.json"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal'* ]] || { echo "doctor ./! dropped portal: $output"; false; }

  rm -rf "$PROJ/vendor"
  mkdir -p "$PROJ/vendor/🚀"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/vendor/🚀/package.json"
  printf '{"workspaces":["vendor/??"],"scripts":{"test":"vitest run"}}\n' > "$PROJ/package.json"
  commit_proj
  PATH="$no_py" run_hc
  [ "$status" -eq 2 ] || { echo "doctor jq ? glob dropped rocket: $output"; false; }
  run_hc
  [ "$status" -eq 2 ] || { echo "doctor python ? glob dropped rocket: $output"; false; }
}

@test "R9 F4: multi-suite check fails closed on adjacent-wildcard braces and comma-mixed brace ranges" {
  mkdir -p "$PROJ/vendor/.hidden" "$PROJ/vendor/portal"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/package.json"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/vendor/.hidden/package.json"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/vendor/portal/package.json"

  local ypat
  for ypat in "packages: ['{vendor/,apps/}*']" "packages: ['vendor/**', '!{vendor/,apps/}**']" "packages: ['vendor/*', '!vendor/{a..z,portal}']"; do
    printf '%s\n' "$ypat" > "$PROJ/pnpm-workspace.yaml"
    commit_proj
    run_hc
    [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal'* ]] || { echo "doctor dropped portal ($ypat): $output"; false; }
  done
}

@test "R10 F4: multi-suite check fails closed on brace alternation/quoting and surfaces explicit node_modules workspace members" {
  mkdir -p "$PROJ/vendor/portal"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/package.json"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/vendor/portal/package.json"
  local ypat
  for ypat in \
    "packages: ['vendor/{portal|billing,apps}']" \
    "packages: ['vendor/{\"portal\",apps}']" \
    "packages: ['vendor/*', '!vendor/{\"misc,portal,billing\",other}']"; do
    printf '%s\n' "$ypat" > "$PROJ/pnpm-workspace.yaml"
    commit_proj
    run_hc
    [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal'* ]] || { echo "doctor dropped portal ($ypat): $output"; false; }
  done

  rm -rf "$PROJ/vendor" "$PROJ/package.json" "$PROJ/pnpm-workspace.yaml"
  mkdir -p "$PROJ/node_modules/portal" "$PROJ/node_modules/dep"
  printf 'go 1.22.0\nuse ./node_modules/portal\n' > "$PROJ/go.work"
  printf 'module example.com/portal\n\ngo 1.22.0\n' > "$PROJ/node_modules/portal/go.mod"
  printf '[package]\nname = "portal"\nversion = "0.1.0"\n' > "$PROJ/node_modules/portal/Cargo.toml"
  printf '[package]\nname = "dep"\nversion = "0.1.0"\n' > "$PROJ/node_modules/dep/Cargo.toml"
  git -C "$PROJ" add -f go.work node_modules/portal/go.mod node_modules/portal/Cargo.toml node_modules/dep/Cargo.toml
  git -C "$PROJ" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "add stationary node_modules member"
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'node_modules/portal'* && "$output" != *'node_modules/dep'* ]] \
    || { echo "doctor missed stationary node_modules member or leaked dep: status=$status output=$output"; false; }
}

@test "R11 F4: multi-suite check handles quoted suffixes, nested pytest under workspace member, and broad pnpm globs with node_modules" {
  mkdir -p "$PROJ/vendor/portal"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/package.json"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/vendor/portal/package.json"
  printf "packages: ['{vendor,apps}/\"portal\"']\n" > "$PROJ/pnpm-workspace.yaml"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal'* ]] || { echo "doctor dropped quoted-suffix portal: $output"; false; }

  # Nested pytest under explicit workspace member.
  rm -rf "$PROJ/vendor"
  mkdir -p "$PROJ/vendor/portal/tests"
  printf "packages: ['vendor/{portal,billing}']\n" > "$PROJ/pnpm-workspace.yaml"
  printf '%s\n' '{"name":"portal"}' > "$PROJ/vendor/portal/package.json"
  printf '[project]\nname = "portal"\nversion = "0.1.0"\n' > "$PROJ/vendor/portal/pyproject.toml"
  printf 'def test_ok():\n    assert True\n' > "$PROJ/vendor/portal/tests/test_app.py"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'Python (pytest at vendor/portal)'* ]] || { echo "doctor missed nested pytest: $output"; false; }

  # Broad pnpm globs do NOT promote tracked node_modules dependencies.
  git -C "$PROJ" rm -rfq vendor
  mkdir -p "$PROJ/node_modules/dep" "$PROJ/packages/p1/node_modules/dep"
  printf '%s\n' '{"name":"dep","scripts":{"test":"vitest run"}}' > "$PROJ/node_modules/dep/package.json"
  printf '%s\n' '{"name":"p1"}' > "$PROJ/packages/p1/package.json"
  printf '%s\n' '{"name":"dep2","scripts":{"test":"vitest run"}}' > "$PROJ/packages/p1/node_modules/dep/package.json"
  local ypat
  for ypat in "packages: ['**']" "packages: ['{packages,services}/**']"; do
    printf '%s\n' "$ypat" > "$PROJ/pnpm-workspace.yaml"
    git -C "$PROJ" add -f pnpm-workspace.yaml node_modules/dep/package.json packages/p1/package.json packages/p1/node_modules/dep/package.json
    git -C "$PROJ" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "broad pnpm glob $ypat"
    run_hc
    [ "$status" -eq 0 ] || { echo "doctor promoted node_modules under $ypat: status=$status output=$output"; false; }
  done
}

@test "R12 F4: multi-suite check handles inner pytest.ini, no-config member test, and JS-only uncertainty beside valid go.work" {
  mkdir -p "$PROJ/vendor/portal/tests"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/package.json"
  printf "packages: ['vendor/{portal,billing}']\n" > "$PROJ/pnpm-workspace.yaml"
  printf '%s\n' '{"name":"portal"}' > "$PROJ/vendor/portal/package.json"
  printf '[project]\nname = "portal"\nversion = "0.1.0"\n' > "$PROJ/vendor/portal/pyproject.toml"
  printf '[pytest]\n' > "$PROJ/vendor/portal/tests/pytest.ini"
  printf 'def test_ok():\n    assert True\n' > "$PROJ/vendor/portal/tests/test_app.py"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'Python (pytest at vendor/portal/tests)'* ]] || { echo "doctor dropped inner pytest.ini: $output"; false; }

  git -C "$PROJ" rm -qf vendor/portal/pyproject.toml vendor/portal/tests/pytest.ini
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'Python (pytest)'* ]] || { echo "doctor dropped unconfigured member test: $output"; false; }

  # JS-only uncertainty beside valid go.work must NOT promote tracked node_modules/dep.
  git -C "$PROJ" rm -rfq vendor pnpm-workspace.yaml
  mkdir -p "$PROJ/node_modules/dep"
  printf 'module example.com/root\n\ngo 1.22.0\n' > "$PROJ/go.mod"
  printf 'go 1.22.0\nuse .\n' > "$PROJ/go.work"
  printf '%s\n' '{"private":true}' > "$PROJ/package.json"
  printf '%s\n' '{"name":"dep","scripts":{"test":"vitest run"}}' > "$PROJ/node_modules/dep/package.json"
  local ypat
  for ypat in "packages: ['{vendor,apps}/\"portal\"']" "packages: ['**', '!apps/demo']"; do
    printf '%s\n' "$ypat" > "$PROJ/pnpm-workspace.yaml"
    git -C "$PROJ" add -f go.mod go.work package.json pnpm-workspace.yaml node_modules/dep/package.json
    git -C "$PROJ" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm "doctor JS uncertainty beside valid go.work"
    run_hc
    [ "$status" -eq 0 ] || { echo "doctor promoted node_modules/dep under $ypat: status=$status output=$output"; false; }
  done
}

@test "R13 F4: multi-suite check honors leaf negation, member named vendor, and unmarked vs marked inner vendor dirs" {
  # 1. Negated leaf (!vendor/team/dep) and non-member ancestor (vendor/*) stay excluded (including nested tests); vendor/*/* includes.
  mkdir -p "$PROJ/vendor/team/dep/tests"
  printf '%s\n' '{"scripts":{"test":"vitest run"}}' > "$PROJ/vendor/team/dep/package.json"
  printf 'def test_dep():\n    assert True\n' > "$PROJ/vendor/team/dep/tests/test_app.py"
  local ws_json
  for ws_json in '["vendor/**","!vendor/team/dep"]' '["vendor/*"]'; do
    printf '{"workspaces":%s,"scripts":{"test":"vitest run"}}\n' "$ws_json" > "$PROJ/package.json"
    commit_proj
    run_hc
    [ "$status" -eq 0 ] || { echo "doctor leaked non-member/negated $ws_json: $output"; false; }
  done
  printf '{"workspaces":["vendor/*/*"],"scripts":{"test":"vitest run"}}\n' > "$PROJ/package.json"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'vendor/team/dep'* ]] || { echo "doctor missed vendor/*/*: $output"; false; }

  # 2. Explicit member named vendor retains inner tests/pytest.ini and unconfigured tests/test_app.py.
  git -C "$PROJ" rm -rfq vendor
  mkdir -p "$PROJ/vendor/tests"
  printf '{"workspaces":["vendor"],"scripts":{"test":"vitest run"}}\n' > "$PROJ/package.json"
  printf '%s\n' '{"name":"vendor-pkg"}' > "$PROJ/vendor/package.json"
  printf '[project]\nname = "v"\nversion = "0.1.0"\n' > "$PROJ/vendor/pyproject.toml"
  printf '[pytest]\n' > "$PROJ/vendor/tests/pytest.ini"
  printf 'def test_v():\n    assert True\n' > "$PROJ/vendor/tests/test_app.py"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'Python (pytest at vendor/tests)'* ]] || { echo "doctor lost vendor/tests/pytest.ini: $output"; false; }
  git -C "$PROJ" rm -qf vendor/pyproject.toml vendor/tests/pytest.ini
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'Python (pytest)'* ]] || { echo "doctor lost unconfigured vendor/tests test: $output"; false; }

  # 3. Unmarked inner vendor dir inside member retains suite; marked Composer control excludes it.
  git -C "$PROJ" rm -rfq vendor
  mkdir -p "$PROJ/vendor/portal/src/vendor/profile/tests"
  printf '{"scripts":{"test":"vitest run"}}\n' > "$PROJ/package.json"
  printf "packages: ['vendor/{portal,billing}']\n" > "$PROJ/pnpm-workspace.yaml"
  printf '%s\n' '{"name":"portal"}' > "$PROJ/vendor/portal/package.json"
  printf '[project]\nname = "portal"\nversion = "0.1.0"\n' > "$PROJ/vendor/portal/pyproject.toml"
  printf 'def test_ok():\n    assert True\n' > "$PROJ/vendor/portal/src/vendor/profile/tests/test_app.py"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'Python (pytest at vendor/portal)'* ]] || { echo "doctor lost unmarked inner vendor test: $output"; false; }
  printf '%s\n' '{"name":"src/app"}' > "$PROJ/vendor/portal/src/composer.json"
  printf '<?php\n' > "$PROJ/vendor/portal/src/vendor/autoload.php"
  commit_proj
  run_hc
  [ "$status" -eq 0 ] || { echo "doctor promoted marked Composer inner vendor: $output"; false; }
}

@test "R14 F4: multi-suite check keeps member tests under !**/tests and honors repeated-vendor Cargo prefix" {
  # 1. !**/tests does not hide member tests or nearer pytest.ini, while !vendor/portal/negpkg excludes a real package.
  mkdir -p "$PROJ/vendor/portal/tests" "$PROJ/vendor/portal/negpkg"
  printf '{"workspaces":["vendor/portal","!**/tests","!vendor/portal/negpkg"],"scripts":{"test":"vitest run"}}\n' > "$PROJ/package.json"
  printf '%s\n' '{"name":"portal"}' > "$PROJ/vendor/portal/package.json"
  printf '%s\n' '{"name":"negpkg","scripts":{"test":"vitest run"}}' > "$PROJ/vendor/portal/negpkg/package.json"
  printf 'def test_ok():\n    assert True\n' > "$PROJ/vendor/portal/tests/test_app.py"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'Python (pytest)'* && "$output" != *'negpkg'* ]] \
    || { echo "doctor !**/tests failed: $output"; false; }
  printf '[pytest]\n' > "$PROJ/vendor/portal/tests/pytest.ini"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'Python (pytest at vendor/portal/tests)'* && "$output" != *'negpkg'* ]] \
    || { echo "doctor !**/tests lost pytest.ini: $output"; false; }

  # 2. Repeated /vendor/ segments evaluate the specific Cargo prefix under review.
  git -C "$PROJ" rm -rfq vendor
  mkdir -p "$PROJ/third_party/vendor/portal/.cargo" "$PROJ/third_party/vendor/portal/vendor/lib"
  printf '{"workspaces":["third_party/vendor/portal"],"scripts":{"test":"vitest run"}}\n' > "$PROJ/package.json"
  printf '%s\n' '{"name":"portal"}' > "$PROJ/third_party/vendor/portal/package.json"
  printf '%s\n' '{"name":"lib","scripts":{"test":"vitest run"}}' > "$PROJ/third_party/vendor/portal/vendor/lib/package.json"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'third_party/vendor/portal/vendor/lib'* ]] \
    || { echo "doctor lost unmarked repeated-vendor lib: $output"; false; }
  if python3 -c 'import tomllib' 2>/dev/null; then
    printf '[package]\nname = "portal"\nversion = "0.1.0"\n' > "$PROJ/third_party/vendor/portal/Cargo.toml"
    printf '[source.vendored-sources]\ndirectory = "vendor"\n' > "$PROJ/third_party/vendor/portal/.cargo/config.toml"
    commit_proj
    run_hc
    [ "$status" -eq 2 ] && [[ "$output" == *'Rust (cargo test at third_party/vendor/portal)'* && "$output" != *'vendor/lib'* ]] \
      || { echo "doctor leaked Cargo-vendored repeated-vendor lib: $output"; false; }
  fi
}

@test "R15 F4: multi-suite check honors outer Cargo source, sibling-only, extensionless precedence, and explicit lib workspace" {
  if ! python3 -c 'import tomllib' 2>/dev/null; then
    skip "requires Python 3.11+ tomllib"
  fi
  mkdir -p "$PROJ/third_party/.cargo" "$PROJ/third_party/vendor/portal/tests" "$PROJ/third_party/vendor/portal/vendor/lib"
  printf '{"workspaces":["third_party/vendor/portal"],"scripts":{"test":"vitest run"}}\n' > "$PROJ/package.json"
  printf '[package]\nname = "outer"\nversion = "0.1.0"\n' > "$PROJ/third_party/Cargo.toml"
  printf '[source.vendored-sources]\ndirectory = "vendor/portal/vendor"\n' > "$PROJ/third_party/.cargo/config.toml"
  printf '[package]\nname = "portal"\nversion = "0.1.0"\n' > "$PROJ/third_party/vendor/portal/Cargo.toml"
  printf '%s\n' '{"name":"portal"}' > "$PROJ/third_party/vendor/portal/package.json"
  printf '%s\n' '{"name":"lib","scripts":{"test":"vitest run"}}' > "$PROJ/third_party/vendor/portal/vendor/lib/package.json"
  printf 'def test_portal():\n    assert True\n' > "$PROJ/third_party/vendor/portal/tests/test_app.py"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'Rust (cargo test at third_party/vendor/portal)'* && "$output" == *'Python (pytest)'* && "$output" != *'vendor/lib'* ]] \
    || { echo "doctor outer Cargo source leaked vendor/lib or dropped portal: $output"; false; }

  printf '[source.vendored-sources]\ndirectory = "vendor/other"\n' > "$PROJ/third_party/.cargo/config.toml"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'third_party/vendor/portal/vendor/lib'* ]] \
    || { echo "doctor sibling-only source dropped vendor/lib: $output"; false; }

  printf '[source.vendored-sources]\ndirectory = "vendor/portal/vendor"\n' > "$PROJ/third_party/.cargo/config.toml"
  printf '[source.vendored-sources]\ndirectory = "vendor/other"\n' > "$PROJ/third_party/.cargo/config"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'third_party/vendor/portal/vendor/lib'* ]] \
    || { echo "doctor extensionless .cargo/config precedence failed: $output"; false; }

  git -C "$PROJ" rm -qf third_party/.cargo/config
  printf '{"workspaces":["third_party/vendor/portal","third_party/vendor/portal/vendor/lib"],"scripts":{"test":"vitest run"}}\n' > "$PROJ/package.json"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'third_party/vendor/portal/vendor/lib'* && "$output" == *'Python (pytest)'* ]] \
    || { echo "doctor explicit lib workspace lost under outer Cargo config: $output"; false; }
}

@test "R16 F4: multi-suite check honors root Cargo source, sibling-only, extensionless precedence, unmarked, and explicit lib" {
  if ! python3 -c 'import tomllib' 2>/dev/null; then
    skip "requires Python 3.11+ tomllib"
  fi
  mkdir -p "$PROJ/.cargo" "$PROJ/vendor/portal/vendor/lib"
  printf '{"workspaces":["vendor/portal"],"scripts":{"test":"vitest run"}}\n' > "$PROJ/package.json"
  printf '[package]\nname = "root-crate"\nversion = "0.1.0"\n' > "$PROJ/Cargo.toml"
  printf '[source.vendored-sources]\ndirectory = "vendor/portal/vendor"\n' > "$PROJ/.cargo/config.toml"
  printf '%s\n' '{"name":"portal"}' > "$PROJ/vendor/portal/package.json"
  printf '%s\n' '{"name":"lib","scripts":{"test":"vitest run"}}' > "$PROJ/vendor/portal/vendor/lib/package.json"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'Rust (cargo test)'* && "$output" != *'vendor/lib'* ]] \
    || { echo "doctor root Cargo source leaked vendor/lib: $output"; false; }

  printf '[source.vendored-sources]\ndirectory = "vendor/other"\n' > "$PROJ/.cargo/config.toml"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal/vendor/lib'* ]] \
    || { echo "doctor root sibling-only source dropped vendor/lib: $output"; false; }

  printf '[source.vendored-sources]\ndirectory = "vendor/portal/vendor"\n' > "$PROJ/.cargo/config.toml"
  printf '[source.vendored-sources]\ndirectory = "vendor/other"\n' > "$PROJ/.cargo/config"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal/vendor/lib'* ]] \
    || { echo "doctor root extensionless .cargo/config precedence failed: $output"; false; }

  git -C "$PROJ" rm -qf .cargo/config
  printf '{"workspaces":["vendor/portal","vendor/portal/vendor/lib"],"scripts":{"test":"vitest run"}}\n' > "$PROJ/package.json"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal/vendor/lib'* ]] \
    || { echo "doctor explicit lib lost under root Cargo config: $output"; false; }

  git -C "$PROJ" rm -qf .cargo/config.toml Cargo.toml
  printf '{"workspaces":["vendor/portal"],"scripts":{"test":"vitest run"}}\n' > "$PROJ/package.json"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'vendor/portal/vendor/lib'* ]] \
    || { echo "doctor unmarked inner vendor tree lost: $output"; false; }
}

@test "R17 F4: multi-suite check honors intermediate ancestor Cargo source, sibling-only, precedence, and explicit lib" {
  if ! python3 -c 'import tomllib' 2>/dev/null; then
    skip "requires Python 3.11+ tomllib"
  fi
  mkdir -p "$PROJ/apps/.cargo" "$PROJ/apps/portal/vendor/lib"
  printf '{"workspaces":["apps/portal"],"scripts":{"test":"vitest run"}}\n' > "$PROJ/package.json"
  printf '[package]\nname = "apps-crate"\nversion = "0.1.0"\n' > "$PROJ/apps/Cargo.toml"
  printf '[source.vendored-sources]\ndirectory = "portal/vendor"\n' > "$PROJ/apps/.cargo/config.toml"
  printf '%s\n' '{"name":"portal"}' > "$PROJ/apps/portal/package.json"
  printf '%s\n' '{"name":"lib","scripts":{"test":"vitest run"}}' > "$PROJ/apps/portal/vendor/lib/package.json"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'Rust (cargo test at apps)'* && "$output" != *'vendor/lib'* ]] \
    || { echo "doctor apps Cargo config leaked vendor/lib (with workspace): $output"; false; }

  printf '{"scripts":{"test":"vitest run"}}\n' > "$PROJ/package.json"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'Rust (cargo test at apps)'* && "$output" != *'vendor/lib'* ]] \
    || { echo "doctor apps Cargo config leaked vendor/lib (no workspace): $output"; false; }

  printf '{"workspaces":["apps/portal"],"scripts":{"test":"vitest run"}}\n' > "$PROJ/package.json"
  printf '[source.vendored-sources]\ndirectory = "portal/other"\n' > "$PROJ/apps/.cargo/config.toml"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'apps/portal/vendor/lib'* ]] \
    || { echo "doctor sibling-only apps Cargo source excluded vendor/lib: $output"; false; }

  printf '[source.vendored-sources]\ndirectory = "portal/vendor"\n' > "$PROJ/apps/.cargo/config.toml"
  printf '[source.vendored-sources]\ndirectory = "portal/other"\n' > "$PROJ/apps/.cargo/config"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'apps/portal/vendor/lib'* ]] \
    || { echo "doctor extensionless apps/.cargo/config precedence failed: $output"; false; }

  git -C "$PROJ" rm -qf apps/.cargo/config
  printf '{"workspaces":["apps/portal","apps/portal/vendor/lib"],"scripts":{"test":"vitest run"}}\n' > "$PROJ/package.json"
  commit_proj
  run_hc
  [ "$status" -eq 2 ] && [[ "$output" == *'apps/portal/vendor/lib'* ]] \
    || { echo "doctor explicit leaf lost under apps Cargo config: $output"; false; }
}
