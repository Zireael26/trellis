#!/usr/bin/env bats

PROMPT="$BATS_TEST_DIRNAME/../../scheduled-tasks/fleet-process-audit/prompt.md"

@test "unlogged owner-side decision requires evidence of a consequential decision and verified absence of its log entry" {
  local filter cases
  filter=$(awk '/^```$/ { code=0 } code; /^```jq$/ { code=1 }' "$PROMPT")
  cases='[
    {"recent_commits":2,"decisions":[]},
    {"decisions":[{"evidence":"abc123 changes rollback ownership","logged":false}]},
    {"decisions":[{"evidence":"abc123 changes rollback ownership","logged":true}]},
    {"decisions":[{"evidence":"abc123 changes rollback ownership","logged":null}]},
    {"decisions":[{"evidence":"","logged":false}]}
  ]'
  run jq -c "map($filter)" <<< "$cases"
  [ "$status" -eq 0 ]
  [ "$output" = '[false,true,false,false,false]' ]
}

@test "prompt defines one-file spec drift and contains no retired autonomy levels" {
  grep -Fq '### 2. One-file spec drift' "$PROMPT"
  grep -Fq '### 4. Unlogged owner-side decision' "$PROMPT"
  ! grep -Eq 'L[1-5]|spec-gate-audit\.log' "$PROMPT"
}

@test "the template declares a full loop-safety stanza" {
  local stanza key
  stanza=$(awk '/^## / { loop = ($0 == "## Loop safety") } loop' "$PROMPT")
  for key in '`max_iterations`' '`no_progress_iterations`' '`budget_ceiling_usd`' '**Progress signal:**'; do
    grep -Fq -- "- $key" <<< "$stanza" || { echo "missing $key in Loop safety"; false; }
  done
}

@test "check 4 names all five decision-log kinds and treats choice consistently" {
  local sec kind
  sec=$(awk '/^### / { c4 = ($0 == "### 4. Unlogged owner-side decision") } c4' "$PROMPT")
  run grep -F 'the four kinds' <<< "$sec"
  [ "$status" -ne 0 ] || { echo "stale four kinds in check 4: $output"; false; }
  grep -Fq 'the five kinds' <<< "$sec"
  for kind in '`owner`' '`exception`' '`action`' '`rejected`' '`choice`'; do
    grep -Fq -- "$kind" <<< "$sec" || { echo "missing $kind in check 4"; false; }
  done
  grep -Fq 'For a lasting' <<< "$sec"
}
