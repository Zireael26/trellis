#!/usr/bin/env bats
# Spec 087 W1 (SC-1): rules deleted from the parent root in 1.7.0 stay deleted.
# Each case names one deleted rule and the text that would mean it came back.
# The record of what replaced each rule is audits/2026-12-11-rule-prune.md.

REPO_ROOT="$(CDPATH= cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
ROOT="$REPO_ROOT/core-rules/AGENTS.md"
DETAIL="$REPO_ROOT/core-rules/references/root-detail.md"

# Fail when any phrase appears in any of the files. Literal, case-insensitive.
absent() { # <phrase> <file>...
  local phrase="$1" f hits=""
  shift
  for f in "$@"; do
    grep -qiF -- "$phrase" "$f" && hits="$hits $f"
  done
  [ -z "$hits" ] || { echo "deleted rule text '$phrase' is back in:$hits"; return 1; }
}

references() { ls "$REPO_ROOT"/core-rules/references/*.md; }

@test "the parent root and its detail exist" {
  [ -f "$ROOT" ] && [ ! -L "$ROOT" ] || false
  [ -f "$DETAIL" ]
  [ "$(readlink "$REPO_ROOT/core-rules/CLAUDE.md")" = AGENTS.md ]
}

@test "multi-file refactor ceiling and phase approval are deleted" {
  absent "multi-file refactor in one response" $(references) "$ROOT"
  absent "autonomy-scoped ceiling" $(references) "$ROOT"
}

@test "rename and signature search checklist is deleted" {
  absent "search separately for" $(references) "$ROOT" "$REPO_ROOT/engineering-process.md"
  absent "barrel files, test mocks" $(references) "$ROOT"
}

@test "batch independent reads advice is deleted" {
  absent "batch independent reads" $(references) "$ROOT"
}

@test "L1-L5 autonomy text is gone from the root and its detail" {
  # core-rules/autonomy.md and the presets are W3's (SC-4 grep), not this file's.
  absent "responsibility slider" "$ROOT" "$DETAIL"
  absent "L1–L5" "$ROOT" "$DETAIL"
  absent "L1-L5" "$ROOT" "$DETAIL"
  absent "active autonomy level" "$ROOT" "$DETAIL"
  absent "autonomy_ceiling" "$ROOT" "$DETAIL"
  absent "Decisions made (L" "$ROOT" "$DETAIL"
}

@test "mandatory feature pipeline text is gone from the root and its detail" {
  absent "mandatory feature pipeline" "$ROOT" "$DETAIL"
  absent "mandatory_pipeline" "$ROOT" "$DETAIL"
  absent "/surgical" "$ROOT" "$DETAIL"
}

@test "no code-review-subagent rule remains in the root or the references" {
  absent "code-review-subagent" $(references) "$ROOT"
  absent "code-review subagent" $(references) "$ROOT"
}

@test "read gotchas at session start is deleted" {
  absent "gotchas at session start" $(references) "$ROOT"
}

@test "the retired 19,800-byte high-water sentence is gone" {
  absent "19,800" "$ROOT" "$DETAIL"
}

@test "single-incident rules without a live setting or guard stay" {
  # F9: delete these only once their deny setting or destructive.json rule lands.
  grep -qF 'git rev-parse --show-toplevel' "$ROOT"
  grep -qF 'never `tail -f`' "$DETAIL"
}

@test "the root points at its detail, the governance rule and a 6,500-byte target" {
  grep -qF 'core-rules/references/root-detail.md' "$ROOT"
  grep -qF 'core-rules/references/rule-governance.md' "$ROOT"
  grep -qF '≤6,500 bytes' "$ROOT"
}

@test "primer markers stay paired in the root and out of the detail" {
  [ "$(grep -c '^<!-- BEGIN PRIMER SECTION -->$' "$ROOT")" -eq 1 ]
  [ "$(grep -c '^<!-- END PRIMER SECTION -->$' "$ROOT")" -eq 1 ]
  absent "PRIMER SECTION" "$DETAIL"
}
