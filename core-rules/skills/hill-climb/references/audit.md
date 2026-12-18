# Audit (Stages 0–1)

Read-only. Nothing in this stage edits code, spawns worktrees, or writes a
campaign. The output is a plan the owner approves or rejects.

## Stage 0 — Prior-run digest

```bash
trellis hill-climb digest [--store DIR] [--max-bytes 2048] [--format text|json]
trellis hill-climb history --surface <surface_id> [--store DIR] [--format json]
trellis hill-climb status [--store DIR]
```

`digest` is bounded (default 2048 bytes) and prioritized: unresolved failures,
dead ends, current incumbents, ceilings with `reopen_if`, predicted-vs-achieved
calibration, and an omitted-entry count. If the omitted count is non-zero and a
surface matters, pull its full trace with `history --surface`.

Add `--include-transfers --tag <domain>` to see scrubbed recipe cards from
other campaigns (`references/transfer.md`). Treat them as hypotheses, not
evidence for this repo.

### Four reality checks (per surface)

1. **Already climbed?** An incumbent exists. Start from it, not from scratch.
2. **Saturated?** A prior `ceiling` with a typed `ceiling_type`. Do not reopen
   unless its `reopen_if` condition is now demonstrably true.
3. **Dead-ended?** A `surface_id + intervention_key` ended in `revert`,
   `dead_end` or `ceiling` (any campaign). A repeat must name
   `prior_attempt` and `changed_assumption`; `record` and `validate` reject
   it otherwise.
4. **Still real?** Re-check that the surface exists, still matters, and is
   still measurable at the current HEAD. Code moves; old baselines go stale.

## Stage 1 — Five buckets

| Bucket | Meaning | What happens |
|---|---|---|
| `prerequisite` | Must land before any honest measurement (harness fix, noise reduction, missing guardrail). | Becomes `HC-0`, runs first. |
| `ablation` | Delete or disable and measure. Cheapest climb there is. | Single-iteration climb. |
| `candidate` | Real metric-gated climb with headroom and a hypothesis. | Wave climb. |
| `deferred` | Plausible but blocked, unowned, or not worth the budget now. | Recorded with a reason; not climbed. |
| `saturated` | At a typed ceiling. | Recorded with `reopen_if`; not climbed. |

## Provenance tags

Every claim in the audit carries one tag. The owner reads the tags first.

- `[M]` measured on this HEAD with a recorded command.
- `[P]` profiled (trace, flamegraph, counters) but not yet A/B measured.
- `[C]` read from code; plausible mechanism, no number.
- `[H]` hypothesis; prior card, analogy, or intuition.

A `candidate` with only `[H]` support usually belongs in `deferred` or needs
an `HC-0` measurement first.

## Targets in native units

Each surface gets `targets` in the metric's own unit — seconds, bytes, p95 ms,
pass rate — never "percent faster" alone:

- `unit`, `direction` (`lower_is_better` | `higher_is_better`)
- `baseline` (`[M]` if possible), `wave` (this campaign's goal), `stretch`
- `minimum_effect`: the smallest change worth keeping. It must exceed the
  measured noise floor, or the climb cannot produce a decision.

## Dependency and conflict graph

Per surface: `requires` (climb IDs that must land first), `conflicts` (paths
or resources two climbs would both touch), `resource` (`cpu-exclusive` for
anything measured by wall clock), `invalidates` (surfaces whose baselines this
climb would move). Scheduling rules the `hillclimb-wave` recipe enforces:

- Every `ablation`/`candidate` implicitly requires every `prerequisite`.
- A climb never shares a wave with anything it `requires`; the requirement is
  reviewed and landed on the campaign-local base first, and the climb measures
  on that new immutable SHA.
- A requirement that ends `no_gain`, `ceiling`, `dead_end` or `blocked`, or is
  rejected in review, blocks its dependents (transitively). They are reported,
  never dispatched.
- Shared `conflicts` entries, the same `resource` (other than `cpu-exclusive`,
  which the `--exclusive` lock already serializes), or an `invalidates` link
  keep two climbs in separate waves. A climb whose baseline an earlier-planned
  climb `invalidates` waits until that climb is resolved (landed if approved).

## Split budgets

Budgets are separate ceilings, never one blended number:

- `agent_budget_ceiling_usd`, `external_api_usd`, `compute_minutes` — summed
  over the `cost` of **every** event in the campaign that carries one
  (baseline, iteration_result, integration, holdout_result).
- `max_iterations` — campaign-wide count of `iteration_started` events.
- `no_progress_iterations` — the longest run of consecutive non-`keep`
  `iteration_result` verdicts across the **whole campaign**, all climbs
  interleaved in timestamp order. Two climbs that each revert once make a
  streak of 2. A `keep` anywhere resets it.
- `max_parallel_workers` (default 2).

`record` and `validate` enforce these cumulatively across resumes; `status`
reports what remains. Parallel workers each get a bounded slice of the
remainder before dispatch, never the whole of it.

## Approval gate (hard stop)

Present to the owner, then stop:

```text
Campaign: <campaign_id>
HC-0 prerequisites: <list with provenance tags>
Climbs (wave order): <climb_id surface_id bucket targets [tag]>
Not climbing: <deferred/saturated with reasons and reopen_if>
Conflicts: <pairs kept in separate waves>
Budgets: agent $X · external API $Y · compute Z min · max_iterations N · workers 2
Approve? (yes / edit / no)
```

Only after an explicit yes:

```bash
trellis hill-climb init --campaign <id> --plan plan.json --approved-by <name> [--store DIR]
```

`init` writes `<store>/campaigns/<id>/plan.json` and fails (exit `2`) if
the campaign already exists, the plan is invalid, or `campaign_id` differs
from `--campaign`. `--approved-by` overwrites `approved_by` and stamps
`approved_at`; both fields must still be present in the file you pass.

### `plan.json` contract (closed: no missing or extra keys)

| Field | Type |
|---|---|
| `schema_version` | integer `1` |
| `campaign_id` | slug `[A-Za-z0-9][A-Za-z0-9._-]*` |
| `created_at`, `approved_at` | UTC timestamp `YYYY-MM-DDTHH:MM:SS[.ffffff]Z` |
| `approved_by` | non-empty string |
| `max_parallel_workers` | positive integer |
| `budgets` | `agent_budget_ceiling_usd`, `external_api_usd`, `compute_minutes` (numbers ≥ 0); `max_iterations`, `no_progress_iterations` (positive integers) |
| `surfaces[]` | non-empty; unique `climb_id` and `surface_id` |

Each surface: `surface_id` (slug), `climb_id` (`HC-0`, `HC-1`, …), `bucket`,
`provenance` (`M`, `P`, `C` or `H`), `requires`, `conflicts`, `invalidates`
(string arrays, may be empty), `resource` (non-empty string), `targets`
(`unit`, `direction`, `baseline`, `wave`, `stretch`; optional
`minimum_effect` ≥ 0), `reopen_if` and `prior_campaign` (nullable — present
as `null` when unused).

```json
{
  "schema_version": 1,
  "campaign_id": "ci-speed-2026q4",
  "created_at": "2026-12-01T09:00:00Z",
  "approved_by": "owner",
  "approved_at": "2026-12-01T10:00:00Z",
  "max_parallel_workers": 2,
  "budgets": {
    "agent_budget_ceiling_usd": 40,
    "external_api_usd": 0,
    "compute_minutes": 240,
    "max_iterations": 20,
    "no_progress_iterations": 4
  },
  "surfaces": [
    {
      "surface_id": "harness.noise",
      "climb_id": "HC-0",
      "bucket": "prerequisite",
      "provenance": "M",
      "requires": [],
      "conflicts": ["scripts/bench.sh"],
      "resource": "cpu-exclusive",
      "invalidates": ["tests.wall_clock"],
      "targets": {"unit": "pct_cv", "direction": "lower_is_better", "baseline": 9.0, "wave": 3.0, "stretch": 1.5, "minimum_effect": 1.0},
      "reopen_if": null,
      "prior_campaign": null
    },
    {
      "surface_id": "tests.wall_clock",
      "climb_id": "HC-1",
      "bucket": "candidate",
      "provenance": "P",
      "requires": ["HC-0"],
      "conflicts": ["scripts/run-tests.sh"],
      "resource": "cpu-exclusive",
      "invalidates": [],
      "targets": {"unit": "s", "direction": "lower_is_better", "baseline": 412.0, "wave": 300.0, "stretch": 240.0, "minimum_effect": 8.0},
      "reopen_if": null,
      "prior_campaign": null
    }
  ]
}
```
