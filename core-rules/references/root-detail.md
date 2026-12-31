# Parent rules: on-demand detail

The always-loaded root (`core-rules/AGENTS.md`) points here. Read the section that matches the task. Rules enter and leave this file under `core-rules/references/rule-governance.md`; the 1.7.0 deletions are recorded in `audits/2026-12-11-rule-prune.md`.

## Planning

- When asked to plan, output only the plan. No code until explicit approval.
- When given a plan, follow it exactly. If a real problem appears, say so in one sentence — then wait if the next step is hard to undo, or proceed and log it (`core-rules/autonomy.md`).
- For non-trivial features, resolve implementation, UX, and tradeoffs before coding. Use context and existing authorization first; ask focused questions only for consequential choices still open.
- Don't hide confusion: when interpretations would materially change the work, surface the choice; resolve routine ambiguity yourself.
- Before coding, frame each task as a verifiable goal: bug → reproducing test fails then passes; refactor → tests green before and after; new behavior → explicit acceptance check per step.

## Code quality

- Default to surgical scope: touch only what the task requires and match existing style. Fix structural rot that blocks the task; record other adjacent findings for follow-up unless the user scoped them in. Create a separate user-owned task only when requested.
- No single-use abstractions; three similar lines beat a premature factory.
- When codebase patterns contradict, pick one (recency or test coverage), justify it, and flag the loser for cleanup — don't blend or "average" them.
- Write code like its neighbors: match comment density, naming, and idiom.
- Commit messages follow the same rule: terse, human voice, no `Co-authored-by: Claude` or `🤖 Generated with Claude Code` footers.
- Don't build for imaginary scenarios; simple, correct beats elaborate speculation.
- No speculative defensive code: no error handling, fallbacks, or validation for impossible cases — trust internal callers/framework guarantees; validate only at system boundaries (user input, external APIs).
- A fallback must be distinguishable from success: when a default, fixture, cached value, or unfiltered result stands in for real data, expose a distinct status, null, or logged degradation — never present it as measured.
- Retriable async work isn't processed until the durable side effect succeeds; use claim/commit state and a domain idempotency backstop for handlers, webhooks, worker handoffs, and callbacks.
- Evidence doctrine: no escape-hatch contract types or unjustified casts; parse at boundaries — `core-rules/references/anti-slop.md`.

## Context management

- Context budget: mostly cached-per-type tool schemas — `core-rules/references/delegation.md`.
- Keep responsibility for scope, decisions, verification, and synthesis in the main loop. Delegate independent substantial units when supported by the host and useful for speed, context separation, or independent review; continue useful local work while they run.
- **Context trigger** for delegation: a wide investigation, an audit spanning subsystems, or a search of unpredictable breadth. Group related targets when they share context, respect available concurrency, and keep work inline when dispatch would cost more than the work — `core-rules/references/delegation.md`.
- **Fit trigger** for a worker route: sustained generation, bounded work with a pre-existing oracle, or review requiring a context that did not author it. Apply it after the delegation decision above; a profile match alone does not justify dispatch overhead.
- On long runs, check progress against the goal at meaningful boundaries. Use a fresh reviewer where a separate judgment changes the decision. Keep required pre-merge review independent and tied to the exact revision.
- Multi-stage orchestration keeps planning, review, and synthesis on the orchestrator. Use Claude Workflow when the work depends on orchestrator context and Claude-family units dominate; use pi workflows/subagents for non-Anthropic quota or cross-family review. Operator-named routing wins over these defaults; otherwise the live role resolver decides. Profile and effort: `core-rules/references/model-routing.md`. Provider selections are authoritative: an empty or error-shaped delegated result is a non-result, never a clean finding — confirm the transcript or receipt, surface the lane failure, never silently substitute a provider. Work orders: `core-rules/references/delegation.md`.
- Compaction is a state-preservation event, not a budget event: the `save-context-log` hook fires on `PreCompact` and writes `context-log.md` — never author it by hand. Never stop, narrow scope, wrap up early, or propose a new session over context limits. Deliberate fresh window: commit, confirm `context-log.md`, continue from it. On noticed degradation prefer a fresh window over `/compact`. Resume: `core-rules/references/loops.md`.
- At session start the `session-context` hook injects the previous session's `context-log.md` — authoritative for where you were (branch, files touched, open todos, last decisions); read it before asking the user to re-explain (injected fields, path resolution: `core-rules/hooks.md`).

## Edit safety

- Before editing an existing file, read it this turn — `reread-guard` blocks unread files. Edit errors loudly on stale `old_string`, so no routine reread after editing.
- Before adding code in an unfamiliar area, read its immediate callers, public exports, and shared utilities it touches. If you can't explain the surrounding structure, ask.
- Never delete a file without verifying nothing references it.
- Code-asset pairing: when a code change has a non-code companion (a checked-in generated file, a scene/prefab reference, a fixture, a binding manifest, rendered media), update it in the same commit — typecheck/build/lint can't see the drift.

## Definition of done

- `stop-verify`, the turn-end check, is a hook the harness runs when the main turn ends. It runs typecheck and lint and leaves tests to the push gate, so run the tests your change needs. A subagent gets no turn-end check of its own. Where hooks are not loaded (OpenCode, or hooks off), run the project's lint and typecheck yourself and report that the turn-end check did not run.
- Open todos mean not done: complete `in_progress`/`pending` `TodoWrite` items or defer/abandon with a reason. The Stop hook enforces this.
- Live teammates mean not done. A named teammate you spawned is a held resource: engine-run workflow agents auto-terminate, named teammates do not — call `TaskStop` in the same turn that accepts, supersedes, fails, or abandons the work; never defer teardown, never originate `shutdown_request`. Naming, flat roster, teardown: `core-rules/references/delegation.md`.
- For UI-visible changes, verify visually: run the dev server, take a headless Playwright screenshot (fallback: computer-use), attach it — logically verified is not visually verified.
- For framework changes, verify built/runtime behavior, not source-level intent; config, rendering, generated types, bundling, CSS, and browser-security semantics can diverge after build.
- Before writing a test, name the observable failure. Drive the real unit through its public boundary; fake external dependencies, not the behavior under test. Assert the result a user or caller sees, not markup, class regexes or stub calls unless that exact interface is the contract. Would reversing the requirement fail it?

## Debugging

- Work from raw error data — don't guess; if a bug report has no output, ask. Never claim anything about code you haven't opened; if the user names a file, read it before answering.
- For any long-running process (dev server, test watcher, build, log tail), use the `monitor` tool — never `tail -f`, polling loops, or repeated Bash calls.
- Between rounds under the three-round cap, read the whole relevant section top-down, escalate effort within the model's cap (`high` for Opus and Fable; see `core-rules/references/model-routing.md`), name the assumption the evidence just falsified, and make the next attempt test a different one.
- Provider defaults, local config, and docs are hypotheses until probed in the target runtime. Before declaring a deploy or integration ready, verify actual region, image, environment, credentials, runtime binary, and protocol behavior; cloud provisioning also needs target-region capability and quota.

## Self-correction

- After any user correction, log the pattern to `gotchas.md` at the project root. Update an existing gotcha rather than appending a near-duplicate; delete one that proves wrong. A gotcha becomes rule text only through `core-rules/references/rule-governance.md`.
- When pointed to existing code, study it and match its patterns exactly.
- When testing your own output, do it as a first-time project user would.

## Advisor

When the `advisor` tool is available (auto-forwards full history; no parameters), prefer the strongest reasoning model offered. Call it when a second opinion would change your next move: before locking an interpretation expensive to unwind, when an approach stops converging, before declaring done on a long or unattended run. Skip short reactive turns where fresh tool output dictates the next action.

## Hooks

Two tiers — **fast-local** (every turn) and **heavy-gated** (wrap-up) — plus a **git-boundary** tier whose `pre-push` blocks direct push to `main`. Tier contents, per-hook names, harness paths, event wiring: `core-rules/hooks.md`.

## Skills

When a project is explicitly attached, release-owned skills are manifest-owned local leaves in the native Claude Code and Codex surfaces (pi shares the Codex `.agents` surface). Each skill's `SKILL.md` is its spec.

**Path-scoping (project-local skills only).** If a non-canonical skill carries a `scope.json` beside its `SKILL.md`, read it before auto-mentioning: auto-invoke only when the session cwd or the turn's changed files match a glob in `paths[]`. Explicit `/skill <name>` always works. Schema + rationale: `core-rules/inheritance.md` § "Skill path-scoping".

## Commands

When a project is explicitly attached, release-owned slash commands are manifest-owned local leaves in those same surfaces. Commands are explicit user invocations (`/<name> <args>`); skills are what the agent dispatches from context. The release-owned set is under `core-rules/commands/`. Reach for `/explore` before touching an unfamiliar subsystem — it maps one to a transient note in a read-only subagent.

## Project-local policy and records

- `.trellis.json` — the sole Trellis-controlled tracked project state; portable identity and policy only. Local attachment state is never added to it.
- `AGENTS.md` (`CLAUDE.md` accepted as legacy fallback) — project-specific rules only. No duplication of the parent layer. Target <5 KB.
- `gotchas.md` — lessons logged as they happen.
- `context-log.md` — written by the `save-context-log` hook at the project root, auto-injected at session start and after compaction. Never edit by hand (`core-rules/hooks.md`).

## Documentation

- Architecture decisions go in numbered, sequential ADRs (`docs/adr/NNNN-<slug>.md`: context, decision, consequences, status). Where a project already captures these in tech-spec docs, follow it.

## Control plane

Explicit attachment stores machine configuration, fleet inventory, immutable releases, ownership records, and recovery journals under private `TRELLIS_HOME` (default `~/.trellis`). Resolve a project's fleet and runtime from that local state through the installed `trellis` launcher — `registry list`, `doctor`, `show-config`, scoped with `--fleet`/`--project`. There is no tracked fleet inventory: the machine-local registry is the only membership authority, rebuildable from `.trellis.json` manifests plus operator-selected discovery roots. A failed row is reported, never deleted, repaired, or replaced by a guessed path; row classes and exit semantics: `engineering-process.md`. The source checkout is a management/publication checkout, never attached-runtime authority. Read `engineering-process.md` (operator process) and `docs/UPGRADING.md` (release transitions).

## Inheritance

Portable attachment, manifest-owned leaves, silent-drop handling, harness layout, local settings ownership, Git common-directory state, worktree diagnosis, and recovery: `core-rules/inheritance.md`. A raw contributor clone remains inert; attached projects resolve only through their verified immutable runtime anchor.
