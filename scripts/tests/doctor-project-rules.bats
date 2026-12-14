#!/usr/bin/env bats
# hc_project_rules and hc_claudemd_budget: the root rule "project AGENTS.md (CLAUDE.md legacy):
# project-specific rules only, no duplication of the parent layer, target
# <5 KB" as a doctor row. WARN or nothing; scripts/check-project-agents-md.sh
# measures, so these cases drive the doctor function, not the script.

REPO_ROOT="$(CDPATH= cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
HEALTH_CHECKS="$REPO_ROOT/scripts/lib/health-checks.sh"

setup() {
  PROJ="$BATS_TEST_TMPDIR/project"
  mkdir -p "$PROJ"
}

rules_row() {
  run env -i HOME="$HOME" PATH=/usr/bin:/bin /bin/bash --noprofile --norc -c \
    '. "$1"; hc_project_rules "$2"' _ "$HEALTH_CHECKS" "$PROJ"
}

@test "no project rules file prints no row" {
  rules_row
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "a small project-specific AGENTS.md prints no row" {
  printf '# Project rules\n\n- Run pnpm test:unit before pushing this app.\n' > "$PROJ/AGENTS.md"
  rules_row
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "an AGENTS.md over 5 KB warns with its size" {
  awk 'BEGIN { for (i = 0; i < 200; i++) printf "- project rule number %d for this app only\n", i }' > "$PROJ/AGENTS.md"
  rules_row
  [ "$status" -eq 2 ] || { echo "$status $output"; false; }
  [[ "$output" == "project-rules: AGENTS.md is "*" bytes (target: under 5120)"* ]] || { echo "$output"; false; }
}

@test "a verbatim copy of a parent rule warns with the line count" {
  local parent_line
  parent_line="$(grep -m1 -E '^- .{60,}' "$REPO_ROOT/core-rules/AGENTS.md")"
  [ -n "$parent_line" ]
  printf '# Project rules\n\n%s\n' "$parent_line" > "$PROJ/AGENTS.md"
  rules_row
  [ "$status" -eq 2 ] || { echo "$status $output"; false; }
  [[ "$output" == "project-rules: AGENTS.md repeats the parent layer verbatim (1 lines;"* ]] || { echo "$output"; false; }
}

@test "a symlinked AGENTS.md falls back to the regular CLAUDE.md" {
  awk 'BEGIN { for (i = 0; i < 200; i++) printf "- project rule number %d for this app only\n", i }' > "$PROJ/CLAUDE.md"
  ln -s CLAUDE.md "$PROJ/AGENTS.md"
  rules_row
  [ "$status" -eq 2 ]
  [[ "$output" == "project-rules: CLAUDE.md is "* ]] || { echo "$output"; false; }
}

# --- hc_claudemd_budget: the canonical root's declared byte target ----------

budget_row() {
  run env -i HOME="$HOME" PATH=/usr/bin:/bin /bin/bash --noprofile --norc -c \
    '. "$1"; hc_claudemd_budget "$2"' _ "$HEALTH_CHECKS" "$BATS_TEST_TMPDIR/canon"
}

canon_rules() { # <declared target or ""> <bytes>
  mkdir -p "$BATS_TEST_TMPDIR/canon/core-rules"
  {
    [ -z "$1" ] || printf 'Target for this file: **≤%s bytes and ≤200 lines**.\n' "$1"
    head -c "$2" /dev/zero | tr '\0' 'x' | fold -w 400
    printf '\n'
  } > "$BATS_TEST_TMPDIR/canon/core-rules/AGENTS.md"
}

@test "budget: a root over its declared byte target warns at that target" {
  canon_rules 1,000 1200
  budget_row
  [ "$status" -eq 2 ] || { echo "$status $output"; false; }
  [[ "$output" == *"(budget: 1000)"* ]] || { echo "$output"; false; }
}

@test "budget: a root under its declared byte target passes" {
  canon_rules 6,000 5000
  budget_row
  [ "$status" -eq 0 ] || { echo "$status $output"; false; }
}

@test "budget: a declared target above 6,500 bytes cannot raise the ceiling" {
  canon_rules 19,800 7000
  budget_row
  [ "$status" -eq 2 ] || { echo "$status $output"; false; }
  [[ "$output" == *"(budget: 6500)"* ]] || { echo "$output"; false; }
}

@test "budget: with no declared target the 6,500-byte ceiling applies" {
  canon_rules "" 6000
  budget_row
  [ "$status" -eq 0 ] || { echo "$status $output"; false; }
  canon_rules "" 7000
  budget_row
  [ "$status" -eq 2 ] || { echo "$status $output"; false; }
  [[ "$output" == *"(budget: 6500)"* ]] || { echo "$output"; false; }
}

@test "budget: the shipped parent root is within the ceiling" {
  run env -i HOME="$HOME" PATH=/usr/bin:/bin /bin/bash --noprofile --norc -c \
    '. "$1"; hc_claudemd_budget "$2"' _ "$HEALTH_CHECKS" "$REPO_ROOT"
  [ "$status" -eq 0 ] || { echo "$status $output"; false; }
  [ "$(wc -c < "$REPO_ROOT/core-rules/AGENTS.md")" -le 6500 ]
}
