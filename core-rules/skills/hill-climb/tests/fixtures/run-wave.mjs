// Executable harness for hillclimb-wave.wf.js (hill-climb skill tests).
//
// Runs the recipe body the way the Workflow engine does — the `export const
// meta` declaration is blanked (line numbers preserved) and the remainder runs
// as an async function of (agent, parallel, pipeline, phase, log, args) — with
// a scripted agent that answers every label with a VALID receipt derived ONLY
// from the prompt it was sent (integration membership included, so a prompt
// that omits a climb produces a receipt that omits it too). Tests mutate
// individual receipts through `overrides`:
//   overrides[label] = (receipt, prompt) => receipt | null
import { createHash } from 'node:crypto'
import { readFile } from 'node:fs/promises'
import { fileURLToPath, pathToFileURL } from 'node:url'
import path from 'node:path'

const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor
const here = path.dirname(fileURLToPath(import.meta.url))
export const RECIPE = path.resolve(here, '../../../orchestrate/recipes/hillclimb-wave.wf.js')

export const sha = (seed) => createHash('sha1').update(String(seed)).digest('hex')
export const BASE = sha('base')
export const DIGEST = createHash('sha256').update('holdout').digest('hex')

export function canonical(value) {
  if (Array.isArray(value)) return '[' + value.map(canonical).join(',') + ']'
  if (value !== null && typeof value === 'object') {
    return '{' + Object.keys(value).sort().map((key) => JSON.stringify(key) + ':' + canonical(value[key])).join(',') + '}'
  }
  return JSON.stringify(value === undefined ? null : value)
}

export function baseArgs(extra = {}) {
  return {
    campaignId: 'c1',
    planApproved: true,
    baseRef: BASE,
    maxParallelWorkers: 2,
    diskReserveGib: 4,
    remainingBudgets: { agent_budget_ceiling_usd: 40, external_api_usd: 8, compute_minutes: 120, max_iterations: 12 },
    climbs: [
      { climb_id: 'HC-0', surface_id: 'harness.noise', bucket: 'prerequisite' },
      { climb_id: 'HC-1', surface_id: 'build.cache', bucket: 'candidate' },
      { climb_id: 'HC-2', surface_id: 'test.shard', bucket: 'candidate' },
    ],
    ...extra,
  }
}

function blankMeta(source) {
  const start = source.indexOf('export const meta = {')
  if (start < 0) throw new Error('run-wave: meta declaration not found')
  const end = source.indexOf('\n}\n', start)
  if (end < 0) throw new Error('run-wave: meta declaration not terminated')
  return source.slice(0, start) + source.slice(start, end + 2).replace(/[^\n]/g, '') + source.slice(end + 2)
}

const grab = (prompt, re) => (prompt.match(re) ?? [])[1]
const all = (prompt, re) => [...prompt.matchAll(re)].map((match) => match[1])

export async function runWave(args, overrides = {}) {
  const calls = []
  const logs = []
  let result = null
  let error = null

  function receipt(label, prompt) {
    if (label.startsWith('admit:')) return { lease_ids: all(prompt, /^ {2}trellis hill-climb admit-disk .*--lease-id (\S+)$/gm), admitted: true, notes: '' }
    if (label.startsWith('release:')) return { released_lease_ids: all(prompt, /^ {2}trellis hill-climb admit-disk .*--lease-id (\S+)$/gm), leases_released: true, worktrees_removed: true, notes: '' }
    if (label.startsWith('climb:')) {
      const id = label.slice('climb:'.length)
      return {
        climb_id: id,
        surface_id: grab(prompt, /\(surface (\S+), bucket/),
        base_sha: grab(prompt, /git checkout --detach ([0-9a-f]+)/),
        verdict: 'kept',
        branch: 'hill-climb/c1/' + id,
        head_sha: sha('head:' + id),
        evidence_path: grab(prompt, /evidence_path=(.+?), the branch head SHA/),
        evidence_persisted: true,
        baseline: 10,
        incumbent: 9,
        open_iterations: 0,
        trailing_non_keep_iterations: 0,
        spent: { agent_usd: 0, external_api_usd: 0, compute_minutes: 0, iterations: 1 },
        notes: '',
      }
    }
    if (label.startsWith('review:')) {
      return { climb_id: label.slice('review:'.length), reviewed_head_sha: grab(prompt, / at ([0-9a-f]+) on branch/), approved: true, findings: '' }
    }
    if (label.startsWith('land-')) {
      return {
        base_branch: 'hill-climb/' + args.campaignId + '/base',
        previous_base_sha: grab(prompt, /previous_base_sha=([0-9a-f]+)/),
        base_head_sha: sha(label),
        landed_climb_ids: all(prompt, /(HC-\d+)=[0-9a-f]+/g),
        guardrails_passed: true,
        notes: '',
      }
    }
    if (label === 'evidence') {
      const external = prompt.includes('in the external store')
      return {
        evidence_branch: external ? '' : grab(prompt, /git checkout -B (\S+) /),
        base_sha: grab(prompt, /base_sha=([0-9a-f]+)/),
        evidence_head_sha: external ? '' : sha('evidence'),
        consolidated_climb_ids: all(prompt, /^ {2}(HC-\d+) [0-9a-f]+ /gm),
        validated: true,
        notes: '',
      }
    }
    if (label === 'integrate') {
      const external = prompt.includes('into the external store')
      const landed = JSON.parse(grab(prompt, /^alreadyLandedClimbIds: (\[.*?\])/m) ?? 'null')
      const toMerge = JSON.parse(grab(prompt, /^branchesToMerge: (\[.*?\])/m) ?? 'null')
      if (!Array.isArray(landed) || !Array.isArray(toMerge)) throw new Error('run-wave: integration prompt lacks alreadyLandedClimbIds/branchesToMerge')
      return {
        integration_branch: grab(prompt, /git checkout -B (\S+) /),
        integration_head_sha: sha('integrate'),
        integrated_climb_ids: [...landed, ...toMerge],
        baseline_sha: grab(prompt, /baseline_sha=([0-9a-f]+)/),
        remeasured: true,
        baseline_remeasured: 10,
        candidate_remeasured: 8,
        delta_integrated: -2,
        recorded: true,
        evidence_committed: !external,
        evidence_head_sha: external ? '' : sha('integrate'),
        evidence_persisted: true,
        guardrails_passed: true,
        notes: '',
      }
    }
    if (label === 'holdout') {
      const head = grab(prompt, /at integration head ([0-9a-f]+)/)
      const external = prompt.includes('into the external store')
      return {
        climb_id: grab(prompt, /climb (HC-\d+), at integration head/),
        holdout_sha256: grab(prompt, /--digest ([0-9a-f]+)/),
        reserved: true,
        reserved_at_head_sha: head,
        evaluated: true,
        evaluated_head_sha: head,
        value: 8,
        delta_vs_baseline: -2,
        guardrails_passed: true,
        recorded: true,
        invalidated: false,
        evidence_branch: external ? '' : grab(prompt, /evidence_branch=(\S+?),/),
        evidence_head_sha: external ? '' : sha('holdout-evidence'),
        evidence_persisted: true,
        notes: '',
      }
    }
    throw new Error('run-wave: no scripted receipt for label ' + label)
  }

  const agent = async (prompt, opts = {}) => {
    const label = String(opts.label ?? '')
    calls.push({ label, prompt: String(prompt), opts: { phase: opts.phase, isolation: opts.isolation } })
    let value = receipt(label, String(prompt))
    if (Object.prototype.hasOwnProperty.call(overrides, label)) value = overrides[label](value, String(prompt))
    return value
  }
  const parallel = async (thunks) => Promise.all(thunks.map(async (thunk) => {
    try {
      return await thunk()
    } catch {
      return null
    }
  }))
  const pipeline = async () => { throw new Error('run-wave: pipeline unused') }
  const phase = () => {}
  const log = (line) => { logs.push(JSON.parse(String(line))) }

  try {
    const source = blankMeta(await readFile(RECIPE, 'utf8'))
    const execute = new AsyncFunction('agent', 'parallel', 'pipeline', 'phase', 'log', 'args', `${source}\n//# sourceURL=${pathToFileURL(RECIPE).href}`)
    result = await execute(agent, parallel, pipeline, phase, log, args)
  } catch (caught) {
    error = typeof caught?.message === 'string' ? caught.message : String(caught)
  }
  return { result, error, calls, logs, labels: calls.map((call) => call.label) }
}
