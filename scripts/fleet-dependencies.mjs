#!/usr/bin/env node

import fs from 'node:fs'
import path from 'node:path'
import { execFileSync } from 'node:child_process'
import { createHash } from 'node:crypto'

const ROOT = path.resolve(path.dirname(new URL(import.meta.url).pathname), '..')
const MAX_LOCKFILE_BYTES = 64 * 1024 * 1024
const JS_LOCKFILES = new Map([
  ['pnpm-lock.yaml', { manager: 'pnpm', parse: parsePnpmLock }],
  ['package-lock.json', { manager: 'npm', parse: parseNpmLock }],
  ['bun.lock', { manager: 'bun', parse: parseBunLock }],
])
const JS_LOCK_MANAGERS = [...JS_LOCKFILES.values()].map(({ manager }) => manager)
const SKIP_SEGMENTS = [
  'node_modules/', '.next/', '.nuxt/', '.turbo/', '.codex/', '.claude/worktrees/',
  '.git/', 'dist/', 'build/', 'out/', 'target/', 'Library/PackageCache/', '.venv/',
  'venv/', '.svelte-kit/', '.vercel/', '__pycache__/',
]
const TERMINAL_DISPOSITIONS = new Set([
  'fixed', 'false-positive', 'accepted-risk', 'compatibility-exception',
  'manual-gated', 'duplicate', 'superseded',
])

function fail(message, code = 2) {
  console.error(message)
  process.exit(code)
}

// A registry row that failed identity validation is reported by the listing as
// this availability. It outranks ordinary findings: 4 is the corrupt-state
// class, 1 is "this run found drift to fix". Highest class wins.
const REGISTRY_STATE_AVAILABILITY = 'identity_error'
const REGISTRY_STATE_EXIT = 4

const VALUE_OPTIONS = new Set([
  'baseline', 'ledger', 'ref', 'project', 'output', 'vulnerability-report',
  'today', 'home', 'fleet', 'snapshot',
])
const RETIRED_OPTIONS = new Set(['registry', 'blacklist', 'projects-root'])

function parseArgs(argv) {
  const args = { command: argv[2] ?? 'check', json: false, ref: 'origin/main' }
  for (let i = 3; i < argv.length; i += 1) {
    const value = argv[i]
    if (value === '--json') args.json = true
    else if (value === '--fetch') args.fetch = true
    else if (value.startsWith('--')) {
      const option = value.slice(2)
      if (RETIRED_OPTIONS.has(option)) fail(`${value} is no longer supported; select local state with --home and --fleet`)
      if (!VALUE_OPTIONS.has(option)) fail(`unknown option: ${value}`)
      const next = argv[i + 1]
      if (!next || next.startsWith('--')) fail(`missing value for ${value}`)
      args[option.replaceAll('-', '_')] = next
      i += 1
    } else fail(`unexpected argument: ${value}`)
  }
  return args
}

function readJson(file) {
  try {
    return JSON.parse(fs.readFileSync(file, 'utf8'))
  } catch (error) {
    fail(`cannot read JSON ${file}: ${error.message}`)
  }
}

function resolveRegistrySelection(args) {
  const resolver = [
    'set -eu',
    '. "$1"',
    'home="$(trellis_home_resolve "$2")"',
    'config="$(trellis_home_config_path "$home")"',
    'fleet="$(trellis_home_resolve_fleet "$3" "$config")"',
    "if [ -e \"$config\" ] || [ -L \"$config\" ]; then",
    "  jq -e --arg fleet \"$fleet\" '.fleets[$fleet] != null' \"$config\" >/dev/null || { printf 'trellis: selected fleet is not configured locally: %s\\n' \"$fleet\" >&2; exit \"$TRELLIS_EX_USAGE\"; }",
    'fi',
    'printf "%s\\t%s\\n" "$home" "$fleet"',
  ].join('\n')
  let output
  try {
    output = execFileSync('bash', [
      '-c', resolver, 'fleet-dependencies',
      path.join(ROOT, 'scripts/lib/trellis-home.sh'),
      args.home ?? '',
      args.fleet ?? '',
    ], { encoding: 'utf8' })
  } catch (error) {
    const detail = String(error.stderr ?? '').trim()
    fail(`cannot resolve local fleet selection: ${detail || error.message}`, error.status ?? 2)
  }
  const fields = output.endsWith('\n') ? output.slice(0, -1).split('\t') : output.split('\t')
  if (fields.length !== 2 || !fields[0] || !fields[1]) fail('cannot resolve local fleet selection')
  return { home: fields[0], fleet: fields[1] }
}

function listLocalRegistry(selection) {
  let output
  let acceptedPartial = false
  try {
    output = execFileSync('bash', [
      path.join(ROOT, 'scripts/registry.sh'),
      'list',
      '--home', selection.home,
      '--fleet', selection.fleet,
      '--json',
    ], { encoding: 'utf8' })
  } catch (error) {
    // registry.sh emits the complete listing before reporting registry state
    // errors with exit class 4; those rows must be evaluated, not abort the run.
    const partial = typeof error.stdout === 'string' ? error.stdout : ''
    if (error.status === REGISTRY_STATE_EXIT && partial.trim()) {
      output = partial
      acceptedPartial = true
    } else {
      const detail = String(error.stderr ?? '').trim()
      fail(`cannot list local registry for fleet ${selection.fleet}: ${detail || error.message}`, error.status ?? 1)
    }
  }
  let snapshot
  try {
    snapshot = JSON.parse(output)
  } catch (error) {
    fail(`local registry returned invalid JSON: ${error.message}`)
  }
  if (snapshot?.schema_version !== 1 || !Array.isArray(snapshot.entries)) {
    fail('local registry returned an unsupported snapshot')
  }
  // A class-4 exit is accepted as a PARTIAL listing only when the listing itself
  // names the rows that caused it. Exit 4 with no identity_error row is a state
  // class this process cannot attribute to anything it can report or skip, so
  // continuing would evaluate a registry whose failure is invisible in the data.
  // This mirrors the guard `run-evals.sh` applies to the same contract.
  if (acceptedPartial && !snapshot.entries.some((row) => row?.availability === REGISTRY_STATE_AVAILABILITY)) {
    fail(`local registry reported a state error with no identity-drift row for fleet ${selection.fleet}`, REGISTRY_STATE_EXIT)
  }
  return snapshot
}

// A scheduled task materializes the registry once (snapshot.json) and pins the
// run to it, so the roster cannot drift while the run is going and the slow
// `registry.sh list` is not paid again per invocation. The file alone is not
// authority: it is accepted only beside a ready materialization manifest that
// names it, matches its digest and fleet, and agrees with its row counts, so a
// stale, edited or foreign listing never evaluates as the registry.
function readRegistrySnapshot(file, selection) {
  const manifestPath = path.join(path.dirname(file), 'manifest.json')
  if (!fs.existsSync(manifestPath)) fail(`registry snapshot ${file} has no sibling materialization manifest.json`, REGISTRY_STATE_EXIT)
  // A link could point either file at another materialization's contents.
  for (const candidate of [file, manifestPath]) {
    if (fs.lstatSync(candidate).isSymbolicLink()) fail(`${candidate} is a symlink; a materialized ${path.basename(candidate)} must be a regular file`, REGISTRY_STATE_EXIT)
  }
  const manifest = readJson(manifestPath)
  if (manifest?.schema_version !== 1) fail(`materialization manifest ${manifestPath} has schema_version ${manifest?.schema_version ?? 'missing'}; expected 1`, REGISTRY_STATE_EXIT)
  if (typeof manifest.task !== 'string' || !manifest.task) fail(`materialization manifest ${manifestPath} names no task`, REGISTRY_STATE_EXIT)
  if (manifest.status !== 'ready') fail(`materialization manifest ${manifestPath} is not ready (status ${manifest?.status ?? 'missing'})`, REGISTRY_STATE_EXIT)
  if (manifest.files?.snapshot !== path.basename(file)) fail(`materialization manifest ${manifestPath} does not name ${path.basename(file)} as its snapshot`, REGISTRY_STATE_EXIT)
  if (manifest.fleet !== selection.fleet) fail(`registry snapshot ${file} is for fleet ${manifest.fleet ?? '(none)'}, not the selected fleet ${selection.fleet}`)
  const bytes = fs.readFileSync(file)
  const digest = createHash('sha256').update(bytes).digest('hex')
  if (manifest.snapshot?.sha256 !== digest) fail(`registry snapshot ${file} sha256 ${digest} does not match its manifest (${manifest.snapshot?.sha256 ?? 'none'})`, REGISTRY_STATE_EXIT)
  let snapshot
  try {
    snapshot = JSON.parse(bytes.toString('utf8'))
  } catch (error) {
    fail(`registry snapshot ${file} is not valid JSON: ${error.message}`)
  }
  if (snapshot?.schema_version !== 1 || !Array.isArray(snapshot.entries)) {
    fail(`registry snapshot ${file} is not a schema_version 1 listing with entries`)
  }
  // The same partial-listing guard the live path applies: the identity_error
  // rows that would raise class 4 must be exactly the ones the materializer
  // recorded, and the listing must be the whole recorded listing.
  const counts = {
    entry_count: snapshot.entries.length,
    identity_error_entry_count: snapshot.entries.filter((row) => row?.availability === REGISTRY_STATE_AVAILABILITY).length,
    unavailable_entry_count: snapshot.entries.filter((row) => row?.availability === 'unavailable').length,
  }
  for (const [field, actual] of Object.entries(counts)) {
    if (manifest.snapshot[field] !== actual) fail(`registry snapshot ${file} has ${field} ${actual}; its manifest records ${manifest.snapshot[field] ?? 'none'}`, REGISTRY_STATE_EXIT)
  }
  if (snapshot.entries.some((row) => row?.fleet !== selection.fleet)) fail(`registry snapshot ${file} carries rows outside fleet ${selection.fleet}`, REGISTRY_STATE_EXIT)
  return snapshot
}

function unavailableRegistryRow(row) {
  return {
    fleet: row.fleet ?? null,
    project: row.project_id ?? null,
    kind: row.kind ?? null,
    root: typeof row.root === 'string' ? row.root : null,
    status: row.status ?? null,
    availability: row.availability ?? null,
    excluded: Boolean(row.excluded),
  }
}

function isEligibleRegistryWorktree(row) {
  return row.kind === 'worktree'
    && row.availability === 'available'
    && row.status === 'active'
    && !row.excluded
    && typeof row.root === 'string'
}

function registryIneligibility(row) {
  const reasons = []
  if (row.kind !== 'worktree') reasons.push(`kind ${row.kind ?? 'unknown'}`)
  if (row.availability !== 'available') reasons.push(`availability ${row.availability ?? 'unknown'}`)
  if (row.status !== 'active') reasons.push(`status ${row.status ?? 'unknown'}`)
  if (row.excluded) reasons.push('excluded')
  if (typeof row.root !== 'string') reasons.push('no recorded worktree root')
  return reasons.length > 0 ? reasons.join(', ') : 'unknown local registry state'
}

function localRegistryProjects(snapshot, selection, requestedProject) {
  const fleetRows = snapshot.entries.filter((row) => row.fleet === selection.fleet)
  // Only state errors in SELECTED rows raise the class. A fleet-wide run selects
  // every row; a `--project P` run selects P's rows, and a sibling's corrupt row
  // (a deleted scratch worktree, say) is still reported, as info, so it is
  // never silent but cannot fail P's verdict. Rows are reported, never repaired.
  const fleetStateErrors = fleetRows
    .filter((row) => row.availability === REGISTRY_STATE_AVAILABILITY)
    .map(unavailableRegistryRow)
  const stateErrors = requestedProject
    ? fleetStateErrors.filter((row) => row.project === requestedProject)
    : fleetStateErrors
  const outsideSelection = fleetStateErrors.filter((row) => !stateErrors.includes(row))
  let rows = fleetRows
  if (requestedProject) {
    rows = rows.filter((row) => row.project_id === requestedProject)
    if (rows.length === 0) {
      reportOutsideSelection(outsideSelection)
      fail(`project is not registered in local fleet ${selection.fleet}: ${requestedProject}`)
    }
  }
  const unavailable = rows
    .filter((row) => row.kind !== 'worktree' || row.availability !== 'available')
    .map(unavailableRegistryRow)
  const projects = rows
    .filter(isEligibleRegistryWorktree)
    .map((row) => ({
      name: row.project_id,
      fleet: row.fleet,
      root: row.root,
      checkout_id: row.checkout_id ?? null,
      worktree_id: row.worktree_id ?? null,
      git_common_dir: typeof row.git_common_dir === 'string' ? row.git_common_dir : null,
    }))
  if (requestedProject && projects.length === 0) {
    const details = [...new Set(rows.map(registryIneligibility))].join('; ')
    // The selected project having no eligible row BECAUSE its own row failed
    // registry identity validation is a registry state error (class 4), not the
    // ordinary "nothing to evaluate here" finding class.
    const selectionStateError = rows.some((row) => row.availability === REGISTRY_STATE_AVAILABILITY)
    fail(
      `project is not eligible for dependency evaluation in local fleet ${selection.fleet}: ${requestedProject} (${details})`,
      selectionStateError ? REGISTRY_STATE_EXIT : 1,
    )
  }
  const registeredNames = new Set(fleetRows.map((row) => row.project_id))
  return { projects, unavailable, stateErrors, outsideSelection, registeredNames }
}

function reportOutsideSelection(rows) {
  for (const row of rows) {
    console.error(`INFO registry-state-outside-selection ${row.fleet}/${row.project}: ${row.root ?? '(no recorded worktree root)'} (${row.availability})`)
  }
}

function gitLine(root, gitArgs) {
  return execFileSync('git', ['-C', root, ...gitArgs], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }).trim()
}

// Every worktree of a clone shares its refs, so evaluating `origin/main` once
// per worktree row repeated each finding (134 rows for one project). Rows collapse
// to one evaluation per project + git common dir + resolved commit; the collapsed
// rows stay visible on the evaluated entry. A fetch or ref that fails marks the
// project incomplete and the run continues, instead of ending the fleet run.
function selectEvaluationRows(rows, ref, fetch) {
  if (ref === 'worktree') return { projects: rows, incomplete: [] }
  const fetchBranch = fetch ? ref.slice('origin/'.length) : null
  const incomplete = []
  const markIncomplete = (members, reason) => {
    for (const row of members) incomplete.push({ project: row.name, fleet: row.fleet, root: row.root, reason })
  }
  const clones = new Map()
  for (const row of rows) {
    let commonDir = row.git_common_dir
    if (!commonDir) {
      try {
        commonDir = gitLine(row.root, ['rev-parse', '--path-format=absolute', '--git-common-dir'])
      } catch {
        markIncomplete([row], 'not a readable git worktree')
        continue
      }
    }
    const key = `${row.name}\0${commonDir}`
    if (!clones.has(key)) clones.set(key, { commonDir, members: [] })
    clones.get(key).members.push(row)
  }
  const evaluated = new Map()
  for (const { commonDir, members } of clones.values()) {
    if (fetch) {
      try {
        execFileSync('git', ['-C', members[0].root, 'fetch', '--no-tags', 'origin', `+refs/heads/${fetchBranch}:refs/remotes/origin/${fetchBranch}`], { stdio: 'ignore', timeout: 30_000 })
      } catch {
        markIncomplete(members, `fresh origin/${fetchBranch} fetch failed`)
        continue
      }
    }
    for (const row of members) {
      let commit
      try {
        commit = gitLine(row.root, ['rev-parse', '--verify', '--quiet', `${ref}^{commit}`])
      } catch {
        markIncomplete([row], `${ref} does not resolve to a commit`)
        continue
      }
      const key = `${row.name}\0${commonDir}\0${commit}`
      const existing = evaluated.get(key)
      if (existing) existing.collapsed_rows.push({ root: row.root, checkout_id: row.checkout_id, worktree_id: row.worktree_id })
      else evaluated.set(key, { ...row, commit, collapsed_rows: [] })
    }
  }
  return { projects: [...evaluated.values()], incomplete }
}

function cleanVersion(value) {
  if (!value) return null
  let version = String(value).trim().replace(/^['"]|['"]$/g, '')
  if (version.startsWith('link:') || version.startsWith('workspace:') || version.startsWith('file:')) return null
  if (version.startsWith('npm:')) version = version.slice(version.lastIndexOf('@') + 1)
  version = version.split('(')[0]
  const match = version.match(/\d+\.\d+(?:\.\d+)?(?:-[0-9A-Za-z.-]+)?/)
  return match?.[0] ?? null
}

function semverParts(version) {
  const match = String(version ?? '').match(/^(\d+)\.(\d+)(?:\.(\d+))?(?:-([0-9A-Za-z.-]+))?$/)
  if (!match) return null
  return { major: Number(match[1]), minor: Number(match[2]), patch: Number(match[3] ?? 0), pre: match[4] ?? '' }
}

function compareVersions(a, b) {
  const av = semverParts(a)
  const bv = semverParts(b)
  if (!av || !bv) return String(a).localeCompare(String(b), undefined, { numeric: true })
  for (const key of ['major', 'minor', 'patch']) {
    if (av[key] !== bv[key]) return av[key] - bv[key]
  }
  if (!av.pre && bv.pre) return 1
  if (av.pre && !bv.pre) return -1
  return av.pre.localeCompare(bv.pre, undefined, { numeric: true })
}

function rangeAllows(range, version) {
  if (!range || range === '*' || range.startsWith('workspace:')) return true
  const alternatives = range.split(/\s*\|\|\s*/).filter(Boolean)
  if (alternatives.length > 1) {
    return alternatives.some((alternative) => rangeAllows(alternative, version))
  }
  const target = semverParts(version)
  if (!target) return true
  const first = cleanVersion(range)
  const current = semverParts(first)
  if (!current) return true
  if (range.trim().startsWith('^')) return target.major === current.major && compareVersions(version, first) >= 0
  if (range.trim().startsWith('~')) return target.major === current.major && target.minor === current.minor && compareVersions(version, first) >= 0
  if (range.includes('>=')) return compareVersions(version, first) >= 0
  if (/^\d+\.\d+\.\d+/.test(range.trim())) return compareVersions(version, first) === 0
  return target.major === current.major
}

class ProjectSource {
  constructor(root, ref) {
    this.root = root
    this.ref = ref
    this.files = null
  }

  listFiles() {
    if (this.files) return this.files
    if (this.ref === 'worktree') {
      const out = []
      const walk = (dir) => {
        for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
          if (entry.name === '.git' || entry.name === 'node_modules') continue
          const absolute = path.join(dir, entry.name)
          const relative = path.relative(this.root, absolute).replaceAll(path.sep, '/')
          if (SKIP_SEGMENTS.some((segment) => `${relative}/`.includes(segment))) continue
          if (entry.isDirectory()) walk(absolute)
          else out.push(relative)
        }
      }
      walk(this.root)
      this.files = out
    } else {
      const output = execFileSync('git', ['-C', this.root, 'ls-tree', '-r', '--name-only', this.ref], { encoding: 'utf8' })
      this.files = output.split(/\r?\n/).filter(Boolean).filter((file) => !SKIP_SEGMENTS.some((segment) => `${file}/`.includes(segment)))
    }
    return this.files
  }

  has(file) {
    return this.listFiles().includes(file)
  }

  read(file) {
    if (!this.has(file)) return null
    if (this.ref === 'worktree') return fs.readFileSync(path.join(this.root, file), 'utf8')
    return execFileSync('git', ['-C', this.root, 'show', `${this.ref}:${file}`], { encoding: 'utf8', maxBuffer: MAX_LOCKFILE_BYTES })
  }

  readLock(file) {
    let fd
    try {
      if (this.ref !== 'worktree') return this.read(file)
      const flags = fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW | fs.constants.O_NONBLOCK
      fd = fs.openSync(path.join(this.root, file), flags)
      const stat = fs.fstatSync(fd)
      if (!stat.isFile() || stat.size > MAX_LOCKFILE_BYTES) throw new Error('invalid lockfile size or type')
      const bytes = Buffer.alloc(stat.size)
      const count = fs.readSync(fd, bytes)
      if (count !== stat.size || fs.fstatSync(fd).size !== count) throw new Error('lockfile size changed')
      return bytes.toString('utf8')
    } catch {
      throw new UnreadableManifest(`${file}: could not read a regular lockfile up to 64 MiB`)
    } finally {
      if (fd !== undefined) fs.closeSync(fd)
    }
  }
}

function unquoteYamlKey(value) {
  return value.trim().replace(/:$/, '').replace(/^['"]|['"]$/g, '')
}

function parsePnpmImporters(text) {
  const resolved = new Map()
  let inImporters = false
  let importer = null
  let bucket = null
  let dependency = null
  for (const line of text.split(/\r?\n/)) {
    if (/^importers:[ \t]*(?:\{\})?[ \t]*$/.test(line)) {
      inImporters = true
      continue
    }
    if (inImporters && /^\S/.test(line)) break
    if (!inImporters) continue
    let match = line.match(/^  (\S.*?):[ \t]*(?:\{\})?[ \t]*$/)
    if (match) {
      importer = new Map()
      resolved.set(unquoteYamlKey(match[1]), importer)
      bucket = null
      dependency = null
      continue
    }
    match = line.match(/^    (\S[^:]*):/)
    if (match) {
      bucket = ['dependencies', 'devDependencies', 'optionalDependencies'].includes(match[1])
      dependency = null
      continue
    }
    match = line.match(/^      ([^ ].*):\s*$/)
    if (match && bucket) {
      dependency = unquoteYamlKey(match[1])
      continue
    }
    match = line.match(/^        version:\s*(.+?)\s*$/)
    if (match && importer && dependency) {
      const version = cleanVersion(match[1].split('(')[0])
      if (version) importer.set(dependency, version)
    }
  }
  return resolved
}

function addGraphVersion(graph, name, version) {
  if (!graph.has(name)) graph.set(name, new Set())
  graph.get(name).add(version)
}

function parsePnpmGraph(text, graph) {
  let inPackages = false
  for (const line of text.split(/\r?\n/)) {
    if (/^(?:packages|snapshots):[ \t]*$/.test(line)) {
      inPackages = true
      continue
    }
    if (inPackages && /^\S/.test(line)) inPackages = false
    if (!inPackages) continue
    const match = line.match(/^  ['"]?((?:@[^/\s]+\/)?[^@/\s'"]+)@(\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)(?:\([^:]+\))?['"]?:\s*(?:\{\})?$/)
    if (!match) continue
    addGraphVersion(graph, match[1], match[2])
  }
}

function parsePnpmLock(file, text) {
  const documents = text.split(/^---[ \t]*(?:#.*)?\r?$/m)
  if (documents.length > 1 && documents[0].split(/\r?\n/).every((line) => {
    const trimmed = line.trim()
    return !trimmed || trimmed.startsWith('#')
  })) documents.shift()
  for (const document of documents) {
    if (!/^lockfileVersion:[ \t]*(['"]?)\d+(?:\.\d+)?\1[ \t]*\r?$/m.test(document)) {
      throw new UnreadableManifest(`${file}: no valid lockfileVersion header in a YAML document`)
    }
  }
  // pnpm adds a boot document ahead of the project document. Runtime
  // resolutions come from the latter; both contribute to the floor checks.
  const project = documents.at(-1)
  const needsImporters = documents.length > 1 || /^importers:/m.test(project)
  if (needsImporters && !/^importers:[ \t]*(?:\{\})?[ \t]*\r?$/m.test(project)) {
    throw new UnreadableManifest(`${file}: no readable project importers`)
  }
  const importers = parsePnpmImporters(project)
  const graph = new Map()
  for (const document of documents) parsePnpmGraph(document, graph)
  return {
    graph,
    covers: (workspace) => importers.has(workspace),
    resolve: (workspace, name) => importers.get(workspace)?.get(name),
  }
}

function isRecord(value) {
  return value !== null && typeof value === 'object' && !Array.isArray(value)
}

function parseNpmLock(file, text) {
  const lock = parseJsonFile(file, text)
  if (!isRecord(lock?.packages)) {
    throw new UnreadableManifest(`${file}: no readable npm packages table`)
  }
  const { packages } = lock
  const graph = new Map()
  for (const [key, value] of Object.entries(packages)) {
    if (!isRecord(value) || (value.name !== undefined && typeof value.name !== 'string') ||
        (value.version !== undefined && typeof value.version !== 'string')) {
      throw new UnreadableManifest(`${file}: invalid npm package entry`)
    }
    const installedName = key.match(/(?:^|\/)node_modules\/((?:@[^/]+\/)?[^/]+)$/)?.[1]
    if (installedName && typeof value.version === 'string') {
      addGraphVersion(graph, value.name ?? installedName, value.version)
    }
  }
  return {
    graph,
    covers: (workspace) => workspace === '.' || Object.hasOwn(packages, workspace),
    resolve(workspace, name) {
      // Resolve a dependency from the owning workspace's installed path,
      // including hoisted entries. Other packages may install another version.
      for (let dir = workspace; ; dir = path.posix.dirname(dir)) {
        const key = path.posix.join(dir, 'node_modules', name)
        if (Object.hasOwn(packages, key)) return packages[key].version
        if (dir === '.') return undefined
      }
    },
  }
}

function normalizeJsonc(file, text) {
  // Match strings before comments, replacing comments with whitespace so
  // adjacent tokens stay distinct. JSON.parse handles the remaining grammar.
  const string = /"(?:[^"\\]|\\[\s\S])*"/.source
  const comment = /\/\/[^\r\n]*|\/\*[\s\S]*?(?:\*\/|$)/.source
  const stripped = text.replace(new RegExp(`${string}|${comment}`, 'g'), (token) => {
    if (token.startsWith('"')) return token
    if (token.startsWith('/*') && (token.length < 4 || !token.endsWith('*/'))) {
      throw new UnreadableManifest(`${file}: unterminated JSONC comment`)
    }
    return ' '
  })
  const trailingComma = /,\s*(?=[}\]])/.source
  return stripped.replace(new RegExp(`${string}|${trailingComma}`, 'g'), (token, offset) => {
    if (!token.startsWith(',')) return token
    let previous = offset - 1
    while (previous >= 0 && /\s/.test(stripped[previous])) previous--
    return previous >= 0 && !'{[:,'.includes(stripped[previous]) ? '' : token
  })
}

function parseBunLock(file, text) {
  const lock = parseJsonFile(file, normalizeJsonc(file, text))
  if (![0, 1, 2, 3].includes(lock?.lockfileVersion) || !isRecord(lock.workspaces) ||
      !isRecord(lock.workspaces['']) || (lock.packages !== undefined && !isRecord(lock.packages))) {
    throw new UnreadableManifest(`${file}: invalid or unsupported Bun text lockfile`)
  }
  const { workspaces, packages = {} } = lock
  const installed = new Map()
  const graph = new Map()
  for (const [key, tuple] of Object.entries(packages)) {
    if (!Array.isArray(tuple) || typeof tuple[0] !== 'string') {
      throw new UnreadableManifest(`${file}: invalid Bun package entry`)
    }
    const match = tuple[0].match(/^((?:@[^/\s]+\/)?[^@\s/]+)@(\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)(?:\+[0-9A-Za-z.-]+)?$/)
    // Workspace, URL and local references can have no version in the lock.
    installed.set(key, match?.[2])
    if (match) addGraphVersion(graph, match[1], match[2])
  }
  for (const metadata of Object.values(workspaces)) {
    if (!isRecord(metadata) || (metadata.unresolved !== undefined && !Array.isArray(metadata.unresolved))) {
      throw new UnreadableManifest(`${file}: invalid Bun workspace entry`)
    }
  }
  return {
    graph,
    covers: (workspace) => Object.hasOwn(workspaces, workspace === '.' ? '' : workspace),
    resolve(workspace, name) {
      const metadata = workspaces[workspace === '.' ? '' : workspace]
      if (metadata.unresolved?.includes(name)) return undefined
      if (workspace !== '.' && typeof metadata.name === 'string') {
        const workspaceLink = `${metadata.name}@workspace:${workspace}`
        const prefix = packages[metadata.name]?.[0] === workspaceLink ? '' : './'
        const key = `${prefix}${metadata.name}/${name}`
        if (installed.has(key)) return installed.get(key)
      }
      return installed.get(name)
    },
  }
}

function resolveJsWorkspace(locks, workspace, packageManager) {
  const declared = String(packageManager ?? '').split('@')[0]
  const preference = JS_LOCK_MANAGERS.includes(declared) ? [declared] : JS_LOCK_MANAGERS
  for (let dir = workspace; ; dir = path.posix.dirname(dir)) {
    const importer = path.posix.relative(dir, workspace) || '.'
    for (const manager of preference) {
      const lock = locks.get(dir)?.get(manager)
      if (lock?.covers(importer)) return (name) => lock.resolve(importer, name)
    }
    // A lock beside the manifest makes this an independent install scope.
    if (dir === '.' || (dir === workspace && locks.has(dir))) return () => undefined
  }
}

function mergeGraph(target, ecosystem, source) {
  for (const [name, versions] of source) {
    const key = `${ecosystem}\0${name}`
    if (!target.has(key)) target.set(key, new Set())
    for (const version of versions instanceof Set ? versions : [versions]) target.get(key).add(version)
  }
}

function parsePythonLock(text) {
  const resolved = new Map()
  const blocks = text.split(/^\[\[package\]\]\s*$/m).slice(1)
  for (const block of blocks) {
    const name = block.match(/^name\s*=\s*['"]([^'"]+)['"]/m)?.[1]
    const version = block.match(/^version\s*=\s*['"]([^'"]+)['"]/m)?.[1]
    if (name && version) resolved.set(name.toLowerCase().replaceAll('_', '-'), version)
  }
  return resolved
}

function parsePepRequirement(value) {
  const match = value.trim().replace(/^['"]|['"],?$/g, '').match(/^([A-Za-z0-9_.-]+)(?:\[[^\]]+\])?\s*(.*)$/)
  if (!match) return null
  return { name: match[1].toLowerCase().replaceAll('_', '-'), range: match[2].trim() || '*' }
}

function parsePyproject(text) {
  const dependencies = []
  let section = ''
  let arrayBucket = null
  for (const raw of text.split(/\r?\n/)) {
    const line = raw.replace(/\s+#.*$/, '').trim()
    const sectionMatch = line.match(/^\[([^\]]+)\]$/)
    if (sectionMatch) {
      section = sectionMatch[1]
      arrayBucket = null
      continue
    }
    if (section === 'project' && /^dependencies\s*=\s*\[/.test(line)) {
      arrayBucket = 'dependencies'
      const rest = line.slice(line.indexOf('[') + 1)
      for (const part of rest.split(',')) {
        const parsed = parsePepRequirement(part.replace(/\]$/, ''))
        if (parsed) dependencies.push({ ...parsed, bucket: 'dependencies' })
      }
      if (line.includes(']')) arrayBucket = null
      continue
    }
    if (arrayBucket) {
      for (const part of line.split(',')) {
        const parsed = parsePepRequirement(part.replace(/\]$/, ''))
        if (parsed) dependencies.push({ ...parsed, bucket: arrayBucket })
      }
      if (line.includes(']')) arrayBucket = null
      continue
    }
  }
  return dependencies
}

// A manifest or lockfile that cannot be parsed leaves the project without a
// verdict: evaluating the rest of its tree would report a partial graph as clean.
class UnreadableManifest extends Error {}

function parseJsonFile(file, text) {
  try {
    return JSON.parse(text)
  } catch {
    throw new UnreadableManifest(`${file}: invalid JSON`)
  }
}

function collectProject(project, ref) {
  const source = new ProjectSource(project.root, ref)
  const files = source.listFiles()
  const records = []
  const warnings = []
  const resolvedGraph = new Map()
  const jsLocks = new Map()
  for (const file of files) {
    const format = JS_LOCKFILES.get(path.posix.basename(file))
    if (!format) continue
    const lock = format.parse(file, source.readLock(file))
    const dir = path.posix.dirname(file)
    if (!jsLocks.has(dir)) jsLocks.set(dir, new Map())
    jsLocks.get(dir).set(format.manager, lock)
    mergeGraph(resolvedGraph, 'npm', lock.graph)
  }

  for (const manifestPath of files.filter((file) => file.endsWith('package.json'))) {
    const manifest = parseJsonFile(manifestPath, source.read(manifestPath))
    const workspace = path.posix.dirname(manifestPath)
    const resolve = resolveJsWorkspace(jsLocks, workspace, manifest.packageManager)
    for (const bucket of ['dependencies', 'devDependencies', 'optionalDependencies', 'peerDependencies']) {
      for (const [name, range] of Object.entries(manifest[bucket] ?? {})) {
        if (String(range).startsWith('workspace:')) continue
        const peer = bucket === 'peerDependencies'
        // No lock entry means no resolved version: the declared range is not a
        // resolution, and reporting it as one hid unlocked trees as drift values.
        const resolved = peer ? null : resolve(name) ?? null
        records.push({ project: project.name, workspace, ecosystem: 'npm', name, range: String(range), bucket, peer, resolved })
      }
    }
  }

  const pythonLocks = files.filter((file) => /(^|\/)uv\.lock$/.test(file))
  const pythonResolvedByDir = new Map()
  for (const lockPath of pythonLocks) {
    const lockText = source.read(lockPath)
    if (!/^version\s*=/m.test(lockText)) throw new UnreadableManifest(`${lockPath}: no version header`)
    const parsed = parsePythonLock(lockText)
    pythonResolvedByDir.set(path.posix.dirname(lockPath), parsed)
    mergeGraph(resolvedGraph, 'pypi', parsed)
  }
  for (const manifestPath of files.filter((file) => file.endsWith('pyproject.toml'))) {
    const workspace = path.posix.dirname(manifestPath) === '.' ? '.' : path.posix.dirname(manifestPath)
    const resolvedMap = pythonResolvedByDir.get(workspace) ?? pythonResolvedByDir.get('.') ?? new Map()
    for (const dependency of parsePyproject(source.read(manifestPath))) {
      records.push({ project: project.name, workspace, ecosystem: 'pypi', peer: false, resolved: resolvedMap.get(dependency.name) ?? null, ...dependency })
    }
  }

  const hasRootManifest = files.includes('package.json')
  const rootManifest = hasRootManifest ? parseJsonFile('package.json', source.read('package.json')) : {}
  const pinFile = (file) => source.read(file)?.trim().replace(/^v/, '') || null
  const toolVersionsNode = source.read('.tool-versions')?.match(/^\s*(?:nodejs|node)\s+v?(\S+)/m)?.[1] ?? null
  const nodePin = pinFile('.nvmrc') ?? pinFile('.node-version') ?? toolVersionsNode
  // A tree with no root package.json and no node pin is not a node project at
  // its root; the node lane does not apply to it.
  const notApplicableToolchains = !hasRootManifest && !nodePin ? ['node'] : []
  const toolchains = {
    node: nodePin ?? cleanVersion(rootManifest.engines?.node),
    pnpm: String(rootManifest.packageManager ?? '').startsWith('pnpm@') ? String(rootManifest.packageManager).slice(5) : null,
    npm: String(rootManifest.packageManager ?? '').startsWith('npm@') ? String(rootManifest.packageManager).slice(4) : null,
  }
  return { ...project, records, resolvedGraph, toolchains, notApplicableToolchains, warnings }
}

function validateBaselineShape(baseline) {
  const errors = []
  if (baseline.schema_version !== 1) errors.push('baseline schema_version must be 1')
  if (!Array.isArray(baseline.packages)) errors.push('baseline packages must be an array')
  if (!Array.isArray(baseline.toolchains)) errors.push('baseline toolchains must be an array')
  if (!Array.isArray(baseline.security_floors)) errors.push('baseline security_floors must be an array')
  if (!Array.isArray(baseline.exceptions)) errors.push('baseline exceptions must be an array')
  const ids = new Set()
  for (const exception of baseline.exceptions ?? []) {
    for (const field of ['id', 'project', 'workspace', 'reason', 'owner', 'replacement_condition', 'expires_on']) {
      if (!exception[field]) errors.push(`exception ${exception.id ?? '(unknown)'} missing ${field}`)
    }
    if (ids.has(exception.id)) errors.push(`duplicate exception id ${exception.id}`)
    ids.add(exception.id)
    if (!/^\d{4}-\d{2}-\d{2}$/.test(exception.expires_on ?? '')) errors.push(`exception ${exception.id} has invalid expires_on`)
  }
  return errors
}

function exceptionFor(baseline, record, today) {
  return (baseline.exceptions ?? []).find((exception) => {
    if (exception.project !== record.project) return false
    if (exception.workspace !== '*' && exception.workspace !== record.workspace) return false
    if (exception.ecosystem && exception.ecosystem !== record.ecosystem) return false
    if (exception.package && exception.package !== record.name) return false
    return exception.expires_on >= today
  })
}

function laneFor(entry, project, workspace) {
  const matching = entry.lanes.filter((lane) => {
    const projects = lane.projects ?? ['*']
    const workspaces = lane.workspaces ?? ['*']
    return (projects.includes('*') || projects.includes(project)) && (workspaces.includes('*') || workspaces.includes(workspace))
  })
  return matching.sort((a, b) => {
    const specificity = (lane) => (lane.projects?.includes(project) ? 2 : 0) + (lane.workspaces?.includes(workspace) ? 1 : 0)
    return specificity(b) - specificity(a)
  })[0]
}

function checkBaseline(baseline, projects, today, registeredNames) {
  const errors = validateBaselineShape(baseline)
  const findings = []
  const info = []
  const evaluatedNames = new Set(projects.map((project) => project.name))
  const unregistered = new Map()
  const allRecords = projects.flatMap((project) => project.records)
  const shared = new Map()
  for (const record of allRecords) {
    const key = `${record.ecosystem}\0${record.name}`
    if (!shared.has(key)) shared.set(key, new Set())
    shared.get(key).add(record.project)
  }
  const baselineKeys = new Set((baseline.packages ?? []).map((entry) => `${entry.ecosystem}\0${entry.name}`))
  for (const [key, projectNames] of shared) {
    if (projectNames.size >= baseline.policy.shared_project_minimum && !baselineKeys.has(key)) {
      const [ecosystem, name] = key.split('\0')
      findings.push({ severity: 'error', type: 'unbaselined-shared-dependency', ecosystem, package: name, projects: [...projectNames].sort() })
    }
  }
  for (const exception of baseline.exceptions ?? []) {
    if (exception.expires_on < today) findings.push({ severity: 'error', type: 'expired-exception', exception: exception.id, expired_on: exception.expires_on })
  }
  for (const floor of baseline.security_floors ?? []) {
    for (const project of projects) {
      if (floor.projects && !floor.projects.includes('*') && !floor.projects.includes(project.name)) continue
      const versions = project.resolvedGraph.get(`${floor.ecosystem}\0${floor.name}`) ?? new Set()
      if (floor.forbidden && versions.size > 0) {
        findings.push({ severity: 'error', type: 'forbidden-package', project: project.name, ecosystem: floor.ecosystem, package: floor.name, versions: [...versions].sort(compareVersions) })
        continue
      }
      for (const version of versions) {
        const current = semverParts(version)
        if (!current) continue
        const branch = floor.branches?.length === 1
          ? floor.branches[0]
          : floor.branches?.find((candidate) => candidate.major === current.major)
        if (branch && compareVersions(version, branch.minimum) < 0) {
          findings.push({ severity: 'error', type: 'security-floor', project: project.name, ecosystem: floor.ecosystem, package: floor.name, resolved: version, minimum: branch.minimum })
        }
      }
    }
  }
  for (const entry of baseline.packages ?? []) {
    for (const record of allRecords.filter((candidate) => candidate.ecosystem === entry.ecosystem && candidate.name === entry.name)) {
      const lane = laneFor(entry, record.project, record.workspace)
      if (!lane) continue
      if (exceptionFor(baseline, record, today)) continue
      if (record.peer) {
        if (!rangeAllows(record.range, lane.version)) findings.push({ severity: 'error', type: 'peer-range-incompatible', project: record.project, workspace: record.workspace, ecosystem: record.ecosystem, package: record.name, declared: record.range, expected: lane.version, lane: lane.id })
      } else if (!record.resolved) {
        findings.push({ severity: 'error', type: 'unresolved-direct-dependency', project: record.project, workspace: record.workspace, ecosystem: record.ecosystem, package: record.name, declared: record.range, expected: lane.version, lane: lane.id })
      } else if (record.resolved !== lane.version) {
        findings.push({ severity: 'error', type: 'version-drift', project: record.project, workspace: record.workspace, ecosystem: record.ecosystem, package: record.name, resolved: record.resolved, expected: lane.version, lane: lane.id })
      }
    }
    for (const lane of entry.lanes.filter((candidate) => candidate.required)) {
      // A "*" lane requires the dependency of every evaluated project that no
      // other lane of this package names explicitly.
      const claimedElsewhere = new Set(entry.lanes.filter((other) => other !== lane).flatMap((other) => other.projects ?? []))
      const required = new Set(lane.projects.filter((name) => name !== '*'))
      if (lane.projects.includes('*')) {
        for (const name of evaluatedNames) if (!claimedElsewhere.has(name)) required.add(name)
      }
      for (const projectName of required) {
        // Only projects this run evaluated can be missing a dependency. A lane
        // project absent from the local registry is a baseline note, not drift.
        if (!evaluatedNames.has(projectName)) {
          if (!registeredNames.has(projectName)) {
            if (!unregistered.has(projectName)) unregistered.set(projectName, [])
            unregistered.get(projectName).push(`${entry.ecosystem}:${entry.name}#${lane.id}`)
          }
          continue
        }
        const present = allRecords.some((record) => record.project === projectName && record.ecosystem === entry.ecosystem && record.name === entry.name && !record.peer)
        if (!present) findings.push({ severity: 'error', type: 'missing-required-dependency', project: projectName, ecosystem: entry.ecosystem, package: entry.name, expected: lane.version, lane: lane.id })
      }
    }
  }
  for (const entry of baseline.toolchains ?? []) {
    for (const project of projects) {
      const lane = laneFor(entry, project.name, '.')
      if (!lane) continue
      if (project.notApplicableToolchains.includes(entry.name)) continue
      const current = project.toolchains[entry.name]
      const excepted = exceptionFor(baseline, { project: project.name, workspace: '.', ecosystem: 'toolchain', name: entry.name }, today)
      if (excepted) continue
      if (!current) findings.push({ severity: 'error', type: 'missing-toolchain-pin', project: project.name, toolchain: entry.name, expected: lane.version, lane: lane.id })
      else if ((lane.match === 'major' ? current.split('.')[0] : current) !== (lane.match === 'major' ? lane.version.split('.')[0] : lane.version)) {
        findings.push({ severity: 'error', type: 'toolchain-drift', project: project.name, toolchain: entry.name, current, expected: lane.version, lane: lane.id })
      }
    }
  }
  for (const [project, lanes] of unregistered) {
    info.push({ severity: 'info', type: 'unregistered-baseline-project', project, lanes })
  }
  return { errors, findings, info }
}

function snapshotBaseline(seed, projects) {
  const groups = new Map()
  for (const record of projects.flatMap((project) => project.records).filter((record) => !record.peer)) {
    const key = `${record.ecosystem}\0${record.name}`
    if (!groups.has(key)) groups.set(key, [])
    groups.get(key).push(record)
  }
  const seeded = new Map((seed.packages ?? []).map((entry) => [`${entry.ecosystem}\0${entry.name}`, entry]))
  const packages = []
  for (const [key, records] of groups) {
    const projectNames = [...new Set(records.map((record) => record.project))].sort()
    if (projectNames.length < seed.policy.shared_project_minimum && !seeded.has(key)) continue
    const [ecosystem, name] = key.split('\0')
    const existing = seeded.get(key)
    const highest = records.map((record) => record.resolved).filter(Boolean).sort(compareVersions).at(-1)
    if (!highest && !existing) continue
    packages.push(existing ?? { ecosystem, name, lanes: [{ id: 'default', version: highest, projects: projectNames }] })
  }
  for (const [key, entry] of seeded) {
    if (!groups.has(key)) packages.push(entry)
  }
  packages.sort((a, b) => `${a.ecosystem}:${a.name}`.localeCompare(`${b.ecosystem}:${b.name}`))
  return { ...seed, generated_at: new Date().toISOString(), source_ref: seed.source_ref ?? 'origin/main', packages }
}

function validateLedger(ledger, today) {
  const errors = []
  if (ledger.schema_version !== 1) errors.push('ledger schema_version must be 1')
  if (!Array.isArray(ledger.findings)) errors.push('ledger findings must be an array')
  const ids = new Set()
  for (const finding of ledger.findings ?? []) {
    if (!finding.id) errors.push('finding missing id')
    if (ids.has(finding.id)) errors.push(`duplicate finding id ${finding.id}`)
    ids.add(finding.id)
    if (!['open', ...TERMINAL_DISPOSITIONS].includes(finding.disposition)) errors.push(`${finding.id}: invalid disposition ${finding.disposition}`)
    if (finding.disposition !== 'open' && !(finding.evidence?.length > 0)) errors.push(`${finding.id}: terminal disposition requires evidence`)
    if (['accepted-risk', 'compatibility-exception', 'manual-gated'].includes(finding.disposition)) {
      for (const field of ['owner', 'expires_on', 'replacement_condition']) if (!finding[field]) errors.push(`${finding.id}: ${finding.disposition} requires ${field}`)
      if (finding.expires_on && finding.expires_on < today) errors.push(`${finding.id}: disposition expired on ${finding.expires_on}`)
    }
  }
  return errors
}
function parseCurrencyAuditRows(reportPath) {
  const rows = []
  let section = null
  for (const line of fs.readFileSync(reportPath, 'utf8').split(/\r?\n/)) {
    if (line.startsWith('### Full runtime-direct drift list')) {
      section = 'runtime'
      continue
    }
    if (line.startsWith('### Dev-direct major-behind detail')) {
      section = 'dev'
      continue
    }
    if (line.startsWith('#')) section = null
    if (!section || !line.startsWith('|')) continue
    const cells = line.split('|').slice(1, -1).map((cell) => cell.trim())
    if (cells[0] === 'Project' || cells.every((cell) => /^-+$/.test(cell))) continue
    if (section === 'runtime') {
      if (cells.length === 7 && /(?:major|minor)-behind/.test(cells[5])) rows.push(['runtime', ...cells.slice(0, 6)])
    } else if (cells.length === 5) {
      rows.push(['dev', cells[0], '.', cells[1], cells[2], cells[3], 'major-behind'])
    }
  }
  return rows
}

function validateCurrencyLedgerCoverage(ledger, reportPath) {
  const errors = []
  const source = `audits/${path.basename(reportPath)}`
  const expected = new Set(parseCurrencyAuditRows(reportPath).map((row) => JSON.stringify(row)))
  const covered = new Map()
  let entries = 0
  for (const finding of ledger.findings ?? []) {
    if (finding.source !== source || finding.category !== 'dependency-currency') continue
    entries += 1
    let summary
    try {
      summary = JSON.parse(finding.summary)
    } catch {
      errors.push(`${finding.id}: dependency-currency summary must be JSON`)
      continue
    }
    if (!Array.isArray(summary.audit_rows)) {
      errors.push(`${finding.id}: dependency-currency summary requires audit_rows`)
      continue
    }
    if (!['fixed', 'accepted-risk', 'compatibility-exception'].includes(finding.disposition)) {
      errors.push(`${finding.id}: dependency-currency disposition must be fixed, accepted-risk, or compatibility-exception`)
    }
    if (finding.disposition === 'fixed' && !finding.evidence?.some((evidence) => evidence.kind === 'commit')) {
      errors.push(`${finding.id}: fixed dependency-currency disposition requires commit evidence`)
    }
    if (finding.disposition !== 'fixed') {
      for (const field of ['owner', 'expires_on', 'replacement_condition']) {
        if (!finding[field]) errors.push(`${finding.id}: non-fixed dependency-currency disposition requires ${field}`)
      }
    }
    for (const row of summary.audit_rows) {
      if (!Array.isArray(row) || !row.every((cell) => typeof cell === 'string')) {
        errors.push(`${finding.id}: invalid dependency-currency audit row`)
        continue
      }
      const key = JSON.stringify(row)
      if (!expected.has(key)) {
        errors.push(`${finding.id}: audit row is not in ${path.basename(reportPath)}`)
      } else if (covered.has(key)) {
        errors.push(`${finding.id}: duplicate coverage for ${key} (also ${covered.get(key)})`)
      } else {
        covered.set(key, finding.id)
      }
    }
  }
  if (entries === 0) errors.push(`dependency-currency ledger has no entries for ${source}`)
  return errors
}


function reportUnavailable(unavailable) {
  for (const row of unavailable) {
    const root = row.root ?? '(no recorded worktree root)'
    // An identity_error row is a registry state error, not a merely absent root.
    const label = row.availability === REGISTRY_STATE_AVAILABILITY ? 'STATE-ERROR' : 'UNAVAILABLE'
    console.error(`${label} ${row.fleet}/${row.project}: ${root} (${row.kind ?? 'unknown'})`)
  }
}

// MACHINE-OUTPUT PARITY. A JSON run suppresses the stderr row reports, so a
// `--project P --json` run over a healthy P whose sibling row is drifted used to
// exit 4 while emitting a payload that named nothing wrong — the exit class said
// "corrupt registry" and the only machine-readable artifact said "clean". The
// `state_errors` field carries exactly the rows that raised the class, whether
// or not the selector included them, so a consumer reading the JSON alone can
// attribute the exit. `unavailable` keeps its meaning: rows inside the selection
// that were not eligible.
function renderFindings(result, projects, unavailable, stateErrors, incomplete, registryNotes, json) {
  const payload = {
    projects: projects.map((project) => ({
      name: project.name,
      fleet: project.fleet,
      root: project.root,
      checkout_id: project.checkout_id,
      worktree_id: project.worktree_id,
      commit: project.commit ?? null,
      collapsed_rows: project.collapsed_rows ?? [],
      not_applicable_toolchains: project.notApplicableToolchains,
      warnings: project.warnings,
    })),
    unavailable,
    state_errors: stateErrors,
    incomplete,
    ...result,
    info: [...registryNotes, ...result.info],
  }
  if (json) console.log(JSON.stringify(payload, null, 2))
  else {
    for (const error of result.errors) console.error(`ERROR schema: ${error}`)
    for (const finding of result.findings) console.error(`ERROR ${finding.type}: ${JSON.stringify(finding)}`)
    for (const project of projects) for (const warning of project.warnings) console.error(`WARNING ${project.fleet}/${project.name}: ${warning}`)
    for (const note of result.info) console.error(`INFO ${note.type}: ${JSON.stringify(note)}`)
    console.log(`fleet dependency check: ${result.findings.length} finding(s), ${result.errors.length} schema error(s), ${incomplete.length} incomplete row(s), ${projects.length} evaluated worktree(s)`)
  }
}

function reportIncomplete(incomplete) {
  for (const row of incomplete) console.error(`INCOMPLETE ${row.fleet}/${row.project}: ${row.root} (${row.reason})`)
}

function usage() {
  console.log(`Usage: fleet-dependencies.mjs <check|snapshot|apply|ledger-check|ledger-sync> [options]

  check        Validate fetched project refs against dependency-baseline.json
  snapshot     Merge shared dependencies discovered from refs into a seed baseline
  apply        Print exact manifest changes required for one project (no writes)
  ledger-check Validate terminal evidence and expiry in the remediation ledger
  ledger-sync  Add current baseline drift and audit appendix rows to the ledger

Public clones ship empty, schema-valid baseline and ledger shells. Register local
worktrees, then use snapshot --ref worktree --output <path> to seed your own
shared-package baseline. Tracked registry and blacklist Markdown are not inputs.

Options: --baseline PATH --ledger PATH --home PATH --fleet NAME
         --ref REF|worktree --project ID --output PATH --json --fetch
         --snapshot PATH (check/apply only: materialized listing beside a ready manifest.json)
         --vulnerability-report PATH`)
}

function slug(value) {
  return String(value).toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '').slice(0, 96)
}

function ledgerFindingFromBaseline(finding) {
  const identity = [finding.type, finding.project ?? 'fleet', finding.workspace ?? '.', finding.ecosystem ?? 'toolchain', finding.package ?? finding.toolchain ?? finding.exception ?? 'policy', finding.resolved ?? finding.current ?? finding.expected ?? finding.expired_on ?? 'missing']
  return {
    id: `baseline-${slug(identity.join('-'))}`,
    source: 'dependency-baseline.json',
    project: finding.project ?? 'trellis-instance',
    workspace: finding.workspace ?? '.',
    category: finding.type,
    summary: JSON.stringify(finding),
    severity: finding.type === 'security-floor' || finding.type === 'forbidden-package' ? 'high' : 'warning',
    disposition: 'open',
    evidence: [],
  }
}

function vulnerabilityRows(reportPath) {
  if (!reportPath) return []
  const text = fs.readFileSync(reportPath, 'utf8')
  const rows = []
  for (const line of text.split(/\r?\n/)) {
    if (!line.startsWith('|')) continue
    const cells = line.split('|').slice(1, -1).map((cell) => cell.trim())
    if (cells.length < 8 || cells[0] === 'Project' || cells.every((cell) => /^-+$/.test(cell))) continue
    const [project, workspace, advisory, packageName, installed, fixed, severity, direct] = cells
    const normalizedSeverity = severity.toLowerCase()
    if (!['critical', 'high', 'moderate', 'low'].includes(normalizedSeverity)) continue
    rows.push({
      id: `vuln-${slug([project, workspace, advisory, packageName, installed].join('-'))}`,
      source: path.basename(reportPath),
      project,
      workspace,
      category: 'dependency-vulnerability',
      summary: `${advisory}: ${packageName} ${installed}; fixed ${fixed}; ${direct}`,
      severity: normalizedSeverity,
      disposition: 'open',
      evidence: [],
    })
  }
  return rows
}

function syncLedger(ledger, baselineResult, reportPath) {
  const byId = new Map((ledger.findings ?? []).map((finding) => [finding.id, finding]))
  const additions = [
    ...baselineResult.findings.map(ledgerFindingFromBaseline),
    ...vulnerabilityRows(reportPath),
  ]
  for (const finding of additions) if (!byId.has(finding.id)) byId.set(finding.id, finding)
  return { ...ledger, findings: [...byId.values()].sort((a, b) => a.id.localeCompare(b.id)) }
}

const args = parseArgs(process.argv)
if (args.command === 'help') {
  usage()
  process.exit(0)
}
const baselinePath = path.resolve(args.baseline ?? path.join(ROOT, 'dependency-baseline.json'))
const ledgerPath = path.resolve(args.ledger ?? path.join(ROOT, 'audits/fleet-remediation-ledger.json'))
const today = args.today ?? new Date().toISOString().slice(0, 10)

if (args.command === 'ledger-check') {
  const ledger = readJson(ledgerPath)
  const errors = validateLedger(ledger, today)
  if (args.currency_report) errors.push(...validateCurrencyLedgerCoverage(ledger, path.resolve(args.currency_report)))
  if (args.json) console.log(JSON.stringify({ errors }, null, 2))
  else console.log(errors.length ? errors.join('\n') : 'fleet remediation ledger: valid')
  process.exit(errors.length ? 1 : 0)
}

if (!['check', 'snapshot', 'apply', 'ledger-sync'].includes(args.command)) {
  usage()
  fail(`unknown command: ${args.command}`)
}
// A pinned registry listing is read-only evidence for checks; a baseline or
// ledger written from it would outlive the materialization it came from.
if (args.snapshot && ['snapshot', 'ledger-sync'].includes(args.command)) {
  fail(`--snapshot is only accepted by check and apply; ${args.command} writes an artifact and must read the live registry`)
}

const selection = resolveRegistrySelection(args)
const registrySnapshot = args.snapshot ? readRegistrySnapshot(path.resolve(args.snapshot), selection) : listLocalRegistry(selection)
const { projects: registryProjects, unavailable, stateErrors, outsideSelection, registeredNames } = localRegistryProjects(registrySnapshot, selection, args.project)
if (outsideSelection.length > 0 && !args.json) reportOutsideSelection(outsideSelection)
const registryNotes = outsideSelection.map((row) => ({ severity: 'info', type: 'registry-state-outside-selection', ...row }))
if (unavailable.length > 0 && !args.json) reportUnavailable(unavailable)
// Selected rows that failed registry identity validation are reported and
// skipped, but they still raise the final exit class; every other row is
// evaluated normally. Rows already printed as part of the selection are not
// printed twice.
const unreportedStateErrors = stateErrors.filter(
  (row) => !unavailable.some((seen) => seen.project === row.project && seen.root === row.root),
)
if (unreportedStateErrors.length > 0 && !args.json) reportUnavailable(unreportedStateErrors)
const registryStateErrors = stateErrors.length
let incomplete = []
// An incomplete project has no verdict, so the run is never clean while one exists.
const findingsExit = (found) => (registryStateErrors > 0 ? REGISTRY_STATE_EXIT : (found || incomplete.length > 0 ? 1 : 0))
// The artifact-writing commands used to end in a hard `process.exit(0)`, which
// bypassed `findingsExit` and made a class-4 registry state error vanish at
// exactly the point where it gets PERSISTED: a baseline or ledger derived from a
// registry whose rows failed identity validation freezes that corruption into
// the file every later run compares against. Refuse to produce the artifact at
// all — to a file or to stdout — and exit 4, the same class the non-writing
// commands already carry.
function refuseOnRegistryState(artifact) {
  if (registryStateErrors === 0) return
  // Non-JSON runs already printed these rows; JSON runs suppressed them, and a
  // refusal that names no row is unactionable.
  if (args.json) reportUnavailable(stateErrors)
  fail(
    `refusing to write ${artifact} from a local registry with ${registryStateErrors} identity-validation failure(s); resolve the STATE-ERROR rows and re-run`,
    REGISTRY_STATE_EXIT,
  )
}
if (args.fetch && args.ref === 'worktree') fail('--fetch cannot be combined with --ref worktree')
// --fetch refreshes exactly the remote-tracking ref it then evaluates.
if (args.fetch && !/^origin\/[^\s:^~]+$/.test(args.ref)) fail(`--fetch requires an origin/<branch> ref; ${args.ref} has no origin branch to refresh`)
const selected = selectEvaluationRows(registryProjects, args.ref, args.fetch)
incomplete = selected.incomplete
const projects = selected.projects.flatMap((project) => {
  try {
    return [collectProject(project, project.commit ?? args.ref)]
  } catch (error) {
    if (!(error instanceof UnreadableManifest)) throw error
    for (const row of [project, ...(project.collapsed_rows ?? [])]) {
      incomplete.push({ project: project.name, fleet: project.fleet, root: row.root, reason: `unreadable dependency manifest: ${error.message}` })
    }
    return []
  }
})
if (incomplete.length > 0 && !args.json) reportIncomplete(incomplete)
const warned = projects.some((project) => project.warnings.length > 0)
const baseline = readJson(baselinePath)

// The artifact is still written from the projects that resolved, but the exit
// class says it was derived from a partial roster.
function warnPartialArtifact(artifact) {
  if (incomplete.length === 0) return
  if (args.json) reportIncomplete(incomplete)
  console.error(`${artifact} derived without ${incomplete.length} incomplete row(s); exit 1 marks it partial`)
}

if (args.command === 'snapshot') {
  refuseOnRegistryState('a dependency baseline')
  const snapshot = snapshotBaseline(baseline, projects)
  const output = `${JSON.stringify(snapshot, null, 2)}\n`
  if (args.output) fs.writeFileSync(path.resolve(args.output), output)
  else process.stdout.write(output)
  warnPartialArtifact('dependency baseline')
  process.exit(findingsExit(false))
}

const result = checkBaseline(baseline, projects, today, registeredNames)
if (args.command === 'ledger-sync') {
  refuseOnRegistryState('a remediation ledger')
  const ledger = syncLedger(readJson(ledgerPath), result, args.vulnerability_report ? path.resolve(args.vulnerability_report) : null)
  const output = `${JSON.stringify(ledger, null, 2)}\n`
  if (args.output) fs.writeFileSync(path.resolve(args.output), output)
  else process.stdout.write(output)
  warnPartialArtifact('remediation ledger')
  process.exit(findingsExit(false))
}
if (args.command === 'apply') {
  const drifts = result.findings.filter((finding) => ['version-drift', 'missing-toolchain-pin', 'toolchain-drift'].includes(finding.type))
  if (args.json) console.log(JSON.stringify({ project: args.project ?? null, unavailable, state_errors: stateErrors, incomplete, info: [...registryNotes, ...result.info], changes: drifts }, null, 2))
  else {
    console.log('Read-only apply plan; update manifests, regenerate the authoritative lock, then run `trellis deps check`.')
    for (const drift of drifts) console.log(`${drift.project} ${drift.workspace ?? '.'}: ${drift.package ?? drift.toolchain} ${drift.resolved ?? drift.current ?? '(missing)'} -> ${drift.expected} [${drift.lane}]`)
  }
  process.exit(findingsExit(drifts.length > 0 || warned))
}

renderFindings(result, projects, unavailable, stateErrors, incomplete, registryNotes, args.json)
process.exit(findingsExit(result.errors.length > 0 || result.findings.length > 0 || warned))
