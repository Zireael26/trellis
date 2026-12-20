# delegation — orchestration, executor routing, teammate lifecycle

Whether to delegate is decided in `core-rules/references/root-detail.md` § Context management:
delegate work that is genuinely independent, parallelizable, and larger than you
would finish in a handful of tool calls. This file is the canonical prose
description of deterministic task-shape routing and carries the mechanism once
that decision is made: how multi-stage work is staged, when a bounded unit routes
to an executor node, and how a named teammate is released. Read it when
orchestrating a multi-stage workflow, selecting a route, considering an executor
node, or holding a live teammate.

## Supported harness surfaces

Trellis supports four native execution surfaces for herdr/foreman and apex workflows:

- **claude code** — Claude-family agents; native subagents and worktrees for same-family helpers, plus live web search and computer use.
- **pi** — verified provider routes only. Use `google-ai-ultra` for `gemini-4-neon`, approved `gemini-4-carbon` overflow at `medium`, or verified `gemini-helium`. Astra uses `openai-codex`. The separate `meta/muse-ember-1.1:max` lane requires authorized paid capacity.
- **agy** — standalone CLI route dispatched directly by the apex, outside roster discovery and quota routing.
- **codex** — Codex CLI harness surface (hooks, native `Harness::Codex`, and templates).

**Native subagents vs `hc`.** Same-family helpers use native subagents and worktrees; `hc` is for cross-family work and the laptop. Pre-trusted worktrees and a path-claim file for `hc` workers stay as they are.

## Deterministic task-shape routing

Classify every dispatchable unit before dispatch as exactly one finite shape. Do
not choose from overlapping subjective notions of model fit. Shapes describe
work; concrete agents, compatible chains, effort and eligibility come from
`core-rules/skills/herdr-foreman/roles.json` through `scripts/resolve-roles.py`
in that skill, not a copied model table here.

| task shape | bounded purpose |
|---|---|
| `scan` | Read-only discovery and source inventory |
| `mechanical-coding` | Small implementation with a known test |
| `bounded-review` | Independent first-pass review of a known scope |
| `deep-work` | Ordinary builds or sustained investigation |
| `hard-work` | Difficult implementation or weak-oracle problem solving |
| `security-review` | Adversarial security verdict |
| `merge-review` | Final merge-readiness verdict |

`bounded-review` is not the final merge or security gate, but the classifier
still requires its reviewer family to differ from the producer family, as for
`security-review` and `merge-review`. Preserve those checks and the configured
capability/effort restrictions; a cheaper first pass does not waive independence.

Orthogonal to shape: `pi` carries no web-search or computer-use extension; a
unit whose execution needs live web search or computer use runs in Claude Code
(the apex or a native Claude subagent).

Every dispatch requires one finite task shape, including dispatches with an
operator-named agent. The operator agent then wins exactly over automatic
classification and quota selection. Resolve that name exactly or refuse loudly;
an unavailable, unknown, or incompatible named agent is not permission to choose
another agent, provider, model, or the session model. A missing or unknown shape
always refuses with exit 2 rather than guessing.

Automatic quota fallback happens only before dispatch. It may walk the declared
compatible chain while preserving the shape's required capability; for verdict
routes it must exclude candidates in the producer family. Exhaustion is an
unavailable result and fails closed. There is no generic model fallback or
in-dispatch model substitution, and a failed selected lane is not an automatic
rerun.

Use the pre-dispatch and acceptance procedure in
`core-rules/skills/herdr-foreman/SKILL.md`. A requested name or a model string
alone cannot establish a completed response. Keep unavailable independent
reviews open.

## Orchestrating multi-stage work

Pass the effective goal, scope, latest amendment, evidence expected, and
stop condition once. Point to the existing task and files. Share only
relevant authorized context. A follow-up to continue inherits the original
limits. An explanation request alone changes no policy. Keep the original
voice where examples, taste or tradeoffs carry meaning.

Use one coordinator when workers have independent scopes. Let the host manage
its own team when supported. Keep dependent or shared-context work together.
The orchestrator remains responsible for integration and acceptance.

## Which paradigm for parallel work

Prefer **dynamic workflows** when parallelism must not cost correctness: `pipeline()`
fans out without barriers, a declared `schema` forces structured returns validated at
the tool-call layer, adversarial-verify and judge-panel patterns are expressible as
control flow rather than as hope, and resume-from-run makes a failed run cheap to
re-enter. Named-teammate fan-out trades determinism for interactivity and leaves live
processes that must be `TaskStop`-ed. Plain subagents are for one-off errands. Reach
for those two when the work genuinely needs a mailbox or is a single bounded task —
not for parallel breadth.

Know the enforcement asymmetry before you concentrate work in workflows. A `Workflow`
call returns **asynchronously, before its stages finish** — metadata lands in
milliseconds while resolved-model transcripts complete minutes later — so live
post-spawn model verification sees no resolved models and fails open. Post-hoc
review over completed stages is the load-bearing surface, not the live hook.
Untyped stages carry no declared family and so cannot be classified as
mismatches at all; they are counted as inherited. Run the review after a fan-out;
do not read hook silence as a pass.

## Context cost

Repeated similar tasks may reuse a cached prefix. Measure delivered context,
cache use, retries and cost per accepted result on the current host. Give
each worker only the tools and access its task needs.

## Fewer, longer-lived agents

Owner direction 2026-12-07, from the token audit: most spend in a fan-out is cold
agents re-reading context another agent already holds.

- **Batch same-shape units per agent.** Give one agent a work order of several
  same-shape units that share files or context, not one agent per unit. Split
  only where units share no context or need separate worktrees.
- **Reuse before you respawn.** When follow-up work lands on context a live or
  finished agent already holds, continue that agent — `SendMessage` for a Claude
  teammate, `hc send` for a pi agent — before spawning a fresh one.
- **A fresh context is still required for independent review.** Reuse an agent
  for more of the same work, never to review its own output.
- **Reuse does not suspend teardown.** Keep an agent warm only while more work
  for it is queued this turn; once none is, `TaskStop` it (or `hc kill` then
  `hc rm`) as § Flat Agent lifecycle requires.
- **For Claude-family assignments** apply the owner limits in
  `core-rules/references/model-roster.md`.

## Routing to an executor node

- When a dispatchable executor node is available, route classified
  `mechanical-coding` and eligible `hard-work` units to it. Planning and
  synthesis stay on the orchestrator; classified review units route through the
  classifier and return for its acceptance gate. Without an executor node,
  eligible implementation can stay inline under the parent delegation policy;
  required independent review remains unmet if no eligible reviewer is available.
- **This is a capability gate, not a model-identity branch.** Inspect the
  dispatch surfaces the session actually exposes; do not infer them from which
  model owns the main loop.
- Explicit provider or model selections remain authoritative once selected.
  Automatic quota fallback is allowed only before dispatch and only along the
  classifier's compatible chain. If the selected lane is rejected, unavailable,
  or fails, surface that lane result and fail the unit closed; never rewrite the
  request or silently substitute another provider.

- The gate widens beyond orchestration: a classified bounded **work-order unit**
  (frozen spec, known repro, mechanical change) routes to an available executor
  node from any turn. Tiny edits, spec-writing-as-the-work, session-tool needs,
  and bright-line ops still stay on the orchestrator.
- Trellis ships no custom executor-agent definitions. Cross-family CLI dispatch
  via `hc run` must launch interactive TUI harnesses across all 5 CLIs (`pi`,
  `codex`, `claude`, `opencode`, `agy`; see `core-rules/references/herdr-foreman.md`),
  never print/batch subcommands inside `hc run`. Keep default sandbox and
  permission protections unless unattended permission-skipping flags are
  explicitly authorized (expanded flags, never shell aliases, in `hc run -- argv`).
  Direct one-shot hook/eval helpers outside `hc run` (such as `code-reviewer.sh`)
  remain allowed. Generic CLI harness support is independent of any plugin. Inside
  a Workflow engine (no shell), dispatch a general-purpose agent to run the
  executor mechanics rather than an agent-type alias for a removed custom agent.
- Executor output always passes the orchestrator's review gate and observed-route
  acceptance.

## Flat Agent lifecycle

Claude Code exposes one flat named-teammate roster. A named teammate cannot
create another named teammate; nested work uses unnamed direct-result Agent
calls instead.

- The root orchestrator may pass `name` only when intentionally creating a teammate mailbox.
- A named teammate or any nested Agent caller must omit `name` from its Agent calls.
  The unnamed Agent result returns directly to that caller; it is not a mailbox
  identity and needs no `SendMessage` or teardown.
- The identity returned for a named Agent is a teammate mailbox identity, not a
  background-task ID. The root waits for completion messages and uses
  `SendMessage` for follow-up. Never pass a teammate name or `name@session-...`
  identity to `TaskOutput`, and never use `TaskList` to poll it. Use
  `TaskOutput` only with an ID explicitly returned by a background task tool.

A named teammate/agent pane the root spawned is a **held resource**: engine-run
workflow agents auto-terminate, named teammates do not.

- Keeping one warm across related subtasks is cheaper than respawning only while
  another follow-up is imminent this turn.
- Once the root accepts, merges, supersedes, abandons, or otherwise finishes with
  named work, call `TaskStop` by name in the same turn that accepts that work.
  Do not batch teardown for a later cleanup pass and do not originate
  `shutdown_request`; the orchestrator owns `TaskStop`.
- A failed teammate still needs stopping. A successful `TaskStop` releases the
  orchestrator slot but does not prove the operating-system process exited.
- Declaring done with teammates still live leaks panes and memory — see
  `core-rules/references/root-detail.md` § Definition of done.
- The same rule binds **hc sub-agents** (pi foremen and workers), which are not
  `TaskStop` teammates: end each with `hc kill <t>` then `hc rm <t>` at the moment
  its own output is accepted, in the same turn, rather than batching teardown at
  the end of the workstream. On a review panel, end the reviewers before starting
  the judge — the judge reads their report files, not their sessions. See
  [`core-rules/references/herdr-foreman.md` § Visibility and teardown](herdr-foreman.md#visibility-and-teardown).
- Treat a lingering agent as a spend leak, not only a housekeeping one: it holds a
  live session whose whole context is re-sent on every wake. Keep compaction
  enabled on long-lived pi sessions and end agents at acceptance so there is no
  context to re-send.

## Seeing delegated agents

Delegated agents run as `hc` sub-agents of the apex: the Herdr app lists them under
the apex with live status, and the operator opens one in a pane only when they
want to watch. Trellis places no panes and keeps no grid; a stuck or questioning
agent is the apex's to handle. Stated once, in
[`core-rules/references/herdr-foreman.md` § Visibility and teardown](herdr-foreman.md#visibility-and-teardown).

## Width needs an oracle; building the oracle is serial

Fan out when units are independent **and each one has an oracle** — something that
decides pass or fail without a human reading the output. When a unit's oracle does not
exist yet, the first unit *is* building the oracle, and that one is serial by nature.
Parallelising ahead of it does not converge; it produces more confident wrong answers
faster.

Measured on the fleet, 2026-08-23. Generated route art took four rounds. Rounds 2 and 3
ran a wide fan-out with plenty of legs and both failed. What fixed it was not more legs —
it was a rasteriser over the recorded call log that caps every 8x8 window at 35% lit:

```
pre-fix  peaks 47-64 / 64 lit
post-fix peaks 19-22 / 64 lit
```

Mutation-checked: restoring the old row count fails with the slug, the phase, the grid
and the window coordinate named. Once that oracle existed the work converged in one
round. The same shape held for an arcade section in the same project: the acceptance gate
was four rendered WAVs and a played browser session, not a bigger panel.

This is the limit on every "widen the fan-out" instruction in this document. Width
converts quota into finished work only where finished is *decidable*. Where it is not,
width converts quota into plausible output nobody can check, which is worse than a
narrow run because it arrives with more agreement behind it.

Practical ordering:

1. Ask what would prove this unit done, mechanically. If the answer is "a person looks
   at it", the first unit builds the check.
2. Prove the oracle by inverting the requirement — it must fail, and name what failed.
   An oracle you cannot make fail is not an oracle.
3. Then fan out, as wide as the work decomposes.

Corollary already stated under delegation routing: a unit whose only oracle is a running
deployment cannot be delegated to a subagent that has no deployment. Route it to whoever
holds the environment, rather than delegating and verifying afterwards.

## A fact in a message decays; a check in a skill does not

When one session learns something another needs — a stale payload, a dead route,
a config that binds at start — the reflex is to send a message. Messages are the
weakest durable form available. They are read once, by one session, at one moment,
and the next session on that project never sees them.

Two sessions independently proved this in a single night. Both had been told, in
writing, that a routing fix reached only the source checkout and not the release
payload every other project resolves through. Both then dispatched fan-outs
without checking which payload they were resolving against. What eventually caught
it was not the message: it was a rule written into the skill hours later, saying
to compare each leg's **resolved** model against the requested one. The rule fired
on a project whose orchestrator already knew the fact and had not used it.

So: when a finding would change how a future session behaves, the deliverable is
not the message. It is the check — a skill rule, a resolver invariant, a `doctor`
row, a test. Send the message too, for the session that needs it now. But treat
the message as the announcement and the check as the fix, never the reverse.

Corollary for routing work: an invariant over **configuration** and a check
against **reality** are different guarantees. A resolver that validates its own
table cannot see a stale payload, a session-bound override, or a retry promotion.
Configuration checks are necessary and never sufficient.
