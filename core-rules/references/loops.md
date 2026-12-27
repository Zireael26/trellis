# loops — which loop to reach for

A selection guide for agent loops. A **loop** is an agent repeating cycles of
work until a real stop condition is met. Trellis already answers *how any loop
halts* — `loop-safety.md` is the canonical halting contract (three ceilings, a
progress-signal catalog, a structured halt report). Pieces of *selection*
guidance are scattered too — verifiable-goal framing (`root-detail.md` § Planning),
the delegation rule (`root-detail.md` § Context management), the
`orchestrate` pattern catalog. What was missing is a single **unified taxonomy**
that names the loop types and maps each to a Trellis primitive. This file is
that. Consult it when a task looks repetitive, scheduled, goal-shaped, or
unattended.

Adapted from the Claude team's *"Getting started with loops"* (2026-07). Its
mental model is folded in here; its safety advice is not re-authored — Trellis's
halting contract already exceeds it (a dollar ceiling and a no-progress ceiling,
not just a turn cap).

## The four loop types

| Type | Trigger | Stop signal | Use when | Reach for |
|---|---|---|---|---|
| **Turn-based** | a user prompt | self-judged done + `stop-verify` passes | exploring / deciding; one-off work | a normal turn; `stop-verify` records its own verification state |
| **Goal-based** | a manual real-time prompt | a deterministic exit criterion, or max turns | you know exactly what "done" looks like | the **verifiable-goal pattern** (`/goal` when your harness has it) |
| **Time-based** | a clock interval | cancellation, or external completion (PR merges, queue drains) | recurring work, or interfacing with an external system | operator-owned durable scheduler · `/loop` only as a local Claude Code surface |
| **Proactive** | an event or schedule, no human present | each task exits when its goal is met; the routine runs until cancelled | recurring streams of well-defined work (triage, migrations, drift) | private operator schedule + `orchestrate` — **+ Component-D only when it writes/opens PRs** |

**Harness-neutral note:** `/goal`, `/loop`, `/schedule` are **Claude Code surfaces** — a Codex reader may not have them, so reach for the *pattern* (a verifiable goal; a durable operator cron), not the command. Private schedules, the `orchestrate` recipes, and the Component-D tier can all use either harness.

## Per type — the primitive, and where it halts

Every loop below **inherits the halting contract**: declare `max_iterations`,
`no_progress_iterations`, and `budget_ceiling_usd`, halt on any one. Do not
restate ceilings inline — see `loop-safety.md` § "The three ceilings" and pick a
signal from its progress-signal catalog. The loop starter records run inputs
with `scripts/run-state.sh begin <project-root>` **before launching the
run's session** (a state file under `<TRELLIS_HOME>/state/run/`, because
the launcher's scrubbed environment cannot carry them to session-start;
the first session gets its start line only when `begin` preceded its
launch), and clears them with `scripts/run-state.sh end <project-root>`
when the run ends or halts. Each iteration also checks the
resource signals (`loop-safety.md` § "Resource signals"; elapsed time, budget
against its ceiling, model quota remaining, free disk) and prints them only
when a threshold trips; the halt report carries all four values.

- **Turn-based** → just a turn. Stop = you judge it done *and* `stop-verify` passes (`stop-verify` blocks a turn whose checks fail). No ceilings to declare; a turn is one iteration.
- **Goal-based** → the verifiable-goal pattern. Give it a **deterministic** exit criterion — tests passing, a score threshold, a count reaching zero — not a qualitative one, plus a max-turn cap. Where the harness exposes `/goal`, use it (`/goal … stop after N tries`); the portable part is the criterion, not the command. The goal *is* the progress signal.
- **Time-based** → a durable operator-owned schedule for cron work; `/loop` is a local Claude Code convenience, not something to build a durable loop on. Match the interval to how often the input actually changes — an hourly routine over a daily-changing input is wasted spend. Progress signal is usually **work-list drain** or **commit/PR**.
- **Proactive** → the heaviest tier: a schedule that fans out through `orchestrate`. If the loop only **reads** (scheduled audits, digests), that is all it needs. If it **writes** — opens PRs, mutates repos unattended — it runs through **Component-D**, whose every write-capable step stays behind the merge bright-line (opens a PR, never merges). Either way, declare a conservative `budget_ceiling_usd` and **pilot before a large fan-out** (see `orchestrate/SKILL.md`).

## Resuming across context windows

A loop that runs for hours outlives one context window. That is a **loop shape**,
not an accident, and it has a prescribed form. Do not reach for compaction as the
default recovery.

- **Prefer a fresh window over compaction.** Modern models rediscover state from
  the filesystem extremely effectively. A compacted window carries lossy prose
  where a fresh one can read ground truth.
- **Keep state on disk, in three layers.** Structured machine state in JSON (the
  work-list, per-item status); a progress note, `implementation-notes.md` at the
  checkout root (run status, what was tried, what is next); and **git as the
  state log** — commits are the durable, timestamped record of what actually
  landed. On Claude and Codex, session start and compaction name the note when it
  exists, even where git ignores it. On other harnesses look for it yourself:
  Pi's compaction never names it, `antigravity` has no compaction hook, and
  OpenCode runs no session-start hook. Where git does not ignore it, it makes
  the checkout dirty, so fold what matters into the PR and delete it before the
  final push. Where git does ignore it, a plain `git worktree remove` deletes it
  without a word and no hook blocks that removal: always check for it by name
  and collect anything unfinished into a durable record before removing a worktree.
  Runs that share a checkout each write under a heading with their own
  name, remove only their own part, and delete the file only when no other part
  is left.
- **The first window builds the framework** — the work-list, the setup script,
  the check that says "still green." Later windows iterate it. Front-loading that
  cost is what makes every later window cheap.
- **Be prescriptive about how a fresh window starts.** Write the resume procedure
  down where the next window will read it: confirm the working directory, read
  the progress note, read the git log, run the integration check, then take the
  next item. A resume that opens with "figure out where we were" wastes the
  window it just opened.
- **Check on a long run asynchronously.** For runs measured in hours, a scheduled
  check-in beats a blocking wait — the orchestrator stays free while the run
  proceeds. Same discipline for subagents: dispatch, keep working, intervene when
  one goes off track rather than waiting on each in turn. Same-family helpers use
  native subagents and worktrees; hc stays for cross-family and laptop work.

## Context budget is the operator's readout, not the loop's stop condition

A loop halts on its three declared ceilings (`loop-safety.md`) — never on a sense
that context is running short. Do not stop early, summarize early, or propose a
new session on token-budget grounds: **save state and continue**, and let the
fresh-window procedure above carry the rest. A review-fix loop is capped at three
rounds (`loop-safety.md` § Review loops).

Usage readouts are for the **operator** watching the run. Surfacing a
remaining-context countdown into a working agent's own context is what causes it
to trim its own work — the failure this section exists to prevent.

**Orchestrator context budget: about 300K tokens.** This is a design target for
how much an orchestrator holds, matched to the auto-compact window
(`CLAUDE_CODE_AUTO_COMPACT_WINDOW=300000`, owner 2026-12-07). Plan the run so the
orchestrator's working set stays under it: delegate wide reads, keep the
work-list, the progress note and git as the state, and read results back from
files rather than holding transcripts. When a run outgrows it, commit and resume
in a fresh window from those files. It shapes the plan; it is not a stop condition,
and it is never surfaced to a working agent as a countdown.

## Practices Trellis already enforces (don't re-invent)

The blog's operating advice maps onto machinery Trellis already ships — reference it, don't duplicate it:

- **Verification** ("don't hand back partially verified work") → `stop-verify` + the push gate (`CLAUDE.md` § Definition of done); prefer **quantitative** checks (tests, scores) an agent can *observe*, over qualitative ones.
- **Adversarial review** ("use a fresh second agent") → one fresh-context review per change at the final commit (re-review only new commits; three rounds then reconsider), the **skeptical evaluator** (`orchestrate` references/skeptical-evaluator.md), and cross-model review — beyond a single reviewer.
- **Encode the fix for all future iterations** → `gotchas.md` + rule promotion (`core-rules/references/rule-governance.md`); a fix that only patches one iteration is half-done.
- **Budget / stop awareness** → the three ceilings; `budget_ceiling_usd` is dollar-native. The **operator** watches `/usage`, `/workflows`, and `/goal`'s token readout; the running agent honors the declared ceilings and does not reason about its own remaining context (see § Context budget is the operator's readout).

## Start simplest

Not every task needs a loop. Reach for the **simplest primitive that has a real
stop condition**: a turn beats a `/goal` beats a scheduled routine beats a
proactive fan-out. Climb the ladder only when the work genuinely demands it —
the same restraint as surgical-default. A loop with a fuzzy stop condition is
worse than no loop; if you cannot state the stop signal in one line, you are not
ready to loop yet.

## Native recurring sessions and fresh-window evidence

Situational guidance. Host capabilities observed here: `pi` 0.85.1 (`--thinking`
levels; no usage/budget/spend control in help) and `claude` 2.1.263 (`--effort`
levels, `--autocompact`, `--max-budget-usd` for `--print` only; recurring-loop
availability unverified here).

- **do not start a native recurring loop inside a long unrelated
  conversation.** Recommend a separate fresh session that inherits the declared
  `max_iterations`, `no_progress_iterations`, and `budget_ceiling_usd` and keeps
  durable state on disk (work-list, progress note, git log per § Resuming above).
  Distinguish three things: the native recurring session command (availability
  unverified here), the harness-neutral execute task loop, and the durable
  operator-owned scheduler. `claude --resume` / `--continue` are session
  continuity, not recurring-loop commands, and `/goal` is not the execute loop.
  Do not migrate or restart an already-running task automatically.
- **a fresh window is optional and must carry evidence.** After two fixes
  fail while the current context still holds useful contrary evidence, stop
  repeating the failed assumption: name it, then deliberately choose targeted
  evidence, independent review, or a supported effort escalation. A fresh window
  must carry the failed hypotheses, working changes, and known external effects;
  cost saving is never assumed. Knob bounds live in `docs/claude-steering.md`
  § Situational bounds.
- **Limitation.** Anything beyond the flags above is unverified here, not runtime
  experience.
