# Model roster

Updated: 2026-12-30

Use the latest verified version of a named model. Pin its exact ID and effort
for an experiment or review. Hold an unavailable or unverified route. Never
silently substitute an older release. Existing receipts keep their original IDs.

**Temporary exception (owner, 2026-12-30):** the Gemini plan includes a separate
Claude allowance that `agy` serves only as Opus and Sonnet 5.5. Launch it directly
with `agy` where 5.5 is good enough, name the 5.5 ID in the receipt, and count it
as Claude for cross-family review. Sonnet stays owner request only. This ends when
`agy models` lists 5.6. Every other Opus and Sonnet route uses 5.6.

## Routing principles

Use the ordered chains in `core-rules/skills/herdr-foreman/roles.json` for
classified work. The private machine roster says what can run here. The
standalone `antigravity` CLI and Pi have separate evidence and quota. A listed
model or zero exit code alone cannot confirm either route.

For ordinary coding use `deep-work`. Reserve `mechanical-coding` for a small
bounded unit with a known test. Use `hard-work` for difficult debugging.
Astra means `gpt-6.3-astra`, with `low`, `medium`, `high` or `xhigh` effort.
Helium means `gemini-helium`. XHigh is for a requested trial or independent
analysis, without automatic promotion.

**Helium-only image routing remains unverified.** The `antigravity` image-generator invoked
`gemini-4-hydrogen-tiered-high` even with Helium High selected. Check
the actual worker and renderer before counting this as a Helium migration.
Keep independent approved rendering routes available.

A refutation panel needs independent families. When only one qualifies, findings stay open. Escalate the gap. Never count additional seats in that family as independent votes.

## Routing table

| Work | Default | Escalation / alternative | Notes |
|---|---|---|---|
| Apex, orchestration, owner-facing writing | Opus high (acceptance, specs/ADRs, hard debugging, architecture, final owner copy); trial Opus 5.6 medium for routine coordination, test-backed ordinary implementation, drafts, and handoffs | Opus 5.6 low trial only for explicitly selected narrow check-backed lookups/edits (escalate failed checks to medium, uncertain reasoning to high) | owner cap: Opus never above high; delegate heavy solo reasoning and synthesis to Astra high or Neon high |
| Implementation worker (code) | Neon high, Neon medium for small units | Astra medium on quota overflow | Carbon medium only as quota overflow; Sol only if Astra allowance runs out |
| Hard implementation, debugging, architecture spikes | Astra high | Astra xhigh or cross-family Neon high | ground API/library claims in docs or execution |
| Code review, default | Neon high for GPT- and Claude-written code | Astra high for Gemini-written code | always cross-family |
| Consequential, gate and security review | Neon high + Astra xhigh | Opus high as Claude second opinion | every Astra finding needs `file:line` proof or a repro |
| Video production (Remotion, Blender, ffmpeg code) | Astra high (owner decision 2026-12-14: strong field reports; 6.3 has 3x the included quota) | Opus high (only AA Code2Video score, 1536; Astra unscored) | Blender/3D: Astra high or Neon high |
| Video and audio QA, speech input | Neon high | Astra high for watch-and-fix loops; Helium high/medium for fast grounded audio and video triage | verify timestamps and speech against the source |
| Website design | Opus high (direction, structure, copy) | Astra high (implementation); Astra medium for routine UI | no AA web-design benchmark: bake-off |
| UI screenshot / static visual QA | Astra high | Opus high; Carbon medium (MMMU-Pro 89) | |
| Research and factual answers | Neon high | Helium high for fast grounded lookups over supplied sources | never unsupervised: Astra, Fable, Sol, Ember, DeepSeek |
| Long-context multi-document reading | Astra high | Neon high; Sonnet xhigh if the owner lifts the Sonnet rule | Opus and Carbon weak on MLCR; Astra MLCR unscored, verify on first use |
| Data analysis, scientific pipelines | Astra high | Neon high; Opus high for business analysis | |
| Prose, docs, social copy, Hinglish | Opus high | Astra medium for short punchy social copy | no unedited Gemini prose (slop 68-73); Hinglish bake-off |
| Legal / PDF / contract issue-spotting | Astra high + Neon high verification | none | all models under 18% on Harvey LAB: human review |
| Agentic browser / tool workflows | Neon medium | Helium high; Ember max for deterministic fan-out | |
| Mechanical fan-out with a deterministic check | Ember max | Haiku xhigh (single-shot extraction only, each agent at or under 100K context); Astra low inside GPT quota | Ember is paid Meta API after 2026-12-15 |
| Scouts / quick codebase reads | Astra low | Astra medium; Helium low/medium for grounded or video/audio scouting | |
| Fable 5.2 | owner request only, at most high | | |

## Image models

Use them through the subscriptions where possible. Direct API calls are billed by tokens and need a project that already has the key.

| Model | Best for | Limits |
|---|---|---|
| Nano Banana 3 (`gemini-nano-banana-3`) | Photoreal objects, transparent cutouts, splitting a picture into layers, masked edits, up to 8K, up to 14 reference images. Task `svg_layering` returns an editable layered SVG plus a PNG preview, in one turn without tools (`v1beta`, paid key, allow 300 s). | Layer splitting gives PNG files, not vectors. |
| GPT Image 2.6 (`gpt-image-2.6-sunburst` for detail, `gpt-image-2.6-flare` for speed) | Exact short text, precise "change only this" edits, custom sizes. | SVG output is for the Image API only, needs project access, and adds the authoring model's tokens. |

- Ask GPT Image for one change per turn.
- Check which model really drew the picture (see the note on Helium image routing above).
- People check every word, number, label and logo. Code, not the image model, owns facts, charts and long text.
- A model-made SVG is untrusted code. Before it goes on a page, refuse script, `foreignObject`, event attributes and outside links, prefix its ids and classes, and make it work without hover and with reduced motion.
- A project's own art rules win.

## Retired and overflow-only

- **Sol:** overflow only if Astra allowance runs out (Astra has 3x the included allowance, so Sol only makes sense below one-third of Astra's cost at equal or better score, which it never is).
- **Terra:** retired at all efforts.
- **Hydrogen, Luna, DeepSeek, Muse Spark 1.3, Grok 4.7, Hy4 Flash:** retired.
- **Carbon medium:** overflow only, or MMMU-Pro vision tasks.
- **Sonnet:** owner request only.

## Comparisons before expanding a role

Use matched tasks and permissions. Record quota where reported, time to verified
success, failed attempts, escalation and first-pass quality. A trial is not a
new default. Keep family independence and all existing risk gates.

1. Astra medium vs Astra high on real worker tasks (quota % per task on the Pro 100 meter).
2. Neon high vs Neon medium vs Carbon medium (`agy` worker; check whether Carbon and Neon share a quota bucket).
3. Astra high vs Astra xhigh.
4. Video (confirmation; Astra is already the default): Astra high vs Opus high on one Remotion short; Astra high vs Neon high on one Blender shot; judged by Neon plus the owner.
5. Website: Opus high vs Astra high on one landing page.
6. Hinglish copy: Opus high vs Astra high vs edited Neon high, 5 prompts.
7. Helium XHigh vs Neon High on the same bounded tasks. Check Helium High on grounded source use, media triage, and alternate browser work separately. Keep image-tool trials on hold.
8. Opus 5.6 (`claude-opus-5-6`) high vs medium vs low on matched Claude Code tasks (routine coordination, test-backed implementation, bounded review, narrow check-backed lookups) with first-pass quality, missed defects, retries, escalation, time, tokens, and cost before expanding `medium`/`low` effort defaults beyond routine work.
