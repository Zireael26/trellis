#!/usr/bin/env bats
# Source-only observations; run in a private copied source under the OS fence.
# Never invoke doctor, providers, native CLIs, or live fleet operations.
setup() {
  SOURCE="$(cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
  LIBRARY="$SOURCE/scripts/lib/health-checks.sh"
  # shellcheck disable=SC1090
  . "$LIBRARY"
}

_observe() {
  bash -c '. "$1"; hc_harness_capability_observation "$2" "$3" "$4" "$5"' \
    bash "$LIBRARY" "$@"
}

_claims() {
  local installation="$1"; shift
  local expected="" harness
  for harness in "$@"; do
    expected="${expected}${expected:+$'\n'}harness-capability: $harness installation=$installation; native-loaded=unknown; native-exercised=unknown"
    if [ "$harness" = pi ]; then
      expected="$expected"$'\n''harness-capability: pi hard Stop=unsupported (completion uses agent_before_settle refusal/continuation via .pi/extensions/trellis.ts); settled/post-action=advisory; portable post-compaction recovery=unsupported'
    elif [ "$harness" = antigravity ]; then
      expected="$expected"$'\n''harness-capability: antigravity hooks=.agents/hooks.json (SessionStart, PreInvocation, PreToolUse, PostToolUse, Stop); PreCompact=unsupported; personal ~/.gemini/antigravity/skills overrides workspace .agents/skills on name collision'
    fi
  done
  [ "$status" -eq "$HC_INFO" ] || return 1
  [ "$output" = "$expected" ] || return 1
  [[ "$output" != *enforced* ]] || false
}

_wiring() {
  python3 - "$1" <<'PY'
from pathlib import Path
import sys
text = Path(sys.argv[1]).read_text()
call = '  run_check \'  \' hc_harness_capability_observation "$harnesses" "$release_ok" "$owner_state" "$surfaces_ok" || true\n'
assert text.count(call) == 1, 'observation invocation missing or duplicated'
assert '\n  fi\n' + call + '  # The owner/native checks' in text, 'observation must be unconditional after native checks'
assert text.index('run_check \'  \' hc_portable_native_surfaces') < text.index(call) < text.index('  row_diagnostics_ok=false')
PY
}

@test "each selected single harness reports verified installation but unknown native outcomes" {
  local harness
  for harness in claude codex pi antigravity; do
    run _observe "[\"$harness\"]" true attached true
    _claims verified "$harness"
  done
}

@test "mixed selections are bounded to selected harnesses including fixed Pi limitations" {
  run _observe '["claude","codex","pi","antigravity"]' true attached true
  _claims verified claude codex pi antigravity
  run _observe '["pi","claude"]' true attached true
  _claims verified pi claude
}

@test "each failed prerequisite leaves installation unverified without changing native unknown" {
  run _observe '["claude","codex","pi"]' false attached true
  _claims unverified claude codex pi
  local owner
  for owner in missing runtime-missing conflict; do
    run _observe '["claude","codex","pi"]' true "$owner" true
    _claims unverified claude codex pi
  done
  run _observe '["claude","codex","pi"]' true attached false
  _claims unverified claude codex pi
}

@test "doctor actually wires observation after structural verification" {
  _wiring "$SOURCE/scripts/doctor.sh"
}

@test "removing actual doctor invocation fails wiring assertion not syntax or setup" {
  local mutant="$BATS_TEST_TMPDIR/doctor-without-observation.sh"
  python3 - "$SOURCE/scripts/doctor.sh" "$mutant" <<'PY'
from pathlib import Path
import sys
text = Path(sys.argv[1]).read_text()
lines = text.splitlines(keepends=True)
removed = [line for line in lines if "run_check '  ' hc_harness_capability_observation " in line]
assert len(removed) == 1
Path(sys.argv[2]).write_text(text.replace(removed[0], ''))
PY
  bash -n "$mutant"
  run _wiring "$mutant"
  [ "$status" -eq 1 ]
  [[ "$output" == *"AssertionError: observation invocation missing or duplicated"* ]] || false
}

@test "false native and installation claims fail business assertions with helper still INFO" {
  local original="$LIBRARY" mutation
  for mutation in native installation pi; do
    LIBRARY="$BATS_TEST_TMPDIR/$mutation.sh"
    python3 - "$original" "$LIBRARY" "$mutation" <<'PY'
from pathlib import Path
import sys
text = Path(sys.argv[1]).read_text()
old, new = {
    'native': ('native-loaded=unknown; native-exercised=unknown', 'native-loaded=enforced; native-exercised=enforced'),
    'installation': ('local installation=unverified harness', 'local installation=verified harness'),
    'pi': ('pi hard Stop=unsupported (completion uses agent_before_settle refusal/continuation via .pi/extensions/trellis.ts);', 'pi hard Stop=enforced;'),
}[sys.argv[3]]
assert text.count(old) == 1
Path(sys.argv[2]).write_text(text.replace(old, new))
PY
    bash -n "$LIBRARY"
    run _observe '["claude","codex","pi"]' false attached true
    [ "$status" -eq "$HC_INFO" ]
    [[ "$output" == *"harness-capability: claude installation="* ]] || false
    if _claims unverified claude codex pi; then
      printf 'business assertion accepted %s mutation\n' "$mutation" >&2
      return 1
    fi
  done
}

@test "hc_harness_reload_and_trust reports per-harness reload steps and trust status and doctor wires it" {
  local proj="$BATS_TEST_TMPDIR/proj" cfg="$BATS_TEST_TMPDIR/codex.toml"
  export PI_CODING_AGENT_DIR="$BATS_TEST_TMPDIR/pi"
  mkdir -p "$proj" "$PI_CODING_AGENT_DIR"
  printf '%s\n' '{"defaultProjectTrust":"always"}' > "$PI_CODING_AGENT_DIR/settings.json"
  run bash -c '. "$1"; hc_harness_reload_and_trust "$2" "$3" "$4"' \
    bash "$LIBRARY" '["claude","codex","pi","antigravity"]' "$proj" "$cfg"
  [ "$status" -eq "$HC_INFO" ] || { echo "status=$status output=$output"; return 1; }
  [[ "$output" == *"harness-reload: claude"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"/hooks"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"harness-reload: codex"*"codex resume"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"project-trust=unknown"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"hook-trust=unverified"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"harness-reload: pi"*"/reload"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"harness-reload: antigravity"*"/hooks"* ]] || { echo "$output"; return 1; }
  [[ "$output" != *enforced* ]] || { echo "$output"; return 1; }

  # Explicit Codex config.toml project trust + hooks intent are observed honestly.
  printf '[features]\nhooks = true\n\n[projects."%s"]\ntrust_level = "trusted"\n' "$proj" > "$cfg"
  run bash -c '. "$1"; hc_harness_reload_and_trust "$2" "$3" "$4"' \
    bash "$LIBRARY" '["codex"]' "$proj" "$cfg"
  [ "$status" -eq "$HC_INFO" ] || { echo "status=$status output=$output"; return 1; }
  [[ "$output" == *"project-trust=trusted"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"hooks-feature=true"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"hook-trust=unverified"* ]] || { echo "$output"; return 1; }

  # Explicit untrusted project or hooks = false escalates to WARN without claiming enforcement.
  printf '[features]\nhooks = false\n\n[projects."%s"]\ntrust_level = "untrusted"\n' "$proj" > "$cfg"
  run bash -c '. "$1"; hc_harness_reload_and_trust "$2" "$3" "$4"' \
    bash "$LIBRARY" '["codex"]' "$proj" "$cfg"
  [ "$status" -eq "$HC_WARN" ] || { echo "status=$status output=$output"; return 1; }
  [[ "$output" == *"project-trust=untrusted"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"hooks-feature=false"* ]] || { echo "$output"; return 1; }

  grep -Fq "run_check '  ' hc_harness_reload_and_trust \"\$harnesses\" \"\$root\" || true" "$SOURCE/scripts/doctor.sh"
}

@test "Pi reload warns about empty hooks and nearest saved trust without changing either" {
  local proj="$BATS_TEST_TMPDIR/proj" dir="$BATS_TEST_TMPDIR/pi"
  export PI_CODING_AGENT_DIR="$dir"
  mkdir -p "$proj/.pi/hooks" "$dir"
  proj="$(cd -P "$proj" && pwd -P)"
  printf '%s\n' '{"defaultProjectTrust":"always"}' > "$dir/settings.json"
  jq -n --arg p "$proj" '{($p):false,($p|split("/")|.[:-1]|join("/")):true}' > "$dir/trust.json"
  cp "$dir/trust.json" "$dir/before"
  run hc_harness_reload_and_trust '["pi"]' "$proj"
  [ "$status" -eq "$HC_WARN" ]
  [[ "$output" == *".pi/hooks"* && "$output" == *"denied"* ]] || false
  [ -d "$proj/.pi/hooks" ]
  cmp "$dir/trust.json" "$dir/before"
  rmdir "$proj/.pi/hooks"
  printf '%s\n' '{"defaultProjectTrust":"never"}' > "$dir/settings.json"
  jq -n --arg p "$proj" '{($p):null,($p|split("/")|.[:-1]|join("/")):true}' > "$dir/trust.json"
  run hc_harness_reload_and_trust '["pi"]' "$proj"
  [ "$status" -eq "$HC_INFO" ]
  rm "$dir/trust.json" "$dir/settings.json"
  run hc_harness_reload_and_trust '["pi"]' "$proj"
  [ "$status" -eq "$HC_WARN" ]
  [[ "$output" == *"may prompt"* ]] || false
  [ ! -e "$dir/trust.json" ]
}

@test "Pi reload warns on global retired hooks in the default and custom agent directory" {
  export HOME="$BATS_TEST_TMPDIR/home"
  unset PI_CODING_AGENT_DIR
  local dir proj="$BATS_TEST_TMPDIR/project"
  mkdir -p "$proj"
  for dir in "$HOME/.pi/agent" "$BATS_TEST_TMPDIR/agent override"; do
    mkdir -p "$dir/hooks"
    printf '%s\n' '{"defaultProjectTrust":"always"}' > "$dir/settings.json"
    run hc_harness_reload_and_trust '["pi"]' "$proj"
    [ "$status" -eq "$HC_WARN" ]
    [[ "$output" == *"$(printf '%q' "$dir/hooks")"* ]] || false
    [ -d "$dir/hooks" ]
    export PI_CODING_AGENT_DIR="$BATS_TEST_TMPDIR/agent override"
  done
}

@test "Pi reload distinguishes an absent file from empty or invalid trust configuration" {
  export PI_CODING_AGENT_DIR="$BATS_TEST_TMPDIR/pi"
  local dir="$PI_CODING_AGENT_DIR" proj="$BATS_TEST_TMPDIR/proj" invalid
  mkdir -p "$dir" "$proj"
  printf '%s\n' '{"defaultProjectTrust":"always"}' > "$dir/settings.json"
  run hc_harness_reload_and_trust '["pi"]' "$proj"
  [ "$status" -eq "$HC_INFO" ]
  : > "$dir/trust.json"
  run hc_harness_reload_and_trust '["pi"]' "$proj"
  [ "$status" -eq "$HC_WARN" ]
  [[ "$output" == *"unreadable configuration"* ]] || false
  printf '{}\n' > "$dir/trust.json"
  for invalid in '' '{"defaultProjectTrust":false}' '{"defaultProjectTrust":null}' '{} {}'; do
    printf '%s' "$invalid" > "$dir/settings.json"
    run hc_harness_reload_and_trust '["pi"]' "$proj"
    [ "$status" -eq "$HC_WARN" ]
    [[ "$output" == *"unreadable configuration"* ]] || false
  done
}
