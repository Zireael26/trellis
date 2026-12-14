#!/usr/bin/env bats
# 1.7.0 deprecated policy keys (spec 087 T14/T16, SC-3/SC-4):
# `mandatory_pipeline` (+ thresholds) and `autonomy` / `autonomy_default`
# stay valid in .trellis.json / trellis.config.json for 1.6.x compat and are
# accepted-and-ignored. Doctor reports them as INFO. A project carrying
# mandatory_pipeline.enabled with a 500-line change and no spec pushes:
# in the rendered 1.7.0 shape no spec-gate hook is deployed for pre-push to
# run. The stronger stale-hook form below deploys a blocking spec-gate.sh
# and asserts it is never run; that is RED on this branch alone (the
# pre-push spec step is removed by T11 in u170-onespec, same batch) and
# GREEN once T11 lands.

ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
ZERO=0000000000000000000000000000000000000000

setup() {
  SANDBOX="$(mktemp -d)"
  SANDBOX="$(cd "$SANDBOX" && pwd -P)"
  PROJECT="$SANDBOX/project"
  mkdir -p "$PROJECT"
}

teardown() {
  if [ -n "${SANDBOX:-}" ] && [ -d "$SANDBOX" ]; then
    rm -rf "$SANDBOX"
  fi
}

@test "doctor helper: autonomy + mandatory_pipeline report INFO naming both keys" {
  printf '%s\n' '{"schema_version":1,"project_id":"fixture","autonomy":4,"mandatory_pipeline":{"enabled":true,"spec_required_diff_lines":80,"surgical_max_diff_lines":400}}' \
    > "$PROJECT/.trellis.json"
  run bash -c '
    . "$1"
    hc_deprecated_policy_keys "$2"
  ' _ "$ROOT/scripts/lib/health-checks.sh" "$PROJECT"
  [ "$status" -eq "${HC_INFO:-3}" ] || { echo "status=$status output=$output"; false; }
  [[ "$output" == *"autonomy mandatory_pipeline"* ]] || { echo "$output"; false; }
  [[ "$output" == *"accepted and ignored"* ]] || { echo "$output"; false; }
}

@test "doctor helper: silent when neither deprecated key is set" {
  printf '%s\n' '{"schema_version":1,"project_id":"fixture"}' > "$PROJECT/.trellis.json"
  run bash -c '
    . "$1"
    hc_deprecated_policy_keys "$2"
  ' _ "$ROOT/scripts/lib/health-checks.sh" "$PROJECT"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "doctor helper: silent without a manifest and on an unparseable manifest" {
  run bash -c '
    . "$1"
    hc_deprecated_policy_keys "$2"
  ' _ "$ROOT/scripts/lib/health-checks.sh" "$PROJECT"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  printf 'not json\n' > "$PROJECT/.trellis.json"
  run bash -c '
    . "$1"
    hc_deprecated_policy_keys "$2"
  ' _ "$ROOT/scripts/lib/health-checks.sh" "$PROJECT"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "doctor helper: fleet policy file keys report INFO naming autonomy_default and mandatory_pipeline" {
  printf '%s\n' '{"schema_version":2,"harnesses":["claude"],"autonomy_default":5,"mandatory_pipeline":{"enabled":true}}' \
    > "$SANDBOX/trellis.config.json"
  run bash -c '
    . "$1"
    hc_deprecated_policy_file_keys "$2"
  ' _ "$ROOT/scripts/lib/health-checks.sh" "$SANDBOX/trellis.config.json"
  [ "$status" -eq "${HC_INFO:-3}" ] || { echo "status=$status output=$output"; false; }
  [[ "$output" == *"deprecated policy keys in trellis.config.json: autonomy_default mandatory_pipeline"* ]] || { echo "$output"; false; }
  [[ "$output" == *"accepted and ignored"* ]] || { echo "$output"; false; }
}

@test "doctor helper: fleet resolution reads autonomy_default from the source checkout policy" {
  mkdir -p "$SANDBOX/source" "$SANDBOX/home"
  printf '%s\n' '{"schema_version":2,"harnesses":["claude"],"autonomy_default":2}' \
    > "$SANDBOX/source/trellis.config.json"
  printf '{"schema_version":1,"source_root":"%s"}\n' "$SANDBOX/source" > "$SANDBOX/home/config.json"
  run bash -c '
    . "$1"
    hc_deprecated_fleet_policy_keys "$2"
  ' _ "$ROOT/scripts/lib/health-checks.sh" "$SANDBOX/home"
  [ "$status" -eq "${HC_INFO:-3}" ] || { echo "status=$status output=$output"; false; }
  [[ "$output" == *"autonomy_default"* ]] || { echo "$output"; false; }
}

@test "doctor helper: fleet resolution skips a source_root that fails canonicalization" {
  mkdir -p "$SANDBOX/source" "$SANDBOX/home"
  printf '%s\n' '{"schema_version":2,"harnesses":["claude"],"autonomy_default":2}' \
    > "$SANDBOX/source/trellis.config.json"
  printf '{"schema_version":1,"source_root":"%s/./source"}\n' "$SANDBOX" > "$SANDBOX/home/config.json"
  run bash -c '
    . "$1"
    hc_deprecated_fleet_policy_keys "$2"
  ' _ "$ROOT/scripts/lib/health-checks.sh" "$SANDBOX/home"
  [ "$status" -eq 0 ] || { echo "status=$status output=$output"; false; }
  [ -z "$output" ] || { echo "$output"; false; }
}

@test "doctor helper: fleet resolution is silent without deprecated keys, config, or source_root" {
  mkdir -p "$SANDBOX/source" "$SANDBOX/home"
  printf '%s\n' '{"schema_version":2,"harnesses":["claude"]}' > "$SANDBOX/source/trellis.config.json"
  printf '{"schema_version":1,"source_root":"%s"}\n' "$SANDBOX/source" > "$SANDBOX/home/config.json"
  run bash -c '
    . "$1"
    hc_deprecated_fleet_policy_keys "$2"
  ' _ "$ROOT/scripts/lib/health-checks.sh" "$SANDBOX/home"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  printf '%s\n' '{"schema_version":1}' > "$SANDBOX/home/config.json"
  run bash -c '
    . "$1"
    hc_deprecated_fleet_policy_keys "$2"
  ' _ "$ROOT/scripts/lib/health-checks.sh" "$SANDBOX/home"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "fleet policy template and schema carry no live slider text" {
  run jq -e 'has("autonomy_default") | not' "$ROOT/core-rules/templates/trellis.config.json.example"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run jq -r '.properties.autonomy_default.description, .properties.autonomy.description' \
    "$ROOT/scripts/lib/trellis.config.schema.json"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Deprecated in 1.7.0"* ]] || { echo "$output"; false; }
  [[ "$output" != *"pedagogical"* ]] || { echo "$output"; false; }
  [[ "$output" != *"autonomy_ceiling"* ]] || { echo "$output"; false; }
  [[ "$output" != *"clamp"* ]] || { echo "$output"; false; }
}

@test "manifest validator accepts autonomy and mandatory_pipeline thresholds (ignored, not rejected)" {
  printf '%s\n' '{"schema_version":1,"project_id":"fixture","autonomy":4,"mandatory_pipeline":{"enabled":true,"spec_required_diff_lines":80,"surgical_max_diff_lines":400}}' \
    > "$PROJECT/.trellis.json"
  run bash -c '
    . "$1"
    local_registry_manifest_project_id "$2"
  ' _ "$ROOT/scripts/lib/local-registry.sh" "$PROJECT/.trellis.json"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$output" = fixture ]
}

@test "policy validator accepts autonomy_default and mandatory_pipeline (ignored, not rejected)" {
  local policy="$SANDBOX/trellis.config.json"
  printf '%s\n' '{"schema_version":2,"maintainer_name":"Fixture","github_user":"fixture","harnesses":["claude"],"autonomy_default":2,"mandatory_pipeline":{"enabled":true,"spec_required_diff_lines":80,"surgical_max_diff_lines":400}}' \
    > "$policy"
  run bash -c '
    fallback_fn="$(awk '\''/^_pgcfg_validate_policy_fallback\(\) \{/,/^}/'\'' "$1")"
    eval "$fallback_fn"
    _pgcfg_validate_policy_fallback "$2" "$3"
  ' _ "$ROOT/scripts/lib/config-load.sh" "$policy" "$ROOT/scripts/lib/trellis.config.schema.json"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "a 500-line push ignores a stale deployed spec-gate.sh (T11-strengthened, red until T11)" {
  git -C "$PROJECT" init -q -b main
  git -C "$PROJECT" config user.email deprecated@test.invalid
  git -C "$PROJECT" config user.name deprecated-test
  mkdir -p "$PROJECT/.claude/skills/process-gate/scripts/lib" "$PROJECT/.claude/hooks"
  cp "$ROOT/core-rules/skills/process-gate/scripts/lib/diff-base.sh" \
    "$PROJECT/.claude/skills/process-gate/scripts/lib/"
  cat > "$PROJECT/.claude/skills/process-gate/scripts/run-all.sh" <<'SH'
#!/usr/bin/env bash
printf '## process-gate verdict (mode=push)\n\nOverall: MERGEABLE\n'
exit 0
SH
  # A stale 1.6.x spec-gate left behind by an earlier render: if pre-push
  # still runs the spec step, this blocks the push and leaves its marker.
  cat > "$PROJECT/.claude/hooks/spec-gate.sh" <<'SH'
#!/usr/bin/env bash
touch "$(dirname "$0")/spec-gate-ran"
echo "stale spec-gate blocking" >&2
exit 1
SH
  printf '/.claude/\n' > "$PROJECT/.git/info/exclude"
  printf '%s\n' '{"schema_version":1,"project_id":"fixture","mandatory_pipeline":{"enabled":true,"spec_required_diff_lines":80,"surgical_max_diff_lines":400}}' \
    > "$PROJECT/.trellis.json"
  printf 'seed\n' > "$PROJECT/seed.txt"
  git -C "$PROJECT" add -A
  git -C "$PROJECT" commit -qm seed
  base="$(git -C "$PROJECT" rev-parse HEAD)"
  git -C "$PROJECT" switch -qc feature
  git -C "$PROJECT" update-ref refs/remotes/origin/main "$base"
  seq 1 500 > "$PROJECT/big.txt"
  git -C "$PROJECT" add -A
  git -C "$PROJECT" commit -qm "big change"
  head="$(git -C "$PROJECT" rev-parse HEAD)"
  [ -f "$PROJECT/.claude/hooks/spec-gate.sh" ]

  run env -i PATH="$PATH" HOME="$SANDBOX" sh -c \
    'cd "$1" && sh "$2" origin https://example.invalid/repo.git <<EOF
refs/heads/feature $3 refs/heads/feature $4
EOF' _ "$PROJECT" "$ROOT/core-rules/githooks/pre-push" "$head" "$ZERO"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" != *"spec-gate blocked"* ]] || { echo "$output"; false; }
  [ ! -e "$PROJECT/.claude/hooks/spec-gate-ran" ]
}

@test "a 500-line push with mandatory_pipeline enabled and no spec is not blocked by the key" {
  git -C "$PROJECT" init -q -b main
  git -C "$PROJECT" config user.email deprecated@test.invalid
  git -C "$PROJECT" config user.name deprecated-test
  mkdir -p "$PROJECT/.claude/skills/process-gate/scripts/lib"
  cp "$ROOT/core-rules/skills/process-gate/scripts/lib/diff-base.sh" \
    "$PROJECT/.claude/skills/process-gate/scripts/lib/"
  cat > "$PROJECT/.claude/skills/process-gate/scripts/run-all.sh" <<'SH'
#!/usr/bin/env bash
printf '## process-gate verdict (mode=push)\n\nOverall: MERGEABLE\n'
exit 0
SH
  printf '/.claude/\n' > "$PROJECT/.git/info/exclude"
  printf '%s\n' '{"schema_version":1,"project_id":"fixture","mandatory_pipeline":{"enabled":true,"spec_required_diff_lines":80,"surgical_max_diff_lines":400}}' \
    > "$PROJECT/.trellis.json"
  printf 'seed\n' > "$PROJECT/seed.txt"
  git -C "$PROJECT" add -A
  git -C "$PROJECT" commit -qm seed
  base="$(git -C "$PROJECT" rev-parse HEAD)"
  git -C "$PROJECT" switch -qc feature
  git -C "$PROJECT" update-ref refs/remotes/origin/main "$base"
  seq 1 500 > "$PROJECT/big.txt"
  git -C "$PROJECT" add -A
  git -C "$PROJECT" commit -qm "big change"
  head="$(git -C "$PROJECT" rev-parse HEAD)"
  [ ! -e "$PROJECT/.claude/hooks/spec-gate.sh" ]

  run env -i PATH="$PATH" HOME="$SANDBOX" sh -c \
    'cd "$1" && sh "$2" origin https://example.invalid/repo.git <<EOF
refs/heads/feature $3 refs/heads/feature $4
EOF' _ "$PROJECT" "$ROOT/core-rules/githooks/pre-push" "$head" "$ZERO"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" != *"spec-gate blocked"* ]] || { echo "$output"; false; }
  git -C "$PROJECT" rev-parse HEAD >/dev/null
  [ -n "$base" ]
  [ -n "$head" ]
}
