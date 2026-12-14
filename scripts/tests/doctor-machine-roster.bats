#!/usr/bin/env bats
# Machine roster ($TRELLIS_HOME/roster.json) read-only diagnostics:
# Both doctor (hc_machine_roster) and resolve-roles.py must name the exact
# problem: wrong mode with expected 0600 (or parent 0700), or the exact JSON
# path of each unknown field or seat. Never rewrite or chmod the roster.

REPO_ROOT="$(CDPATH= cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
HEALTH_CHECKS="$REPO_ROOT/scripts/lib/health-checks.sh"
RESOLVER="$REPO_ROOT/core-rules/skills/herdr-foreman/scripts/resolve-roles.py"
DOCTOR="$REPO_ROOT/scripts/doctor.sh"
PYTHON="/opt/homebrew/bin/python3"
[ -x "$PYTHON" ] || PYTHON="$(command -v python3)"

load helpers/release-fixture
load helpers/t25-portable

setup() {
  FAKE_HOME="$BATS_TEST_TMPDIR/home"
  FAKE_TRELLIS="$FAKE_HOME/.trellis"
  mkdir -p "$FAKE_HOME" "$FAKE_TRELLIS"
  chmod 700 "$FAKE_HOME" "$FAKE_TRELLIS"
  ROSTER="$FAKE_TRELLIS/roster.json"
}

teardown() {
  [ -z "${T25_SANDBOX:-}" ] || t25_teardown_sandbox
}

write_valid_roster() {
  local target="${1:-$ROSTER}"
  cat > "$target" <<'JSON'
{
  "schema_version": 1,
  "machine": {
    "label": "test-host",
    "verdict_host": true
  },
  "routes": {
    "ultra-neon-high": [
      {
        "harness": "pi",
        "provider": "google-ai-ultra",
        "metered": "unmetered"
      }
    ]
  },
  "pools": {
    "opencode-go": {
      "selector": "hrw-v1",
      "members": [
        {
          "id": "go-1",
          "provider": "opencode-go"
        }
      ]
    }
  }
}
JSON
  chmod 600 "$target"
}

file_mode() {
  "$PYTHON" -IB -c 'import os, stat, sys; print(f"{stat.S_IMODE(os.lstat(sys.argv[1]).st_mode):04o}")' "$1"
}

file_sha() {
  "$PYTHON" -IB -c 'import hashlib, pathlib, sys; print(hashlib.sha256(pathlib.Path(sys.argv[1]).read_bytes()).hexdigest())' "$1"
}

run_hc_machine_roster() {
  run env -i HOME="$FAKE_HOME" TRELLIS_HOME="${1:-$FAKE_TRELLIS}" PATH=/usr/bin:/bin \
    DOCKER_HOST=unix:///nonexistent/docker.sock \
    /bin/bash --noprofile --norc -c \
    '. "$1"; hc_machine_roster "$2"' _ "$HEALTH_CHECKS" "${1:-$FAKE_TRELLIS}"
}

run_resolver() {
  run env -i HOME="$FAKE_HOME" TRELLIS_HOME="$FAKE_TRELLIS" PATH=/usr/bin:/bin \
    DOCKER_HOST=unix:///nonexistent/docker.sock \
    "$PYTHON" -IB "$RESOLVER" --json "$@"
}

@test "missing roster.json prints no row and returns OK" {
  run_hc_machine_roster
  [ "$status" -eq 0 ] || { echo "expected 0, got $status: $output"; false; }
  [ -z "$output" ] || { echo "expected silent OK, got: $output"; false; }
}

@test "valid mode-0600 roster.json prints no row and returns OK" {
  write_valid_roster
  run_hc_machine_roster
  [ "$status" -eq 0 ] || { echo "expected 0, got $status: $output"; false; }
  [ -z "$output" ] || { echo "expected silent OK, got: $output"; false; }
  [ "$(file_mode "$ROSTER")" = "0600" ]
}

@test "mode 0644 roster names 0644 and expected 0600 in doctor and resolver without modifying file" {
  write_valid_roster
  chmod 644 "$ROSTER"
  before_sha="$(file_sha "$ROSTER")"

  run_hc_machine_roster
  [ "$status" -eq 1 ] || { echo "expected ERROR (1), got $status: $output"; false; }
  [[ "$output" == *'0644'* ]] || { echo "doctor output missing actual mode 0644: $output"; false; }
  [[ "$output" == *'0600'* ]] || { echo "doctor output missing expected mode 0600: $output"; false; }
  [ "$(file_mode "$ROSTER")" = "0644" ]
  [ "$(file_sha "$ROSTER")" = "$before_sha" ]

  run_resolver
  [ "$status" -eq 2 ] || { echo "expected resolver exit 2, got $status: $output"; false; }
  [[ "$output" == *'0644'* ]] || { echo "resolver output missing actual mode 0644: $output"; false; }
  [[ "$output" == *'0600'* ]] || { echo "resolver output missing expected mode 0600: $output"; false; }
  [ "$(file_mode "$ROSTER")" = "0644" ]
  [ "$(file_sha "$ROSTER")" = "$before_sha" ]
}

@test "parent dir mode 0755 names 0755 and expected 0700 without modifying dir" {
  write_valid_roster
  chmod 755 "$FAKE_TRELLIS"

  run_hc_machine_roster
  [ "$status" -eq 1 ] || { echo "expected ERROR (1), got $status: $output"; false; }
  [[ "$output" == *'0755'* ]] || { echo "doctor output missing actual parent mode 0755: $output"; false; }
  [[ "$output" == *'0700'* ]] || { echo "doctor output missing expected parent mode 0700: $output"; false; }
  [ "$(file_mode "$FAKE_TRELLIS")" = "0755" ]

  run_resolver
  [ "$status" -eq 2 ] || { echo "expected resolver exit 2, got $status: $output"; false; }
  [[ "$output" == *'0755'* ]] || { echo "resolver output missing actual parent mode 0755: $output"; false; }
  [[ "$output" == *'0700'* ]] || { echo "resolver output missing expected parent mode 0700: $output"; false; }
  [ "$(file_mode "$FAKE_TRELLIS")" = "0755" ]
}

@test "symlinked roster.json is refused by doctor and resolver without reading target" {
  target="$BATS_TEST_TMPDIR/elsewhere-roster.json"
  write_valid_roster "$target"
  ln -s "$target" "$ROSTER"

  run_hc_machine_roster
  [ "$status" -eq 1 ] || { echo "expected ERROR (1), got $status: $output"; false; }
  [[ "$output" == *'symlink'* ]] || { echo "doctor output missing symlink diagnosis: $output"; false; }
  [[ "$output" == *'0600'* ]] || { echo "doctor output missing 0600: $output"; false; }
  [ -L "$ROSTER" ]

  run_resolver
  [ "$status" -eq 2 ] || { echo "expected resolver exit 2, got $status: $output"; false; }
  [[ "$output" == *'symlink'* ]] || { echo "resolver output missing symlink diagnosis: $output"; false; }
  [ -L "$ROSTER" ]
}

@test "multiple unknown fields name the exact JSON path of each field in doctor and resolver" {
  cat > "$ROSTER" <<'JSON'
{
  "schema_version": 1,
  "extra_note": "operator comment",
  "machine": {
    "label": "test-host",
    "hostname": "studio"
  },
  "routes": {
    "ultra-neon-high": [
      {
        "harness": "pi",
        "provider": "google-ai-ultra",
        "model": "gemini-4-neon"
      }
    ]
  },
  "pools": {
    "opencode-go": {
      "selector": "hrw-v1",
      "members": [
        {
          "id": "go-1",
          "provider": "opencode-go",
          "tag": "primary"
        }
      ]
    }
  }
}
JSON
  chmod 600 "$ROSTER"
  before_sha="$(file_sha "$ROSTER")"

  run_hc_machine_roster
  [ "$status" -eq 1 ] || { echo "expected ERROR (1), got $status: $output"; false; }
  for expected_path in \
    'roster.extra_note' \
    'roster.machine.hostname' \
    'roster.routes.ultra-neon-high[0].model' \
    'roster.pools.opencode-go.members[0].tag'; do
    [[ "$output" == *"$expected_path"* ]] || { echo "doctor missing path $expected_path: $output"; false; }
  done
  [ "$(file_sha "$ROSTER")" = "$before_sha" ]

  run_resolver
  [ "$status" -eq 2 ] || { echo "expected resolver exit 2, got $status: $output"; false; }
  for expected_path in \
    'roster.extra_note' \
    'roster.machine.hostname' \
    'roster.routes.ultra-neon-high[0].model' \
    'roster.pools.opencode-go.members[0].tag'; do
    [[ "$output" == *"$expected_path"* ]] || { echo "resolver missing path $expected_path: $output"; false; }
  done
  [ "$(file_sha "$ROSTER")" = "$before_sha" ]
}

@test "multiple unknown seats name the exact JSON path of each seat in doctor and resolver" {
  cat > "$ROSTER" <<'JSON'
{
  "schema_version": 1,
  "machine": {
    "label": "test-host"
  },
  "routes": {
    "ultra-neon-high": [
      {
        "harness": "pi",
        "provider": "google-ai-ultra"
      }
    ],
    "mystery-alpha": [
      {
        "harness": "pi",
        "provider": "google-ai-ultra"
      }
    ],
    "mystery-beta": [
      {
        "harness": "pi",
        "provider": "google-ai-ultra"
      }
    ]
  },
  "role_extensions": {
    "reviewer": {
      "append": [
        {
          "agent": "ghost-seat",
          "min_remaining": 0.1
        }
      ]
    }
  }
}
JSON
  chmod 600 "$ROSTER"
  before_sha="$(file_sha "$ROSTER")"

  run_hc_machine_roster
  [ "$status" -eq 1 ] || { echo "expected ERROR (1), got $status: $output"; false; }
  for expected_path in \
    'roster.routes.mystery-alpha' \
    'roster.routes.mystery-beta' \
    'roster.role_extensions.reviewer.append[0].agent'; do
    [[ "$output" == *"$expected_path"* ]] || { echo "doctor missing seat path $expected_path: $output"; false; }
  done
  [ "$(file_sha "$ROSTER")" = "$before_sha" ]

  run_resolver
  [ "$status" -eq 2 ] || { echo "expected resolver exit 2, got $status: $output"; false; }
  for expected_path in \
    'roster.routes.mystery-alpha' \
    'roster.routes.mystery-beta' \
    'roster.role_extensions.reviewer.append[0].agent'; do
    [[ "$output" == *"$expected_path"* ]] || { echo "resolver missing seat path $expected_path: $output"; false; }
  done
  [ "$(file_sha "$ROSTER")" = "$before_sha" ]
}

@test "doctor diagnoses wrong mode, unknown field, and unknown seat together without editing the file" {
  cat > "$ROSTER" <<'JSON'
{
  "schema_version": 1,
  "machine": {
    "label": "test-host"
  },
  "routes": {
    "ultra-neon-high": [
      {
        "harness": "pi",
        "provider": "google-ai-ultra",
        "extra_flag": true
      }
    ],
    "typo-seat": [
      {
        "harness": "pi",
        "provider": "google-ai-ultra"
      }
    ]
  }
}
JSON
  chmod 644 "$ROSTER"
  before_sha="$(file_sha "$ROSTER")"

  run_hc_machine_roster
  [ "$status" -eq 1 ] || { echo "expected ERROR (1), got $status: $output"; false; }
  [[ "$output" == *'0644'* ]] || { echo "missing 0644: $output"; false; }
  [[ "$output" == *'0600'* ]] || { echo "missing 0600: $output"; false; }
  [[ "$output" == *'roster.routes.ultra-neon-high[0].extra_flag'* ]] || { echo "missing unknown field path: $output"; false; }
  [[ "$output" == *'roster.routes.typo-seat'* ]] || { echo "missing unknown seat path: $output"; false; }
  [ "$(file_mode "$ROSTER")" = "0644" ]
  [ "$(file_sha "$ROSTER")" = "$before_sha" ]
}

@test "secret-like unknown JSON keys are redacted with length instead of echoed" {
  # AWS's documented example key, assembled so the secrets scan does not match the source.
  local aws_id="AKIA""IOSFODNN7EXAMPLE"
  cat > "$ROSTER" <<JSON
{
  "schema_version": 1,
  "sk-secretkey1234567890abcdef123456": "oops",
  "${aws_id}": "aws-id",
  "password=hunter2": "inline-eq",
  "token:secretval": "inline-colon",
  "machine": {
    "label": "test-host"
  },
  "routes": {}
}
JSON
  chmod 600 "$ROSTER"

  run_hc_machine_roster
  [ "$status" -eq 1 ] || { echo "expected ERROR (1), got $status: $output"; false; }
  for secret in \
    'sk-secretkey1234567890abcdef123456' \
    "$aws_id" \
    'password=hunter2' \
    'token:secretval'; do
    [[ "$output" != *"$secret"* ]] || { echo "secret $secret leaked in doctor output: $output"; false; }
  done
  for marker in \
    'roster.<redacted-key len=34>' \
    'roster.<redacted-key len=20>' \
    'roster.<redacted-key len=16>' \
    'roster.<redacted-key len=15>'; do
    [[ "$output" == *"$marker"* ]] || { echo "missing redacted marker $marker in doctor output: $output"; false; }
  done

  run_resolver
  [ "$status" -eq 2 ] || { echo "expected resolver exit 2, got $status: $output"; false; }
  for secret in \
    'sk-secretkey1234567890abcdef123456' \
    "$aws_id" \
    'password=hunter2' \
    'token:secretval'; do
    [[ "$output" != *"$secret"* ]] || { echo "secret $secret leaked in resolver output: $output"; false; }
  done
  for marker in \
    'roster.<redacted-key len=34>' \
    'roster.<redacted-key len=20>' \
    'roster.<redacted-key len=16>' \
    'roster.<redacted-key len=15>'; do
    [[ "$output" == *"$marker"* ]] || { echo "missing redacted marker $marker in resolver output: $output"; false; }
  done
}

@test "retired-seat route naming an undefined pool stays accepted by resolver and doctor" {
  cat > "$ROSTER" <<'JSON'
{
  "schema_version": 1,
  "machine": {
    "label": "test-host",
    "verdict_host": true
  },
  "routes": {
    "ultra-neon-high": [
      {
        "harness": "pi",
        "provider": "google-ai-ultra",
        "metered": "unmetered"
      }
    ],
    "neon": [
      {
        "harness": "pi",
        "pool": "nopool"
      }
    ]
  },
  "pools": {}
}
JSON
  chmod 600 "$ROSTER"

  run_hc_machine_roster
  [ "$status" -eq 0 ] || { echo "expected OK (0), got $status: $output"; false; }
  [ -z "$output" ] || { echo "expected silent OK, got: $output"; false; }

  run_resolver
  [ "$status" -eq 0 ] || { echo "expected resolver exit 0, got $status: $output"; false; }
}

stage_minimal_health_checks() {
  local dest="$1" include_resolver="${2:-1}" include_schema="${3:-1}"
  mkdir -p "$dest/scripts/lib"
  cp "$REPO_ROOT/scripts/lib/health-checks.sh" "$dest/scripts/lib/"
  cp "$REPO_ROOT/scripts/lib/trellis-home.sh" "$dest/scripts/lib/"
  cp "$REPO_ROOT/scripts/lib/semver.sh" "$dest/scripts/lib/"
  if [ "$include_schema" -eq 1 ]; then
    cp "$REPO_ROOT/scripts/lib/trellis.roster.schema.json" "$dest/scripts/lib/"
  fi
  if [ "$include_resolver" -eq 1 ]; then
    mkdir -p "$dest/core-rules/skills/herdr-foreman/scripts"
    cp "$REPO_ROOT/core-rules/skills/herdr-foreman/scripts/resolve-roles.py" "$dest/core-rules/skills/herdr-foreman/scripts/"
    cp "$REPO_ROOT/core-rules/skills/herdr-foreman/models.json" "$dest/core-rules/skills/herdr-foreman/"
    cp "$REPO_ROOT/core-rules/skills/herdr-foreman/roles.json" "$dest/core-rules/skills/herdr-foreman/"
    cp "$REPO_ROOT/core-rules/skills/herdr-foreman/harnesses.json" "$dest/core-rules/skills/herdr-foreman/"
  fi
}

@test "missing python3 reports diagnosis failure instead of OK and still reports bad mode" {
  write_valid_roster
  before_sha="$(file_sha "$ROSTER")"

  run env -i HOME="$FAKE_HOME" TRELLIS_HOME="$FAKE_TRELLIS" PATH=/bin \
    DOCKER_HOST=unix:///nonexistent/docker.sock \
    /bin/bash --noprofile --norc -c \
    '. "$1"; hc_machine_roster "$2"' _ "$HEALTH_CHECKS" "$FAKE_TRELLIS"
  [ "$status" -eq 2 ] || { echo "expected WARN (2), got $status: $output"; false; }
  [[ "$output" == *'diagnosis failed'* ]] || { echo "missing diagnosis failed: $output"; false; }
  [[ "$output" == *'python3'* ]] || { echo "missing python3 cause: $output"; false; }

  chmod 644 "$ROSTER"
  run env -i HOME="$FAKE_HOME" TRELLIS_HOME="$FAKE_TRELLIS" PATH=/bin \
    DOCKER_HOST=unix:///nonexistent/docker.sock \
    /bin/bash --noprofile --norc -c \
    '. "$1"; hc_machine_roster "$2"' _ "$HEALTH_CHECKS" "$FAKE_TRELLIS"
  [ "$status" -eq 1 ] || { echo "expected ERROR (1), got $status: $output"; false; }
  [[ "$output" == *'0644'* ]] || { echo "missing 0644: $output"; false; }
  [[ "$output" == *'0600'* ]] || { echo "missing 0600: $output"; false; }
  [[ "$output" == *'diagnosis failed'* ]] || { echo "missing diagnosis failed: $output"; false; }
  [ "$(file_mode "$ROSTER")" = "0644" ]
  [ "$(file_sha "$ROSTER")" = "$before_sha" ]
}

@test "missing resolver reports diagnosis failure instead of OK and still reports bad mode" {
  staged="$BATS_TEST_TMPDIR/no-resolver"
  stage_minimal_health_checks "$staged" 0 1
  write_valid_roster
  before_sha="$(file_sha "$ROSTER")"

  run env -i HOME="$FAKE_HOME" TRELLIS_HOME="$FAKE_TRELLIS" PATH=/usr/bin:/bin \
    DOCKER_HOST=unix:///nonexistent/docker.sock \
    /bin/bash --noprofile --norc -c \
    '. "$1"; hc_machine_roster "$2"' _ "$staged/scripts/lib/health-checks.sh" "$FAKE_TRELLIS"
  [ "$status" -eq 2 ] || { echo "expected WARN (2), got $status: $output"; false; }
  [[ "$output" == *'diagnosis failed'* ]] || { echo "missing diagnosis failed: $output"; false; }
  [[ "$output" == *'resolver missing'* ]] || { echo "missing resolver missing cause: $output"; false; }

  chmod 644 "$ROSTER"
  run env -i HOME="$FAKE_HOME" TRELLIS_HOME="$FAKE_TRELLIS" PATH=/usr/bin:/bin \
    DOCKER_HOST=unix:///nonexistent/docker.sock \
    /bin/bash --noprofile --norc -c \
    '. "$1"; hc_machine_roster "$2"' _ "$staged/scripts/lib/health-checks.sh" "$FAKE_TRELLIS"
  [ "$status" -eq 1 ] || { echo "expected ERROR (1), got $status: $output"; false; }
  [[ "$output" == *'0644'* ]] || { echo "missing 0644: $output"; false; }
  [[ "$output" == *'0600'* ]] || { echo "missing 0600: $output"; false; }
  [[ "$output" == *'resolver missing'* ]] || { echo "missing resolver missing cause: $output"; false; }
  [ "$(file_mode "$ROSTER")" = "0644" ]
  [ "$(file_sha "$ROSTER")" = "$before_sha" ]
}

@test "missing schema reports diagnosis failure instead of OK and still reports bad mode" {
  staged="$BATS_TEST_TMPDIR/no-schema"
  stage_minimal_health_checks "$staged" 1 0
  write_valid_roster
  before_sha="$(file_sha "$ROSTER")"

  run env -i HOME="$FAKE_HOME" TRELLIS_HOME="$FAKE_TRELLIS" PATH=/usr/bin:/bin \
    DOCKER_HOST=unix:///nonexistent/docker.sock \
    /bin/bash --noprofile --norc -c \
    '. "$1"; hc_machine_roster "$2"' _ "$staged/scripts/lib/health-checks.sh" "$FAKE_TRELLIS"
  [ "$status" -eq 2 ] || { echo "expected WARN (2), got $status: $output"; false; }
  [[ "$output" == *'diagnosis failed'* ]] || { echo "missing diagnosis failed: $output"; false; }
  [[ "$output" == *'FileNotFoundError'* ]] || { echo "missing FileNotFoundError: $output"; false; }

  chmod 644 "$ROSTER"
  run env -i HOME="$FAKE_HOME" TRELLIS_HOME="$FAKE_TRELLIS" PATH=/usr/bin:/bin \
    DOCKER_HOST=unix:///nonexistent/docker.sock \
    /bin/bash --noprofile --norc -c \
    '. "$1"; hc_machine_roster "$2"' _ "$staged/scripts/lib/health-checks.sh" "$FAKE_TRELLIS"
  [ "$status" -eq 1 ] || { echo "expected ERROR (1), got $status: $output"; false; }
  [[ "$output" == *'0644'* ]] || { echo "missing 0644: $output"; false; }
  [[ "$output" == *'0600'* ]] || { echo "missing 0600: $output"; false; }
  [[ "$output" == *'FileNotFoundError'* ]] || { echo "missing FileNotFoundError: $output"; false; }
  [ "$(file_mode "$ROSTER")" = "0644" ]
  [ "$(file_sha "$ROSTER")" = "$before_sha" ]
}

@test "python3 exiting nonzero with no output reports diagnosis failure and still reports bad mode" {
  fake_bin="$BATS_TEST_TMPDIR/fake-python-bin"
  mkdir -p "$fake_bin"
  cat > "$fake_bin/python3" <<'SH'
#!/bin/sh
exit 1
SH
  chmod 700 "$fake_bin/python3"
  write_valid_roster
  before_sha="$(file_sha "$ROSTER")"

  run env -i HOME="$FAKE_HOME" TRELLIS_HOME="$FAKE_TRELLIS" PATH="$fake_bin:/usr/bin:/bin" \
    DOCKER_HOST=unix:///nonexistent/docker.sock \
    /bin/bash --noprofile --norc -c \
    '. "$1"; hc_machine_roster "$2"' _ "$HEALTH_CHECKS" "$FAKE_TRELLIS"
  [ "$status" -eq 2 ] || { echo "expected WARN (2), got $status: $output"; false; }
  [[ "$output" == *'diagnosis failed'* ]] || { echo "missing diagnosis failed: $output"; false; }
  [[ "$output" == *'python3 exited 1'* ]] || { echo "missing exit code: $output"; false; }

  chmod 644 "$ROSTER"
  run env -i HOME="$FAKE_HOME" TRELLIS_HOME="$FAKE_TRELLIS" PATH="$fake_bin:/usr/bin:/bin" \
    DOCKER_HOST=unix:///nonexistent/docker.sock \
    /bin/bash --noprofile --norc -c \
    '. "$1"; hc_machine_roster "$2"' _ "$HEALTH_CHECKS" "$FAKE_TRELLIS"
  [ "$status" -eq 1 ] || { echo "expected ERROR (1), got $status: $output"; false; }
  [[ "$output" == *'0644'* ]] || { echo "missing 0644: $output"; false; }
  [[ "$output" == *'0600'* ]] || { echo "missing 0600: $output"; false; }
  [[ "$output" == *'python3 exited 1'* ]] || { echo "missing exit code: $output"; false; }
  [ "$(file_mode "$ROSTER")" = "0644" ]
  [ "$(file_sha "$ROSTER")" = "$before_sha" ]
}

@test "deeply nested roster causing RecursionError reports ERROR and preserves bad mode" {
  "$PYTHON" -IB -c 'import pathlib, sys; pathlib.Path(sys.argv[1]).write_text("[" * 200000 + "]" * 200000, encoding="utf-8")' "$ROSTER"
  chmod 600 "$ROSTER"
  before_sha="$(file_sha "$ROSTER")"

  run_hc_machine_roster
  [ "$status" -eq 1 ] || { echo "expected ERROR (1), got $status: $output"; false; }
  [[ "$output" == *'RecursionError'* ]] || { echo "missing RecursionError: $output"; false; }
  [[ "$output" != *'[[[['* ]] || { echo "deep roster content leaked: $output"; false; }
  [ "$(file_mode "$ROSTER")" = "0600" ]
  [ "$(file_sha "$ROSTER")" = "$before_sha" ]

  chmod 644 "$ROSTER"
  run_hc_machine_roster
  [ "$status" -eq 1 ] || { echo "expected ERROR (1), got $status: $output"; false; }
  [[ "$output" == *'0644'* ]] || { echo "missing 0644: $output"; false; }
  [[ "$output" == *'0600'* ]] || { echo "missing 0600: $output"; false; }
  [[ "$output" == *'RecursionError'* ]] || { echo "missing RecursionError: $output"; false; }
  [ "$(file_mode "$ROSTER")" = "0644" ]
  [ "$(file_sha "$ROSTER")" = "$before_sha" ]
}

@test "portable doctor runs hc_machine_roster under local machine state and stays read-only" {
  t25_setup_attachment_fixture
  fixture_roster="$T25_TRELLIS_HOME/roster.json"
  cat > "$fixture_roster" <<'JSON'
{
  "schema_version": 1,
  "operator_extra": 1,
  "machine": {
    "label": "fixture-host"
  },
  "routes": {
    "unknown-seat": [
      {
        "harness": "pi",
        "provider": "google-ai-ultra"
      }
    ]
  }
}
JSON
  chmod 644 "$fixture_roster"
  before_sha="$(file_sha "$fixture_roster")"

  run t25_attachment_env env DOCKER_HOST=unix:///nonexistent/docker.sock \
    bash "$DOCTOR" --home "$T25_TRELLIS_HOME"
  [ "$status" -ne 0 ] || { echo "expected nonzero doctor exit: $output"; false; }
  t25_contains "$output" 'machine roster:'
  t25_contains "$output" '0644'
  t25_contains "$output" '0600'
  t25_contains "$output" 'roster.operator_extra'
  t25_contains "$output" 'roster.routes.unknown-seat'
  [ "$(file_mode "$fixture_roster")" = "0644" ]
  [ "$(file_sha "$fixture_roster")" = "$before_sha" ]
}
