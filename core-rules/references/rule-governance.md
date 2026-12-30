# Rule governance

How a rule enters, stays in and leaves the parent root (`core-rules/AGENTS.md`, which `CLAUDE.md` links to), its on-demand detail (`core-rules/references/root-detail.md`) and the other release-owned rule references. Projects can apply the same lifecycle to their own `AGENTS.md`.

## Promotion

A lesson becomes always-loaded or on-demand rule text only with all three:

1. **Recurrence:** it went wrong on 2 or more changes, or once as an incident.
2. **A recorded disproof attempt:** a run or an argument, written into the PR, that tries to show the rule is unnecessary or that an existing hook, setting, guard or lint check already covers it.
3. **An owner-approved PR** that adds the text.

A rule that can be a hook, setting, guard or lint check becomes that instead of prose. `gotchas.md` stays the place lessons are captured; a gotcha is not a rule until it is promoted.

## Pruning

Quarterly, and after every model or harness upgrade, each always-loaded rule is either re-justified with evidence (a recent incident, or a run where the rule changed the outcome) or deleted. Prose whose behaviour a live hook, setting or guard enforces is deleted; the mechanism carries it. Superseded history moves out of loaded memory into `CHANGELOG.md`, `audits/` or git history.

The `obsolete-rules` scheduled task runs the pass and writes its report beneath its private `{{OUTPUT_ROOT}}`. The PR that applies an accepted pass copies the report into `audits/<date>-rule-prune.md` and adds a ledger row when the root's size changes.

## Root ledger

The parent root grows only through a row here. `trellis doctor` (row `root-governance`) reads the newest row as the high-water mark:

- a root larger than that row's byte count is an ERROR (it grew without a ledger row naming the PR);
- a root smaller than it is a WARN until a row records the new size, so later growth is still caught;
- a row whose byte count is above the row before it must name its PR (`#<number>` or a `/pull/<number>` URL), or doctor reports an ERROR.

Bytes are `wc -c` of `core-rules/AGENTS.md`. Add rows at the bottom.

| Date | Root bytes | PR | Change |
|---|---|---|---|
| 2026-12-11 | 6121 | baseline (spec 087 T6) | PROMPT-v2 root over 1.6.2; obsolete rules deleted (`audits/2026-12-11-rule-prune.md`) |
| 2026-12-19 | 5353 | candidate | Condense reporting and remove prescribed narration. Keep outcome, scope, evidence and unattended decisions (see `audits/2026-12-19-rule-prune.md`). |
| 2026-12-19 | 5268 | candidate | Add 5-harness interactive `hc run` rule and condense redundant prose in DoD, primers, and on-demand sections. |
| 2026-12-25 | 5253 | candidate | Say that `stop-verify` is a hook that runs by itself and what to do when hooks are off, dropping the receipt-file detail in `core-rules/hooks.md` (evidence from Astra only: named the check in a command in 13 of 18 test runs with hooks on and 31 of 31 with hooks off); limit `decisions-log.md` in the main checkout to owner rulings, accepted exceptions and gaps, production or account actions, rejected options, and lasting choices no commit, spec, ADR or PR will hold, moving run status to `implementation-notes.md`. |
| 2026-12-28 | 5244 | #658 | Owner request: list the taste and design decisions a request left open, with the options considered. The existing `## Decisions made` block covers unattended runs only and asks for no options, and `ui-verify` checks rendering, not taste. Known cost of silent choices: a site shipped 1,432 generated illustrations and deleted them all because the style was wrong. |
