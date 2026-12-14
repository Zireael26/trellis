#!/usr/bin/env bats
# Spec 087 SC-12 (fix round 1): every scheduled-task halt report carries the
# four resource-signal values. A prompt whose halt clause names what the
# halt report contains must mention the resource signals; deleting that
# clause addition from any prompt fails this fixture.

bats_require_minimum_version 1.5.0

REPO_ROOT="$(git -C "$BATS_TEST_DIRNAME/../.." rev-parse --show-toplevel)"
TASKS="$REPO_ROOT/scheduled-tasks"

@test "every scheduled-task halt clause names the four resource-signal values" {
  # Clauses wrap across lines ("halt" / "report" on different lines), so
  # match on flattened text; a line-by-line grep misses those clauses.
  local prompt missing="" flattened seen=0
  for prompt in "$TASKS"/*/prompt.md; do
    flattened="$(tr '\n' ' ' < "$prompt")"
    if printf '%s' "$flattened" | grep -Eq 'halt[[:space:]]+report[[:space:]]+(naming|identifies)'; then
      seen=$((seen + 1))
      printf '%s' "$flattened" | grep -q 'resource-signal' || missing="$missing ${prompt#$REPO_ROOT/}"
    fi
  done
  [ -z "$missing" ] || { echo "halt clauses without resource signals:$missing"; false; }
  # Positive controls: the fixture must actually see halt clauses, including
  # the wrapped dep-major-upgrade-watch clause.
  [ "$seen" -ge 15 ] || { echo "only $seen halt clauses seen"; false; }
  printf '%s' "$(tr '\n' ' ' < "$TASKS/dep-major-upgrade-watch/prompt.md")" \
    | grep -Eq 'halt[[:space:]]+report[[:space:]]+naming'
}

@test "fleet-process-audit check 5 quotes the section 10 trip condition exactly" {
  local prompt="$TASKS/fleet-process-audit/prompt.md"
  grep -q '≥ 2 reverts traced to ordinary-tier changes within 2 weeks' "$prompt" || { echo "section 10 trip condition missing"; false; }
  grep -q 'Restore cross-family review for the path classes involved' "$prompt" || { echo "section 10 rollback missing"; false; }
  grep -q 'report it to the owner and roll back per §10' "$prompt" || { echo "trip handling missing"; false; }
}
