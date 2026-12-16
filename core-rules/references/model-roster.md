# Model roster

Model names mean the latest version (owner, 16 Dec): when the owner names a model without a version (Astra, Neon, Ember, Opus, ...), it always means the newest released version of that model, today Astra = GPT 6.3 Astra (gpt-6.3-astra). Never assign work to an older version of a named model; when a newer version ships, it replaces the old one automatically.

Updated: 2026-12-14 (owner-approved)

## Routing principles

- **GPT-6.3 Astra 3x allowance rule (2026-12-14):** GPT-6.3 Astra has 3x the included allowance on ChatGPT Pro; Sol and Terra do not. Use Sol only where it costs under one-third of Astra at an equal or better score. Estimated per-effort cost (Artificial Analysis max cost scaled by output tokens; Astra divided by 3): Astra medium (57) at ~$0.36 vs Sol high (55) at ~$0.51 and Sol max (57) at $1.01, so Astra wins at every rung and Sol is overflow only. GPT routes are Astra `low`/`medium`/`high`/`xhigh`.
- **2026-12-14 decisions:** Neon `high` replaces Carbon `medium` as the heavy Gemini worker (Carbon for overflow or MMMU-Pro vision only); Astra returns to normal routing; Terra, Luna, DeepSeek, and Muse Spark are retired; Astra `high` is the default video producer; run the bake-off below before locking defaults.

## Routing table

| Work | Default | Escalation / alternative | Notes |
|---|---|---|---|
| Apex, orchestration, owner-facing writing | Opus high | none | owner cap: Opus never above high; delegate heavy solo reasoning and synthesis to Astra high or Neon high |
| Implementation worker (code) | Astra medium (GPT pool; 57, 2.2 min) | Neon high (`agy` pool, heavy autonomous builds); Neon medium for small units | Carbon medium only as quota overflow; Sol only if Astra allowance runs out |
| Hard implementation, debugging, architecture spikes | Astra high | Astra xhigh, then Astra max or cross-family Neon high | ground API/library claims in docs or execution |
| Code review, default | Neon high for GPT- and Claude-written code | Astra high for Gemini-written code | always cross-family |
| Consequential, gate and security review | Neon high + Astra xhigh | Opus high as Claude second opinion | every Astra finding needs `file:line` proof or a repro |
| Video production (Remotion, Blender, ffmpeg code) | Astra high (owner decision 2026-12-14: strong field reports; 6.3 has 3x the included quota) | Opus high (only AA Code2Video score, 1536; Astra unscored) | Blender/3D: Astra high or Neon high |
| Video and audio QA, speech input | Neon high | Astra high for watch-and-fix loops; Hydrogen high/medium for fast grounded audio triage | video+speech input; low hallucination (Neon 85.6% vs Astra 33.7%) |
| Website design | Opus high (direction, structure, copy) | Astra high (implementation); Astra medium for routine UI | no AA web-design benchmark: bake-off |
| UI screenshot / static visual QA | Astra high | Opus high; Carbon medium (MMMU-Pro 89) | |
| Research and factual answers | Neon high | Hydrogen high for fast grounded lookups over supplied sources | never unsupervised: Astra, Fable, Sol, Ember, DeepSeek |
| Long-context multi-document reading | Astra high | Neon high; Sonnet xhigh if the owner lifts the Sonnet rule | Opus and Carbon weak on MLCR; Astra MLCR unscored, verify on first use |
| Data analysis, scientific pipelines | Astra high | Neon high; Opus high for business analysis | |
| Prose, docs, social copy, Hinglish | Opus high | Astra medium for short punchy social copy | no unedited Gemini prose (slop 68-73); Hinglish bake-off |
| Legal / PDF / contract issue-spotting | Astra high + Neon high verification | none | all models under 18% on Harvey LAB: human review |
| Agentic browser / tool workflows | Neon medium | Hydrogen high; Ember max for deterministic fan-out | |
| Mechanical fan-out with a deterministic check | Ember max | Haiku xhigh (single-shot extraction only, each agent at or under 100K context); Astra low inside GPT quota | Ember is paid Meta API after 2026-12-15 |
| Scouts / quick codebase reads | Astra low | Astra medium; Neon low or Hydrogen low/medium for grounded or video/audio scouting | |
| Fable 5.2 | owner request only, at most high | | |

## Retired and overflow-only

- **Sol:** overflow only if Astra allowance runs out (Astra has 3x the included allowance, so Sol only makes sense below one-third of Astra's cost at equal or better score, which it never is).
- **Terra:** retired at all efforts.
- **Luna, DeepSeek** (pending the 2026-12-14 checkpoint test)**, Muse Spark 1.3, Grok 4.7, Hy4 Flash:** retired.
- **Carbon medium:** overflow only, or MMMU-Pro vision tasks.
- **Sonnet:** owner request only.

## Bake-off before locking

Same 3-5 real tasks per comparison; log quota delta, wall time, and first-pass success:

1. Astra medium vs Astra high on real worker tasks (quota % per task on the Pro 100 meter).
2. Neon high vs Neon medium vs Carbon medium (`agy` worker; check whether Carbon and Neon share a quota bucket).
3. Astra high vs Astra xhigh.
4. Video (confirmation; Astra is already the default): Astra high vs Opus high on one Remotion short; Astra high vs Neon high on one Blender shot; judged by Neon plus the owner.
5. Website: Opus high vs Astra high on one landing page.
6. Hinglish copy: Opus high vs Astra high vs edited Neon high, 5 prompts.
