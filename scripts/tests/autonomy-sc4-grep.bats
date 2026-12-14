#!/usr/bin/env bats
# SC-4 grep fixture (spec 087 §SC-4): no level reference, no per-level reread
# budget, and no 1.7.0 sourcing of the autonomy shim. The first test keeps the
# lane-owned file list; the full-payload test scans every carrier under
# core-rules/ and scheduled-tasks/ (tests, evals, native assets, the autonomy
# shim itself and the legacy cleanup in trellis-worktree-remove.sh excepted).
#
# Inversion: reintroducing an "L4"/"L5" reference, a by_level budget entry,
# a session-autonomy read, or an autonomy.sh source line in any file below
# fails this suite.

ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"

SC4_FILES=(
  core-rules/autonomy.md
  core-rules/presets/compliance-strict.md
  core-rules/presets/experimental-loose.md
  core-rules/skills/process-gate/SKILL.md
  core-rules/skills/orchestrate/SKILL.md
  core-rules/skills/orchestrate/references/skeptical-evaluator.md
  core-rules/references/communication.md
  core-rules/skills/debrief/SKILL.md
  core-rules/hooks/rules/reread.json
  core-rules/hooks/lib/reread-guard-core.sh
  core-rules/hooks/lib/guard-rules.sh
  core-rules/codex/hooks/lib/guard-rules.sh
  core-rules/hooks/lib/session-context-core.sh
  core-rules/hooks/session-context.sh
  core-rules/codex/hooks/session-context.sh
  scripts/gen-guard-rules.py
)

@test "SC-4: no level, by_level, ceiling, or session-autonomy reference in lane-owned payload" {
  local f hits=""
  for f in "${SC4_FILES[@]}"; do
    [ -f "$ROOT/$f" ] || { echo "missing scoped file: $f"; false; }
    hits+="$(grep -En '(^|[^A-Za-z0-9])L[1-5]([^0-9]|$)|L<n>|by_level|autonomy_ceiling|session-autonomy' "$ROOT/$f" || true)"
  done
  [ -z "$hits" ] || { printf '%s\n' "$hits"; false; }
}

@test "SC-4: no level, by_level, ceiling, or session-autonomy reference anywhere in the payload" {
  local hits
  hits="$(grep -rEn '(^|[^A-Za-z0-9])L[1-5]([^0-9]|$)|L<n>|by_level|autonomy_ceiling|session-autonomy' \
    "$ROOT/core-rules" "$ROOT/scheduled-tasks" \
    | grep -vE '/tests/|/evals/|/core-rules/native/|/autonomy\.sh:|/trellis-worktree-remove\.sh:' || true)"
  [ -z "$hits" ] || { printf '%s\n' "$hits"; false; }
}

@test "SC-4: reread warn budget is flat (no by_level key)" {
  run jq -e '.warn_budget | has("by_level") | not' "$ROOT/core-rules/hooks/rules/reread.json"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run jq -r '.warn_budget.default' "$ROOT/core-rules/hooks/rules/reread.json"
  [ "$output" = "2" ]
}

@test "SC-4: native and Pi trees carry no autonomy resolver, level or per-level budget (T18)" {
  local hits
  [ ! -e "$ROOT/native/trellis-hooks/src/autonomy.rs" ] || { echo "native autonomy module is back"; false; }
  hits="$(grep -rEn '(^|[^A-Za-z0-9])L[1-5]([^0-9]|$)|L<n>|by_level|autonomy_ceiling|autonomy_default|session-autonomy|autonomy::|autonomy_level|autonomy\.sh|rereadBudget' \
    "$ROOT/native/trellis-hooks/src" "$ROOT/core-rules/pi/extensions" "$ROOT/core-rules/pi/hooks" || true)"
  [ -z "$hits" ] || { printf '%s\n' "$hits"; false; }
}

@test "SC-4: no 1.7.0 shell code sources the autonomy shim" {
  local f hits=""
  for f in \
    core-rules/hooks/lib/reread-guard-core.sh \
    core-rules/hooks/lib/session-context-core.sh \
    core-rules/hooks/session-context.sh \
    core-rules/codex/hooks/session-context.sh; do
    hits+="$(grep -En 'autonomy\.sh' "$ROOT/$f" || true)"
  done
  [ -z "$hits" ] || { printf '%s\n' "$hits"; false; }
  # The shim itself stays (1.6.x compat) and nothing else in lib/ consumes it
  # on the shell side except spec-gate-core, removed with spec-gate by T11.
  [ -f "$ROOT/core-rules/hooks/lib/autonomy.sh" ]
  [ -f "$ROOT/core-rules/codex/hooks/lib/autonomy.sh" ]
}
