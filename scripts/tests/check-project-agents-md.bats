#!/usr/bin/env bats

ROOT="$(CDPATH='' cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
CHECK="$ROOT/scripts/check-project-agents-md.sh"

setup() {
  PROJECT="$BATS_TEST_TMPDIR/project"
  PARENT="$BATS_TEST_TMPDIR/parent.md"
  mkdir -p "$PROJECT"
  printf '# Parent\n\n- Before editing an existing file, read it this turn.\n- Short rule.\n' > "$PARENT"
}

@test "a small project-specific rules file passes" {
  printf '# Project\n\n- Run pnpm check:arch before pushing any domain change.\n- Short rule.\n' > "$PROJECT/CLAUDE.md"
  run bash "$CHECK" "$PROJECT" "$PARENT"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "a rules file over the byte target is reported" {
  head -c 6000 /dev/zero | tr '\0' 'x' > "$PROJECT/CLAUDE.md"
  run bash "$CHECK" "$PROJECT" "$PARENT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"CLAUDE.md is 6000 bytes"* ]] || false
}

@test "a line copied from the parent layer is reported with its line number" {
  printf '# Project\n\n*   Before editing an existing   file, read it this turn.\n' > "$PROJECT/CLAUDE.md"
  run bash "$CHECK" "$PROJECT" "$PARENT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"3: Before editing an existing file, read it this turn."* ]] || false
}

@test "an AGENTS.md symlink is skipped in favour of the regular CLAUDE.md" {
  head -c 6000 /dev/zero | tr '\0' 'x' > "$PROJECT/CLAUDE.md"
  ln -s CLAUDE.md "$PROJECT/AGENTS.md"
  run bash "$CHECK" "$PROJECT" "$PARENT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"CLAUDE.md is 6000 bytes"* ]] || false
}

@test "a project with no rules file passes" {
  run bash "$CHECK" "$PROJECT" "$PARENT"
  [ "$status" -eq 0 ]
}
