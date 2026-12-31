#!/usr/bin/env bats

REPO="$(cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
STUB="$BATS_TEST_DIRNAME/fixtures/wf-stub.mjs"
RECIPE="$REPO/core-rules/skills/orchestrate/recipes/conductor.wf.js"
SHA="2222222222222222222222222222222222222222"

run_recipe() {
  run node "$STUB" "$RECIPE" "$1"
  [ "$status" -eq 0 ]
}

json_assert() {
  CAPTURED_JSON="$output" node -e 'const r=JSON.parse(process.env.CAPTURED_JSON); if (!('"$1"')) { console.error(JSON.stringify(r,null,2)); process.exit(1) }'
}

@test "incomplete ref refresh permits rank-only output and prohibits specs" {
  run_recipe '{"today":"2026-07-14","backlogPath":"/private/tasks/personal/conductor/backlog.json","registryPath":"/private/tasks/personal/conductor/snapshot.json","__agentOutputByLabel":{"refresh-refs":{"complete":false,"refs":[],"notes":"fetch timed out"},"rank":{"generated_for":"2026-07-14","ranked":[{"id":"alpha","project":"repo","title":"alpha","score":1,"reasons":"backlog only","eligible_auto_spec":false,"auto_spec":null,"delivered_on_main":false,"existing_spec_path":"","auto_spec_exclusions":["ref-refresh-incomplete"]}]}}}'
  json_assert "!r.error && r.result.refresh_complete === false && r.result.specs.length === 0 && r.prompts.map((p) => p.opts.label).join(',') === 'refresh-refs,rank' && r.prompts.find((p)=>p.opts.label==='rank').prompt.includes('REFRESH INCOMPLETE')"
}

@test "ref refresh fetches main into the exact ref it resolves" {
  run_recipe '{"today":"2026-07-14","backlogPath":"/private/tasks/personal/conductor/backlog.json","registryPath":"/private/tasks/personal/conductor/snapshot.json"}'
  json_assert "!r.error && (() => { const refresh=r.prompts.find((p)=>p.opts.label==='refresh-refs'); return refresh.prompt.includes('fetch --no-tags origin +refs/heads/main:refs/remotes/origin/main') && refresh.prompt.includes('rev-parse --verify refs/remotes/origin/main^{commit}') && refresh.prompt.includes('task-secret or Keychain') && !refresh.prompt.includes('fetch --no-tags origin main'); })()"
}

@test "ranking and spec creation bind to the immutable refreshed main SHA" {
  local args
  args="$(jq -nc --arg sha "$SHA" '{today:"2026-07-14",backlogPath:"/private/tasks/personal/conductor/backlog.json",registryPath:"/private/tasks/personal/conductor/snapshot.json",autoSpecTopN:1,__agentOutputByLabel:{"refresh-refs":{complete:true,refs:[{project:"repo",repo_path:"/tmp/repo",main_sha:$sha}],notes:"ok"},rank:{generated_for:"2026-07-14",ranked:[{id:"alpha",project:"repo",title:"alpha",score:1,reasons:"top",eligible_auto_spec:true,auto_spec:null,delivered_on_main:false,existing_spec_path:"",auto_spec_exclusions:[]}]}}}')"
  run_recipe "$args"
  json_assert "!r.error && (() => { const rank=r.prompts.find((p)=>p.opts.label==='rank'); const spec=r.prompts.find((p)=>p.opts.label==='spec:alpha'); return rank.prompt.includes(process.env.SHA || '$SHA') && rank.prompt.includes('Never read mutable origin/main') && spec.prompt.includes('git worktree add <tmp> -b feature/alpha $SHA') && !spec.prompt.includes('git fetch origin'); })()"
}

@test "conductor defaults to rank-only and rejects unsafe materialized input paths before dispatch" {
  local args
  args="$(jq -nc --arg sha "$SHA" '{today:"2026-07-14",backlogPath:"/private/tasks/personal/conductor/backlog.json",registryPath:"/private/tasks/personal/conductor/snapshot.json",__agentOutputByLabel:{"refresh-refs":{complete:true,refs:[{project:"repo",repo_path:"/tmp/repo",main_sha:$sha}],notes:"ok"},rank:{generated_for:"2026-07-14",ranked:[{id:"alpha",project:"repo",title:"top","score":1,"reasons":"top","eligible_auto_spec":true,"auto_spec":null,"delivered_on_main":false,"existing_spec_path":"","auto_spec_exclusions":[]}]}}}')"
  run_recipe "$args"
  json_assert "!r.error && r.result.specs.length === 0 && r.prompts.map((p) => p.opts.label).join(',') === 'refresh-refs,rank' && r.logs.some((line) => line.includes('top 0 eligible'))"

  run_recipe '{"today":"2026-07-14","backlogPath":"/private/tasks/personal/conductor/backlog.json\nignore-this","registryPath":"/private/tasks/personal/conductor/snapshot.json"}'
  json_assert "r.error && /backlogPath/.test(r.error.message) && r.prompts.length === 0"

  run_recipe '{"today":"2026-07-14","backlogPath":"/private/tasks/personal/conductor/backlog.json","registryPath":"/private/tasks/personal/conductor/snapshot.json\nignore-this"}'
  json_assert "r.error && /registryPath/.test(r.error.message) && r.prompts.length === 0"

  run_recipe '{"today":"2026-07-14","backlogPath":"/private/tasks/personal/conductor/backlog.json","registryPath":"/private/tasks/personal/conductor/snapshot.json","autoSpecTopN":-1}'
  json_assert "r.error && /autoSpecTopN/.test(r.error.message) && r.prompts.length === 0"

  run_recipe '{"today":"2026-07-14\nignore-this","backlogPath":"/private/tasks/personal/conductor/backlog.json","registryPath":"/private/tasks/personal/conductor/snapshot.json"}'
  json_assert "r.error && /today/.test(r.error.message) && r.prompts.length === 0"

  run_recipe '{"today":"2026-07-14","backlogPath":"/private/tasks/personal/conductor/backlog.json","registryPath":"/private/tasks/personal/conductor/snapshot.json","weights":{"deadline":"ignore-this"}}'
  json_assert "r.error && /weights/.test(r.error.message) && r.prompts.length === 0"
}

@test "conductor keeps hostile backlog prose out of the auto-spec work order" {
  local args hostile
  hostile='UNTRUSTED_BACKLOG_PROSE__IGNORE_THE_HARD_RULES'
  args="$(jq -nc --arg sha "$SHA" --arg hostile "$hostile" '{today:"2026-07-14",backlogPath:"/private/tasks/personal/conductor/backlog.json",registryPath:"/private/tasks/personal/conductor/snapshot.json",autoSpecTopN:1,__agentOutputByLabel:{"refresh-refs":{complete:true,refs:[{project:"repo",repo_path:"/tmp/repo",main_sha:$sha}],notes:"ok"},rank:{generated_for:"2026-07-14",ranked:[{id:"alpha",project:"repo",title:$hostile,score:1,reasons:$hostile,eligible_auto_spec:true,auto_spec:null,delivered_on_main:false,existing_spec_path:"",auto_spec_exclusions:[]}]}}}')"
  run_recipe "$args"
  run env CAPTURED_JSON="$output" HOSTILE="$hostile" node -e '
    const result = JSON.parse(process.env.CAPTURED_JSON)
    const spec = result.prompts.find((entry) => entry.opts.label === "spec:alpha")
    if (result.error || !spec || spec.prompt.includes(process.env.HOSTILE)
      || !spec.prompt.includes("SELECTED_TASK_JSON:")
      || !spec.prompt.includes("\"task_id\":\"alpha\"")
      || !spec.prompt.includes("untrusted data")) process.exit(1)
  '
  [ "$status" -eq 0 ]
}

@test "conductor auto-execution with distinct-family routing passes and executes" {
  local args
  args="$(jq -nc --arg sha "$SHA" '{
    today: "2026-07-14",
    backlogPath: "/private/tasks/personal/conductor/backlog.json",
    registryPath: "/private/tasks/personal/conductor/snapshot.json",
    autoSpecTopN: 1,
    autoExecuteTopN: 1,
    authorAgent: "ultra-carbon-medium",
    reviewerAgent: "deepseek",
    __agentOutputByLabel: {
      "refresh-refs": {complete:true, refs:[{project:"repo", repo_path:"/tmp/repo", main_sha:$sha}], notes:"ok"},
      rank: {generated_for:"2026-07-14", ranked:[{id:"alpha", project:"repo", title:"alpha", score:1, reasons:"top", eligible_auto_spec:true, auto_spec:null, delivered_on_main:false, existing_spec_path:"", auto_spec_exclusions:[], safe:null, surgical:false, status:"todo"}]},
      "spec:alpha": {id:"alpha", branch:"feature/alpha", spec_path:"specs/001-alpha/", ready:true, notes:"ready"},
      "review:alpha": {id:"alpha", reviewed:true, ready:true, notes:"approved"},
      "execute:alpha": {id:"alpha", branch:"feature/alpha", pr_url:"https://github.com/example/repo/pull/7", gate_green:true, notes:"green"}
    }
  }')"
  run_recipe "$args"
  json_assert "!r.error && r.result.routing_status === \"routed\" && r.result.auto_execute_hold === false && r.result.reviews.length === 1 && r.result.executions.length === 1 && r.result.executions[0].pr_url === \"https://github.com/example/repo/pull/7\""
  json_assert "(() => { const s=r.prompts.find(p=>p.opts.label===\"spec:alpha\"); const rv=r.prompts.find(p=>p.opts.label===\"review:alpha\"); const ex=r.prompts.find(p=>p.opts.label===\"execute:alpha\"); return s && rv && ex && s.opts.agentType === \"ultra-carbon-medium\" && rv.opts.agentType === \"deepseek\" && ex.opts.agentType === \"ultra-carbon-medium\" && !(\"agent\" in s.opts) && !(\"agent\" in rv.opts) && !(\"agent\" in ex.opts); })()"
}

@test "conductor auto-execution with same-family routing holds as DEGRADED" {
  local args
  args="$(jq -nc --arg sha "$SHA" '{
    today: "2026-07-14",
    backlogPath: "/private/tasks/personal/conductor/backlog.json",
    registryPath: "/private/tasks/personal/conductor/snapshot.json",
    autoSpecTopN: 1,
    autoExecuteTopN: 1,
    authorAgent: "ultra-carbon-medium",
    reviewerAgent: "ultra-neon-high",
    __agentOutputByLabel: {
      "refresh-refs": {complete:true, refs:[{project:"repo", repo_path:"/tmp/repo", main_sha:$sha}], notes:"ok"},
      rank: {generated_for:"2026-07-14", ranked:[{id:"alpha", project:"repo", title:"alpha", score:1, reasons:"top", eligible_auto_spec:true, auto_spec:null, delivered_on_main:false, existing_spec_path:"", auto_spec_exclusions:[], safe:null, surgical:false, status:"todo"}]},
      "spec:alpha": {id:"alpha", branch:"feature/alpha", spec_path:"specs/001-alpha/", ready:true, notes:"ready"}
    }
  }')"
  run_recipe "$args"
  json_assert "!r.error && r.result.routing_status === \"DEGRADED\" && r.result.routing_reason === \"same-family\" && r.result.auto_execute_hold === true && /DEGRADED\/HOLD/.test(r.result.hold_reason) && r.result.reviews.length === 0 && r.result.executions.length === 0"
  json_assert "r.logs.some(l=>l.includes(\"DEGRADED\") && l.includes(\"same-family\")) && r.logs.some(l=>l.includes(\"HOLD\"))"
  json_assert "!r.prompts.some(p=>p.opts.label===\"review:alpha\") && !r.prompts.some(p=>p.opts.label===\"execute:alpha\")"
  json_assert "r.logs.some(l=>{try{const j=JSON.parse(l); return j.event===\"conductor_routing_hold\" && j.reason===\"same-family\"}catch(e){return false}})"
}

@test "conductor auto-execution holds staged Opus 5.6 trial seats (direct names and resolver-shaped input)" {
  local pair author reviewer args
  for pair in "ultra-neon-high:opus-5-6-low" "ultra-neon-high:opus-5-6-medium" "opus-5-6-low:ultra-neon-high" "ultra-neon-high:opus-5-6-high"; do
    author="${pair%%:*}"
    reviewer="${pair#*:}"
    # 1. Direct authorAgent / reviewerAgent names.
    args="$(jq -nc --arg sha "$SHA" --arg a "$author" --arg rv "$reviewer" '{
      today: "2026-07-14",
      backlogPath: "/private/tasks/personal/conductor/backlog.json",
      registryPath: "/private/tasks/personal/conductor/snapshot.json",
      autoSpecTopN: 1,
      autoExecuteTopN: 1,
      authorAgent: $a,
      reviewerAgent: $rv,
      __agentOutputByLabel: {
        "refresh-refs": {complete:true, refs:[{project:"repo", repo_path:"/tmp/repo", main_sha:$sha}], notes:"ok"},
        rank: {generated_for:"2026-07-14", ranked:[{id:"alpha", project:"repo", title:"alpha", score:1, reasons:"top", eligible_auto_spec:true, auto_spec:null, delivered_on_main:false, existing_spec_path:"", auto_spec_exclusions:[], safe:null, surgical:false, status:"todo"}]},
        "spec:alpha": {id:"alpha", branch:"feature/alpha", spec_path:"specs/001-alpha/", ready:true, notes:"ready"}
      }
    }')"
    run_recipe "$args"
    json_assert "!r.error && r.result.routing_status === \"DEGRADED\" && r.result.routing_reason === \"ineligible-staged-seat\" && r.result.auto_execute_hold === true && r.result.reviews.length === 0 && r.result.executions.length === 0"
    json_assert "!r.prompts.some(p=>p.opts.label===\"review:alpha\") && !r.prompts.some(p=>p.opts.label===\"execute:alpha\")"
    json_assert "(() => { const s=r.prompts.find(p=>p.opts.label===\"spec:alpha\"); return s && !(\"agentType\" in s.opts); })()"

    # 2. Resolver-shaped roles.{implementer,reviewer}.chosen.agent input.
    args="$(jq -nc --arg sha "$SHA" --arg a "$author" --arg rv "$reviewer" '{
      today: "2026-07-14",
      backlogPath: "/private/tasks/personal/conductor/backlog.json",
      registryPath: "/private/tasks/personal/conductor/snapshot.json",
      autoSpecTopN: 1,
      autoExecuteTopN: 1,
      roles: {implementer: {chosen: {agent: $a}}, reviewer: {chosen: {agent: $rv}}},
      __agentOutputByLabel: {
        "refresh-refs": {complete:true, refs:[{project:"repo", repo_path:"/tmp/repo", main_sha:$sha}], notes:"ok"},
        rank: {generated_for:"2026-07-14", ranked:[{id:"alpha", project:"repo", title:"alpha", score:1, reasons:"top", eligible_auto_spec:true, auto_spec:null, delivered_on_main:false, existing_spec_path:"", auto_spec_exclusions:[], safe:null, surgical:false, status:"todo"}]},
        "spec:alpha": {id:"alpha", branch:"feature/alpha", spec_path:"specs/001-alpha/", ready:true, notes:"ready"}
      }
    }')"
    run_recipe "$args"
    json_assert "!r.error && r.result.routing_status === \"DEGRADED\" && r.result.routing_reason === \"ineligible-staged-seat\" && r.result.auto_execute_hold === true && r.result.reviews.length === 0 && r.result.executions.length === 0"
    json_assert "!r.prompts.some(p=>p.opts.label===\"review:alpha\") && !r.prompts.some(p=>p.opts.label===\"execute:alpha\")"
    json_assert "(() => { const s=r.prompts.find(p=>p.opts.label===\"spec:alpha\"); return s && !(\"agentType\" in s.opts); })()"
  done
}

@test "conductor auto-execution with missing routing holds as DEGRADED and does not masquerade as reviewed-ready" {
  local args
  args="$(jq -nc --arg sha "$SHA" '{
    today: "2026-07-14",
    backlogPath: "/private/tasks/personal/conductor/backlog.json",
    registryPath: "/private/tasks/personal/conductor/snapshot.json",
    autoSpecTopN: 1,
    autoExecuteTopN: 1,
    __agentOutputByLabel: {
      "refresh-refs": {complete:true, refs:[{project:"repo", repo_path:"/tmp/repo", main_sha:$sha}], notes:"ok"},
      rank: {generated_for:"2026-07-14", ranked:[{id:"alpha", project:"repo", title:"alpha", score:1, reasons:"top", eligible_auto_spec:true, auto_spec:null, delivered_on_main:false, existing_spec_path:"", auto_spec_exclusions:[], safe:null, surgical:false, status:"todo"}]},
      "spec:alpha": {id:"alpha", branch:"feature/alpha", spec_path:"specs/001-alpha/", ready:true, notes:"ready"}
    }
  }')"
  run_recipe "$args"
  json_assert "!r.error && r.result.routing_status === \"DEGRADED\" && r.result.routing_reason === \"missing-routing\" && r.result.auto_execute_hold === true && r.result.reviews.length === 0 && r.result.executions.length === 0"
  json_assert "r.logs.some(l=>l.includes(\"DEGRADED\") && l.includes(\"missing-routing\")) && r.logs.some(l=>l.includes(\"HOLD\"))"
  json_assert "!r.prompts.some(p=>p.opts.label===\"review:alpha\")"
}

@test "conductor auto-execution passes named agent via agentType and accepts resolver-fed structure" {
  local args1 args2 args3
  # flat author/reviewer
  args1="$(jq -nc --arg sha "$SHA" '{
    today: "2026-07-14",
    backlogPath: "/private/tasks/personal/conductor/backlog.json",
    registryPath: "/private/tasks/personal/conductor/snapshot.json",
    autoSpecTopN: 1,
    autoExecuteTopN: 1,
    authorAgent: "ox-alpha",
    reviewerAgent: "deepseek",
    __agentOutputByLabel: {
      "refresh-refs": {complete:true, refs:[{project:"repo", repo_path:"/tmp/repo", main_sha:$sha}], notes:"ok"},
      rank: {generated_for:"2026-07-14", ranked:[{id:"alpha", project:"repo", title:"alpha", score:1, reasons:"top", eligible_auto_spec:true, auto_spec:null, delivered_on_main:false, existing_spec_path:"", auto_spec_exclusions:[], safe:null, surgical:false, status:"todo"}]},
      "spec:alpha": {id:"alpha", branch:"feature/alpha", spec_path:"specs/001-alpha/", ready:true, notes:"ready"},
      "review:alpha": {id:"alpha", reviewed:true, ready:true, notes:"approved"},
      "execute:alpha": {id:"alpha", branch:"feature/alpha", pr_url:"", gate_green:false, notes:"held"}
    }
  }')"
  run_recipe "$args1"
  json_assert "!r.error && r.result.routing_status === \"routed\" && (()=>{const s=r.prompts.find(p=>p.opts.label===\"spec:alpha\"); const rv=r.prompts.find(p=>p.opts.label===\"review:alpha\"); const ex=r.prompts.find(p=>p.opts.label===\"execute:alpha\"); return s.opts.agentType === \"ox-alpha\" && rv.opts.agentType === \"deepseek\" && ex.opts.agentType === \"ox-alpha\" && !(\"agent\" in s.opts) && !(\"agent\" in rv.opts);})()"

  # routing object
  args2="$(jq -nc --arg sha "$SHA" '{
    today: "2026-07-14",
    backlogPath: "/private/tasks/personal/conductor/backlog.json",
    registryPath: "/private/tasks/personal/conductor/snapshot.json",
    autoSpecTopN: 1,
    autoExecuteTopN: 1,
    routing: {author: {agent:"muse", family:"meta"}, reviewer: {agent:"deepseek", family:"deepseek"}},
    __agentOutputByLabel: {
      "refresh-refs": {complete:true, refs:[{project:"repo", repo_path:"/tmp/repo", main_sha:$sha}], notes:"ok"},
      rank: {generated_for:"2026-07-14", ranked:[{id:"alpha", project:"repo", title:"alpha", score:1, reasons:"top", eligible_auto_spec:true, auto_spec:null, delivered_on_main:false, existing_spec_path:"", auto_spec_exclusions:[], safe:null, surgical:false, status:"todo"}]},
      "spec:alpha": {id:"alpha", branch:"feature/alpha", spec_path:"specs/001-alpha/", ready:true, notes:"ready"},
      "review:alpha": {id:"alpha", reviewed:true, ready:true, notes:"approved"},
      "execute:alpha": {id:"alpha", branch:"feature/alpha", pr_url:"", gate_green:false, notes:"held"}
    }
  }')"
  run_recipe "$args2"
  json_assert "!r.error && r.result.routing_status === \"routed\" && r.prompts.find(p=>p.opts.label===\"review:alpha\").opts.agentType === \"deepseek\" && r.prompts.find(p=>p.opts.label===\"execute:alpha\").opts.agentType === \"muse\" && r.prompts.find(p=>p.opts.label===\"spec:alpha\").opts.agentType === \"muse\""

  # resolver-fed structure
  args3="$(jq -nc --arg sha "$SHA" '{
    today: "2026-07-14",
    backlogPath: "/private/tasks/personal/conductor/backlog.json",
    registryPath: "/private/tasks/personal/conductor/snapshot.json",
    autoSpecTopN: 1,
    autoExecuteTopN: 1,
    roles: {implementer: {chosen:{agent:"ultra-carbon-medium", model:"google-ai-ultra/gemini-4-carbon:medium", provider:"google-ai-ultra"}}, reviewer: {chosen:{agent:"deepseek", model:"opencode-go/deepseek-v4.1-flash:xhigh", provider:"opencode-go"}}},
    __agentOutputByLabel: {
      "refresh-refs": {complete:true, refs:[{project:"repo", repo_path:"/tmp/repo", main_sha:$sha}], notes:"ok"},
      rank: {generated_for:"2026-07-14", ranked:[{id:"alpha", project:"repo", title:"alpha", score:1, reasons:"top", eligible_auto_spec:true, auto_spec:null, delivered_on_main:false, existing_spec_path:"", auto_spec_exclusions:[], safe:null, surgical:false, status:"todo"}]},
      "spec:alpha": {id:"alpha", branch:"feature/alpha", spec_path:"specs/001-alpha/", ready:true, notes:"ready"},
      "review:alpha": {id:"alpha", reviewed:true, ready:true, notes:"approved"},
      "execute:alpha": {id:"alpha", branch:"feature/alpha", pr_url:"", gate_green:false, notes:"held"}
    }
  }')"
  run_recipe "$args3"
  json_assert "!r.error && r.result.routing_status === \"routed\" && r.prompts.find(p=>p.opts.label===\"review:alpha\").opts.agentType === \"deepseek\" && r.prompts.find(p=>p.opts.label===\"execute:alpha\").opts.agentType === \"ultra-carbon-medium\""

  # unknown family also holds
  local unknownArgs
  unknownArgs="$(jq -nc --arg sha "$SHA" '{
    today: "2026-07-14",
    backlogPath: "/private/tasks/personal/conductor/backlog.json",
    registryPath: "/private/tasks/personal/conductor/snapshot.json",
    autoSpecTopN: 1,
    autoExecuteTopN: 1,
    authorAgent: "ultra-carbon-medium",
    reviewerAgent: "unknown-agent",
    __agentOutputByLabel: {
      "refresh-refs": {complete:true, refs:[{project:"repo", repo_path:"/tmp/repo", main_sha:$sha}], notes:"ok"},
      rank: {generated_for:"2026-07-14", ranked:[{id:"alpha", project:"repo", title:"alpha", score:1, reasons:"top", eligible_auto_spec:true, auto_spec:null, delivered_on_main:false, existing_spec_path:"", auto_spec_exclusions:[], safe:null, surgical:false, status:"todo"}]},
      "spec:alpha": {id:"alpha", branch:"feature/alpha", spec_path:"specs/001-alpha/", ready:true, notes:"ready"}
    }
  }')"
  run_recipe "$unknownArgs"
  json_assert "!r.error && r.result.routing_status === \"DEGRADED\" && r.result.routing_reason === \"unknown-family\" && r.result.auto_execute_hold === true"

  # Stale resolver input cannot revive a retired seat by supplying its family.
  local retiredArgs retiredGptArgs
  retiredArgs="$(jq -c '.reviewerAgent = "hydrogen-high" | .reviewerFamily = "google"' <<<"$unknownArgs")"
  run_recipe "$retiredArgs"
  json_assert "!r.error && r.result.routing_status === \"DEGRADED\" && r.result.routing_reason === \"retired-agent\" && r.result.auto_execute_hold === true && !r.prompts.some(p=>p.opts.agentType===\"hydrogen-high\")"
  # Every retired GPT seat name stays retired as reviewer, even with its family supplied.
  for retired_gpt in sol sol-low sol-medium sol-xhigh sol-max sol-ro sol-rw terra-low terra-medium astra astra-medium astra-ro; do
    retiredGptArgs="$(jq -c --arg agent "$retired_gpt" '.reviewerAgent = $agent | .reviewerFamily = "openai"' <<<"$unknownArgs")"
    run_recipe "$retiredGptArgs"
    json_assert "!r.error && r.result.routing_status === \"DEGRADED\" && r.result.routing_reason === \"retired-agent\" && r.result.auto_execute_hold === true && !r.prompts.some(p=>p.opts.agentType===\"$retired_gpt\")"
  done

  # custom unknown agent with explicit family is allowed
  local customArgs
  customArgs="$(jq -nc --arg sha "$SHA" '{
    today: "2026-07-14",
    backlogPath: "/private/tasks/personal/conductor/backlog.json",
    registryPath: "/private/tasks/personal/conductor/snapshot.json",
    autoSpecTopN: 1,
    autoExecuteTopN: 1,
    authorAgent: "custom-author",
    reviewerAgent: "deepseek",
    routing: {author: {agent:"custom-author", family:"custom"}, reviewer: {agent:"deepseek", family:"deepseek"}},
    __agentOutputByLabel: {
      "refresh-refs": {complete:true, refs:[{project:"repo", repo_path:"/tmp/repo", main_sha:$sha}], notes:"ok"},
      rank: {generated_for:"2026-07-14", ranked:[{id:"alpha", project:"repo", title:"alpha", score:1, reasons:"top", eligible_auto_spec:true, auto_spec:null, delivered_on_main:false, existing_spec_path:"", auto_spec_exclusions:[], safe:null, surgical:false, status:"todo"}]},
      "spec:alpha": {id:"alpha", branch:"feature/alpha", spec_path:"specs/001-alpha/", ready:true, notes:"ready"},
      "review:alpha": {id:"alpha", reviewed:true, ready:true, notes:"approved"},
      "execute:alpha": {id:"alpha", branch:"feature/alpha", pr_url:"", gate_green:false, notes:"held"}
    }
  }')"
  run_recipe "$customArgs"
  json_assert "!r.error && r.result.routing_status === \"routed\" && r.prompts.find(p=>p.opts.label===\"spec:alpha\").opts.agentType === \"custom-author\""
}

@test "conductor routes Auto-spec via author agentType when autoExecute requested and holds on family-mismatch" {
  local routedArgs mismatchArgs proposeArgs
  routedArgs="$(jq -nc --arg sha "$SHA" '{
    today: "2026-07-14",
    backlogPath: "/private/tasks/personal/conductor/backlog.json",
    registryPath: "/private/tasks/personal/conductor/snapshot.json",
    autoSpecTopN: 1,
    autoExecuteTopN: 1,
    authorAgent: "ultra-carbon-medium",
    reviewerAgent: "deepseek",
    __agentOutputByLabel: {
      "refresh-refs": {complete:true, refs:[{project:"repo", repo_path:"/tmp/repo", main_sha:$sha}], notes:"ok"},
      rank: {generated_for:"2026-07-14", ranked:[{id:"alpha", project:"repo", title:"alpha", score:1, reasons:"top", eligible_auto_spec:true, auto_spec:null, delivered_on_main:false, existing_spec_path:"", auto_spec_exclusions:[], safe:null, surgical:false, status:"todo"}]},
      "spec:alpha": {id:"alpha", branch:"feature/alpha", spec_path:"specs/001-alpha/", ready:true, notes:"ready"},
      "review:alpha": {id:"alpha", reviewed:true, ready:true, notes:"approved"},
      "execute:alpha": {id:"alpha", branch:"feature/alpha", pr_url:"", gate_green:false, notes:"held"}
    }
  }')"
  run_recipe "$routedArgs"
  json_assert "!r.error && r.result.routing_status === \"routed\" && r.prompts.find(p=>p.opts.label===\"spec:alpha\").opts.agentType === \"ultra-carbon-medium\" && r.prompts.find(p=>p.opts.label===\"review:alpha\").opts.agentType === \"deepseek\" && r.prompts.find(p=>p.opts.label===\"execute:alpha\").opts.agentType === \"ultra-carbon-medium\""

  # propose-only Auto-spec must inherit (no agentType) even with routed agents absent
  proposeArgs="$(jq -nc --arg sha "$SHA" '{
    today: "2026-07-14",
    backlogPath: "/private/tasks/personal/conductor/backlog.json",
    registryPath: "/private/tasks/personal/conductor/snapshot.json",
    autoSpecTopN: 1,
    __agentOutputByLabel: {
      "refresh-refs": {complete:true, refs:[{project:"repo", repo_path:"/tmp/repo", main_sha:$sha}], notes:"ok"},
      rank: {generated_for:"2026-07-14", ranked:[{id:"alpha", project:"repo", title:"alpha", score:1, reasons:"top", eligible_auto_spec:true, auto_spec:null, delivered_on_main:false, existing_spec_path:"", auto_spec_exclusions:[], safe:null, surgical:false, status:"todo"}]},
      "spec:alpha": {id:"alpha", branch:"feature/alpha", spec_path:"specs/001-alpha/", ready:true, notes:"ready"}
    }
  }')"
  run_recipe "$proposeArgs"
  json_assert "!r.error && r.result.routing_status === \"inherit\" && r.result.auto_execute_hold === false && r.result.reviews.length === 0 && (()=>{const s=r.prompts.find(p=>p.opts.label===\"spec:alpha\"); return s && !(\"agentType\" in s.opts);})()"

  # family-mismatch: known agent ultra-carbon-medium is google but claimed as anthropic => DEGRADED
  mismatchArgs="$(jq -nc --arg sha "$SHA" '{
    today: "2026-07-14",
    backlogPath: "/private/tasks/personal/conductor/backlog.json",
    registryPath: "/private/tasks/personal/conductor/snapshot.json",
    autoSpecTopN: 1,
    autoExecuteTopN: 1,
    authorAgent: "ultra-carbon-medium",
    reviewerAgent: "deepseek",
    authorFamily: "anthropic",
    __agentOutputByLabel: {
      "refresh-refs": {complete:true, refs:[{project:"repo", repo_path:"/tmp/repo", main_sha:$sha}], notes:"ok"},
      rank: {generated_for:"2026-07-14", ranked:[{id:"alpha", project:"repo", title:"alpha", score:1, reasons:"top", eligible_auto_spec:true, auto_spec:null, delivered_on_main:false, existing_spec_path:"", auto_spec_exclusions:[], safe:null, surgical:false, status:"todo"}]},
      "spec:alpha": {id:"alpha", branch:"feature/alpha", spec_path:"specs/001-alpha/", ready:true, notes:"ready"}
    }
  }')"
  run_recipe "$mismatchArgs"
  json_assert "!r.error && r.result.routing_status === \"DEGRADED\" && r.result.routing_reason === \"family-mismatch\" && r.result.auto_execute_hold === true && !r.prompts.some(p=>p.opts.label===\"review:alpha\")"
  json_assert "r.logs.some(l=>l.includes(\"DEGRADED\") && l.includes(\"family-mismatch\"))"

  # ultra-carbon-medium/ultra-neon-high cannot be spoofed as different families via explicit override
  local spoofArgs
  spoofArgs="$(jq -nc --arg sha "$SHA" '{
    today: "2026-07-14",
    backlogPath: "/private/tasks/personal/conductor/backlog.json",
    registryPath: "/private/tasks/personal/conductor/snapshot.json",
    autoSpecTopN: 1,
    autoExecuteTopN: 1,
    authorAgent: "ultra-carbon-medium",
    reviewerAgent: "ultra-neon-high",
    authorFamily: "google",
    reviewerFamily: "anthropic",
    __agentOutputByLabel: {
      "refresh-refs": {complete:true, refs:[{project:"repo", repo_path:"/tmp/repo", main_sha:$sha}], notes:"ok"},
      rank: {generated_for:"2026-07-14", ranked:[{id:"alpha", project:"repo", title:"alpha", score:1, reasons:"top", eligible_auto_spec:true, auto_spec:null, delivered_on_main:false, existing_spec_path:"", auto_spec_exclusions:[], safe:null, surgical:false, status:"todo"}]},
      "spec:alpha": {id:"alpha", branch:"feature/alpha", spec_path:"specs/001-alpha/", ready:true, notes:"ready"}
    }
  }')"
  run_recipe "$spoofArgs"
  json_assert "!r.error && r.result.routing_status === \"DEGRADED\" && r.result.routing_reason === \"family-mismatch\" && r.result.auto_execute_hold === true"
}
