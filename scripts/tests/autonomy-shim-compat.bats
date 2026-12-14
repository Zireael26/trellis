#!/usr/bin/env bats
# 1.6.x compat (spec 087 T16, SC-4): a 1.6.1 show-config.sh against a 1.7.0
# payload must not exit 4 (TRELLIS_EX_STATE). v1.6.1 show-config.sh:850-852
# probes the payload resolver for three functions and notes STATE when any
# is missing; :860 then calls _se_resolve_autonomy and :875-876 read preset
# frontmatter through _se_autonomy_frontmatter_value; :911 validates a
# session override with _se_valid_autonomy_level. This suite replays that
# exact probe sequence against both shim twins, against the shipped
# presets, and runs the real v1.6.1 show_config_validate_active_presets
# (pinned extract in fixtures/v161-show-config-autonomy.sh) over them.

ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
SANDBOX=""

setup() {
  SANDBOX="$(mktemp -d)"
  SANDBOX="$(cd "$SANDBOX" && pwd -P)"
  mkdir -p "$SANDBOX/project/.claude" "$SANDBOX/payload/core-rules/presets"
  printf '5\n' > "$SANDBOX/project/.claude/session-autonomy"
  printf '%s\n' '---' 'always_ask_add: []' '---' > "$SANDBOX/payload/core-rules/presets/experimental-loose.md"
}

teardown() {
  if [ -n "${SANDBOX:-}" ] && [ -d "$SANDBOX" ]; then
    rm -rf "$SANDBOX"
  fi
}

@test "1.6.1 show-config probe sequence exits 0 against the 1.7.0 shim (both twins)" {
  local helper preset
  for helper in "$ROOT/core-rules/hooks/lib/autonomy.sh" "$ROOT/core-rules/codex/hooks/lib/autonomy.sh"; do
    # Each shipped preset, not a synthetic one: a preset that lost its
    # frontmatter block or grew a live autonomy_default/ceiling key fails here.
    for preset in compliance-strict experimental-loose; do
    run bash -c '
      . "$1" || exit 44
      type _se_resolve_autonomy >/dev/null 2>&1 || exit 45
      type _se_autonomy_frontmatter_value >/dev/null 2>&1 || exit 46
      type _se_valid_autonomy_level >/dev/null 2>&1 || exit 47
      _se_resolve_autonomy "$2" || exit 48
      [ "$AUTONOMY_LEVEL" = 3 ] || exit 49
      preset_default="$(_se_autonomy_frontmatter_value "$3" autonomy_default)"
      preset_ceiling="$(_se_autonomy_frontmatter_value "$3" autonomy_ceiling)"
      [ -z "$preset_default" ] && [ -z "$preset_ceiling" ] || exit 50
      session_override="$(head -1 "$2/.claude/session-autonomy" | tr -d "[:space:]")"
      _se_valid_autonomy_level "$session_override" || exit 51
      printf "level=%s name=%s ceiling=%s clamped=%s\n" \
        "$AUTONOMY_LEVEL" "$AUTONOMY_NAME" "$AUTONOMY_CEILING" "$AUTONOMY_CLAMPED"
    ' _ "$helper" "$SANDBOX/project" "$ROOT/core-rules/presets/$preset.md"
    [ "$status" -eq 0 ] || { echo "helper=$helper preset=$preset status=$status output=$output"; false; }
    [ "$output" = "level=3 name=Standard ceiling=5 clamped=0" ]
    done
  done
}

@test "v1.6.1 validate_active_presets accepts the shipped presets" {
  printf '%s\n' '{"presets":["compliance-strict","experimental-loose"]}' \
    > "$SANDBOX/project/.trellis.json"
  run bash -c '
    . "$1"
    show_config_validate_active_presets "$2" "$3"
  ' _ "$ROOT/scripts/tests/fixtures/v161-show-config-autonomy.sh" \
    "$SANDBOX/project/.trellis.json" "$ROOT"
  [ "$status" -eq 0 ] || { echo "status=$status output=$output"; false; }
}

@test "v1.6.1 validate_active_presets rejects a preset that loses its frontmatter block" {
  mkdir -p "$SANDBOX/payload/core-rules/presets"
  tail -n +2 "$ROOT/core-rules/presets/compliance-strict.md" \
    > "$SANDBOX/payload/core-rules/presets/compliance-strict.md"
  printf '%s\n' '{"presets":["compliance-strict"]}' > "$SANDBOX/project/.trellis.json"
  run bash -c '
    . "$1"
    show_config_validate_active_presets "$2" "$3" || { printf "%s" "$SHOW_CONFIG_PRESET_ERROR"; exit 9; }
  ' _ "$ROOT/scripts/tests/fixtures/v161-show-config-autonomy.sh" \
    "$SANDBOX/project/.trellis.json" "$SANDBOX/payload"
  [ "$status" -eq 9 ] || { echo "status=$status output=$output"; false; }
  [[ "$output" == *"malformed frontmatter"* ]] || { echo "$output"; false; }
}

@test "v1.6.1 validate_active_presets rejects a selected preset missing from the payload" {
  printf '%s\n' '{"presets":["no-such-preset"]}' > "$SANDBOX/project/.trellis.json"
  run bash -c '
    . "$1"
    show_config_validate_active_presets "$2" "$3" || { printf "%s" "$SHOW_CONFIG_PRESET_ERROR"; exit 9; }
  ' _ "$ROOT/scripts/tests/fixtures/v161-show-config-autonomy.sh" \
    "$SANDBOX/project/.trellis.json" "$ROOT"
  [ "$status" -eq 9 ] || { echo "status=$status output=$output"; false; }
  [[ "$output" == *"is missing"* ]] || { echo "$output"; false; }
}

@test "pinned v1.6.1 extract matches the tag byte for byte" {
  if ! git -C "$ROOT" cat-file -e 'v1.6.1^{commit}' 2>/dev/null; then
    skip "v1.6.1 tag not present in this checkout"
  fi
  run bash -c '
    git -C "$1" show v1.6.1:scripts/show-config.sh | sed -n "221,300p" > "$2"
    sed -n "/^show_config_valid_autonomy_level/,\$p" "$3" > "$4"
    cmp -s "$2" "$4"
  ' _ "$ROOT" "$SANDBOX/tag-body.sh" "$ROOT/scripts/tests/fixtures/v161-show-config-autonomy.sh" "$SANDBOX/fixture-body.sh"
  [ "$status" -eq 0 ] || { echo "pinned extract drifted from v1.6.1 lines 221-300"; false; }
}

@test "shim twins are byte identical" {
  run cmp -s "$ROOT/core-rules/hooks/lib/autonomy.sh" "$ROOT/core-rules/codex/hooks/lib/autonomy.sh"
  [ "$status" -eq 0 ]
}
