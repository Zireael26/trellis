---
name: orchestrate
description: 'Harness-neutral playbook for multi-stage work that decomposes into independent units — fan-out, verify-heavy, decompose-then-synthesize, rank-the-best, or generate-then-filter. Use when a task is too large or too parallel for one linear pass. Capability-gated: if your harness exposes a tool that spawns and coordinates subagents, it runs a recipe (or scaffolds one); otherwise it degrades to running the same stages by hand. Carries the pattern catalog and the reusable recipe library.'
argument-hint: '[recipe name | "new" to scaffold from template | a task to decompose]'
---

# orchestrate

The playbook for work that is bigger than one linear pass: it **decomposes** the
task into independent units, **fans out** to do them, **adversarially verifies** the
results, and **synthesizes** a single answer. This SKILL.md is the durable, harness-
neutral **specification** of that discipline — the pattern catalog, the capability
gate, and each recipe's stages and verification criteria. The `.wf.js` files under
`recipes/` are **one implementation** of this spec (the implementation for a harness
that has a workflow-orchestration tool); they are not the spec. Authoritative rules
live in `engineering-process.md` and `CLAUDE.md` — when in doubt, those win.

Loaded identically whether surfaced from `.claude/skills/orchestrate/` or
`.agents/skills/orchestrate/`. Same SKILL.md, same `references/`, same `recipes/`.

## When to use

- A task decomposes into ≥2 coherent bounded units that can run independently,
  and the delegation triggers under *Context management* in `CLAUDE.md` are met —
  a wide investigation, an audit spanning subsystems, or a search of unpredictable
  breadth. A unit count is not itself a trigger, and neither is a target list.
- The work is verify-heavy: each unit produces something that must be independently
  checked (built, typechecked, reviewed) before it counts.
- You need to **rank** or **pick the best** of many candidates at a scale one
  context can't weigh fairly (tournament), or **generate many candidates and keep
  the good ones** by an explicit metric (generate-and-filter).
- The same fan-out-per-target → verify → verdict shape recurs across targets (e.g.
  a change applied to every registered project) and you want a parametric recipe
  rather than a bespoke one-shot script.

## When NOT to use

- A single, linear, surgical change. One unit, one pass — orchestration is pure
  overhead. Just make the change (with a receipt).
- Work that is trivially serial because each step's output is the next step's input.
  There's nothing to fan out; phase it instead (the max-7-files phasing bullet under
  *Planning* in `CLAUDE.md`).
- Crossing the merge boundary. Orchestrated agents **never merge** — they produce
  verdicts. Mergeability is the `process-gate` skill; merging is a human or main-loop
  decision, not an orchestrated subagent's.
- **Work you could finish yourself in a handful of tool calls.** Spawn count is a
  real cost, not a free parallelism win: dispatch, context transfer, and synthesis
  each cost more than the tool calls they replace on a small task. If one agent can
  do the unit, use one rather than several. And on a short run inside one context
  window, do not stand up a verifier subagent to check work you just did — verify
  it directly. The fresh-context verifier earns its cost on long or multi-window
  runs (the skeptical-evaluator gate below), not on a turn you can see the whole
  of. The axis is run length, not whether anyone is watching: a long attended run
  across several windows needs the fresh verifier as much as an overnight one.

## Capability gate + two-level graceful degrade

The gate keys on **capability, not harness identity**. The question is never "am I
Claude Code?" — it is *"does my harness expose a tool that spawns and coordinates
subagents?"* Check your own tool list and act accordingly. This is what lets the
skill self-activate for any harness the day it gains such a tool, with no Trellis
change, and self-deactivate where the tool is absent.

1. **Has a workflow-orchestration tool.** Run the relevant recipe's `.wf.js`
   directly, or author a new one from `recipes/template.wf.js`. The recipe encodes
   the decompose → fan-out → verify → synthesize stages and returns structured
   verdicts the caller acts on.
2. **No workflow tool, but can spawn subagents.** Execute the recipe's stages **by
   dispatching subagents**, following the spec in this SKILL.md and
   `recipes/MANIFEST.md`. The `.wf.js` doubles as a **readable spec**: its
   `export const meta` block (name, description, `phases:[{title, detail}]`) and its
   per-agent prompt strings are plain text — read them and dispatch with that prompt,
   collecting the same structured verdict by hand. Use whatever parallelism the
   harness actually supports: run a stage's independent units together, and serialize
   only where a declared dependency or the recipe's own wave cap says to. You lose the
   engine's barrier — hold the stage boundary yourself — but keep the full discipline.
3. **No subagents either.** Do the work **inline**, preserving the
   decompose → verify → synthesize discipline. Decompose the task on paper, do each
   unit, independently check each one, and synthesize — sequentially, in one context,
   but never collapsing verify into generate. Inline deterministic checks (build,
   typecheck, suite) are not independent model review: where a stage requires one and
   no independent reviewer can be dispatched, that requirement stays **unmet and
   visible** in the verdict. Reviewing your own diff in the producing context does not
   satisfy it.

This degrades at **both** levels: the spec is the same prose at every tier; only the
mechanism that carries it changes (engine → subagents → your own hands).

**Caller-resolved capability inputs.** Recipe bodies do not read project config.
The caller must resolve and pass `codexAvailable` for Codex-capable recipes and
caller-resolved `loopSafety` where a recipe inherits safety values. Omission is a
known safe degrade: those stages inherit the calling main loop exactly.

## Stage receipts and fail-closed gates

Workflow transport failure is represented as `null`: `parallel()` preserves the failed
thunk's array slot as null, and `pipeline()` nulls a failed item and skips its later
stages. A recipe must therefore decide stage success from declared identities and
receipts, never from the length of `results.filter(Boolean)`.

Every recipe carries the engine-compatible inline helper pair shown in
`recipes/template.wf.js`:

- `settle(id, run)` returns exactly one `{id, ok, value, error}` receipt. A throw,
  null value, or `CODEX_UNAVAILABLE` (literal or an object's `code`, `status`, or
  `error` marker) is `ok:false`; the declared id and result-array cardinality survive.
- `requireStage(stage, expectedIds, receipts, minSuccess)` requires one unique receipt
  for every expected id, emits one JSON `workflow_stage_gate` log with expected,
  successful, failed, missing, and unexpected ids plus counts, and throws when identity
  integrity fails or success is below `minSuccess`.
- Required stages pass `expectedIds.length`. An explicitly optional provider leg may
  pass `0`, but it still preserves/logs every failed identity. Provider substitution
  is never implicit: only an operator-declared fallback becomes a new required attempt;
  otherwise the selected lane's failed receipt fails the stage.
- Recipe-specific thunks validate the schema's identity field before returning a value.
  A verdict for the wrong or missing `id`, `target`, `project`, `unit`, or `repo` is
  null/failure, not another unit's success.
- Business verdict booleans do not define transport success. `green:false`,
  `ready:false`, `synced:false`, `real:false`, and a valid HOLD/refusal are successful
  receipts that the caller must see and act on.

Use no quorum unless the recipe declares one as product semantics and tests it. The
canonical recipes currently require every non-optional stage identity; explicitly
optional provider legs and presence probes are optional degradation only.

## Mutation waves, override receipts, and checkpoints

Canonical repo-writing recipes dispatch mutation/implementation units in engine-compatible
waves with a default `maxParallel` of **2**. `parallel(...)` remains truthful for bounded
read-only classification and verification panels; those calls do not pretend to consume a
mutation slot. One-shot still means one finite work-list pass, not one unbounded barrier.

A caller may request `args.maxParallel > 2` only when all four gates are present before the
first mutation dispatch:

1. explicit positive-integer `maxParallel`;
2. non-empty `parallelJustification`;
3. `args.runId` plus `pilotReceipt: { completed:true, recipe:<current recipe>,
   run_id:<same runId>, target_ids:[a,b], success_ids:[a,b],
   scope_fingerprint:<current task/scope> }`, where `[a,b]` is exactly the first two
   current mutation identities in order and both succeeded; and
4. a positive existing safety budget — the recipe's own `meta.safety.budget_ceiling_usd`
   or caller-resolved `args.loopSafety.budget_ceiling_usd` when the recipe inherits it.

Missing, stale, unrelated, reordered, duplicate, or malformed evidence throws before dispatch;
there is no silent clamp or inferred pilot. Pure read-only/judgment runs do not consume mutation
slots and therefore do not require mutation-override evidence. Before any mutation starts, the
recipe also rejects duplicate expected identities. After every successful
mutation wave, recipes emit a structured
`workflow_checkpoint` JSON log containing stage, one-based wave number, expected/successful
identities, receipt count, and `ok:true`. The checkpoint is emitted only after strict
`requireStage` validation. A null, throw, missing identity, duplicate identity, or failed
required receipt prevents the checkpoint and throws before the next wave starts. Results are
returned in original input order across waves. Optional provider and teardown semantics stay
as declared; checkpoints never turn an optional or failed receipt into success.

**Prefer async over blocking, and few long-lived agents over many short ones.**
Where the harness lets you dispatch and keep working, do that rather than blocking on
each return — and check in on a running agent instead of waiting on it. When several
subtasks share context, give them to **one agent that keeps that context across
them** rather than spawning a fresh agent per subtask: the re-read cost of a cold
agent usually exceeds the parallelism it buys, and a wave of short agents bottlenecks
on its slowest member. Intervene when an agent goes off track or is missing context;
do not re-dispatch around it. To hand an agent that already holds the context more
work, continue it (`SendMessage`; `hc send` for a pi agent) before spawning a
fresh one, and batch same-shape units into one agent's order. Each agent's `model`
and `effort` follow the Claude-family routing rule in
`core-rules/references/model-routing.md` (Opus high for consequential review/architecture, Opus medium for routine work and judgement fan-out, Haiku xhigh for bounded mechanical units). `references/speed-doctrine.md`
specializes this rule for the cross-harness case.

**Fan-out vehicle preference (teams-enabled harnesses).** When the harness offers
both a workflow-orchestration tool and named-teammate spawning, default fan-out
units to the **workflow tool** — its agents auto-terminate, and teammate panes can
spawn with project hooks silently dead. Spawn named teammates only when the operator
asks for visible interactive panes or long-lived roles; then hook liveness in the
teammate env is part of the unit's preflight. Evidence: 2026-07-09 probe, this
instance. Same-family helpers use native subagents and worktrees; hc stays for
cross-family and laptop work.

## Teammate teardown — synthesis includes cleanup

Engine-run workflow agents terminate themselves; named teammates do not. Whatever
tool spawned a teammate has a paired signal to end it — use that pair as the last
step of synthesis, after the teammate's output has passed the verify gate. The
fan-out is not complete while any teammate it spawned is still live (`core-rules/references/root-detail.md`
§ Definition of done, teammate clause).

Synthesis also **collects what the units wrote down**. A unit may have produced
`implementation-notes.md`, which holds run status and departures from the plan.
Fold the departures into the PR description, and put anything else worth keeping
in another durable receipt, before any cleanup owner removes it.

For a `fanout-verify`-provisioned tree, the unit must return required notes in its
structured verdict before the recipe-owned Teardown; callers must not depend on
reading the tree afterward. For any other worktree, preserve the notes and leave
tree removal to an attended disk-janitor/operator cleanup path. This section does
not authorize automatic caller-provisioned main-loop reaping.

Untracked notes remain protected data: cleanup refuses a dirty tree. A note that
git ignores (via `.gitignore` or `.git/info/exclude`) has no such protection: a
plain `git worktree remove` deletes it without a word, and no hook blocks it.
Always check for `implementation-notes.md` by name and collect anything
unfinished into a durable record before removing a worktree. After a durable
copy is verified, the applicable cleanup owner may remove that run's part (and
delete the file only when no other run's part is left) before its own clean-tree
check.

## Pattern catalog

Six orchestration shapes, but the value is the two that are new. Four are already
doctrine in `CLAUDE.md` and practiced on every task — fan-out-and-synthesize,
adversarial-verification, generate-goal / loop-until-done, phase-decomposition; the
catalog cites where each already lives rather than restating it. The two genuinely
new shapes — **tournament** (rank or pick-best of many via pairwise comparison) and
**generate-and-filter** (generate wide and cheap, then keep what clears an explicit
metric) — get worked guidance: when, shape, and an example sketch.

Full catalog: [`references/patterns.md`](references/patterns.md).

## Dual-harness speed doctrine

When both an orchestration surface and a subagent executor are available,
wall-clock speed comes from **topology, not effort**. Two bright lines hold
regardless of topology: never dispatch the same work order to more than one leg
(no duplicate work), and keep generic Workflow units on one agent type per unit
shape so receipts and prefix caches stay uniform. Trellis ships no custom
executor-agent definitions; deliberate direct Codex CLI dispatch is **one**
supported executor route (see `docs/codex-routing.md`), not the only possible
executor — the leg comes from the live classifier or an explicit operator
selection, either of which may resolve elsewhere. The fire-and-forget
rescue path is never a producing Workflow node — a backgrounded result breaks
`parallel()`/`pipeline()` barriers. Patterns, guardrails, and receipt contracts:
[`references/speed-doctrine.md`](references/speed-doctrine.md).

## Proactive-loop shape + piloting

Two norms for the heavy end — large fan-outs and proactive loops (see
[`core-rules/references/loops.md`](../../references/loops.md) for *when* to reach
for one; this is *how* to run it).

**Pilot before a large fan-out.** A dynamic workflow can spawn many agents; a bad
recipe multiplied across 100 targets is 100× the waste. The default mutation wave is
two. Before requesting a larger wave, run exactly two distinct targets, confirm both
settled successfully with the expected identities and verdict shape, and carry that
structured, current-run `pilotReceipt` bound to the recipe, exact first two current targets,
and current task/scope fingerprint, plus the non-empty `parallelJustification` and positive
resolved safety budget into the larger run. Log pilot cost so the full run's
`budget_ceiling_usd` is grounded, not guessed. Without all evidence, stay at two.

**The proactive-loop shape** — the five canonical stages of an unattended,
recurring loop, each mapped to machinery Trellis already ships:

1. **Detect** — an operator-owned recurring task checks for incoming work (a conductor can rank the backlog; audits surface findings).
2. **Triage** — classify and route the detected items, fanning out over coherent bounded groups at the concurrency the harness supports; one agent per item only where the items genuinely share no context.
3. **Resolve** — worktree-isolated agents work each item in parallel (`isolation: "worktree"`); `drift-holdpr` is this stage for mechanical drift.
4. **Review** — an adversarial judge checks each fix before it counts (one fresh-context review per change at the final commit; re-review only new commits; three rounds then reconsider; the **skeptical evaluator** below for builds that exceed solo-model reliability). A review-fix loop runs at most 3 rounds and stops once no high-severity finding remains (`core-rules/loop-safety.md` § Review loops).
5. **Respond** — open a **HOLD PR** / update the channel; **never merge** (the Component-D merge bright-line holds at every stage).

Every stage inherits the loop-safety ceilings; a proactive routine declares a conservative `budget_ceiling_usd` and pilots first.

**Run-state first.** Before launching the unattended sessions of a fan-out, the starter calls `scripts/run-state.sh begin <project-root>` (with spend/ceiling when known) so session-start inside those sessions can read elapsed/budget/long-run from `<TRELLIS_HOME>/state/run/` — the launcher's scrubbed environment cannot carry them. The call must precede the launch: a run's first session gets its resource-signal start line only when `begin` ran before it started. Refresh spend mid-run via the library's `trellis_resource_signals_update_run`, and call `scripts/run-state.sh end <project-root>` when the fan-out settles or halts (a forgotten state expires at session start once its last activity is over 12 hours old; see `loop-safety.md` § Resource signals).

## Skeptical evaluator + sprint contract (opt-in, gated)

For builds that sit **beyond what the model does reliably in one solo pass** —
multi-session work, an unattended run — sharpen the verify stage with a
**skeptical evaluator**: a *separate* judge (never the generator) tuned skeptical
rather than generous, that **defaults to "not done" unless the receipt proves
it**. It realizes the harness-design *planner → generator → skeptical external
evaluator* pattern. Pair it with a **sprint contract**: before the generator
writes code, generator and evaluator agree in writing on the **testable
done-criteria**, frozen up front so the bar cannot be softened to fit the output.

This is **optional and gated** — it fires only above solo-model reliability, per
the post's cost/benefit rule; on a routine change one
fresh-context review per change at the final commit; re-review only new commits;
three rounds then reconsider — that is the right tool and the evaluator is pure
overhead. It **composes with, and never replaces,** that fresh-context review
floor, DoD
receipts (the evidence it demands), and cross-model review (one way to run the
persona against a second model). The gate defaults closed — when in doubt, don't stand it
up, the same restraint as "start simplest" in
[`core-rules/references/loops.md`](../../references/loops.md). Unattended runs
are where it earns its cost: in an unattended run no human is mid-loop to catch a generous
self-assessment ([`core-rules/autonomy.md`](../../autonomy.md)).

Full contract — the gate, the sprint-contract handshake, the persona's verdict
shape, and how it composes: [`references/skeptical-evaluator.md`](references/skeptical-evaluator.md).

## Recipe library

The recipes are **generic, parametric skeletons** — not one-shot scripts. Targets,
dates, and scope come from `args` or a sidecar config (with a documented fallback to
listing the machine-local registry for targets), never baked-in literals, so every
shipped recipe is path-neutral. The index lists one row per recipe with its intent, inputs,
capability needs, and degrade note.

Index: [`recipes/MANIFEST.md`](recipes/MANIFEST.md).

- **`recipes/template.wf.js`** — the blank, heavily-commented starting skeleton for
  authoring a new recipe. Carries a pure-literal `export const meta` block with
  labelled fill-in points (including the `safety` loop-safety block), a JSON-schema
  stub for structured agent output, one `phase()` call, one
  `agent(prompt, {label, phase, schema})` example, and a commented `parallel(...)`
  fan-out example. Copy it to start a new recipe.
- **`recipes/fanout-verify.wf.js`** — the reusable shape extracted from Trellis's
  one-shot fleet scripts:
  **fan-out-per-target → verify-on-host → structured VERDICT → main loop acts on
  greens.** Each per-target agent works in an isolated worktree and returns the
  verdict `{target, branch, pushed, green, pr_url, worktree_path, notes}` — the
  contract the caller depends on at every degrade tier. **Agents never merge**: the
  main loop auto-merges the GREEN ones and HOLDs the rest. Target resolution and the
  Teardown reap phase are in its `recipes/MANIFEST.md` row.

**Worktree reap boundary.** Current supported automation is the
`fanout-verify` Teardown for worktrees that recipe provisions plus the generic
disk-janitor safety net. PR #162 accepted an automatic caller-provisioned
main-loop reap doctrine; commit `2ad1808` later retired it. ADR
`2026-07-16-orchestrator-conflicting-unit-reap` is field evidence only, not
current guidance.

When running this under degrade tier 2 (subagents, no workflow tool), read the
recipe's `meta.phases` and per-agent prompts as the stage spec and dispatch them by
hand; the structured verdict is the contract either way.

## Authoring a new recipe

1. Copy `recipes/template.wf.js` to `recipes/<name>.wf.js`.
2. Fill the labelled points in the `meta` block (name, description, phases, and the
   `safety` block) and the output schema. Keep `meta` a **pure literal** — the
   engine evaluates it statically, so no function calls or computed values inside it.
3. Wire the stages: `phase()` to mark each phase, `agent(prompt, opts)` for a unit
   (pass `{label, phase, schema}`; add `isolation: "worktree"` for any agent that
   touches a repo), `parallel(thunks)` to fan out with a barrier, `pipeline(...)`
   to stream without one. Wrap every dispatched identity with `settle`, validate its
   schema identity, and call `requireStage` before consuming required outputs; never
   use `filter(Boolean)` to define stage success. Return the structured verdicts for
   the caller to act on. For a verify stage on above-solo-reliability work, the reviewer agent may adopt
   the **skeptical-evaluator** persona against a pre-agreed sprint contract
   (`references/skeptical-evaluator.md`) — opt-in and gated, not the default.
4. Keep it **parametric and path-neutral** — `core-rules/` is the public mirror.
   Take targets, dates, and scope from `args` or a sidecar config; never bake in
   absolute paths, dates, or per-target specifics. Do **not** use the engine-rejected
   non-deterministic globals (the current-time call, the random call, the argless
   date constructor) — pass any timestamp through `args` instead.
5. Declare the `safety` block. Every recipe is a loop and **must** honor the
   loop-safety contract (`core-rules/loop-safety.md`): the three ceilings
   (`max_iterations`, `no_progress_iterations`, `budget_ceiling_usd`) plus the
   progress signal, set only to override the resolved baseline and otherwise left
   to inherit. A one-shot fan-out (single barrier, no rounds) declares
   `no_progress_iterations: null`. **A recipe with no `safety` declaration is
   non-compliant** — `fleet-process-audit` flags it and it is a
   `process-gate` / review finding.
6. Add a row to `recipes/MANIFEST.md`.

Before it lands, grep the new recipe (and any reference it adds) clean of personal
absolute paths, dated literals, and target-specific lists — the public-mirror scrub
is mandatory for every file under this skill.
