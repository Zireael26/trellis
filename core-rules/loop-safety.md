# Loop safety

Trellis is a loop system: operator-owned recurring jobs are agentic cron loops, the `orchestrate` skill drives fan-out workflows, and `/loop` / `/goal` run agent loops on infra time. The dominant production failure mode of an agent loop is the loop that does not stop — infinite iteration, no-progress thrash, runaway spend.

This is the canonical **policy** that guarantees every Trellis loop halts. It is **doctrine plus declared fields**, not a mechanical enforcement hook — nothing here intercepts a running loop at tool-use time (that is explicitly out of scope, a possible later sub-project). The guarantee is that every loop *declares* its ceilings and *honors* them, and that a loop authored with no thought still halts because the fallback constants below apply.

*Which* loop to reach for — turn-based, goal-based, time-based, or proactive — is a separate question, answered by [`references/loops.md`](references/loops.md); this file is *how* any loop halts. And not every task needs a loop: reach for the **simplest primitive that has a real stop condition** (a turn beats a `/goal` beats a scheduled routine beats a proactive fan-out), and climb only when the work demands it.

## Loop taxonomy (ecosystem mapping)

The detailed selection guide remains [`references/loops.md`](references/loops.md); this is the compact mapping from the Claude Code team's [four loop types](https://claude.com/blog/getting-started-with-loops) (2026-06-30) to Trellis.

| Upstream type | Trellis surface |
|---|---|
| **Turn-based** | An ordinary prompted turn. Stops when the model judges the work done; verification skills harden that judgment. |
| **Goal-based** | `/goal` and recipe goal-loops. Stops when the condition is met or the turn cap trips; an evaluator checks each stop attempt. |
| **Time-based** | `/loop` for local intervals; an operator scheduler for unattended runs. |
| **Proactive** | Operator-configured research or audit routines composing schedule + goal + skills + workflows. |

Upstream `/usage`, `/goal` with no arguments, and `/workflows` are the first-party mirrors of this contract's `spent_usd / budget_ceiling_usd` report line.

## The three ceilings

Every Trellis loop declares and honors three ceilings and **halts on any one** of them. The ceiling **values** live in configuration (`trellis.config.json.loop_safety`); only the documented fallback constants are baked into this file.

1. **`max_iterations`** — hard cap on loop iterations / agent-dispatch rounds. Complements (does not replace) the Workflow engine's existing 1000-agent lifetime backstop.
2. **`no_progress_iterations`** — halt after N consecutive iterations that make no measurable progress. "Progress" is the loop's declared **progress signal** (catalog below); when the signal is unchanged for N consecutive iterations, the loop halts. A stalled-dispatch cancel-retry cycle counts as a no-progress
iteration for the enclosing loop; any retry is bounded to one attempt per
failure mode. An `ultra` unit counts ×4 against any concurrency-derived budget arithmetic — the ×4 is anchored to the Codex CLI's default `features.multi_agent_v2.max_concurrent_threads_per_session = 4` (main + 3 subagents; structural default, distinct from the measured token-spend ratio — spec 011 D4a). Because recipes hard-reject ultra, the path an ultra unit can actually hit is the main-loop `budget_ceiling_usd` arithmetic: count an ultra unit's reported `turn.completed` tokens at ×4 against the dollar ceiling — reported usage is parent-thread-only (source-verified 2026-07-10: codex exec never aggregates or emits child-thread usage), so the ×4 also stands in for the invisible child spend. (Race-the-legs both-pools accounting retired with the pattern, 2026-07-10.)
3. **`budget_ceiling_usd`** — spend ceiling per loop run, in US dollars (the human-meaningful unit). The Workflow tool's `budget.total` is token-native (output tokens), so the dollar ceiling maps onto `budget.total` via the conversion below; `/loop` and operator recurring jobs track or estimate spend against the declared dollar ceiling, and surface that running spend as a `spent_usd / budget_ceiling_usd` line in **every** run report — not only on a ceiling trip — so the ceiling reads as a live gauge, not just a tripwire.

## Progress-signal catalog

A loop declares which signal defines "progress" for its class. Canonical signals:

- **commit/PR** — a new commit or opened PR since the last iteration (fleet-mutation loops).
- **file delta** — at least one file changed (edit loops).
- **new finding** — an audit/review surfaced a new item (audit loops).
- **work-list drain** — the remaining work-list shrank (queue/pipeline loops).
- **state-hash change** — a declared state hash differs from the prior iteration (catch-all).

If no signal is declared, the catch-all **state-hash change** applies.

A **one-shot fan-out with no rounds** — a single dispatch barrier, no iteration — has no meaningful "consecutive iterations" to measure. It is exempt from `no_progress` and declares `no_progress_iterations: null`. `max_iterations` and `budget_ceiling_usd` still apply.

## Halt behavior

- **Halt only on a declared stop condition.** A loop ends when a ceiling trips, the goal is met, or a bright-line guardrail fires — not because the context window is filling, the run has gone long, or the work feels like a good place to pause. If context is running short, save state (commit, write the run log, update `context-log.md`) and continue in a fresh window. Stopping early is a silent contract violation: it produces no halt report and looks like success.

On any ceiling trip:

- **Hard stop** — never auto-continue past a tripped ceiling.
- **Structured halt report** — emit which ceiling tripped, the last progress marker, the running `spent_usd / budget_ceiling_usd` cost line, the four resource-signal values (elapsed time, budget used against its ceiling, model quota remaining, free disk — `core-rules/hooks/lib/resource-signals.sh`), and the work completed so far. Clearing the run-state (`scripts/run-state.sh end <project-root>`) is part of the halt: a run that stops without it must not leave its project pinned in long-run mode.
- **Surface for unattended loops** — overnight / cron / `--run-in-background` loops surface the halt in their run report (and notification where wired) rather than dying silently.

## Resource signals

`core-rules/hooks/lib/resource-signals.sh` prints one line with elapsed time since run start, budget used against `budget_ceiling_usd`, model quota remaining, and free disk on the project volume. A value that cannot be read is `unknown`, never a default number (the fallback ceiling is labelled `default`; a stale or missing quota snapshot is `unknown`). It runs at session start for long runs and in each loop iteration, and prints again only when a threshold trips: elapsed over 2 h, budget over 80% of ceiling, quota under 20%, or free disk under 20 GB. When nothing trips it prints nothing, so it costs no extra turn text. Every loop halt report carries all four values, whatever tripped the halt.

Run inputs reach session-start through a file, not the environment: attached sessions run under the launcher's scrubbed `env -i` re-exec, which drops `TRELLIS_LONG_RUN`/`TRELLIS_RUN_START_EPOCH`/`TRELLIS_SPENT_USD`. So the loop / orchestrate / scheduled-task starter calls `scripts/run-state.sh begin <project-root> [spent_usd] [ceiling_usd]` **before launching the session the run belongs to** — session-start fires before the agent reads its prompt, so a run's first session gets the start line only when the starter called `begin` before launching it. An agent that starts the run itself mid-session (via the library's `trellis_resource_signals_begin_run`) equips only later sessions. The writer records `<TRELLIS_HOME>/state/run/<project-key>.json`; session-start reads it back via `trellis_resource_signals_load_state`. Refresh spend mid-run with `trellis_resource_signals_update_run <project> <spent_usd>` (which also refreshes the state's last-activity time) and clear it with `scripts/run-state.sh end <project-root>` when the run ends or halts. A run-state whose last activity is older than 12 hours expires automatically at session start (the file is removed), so a crashed or killed run that never called `end` cannot pin its project in long-run mode forever. Explicit environment values still win when present (direct runs, tests).

## Review loops and the three-round cap

Every check-fix or review-fix cycle obeys a **three-round cap** (`max_iterations: 3` where declared as a per-loop `safety` override):

- **Check-fix / debugging rounds:** after three failed rounds on the same check, stop and report what failed, which assumptions were falsified, and what remains open rather than attempting a fourth round (`core-rules/CLAUDE.md` § Definition of done; between-round steps in `core-rules/references/root-detail.md` § Debugging).
- **Review-fix loops:** a review-fix loop (review, fix, re-review — covering only new commits on re-review) runs at most three rounds (`max_iterations: 3`). It ends early, as goal met, once a round reports no high-severity finding; remaining lower-severity findings are recorded, not chased. If round three still reports a high-severity finding, reconsider the approach, hard-stop, and send the structured halt report with the open findings to the owner for a decision. Owner direction 2026-12-07 / 2026-12-11.

## Resolution order (most specific wins)

Each ceiling resolves independently, most specific wins:

1. **Per-loop `safety` override** — a recipe's `safety` block or an operator-run loop declaration explicitly sets a value.
2. **Project-local `.trellis.json.loop_safety`** — optional, for a project that needs different ceilings. The pre-cutover `.trellis.config.json` spelling is a deprecated read-only fallback.
3. **Central `trellis.config.json.loop_safety`** — the instance baseline.
4. **Built-in fallback constants** (below) — so a loop in a broken / misconfigured / non-Trellis context still halts.

## Built-in fallback constants

These are the documented defaults a loop falls back to when no `loop_safety` block resolves. They are identical to the central baseline, so a loop that loses its config still halts safely:

| Ceiling | Fallback |
|---|---|
| `max_iterations` | 100 |
| `no_progress_iterations` | 3 |
| `budget_ceiling_usd` | 1000 |

## Token ↔ dollar conversion

`budget_ceiling_usd` is human-meaningful; the Workflow engine's `budget.total` is output-token-native. The conversion uses a single documented rate, `usd_per_mtok`, expressed per million output tokens and documented here so it updates in one place as model pricing moves:

```
usd_per_mtok = 50.00   # Claude Fable 5.1 output price, $50 / MTok (verified 2026-09-18)
budget_tokens = round(budget_ceiling_usd / usd_per_mtok * 1_000_000)
```

**The rate is per model, and the spread is wide enough to matter.** Opus 5 and
Opus 4.8 output at $25 / MTok; Fable 5.1, Mythos 5.1, Fable 5 and Mythos 5
output at **$50 / MTok** — double. A loop that runs on Fable against an
Opus-priced rate believes it has spent half what it actually has, and sails
through a ceiling it should have tripped. Set `usd_per_mtok` to the rate of the
model the loop actually runs on, or to the most expensive model it may reach —
the constant above is Fable 5.1 because this fleet runs Opus 5 and Fable 5.1,
and pricing the cheaper of the two would under-meter every Fable loop.

Rates worth having in front of you when you set one (verified against published
pricing on 2026-09-18): Fable 5.1, Mythos 5.1, Fable 5 and Mythos 5 at $50,
Opus 5 and Opus 4.8 at $25, Sonnet 5 at $10, Haiku 4.5 at $5. Sonnet 5's
scheduled rise to $15 on 2026-09-01 **was cancelled** — $10 is now its standard
price.

**Use standard list rates, never promotional ones.** This fleet runs on
subscriptions rather than metered API keys, so no promotional API rate is what
we are actually charged, and a ceiling derived from one silently over-buys work
the moment the promotion lapses. Price every lane at its standard rate. The live
example: GPT-6 Sol's standard list price is not verified here, so the GPT lane is
metered at GPT-6 Astra's verified standard $50 / MTok output below until Sol's
standard rate is verified.

A second correction applies to any ceiling carried over from before Claude 4.7:
those models and later use a different tokenizer that produces roughly **30
percent more tokens for the same text**. A token budget derived under the old
tokenizer buys correspondingly less work than it did, so re-derive rather than
inherit.

Worked example — the fallback `budget_ceiling_usd` of **1000**:

```
1000 / 50.00 * 1_000_000 = 20,000,000 output tokens
```

So the $1000 ceiling maps onto a `budget.total` of **20,000,000 output tokens**. When model pricing changes, update `usd_per_mtok` (one constant) and every dollar ceiling re-maps automatically.

### Per-model rate (cross-harness loops)

`usd_per_mtok` is the Claude output price. A cross-harness workflow (see the Codex↔Claude dual-harness integration) spends on **both** Claude and Codex units in one loop, so a single Opus-priced rate mis-attributes the Codex spend when mapping the USD ceiling onto the engine's token budget.

An **optional** second field, `codex_usd_per_mtok`, carries the GPT-6 Astra / Codex output price ($50/MTok standard output, verified 2026-09-07 against developers.openai.com/api/docs/models/gpt-6-astra: $10 input / $1 cached / $12.50 writes / $50 output). When both are present, each unit's spend is attributed to **its own model's rate** — Claude tokens at `usd_per_mtok`, Codex tokens at `codex_usd_per_mtok` — so the dollar ceiling maps onto each engine's token budget at the price that engine actually bills. When `codex_usd_per_mtok` is **absent**, Codex spend falls back to `usd_per_mtok`, so a single-rate config behaves exactly as before (backward compatible).

Nuance worth stating so the field is not over-relied on: Codex's per-task cost win is mostly that it spends **~3–4× fewer tokens** on an equivalent task, *not* a dramatically lower per-MTok rate. `codex_usd_per_mtok` only corrects the rate term; the larger saving already shows up because fewer Codex tokens are counted against the budget in the first place. Set the field to Codex's real output price, not to a fudge factor standing in for the token-count difference.

## Configuration keys

The ceiling values live in `trellis.config.json` under `loop_safety`; the schema (`scripts/lib/trellis.config.schema.json`) carries types, descriptions, and defaults. The block is optional — absence falls back to the constants above.

```json
"loop_safety": {
  "max_iterations": 100,
  "no_progress_iterations": 3,
  "budget_ceiling_usd": 1000,
  "usd_per_mtok": 50.00,
  "codex_usd_per_mtok": 50.00
}
```

A per-loop `safety` override (recipe block or operator-run declaration) may set any subset of these keys; unset keys resolve down the order above. Project-specific time and search caps are expressed as such overrides rather than as ad-hoc hardcoded values.

## Verification

The contract stays honest through a process drift check that scans `orchestrate` recipes and configured loop prompts for a present, non-blank loop-safety declaration and flags any loop missing one as a compliance finding. Authoring a loop without the declaration is additionally a `process-gate` / review finding.

## Reporting scope (output-only proxy)

Ceilings, rates, and the conversion above are unchanged. This section only
qualifies what a `spent_usd / budget_ceiling_usd` line may claim.

- When an attributable output-token meter and a configured `usd_per_mtok` both
  exist for the report scope, `spent_usd` is an output-only modeled subtotal from
  that meter at its rate and scope, observed at report time — never total spend,
  money owed, or a lower bound. Name the actual meter source and scope on the
  report line (for example the digest-adopt recipe's workflow-reported output
  tokens at its configured rate).
- Otherwise the line is `unavailable`: no modeled subtotal exists at report
  time, never zero spend and never an invented meter or workflow provenance.
- Input, cache, and child attribution are unknown on this surface; recorded
  real/notional cost is unavailable here.
- Enforcement is declaration plus honor, not tool-time interception (see the
  policy note at the top of this file). Actual host budget/no-progress enforcement
  beyond the declared ceilings is unverified; supplemental reporting never raises
  a ceiling, enables continuation, or installs a new stop condition.
