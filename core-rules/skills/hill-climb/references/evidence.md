# Evidence (Stages 3–4)

A kept iteration is a claim about one worktree. This stage turns it into a
claim about the integrated code, checks it blind once, and closes the record.

## Stage 3 — strict order

**Review → Evidence → Integrate → Re-measure → Holdout.** Never reorder.
Each step's output is the next step's input.

1. **Review.** A fresh-context reviewer reads each kept climb's diff and its
   `events.jsonl`: one variable per iteration, guardrails passed, delta beyond
   `mde`, no edits to the harness, dataset or test inventory. Reject anything
   that only wins by moving the ruler.
2. **Consolidate evidence.** Every dispatched climb's records —
   `events.jsonl`, `protocol.json`, `protocols/` — come back from its branch
   byte-identical, whatever its verdict: kept, reverted, dead-end, ceiling,
   blocked or rejected in review. Evidence is kept independently of code;
   a failed climb's history is exactly what the next digest needs. Copy only
   the record directory (`git checkout <head> -- <evidence_path>`), never the
   climb's code, then `validate` the consolidated head.
3. **Integrate.** On the evidence head, merge reviewed survivors' code in
   dependency order. Conflicts resolved here are behavior changes; note them.
4. **Re-measure.** The post-`HC-0` base commit vs the integration head, same
   frozen protocol, under `measure --exclusive`, recorded on every integrated
   climb:

   ```bash
   trellis hill-climb record --campaign <id> --climb HC-N --type integration --data integration.json
   ```

   Fields (all required): `integration_head_sha`, `baseline_remeasured`,
   `candidate_remeasured`, `delta_integrated`, `guardrails_passed`,
   `condition`, `env_snapshot`; optional `cost`. Wins rarely add up; report
   the integrated delta, not the sum of per-climb deltas.
5. **Single-touch holdout.** Check out exactly the integration head, then
   reserve and run exactly once:

   ```bash
   trellis hill-climb holdout reserve --campaign <id> --climb HC-N --digest <sha256> --assurance reserved
   trellis hill-climb holdout status [--digest <sha256>]
   ```

   Reservation is atomic in clone-local shared state, so it holds across
   worktrees and campaigns, and it pins `reserved_at_head_sha` to the
   current HEAD — reserve only at the integration head.

   **Exit `4` retires that digest permanently.** It is no longer blind for
   anyone, and no assurance level — `declared` included — can make a
   result on it valid: `holdout_result` must match its own reservation, and
   there is none. Stop the evaluation. Either obtain an independently
   approved **fresh** holdout (new digest, new reservation) or close the
   campaign explicitly without blind evidence (`holdout_value: null`).

   After a successful reservation, run the holdout once and record
   `holdout_result` (`holdout_sha256`, `assurance` — both equal to the
   reservation — `evaluated_head_sha` equal to `reserved_at_head_sha`,
   `value`, `delta_vs_baseline`, `guardrails_passed`, `invalidated`; optional
   `cost`).

   **Any behavior-affecting edit after the holdout runs invalidates the blind
   claim.** Do not re-run to get a better number. Record `invalidated: true`
   and report the result as non-blind.

Assurance levels for `holdout reserve`: `reserved` (CLI reservation) or
`controlled` (reserved and access-controlled outside the repo). `declared`
exists in the schema but cannot be reserved, so it never yields a recordable
holdout result.

## Stage 4 — Close

### Typed ceilings

Every climb that stops short of `stretch` names why:

| `ceiling_type` | Meaning | Example `reopen_if` |
|---|---|---|
| `physical` | Hardware or algorithmic floor reached. | New hardware class or algorithm. |
| `pareto` | Further gain costs a guardrail. | Guardrail is relaxed by the owner. |
| `economic` | Gain not worth the spend. | Budget or usage pattern changes. |
| `measurement` | Effect is below what the harness can resolve. | Lower-noise harness lands. |
| `search_exhausted` | Ideas ran out, not headroom. | A new hypothesis or transfer card. |

`reopen_if` is a checkable condition, never "if needed".

### Lifecycle ladder

Claim only the highest rung you have proof for:
`experiment_kept` → `integrated` → `merged` → `deployed` →
`production_verified`.

### Close and validate

```bash
trellis hill-climb close --campaign <id> --outcome outcome.json --render-summary
trellis hill-climb validate --range=origin/main..HEAD [--campaign <id>]
```

**Private / external `--store`.** Pass the same `--store DIR` to every
command — `digest`, `history`, `status`, `protocol`, `record`, `holdout`,
`close`, `validate` — and shell-quote it (`--store "$store"`). `--range` and
`--staged` need a store inside the repository being diffed; for a store
outside it, validate the full replay instead:

```bash
trellis hill-climb validate --store "$store" [--campaign <id>]
```

`close` reconciles denominators (iterations, spend) against the event log
and writes `outcome.json` plus a generated `SUMMARY.md`. Never hand-edit
either. `validate` checks the append-only diff, schemas, frozen protocols,
pairing, baseline order, repeat justifications, holdout single-touch,
post-holdout edits, and cumulative ceilings. Exit `1` names the broken
invariant; fix by appending, never by rewriting.

Commit the campaign directory with the code it describes.

## Self-dogfood guardrails (climbing Trellis itself)

**Acceptance gate:** after `1.9.0` is installed, Campaign 1 runs on
the Trellis source repository against exactly four designated surfaces —
`prepush.battery`, `hooks.dispatch`, `fleet.doctor_adopt` and
`runtime.disk_temp` — and must close with a passing `validate`. It is the
`1.9.0` ship gate, and the evidence for promoting `validate-pr.sh` from
opt-in to default-on.

When the surface is Trellis's own gates, hooks or test runner, the tool under
test is also the ruler. Four guardrails are mandatory:

1. **Frozen installed release ruler.** Measure with the installed release's
   `trellis` launcher, never the worktree's scripts. A climb must not change
   the instrument it is read by.
2. **Pinned test-ID inventory.** Add a guardrail `test_inventory_sha256` with
   `op: eq`. A faster suite that runs fewer tests is a regression.
3. **Synthetic fleet fixture.** Fleet-wide surfaces (doctor, adopt, sync) are
   measured against a synthetic fixture under scratch `HOME`, `TRELLIS_HOME`
   and `GIT_CONFIG_GLOBAL`, never against live attached projects.
4. **Public mirror hygiene.** Campaign records stay out of the public mirror.
   Nothing under `docs/hill-climb/` may name private repos, hosts, users or
   absolute home paths; `check-mirror-preseal.sh` must stay clean.

## Fresh-context resume checklist

1. `trellis hill-climb status [--campaign <id>]` — active campaigns, open
   (unpaired) iterations, incumbents, remaining budgets, next actions.
2. `trellis hill-climb digest` — dead ends and ceilings so you do not repeat
   them.
3. Close every open `iteration_started` first: re-measure that worktree's
   commit and record its result, or record `inconclusive` with the reason.
4. Check disk leases (`admit-disk --status`) and release any orphaned lease.
5. Resume at the stage `status` names. Never skip Review or Re-measure because
   a prior context "already did it" without an event to prove it.
