// hillclimb-wave — run one approved hill-climb campaign's Stage 2–3 as a workflow.
//
// Pairs with the `hill-climb` skill (core-rules/skills/hill-climb/SKILL.md).
// Preconditions the CALLER owns, never this recipe: the read-only audit is done,
// the owner approved it, and `trellis hill-climb init` already wrote plan.json.
// The recipe refuses to dispatch without `args.planApproved === true`.
//
// Stages, in strict order (each consumes the previous stage's receipts):
//   1. HC-0     — `prerequisite` climbs in topological waves. Every kept and
//                 reviewed prerequisite is LANDED onto the campaign-local base
//                 branch before any dependent climb dispatches; the landed head
//                 is an immutable SHA and becomes the next wave's base.
//   2. Climb    — `ablation` + `candidate` climbs in topological waves on that
//                 base. Every one implicitly requires every prerequisite.
//                 `requires` must be landed first (never the same wave); a
//                 prerequisite that ends no_gain/ceiling/dead_end/blocked or is
//                 rejected by review BLOCKS its dependents. `conflicts`, a shared
//                 non-lock-mediated `resource`, and `invalidates` serialize
//                 climbs across waves. Approved climbs that something pending
//                 requires or invalidates are landed before the next wave.
//      Review   — one read-only fresh-context review per kept climb, per wave.
//   3. Evidence — consolidate append-only records (events.jsonl, protocol.json,
//                 protocols/) from EVERY dispatched climb — kept, reverted,
//                 dead-end, ceiling, blocked, review-rejected — onto one
//                 evidence branch, independent of code acceptance. Runs even
//                 when a later stage fails.
//   4. Integrate — merge approved non-prerequisite climbs on the evidence head,
//                 re-measure the post-HC-0 base vs the integrated head, record
//                 `integration` on each integrated climb.
//   5. Holdout  — only with `args.holdoutDigest`: reserve and evaluate ONCE at
//                 exactly the integration head. Never retried; a refused (exit 4),
//                 invalidated or incomplete holdout fails the run with no close
//                 instructions.
// `deferred` / `saturated` surfaces are reported, never dispatched.
//
// Disk: every worktree (wave workers, landing, evidence, integration, holdout) is
// preceded by an `admit-disk` admission receipt for exactly its lease IDs and
// followed by a release receipt, even when the worktree agent fails.
//
// Budgets: before each wave the remaining campaign budget (`remainingBudgets`,
// from `trellis hill-climb status`) is divided evenly across every climb still
// to dispatch; each worker gets a bounded slice and must report `spent` within
// it, so parallel workers cannot jointly overspend the campaign ceiling.
//
// Truth lives in the CLI: workers record every attempt with
// `trellis hill-climb record`; this recipe only sequences and gates. Agents never
// merge to main, open PRs, or close the campaign — the main loop runs `close`
// and `validate` after reading the returned verdicts.
//
// Inputs (`args`):
//   campaignId (required slug), planApproved (required true),
//   climbs[] (required; plan.json surfaces: {climb_id, surface_id, bucket,
//     requires?, conflicts?, invalidates?, resource?, targets?}),
//   baseRef (required: immutable 40/64-hex commit SHA the campaign starts from),
//   maxParallelWorkers (required: plan.json max_parallel_workers),
//   remainingBudgets (required: {agent_budget_ceiling_usd, external_api_usd,
//     compute_minutes, max_iterations} remaining per `status`; optional
//     no_progress_iterations (alias noProgressIterations): the campaign-wide
//     no-progress allowance left — caps wave width and stops dispatch at 0),
//   noProgressLimit (optional: plan.json no_progress_iterations; the allowance
//     a keep resets to; defaults to the remaining allowance),
//   diskReserveGib (required: positive GiB per worktree lease),
//   store (optional --store DIR), externalStore (optional boolean; default:
//     a store outside docs/hill-climb is external — records persist straight
//     into it through the CLI and never go through git), holdoutDigest
//     (optional sha256), holdoutClimbId (optional; defaults to the first
//     integrated climb), integrationBranch (optional),
//   maxParallel (optional, default min(2, maxParallelWorkers); never above it).
//   A stage whose eligible climbs would run > 2 at once also needs
//   parallelJustification, runId, loopSafety.budget_ceiling_usd and a
//   pilotReceipt {completed, recipe, run_id, stage, target_ids, success_ids,
//   scope_fingerprint}; scope_fingerprint is the canonical (sorted-key) JSON
//   logged as `workflow_pilot_scope` for that stage: campaign, stage, base_ref,
//   campaign_base_ref (the SHA the stage actually starts on — post-HC-0 for
//   Climb), max_parallel, and the stage's sorted climb/surface/target
//   descriptors.

export const meta = {
  name: 'hillclimb-wave',
  description: 'Run an approved hill-climb campaign: HC-0 landed first, then dependency-ordered metric-gated climbs in disk-admitted, budget-sliced worktree waves, then Review, Evidence consolidation, Integrate with re-measure, and a single-touch blind holdout.',
  phases: [
    { title: 'HC-0', detail: 'prerequisite climbs, reviewed and landed onto the campaign-local base' },
    { title: 'Climb', detail: 'single-variable climbs in dependency-ordered waves on the landed base' },
    { title: 'Review', detail: 'read-only fresh-context review of every kept climb' },
    { title: 'Evidence', detail: 'consolidate append-only records from every dispatched climb' },
    { title: 'Integrate', detail: 'merge reviewed survivors and re-measure baseline vs integrated candidate' },
    { title: 'Holdout', detail: 'reserve the holdout digest and evaluate it exactly once at the integration head' },
  ],
  // One finite pass over an approved plan: no adaptive rounds at this level, so
  // no_progress_iterations is null. Per-climb iteration and spend ceilings live
  // in plan.json and are enforced by `trellis hill-climb record`/`validate`.
  // max_iterations and budget_ceiling_usd inherit the resolved baseline.
  safety: {
    no_progress_iterations: null,
    progress_signal: 'commit/PR',
  },
}

const RECIPE_NAME = 'hillclimb-wave'
const SAFETY_MAX_ITERATIONS = undefined
const SAFETY_BUDGET_CEILING_USD = undefined

const CLIMB_BUCKETS = ['prerequisite', 'ablation', 'candidate']
const PARKED_BUCKETS = ['deferred', 'saturated']
const BUDGET_KEYS = ['agent_budget_ceiling_usd', 'external_api_usd', 'compute_minutes', 'max_iterations']
const SPENT_KEYS = { agent_budget_ceiling_usd: 'agent_usd', external_api_usd: 'external_api_usd', compute_minutes: 'compute_minutes', max_iterations: 'iterations' }
// Lock-mediated resources: measurement already serializes on the --exclusive lock.
const SHARED_RESOURCES = ['', 'none', 'cpu-exclusive']
const SHA_RE = /^(?:[0-9a-f]{40}|[0-9a-f]{64})$/
const DIGEST_RE = /^[0-9a-f]{64}$/
const SLUG_RE = /^[A-Za-z0-9][A-Za-z0-9._-]*$/
const CLIMB_ID_RE = /^HC-(?:0|[1-9][0-9]*)$/
const EPSILON = 1e-9

function isCodexUnavailable(value) {
  if (value === 'CODEX_UNAVAILABLE') return true
  if (value == null || typeof value !== 'object') return false
  return value.code === 'CODEX_UNAVAILABLE'
    || value.status === 'CODEX_UNAVAILABLE'
    || value.error === 'CODEX_UNAVAILABLE'
    || value.error?.code === 'CODEX_UNAVAILABLE'
    || value.error?.status === 'CODEX_UNAVAILABLE'
}

async function settle(id, run) {
  try {
    const value = await run()
    if (isCodexUnavailable(value)) return { id, ok: false, value: null, error: 'CODEX_UNAVAILABLE' }
    if (value == null) return { id, ok: false, value: null, error: 'null result' }
    return { id, ok: true, value, error: null }
  } catch (error) {
    return {
      id,
      ok: false,
      value: null,
      error: typeof error?.message === 'string' ? error.message : String(error),
    }
  }
}

function requireStage(stage, expectedIds, receipts, minSuccess = expectedIds.length) {
  const expected = expectedIds.map(String)
  const rows = Array.isArray(receipts) ? receipts : []
  const byId = new Map()
  let malformedCount = 0
  for (const receipt of rows) {
    if (!receipt || typeof receipt.id !== 'string' || byId.has(receipt.id)) {
      malformedCount += 1
      continue
    }
    byId.set(receipt.id, receipt)
  }
  const unexpectedIds = [...byId.keys()].filter((id) => !expected.includes(id))
  const missingIds = expected.filter((id) => !byId.has(id))
  const successIds = expected.filter((id) => byId.get(id)?.ok === true && byId.get(id)?.value != null)
  const failureIds = expected.filter((id) => !successIds.includes(id))
  const identityOk = rows.length === expected.length && malformedCount === 0 && unexpectedIds.length === 0 && missingIds.length === 0
  const ok = identityOk && successIds.length >= minSuccess
  log(JSON.stringify({
    event: 'workflow_stage_gate',
    stage,
    expected_ids: expected,
    success_ids: successIds,
    failure_ids: failureIds,
    unexpected_ids: unexpectedIds,
    missing_ids: missingIds,
    expected_count: expected.length,
    receipt_count: rows.length,
    success_count: successIds.length,
    failure_count: failureIds.length,
    malformed_count: malformedCount,
    min_success: minSuccess,
    errors: failureIds.map((id) => ({ id, error: byId.get(id)?.error ?? 'missing receipt' })),
    ok,
  }))
  if (!ok) {
    const detail = failureIds.map((id) => id + ': ' + (byId.get(id)?.error ?? 'missing receipt')).join('; ')
    throw new Error('workflow stage "' + stage + '" failed: ' + successIds.length + '/' + expected.length + ' successful; required ' + minSuccess + (detail ? ' (' + detail + ')' : ''))
  }
  return expected.map((id) => byId.get(id))
}

function assertUniqueExpectedIds(stage, ids) {
  const expected = ids.map(String)
  const seen = new Set()
  for (const id of expected) {
    if (seen.has(id)) throw new Error('hillclimb-wave: duplicate expected id "' + id + '" before ' + stage + ' dispatch')
    seen.add(id)
  }
  return expected
}

// --- small pure helpers -------------------------------------------------------

function canonical(value) {
  if (Array.isArray(value)) return '[' + value.map(canonical).join(',') + ']'
  if (value !== null && typeof value === 'object') {
    return '{' + Object.keys(value).sort().map((key) => JSON.stringify(key) + ':' + canonical(value[key])).join(',') + '}'
  }
  return JSON.stringify(value === undefined ? null : value)
}

function shq(value) {
  const text = String(value)
  if (/^[A-Za-z0-9._\/:=@%+,-]+$/.test(text)) return text
  return "'" + text.replace(/'/g, "'\\''") + "'"
}

function strings(value) {
  return Array.isArray(value) ? value.map(String) : []
}

function sameSet(left, right) {
  const a = [...new Set(strings(left))].sort()
  const b = [...new Set(strings(right))].sort()
  return Array.isArray(left) && left.length === a.length && a.length === b.length && a.every((id, index) => id === b[index])
}

function isSha(value) {
  return typeof value === 'string' && SHA_RE.test(value)
}

function isFiniteNumber(value) {
  return typeof value === 'number' && Number.isFinite(value)
}

function nonEmpty(value) {
  return typeof value === 'string' && value.trim() !== ''
}

function storeRoot() {
  return nonEmpty(args.store) ? args.store.replace(/\/+$/, '') : 'docs/hill-climb'
}

function storeFlag() {
  return nonEmpty(args.store) ? ' --store ' + shq(args.store) : ''
}

function cliFlags() {
  return '--campaign ' + shq(args.campaignId) + storeFlag()
}

function evidencePathFor(climbId) {
  return storeRoot() + '/campaigns/' + args.campaignId + '/' + climbId
}

function leaseIdFor(label) {
  return args.campaignId + '.' + label.replace(/[^A-Za-z0-9._-]/g, '-')
}

function campaignBaseBranch() {
  return 'hill-climb/' + args.campaignId + '/base'
}

function evidenceBranch() {
  return 'hill-climb/' + args.campaignId + '/evidence'
}

function integrationBranchName() {
  return nonEmpty(args.integrationBranch) ? args.integrationBranch : 'hill-climb/' + args.campaignId + '/integration'
}

function holdoutEvidenceBranch() {
  return 'hill-climb/' + args.campaignId + '/holdout'
}

function campaignRecordsPath() {
  return storeRoot() + '/campaigns/' + args.campaignId
}

// An external (private / partner) store lives outside the repo's git history:
// records persist straight into it through the CLI, never via commits.
function isExternalStore() {
  if (!nonEmpty(args.store)) return false
  if (typeof args.externalStore === 'boolean') return args.externalStore
  const root = storeRoot().replace(/^(?:\.\/)+/, '')
  if (root.startsWith('/') || root.startsWith('~') || root.split('/').includes('..')) return true
  return !(root === 'docs/hill-climb' || root.startsWith('docs/hill-climb/'))
}

// --- input validation ---------------------------------------------------------

if (args.planApproved !== true) {
  throw new Error('hillclimb-wave: args.planApproved must be true — the owner approves the audit and `trellis hill-climb init` runs before any climb')
}
if (typeof args.campaignId !== 'string' || !SLUG_RE.test(args.campaignId)) {
  throw new Error('hillclimb-wave: args.campaignId is required and must be a slug')
}
if (!Array.isArray(args.climbs) || args.climbs.length === 0) {
  throw new Error('hillclimb-wave: args.climbs must be a non-empty array of plan surfaces')
}
if (!isSha(args.baseRef)) {
  throw new Error('hillclimb-wave: args.baseRef must be an immutable 40/64-hex commit SHA (resolve it with git rev-parse first)')
}
if (!Number.isInteger(args.maxParallelWorkers) || args.maxParallelWorkers < 1) {
  throw new Error('hillclimb-wave: args.maxParallelWorkers must be plan.json max_parallel_workers (a positive integer)')
}
if (!isFiniteNumber(args.diskReserveGib) || args.diskReserveGib <= 0) {
  throw new Error('hillclimb-wave: args.diskReserveGib must be a positive number; every worktree needs an admit-disk lease')
}
if (args.remainingBudgets == null || typeof args.remainingBudgets !== 'object') {
  throw new Error('hillclimb-wave: args.remainingBudgets is required (remaining budgets from trellis hill-climb status)')
}
for (const key of BUDGET_KEYS) {
  const value = args.remainingBudgets[key]
  if (!isFiniteNumber(value) || value < 0 || (key === 'max_iterations' && !Number.isInteger(value))) {
    throw new Error('hillclimb-wave: args.remainingBudgets.' + key + ' must be a non-negative ' + (key === 'max_iterations' ? 'integer' : 'number'))
  }
}
const noProgressRaw = args.remainingBudgets.no_progress_iterations ?? args.remainingBudgets.noProgressIterations
if (noProgressRaw != null && !(Number.isInteger(noProgressRaw) && noProgressRaw >= 0)) {
  throw new Error('hillclimb-wave: args.remainingBudgets.no_progress_iterations must be a non-negative integer')
}
if (args.noProgressLimit !== undefined && !(Number.isInteger(args.noProgressLimit) && args.noProgressLimit >= 1)) {
  throw new Error('hillclimb-wave: args.noProgressLimit must be plan.json no_progress_iterations (a positive integer)')
}
if (args.externalStore !== undefined && typeof args.externalStore !== 'boolean') {
  throw new Error('hillclimb-wave: args.externalStore must be a boolean')
}
if (args.externalStore === true && !nonEmpty(args.store)) {
  throw new Error('hillclimb-wave: args.externalStore needs args.store (the external --store DIR)')
}
if (args.holdoutDigest !== undefined && args.holdoutDigest !== null && args.holdoutDigest !== '' && !(typeof args.holdoutDigest === 'string' && DIGEST_RE.test(args.holdoutDigest))) {
  throw new Error('hillclimb-wave: args.holdoutDigest must be a lowercase 64-hex sha256')
}
for (const climb of args.climbs) {
  if (typeof climb?.climb_id !== 'string' || !CLIMB_ID_RE.test(climb.climb_id) || typeof climb?.surface_id !== 'string' || !SLUG_RE.test(climb.surface_id)) {
    throw new Error('hillclimb-wave: every climb needs an HC-N climb_id and a slug surface_id')
  }
  if (!CLIMB_BUCKETS.includes(climb.bucket) && !PARKED_BUCKETS.includes(climb.bucket)) throw new Error('hillclimb-wave: unknown bucket "' + climb.bucket + '" for ' + climb.climb_id)
  for (const key of ['requires', 'conflicts', 'invalidates']) {
    if (climb[key] !== undefined && !(Array.isArray(climb[key]) && climb[key].every((entry) => typeof entry === 'string'))) {
      throw new Error('hillclimb-wave: ' + climb.climb_id + '.' + key + ' must be an array of strings')
    }
  }
}
assertUniqueExpectedIds('plan', args.climbs.map((climb) => climb.climb_id))

const planOrder = new Map(args.climbs.map((climb, index) => [climb.climb_id, index]))
const byId = new Map(args.climbs.map((climb) => [climb.climb_id, climb]))
const prerequisites = args.climbs.filter((climb) => climb.bucket === 'prerequisite')
const climbs = args.climbs.filter((climb) => climb.bucket === 'ablation' || climb.bucket === 'candidate')
const parked = args.climbs.filter((climb) => PARKED_BUCKETS.includes(climb.bucket)).map((climb) => ({ climb_id: climb.climb_id, bucket: climb.bucket }))
const prerequisiteIds = prerequisites.map((climb) => climb.climb_id)

// Explicit `requires` plus the implicit rule: every non-prerequisite climb
// requires every prerequisite (HC-0 changes how measurement works).
function requirementsOf(climb) {
  const explicit = strings(climb.requires)
  const implicit = climb.bucket === 'prerequisite' ? [] : prerequisiteIds
  return [...new Set([...implicit, ...explicit])]
}

for (const climb of args.climbs) {
  if (PARKED_BUCKETS.includes(climb.bucket)) continue
  for (const req of strings(climb.requires)) {
    if (!byId.has(req)) throw new Error('hillclimb-wave: ' + climb.climb_id + ' requires unknown climb ' + req)
    if (req === climb.climb_id) throw new Error('hillclimb-wave: ' + climb.climb_id + ' requires itself')
    if (climb.bucket === 'prerequisite' && byId.get(req).bucket !== 'prerequisite' && !PARKED_BUCKETS.includes(byId.get(req).bucket)) {
      throw new Error('hillclimb-wave: prerequisite ' + climb.climb_id + ' cannot require non-prerequisite ' + req)
    }
  }
}
{
  const state = new Map()
  const visit = (id, trail) => {
    if (state.get(id) === 'done') return
    if (state.get(id) === 'active') throw new Error('hillclimb-wave: requires cycle ' + [...trail, id].join(' -> '))
    state.set(id, 'active')
    const climb = byId.get(id)
    for (const req of strings(climb.requires)) if (byId.has(req)) visit(req, [...trail, id])
    state.set(id, 'done')
  }
  for (const climb of args.climbs) visit(climb.climb_id, [])
}

// --- campaign state -----------------------------------------------------------

const EXTERNAL_STORE = isExternalStore()
// A relative external store would resolve against each worktree's own cwd, so
// every worker would write to a different directory: require an absolute path.
if (EXTERNAL_STORE && !args.store.startsWith('/')) {
  throw new Error('hillclimb-wave: external args.store must be an absolute path (starting with /); got ' + JSON.stringify(args.store))
}
const status = new Map() // climb_id -> pending | dispatched | approved | landed | failed | stale | blocked | unscheduled
for (const climb of [...prerequisites, ...climbs]) status.set(climb.climb_id, 'pending')
for (const climb of args.climbs) if (PARKED_BUCKETS.includes(climb.bucket)) status.set(climb.climb_id, 'parked')
const reasons = new Map()
const remaining = Object.fromEntries(BUDGET_KEYS.map((key) => [key, args.remainingBudgets[key]]))
// Campaign-wide no-progress allowance, shared by every concurrent worker.
let remainingNoProgress = noProgressRaw != null ? noProgressRaw : (args.noProgressLimit ?? null)
const planNoProgressLimit = args.noProgressLimit ?? remainingNoProgress
let currentBase = args.baseRef
let measurementBase = args.baseRef
const dispatched = [] // { climb, verdict, slice, base, seq }
const reviewsById = new Map()
const landings = []
const waves = []
const staleInvalidated = []
const leases = { admitted: [], released: [] }
let landingCount = 0
let waveSeq = 0
let currentPhase = 'HC-0'

function enterPhase(title) {
  currentPhase = title
  phase(title)
}

function stageScope(stage, members, requested, stageBase) {
  return {
    campaign: args.campaignId,
    stage,
    base_ref: args.baseRef,
    campaign_base_ref: stageBase,
    max_parallel: requested,
    climbs: [...members].sort((a, b) => (a.climb_id < b.climb_id ? -1 : a.climb_id > b.climb_id ? 1 : 0)).map((climb) => ({
      climb_id: climb.climb_id,
      surface_id: climb.surface_id,
      bucket: climb.bucket,
      requires: strings(climb.requires).sort(),
      conflicts: strings(climb.conflicts).sort(),
      invalidates: strings(climb.invalidates).sort(),
      resource: typeof climb.resource === 'string' ? climb.resource : '',
      targets: climb.targets ?? null,
    })),
  }
}

// A pilot fingerprint that matches `scope` in everything but the stage base,
// which is not known yet (Climb after HC-0 lands); rechecked exactly later.
function sameScopeExceptBase(fingerprint, scope) {
  try {
    const parsed = JSON.parse(fingerprint)
    if (parsed === null || typeof parsed !== 'object' || Array.isArray(parsed) || !isSha(parsed.campaign_base_ref)) return false
    return canonical({ ...parsed, campaign_base_ref: null }) === canonical({ ...scope, campaign_base_ref: null })
  } catch {
    return false
  }
}

// stageBase: the SHA the stage actually starts on, or null when it is not yet
// known (preflight before HC-0 lands); the exact check then runs at stage start.
function resolveParallelism(stage, members, stageBase) {
  const planCap = args.maxParallelWorkers
  const requested = args.maxParallel === undefined ? Math.min(2, planCap) : args.maxParallel
  if (!Number.isInteger(requested) || requested < 1) throw new Error('hillclimb-wave: args.maxParallel must be a positive integer')
  if (requested > planCap) throw new Error('hillclimb-wave: args.maxParallel ' + requested + ' exceeds plan max_parallel_workers ' + planCap)
  const scope = stageScope(stage, members, requested, stageBase)
  const scopeFingerprint = canonical(scope)
  if (stageBase !== null) log(JSON.stringify({ event: 'workflow_pilot_scope', stage, scope_fingerprint: scopeFingerprint }))
  const effective = Math.min(requested, members.length)
  if (effective <= 2) return Math.max(1, effective)
  const pilot = args.pilotReceipt
  const expectedPilotIds = members.slice(0, 2).map((climb) => climb.climb_id)
  const targetIds = strings(pilot?.target_ids)
  const successIds = strings(pilot?.success_ids)
  const exactTargets = targetIds.length === 2 && targetIds.every((id, index) => id === expectedPilotIds[index])
  const exactSuccess = successIds.length === 2 && successIds.every((id, index) => id === expectedPilotIds[index])
  const runId = typeof args.runId === 'string' ? args.runId.trim() : ''
  const runBound = runId !== '' && pilot?.recipe === RECIPE_NAME && pilot?.run_id === runId
  const scopeBound = pilot?.stage === stage && (stageBase !== null
    ? pilot?.scope_fingerprint === scopeFingerprint
    : sameScopeExceptBase(pilot?.scope_fingerprint, scope))
  const pilotComplete = pilot?.completed === true && exactTargets && exactSuccess && runBound && scopeBound
  const budgetCeiling = SAFETY_BUDGET_CEILING_USD ?? args.loopSafety?.budget_ceiling_usd
  if (typeof args.parallelJustification !== 'string' || args.parallelJustification.trim() === '') throw new Error('hillclimb-wave: ' + stage + ' runs > 2 workers and requires non-empty args.parallelJustification')
  if (!pilotComplete) throw new Error('hillclimb-wave: ' + stage + ' runs > 2 workers and requires a current-run args.pilotReceipt bound to recipe, runId, stage, exact first two target IDs, successes, and the full approved scope fingerprint (including the stage base ' + (stageBase ?? 'once landed') + ')')
  if (typeof budgetCeiling !== 'number' || !Number.isFinite(budgetCeiling) || budgetCeiling <= 0) throw new Error('hillclimb-wave: ' + stage + ' runs > 2 workers and requires a positive existing safety budget')
  return requested
}

// --- disk admission -----------------------------------------------------------

const ADMISSION_VERDICT = {
  type: 'object',
  additionalProperties: false,
  required: ['lease_ids', 'admitted', 'notes'],
  properties: {
    lease_ids: { type: 'array', items: { type: 'string' }, description: 'every lease ID admitted, exactly as requested' },
    admitted: { type: 'boolean', description: 'true only if every admit-disk --reserve-gib call exited 0' },
    notes: { type: 'string' },
  },
}

const RELEASE_VERDICT = {
  type: 'object',
  additionalProperties: false,
  required: ['released_lease_ids', 'leases_released', 'worktrees_removed', 'notes'],
  properties: {
    released_lease_ids: { type: 'array', items: { type: 'string' } },
    leases_released: { type: 'boolean', description: 'true only if every admit-disk --release call exited 0' },
    worktrees_removed: { type: 'boolean', description: 'true only if every listed worktree is gone' },
    notes: { type: 'string' },
  },
}

// Admit every lease before the worktree agents spawn, release them after the
// agents return or fail. A refused or mismatched admission dispatches nothing.
async function withDiskLeases(key, labels, run) {
  const leaseIds = labels.map(leaseIdFor)
  const admission = await settle('admit:' + key, async () => {
    // routing: inherit — disk admission runner; executes admit-disk only, no worktree
    const value = await agent([
      'Disk admission for hill-climb campaign "' + args.campaignId + '" before spawning worktrees. Do not edit anything.',
      'Run, in order, stopping at the first non-zero exit:',
      ...leaseIds.map((id) => '  trellis hill-climb admit-disk --reserve-gib ' + args.diskReserveGib + ' --lease-id ' + shq(id)),
      'If any call refuses (exit 3) release the leases already taken with `trellis hill-climb admit-disk --release --lease-id <id>` and report admitted=false.',
      'Return the ADMISSION_VERDICT with lease_ids exactly as admitted.',
    ].join('\n'), { label: 'admit:' + key, phase: currentPhase, schema: ADMISSION_VERDICT })
    if (value != null && value.admitted !== true) throw new Error('disk admission refused for ' + key)
    if (value != null && !sameSet(value.lease_ids, leaseIds)) throw new Error('disk admission lease mismatch for ' + key)
    return value
  })
  requireStage('admit:' + key, ['admit:' + key], [admission])
  leases.admitted.push(...leaseIds)
  let outcome
  let failure = null
  try {
    outcome = await run(leaseIds)
  } catch (error) {
    failure = error
  }
  const release = await settle('release:' + key, async () => {
    // routing: inherit — lease release + worktree teardown runner; no edits
    const value = await agent([
      'Teardown for hill-climb campaign "' + args.campaignId + '": remove the finished worktrees for ' + labels.join(', ') + ' (branches stay), then release each disk lease:',
      ...leaseIds.map((id) => '  trellis hill-climb admit-disk --release --lease-id ' + shq(id)),
      'Return the RELEASE_VERDICT.',
    ].join('\n'), { label: 'release:' + key, phase: currentPhase, schema: RELEASE_VERDICT })
    if (value != null && !sameSet(value.released_lease_ids, leaseIds)) throw new Error('lease release mismatch for ' + key)
    if (value != null && value.leases_released !== true) throw new Error('disk leases not released for ' + key)
    if (value != null && value.worktrees_removed !== true) throw new Error('worktrees not removed for ' + key + '; teardown incomplete')
    return value
  })
  if (release.ok) leases.released.push(...leaseIds)
  if (failure) {
    if (!release.ok) log(JSON.stringify({ event: 'workflow_lease_leak', key, lease_ids: leaseIds, error: release.error }))
    throw failure
  }
  requireStage('release:' + key, ['release:' + key], [release])
  return outcome
}

// --- receipts -----------------------------------------------------------------

const CLIMB_VERDICT = {
  type: 'object',
  additionalProperties: false,
  required: ['climb_id', 'surface_id', 'base_sha', 'verdict', 'branch', 'head_sha', 'evidence_path', 'evidence_persisted', 'open_iterations', 'spent', 'notes'],
  properties: {
    climb_id: { type: 'string', description: 'echo of the dispatched climb_id' },
    surface_id: { type: 'string', description: 'echo of the dispatched surface_id' },
    base_sha: { type: 'string', description: 'echo of the base SHA the worktree started from' },
    verdict: { type: 'string', enum: ['kept', 'no_gain', 'ceiling', 'dead_end', 'blocked'], description: 'kept = at least one keep beyond max(minimum_effect, mde) with guardrails passed' },
    branch: { type: 'string', description: 'climb branch holding the campaign records (and kept commits); never empty' },
    head_sha: { type: 'string', description: 'full commit SHA of the climb branch head' },
    evidence_path: { type: 'string', description: 'campaign record directory for this climb' },
    evidence_persisted: { type: 'boolean', description: 'true once every record is durable: committed on the climb branch (in-repo store) or written by the CLI into the external store' },
    baseline: { type: ['number', 'null'] },
    incumbent: { type: ['number', 'null'] },
    open_iterations: { type: 'integer', minimum: 0, description: 'iteration_started events without a result; must be 0' },
    trailing_non_keep_iterations: { type: 'integer', minimum: 0, description: 'non-keep iterations after the last keep (event order); required when verdict=kept, defaults to every iteration otherwise' },
    spent: {
      type: 'object',
      additionalProperties: false,
      required: ['agent_usd', 'external_api_usd', 'compute_minutes', 'iterations'],
      properties: {
        agent_usd: { type: 'number', minimum: 0 },
        external_api_usd: { type: 'number', minimum: 0 },
        compute_minutes: { type: 'number', minimum: 0 },
        iterations: { type: 'integer', minimum: 0 },
      },
    },
    notes: { type: 'string' },
  },
}

const REVIEW_VERDICT = {
  type: 'object',
  additionalProperties: false,
  required: ['climb_id', 'reviewed_head_sha', 'approved', 'findings'],
  properties: {
    climb_id: { type: 'string' },
    reviewed_head_sha: { type: 'string', description: 'echo of the climb head SHA that was reviewed' },
    approved: { type: 'boolean', description: 'true only if the gain is real and the ruler did not move' },
    findings: { type: 'string' },
  },
}

const LANDING_VERDICT = {
  type: 'object',
  additionalProperties: false,
  required: ['base_branch', 'previous_base_sha', 'base_head_sha', 'landed_climb_ids', 'guardrails_passed', 'notes'],
  properties: {
    base_branch: { type: 'string' },
    previous_base_sha: { type: 'string' },
    base_head_sha: { type: 'string', description: 'full SHA of the new campaign-local base' },
    landed_climb_ids: { type: 'array', items: { type: 'string' } },
    guardrails_passed: { type: 'boolean' },
    notes: { type: 'string' },
  },
}

const EVIDENCE_VERDICT = {
  type: 'object',
  additionalProperties: false,
  required: ['evidence_branch', 'base_sha', 'evidence_head_sha', 'consolidated_climb_ids', 'validated', 'notes'],
  properties: {
    evidence_branch: { type: 'string' },
    base_sha: { type: 'string' },
    evidence_head_sha: { type: 'string' },
    consolidated_climb_ids: { type: 'array', items: { type: 'string' } },
    validated: { type: 'boolean', description: 'true once trellis hill-climb validate passed on the consolidated head' },
    notes: { type: 'string' },
  },
}

const INTEGRATION_VERDICT = {
  type: 'object',
  additionalProperties: false,
  required: ['integration_branch', 'integration_head_sha', 'integrated_climb_ids', 'baseline_sha', 'remeasured', 'baseline_remeasured', 'candidate_remeasured', 'delta_integrated', 'recorded', 'evidence_committed', 'evidence_head_sha', 'evidence_persisted', 'guardrails_passed', 'notes'],
  properties: {
    integration_branch: { type: 'string' },
    integration_head_sha: { type: 'string' },
    integrated_climb_ids: { type: 'array', items: { type: 'string' } },
    baseline_sha: { type: 'string', description: 'echo of the post-HC-0 base that was re-measured' },
    remeasured: { type: 'boolean', description: 'true once baseline and candidate were both re-measured under measure --exclusive' },
    baseline_remeasured: { type: ['number', 'null'] },
    candidate_remeasured: { type: ['number', 'null'] },
    delta_integrated: { type: ['number', 'null'] },
    guardrails_passed: { type: 'boolean' },
    recorded: { type: 'boolean', description: 'true once an integration event was appended by record for every integrated climb' },
    evidence_committed: { type: 'boolean', description: 'in-repo store: true once the integration events are committed on the integration branch' },
    evidence_head_sha: { type: 'string', description: 'in-repo store: the commit holding the integration events; must equal integration_head_sha. External store: empty' },
    evidence_persisted: { type: 'boolean', description: 'true once the integration events are durable (committed in-repo, or written into the external store)' },
    notes: { type: 'string' },
  },
}

const HOLDOUT_VERDICT = {
  type: 'object',
  additionalProperties: false,
  required: ['climb_id', 'holdout_sha256', 'reserved', 'reserved_at_head_sha', 'evaluated', 'evaluated_head_sha', 'value', 'delta_vs_baseline', 'guardrails_passed', 'recorded', 'invalidated', 'evidence_branch', 'evidence_head_sha', 'evidence_persisted', 'notes'],
  properties: {
    climb_id: { type: 'string' },
    holdout_sha256: { type: 'string' },
    reserved: { type: 'boolean', description: 'true only if holdout reserve exited 0' },
    reserved_at_head_sha: { type: 'string' },
    evaluated: { type: 'boolean', description: 'true once the holdout ran exactly once' },
    evaluated_head_sha: { type: 'string' },
    value: { type: ['number', 'null'] },
    delta_vs_baseline: { type: ['number', 'null'] },
    guardrails_passed: { type: 'boolean', description: 'must be true; null, missing or false fails the holdout' },
    recorded: { type: 'boolean', description: 'true once holdout_result was appended by record' },
    invalidated: { type: 'boolean' },
    evidence_branch: { type: 'string', description: 'in-repo store: durable branch holding the holdout_reserved + holdout_result commit. External store: empty' },
    evidence_head_sha: { type: 'string', description: 'in-repo store: full SHA of that commit. External store: empty' },
    evidence_persisted: { type: 'boolean', description: 'true once holdout_reserved and holdout_result are durable before teardown' },
    notes: { type: 'string' },
  },
}

// Event-level streak a climb leaves behind: non-keep iterations after its last
// keep. A non-keep climb is charged conservatively for every iteration it ran.
function trailingNonKeep(verdict) {
  const reported = verdict.trailing_non_keep_iterations
  if (verdict.verdict === 'kept') return reported
  return Math.max(1, verdict.spent.iterations, Number.isInteger(reported) ? reported : 0)
}

function checkClimbVerdict(climb, base, slice, verdict) {
  if (verdict == null) return
  const id = climb.climb_id
  if (verdict.climb_id !== id) throw new Error('climb verdict identity mismatch for ' + id)
  if (verdict.surface_id !== climb.surface_id) throw new Error('climb verdict surface mismatch for ' + id)
  if (verdict.base_sha !== base) throw new Error(id + ' ran on base ' + verdict.base_sha + ', expected ' + base)
  if (!['kept', 'no_gain', 'ceiling', 'dead_end', 'blocked'].includes(verdict.verdict)) throw new Error(id + ' returned unknown verdict ' + verdict.verdict)
  if (!nonEmpty(verdict.branch)) throw new Error(id + ' returned an empty branch; evidence must be committed on a climb branch')
  if (!isSha(verdict.head_sha)) throw new Error(id + ' returned a non-SHA head_sha')
  if (verdict.evidence_path !== evidencePathFor(id)) throw new Error(id + ' evidence_path ' + verdict.evidence_path + ' != ' + evidencePathFor(id))
  if (verdict.evidence_persisted !== true) throw new Error(id + ' did not durably persist its records' + (EXTERNAL_STORE ? ' to the external store' : ' on its climb branch'))
  if (verdict.open_iterations !== 0) throw new Error(id + ' left ' + verdict.open_iterations + ' open iteration(s)')
  const spent = verdict.spent
  if (spent == null || typeof spent !== 'object') throw new Error(id + ' did not report spent')
  for (const key of BUDGET_KEYS) {
    const value = spent[SPENT_KEYS[key]]
    if (!isFiniteNumber(value) || value < 0) throw new Error(id + ' reported invalid spent.' + SPENT_KEYS[key])
    if (value > slice[key] + EPSILON) throw new Error(id + ' overspent its ' + key + ' slice: ' + value + ' > ' + slice[key])
  }
  if (!Number.isInteger(spent.iterations)) throw new Error(id + ' reported non-integer spent.iterations')
  const reported = verdict.trailing_non_keep_iterations
  if (verdict.verdict === 'kept' && !(Number.isInteger(reported) && reported >= 0 && reported <= spent.iterations)) {
    throw new Error(id + ' kept but reported invalid trailing_non_keep_iterations ' + JSON.stringify(reported) + ' (integer 0..' + spent.iterations + ' required)')
  }
  if (verdict.verdict !== 'kept' && reported !== undefined && !(Number.isInteger(reported) && reported >= 0)) {
    throw new Error(id + ' reported invalid trailing_non_keep_iterations ' + JSON.stringify(reported))
  }
  const trailing = trailingNonKeep(verdict)
  if (slice.no_progress_iterations != null && trailing > slice.no_progress_iterations) {
    throw new Error(id + ' exceeded its no_progress_iterations allowance: ' + trailing + ' trailing non-keep iterations > ' + slice.no_progress_iterations)
  }
}

// --- prompts ------------------------------------------------------------------

function climbPrompt(climb, stage, base, slice, leaseId) {
  return [
    'You are a hill-climb wave worker for campaign "' + args.campaignId + '", climb ' + climb.climb_id + ' (surface ' + climb.surface_id + ', bucket ' + climb.bucket + ', stage ' + stage + ').',
    'Follow the hill-climb skill: SKILL.md, then references/experiment.md.',
    'You are in an isolated worktree. First run `git checkout --detach ' + base + '` and confirm `git rev-parse HEAD` is ' + base + ' (the immutable campaign base); then create your climb branch from it. Never push to main, never open a PR.',
    'Disk lease ' + leaseId + ' is already admitted for this worktree; do not release it.',
    'Budget slice (hard caps for THIS climb; stop before exceeding any): agent $' + slice.agent_budget_ceiling_usd + ', external API $' + slice.external_api_usd + ', compute ' + slice.compute_minutes + ' min, ' + slice.max_iterations + ' iteration(s).'
      + (slice.no_progress_iterations != null ? ' Campaign no-progress allowance: stop after ' + slice.no_progress_iterations + ' consecutive non-keep iteration(s); other workers share the campaign-wide no_progress_iterations limit.' : ''),
    '1. Read `trellis hill-climb status ' + cliFlags() + '` and `trellis hill-climb history --surface ' + shq(climb.surface_id) + storeFlag() + '`. Repeating an intervention that ended revert, dead_end or ceiling needs prior_attempt + changed_assumption.',
    '2. Freeze the protocol BEFORE any edit: `trellis hill-climb protocol ' + cliFlags() + ' --climb ' + climb.climb_id + ' --file <protocol.json>`.',
    '3. Record a baseline measured with `trellis hill-climb measure --exclusive --lane ' + climb.climb_id + ' -- <harness>`.',
    '4. Loop: record iteration_started, change ONE variable, measure under --exclusive, record iteration_result, revert unless keep. Stop on the plan\'s stop rules or your slice.',
    '5. Every event goes through `trellis hill-climb record ' + cliFlags() + ' --climb ' + climb.climb_id + '`. Never edit events.jsonl. Leave zero open iterations.',
    EXTERNAL_STORE
      ? 'The campaign records live in the external store ' + shq(args.store) + ', outside this repo: `record` writes them there directly and they never enter a branch or commit. Commit only kept code changes on your climb branch; set evidence_persisted=true once every record call exited 0.'
      : 'Commit the campaign records under ' + evidencePathFor(climb.climb_id) + ' (and any kept changes) on your climb branch, whatever the verdict; set evidence_persisted=true once they are committed.',
    'Return the CLIMB_VERDICT with base_sha=' + base + ', evidence_path=' + evidencePathFor(climb.climb_id) + ', the branch head SHA, spent, and trailing_non_keep_iterations (non-keep iterations after your last keep, in event order; required when kept); a no_gain, ceiling, dead_end or blocked verdict is a valid result.',
  ].join('\n')
}

function reviewPrompt(climb, verdict, base) {
  return [
    'Read-only review of hill-climb climb ' + climb.climb_id + ' (surface ' + climb.surface_id + ') at ' + verdict.head_sha + ' on branch ' + verdict.branch + ', campaign "' + args.campaignId + '".',
    'Do not edit anything. Read the diff ' + base + '..' + verdict.head_sha + ' and ' + verdict.evidence_path + '/events.jsonl.',
    'Approve only if: one variable per iteration; each keep improves by at least max(minimum_effect, mde); guardrails passed; the harness, dataset, guardrails and test inventory are unchanged; no event line was edited or deleted.',
    'Reject anything that wins by moving the ruler. Return the REVIEW_VERDICT with reviewed_head_sha=' + verdict.head_sha + '.',
  ].join('\n')
}

function landPrompt(entries, base) {
  return [
    'Land reviewed hill-climb climbs for campaign "' + args.campaignId + '" onto the campaign-local base before dependent climbs dispatch.',
    'In an isolated worktree: `git checkout -B ' + campaignBaseBranch() + ' ' + base + '`, then merge, in dependency order: ' + entries.map((entry) => entry.climb.climb_id + '=' + entry.verdict.head_sha).join(', ') + '.',
    'Run the frozen guardrails on the result. Never push to main, never open a PR.',
    'Return the LANDING_VERDICT with previous_base_sha=' + base + ' and the full SHA of the new base head.',
  ].join('\n')
}

function evidencePrompt(entries, base) {
  const listing = entries.map((entry) => '  ' + entry.climb.climb_id + ' ' + entry.verdict.head_sha + ' ' + entry.verdict.evidence_path)
  if (EXTERNAL_STORE) {
    return [
      'Verify append-only hill-climb evidence for campaign "' + args.campaignId + '" in the external store ' + shq(args.store) + ' — independent of whether any code is accepted. Edit nothing.',
      'External records are written there directly by the CLI; they never go through branches or commits. For EVERY climb below (kept, reverted, dead-end, ceiling, blocked and review-rejected alike) confirm its records — events.jsonl, protocol.json, protocols/ — exist under its evidence path:',
      ...listing,
      'Run `trellis hill-climb validate ' + cliFlags() + ' --allow-open` and require exit 0.',
      'Return the EVIDENCE_VERDICT with base_sha=' + base + ', evidence_branch="" and evidence_head_sha="".',
    ].join('\n')
  }
  return [
    'Consolidate append-only hill-climb evidence for campaign "' + args.campaignId + '" — independent of whether any code is accepted.',
    'In an isolated worktree: `git checkout -B ' + evidenceBranch() + ' ' + base + '`. For EVERY climb below (kept, reverted, dead-end, ceiling, blocked and review-rejected alike) bring over only its campaign records — events.jsonl, protocol.json, protocols/ — from its branch head, never its code:',
    ...listing,
    'Records must arrive byte-identical (e.g. `git checkout <sha> -- <evidence_path>`); never edit, reorder or drop an event line. Commit, then run `trellis hill-climb validate ' + cliFlags() + ' --allow-open` and require exit 0.',
    'Return the EVIDENCE_VERDICT with base_sha=' + base + '.',
  ].join('\n')
}

function integratePrompt(approvedIds, landedIds, toMergeEntries, startSha) {
  const branch = integrationBranchName()
  return [
    'Integrate reviewed hill-climb climbs for campaign "' + args.campaignId + '" in an isolated worktree: `git checkout -B ' + shq(branch) + ' ' + startSha + '` (' + (EXTERNAL_STORE ? 'the landed base' : 'consolidated evidence on the landed base') + ').',
    'approvedClimbIds: ' + JSON.stringify(approvedIds) + ' — the exact integrated_climb_ids to return.',
    'alreadyLandedClimbIds: ' + JSON.stringify(landedIds) + ' — already on the base; never re-merge them.',
    'branchesToMerge: ' + JSON.stringify(toMergeEntries.map((entry) => entry.climb.climb_id)),
    toMergeEntries.length > 0
      ? 'Merge with `git merge --no-ff`, in dependency order, the code of: ' + toMergeEntries.map((entry) => entry.climb.climb_id + '=' + entry.verdict.head_sha).join(', ') + '.' + (EXTERNAL_STORE ? '' : ' Keep the evidence branch copies of campaign records.')
      : 'Nothing to merge: every approved climb is already landed.',
    'Never push to main, never open a PR.',
    'Re-measure baseline commit ' + measurementBase + ' and the integration head with the SAME frozen protocol under `trellis hill-climb measure --exclusive`.',
    'Record it on every approvedClimbIds climb: `trellis hill-climb record ' + cliFlags() + ' --climb <HC-N> --type integration --data <file>`. Report the integrated delta, not the sum of per-climb deltas.',
    EXTERNAL_STORE
      ? 'Durable handoff: the integration events go straight into the external store ' + shq(args.store) + ' through record; they are outside this repo and never part of any branch or commit. Return evidence_persisted=true once every record call exited 0, evidence_committed=false and evidence_head_sha="".'
      : 'Durable handoff BEFORE returning (this worktree is torn down when you return): commit the new integration events under ' + campaignRecordsPath() + '/ onto ' + shq(branch) + ' as its final commit; return evidence_committed=true, evidence_persisted=true and evidence_head_sha equal to integration_head_sha (the full SHA of that commit).',
    'Return the INTEGRATION_VERDICT with baseline_sha=' + measurementBase + ' and remeasured=true only if both sides were measured.',
  ].join('\n')
}

function holdoutPrompt(integration, climbId) {
  const head = integration.integration_head_sha
  return [
    'Single-touch blind holdout for campaign "' + args.campaignId + '", climb ' + climbId + ', at integration head ' + head + '.',
    'In an isolated worktree: `git checkout --detach ' + head + '` and confirm `git rev-parse HEAD` matches before anything else; otherwise stop with reserved=false, evaluated=false.',
    'Reserve first: `trellis hill-climb holdout reserve ' + cliFlags() + ' --climb ' + climbId + ' --digest ' + args.holdoutDigest + ' --assurance reserved`. Exit 4 means the digest is retired: stop, report reserved=false, evaluated=false, and never fall back to `declared`.',
    'Then run the holdout EXACTLY ONCE with the frozen protocol and record holdout_result with evaluated_head_sha=' + head + '. Do not re-run for a better number. value and delta_vs_baseline must be the recorded finite numbers; guardrails_passed must be true (the frozen guardrails passed on this run).',
    'Make no behavior-affecting edit after the run; if one is unavoidable, record invalidated=true.',
    EXTERNAL_STORE
      ? 'Durable handoff: holdout_reserved and holdout_result go straight into the external store ' + shq(args.store) + ' through the CLI; they never enter a branch or commit. Return evidence_persisted=true once both are persisted, evidence_branch="" and evidence_head_sha="".'
      : 'Durable handoff BEFORE returning — this worktree is torn down when you return and the digest can never be touched again: once reserve exited 0 (even if the run then failed), `git checkout -B ' + holdoutEvidenceBranch() + '` at ' + head + ', commit ONLY the holdout_reserved and holdout_result records under ' + campaignRecordsPath() + '/ (a records-only commit, not a behavior-affecting edit), and return evidence_branch=' + holdoutEvidenceBranch() + ', evidence_head_sha=<full SHA of that commit>, evidence_persisted=true.',
    'Return the HOLDOUT_VERDICT.',
  ].join('\n')
}

// --- scheduling ---------------------------------------------------------------

function isTerminal(id) {
  return ['failed', 'stale', 'blocked', 'unscheduled', 'parked'].includes(status.get(id))
}

function failedRequirement(climb) {
  for (const req of requirementsOf(climb)) {
    const state = status.get(req)
    if (state === 'parked') return req + ' is parked (' + byId.get(req).bucket + ')'
    if (isTerminal(req)) return req + ' ' + state + (reasons.has(req) ? ' (' + reasons.get(req) + ')' : '')
  }
  return null
}

function propagateBlocks() {
  let changed = true
  while (changed) {
    changed = false
    for (const climb of [...prerequisites, ...climbs]) {
      if (status.get(climb.climb_id) !== 'pending') continue
      const why = failedRequirement(climb)
      if (why) {
        status.set(climb.climb_id, 'blocked')
        reasons.set(climb.climb_id, 'requires ' + why)
        changed = true
      }
    }
  }
}

function invalidatesClimb(source, target) {
  const keys = strings(source.invalidates)
  return keys.includes(target.surface_id) || keys.includes(target.climb_id)
}

const activeClimbs = [...prerequisites, ...climbs]

// Is `to` reachable from `from` along `next` edges (excluding the zero-length path)?
function reaches(from, to, next) {
  const seen = new Set()
  const queue = next(from)
  while (queue.length > 0) {
    const item = queue.shift()
    if (item === to) return true
    if (seen.has(item)) continue
    seen.add(item)
    queue.push(...next(item))
  }
  return false
}

const invalidationEdges = (climb) => activeClimbs.filter((other) => other !== climb && invalidatesClimb(climb, other))
const requirementEdges = (climb) => requirementsOf(climb).filter((id) => byId.has(id)).map((id) => byId.get(id))

// Must `climb` wait for the unresolved invalidator `other`? Invalidators go
// first whatever the plan order, so `climb` is measured on the post-invalidation
// base — unless `other` (transitively) requires `climb`, or the invalidation
// graph cycles back, where plan order decides and the runtime stale check
// below catches an invalidated measurement.
function mustWaitFor(climb, other) {
  if (!invalidatesClimb(other, climb)) return false
  if (reaches(other, climb, requirementEdges)) return false
  if (reaches(climb, other, invalidationEdges)) return planOrder.get(other.climb_id) < planOrder.get(climb.climb_id)
  return true
}

// A climb is ready when every requirement is landed and no still-unresolved
// climb it must wait for would invalidate its baseline.
function isReady(climb) {
  if (!requirementsOf(climb).every((req) => status.get(req) === 'landed')) return false
  for (const other of activeClimbs) {
    if (other === climb) continue
    const state = status.get(other.climb_id)
    if ((state === 'pending' || state === 'approved') && mustWaitFor(climb, other)) return false
  }
  return true
}

// A later approved climb that invalidates an earlier kept climb's surface makes
// that earlier measurement stale: it is never co-integrated silently. An
// unlanded one is excluded from integration and must be re-measured on the
// post-invalidation base; a landed one fails the run closed.
function markStaleMeasurements(newlyApproved) {
  const staleLanded = []
  for (const later of newlyApproved) {
    for (const earlier of dispatched) {
      if (earlier.seq >= later.seq || earlier === later) continue
      const state = status.get(earlier.climb.climb_id)
      if (state !== 'approved' && state !== 'landed') continue
      if (!invalidatesClimb(later.climb, earlier.climb)) continue
      const id = earlier.climb.climb_id
      staleInvalidated.push({
        climb_id: id,
        stale_invalidated: true,
        invalidated_by: later.climb.climb_id,
        measured_on_base_sha: earlier.base,
        was_landed: state === 'landed',
        action: 're-measure ' + id + ' on the post-invalidation base (with ' + later.climb.climb_id + ' landed) before integrating it',
      })
      status.set(id, 'stale')
      reasons.set(id, 'measurement invalidated by kept ' + later.climb.climb_id + '; re-measure on the post-invalidation base')
      if (state === 'landed') staleLanded.push(id + ' (invalidated by ' + later.climb.climb_id + ')')
    }
  }
  if (staleLanded.length > 0) {
    throw new Error('hillclimb-wave: stale measurement: landed ' + staleLanded.join(', ') + ' was measured before a later kept climb invalidated it; re-measure on the post-invalidation base before integrating')
  }
}

function clashes(a, b) {
  const shared = strings(a.conflicts).filter((key) => strings(b.conflicts).includes(key))
  if (shared.length > 0) return 'conflicts on "' + shared[0] + '"'
  const ra = typeof a.resource === 'string' ? a.resource : ''
  const rb = typeof b.resource === 'string' ? b.resource : ''
  if (ra === rb && !SHARED_RESOURCES.includes(ra)) return 'resource "' + ra + '"'
  if (invalidatesClimb(a, b) || invalidatesClimb(b, a)) return 'invalidates'
  return null
}

function pickWave(ready, cap) {
  const wave = []
  for (const climb of ready) {
    if (wave.length >= cap) break
    if (wave.some((member) => clashes(member, climb))) continue
    wave.push(climb)
  }
  return wave
}

function budgetSlices(pendingCount) {
  const slice = {}
  for (const key of BUDGET_KEYS) {
    const share = remaining[key] / pendingCount
    slice[key] = key === 'max_iterations' ? Math.floor(share) : Math.floor(share * 10000) / 10000
  }
  return slice
}

function needsLanding(id) {
  const climb = byId.get(id)
  if (climb.bucket === 'prerequisite') return true
  for (const other of activeClimbs) {
    if (status.get(other.climb_id) !== 'pending') continue
    if (strings(other.requires).includes(id) || invalidatesClimb(climb, other)) return true
  }
  return false
}

async function landApproved(stage) {
  const ids = [...status.keys()].filter((id) => status.get(id) === 'approved' && needsLanding(id)).sort((a, b) => planOrder.get(a) - planOrder.get(b))
  if (ids.length === 0) return
  landingCount += 1
  const key = 'land-' + landingCount
  const entries = ids.map((id) => dispatched.find((entry) => entry.climb.climb_id === id))
  const previous = currentBase
  const landing = await withDiskLeases(key, [key], async () => {
    const receipt = await settle(key, async () => {
      // routing: inherit — single landing worker; the main loop's model owns the merge
      const value = await agent(landPrompt(entries, previous), { label: key, phase: stage, schema: LANDING_VERDICT, isolation: 'worktree' })
      if (value == null) return value
      if (value.base_branch !== campaignBaseBranch()) throw new Error('landing branch mismatch: ' + value.base_branch)
      if (value.previous_base_sha !== previous) throw new Error('landing started from ' + value.previous_base_sha + ', expected ' + previous)
      if (!isSha(value.base_head_sha) || value.base_head_sha === previous) throw new Error('landing returned no new immutable base SHA')
      if (!sameSet(value.landed_climb_ids, ids)) throw new Error('landing set mismatch: ' + strings(value.landed_climb_ids).join(',') + ' != ' + ids.join(','))
      if (value.guardrails_passed !== true) throw new Error('landing guardrails failed')
      return value
    })
    return requireStage(key, [key], [receipt])[0].value
  })
  for (const id of ids) status.set(id, 'landed')
  currentBase = landing.base_head_sha
  landings.push(landing)
  log(JSON.stringify({ event: 'workflow_base_advanced', stage, landed: ids, previous_base_sha: previous, base_sha: currentBase }))
}

function markUnscheduled(reason) {
  for (const climb of activeClimbs) {
    if (status.get(climb.climb_id) !== 'pending') continue
    status.set(climb.climb_id, 'unscheduled')
    reasons.set(climb.climb_id, reason)
  }
}

// After each wave, at event level: a keep resets the campaign-wide streak to the
// plan limit, but only up to that keep — the non-keep iterations after it
// (trailing_non_keep_iterations) still count, as does every iteration of every
// non-keep climb in the wave (at least one unit each). Summing trailing counts
// across parallel climbs in one wave is intentionally the conservative worst-case
// interleaving bound (wall-clock timestamps can land all keeps before all reverts).
// Overrunning fails closed.
function chargeNoProgress(waveEntries) {
  if (remainingNoProgress === null) return
  const charge = waveEntries.reduce((sum, entry) => sum + trailingNonKeep(entry.verdict), 0)
  const start = waveEntries.some((entry) => entry.verdict.verdict === 'kept') ? planNoProgressLimit : remainingNoProgress
  if (charge > start) throw new Error('hillclimb-wave: campaign no_progress_iterations overrun: ' + charge + ' trailing non-keep iteration(s) > ' + start + ' remaining')
  remainingNoProgress = start - charge
}

async function runStage(stage, members, resolveCap) {
  if (members.length === 0) return
  enterPhase(stage)
  let cap = null
  for (let waveIndex = 0; ; waveIndex += 1) {
    propagateBlocks()
    const pending = members.filter((climb) => status.get(climb.climb_id) === 'pending')
    if (pending.length === 0) break
    const ready = pending.filter(isReady)
    if (ready.length === 0) {
      for (const climb of pending) {
        status.set(climb.climb_id, 'blocked')
        reasons.set(climb.climb_id, 'requirements never landed')
      }
      break
    }
    const allPending = activeClimbs.filter((climb) => status.get(climb.climb_id) === 'pending').length
    const slice = budgetSlices(allPending)
    if (slice.max_iterations < 1) {
      markUnscheduled('remaining budget cannot fund another climb')
      break
    }
    // Campaign-wide no_progress_iterations: concurrent reverts must never jointly exceed it.
    if (remainingNoProgress !== null && remainingNoProgress <= 0) {
      markUnscheduled('campaign no_progress_iterations exhausted')
      log(JSON.stringify({ event: 'workflow_no_progress_halt', stage, remaining_no_progress: remainingNoProgress }))
      break
    }
    if (cap === null) cap = resolveCap()
    const width = remainingNoProgress === null ? cap : Math.min(cap, remainingNoProgress)
    const wave = pickWave(ready, width)
    if (remainingNoProgress !== null) slice.no_progress_iterations = Math.max(1, Math.floor(remainingNoProgress / wave.length))
    const waveKey = stage + '-w' + (waveIndex + 1)
    const base = currentBase
    const labels = wave.map((climb) => 'climb:' + climb.climb_id)
    const seq = ++waveSeq
    for (const climb of wave) status.set(climb.climb_id, 'dispatched')
    waves.push({ stage, wave: waveIndex + 1, base_sha: base, climb_ids: wave.map((climb) => climb.climb_id), slice, width })
    log(JSON.stringify({ event: 'workflow_wave', stage, wave: waveIndex + 1, base_sha: base, climb_ids: wave.map((climb) => climb.climb_id), slice, width, remaining_no_progress: remainingNoProgress }))
    // Receipts are folded into `dispatched` INSIDE the lease bracket, so a
    // teardown/release failure afterwards never discards completed climbs:
    // evidence consolidation still sees every one of them.
    await withDiskLeases(waveKey, labels, async (leaseIds) => {
      const receipts = await parallel(wave.map((climb, index) => () => settle(climb.climb_id, async () => {
        // routing: inherit — wave climb worker; the main loop's model owns the climb
        const verdict = await agent(climbPrompt(climb, stage, base, slice, leaseIds[index]), {
          label: 'climb:' + climb.climb_id,
          phase: stage,
          schema: CLIMB_VERDICT,
          isolation: 'worktree',
        })
        checkClimbVerdict(climb, base, slice, verdict)
        return verdict
      })))
      const byClimb = new Map((Array.isArray(receipts) ? receipts : []).filter((receipt) => receipt != null).map((receipt) => [receipt.id, receipt]))
      const bad = []
      for (const climb of wave) {
        const receipt = byClimb.get(climb.climb_id)
        if (receipt?.ok === true && receipt.value != null) {
          dispatched.push({ climb, verdict: receipt.value, slice, base, seq })
          for (const key of BUDGET_KEYS) remaining[key] = Math.max(0, remaining[key] - receipt.value.spent[SPENT_KEYS[key]])
          if (receipt.value.verdict !== 'kept') {
            status.set(climb.climb_id, 'failed')
            reasons.set(climb.climb_id, receipt.value.verdict)
          }
        } else {
          status.set(climb.climb_id, 'failed')
          reasons.set(climb.climb_id, 'invalid receipt: ' + (receipt?.error ?? 'missing'))
          bad.push(climb.climb_id + ': ' + (receipt?.error ?? 'missing receipt'))
        }
      }
      chargeNoProgress(dispatched.filter((entry) => entry.seq === seq))
      log(JSON.stringify({ event: 'workflow_checkpoint', stage, wave: waveIndex + 1, expected_ids: wave.map((climb) => climb.climb_id), invalid: bad, ok: bad.length === 0 }))
      if (bad.length > 0) throw new Error('hillclimb-wave: ' + stage + ' wave ' + (waveIndex + 1) + ' returned invalid receipts: ' + bad.join('; '))
    })

    const kept = dispatched.filter((entry) => entry.seq === seq && entry.verdict.verdict === 'kept')
    if (kept.length > 0) {
      const reviewIds = assertUniqueExpectedIds('Review', kept.map((entry) => entry.climb.climb_id))
      // Read-only: one-shot parallel barrier, no worktree, no disk lease.
      const reviewReceipts = await parallel(kept.map((entry) => () => settle(entry.climb.climb_id, async () => {
        // routing: inherit — fresh-context read-only reviewer; the main loop's model owns review
        const review = await agent(reviewPrompt(entry.climb, entry.verdict, entry.base), {
          label: 'review:' + entry.climb.climb_id,
          phase: 'Review',
          schema: REVIEW_VERDICT,
        })
        if (review != null && review.climb_id !== entry.climb.climb_id) throw new Error('review identity mismatch for ' + entry.climb.climb_id)
        if (review != null && review.reviewed_head_sha !== entry.verdict.head_sha) throw new Error('review of ' + entry.climb.climb_id + ' covered ' + review.reviewed_head_sha + ', not ' + entry.verdict.head_sha)
        if (review != null && typeof review.approved !== 'boolean') throw new Error('review of ' + entry.climb.climb_id + ' has no boolean approved')
        return review
      })))
      const checked = requireStage('Review', reviewIds, reviewReceipts)
      kept.forEach((entry, index) => {
        const review = checked[index].value
        reviewsById.set(entry.climb.climb_id, review)
        if (review.approved === true) status.set(entry.climb.climb_id, 'approved')
        else {
          status.set(entry.climb.climb_id, 'failed')
          reasons.set(entry.climb.climb_id, 'rejected')
        }
      })
      markStaleMeasurements(kept.filter((entry) => status.get(entry.climb.climb_id) === 'approved'))
    }
    propagateBlocks()
    await landApproved(stage)
  }
}

// --- run ----------------------------------------------------------------------

// Resolve every stage's parallelism (and pilot binding) before anything runs.
// A stage base not yet known (Climb after HC-0 lands) is preflighted on
// everything else now and rechecked exactly against the landed SHA at the
// stage's first dispatch, so a pilot from a different HC-0 never authorizes it.
const stageCaps = {}
for (const [stage, members] of [['HC-0', prerequisites], ['Climb', climbs]]) {
  if (members.length === 0) continue
  assertUniqueExpectedIds(stage, members.map((climb) => climb.climb_id))
  const baseKnown = stage === 'HC-0' || prerequisites.length === 0
  stageCaps[stage] = resolveParallelism(stage, members, baseKnown ? args.baseRef : null)
}

function completedReceipts() {
  return dispatched.map((entry) => entry.verdict)
}

function failWithEvidence(message) {
  const error = new Error(message + (evidence
    ? ' (evidence for ' + evidence.consolidated_climb_ids.join(', ') + ' preserved ' + (EXTERNAL_STORE ? 'in external store ' + shq(args.store) : 'on ' + evidence.evidence_branch + ' at ' + evidence.evidence_head_sha) + ')'
    : ''))
  error.completedReceipts = completedReceipts()
  error.evidenceConsolidation = evidence
  error.staleInvalidated = staleInvalidated
  return error
}

let fatal = null
let evidence = null
try {
  await runStage('HC-0', prerequisites, () => stageCaps['HC-0'])
  measurementBase = currentBase
  await runStage('Climb', climbs, () => (prerequisites.length === 0 ? stageCaps.Climb : resolveParallelism('Climb', climbs, currentBase)))
} catch (error) {
  fatal = error
}

// Evidence is consolidated from every climb with a valid receipt, even when a
// later wave, review, landing or teardown failed.
let evidenceFailure = null
if (dispatched.length > 0) {
  enterPhase('Evidence')
  const expected = dispatched.map((entry) => entry.climb.climb_id)
  const base = currentBase
  const consolidate = async () => {
    const receipt = await settle('evidence', async () => {
      // routing: inherit — evidence consolidation worker; copies or verifies records only
      const value = await agent(evidencePrompt(dispatched, base), EXTERNAL_STORE
        ? { label: 'evidence', phase: 'Evidence', schema: EVIDENCE_VERDICT }
        : { label: 'evidence', phase: 'Evidence', schema: EVIDENCE_VERDICT, isolation: 'worktree' })
      if (value == null) return value
      if (value.base_sha !== base) throw new Error('evidence consolidated on ' + value.base_sha + ', expected ' + base)
      if (!EXTERNAL_STORE) {
        if (value.evidence_branch !== evidenceBranch()) throw new Error('evidence branch mismatch: ' + value.evidence_branch)
        if (!isSha(value.evidence_head_sha)) throw new Error('evidence head is not a commit SHA')
      }
      if (!sameSet(value.consolidated_climb_ids, expected)) throw new Error('evidence set mismatch: ' + strings(value.consolidated_climb_ids).join(',') + ' != ' + expected.join(','))
      if (value.validated !== true) throw new Error('consolidated evidence failed validate')
      return value
    })
    // Kept even if the lease teardown after it fails.
    evidence = requireStage('Evidence', ['evidence'], [receipt])[0].value
    return evidence
  }
  try {
    // External stores are verified in place: no worktree, so no disk lease.
    if (EXTERNAL_STORE) await consolidate()
    else await withDiskLeases('evidence', ['evidence'], consolidate)
  } catch (error) {
    evidenceFailure = error
  }
}
if (fatal || evidenceFailure) {
  const message = fatal
    ? fatal.message + (evidenceFailure ? '; evidence consolidation also failed: ' + evidenceFailure.message : '')
    : evidenceFailure.message
  throw failWithEvidence(message)
}

enterPhase('Integrate')
const integrated = dispatched.filter((entry) => entry.climb.bucket !== 'prerequisite' && ['approved', 'landed'].includes(status.get(entry.climb.climb_id)))
const toMerge = integrated.filter((entry) => status.get(entry.climb.climb_id) === 'approved')
const approvedClimbIds = integrated.map((entry) => entry.climb.climb_id)
const alreadyLandedClimbIds = integrated.filter((entry) => status.get(entry.climb.climb_id) === 'landed').map((entry) => entry.climb.climb_id)
let integration = null
if (integrated.length > 0) {
  const startSha = EXTERNAL_STORE ? currentBase : evidence.evidence_head_sha
  // An integration that merged branches (or, in-repo, committed its events) must
  // advance past every SHA it started from and every individual climb head
  // (a lone climb head is not an integration); the campaign baseRef never qualifies.
  const climbHeads = dispatched.map((entry) => entry.verdict.head_sha)
  const notAdvanced = [...new Set([args.baseRef, measurementBase, currentBase, startSha, ...climbHeads])]
  integration = await withDiskLeases('integrate', ['integrate'], async () => {
    const receipt = await settle('integrate', async () => {
      // routing: inherit — single integration worker; the main loop's model owns the merge
      const value = await agent(integratePrompt(approvedClimbIds, alreadyLandedClimbIds, toMerge, startSha), {
        label: 'integrate',
        phase: 'Integrate',
        schema: INTEGRATION_VERDICT,
        isolation: 'worktree',
      })
      if (value == null) return value
      const head = value.integration_head_sha
      if (value.integration_branch !== integrationBranchName()) throw new Error('integration branch mismatch: ' + value.integration_branch)
      if (!isSha(head)) throw new Error('integration head is not a commit SHA')
      if (head === args.baseRef) throw new Error('integration head ' + head + ' is the campaign baseRef; nothing was integrated')
      if (toMerge.length > 0 || !EXTERNAL_STORE) {
        if (notAdvanced.includes(head)) throw new Error('integration head ' + head + ' did not advance past its start ' + startSha + ' / campaign base ' + measurementBase + (climbHeads.includes(head) ? ' (it is an individual climb head)' : ''))
      } else if (head !== startSha || climbHeads.includes(head)) {
        throw new Error('integration head ' + head + ' must match already-landed base ' + startSha + ' when no new branches are merged under an external store')
      }
      if (!sameSet(value.integrated_climb_ids, approvedClimbIds)) throw new Error('integration set mismatch: ' + strings(value.integrated_climb_ids).join(',') + ' != ' + approvedClimbIds.join(','))
      if (value.baseline_sha !== measurementBase) throw new Error('integration re-measured ' + value.baseline_sha + ', expected ' + measurementBase)
      if (value.remeasured !== true || !isFiniteNumber(value.baseline_remeasured) || !isFiniteNumber(value.candidate_remeasured)) throw new Error('integration was not re-measured')
      if (!isFiniteNumber(value.delta_integrated)) throw new Error('integration delta is not a finite number')
      if (value.guardrails_passed !== true) throw new Error('integration guardrails failed')
      if (value.recorded !== true) throw new Error('integration event was not recorded')
      if (EXTERNAL_STORE) {
        if (value.evidence_persisted !== true) throw new Error('integration events were not persisted to the external store')
      } else if (value.evidence_committed !== true || value.evidence_persisted !== true || value.evidence_head_sha !== head) {
        throw new Error('integration events were not committed at the integration head before teardown')
      }
      return value
    })
    return requireStage('Integrate', ['integrate'], [receipt])[0].value
  })
}

enterPhase('Holdout')
let holdout = null
let holdoutSkipped = 'no holdoutDigest supplied'
if (typeof args.holdoutDigest === 'string' && args.holdoutDigest !== '') {
  if (integration == null) holdoutSkipped = 'nothing integrated'
  else {
    holdoutSkipped = null
    const integratedIds = integration.integrated_climb_ids.map(String)
    const climbId = args.holdoutClimbId ?? integrated[0].climb.climb_id
    if (!integratedIds.includes(climbId)) throw new Error('hillclimb-wave: holdoutClimbId ' + climbId + ' is not an integrated climb')
    const head = integration.integration_head_sha
    // Single touch: dispatched at most once, never retried.
    holdout = await withDiskLeases('holdout', ['holdout'], async () => {
      const receipt = await settle('holdout', async () => {
        // routing: inherit — single-touch holdout evaluator; the main loop's model owns it
        const value = await agent(holdoutPrompt(integration, climbId), {
          label: 'holdout',
          phase: 'Holdout',
          schema: HOLDOUT_VERDICT,
          isolation: 'worktree',
        })
        if (value == null) return value
        if (value.climb_id !== climbId) throw new Error('holdout climb mismatch')
        if (value.holdout_sha256 !== args.holdoutDigest) throw new Error('holdout digest mismatch')
        if (value.reserved !== true) throw new Error('holdout reservation refused; the digest is retired — obtain an independently approved fresh holdout or close without blind evidence')
        if (value.reserved_at_head_sha !== head) throw new Error('holdout reserved at ' + value.reserved_at_head_sha + ', not integration head ' + head)
        if (value.evaluated !== true) throw new Error('holdout was not evaluated')
        if (value.evaluated_head_sha !== head) throw new Error('holdout evaluated ' + value.evaluated_head_sha + ', not integration head ' + head)
        if (!isFiniteNumber(value.value)) throw new Error('holdout value is not a finite number')
        if (!isFiniteNumber(value.delta_vs_baseline)) throw new Error('holdout delta_vs_baseline is not a finite number')
        if (value.guardrails_passed !== true) throw new Error('holdout guardrails_passed is ' + JSON.stringify(value.guardrails_passed ?? null) + ', not true')
        if (value.recorded !== true) throw new Error('holdout_result was not recorded')
        if (value.invalidated !== false) throw new Error('holdout invalidated; the blind claim is void')
        // Durable handoff before teardown, or close/validate would lose the only holdout record.
        if (value.evidence_persisted !== true) throw new Error('holdout evidence was not durably handed off before teardown')
        if (!EXTERNAL_STORE) {
          if (value.evidence_branch !== holdoutEvidenceBranch()) throw new Error('holdout evidence branch ' + JSON.stringify(value.evidence_branch) + ' != ' + holdoutEvidenceBranch())
          if (!isSha(value.evidence_head_sha) || value.evidence_head_sha === head) throw new Error('holdout records were not committed onto a durable evidence branch before teardown')
          // The holdout records commit is new: never the campaign base, the
          // post-HC-0 base, the pre-integration evidence commit, or any climb head.
          const priorShas = [args.baseRef, measurementBase, currentBase, evidence.evidence_head_sha, ...dispatched.map((entry) => entry.verdict.head_sha)]
          if (priorShas.includes(value.evidence_head_sha)) throw new Error('holdout evidence_head_sha ' + value.evidence_head_sha + ' is a prior campaign/climb SHA, not the holdout records commit')
        }
        return value
      })
      return requireStage('Holdout', ['holdout'], [receipt])[0].value
    })
  }
}

const validateCommand = EXTERNAL_STORE
  ? 'trellis hill-climb validate ' + cliFlags() + ' (external store: full replay, no range check)'
  : 'trellis hill-climb validate ' + cliFlags() + ' --range=' + args.baseRef + '..HEAD'

let mergeTarget = 'nothing'
if (holdout && !EXTERNAL_STORE) mergeTarget = holdout.evidence_branch + ' at ' + holdout.evidence_head_sha + ' (integration head ' + integration.integration_head_sha + ' plus the holdout records)'
else if (integration) mergeTarget = integration.integration_branch + ' at ' + integration.integration_head_sha
else if (evidence && !EXTERNAL_STORE) mergeTarget = evidence.evidence_branch + ' at ' + evidence.evidence_head_sha

return {
  campaign_id: args.campaignId,
  base_sha: args.baseRef,
  measurement_base_sha: measurementBase,
  final_base_sha: currentBase,
  external_store: EXTERNAL_STORE,
  waves,
  landings,
  prerequisites: dispatched.filter((entry) => entry.climb.bucket === 'prerequisite').map((entry) => entry.verdict),
  climbs: dispatched.filter((entry) => entry.climb.bucket !== 'prerequisite').map((entry) => entry.verdict),
  reviews: [...reviewsById.values()],
  status: Object.fromEntries([...status.entries()]),
  blocked: [...status.entries()].filter(([, state]) => state === 'blocked' || state === 'unscheduled').map(([id, state]) => ({ climb_id: id, state, reason: reasons.get(id) ?? '' })),
  stale_invalidated: staleInvalidated,
  evidence,
  integration,
  holdout,
  holdout_skipped: holdoutSkipped,
  parked,
  budgets: { initial: { ...args.remainingBudgets }, remaining_after_climbs: remaining, no_progress_remaining: remainingNoProgress },
  leases,
  next: 'main loop: merge ' + mergeTarget + ' after review'
    + (staleInvalidated.length > 0 ? '; re-measure ' + staleInvalidated.map((entry) => entry.climb_id).join(', ') + ' on the post-invalidation base before integrating them' : '')
    + ', trellis hill-climb close ' + cliFlags() + ' --outcome <file> --render-summary, then ' + validateCommand,
}
