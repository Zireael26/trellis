# Transfer (optional, pull-based)

A transfer card is a scrubbed, domain-tagged recipe from a closed climb. Cards
are pulled by a later audit that asks for them; nothing is pushed or broadcast.

## Export

```bash
trellis hill-climb transfer export --campaign <id> --climb HC-N --tags build,bats [--catalog DIR] [--store DIR]
```

Default catalog: `$TRELLIS_HOME/state/hill-climb-cards/` (machine-local,
never committed). Export only after `close`; a card from an open climb has no
outcome to transfer.

## Allowlist

A card carries only these fields:

| Field | Content |
|---|---|
| `card_id` | Opaque ID. |
| `tags[]` | Domain tags you pass with `--tags`. |
| `surface_class` | Generic class (`test-runner`, `build`, `startup`), not a path. |
| `protocol_mode` | From the frozen protocol. |
| `intervention_pattern` | What kind of change worked, in generic terms. |
| `relative_gain_pct` | `100 × (incumbent − baseline) / abs(baseline)`, sign-flipped for `lower_is_better`, from the active protocol lineage. It is the experimental incumbent's gain, **not** the integrated gain; when an `integration` event exists, cite `delta_integrated` in `lessons` instead. No absolute values. |
| `guardrail_pattern` | Which guardrail kind protected it. |
| `ceiling_type`, `reopen_if` | Where it stopped and why. |
| `lessons[]` | Short, generic lessons. |

Everything else is dropped. Export fails (exit `1`) if any allowed field still
contains an absolute path (macOS or Linux home directories, drive letters), a repo or user
identifier, an email, a token-shaped string, or raw prompt text. Rewrite the
lesson generically and export again; never bypass the scrubber.

## Discover

```bash
trellis hill-climb transfer list [--tag TAG] [--catalog DIR]
trellis hill-climb digest --include-transfers --tag <domain>
```

Use cards in Stage 0 as `[H]` hypotheses. A card's gain was measured
elsewhere; this repo needs its own baseline before any claim.

## Tagging

Tag by domain and mechanism, not by project: `bats`, `python-startup`,
`git-io`, `parallelism`, `cache`. Two to four tags per card. Reuse existing
tags (`transfer list`) before inventing new ones.
