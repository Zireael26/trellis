#!/usr/bin/env bats

ROOT="$(CDPATH='' cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
CHECK="$ROOT/scripts/check-prose-line-citations.sh"

setup() {
  FIX="$BATS_TEST_TMPDIR/root"
  mkdir -p "$FIX/core-rules/hooks/lib" "$FIX/core-rules/hooks/tests" "$FIX/native/trellis-hooks/src"
}

@test "a hook citing the root by line number fails and is named" {
  printf 'emit_block receipts "paste the marker (CLAUDE.md:43)"\n' > "$FIX/core-rules/hooks/lib/stop.sh"
  run bash "$CHECK" "$FIX"
  [ "$status" -eq 1 ]
  [[ "$output" == *"core-rules/hooks/lib/stop.sh:1:"* ]] || false
}

@test "native sources and AGENTS.md citations are covered too" {
  printf '// see AGENTS.md:57\n' > "$FIX/native/trellis-hooks/src/stop.rs"
  run bash "$CHECK" "$FIX"
  [ "$status" -eq 1 ]
  [[ "$output" == *"native/trellis-hooks/src/stop.rs:1:"* ]] || false
}

@test "section-name citations, tests and bare file names pass" {
  printf 'paste the marker (CLAUDE.md, Definition of done)\n' > "$FIX/core-rules/hooks/lib/stop.sh"
  printf 'assert CLAUDE.md:43 stays out of messages\n' > "$FIX/core-rules/hooks/tests/fixture.bats"
  run bash "$CHECK" "$FIX"
  [ "$status" -eq 0 ]
}
