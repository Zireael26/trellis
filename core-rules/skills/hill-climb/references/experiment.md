# Experiment (Stage 2)

Starts only after `init` succeeded on an approved plan.

## Order of work

1. **`HC-0` prerequisites first.** Harness fixes, noise reduction, missing
   guardrails. They change how measurement works, so every later baseline is
   taken after they land.
2. **Waves.** Climbs whose `requires` are reviewed and landed and that share
   no `conflicts`, `resource` or `invalidates` link (`references/audit.md`).
   Each wave starts from the current immutable campaign base SHA. Default 2
   workers, never above `max_parallel_workers`; a stage that would run more
   needs a pilot receipt bound to its full scope (see the `hillclimb-wave`
   recipe). Each climb runs in its own `trellis worktree` with a bounded
   slice of the remaining budget.

## Before spawning a worker

```bash
trellis hill-climb admit-disk --reserve-gib <peak_gib> --lease-id <campaign>-<climb>
```

Admission is atomic across workers: active leases are deducted from free space
before checking `available_after >= max(20 GiB, 5% of volume)`. Exit `3` means
refused — do not spawn. Release when the worktree is gone:

```bash
trellis hill-climb admit-disk --release --lease-id <campaign>-<climb>
trellis hill-climb admit-disk --status
```

## Freeze the protocol before the first edit

```bash
trellis hill-climb protocol --campaign <id> --climb HC-N --file protocol.json
```

Prints `protocol_sha256`; every later event carries it. The file is a closed
contract — every key below must be present (nullable ones as `null`), and no
other key is allowed:

| Field | Type |
|---|---|
| `schema_version` | integer `1` |
| `campaign_id`, `climb_id`, `surface_id` | must equal the plan row for this climb |
| `protocol_mode` | `deterministic`, `paired_performance`, `stochastic_quality`, `observational` |
| `harness_command` | non-empty string |
| `harness_sha256` | 64 lowercase hex |
| `dataset_sha256`, `holdout_sha256` | 64 lowercase hex or `null` |
| `sampling` | `repetitions` (positive integer), `paired_interleaving` (string or `null`) |
| `primary_metric` | `name`, `unit`, `direction`; optional `mde` (number ≥ 0) |
| `guardrails[]` | each `name`, `op`, `threshold` (number, string or boolean) |
| `judge` | object or `null` |
| `lineage` | positive integer; `1` exactly when `parent_protocol_sha256` is `null` |
| `parent_protocol_sha256` | 64 lowercase hex or `null` |

```json
{
  "schema_version": 1,
  "campaign_id": "ci-speed-2026q4",
  "climb_id": "HC-1",
  "surface_id": "tests.wall_clock",
  "protocol_mode": "paired_performance",
  "harness_command": "scripts/run-tests.sh --fast",
  "harness_sha256": "3f1c0d9a5b7e2f4c6a8d0e1f3b5c7d9e2a4b6c8d0e1f3a5b7c9d1e3f5a7b9c1d",
  "dataset_sha256": null,
  "holdout_sha256": null,
  "sampling": {"repetitions": 5, "paired_interleaving": "AB_BA"},
  "primary_metric": {"name": "wall_clock", "unit": "s", "direction": "lower_is_better", "mde": 6.0},
  "guardrails": [
    {"name": "test_inventory_sha256", "op": "eq", "threshold": "9b2e4c6a8d0f1e3c5a7b9d1f3e5c7a9b2d4f6e8a0c1e3b5d7f9a1c3e5b7d9f1a"},
    {"name": "failures", "op": "eq", "threshold": 0}
  ],
  "judge": null,
  "lineage": 1,
  "parent_protocol_sha256": null
}
```

Changing the harness, dataset or guardrails mid-climb means a new lineage
(`lineage + 1`, `parent_protocol_sha256` set to the old digest) **and a
fresh baseline**. `validate` rejects drift without one.

### Protocol modes

| Mode | Use for | Sampling |
|---|---|---|
| `deterministic` | Byte counts, test counts, static sizes. | 1 repetition. |
| `paired_performance` | Wall clock, throughput. | `AB_BA` interleaving, ≥5 reps. |
| `stochastic_quality` | Model or judge scores. | Fixed dataset digest, enough reps to beat the MDE. |
| `observational` | Production signals you cannot A/B. | Record `condition`; never claim causality. |

## Before optimizing agent behavior

Use the existing protocol and receipts. Reserve independent scenarios before
the first run. Leave the blind set sealed until integration.

- Pin the model, effort, host, version, tool access and grader. Record what
  the host actually exposed. Treat an unknown invocation as unknown. A
  proposed action is a simulation, not proof that a tool ran.
- Include common tasks, hard cases chosen independently of this model,
  near misses, changed authorizations and cases where doing nothing is right.
  Score the outcome separately from method. Count explicit requirements,
  optional choices and unwanted activations separately.
- Check known-good and deliberately broken outputs before comparing arms.
  Blind subjective graders to the variant. Regrade identical outputs and
  inspect disagreements. If plausible grader error changes the decision,
  improve the evaluation first.
- Run unchanged controls to estimate variation. Choose repetitions for the
  smallest effect worth acting on. Report paired differences and uncertainty
  by host. Cluster repeated turns from one task. If the available budget
  cannot distinguish the effect from noise, mark the result inconclusive.
- Account for failures and retries in cost per verified success. Separate
  missing tools, provider timeouts and environment failures from model
  mistakes. Keep quota and dollars separate.
- Around 95% baseline quality, consider reducing cost or wait time at a
  fixed quality floor. After two or three flat rounds, group the remaining
  failures by cause and revisit the hypothesis. Existing ceilings apply first.

## Measure

```bash
trellis hill-climb measure --exclusive --lane HC-N --repetitions 5 --timeout 1800 --json -- <cmd...>
```

`--exclusive` takes the machine-wide benchmark lock, so two workers never time
each other. The command keeps your environment and receives `HUP`/`INT`/`TERM`.
Output includes timing, a privacy-safe `env_snapshot` (`host_hash`,
`load_avg_1m`, `free_disk_gib`, `thermal_state`), `condition`
(`quiet|paired_contended|contaminated|unknown`), and the noise floor. Exit
`3` is lock contention, `124` is timeout. A `contaminated` sample is not a
result; re-measure.

## The loop

Record the baseline first — an intervention before its baseline is rejected.

```bash
trellis hill-climb record --campaign <id> --climb HC-N --type baseline --data baseline.json
```

`--data` holds only the event-specific fields. `record` adds
`schema_version`, `seq`, `event_id`, `ts`, `type`, `protocol_sha256`,
`surface_id` and `climb_id`; passing any of them is rejected. Baseline data:
`value`, `repetitions` (non-empty number array), `noise_floor`, `commit_sha`,
`condition`, `env_snapshot`, and optional `mde` and `cost`.

Then per iteration:

1. **Start.** `record --type iteration_started` — every field required,
   nullable ones as `null`:

   ```json
   {
     "iteration": 1,
     "intervention_key": "shard-by-file-size",
     "scope": "single_variable",
     "hypothesis": "Balancing shards by historical runtime removes the slowest-shard tail.",
     "predicted_delta": -30.0,
     "prior_attempt": null,
     "changed_assumption": null
   }
   ```

2. **Change one thing.** Commit it in the climb worktree.
3. **Measure** under `measure --exclusive` with the frozen harness.
4. **Result.** `record --type iteration_result` — every field required,
   including `ceiling_type` and `reopen_if` (`null` unless the verdict is
   `ceiling`, when both must be set):

   ```json
   {
     "iteration": 1,
     "verdict": "keep",
     "value": 380.5,
     "incumbent_before": 412.0,
     "incumbent_after": 380.5,
     "delta_vs_incumbent": -31.5,
     "guardrails_passed": true,
     "guardrail_details": {"test_inventory_sha256": "match", "failures": 0},
     "commit_sha": "4e8a1c2",
     "cost": {"agent_usd": 1.25, "external_api_usd": 0, "compute_minutes": 14.5},
     "condition": "quiet",
     "env_snapshot": {"host_hash": "0123456789abcdef", "load_avg_1m": 0.8, "free_disk_gib": 182.4, "thermal_state": "nominal"},
     "ceiling_type": null,
     "reopen_if": null
   }
   ```

5. **Revert** the commit unless the verdict is `keep`.

### What `keep` must satisfy

Replay checks each `keep` exactly, in decimal arithmetic on the JSON numbers
as written:

- `guardrails_passed` is `true`;
- `delta_vs_incumbent` equals `value − incumbent_before` exactly;
- the improvement (the delta, sign-flipped for `lower_is_better`) is **at
  least** `max(targets.minimum_effect, primary_metric.mde, baseline mde)`,
  with absent values counting as 0;
- `incumbent_before` equals the current incumbent, and `incumbent_after` is
  `value` for `keep` and unchanged otherwise.

Anything inside the noise floor is `inconclusive`, not a win.

### Repeat-attempt rule

If `surface_id + intervention_key` previously ended in `revert`,
`dead_end` or `ceiling` — in any attempt, any climb, any campaign in the
store — the new `iteration_started` must set `prior_attempt` to the
`event_id` of one of those earlier `iteration_started` or `iteration_result`
events, and `changed_assumption` to what is different now. `record` and
`validate` exit `1` otherwise.

### Corrections

Never edit a line. Append `record --type correction` with `target_event_id`,
`reason`, `amended_fields`.

## Stop rules

Stop the climb, record why, and move on when any one holds:

- `wave` target reached (continue to `stretch` only if budget allows).
- The campaign-wide streak of consecutive non-`keep` results (all climbs,
  interleaved by timestamp) reaches `no_progress_iterations`. Parallel
  climbs share this streak, so one climb's reverts shorten another's runway.
- Campaign `max_iterations` (counted as `iteration_started` events) or any
  cost ceiling (summed over every event's `cost`) is reached, or this
  worker's budget slice is spent.
- A typed ceiling is identified — record `verdict: ceiling`.
- Three failed rounds on the same check: stop and report.

`record` refuses any event that would push a cumulative ceiling or the
non-`keep` streak past its limit (exit `1`).
