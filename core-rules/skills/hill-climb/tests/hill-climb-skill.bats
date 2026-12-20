#!/usr/bin/env bats
# hill-climb skill gate (spec 073 T12): SKILL.md shape and size, lazy
# references, zero AGENTS.md growth, the opt-in validate-pr.sh process-gate
# validator, hillclimb-wave recipe manifest parity, and executable workflow
# runs of hillclimb-wave.wf.js through tests/fixtures/run-wave.mjs.
#
# validate-pr.sh runs against throwaway git repos under a scratch HOME,
# TRELLIS_HOME and GIT_CONFIG_GLOBAL; the hill-climb runner is a stub that
# records its argv and exits with STUB_RC.

SKILL_DIR="$(cd "$BATS_TEST_DIRNAME/.." && pwd -P)"
REPO_ROOT="$(cd "$SKILL_DIR/../../.." && pwd -P)"
VALIDATOR="$SKILL_DIR/scripts/validate-pr.sh"
RECIPES="$REPO_ROOT/core-rules/skills/orchestrate/recipes"
HARNESS="$SKILL_DIR/tests/fixtures/run-wave.mjs"

setup() {
  SANDBOX="$(cd "$BATS_TEST_TMPDIR" && pwd -P)"
  export HOME="$SANDBOX/home" TRELLIS_HOME="$SANDBOX/trellis-home"
  export GIT_CONFIG_GLOBAL="$SANDBOX/gitconfig" GIT_CONFIG_NOSYSTEM=1
  mkdir -p "$HOME" "$TRELLIS_HOME"
  printf '[user]\n\tname = fixture\n\temail = fixture@example.test\n[init]\n\tdefaultBranch = main\n' > "$GIT_CONFIG_GLOBAL"
  unset TRELLIS_ROOT TRELLIS_HILL_CLIMB_BIN PROCESS_GATE_RANGE PG_GATE_RANGE PROCESS_GATE_PROJECT_DIR STUB_RC

  # A PATH with git and env but no trellis, so "no runner" is deterministic.
  BIN="$SANDBOX/bin"
  mkdir -p "$BIN"
  ln -s "$(command -v git)" "$BIN/git"
  ln -s "$(command -v env)" "$BIN/env"

  STUB="$SANDBOX/hill-climb-stub"
  ARGV_LOG="$SANDBOX/stub-argv"
  ENV_LOG="$SANDBOX/stub-env"
  cat > "$STUB" <<SH
#!/bin/bash
printf '%s\n' "\$@" > "$ARGV_LOG"
printf 'GIT_NO_LAZY_FETCH=%s\n' "\${GIT_NO_LAZY_FETCH:-unset}" > "$ENV_LOG"
exit "\${STUB_RC:-0}"
SH
  chmod +x "$STUB"

  PROJ="$SANDBOX/project"
  mkdir -p "$PROJ"
  git -C "$PROJ" init -q
  printf 'base\n' > "$PROJ/README.md"
  git -C "$PROJ" add README.md
  git -C "$PROJ" commit -q -m base
  BASE="$(git -C "$PROJ" rev-parse HEAD)"
}

commit_file() {
  mkdir -p "$PROJ/$(dirname "$1")"
  printf '%s\n' "$2" >> "$PROJ/$1"
  git -C "$PROJ" add "$1"
  git -C "$PROJ" commit -q -m "change $1"
}

run_validator() {
  run env PATH="$BIN" PROCESS_GATE_PROJECT_DIR="$PROJ" "$BASH" "$VALIDATOR" "$@"
}

# --- SKILL.md and references -------------------------------------------------

@test "SKILL.md has hill-climb frontmatter" {
  [ -f "$SKILL_DIR/SKILL.md" ]
  [ "$(sed -n 1p "$SKILL_DIR/SKILL.md")" = "---" ]
  front="$(awk 'NR == 1 { next } /^---$/ { exit } { print }' "$SKILL_DIR/SKILL.md")"
  printf '%s\n' "$front" | grep -qx 'name: hill-climb'
  printf '%s\n' "$front" | grep -Eq '^description: .{40,}'
  [ "$(grep -c '^---$' "$SKILL_DIR/SKILL.md")" -ge 2 ]
}

@test "SKILL.md stays between 3000 and 5120 bytes" {
  size="$(wc -c < "$SKILL_DIR/SKILL.md" | tr -d ' ')"
  [ "$size" -ge 3000 ] || { echo "SKILL.md is $size bytes"; false; }
  [ "$size" -le 5120 ] || { echo "SKILL.md is $size bytes"; false; }
}

@test "every lazy reference exists, is non-empty, and is cited by SKILL.md" {
  for ref in audit experiment evidence transfer; do
    [ -s "$SKILL_DIR/references/$ref.md" ] || { echo "missing references/$ref.md"; false; }
    grep -qF "references/$ref.md" "$SKILL_DIR/SKILL.md" || { echo "SKILL.md does not cite references/$ref.md"; false; }
  done
}

@test "SKILL.md encodes the lifecycle stages, buckets, provenance tags and storage rules" {
  for needle in 'Stage 0' 'Stage 1' 'Stage 2' 'Stage 3' 'Stage 4' \
    '`prerequisite`' '`ablation`' '`candidate`' '`deferred`' '`saturated`' \
    '`[M]`' '`[P]`' '`[C]`' '`[H]`' 'HC-0' 'measure --exclusive' 'admit-disk' \
    'holdout reserve' 'docs/hill-climb/campaigns' '.trellis/' 'events.jsonl' 'ledger.json'; do
    grep -qF -- "$needle" "$SKILL_DIR/SKILL.md" || { echo "SKILL.md lacks: $needle"; false; }
  done
}

@test "skill files carry no absolute home paths" {
  home_literal="/Use""rs/"
  run grep -rlF -- "$home_literal" "$SKILL_DIR" "$RECIPES/hillclimb-wave.wf.js"
  [ "$status" -eq 1 ] || { echo "$output"; false; }
}

# SC-6 keeps the skill out of always-on instructions. Once the skill has
# shipped, an unrelated reduction is legitimate. The governance suite checks
# the root size ledger separately. Reject growth and same-size substitutions.
check_parent_root() {
  local root="$1" previous="$2" result
  [ -s "$root" ] || return 1
  if grep -Eiq 'hill[ _-]*climb|(^|[^[:alnum:]])HC-[0-9]+' "$root"; then
    return 1
  else
    result=$?
    [ "$result" -eq 1 ] || return 1
  fi
  [ -n "$previous" ] || return 0
  cmp -s "$previous" "$root" || [ "$(wc -c < "$root")" -lt "$(wc -c < "$previous")" ]
}

@test "hill-climb stays out of the parent root and adds zero bytes" {
  local agents="$REPO_ROOT/core-rules/AGENTS.md" previous="" base
  if git -C "$REPO_ROOT" rev-parse --verify --quiet origin/main >/dev/null; then
    base="$(git -C "$REPO_ROOT" merge-base HEAD origin/main)"
    previous="$SANDBOX/prior-root"
    git -C "$REPO_ROOT" show "$base:core-rules/AGENTS.md" > "$previous"
    if ! git -C "$REPO_ROOT" cat-file -e "$base:core-rules/skills/hill-climb/SKILL.md"; then
      cmp "$previous" "$agents"
    fi
  fi
  check_parent_root "$agents" "$previous"
}

@test "hill-climb root guard distinguishes unrelated pruning from skill instructions and growth" {
  local old="$SANDBOX/original" new="$SANDBOX/candidate" bad
  printf '%s\n' 'A long unrelated reporting reminder.' >"$old"
  check_parent_root "$old" "$old"
  printf '%s\n' 'Report the outcome.' >"$new"
  check_parent_root "$new" "$old"
  for bad in 'Run hill-climb.' 'Hill climbing' 'Start HC-0.' 'A long unrelated reporting reminder!' 'A longer unrelated reporting reminder.'; do
    printf '%s\n' "$bad" >"$new"
    run check_parent_root "$new" "$old"
    [ "$status" -ne 0 ]
  done
}

# --- validate-pr.sh ---------------------------------------------------------

@test "validate-pr.sh is executable" {
  [ -x "$VALIDATOR" ]
}

@test "validate-pr.sh exits 0 fast when the range does not touch docs/hill-climb/" {
  commit_file src/app.txt one
  export TRELLIS_HILL_CLIMB_BIN="$STUB"
  run_validator --range="$BASE..HEAD"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(printf '%s\n' "$output" | wc -l | tr -d ' ')" -eq 1 ]
  [[ "$output" == *skip* ]] || false
  [ ! -e "$ARGV_LOG" ]
}

@test "validate-pr.sh passes --store and --range to the runner and passes on exit 0" {
  commit_file docs/hill-climb/campaigns/c1/HC-1/events.jsonl '{"seq":1}'
  export TRELLIS_HILL_CLIMB_BIN="$STUB" STUB_RC=0
  run_validator --range="$BASE..HEAD"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  expected="$(printf '%s\n' validate --store "$PROJ/docs/hill-climb" --range "$BASE..HEAD")"
  [ "$(cat "$ARGV_LOG")" = "$expected" ] || { cat "$ARGV_LOG"; false; }
}

@test "validate-pr.sh fails closed when validation fails" {
  commit_file docs/hill-climb/campaigns/c1/HC-1/events.jsonl '{"seq":1}'
  export TRELLIS_HILL_CLIMB_BIN="$STUB" STUB_RC=1
  run_validator --range="$BASE..HEAD"
  [ "$status" -eq 1 ]
  [[ "$output" == *"validate failed"* ]] || false
}

@test "validate-pr.sh maps a runner usage error to failure, never to a gate warning" {
  commit_file docs/hill-climb/campaigns/c1/plan.json '{}'
  export TRELLIS_HILL_CLIMB_BIN="$STUB" STUB_RC=2
  run_validator --range="$BASE..HEAD"
  [ "$status" -eq 1 ]
}

@test "validate-pr.sh fails closed when docs/hill-climb/ changed and no runner exists" {
  commit_file docs/hill-climb/campaigns/c1/plan.json '{}'
  run_validator --range="$BASE..HEAD"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no hill-climb runner"* ]] || false
}

@test "validate-pr.sh fails closed on a non-executable TRELLIS_HILL_CLIMB_BIN" {
  commit_file docs/hill-climb/campaigns/c1/plan.json '{}'
  chmod -x "$STUB"
  export TRELLIS_HILL_CLIMB_BIN="$STUB"
  run_validator --range="$BASE..HEAD"
  [ "$status" -eq 1 ]
  [ ! -e "$ARGV_LOG" ]
}

@test "validate-pr.sh resolves TRELLIS_ROOT/scripts/hill-climb.sh" {
  commit_file docs/hill-climb/campaigns/c1/plan.json '{}'
  mkdir -p "$SANDBOX/root/scripts"
  cp "$STUB" "$SANDBOX/root/scripts/hill-climb.sh"
  export TRELLIS_ROOT="$SANDBOX/root"
  run_validator --range="$BASE..HEAD"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(sed -n 1p "$ARGV_LOG")" = validate ]
}

@test "validate-pr.sh reads PROCESS_GATE_RANGE when no --range is passed" {
  commit_file docs/hill-climb/campaigns/c1/plan.json '{}'
  export TRELLIS_HILL_CLIMB_BIN="$STUB" PROCESS_GATE_RANGE="$BASE..HEAD"
  run_validator
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -qxF "$BASE..HEAD" "$ARGV_LOG"
}

@test "validate-pr.sh resolves a relative PROCESS_GATE_PROJECT_DIR and runner before cd" {
  commit_file docs/hill-climb/campaigns/c1/plan.json '{}'
  cd "$SANDBOX"
  run env PATH="$BIN" PROCESS_GATE_PROJECT_DIR=project TRELLIS_HILL_CLIMB_BIN=./hill-climb-stub \
    "$BASH" "$VALIDATOR" --range="$BASE..HEAD"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  expected="$(printf '%s\n' validate --store "$PROJ/docs/hill-climb" --range "$BASE..HEAD")"
  [ "$(cat "$ARGV_LOG")" = "$expected" ] || { cat "$ARGV_LOG"; false; }
}

@test "validate-pr.sh resolves a relative TRELLIS_ROOT before cd" {
  commit_file docs/hill-climb/campaigns/c1/plan.json '{}'
  mkdir -p "$SANDBOX/root/scripts"
  cp "$STUB" "$SANDBOX/root/scripts/hill-climb.sh"
  cd "$SANDBOX"
  run env PATH="$BIN" PROCESS_GATE_PROJECT_DIR=project TRELLIS_ROOT=root "$BASH" "$VALIDATOR" --range="$BASE..HEAD"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(sed -n 3p "$ARGV_LOG")" = "$PROJ/docs/hill-climb" ]
}

@test "validate-pr.sh normalizes A...B to merge-base..B for the runner" {
  git -C "$PROJ" checkout -q -b feature
  commit_file docs/hill-climb/campaigns/c1/plan.json '{}'
  git -C "$PROJ" checkout -q main
  commit_file src/main-only.txt drift
  git -C "$PROJ" checkout -q feature
  export TRELLIS_HILL_CLIMB_BIN="$STUB"
  run_validator --range="main...feature"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  expected="$(printf '%s\n' validate --store "$PROJ/docs/hill-climb" --range "$BASE..feature")"
  [ "$(cat "$ARGV_LOG")" = "$expected" ] || { cat "$ARGV_LOG"; false; }
}

@test "validate-pr.sh three-dot range ignores docs/hill-climb/ changes only on the base side" {
  git -C "$PROJ" checkout -q -b feature
  commit_file src/feature.txt one
  git -C "$PROJ" checkout -q main
  commit_file docs/hill-climb/campaigns/c1/plan.json '{}'
  export TRELLIS_HILL_CLIMB_BIN="$STUB"
  run_validator --range="main...feature"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *skip* ]] || false
  [ ! -e "$ARGV_LOG" ]
}

@test "validate-pr.sh fails closed when a three-dot merge-base cannot be resolved" {
  export TRELLIS_HILL_CLIMB_BIN="$STUB"
  run_validator --range="no-such-ref...HEAD"
  [ "$status" -eq 1 ]
  [[ "$output" == *merge-base* ]] || false
  [ ! -e "$ARGV_LOG" ]
  run_validator --range="main...HEAD...x"
  [ "$status" -eq 1 ]
}

@test "validate-pr.sh keeps GIT_NO_LAZY_FETCH=1 for the downstream runner" {
  commit_file docs/hill-climb/campaigns/c1/plan.json '{}'
  export TRELLIS_HILL_CLIMB_BIN="$STUB"
  run_validator --range="$BASE..HEAD"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(cat "$ENV_LOG")" = "GIT_NO_LAZY_FETCH=1" ]
}

@test "validate-pr.sh fails closed on an unresolvable range" {
  export TRELLIS_HILL_CLIMB_BIN="$STUB"
  run_validator --range="no-such-ref..HEAD"
  [ "$status" -eq 1 ]
  [ ! -e "$ARGV_LOG" ]
}

# --- orchestrate recipe -------------------------------------------------------

@test "hillclimb-wave recipe exists, declares meta.safety, and is registered in MANIFEST.md" {
  recipe="$RECIPES/hillclimb-wave.wf.js"
  [ -f "$recipe" ]
  grep -q "^  name: 'hillclimb-wave',$" "$recipe"
  grep -q '^  safety: {$' "$recipe"
  grep -q '^const RECIPE_NAME = .hillclimb-wave.$' "$recipe"
  grep -qF '| `hillclimb-wave` |' "$RECIPES/MANIFEST.md"
  run grep -c 'filter(Boolean)' "$recipe"
  [ "$output" = 0 ]
}

# --- hillclimb-wave.wf.js, executed ------------------------------------------

# Runs JS (stdin) with the harness exports and an `assert(cond, msg, run)`
# helper in scope; any failed assert exits non-zero with the run's labels.
wave_js() {
  local body
  body="$(cat)"
  run node --input-type=module -e "import { runWave, baseArgs, sha, BASE, DIGEST, canonical } from '$(printf 'file://%s' "$HARNESS")'
const assert = (cond, msg, r) => { if (!cond) { console.error('ASSERT: ' + msg); if (r) console.error(JSON.stringify({ error: r.error, labels: r.labels }, null, 2)); process.exit(1) } }
$body
console.log('ok')"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "wave: happy path lands HC-0 first and binds every later stage to its SHA" {
  wave_js <<'JS'
const r = await runWave(baseArgs({ holdoutDigest: DIGEST }))
assert(r.error === null, 'unexpected error ' + r.error, r)
const L = r.labels
assert(L.indexOf('land-1') < L.indexOf('climb:HC-1'), 'HC-0 must land before climbs dispatch', r)
const landed = sha('land-1')
for (const id of ['HC-1', 'HC-2']) {
  const call = r.calls.find((c) => c.label === 'climb:' + id)
  assert(call.prompt.includes('git checkout --detach ' + landed), id + ' did not start on the landed base', r)
  assert(!call.prompt.includes(BASE), id + ' saw the pre-HC-0 base', r)
}
assert(r.result.measurement_base_sha === landed, 'measurement base not advanced', r)
assert(r.calls.find((c) => c.label === 'integrate').prompt.includes('baseline_sha=' + landed), 'integration re-measures the wrong base', r)
assert(r.result.holdout.evaluated_head_sha === sha('integrate'), 'holdout not bound to integration head', r)
assert(/trellis hill-climb close/.test(r.result.next), 'missing close instruction', r)
JS
}

@test "wave: malformed climb receipts are rejected" {
  wave_js <<'JS'
const cases = {
  'wrong surface': (v) => ({ ...v, surface_id: 'other.surface' }),
  'wrong climb': (v) => ({ ...v, climb_id: 'HC-9' }),
  'empty kept branch': (v) => ({ ...v, branch: '' }),
  'wrong evidence path': (v) => ({ ...v, evidence_path: 'docs/hill-climb/campaigns/c1/HC-9' }),
  'wrong base': (v) => ({ ...v, base_sha: sha('elsewhere') }),
  'open iteration': (v) => ({ ...v, open_iterations: 1 }),
  'non-sha head': (v) => ({ ...v, head_sha: 'main' }),
}
for (const [name, mutate] of Object.entries(cases)) {
  const r = await runWave(baseArgs(), { 'climb:HC-1': mutate })
  assert(r.error && r.error.includes('invalid receipts'), name + ' was accepted', r)
  assert(!r.labels.includes('integrate'), name + ' reached integration', r)
  assert(r.labels.includes('evidence'), name + ' skipped evidence for the valid climbs', r)
}
JS
}

@test "wave: malformed integration receipts never reach the holdout" {
  wave_js <<'JS'
const cases = {
  'unrelated climb': (v) => ({ ...v, integrated_climb_ids: ['HC-99'] }),
  'missing climb': (v) => ({ ...v, integrated_climb_ids: ['HC-1'] }),
  'wrong branch': (v) => ({ ...v, integration_branch: 'feature/other' }),
  'empty head': (v) => ({ ...v, integration_head_sha: '' }),
  'not remeasured': (v) => ({ ...v, remeasured: false }),
  'baseline missing': (v) => ({ ...v, baseline_remeasured: null }),
  'candidate missing': (v) => { const { candidate_remeasured, ...rest } = v; return rest },
  'guardrails failed': (v) => ({ ...v, guardrails_passed: false }),
  'not recorded': (v) => ({ ...v, recorded: false }),
  'wrong baseline sha': (v) => ({ ...v, baseline_sha: BASE }),
}
for (const [name, mutate] of Object.entries(cases)) {
  const r = await runWave(baseArgs({ holdoutDigest: DIGEST }), { integrate: mutate })
  assert(r.error && r.error.includes('Integrate'), name + ' was accepted', r)
  assert(!r.labels.includes('holdout'), name + ' dispatched the holdout', r)
  assert(r.labels.includes('release:integrate'), name + ' leaked the integration lease', r)
}
JS
}

@test "wave: refused, incomplete, invalidated or unbound holdouts fail closed without close instructions" {
  wave_js <<'JS'
const cases = {
  'refused (exit 4)': (v) => ({ ...v, reserved: false, evaluated: false }),
  'not evaluated': (v) => ({ ...v, evaluated: false }),
  'invalidated': (v) => ({ ...v, invalidated: true }),
  'other head': (v) => ({ ...v, evaluated_head_sha: sha('other') }),
  'reserved elsewhere': (v) => ({ ...v, reserved_at_head_sha: sha('other') }),
  'wrong digest': (v) => ({ ...v, holdout_sha256: 'f'.repeat(64) }),
  'not recorded': (v) => ({ ...v, recorded: false }),
}
for (const [name, mutate] of Object.entries(cases)) {
  const r = await runWave(baseArgs({ holdoutDigest: DIGEST }), { holdout: mutate })
  assert(r.error && r.error.includes('Holdout'), name + ' was accepted', r)
  assert(r.result === null, name + ' emitted a result with close instructions', r)
  assert(r.labels.filter((l) => l === 'holdout').length === 1, name + ' retried the holdout', r)
}
const refused = await runWave(baseArgs({ holdoutDigest: DIGEST }), { holdout: (v) => ({ ...v, reserved: false, evaluated: false }) })
assert(/retired/.test(refused.error) && !/declared/.test(refused.error.replace('never fall back to `declared`', '')), 'exit 4 must retire the digest', refused)
JS
}

@test "wave: requires never share a wave, dependents start on the landed SHA" {
  wave_js <<'JS'
const climbs = [
  { climb_id: 'HC-1', surface_id: 'build.cache', bucket: 'candidate' },
  { climb_id: 'HC-2', surface_id: 'test.shard', bucket: 'candidate', requires: ['HC-1'] },
  { climb_id: 'HC-3', surface_id: 'lint.cache', bucket: 'candidate' },
]
const r = await runWave(baseArgs({ climbs }))
assert(r.error === null, 'unexpected error ' + r.error, r)
for (const wave of r.result.waves) assert(!(wave.climb_ids.includes('HC-1') && wave.climb_ids.includes('HC-2')), 'HC-1 and HC-2 shared a wave', r)
assert(r.result.waves[0].base_sha === BASE, 'first wave not on baseRef', r)
assert(r.labels.indexOf('land-1') < r.labels.indexOf('climb:HC-2'), 'HC-2 dispatched before HC-1 landed', r)
const w2 = r.result.waves.find((w) => w.climb_ids.includes('HC-2'))
assert(w2.base_sha === sha('land-1'), 'HC-2 not on the landed SHA', r)
const landing = r.calls.find((c) => c.label === 'land-1')
assert(landing.prompt.includes('HC-1=') && !landing.prompt.includes('HC-3='), 'landing should carry only required climbs', r)
assert(r.result.integration.integrated_climb_ids.length === 3, 'integration should cover landed + unlanded survivors', r)
JS
}

@test "wave: failed or rejected prerequisites block dependents instead of dispatching them" {
  wave_js <<'JS'
for (const verdict of ['no_gain', 'ceiling', 'dead_end', 'blocked']) {
  const r = await runWave(baseArgs(), { 'climb:HC-0': (v) => ({ ...v, verdict }) })
  assert(r.error === null, verdict + ': unexpected error ' + r.error, r)
  assert(!r.labels.some((l) => l === 'climb:HC-1' || l === 'climb:HC-2'), verdict + ': dependents dispatched', r)
  assert(r.result.blocked.length === 2 && r.result.blocked.every((b) => b.state === 'blocked'), verdict + ': dependents not reported blocked', r)
  assert(!r.labels.includes('land-1'), verdict + ': a failed prerequisite was landed', r)
  assert(r.result.evidence.consolidated_climb_ids.includes('HC-0'), verdict + ': HC-0 evidence lost', r)
}
const rejected = await runWave(baseArgs(), { 'review:HC-0': (v) => ({ ...v, approved: false }) })
assert(rejected.error === null && !rejected.labels.includes('climb:HC-1'), 'review-rejected HC-0 must block', rejected)
const climbs = [
  { climb_id: 'HC-1', surface_id: 'build.cache', bucket: 'candidate' },
  { climb_id: 'HC-2', surface_id: 'test.shard', bucket: 'candidate', requires: ['HC-1'] },
  { climb_id: 'HC-3', surface_id: 'lint.cache', bucket: 'candidate', requires: ['HC-2'] },
]
const chain = await runWave(baseArgs({ climbs }), { 'climb:HC-1': (v) => ({ ...v, verdict: 'no_gain' }) })
assert(chain.error === null && chain.labels.filter((l) => l.startsWith('climb:')).length === 1, 'transitive dependents dispatched', chain)
assert(chain.result.status['HC-3'] === 'blocked', 'HC-3 not transitively blocked', chain)
JS
}

@test "wave: conflicts, shared resources and invalidates serialize climbs across waves" {
  wave_js <<'JS'
const climbs = [
  { climb_id: 'HC-1', surface_id: 'a.one', bucket: 'candidate', conflicts: ['src/x'] },
  { climb_id: 'HC-2', surface_id: 'a.two', bucket: 'candidate', conflicts: ['src/x'] },
  { climb_id: 'HC-3', surface_id: 'a.three', bucket: 'candidate', resource: 'gpu0' },
  { climb_id: 'HC-4', surface_id: 'a.four', bucket: 'candidate', resource: 'gpu0' },
  { climb_id: 'HC-5', surface_id: 'a.five', bucket: 'candidate', invalidates: ['a.six'] },
  { climb_id: 'HC-6', surface_id: 'a.six', bucket: 'candidate' },
]
const r = await runWave(baseArgs({ climbs, remainingBudgets: { agent_budget_ceiling_usd: 60, external_api_usd: 0, compute_minutes: 600, max_iterations: 60 } }))
assert(r.error === null, 'unexpected error ' + r.error, r)
const together = (a, b) => r.result.waves.some((w) => w.climb_ids.includes(a) && w.climb_ids.includes(b))
assert(!together('HC-1', 'HC-2') && !together('HC-3', 'HC-4') && !together('HC-5', 'HC-6'), 'clashing climbs shared a wave', r)
assert(r.labels.indexOf('climb:HC-6') > r.labels.findIndex((l) => l.startsWith('land-') ), 'HC-6 measured before HC-5 landed', r)
const w6 = r.result.waves.find((w) => w.climb_ids.includes('HC-6'))
assert(w6.base_sha !== BASE, 'HC-6 baseline not taken after the invalidating climb landed', r)
JS
}

@test "wave: evidence from reverted, dead-end, ceiling and rejected climbs is always consolidated" {
  wave_js <<'JS'
const climbs = [
  { climb_id: 'HC-1', surface_id: 'a.one', bucket: 'candidate' },
  { climb_id: 'HC-2', surface_id: 'a.two', bucket: 'candidate' },
  { climb_id: 'HC-3', surface_id: 'a.three', bucket: 'ablation' },
  { climb_id: 'HC-4', surface_id: 'a.four', bucket: 'candidate' },
]
const overrides = {
  'climb:HC-1': (v) => ({ ...v, verdict: 'no_gain' }),
  'climb:HC-2': (v) => ({ ...v, verdict: 'dead_end' }),
  'climb:HC-3': (v) => ({ ...v, verdict: 'ceiling' }),
  'review:HC-4': (v) => ({ ...v, approved: false }),
}
const r = await runWave(baseArgs({ climbs }), overrides)
assert(r.error === null, 'unexpected error ' + r.error, r)
const prompt = r.calls.find((c) => c.label === 'evidence').prompt
for (const id of ['HC-1', 'HC-2', 'HC-3', 'HC-4']) {
  assert(prompt.includes('  ' + id + ' ' + sha('head:' + id) + ' docs/hill-climb/campaigns/c1/' + id), id + ' missing from consolidation', r)
}
assert(r.result.integration === null && /hill-climb\/c1\/evidence/.test(r.result.next), 'evidence branch must still be handed back', r)
const lossy = await runWave(baseArgs({ climbs }), { ...overrides, evidence: (v) => ({ ...v, consolidated_climb_ids: ['HC-4'] }) })
assert(lossy.error && lossy.error.includes('evidence set mismatch'), 'partial consolidation accepted', lossy)
const late = await runWave(baseArgs(), { 'land-1': (v) => ({ ...v, guardrails_passed: false }) })
assert(late.error && late.error.includes('preserved on hill-climb/c1/evidence'), 'evidence not consolidated after a landing failure', late)
JS
}

@test "wave: per-worker budget slices are bounded and enforced" {
  wave_js <<'JS'
const climbs = [
  { climb_id: 'HC-1', surface_id: 'a.one', bucket: 'candidate' },
  { climb_id: 'HC-2', surface_id: 'a.two', bucket: 'candidate' },
  { climb_id: 'HC-3', surface_id: 'a.three', bucket: 'candidate' },
  { climb_id: 'HC-4', surface_id: 'a.four', bucket: 'candidate' },
]
const budgets = { agent_budget_ceiling_usd: 40, external_api_usd: 8, compute_minutes: 120, max_iterations: 8 }
const r = await runWave(baseArgs({ climbs, remainingBudgets: budgets }))
assert(r.error === null, 'unexpected error ' + r.error, r)
const first = r.result.waves[0]
assert(first.slice.agent_budget_ceiling_usd === 10 && first.slice.max_iterations === 2, 'slice must divide by all pending climbs', r)
assert(r.calls.find((c) => c.label === 'climb:HC-1').prompt.includes('agent $10'), 'slice not given to the worker', r)
for (const w of r.result.waves) for (const k of Object.keys(budgets)) assert(w.slice[k] * w.climb_ids.length <= budgets[k] + 1e-9, 'wave slices exceed the remaining ' + k, r)
const over = await runWave(baseArgs({ climbs, remainingBudgets: budgets }), { 'climb:HC-2': (v) => ({ ...v, spent: { ...v.spent, agent_usd: 10.5 } }) })
assert(over.error && over.error.includes('overspent'), 'overspend accepted', over)
const thin = await runWave(baseArgs({ climbs, remainingBudgets: { ...budgets, max_iterations: 3 } }))
assert(thin.error === null && thin.labels.every((l) => !l.startsWith('climb:')), 'climbs dispatched without an iteration each', thin)
assert(thin.result.blocked.every((b) => b.state === 'unscheduled'), 'budget exhaustion not reported', thin)
JS
}

@test "wave: disk admission precedes every worktree and leases are released on teardown" {
  wave_js <<'JS'
const r = await runWave(baseArgs({ holdoutDigest: DIGEST }))
assert(r.error === null, 'unexpected error ' + r.error, r)
const L = r.labels
for (const [i, call] of r.calls.entries()) {
  if (call.opts.isolation !== 'worktree') continue
  const before = L.slice(0, i).filter((l) => l.startsWith('admit:')).length
  const after = L.slice(i).filter((l) => l.startsWith('release:')).length
  assert(before > 0 && after > 0, call.label + ' not bracketed by admission and release', r)
}
assert(r.result.leases.admitted.length === r.result.leases.released.length, 'leases leaked', r)
const admit = r.calls.find((c) => c.label === 'admit:Climb-w1').prompt
assert(admit.includes('--reserve-gib 4 --lease-id c1.climb-HC-1') && admit.includes('--lease-id c1.climb-HC-2'), 'wave leases not requested', r)
const refused = await runWave(baseArgs(), { 'admit:HC-0-w1': (v) => ({ ...v, admitted: false }) })
assert(refused.error && refused.error.includes('admission refused') && !refused.labels.includes('climb:HC-0'), 'dispatched after a refused admission', refused)
const partial = await runWave(baseArgs(), { 'admit:HC-0-w1': (v) => ({ ...v, lease_ids: [] }) })
assert(partial.error && !partial.labels.includes('climb:HC-0'), 'dispatched with missing leases', partial)
const crash = await runWave(baseArgs(), { 'land-1': () => { throw new Error('worker crashed') } })
assert(crash.error && crash.labels.includes('release:land-1'), 'lease not released after a worker failure', crash)
JS
}

@test "wave: pilot receipts bind the full stage scope and resolve per stage" {
  wave_js <<'JS'
const climbs = [
  { climb_id: 'HC-0', surface_id: 'harness.noise', bucket: 'prerequisite' },
  { climb_id: 'HC-1', surface_id: 'a.one', bucket: 'candidate', targets: { unit: 's', direction: 'lower_is_better', baseline: 10, wave: 8, stretch: 6 } },
  { climb_id: 'HC-2', surface_id: 'a.two', bucket: 'candidate' },
  { climb_id: 'HC-3', surface_id: 'a.three', bucket: 'candidate' },
]
const descriptor = (c) => ({ climb_id: c.climb_id, surface_id: c.surface_id, bucket: c.bucket, requires: [], conflicts: [], invalidates: [], resource: '', targets: c.targets ?? null })
const fingerprint = (list, baseRef, stageBase) => canonical({ campaign: 'c1', stage: 'Climb', base_ref: baseRef, campaign_base_ref: stageBase, max_parallel: 3, climbs: list.filter((c) => c.bucket !== 'prerequisite').map(descriptor) })
const pilot = { completed: true, recipe: 'hillclimb-wave', run_id: 'run-1', stage: 'Climb', target_ids: ['HC-1', 'HC-2'], success_ids: ['HC-1', 'HC-2'], scope_fingerprint: fingerprint(climbs, BASE, sha('land-1')) }
const common = { maxParallelWorkers: 3, maxParallel: 3, runId: 'run-1', parallelJustification: 'independent surfaces', loopSafety: { budget_ceiling_usd: 40 } }
const ok = await runWave(baseArgs({ ...common, climbs, pilotReceipt: pilot }))
assert(ok.error === null, 'approved 3-worker climb wave after a 1-target HC-0 failed: ' + ok.error, ok)
assert(ok.result.waves.find((w) => w.stage === 'Climb').climb_ids.length === 3, 'Climb wave did not use 3 workers', ok)
const mutated = climbs.map((c) => (c.climb_id === 'HC-3' ? { ...c, surface_id: 'a.changed' } : c))
const r1 = await runWave(baseArgs({ ...common, climbs: mutated, pilotReceipt: pilot }))
assert(r1.error && r1.error.includes('pilotReceipt') && !r1.labels.some((l) => l.startsWith('climb:')), 'mutated surface reused the pilot', r1)
const r2 = await runWave(baseArgs({ ...common, climbs, baseRef: sha('moved'), pilotReceipt: pilot }))
assert(r2.error && r2.error.includes('pilotReceipt'), 'moved baseRef reused the pilot', r2)
const retarget = climbs.map((c) => (c.climb_id === 'HC-1' ? { ...c, targets: { ...c.targets, wave: 9 } } : c))
const r3 = await runWave(baseArgs({ ...common, climbs: retarget, pilotReceipt: pilot }))
assert(r3.error && r3.error.includes('pilotReceipt'), 'changed targets reused the pilot', r3)
const r4 = await runWave(baseArgs({ ...common, climbs, pilotReceipt: { ...pilot, stage: 'HC-0' } }))
assert(r4.error && r4.error.includes('pilotReceipt'), 'pilot for another stage accepted', r4)
const r5 = await runWave(baseArgs({ ...common, maxParallelWorkers: 2, climbs, pilotReceipt: pilot }))
assert(r5.error && r5.error.includes('max_parallel_workers'), 'maxParallel above the plan cap accepted', r5)
const scope = ok.logs.find((l) => l.event === 'workflow_pilot_scope' && l.stage === 'Climb')
assert(scope && scope.scope_fingerprint === pilot.scope_fingerprint, 'Climb pilot scope not logged with the landed post-HC-0 SHA', ok)
JS
}

@test "wave: changing HC-0 and its landed SHA invalidates a prior 3-worker pilot" {
  wave_js <<'JS'
const climbs = [
  { climb_id: 'HC-0', surface_id: 'harness.noise', bucket: 'prerequisite' },
  { climb_id: 'HC-1', surface_id: 'a.one', bucket: 'candidate' },
  { climb_id: 'HC-2', surface_id: 'a.two', bucket: 'candidate' },
  { climb_id: 'HC-3', surface_id: 'a.three', bucket: 'candidate' },
]
const descriptor = (c) => ({ climb_id: c.climb_id, surface_id: c.surface_id, bucket: c.bucket, requires: [], conflicts: [], invalidates: [], resource: '', targets: null })
const fp = canonical({ campaign: 'c1', stage: 'Climb', base_ref: BASE, campaign_base_ref: sha('land-1'), max_parallel: 3, climbs: climbs.slice(1).map(descriptor) })
const pilot = { completed: true, recipe: 'hillclimb-wave', run_id: 'run-1', stage: 'Climb', target_ids: ['HC-1', 'HC-2'], success_ids: ['HC-1', 'HC-2'], scope_fingerprint: fp }
const common = { climbs, maxParallelWorkers: 3, maxParallel: 3, runId: 'run-1', parallelJustification: 'independent surfaces', loopSafety: { budget_ceiling_usd: 40 }, pilotReceipt: pilot }
const same = await runWave(baseArgs(common))
assert(same.error === null && same.result.waves.some((w) => w.stage === 'Climb' && w.climb_ids.length === 3), 'pilot for the same landed HC-0 rejected: ' + same.error, same)
const moved = await runWave(baseArgs(common), { 'land-1': (v) => ({ ...v, base_head_sha: sha('hc0-changed') }) })
assert(moved.error && moved.error.includes('pilotReceipt') && moved.error.includes(sha('hc0-changed')), 'stale pilot reused after HC-0 landed a different SHA', moved)
assert(!moved.labels.some((l) => /^climb:HC-[123]$/.test(l)), 'Climb dispatched on a stale pilot', moved)
assert(moved.labels.includes('evidence') && moved.error.includes('preserved on hill-climb/c1/evidence'), 'HC-0 evidence not consolidated after the pilot refusal', moved)
JS
}

@test "wave: refuses unapproved plans, mutable base refs, and missing disk or budget inputs" {
  wave_js <<'JS'
const bad = {
  'unapproved': { planApproved: false },
  'mutable base': { baseRef: 'HEAD' },
  'no disk': { diskReserveGib: undefined },
  'no budgets': { remainingBudgets: undefined },
  'no plan cap': { maxParallelWorkers: undefined },
  'requires cycle': { climbs: [
    { climb_id: 'HC-1', surface_id: 'a.one', bucket: 'candidate', requires: ['HC-2'] },
    { climb_id: 'HC-2', surface_id: 'a.two', bucket: 'candidate', requires: ['HC-1'] },
  ] },
  'unknown requirement': { climbs: [{ climb_id: 'HC-1', surface_id: 'a.one', bucket: 'candidate', requires: ['HC-7'] }] },
}
for (const [name, extra] of Object.entries(bad)) {
  const r = await runWave(baseArgs(extra))
  assert(r.error && r.calls.length === 0, name + ' dispatched work', r)
}
JS
}

@test "wave: --store paths are shell-quoted and propagated; external stores validate without --range" {
  wave_js <<'JS'
const store = "/tmp/private store/it's"
const r = await runWave(baseArgs({ store, holdoutDigest: DIGEST }))
assert(r.error === null, 'unexpected error ' + r.error, r)
const quoted = "--store '/tmp/private store/it'\\''s'"
const climb = r.calls.find((c) => c.label === 'climb:HC-1').prompt
assert(climb.includes('history --surface build.cache ' + quoted), 'history lacks the quoted store', r)
assert(climb.includes('status --campaign c1 ' + quoted) && climb.includes('record --campaign c1 ' + quoted), 'status/record lack the quoted store', r)
assert(!climb.includes('--store /tmp/private store'), 'unquoted store leaked', r)
assert(r.result.next.includes('validate --campaign c1 ' + quoted) && !r.result.next.includes('--range'), 'external store must validate without --range', r)
JS
}

@test "wave: external --store never routes records through git and requires evidence_persisted" {
  wave_js <<'JS'
const store = "/tmp/private store/it's"
const r = await runWave(baseArgs({ store, holdoutDigest: DIGEST }))
assert(r.error === null && r.result.external_store === true, 'unexpected error ' + r.error, r)
for (const label of ['climb:HC-0', 'climb:HC-1', 'climb:HC-2', 'evidence', 'integrate', 'holdout']) {
  const prompt = r.calls.find((c) => c.label === label).prompt
  assert(!/git (add|commit)/.test(prompt) && !prompt.includes('Commit the campaign records') && !/commit (the new integration events|ONLY the holdout)/.test(prompt), label + ' instructs committing external records', r)
}
const evidence = r.calls.find((c) => c.label === 'evidence')
assert(!evidence.prompt.includes('git checkout -B') && evidence.opts.isolation !== 'worktree' && !r.labels.includes('admit:evidence'), 'external evidence consolidated through a git branch', r)
assert(r.calls.find((c) => c.label === 'integrate').prompt.includes('git checkout -B hill-climb/c1/integration ' + sha('land-1')), 'external integration must start on the landed base', r)
assert(r.result.next.includes("trellis hill-climb validate --campaign c1 --store '/tmp/private store/it'\\''s' (external") && !r.result.next.includes('--range') && !r.result.next.includes('hill-climb/c1/evidence'), 'external next instructions wrong: ' + r.result.next, r)
for (const [label, mutate] of [['climb:HC-1', (v) => ({ ...v, evidence_persisted: false })], ['integrate', (v) => ({ ...v, evidence_persisted: false })], ['holdout', (v) => ({ ...v, evidence_persisted: false })]]) {
  const bad = await runWave(baseArgs({ store, holdoutDigest: DIGEST }), { [label]: mutate })
  assert(bad.error && bad.result === null, label + ' accepted evidence_persisted=false', bad)
}
const inRepo = await runWave(baseArgs({ store: 'docs/hill-climb' }))
assert(inRepo.error === null && inRepo.result.external_store === false && inRepo.result.next.includes('--range=' + BASE + '..HEAD'), 'in-repo --store treated as external', inRepo)
const flagged = await runWave(baseArgs({ store: 'records/hc', externalStore: false }))
assert(flagged.error === null && flagged.result.external_store === false, 'externalStore=false ignored', flagged)
JS
}

@test "wave: integration head must advance past the base and holdout numbers must be finite" {
  wave_js <<'JS'
for (const [name, head] of [['baseRef', BASE], ['post-HC-0 base', sha('land-1')], ['evidence head', sha('evidence')]]) {
  const r = await runWave(baseArgs({ holdoutDigest: DIGEST }), { integrate: (v) => ({ ...v, integration_head_sha: head, evidence_head_sha: head }) })
  assert(r.error && r.error.includes('Integrate') && r.error.includes('integration head'), name + ' spoofed as integration head was accepted', r)
  assert(!r.labels.includes('holdout'), name + ' spoof dispatched the holdout', r)
}
const delta = await runWave(baseArgs(), { integrate: (v) => ({ ...v, delta_integrated: null }) })
assert(delta.error && delta.error.includes('delta'), 'null integrated delta accepted', delta)
for (const [name, mutate] of [
  ['value null', (v) => ({ ...v, value: null })],
  ['value missing', (v) => { const { value, ...rest } = v; return rest }],
  ['value NaN', (v) => ({ ...v, value: NaN })],
  ['delta null', (v) => ({ ...v, delta_vs_baseline: null })],
  ['delta Infinity', (v) => ({ ...v, delta_vs_baseline: Infinity })],
]) {
  const r = await runWave(baseArgs({ holdoutDigest: DIGEST }), { holdout: mutate })
  assert(r.error && r.error.includes('Holdout') && r.error.includes('finite'), name + ' holdout accepted', r)
  assert(r.result === null, name + ' emitted close instructions', r)
}
JS
}

@test "wave: integration and holdout records are durably handed off before teardown" {
  wave_js <<'JS'
const r = await runWave(baseArgs({ holdoutDigest: DIGEST }))
assert(r.error === null, 'unexpected error ' + r.error, r)
const integrate = r.calls.find((c) => c.label === 'integrate').prompt
assert(/commit the new integration events under docs\/hill-climb\/campaigns\/c1\/ onto hill-climb\/c1\/integration/.test(integrate) && integrate.includes('evidence_head_sha equal to integration_head_sha'), 'integration prompt lacks the durable evidence commit', r)
const holdout = r.calls.find((c) => c.label === 'holdout').prompt
assert(holdout.includes('git checkout -B hill-climb/c1/holdout') && holdout.includes('holdout_reserved and holdout_result') && holdout.includes('BEFORE returning'), 'holdout prompt lacks the durable handoff', r)
assert(r.result.next.includes('merge hill-climb/c1/holdout at ' + sha('holdout-evidence')) && r.result.next.includes(sha('integrate')), 'close instructions lose the holdout record: ' + r.result.next, r)
const integrationCases = {
  'not committed': (v) => ({ ...v, evidence_committed: false }),
  'committed elsewhere': (v) => ({ ...v, evidence_head_sha: sha('elsewhere') }),
  'not persisted': (v) => ({ ...v, evidence_persisted: false }),
}
for (const [name, mutate] of Object.entries(integrationCases)) {
  const bad = await runWave(baseArgs({ holdoutDigest: DIGEST }), { integrate: mutate })
  assert(bad.error && bad.error.includes('Integrate') && !bad.labels.includes('holdout'), 'integration ' + name + ' accepted', bad)
}
const holdoutCases = {
  'no branch': (v) => ({ ...v, evidence_branch: '' }),
  'other branch': (v) => ({ ...v, evidence_branch: 'scratch' }),
  'no sha': (v) => ({ ...v, evidence_head_sha: '' }),
  'not committed': (v) => ({ ...v, evidence_head_sha: sha('integrate') }),
  'not persisted': (v) => ({ ...v, evidence_persisted: false }),
}
for (const [name, mutate] of Object.entries(holdoutCases)) {
  const bad = await runWave(baseArgs({ holdoutDigest: DIGEST }), { holdout: mutate })
  assert(bad.error && bad.error.includes('Holdout'), 'holdout handoff ' + name + ' accepted', bad)
  assert(bad.result === null, 'holdout handoff ' + name + ' emitted close instructions', bad)
}
JS
}

@test "wave: integration prompt names already-landed and to-merge climbs exactly" {
  wave_js <<'JS'
const climbs = [
  { climb_id: 'HC-1', surface_id: 'build.cache', bucket: 'candidate' },
  { climb_id: 'HC-2', surface_id: 'test.shard', bucket: 'candidate', requires: ['HC-1'] },
]
const r = await runWave(baseArgs({ climbs }))
assert(r.error === null, 'unexpected error ' + r.error, r)
const prompt = r.calls.find((c) => c.label === 'integrate').prompt
assert(prompt.includes('approvedClimbIds: ["HC-1","HC-2"]'), 'approvedClimbIds missing', r)
assert(prompt.includes('alreadyLandedClimbIds: ["HC-1"]'), 'already-landed HC-1 not named', r)
assert(prompt.includes('branchesToMerge: ["HC-2"]') && prompt.includes('HC-2=' + sha('head:HC-2')) && !prompt.includes('HC-1=' + sha('head:HC-1')), 'merge list wrong', r)
assert(JSON.stringify(r.result.integration.integrated_climb_ids) === '["HC-1","HC-2"]', 'receipt membership did not come from the prompt', r)
JS
}

@test "wave: invalidators run first; a later kept invalidator marks earlier measurements stale" {
  wave_js <<'JS'
const order = await runWave(baseArgs({ climbs: [
  { climb_id: 'HC-1', surface_id: 'a.one', bucket: 'candidate' },
  { climb_id: 'HC-2', surface_id: 'a.two', bucket: 'candidate', invalidates: ['a.one'] },
] }))
assert(order.error === null, 'unexpected error ' + order.error, order)
assert(order.labels.indexOf('climb:HC-2') < order.labels.indexOf('land-1') && order.labels.indexOf('land-1') < order.labels.indexOf('climb:HC-1'), 'later-planned invalidator did not run and land first', order)
assert(order.result.waves.find((w) => w.climb_ids.includes('HC-1')).base_sha === sha('land-1'), 'HC-1 not measured on the post-invalidation base', order)
assert(order.result.stale_invalidated.length === 0, 'correctly ordered climbs marked stale', order)

// Invalidation cycle HC-1 -> HC-3 -> HC-2 -> HC-1 (HC-1 fails): HC-2 is kept
// unlanded, then kept HC-3 invalidates it — HC-2 must not be co-integrated.
const cycle = await runWave(baseArgs({ climbs: [
  { climb_id: 'HC-1', surface_id: 'a.one', bucket: 'candidate', invalidates: ['a.three'] },
  { climb_id: 'HC-2', surface_id: 'a.two', bucket: 'candidate', invalidates: ['a.one'] },
  { climb_id: 'HC-3', surface_id: 'a.three', bucket: 'candidate', invalidates: ['a.two'] },
] }), { 'climb:HC-1': (v) => ({ ...v, verdict: 'no_gain' }) })
assert(cycle.error === null, 'unexpected error ' + cycle.error, cycle)
assert(cycle.labels.indexOf('climb:HC-2') < cycle.labels.indexOf('climb:HC-3'), 'scenario did not measure HC-2 first', cycle)
assert(cycle.result.status['HC-2'] === 'stale' && cycle.result.stale_invalidated.some((s) => s.climb_id === 'HC-2' && s.stale_invalidated === true && s.invalidated_by === 'HC-3'), 'HC-2 not marked stale', cycle)
const integrate = cycle.calls.find((c) => c.label === 'integrate').prompt
assert(integrate.includes('approvedClimbIds: ["HC-3"]') && !integrate.includes('HC-2='), 'stale HC-2 silently co-integrated', cycle)
assert(/re-measure HC-2 on the post-invalidation base/.test(cycle.result.next), 'next lacks the re-measure requirement', cycle)

// Two-cycle where the earlier climb had to land: fail closed after evidence.
const landed = await runWave(baseArgs({ climbs: [
  { climb_id: 'HC-1', surface_id: 'a.one', bucket: 'candidate', invalidates: ['a.two'] },
  { climb_id: 'HC-2', surface_id: 'a.two', bucket: 'candidate', invalidates: ['a.one'] },
] }))
assert(landed.error && landed.error.includes('stale measurement') && landed.error.includes('HC-1'), 'landed stale measurement accepted', landed)
assert(!landed.labels.includes('integrate') && landed.labels.includes('evidence'), 'stale landed climb reached integration or lost evidence', landed)
JS
}

@test "wave: teardown must remove worktrees; completed wave evidence survives a teardown failure" {
  wave_js <<'JS'
for (const [name, mutate] of [['worktrees_removed=false', (v) => ({ ...v, worktrees_removed: false })], ['leases_released=false', (v) => ({ ...v, leases_released: false })]]) {
  const r = await runWave(baseArgs(), { 'release:Climb-w1': mutate })
  assert(r.error && r.error.includes('release:Climb-w1'), name + ' accepted as teardown', r)
  const evidence = r.calls.find((c) => c.label === 'evidence')
  assert(evidence, name + ': completed wave receipts discarded before evidence', r)
  for (const id of ['HC-0', 'HC-1', 'HC-2']) assert(evidence.prompt.includes('  ' + id + ' ' + sha('head:' + id)), name + ': ' + id + ' evidence dropped', r)
  assert(r.error.includes('preserved on hill-climb/c1/evidence') && r.result === null && !r.labels.includes('integrate'), name + ': run continued past a failed teardown', r)
}
JS
}

@test "wave: campaign-wide no_progress_iterations caps wave width and stops dispatch" {
  wave_js <<'JS'
const climbs = [
  { climb_id: 'HC-1', surface_id: 'a.one', bucket: 'candidate' },
  { climb_id: 'HC-2', surface_id: 'a.two', bucket: 'candidate' },
]
const budgets = { agent_budget_ceiling_usd: 40, external_api_usd: 8, compute_minutes: 120, max_iterations: 12 }
const revert = { 'climb:HC-1': (v) => ({ ...v, verdict: 'no_gain' }), 'climb:HC-2': (v) => ({ ...v, verdict: 'no_gain' }) }
const r = await runWave(baseArgs({ climbs, remainingBudgets: { ...budgets, no_progress_iterations: 1 } }), revert)
assert(r.error === null, 'unexpected error ' + r.error, r)
assert(r.result.waves.every((w) => w.climb_ids.length === 1), 'parallel reverts could jointly exceed the limit', r)
assert(r.labels.filter((l) => l.startsWith('climb:')).length === 1 && r.result.status['HC-2'] === 'unscheduled', 'dispatched past an exhausted no-progress allowance', r)
assert(r.result.blocked.some((b) => b.reason.includes('no_progress_iterations')) && r.result.budgets.no_progress_remaining === 0, 'exhaustion not reported', r)
assert(r.calls.find((c) => c.label === 'climb:HC-1').prompt.includes('stop after 1 consecutive non-keep'), 'worker not told its allowance', r)
const alias = await runWave(baseArgs({ climbs, remainingBudgets: { ...budgets, noProgressIterations: 1 } }), revert)
assert(alias.result.waves.every((w) => w.climb_ids.length === 1) && alias.labels.filter((l) => l.startsWith('climb:')).length === 1, 'noProgressIterations alias ignored', alias)
const keep = await runWave(baseArgs({ climbs, remainingBudgets: { ...budgets, no_progress_iterations: 1 }, noProgressLimit: 3 }))
assert(keep.error === null && keep.labels.includes('climb:HC-2') && keep.result.budgets.no_progress_remaining === 3, 'a keep did not reset the allowance to the plan limit', keep)
const zero = await runWave(baseArgs({ climbs, remainingBudgets: { ...budgets, no_progress_iterations: 0 } }))
assert(zero.error === null && !zero.labels.some((l) => l.startsWith('climb:')), 'dispatched with zero no-progress allowance', zero)
const over = await runWave(baseArgs({ climbs, remainingBudgets: { ...budgets, no_progress_iterations: 1 } }), { 'climb:HC-1': (v) => ({ ...v, verdict: 'no_gain', spent: { ...v.spent, iterations: 2 } }) })
assert(over.error && over.error.includes('no_progress_iterations allowance'), 'worker overran its no-progress allowance', over)
const wide = await runWave(baseArgs({ climbs, remainingBudgets: { ...budgets, no_progress_iterations: 5 } }), revert)
assert(wide.result.waves[0].climb_ids.length === 2, 'ample allowance should keep the default width', wide)
JS
}

@test "wave: an individual climb head is never accepted as the integration head" {
  wave_js <<'JS'
for (const id of ['HC-0', 'HC-1', 'HC-2']) {
  const head = sha('head:' + id)
  const r = await runWave(baseArgs({ holdoutDigest: DIGEST }), { integrate: (v) => ({ ...v, integration_head_sha: head, evidence_head_sha: head }) })
  assert(r.error && r.error.includes('Integrate') && r.error.includes('individual climb head'), id + ' head accepted as integration head', r)
  assert(!r.labels.includes('holdout') && r.result === null, id + ' head spoof dispatched the holdout', r)
}
const ok = await runWave(baseArgs())
assert(ok.error === null && ok.calls.find((c) => c.label === 'integrate').prompt.includes('git merge --no-ff'), 'integration merge may fast-forward onto a climb head', ok)
// External store with already-landed HC-1 and failed HC-2 (empty toMerge):
// substituting HC-2's head as integration_head_sha must still be rejected.
const extClimbs = [
  { climb_id: 'HC-1', surface_id: 'a.one', bucket: 'candidate' },
  { climb_id: 'HC-2', surface_id: 'a.two', bucket: 'candidate', requires: ['HC-1'] },
]
const extSpoof = await runWave(
  baseArgs({ store: '/srv/hc/private', climbs: extClimbs, holdoutDigest: DIGEST }),
  {
    'climb:HC-2': (v) => ({ ...v, verdict: 'dead_end' }),
    integrate: (v) => ({ ...v, integration_head_sha: sha('head:HC-2') }),
  },
)
assert(extSpoof.error && extSpoof.error.includes('Integrate') && !extSpoof.labels.includes('holdout'), 'external empty-toMerge accepted failed HC-2 head', extSpoof)
JS
}

@test "wave: holdout needs guardrails_passed === true and a fresh evidence commit" {
  wave_js <<'JS'
for (const [name, mutate] of [
  ['guardrails null', (v) => ({ ...v, guardrails_passed: null })],
  ['guardrails missing', (v) => { const { guardrails_passed, ...rest } = v; return rest }],
  ['guardrails false', (v) => ({ ...v, guardrails_passed: false })],
]) {
  const r = await runWave(baseArgs({ holdoutDigest: DIGEST }), { holdout: mutate })
  assert(r.error && r.error.includes('Holdout') && r.error.includes('guardrails_passed'), name + ' holdout accepted', r)
  assert(r.result === null, name + ' emitted close instructions', r)
}
for (const [name, evidenceSha] of [['baseRef', BASE], ['post-HC-0 base', sha('land-1')], ['consolidated evidence', sha('evidence')], ['integration head', sha('integrate')], ['HC-0 head', sha('head:HC-0')], ['HC-1 head', sha('head:HC-1')], ['HC-2 head', sha('head:HC-2')]]) {
  const r = await runWave(baseArgs({ holdoutDigest: DIGEST }), { holdout: (v) => ({ ...v, evidence_head_sha: evidenceSha }) })
  assert(r.error && r.error.includes('Holdout'), 'holdout evidence at ' + name + ' accepted', r)
  assert(r.result === null, 'holdout evidence at ' + name + ' emitted close instructions', r)
}
JS
}

@test "wave: a keep then revert leaves its trailing non-keep streak charged campaign-wide" {
  wave_js <<'JS'
const climbs = [
  { climb_id: 'HC-1', surface_id: 'a.one', bucket: 'candidate' },
  { climb_id: 'HC-2', surface_id: 'a.two', bucket: 'candidate' },
]
const budgets = { agent_budget_ceiling_usd: 40, external_api_usd: 8, compute_minutes: 120, max_iterations: 12, no_progress_iterations: 1 }
const keepRevert = (trailing, iterations = 2) => ({ 'climb:HC-1': (v) => ({ ...v, spent: { ...v.spent, iterations }, trailing_non_keep_iterations: trailing }) })
const r = await runWave(baseArgs({ climbs, remainingBudgets: budgets }), keepRevert(1))
assert(r.error === null, 'unexpected error ' + r.error, r)
assert(r.result.budgets.no_progress_remaining === 0 && !r.labels.includes('climb:HC-2') && r.result.status['HC-2'] === 'unscheduled', 'keep -> revert reset the streak to the full limit', r)
const limit = await runWave(baseArgs({ climbs, remainingBudgets: budgets, noProgressLimit: 3 }), keepRevert(1))
assert(limit.error === null && limit.labels.includes('climb:HC-2') && limit.calls.find((c) => c.label === 'climb:HC-2').prompt.includes('stop after 2 consecutive'), 'remaining is not noProgressLimit - trailing', limit)
for (const [name, mutate, needle] of [
  ['missing on keep', { 'climb:HC-1': (v) => { const { trailing_non_keep_iterations, ...rest } = v; return rest } }, 'trailing_non_keep_iterations'],
  ['negative on keep', keepRevert(-1), 'trailing_non_keep_iterations'],
  ['more than iterations run', keepRevert(3), 'trailing_non_keep_iterations'],
  ['exceeds remaining', keepRevert(2, 3), 'no_progress_iterations allowance'],
]) {
  const bad = await runWave(baseArgs({ climbs, remainingBudgets: budgets }), mutate)
  assert(bad.error && bad.error.includes(needle) && !bad.labels.includes('climb:HC-2'), 'trailing ' + name + ' accepted', bad)
}
JS
}

@test "wave: a relative external store fails closed before any dispatch" {
  wave_js <<'JS'
for (const [name, extra] of [
  ['relative private store', { store: 'private/c1' }],
  ['dot-relative store', { store: './private/c1' }],
  ['tilde store', { store: '~/hc' }],
  ['flagged relative store', { store: 'docs/hill-climb', externalStore: true }],
]) {
  const r = await runWave(baseArgs(extra))
  assert(r.error && r.error.includes('absolute path') && r.calls.length === 0, name + ' accepted or dispatched', r)
}
const abs = await runWave(baseArgs({ store: '/srv/hc/private' }))
assert(abs.error === null && abs.result.external_store === true, 'absolute external store rejected', abs)
const inRepo = await runWave(baseArgs({ store: 'docs/hill-climb/alt' }))
assert(inRepo.error === null && inRepo.result.external_store === false, 'relative in-repo store rejected', inRepo)
JS
}

@test "validate-pr.sh integrates end-to-end with real Track 1 hill-climb.sh (valid, triple-dot, tampered)" {
  local hc="$REPO_ROOT/scripts/hill-climb.sh"
  [ -x "$hc" ]

  git -C "$PROJ" checkout -q -b feat/hc-integ
  local base_commit
  base_commit="$(git -C "$PROJ" rev-parse HEAD)"

  local plan="$SANDBOX/plan.json"
  cat > "$plan" <<'JSON'
{
  "schema_version": 1,
  "campaign_id": "2026-12-17-integ",
  "created_at": "2026-12-17T12:00:00Z",
  "approved_by": "owner",
  "approved_at": "2026-12-17T12:00:00Z",
  "budgets": {
    "agent_budget_ceiling_usd": 20.0,
    "external_api_usd": 0.0,
    "compute_minutes": 60,
    "max_iterations": 5,
    "no_progress_iterations": 2
  },
  "max_parallel_workers": 2,
  "surfaces": [
    {
      "surface_id": "prepush.battery",
      "climb_id": "HC-1",
      "bucket": "candidate",
      "provenance": "M",
      "requires": [],
      "conflicts": [],
      "resource": "cpu-exclusive",
      "invalidates": [],
      "targets": {
        "unit": "seconds",
        "direction": "lower_is_better",
        "baseline": 100.0,
        "wave": 80.0,
        "stretch": 60.0,
        "minimum_effect": 5.0
      },
      "reopen_if": null,
      "prior_campaign": null
    }
  ]
}
JSON

  local proto="$SANDBOX/protocol.json"
  cat > "$proto" <<'JSON'
{
  "schema_version": 1,
  "campaign_id": "2026-12-17-integ",
  "climb_id": "HC-1",
  "surface_id": "prepush.battery",
  "protocol_mode": "deterministic",
  "harness_command": "echo bench",
  "harness_sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
  "dataset_sha256": null,
  "holdout_sha256": null,
  "sampling": {"repetitions": 3, "paired_interleaving": "AB_BA"},
  "primary_metric": {"name": "wall_seconds", "unit": "seconds", "direction": "lower_is_better", "mde": 5.0},
  "guardrails": [{"name": "tests_pass", "op": "eq", "threshold": 1}],
  "judge": null,
  "lineage": 1,
  "parent_protocol_sha256": null
}
JSON

  local store="$PROJ/docs/hill-climb"
  (cd "$PROJ" && PYTHONDONTWRITEBYTECODE=1 "$hc" init --campaign 2026-12-17-integ --plan "$plan" --store "$store" --approved-by owner)
  local psha
  psha="$(cd "$PROJ" && PYTHONDONTWRITEBYTECODE=1 "$hc" protocol --campaign 2026-12-17-integ --climb HC-1 --file "$proto" --store "$store")"
  [ "${#psha}" -eq 64 ]

  local baseline="$SANDBOX/baseline.json"
  cat > "$baseline" <<JSON
{
  "value": 100.0,
  "repetitions": [100.0, 100.5, 99.5],
  "noise_floor": 0.5,
  "mde": 5.0,
  "condition": "quiet",
  "env_snapshot": {"host_hash": "0123456789abcdef", "load_avg_1m": 1.0, "free_disk_gib": 50.0, "thermal_state": "nominal"},
  "commit_sha": "$base_commit"
}
JSON
  (cd "$PROJ" && PYTHONDONTWRITEBYTECODE=1 "$hc" record --campaign 2026-12-17-integ --climb HC-1 --type baseline --data "$baseline" --store "$store")
  [ -e "$PROJ/.git/trellis-hill-climb/records.lock" ]
  git -C "$PROJ" add docs/hill-climb
  git -C "$PROJ" commit -q -m "add valid hill-climb baseline"

  run env PYTHONDONTWRITEBYTECODE=1 TRELLIS_ROOT="$REPO_ROOT" PROCESS_GATE_PROJECT_DIR="$PROJ" \
    PROCESS_GATE_RANGE="main...HEAD" "$BASH" "$VALIDATOR"
  [ "$status" -eq 0 ]

  local mid_commit
  mid_commit="$(git -C "$PROJ" rev-parse HEAD)"
  local events_file="$store/campaigns/2026-12-17-integ/HC-1/events.jsonl"
  python3 -B -c '
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text().replace("100.0", "101.0", 1))
' "$events_file"
  git -C "$PROJ" add "$events_file"
  git -C "$PROJ" commit -q -m "tamper committed baseline"

  run env PYTHONDONTWRITEBYTECODE=1 TRELLIS_ROOT="$REPO_ROOT" PROCESS_GATE_PROJECT_DIR="$PROJ" \
    PROCESS_GATE_RANGE="$mid_commit..HEAD" "$BASH" "$VALIDATOR"
  [ "$status" -eq 1 ]
}
