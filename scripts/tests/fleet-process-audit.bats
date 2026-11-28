#!/usr/bin/env bats

PROMPT="$BATS_TEST_DIRNAME/../../scheduled-tasks/fleet-process-audit/prompt.md"

@test "silent high autonomy requires evidence of a consequential decision and verified absence of its log entry" {
  local filter cases
  filter=$(awk '/^```$/ { code=0 } code; /^```jq$/ { code=1 }' "$PROMPT")
  cases='[
    {"level":4,"recent_commits":2,"decisions":[]},
    {"level":4,"decisions":[{"evidence":"abc123 changes rollback ownership","logged":false}]},
    {"level":"L4","decisions":[{"evidence":"abc123 changes rollback ownership","logged":false}]},
    {"level":4,"decisions":[{"evidence":"abc123 changes rollback ownership","logged":true}]},
    {"level":4,"decisions":[{"evidence":"abc123 changes rollback ownership","logged":null}]},
    {"level":3,"decisions":[{"evidence":"abc123 changes rollback ownership","logged":false}]}
  ]'
  run jq -c "map($filter)" <<< "$cases"
  [ "$status" -eq 0 ]
  [ "$output" = '[false,true,true,false,false,false]' ]
}

@test "the template declares a full loop-safety stanza" {
  local stanza key
  stanza=$(awk '/^## / { loop = ($0 == "## Loop safety") } loop' "$PROMPT")
  for key in '`max_iterations`' '`no_progress_iterations`' '`budget_ceiling_usd`' '**Progress signal:**'; do
    grep -Fq -- "- $key" <<< "$stanza" || { echo "missing $key in Loop safety"; false; }
  done
}
