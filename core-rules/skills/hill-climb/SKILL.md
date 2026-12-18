---
name: hill-climb
description: Metric-gated hill-climbing campaigns with append-only institutional memory. Use to audit a repo for measurable optimization surfaces, run approved single-variable climbs in isolated worktrees, integrate and blind-check the winners, and leave a validated record a fresh agent can resume months later. Judgment lives here; truth, locks and validation live in `trellis hill-climb`.
---

# hill-climb

You decide what to climb and why. The `trellis hill-climb` CLI decides what
happened: it hashes protocols, serializes benchmarks, reserves holdouts, and
fails closed on tampered history. Never restate a number the CLI did not record.

## Hard rules

- Records live in `docs/hill-climb/campaigns/<id>/`, or `--store DIR` for
  read-only or partner repos. Never under `.trellis/`.
- `events.jsonl` is append-only and written only by `record`. Never hand-edit
  it, never keep a mutable `ledger.json`. Fix mistakes with a `correction` event.
- No mutation before the owner approves the audit. `init` runs after approval.
- One variable per iteration. Every `iteration_started` gets a terminal verdict.
- The holdout is touched once. Any behavior-affecting edit after it voids the
  blind claim; say so rather than re-running.

## Lifecycle

**Stage 0 — Digest.** `trellis hill-climb digest` (bounded) and
`history --surface ID` for each surface in scope. Apply the four reality
checks: already climbed, saturated, dead-ended, or reopened by its `reopen_if`.

**Stage 1 — Read-only audit + approval gate.** Triage every surface into one
bucket: `prerequisite` (`HC-0`), `ablation`, `candidate`, `deferred`,
`saturated`. Tag each claim `[M]` measured, `[P]` profiled, `[C]` code-read,
`[H]` hypothesis. Give targets in the metric's native unit (baseline, wave,
stretch, minimum effect), a requires/conflicts graph, and split budgets
(agent, external API, compute). **Stop and present.** Only after explicit
approval: `trellis hill-climb init --campaign ID --plan FILE`.
Detail: `references/audit.md`.

**Stage 2 — `HC-0` + wave climbs.** Land prerequisites first. Then climb in
waves of isolated `trellis worktree`s, default 2 workers.
Before spawning: `admit-disk --reserve-gib N --lease-id ID`. Before the first
edit: `protocol` freezes the harness, dataset and guardrails. Each iteration:
`record` an `iteration_started` (hypothesis, predicted delta), measure under
`measure --exclusive`, `record` the `iteration_result`. A repeat of an
intervention that ended `revert`, `dead_end` or `ceiling` needs
`prior_attempt` and `changed_assumption`.
Detail: `references/experiment.md`.

**Stage 3 — Review → Evidence → Integrate → Re-measure → Holdout.** Review
each kept climb, consolidate every climb's records whatever its verdict,
integrate the survivors, re-measure baseline against the integrated
candidate (`integration` event), then `holdout reserve` at that head and run
the holdout exactly once (`holdout_result`). Detail: `references/evidence.md`.

**Stage 4 — Close.** Type every ceiling (`physical`, `pareto`, `economic`,
`measurement`, `search_exhausted`) with a concrete `reopen_if`. State the
lifecycle rung honestly: `experiment_kept` → `integrated` → `merged` →
`deployed` → `production_verified`. Run
`close --campaign ID --outcome FILE --render-summary`, then
`validate --range=origin/main..HEAD` (external `--store`: `validate --store
DIR`, no `--range`). Optionally publish a scrubbed recipe
card with `transfer export`. Detail: `references/evidence.md`,
`references/transfer.md`.

## Resuming

A fresh context needs only `trellis hill-climb status` and `digest`: open
iterations, incumbents, remaining budget, next action. Close any unpaired
`iteration_started` before starting new work.

## Orchestration

Waves map onto the `orchestrate` recipe `hillclimb-wave` (lands `HC-0`
first, dependency-ordered waves, budget slices, disk leases, Review →
Evidence → Integrate → Holdout). Without a workflow tool, run the same
stages sequentially. Opt-in PR enforcement in
`.claude/skills/process-gate-local/local.config.sh` (or its
`.agents/skills/process-gate-local/local.config.sh` twin; relative entries
resolve from the process-gate skill directory; an unset or `n-a` profile
silently skips every stack validator):

```bash
PROCESS_GATE_STACK_PROFILE="native-other"   # any active profile, never n-a
PROCESS_GATE_STACK_VALIDATORS=("../hill-climb/scripts/validate-pr.sh")
```

## Exit codes

`0` pass · `1` invariant failure · `2` usage/schema · `3` lock, contention or
disk refusal · `4` holdout already reserved · `5` missing runtime. `measure
--exclusive` passes the benchmark's own exit code through, `128+N` when it
dies on signal N, `124` on timeout. Treat any non-zero as a stop, not a retry.
