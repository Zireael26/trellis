# Presets

Presets are opt-in rule layers that sit on top of Trellis's parent rules. Each preset is a single markdown file under `core-rules/presets/<name>.md`. Projects declare which presets they want via the `presets` array in their `trellis.config.json` (or root-level project config), and `onboard-project.sh` seeds parallel symlinks under both `.claude/rules/` and `.agents/rules/` so the harness loads them alongside the canonical `trellis.md`.

Presets exist for one reason: **two projects under Trellis sometimes need genuinely different rules**, and the right answer is neither "duplicate the rules in every project's local `CLAUDE.md`" nor "stuff every option into `core-rules/CLAUDE.md`". Presets are the middle ground — opt-in profiles a project chooses.

---

## Priority order (conceptual — rules are additive)

Claude Code and Codex both load every file under `<project>/.claude/rules/` and `<project>/.agents/rules/` and concatenate the content into the agent's prompt. There is no engine-level override; the "priority" below describes how an agent should resolve apparent conflicts between layers, not a mechanical last-wins rule.

1. **Parent rules** (`core-rules/CLAUDE.md`) — the canonical Trellis discipline. Always loaded.
2. **Presets** (`core-rules/presets/<name>.md`) — opt-in layers. Array order in the project config is also conceptual (later entries are more specific).
3. **Project-local** (`<project>/CLAUDE.md`) — most specific; the agent should give it the most weight when prose contradicts a higher-up layer.

In practice, presets *extend* parent rules with extra discipline (compliance-strict) or *carve out* explicit relaxations (experimental-loose). They never silently contradict — every relaxation is named under "Carve-outs" with a cited reason.

---

## Available presets

| Preset | Posture | Use when |
|---|---|---|
| [`compliance-strict.md`](./compliance-strict.md) | Tighter discipline | Project handles regulated data, audited deploys, or a customer contract that mandates specific controls. |
| [`experimental-loose.md`](./experimental-loose.md) | Lighter ceremony | Throwaway prototype, hackathon project, internal-only spike — the surgical-default is overkill. |

More presets land here over time as different projects' needs surface. Two-project minimum before a new preset is shipped (matches the Rule of Three for parent rules, scaled down because presets are opt-in).

---

## Adding a preset to a project

1. Pick a preset from the table above (or write a new one — see "Authoring a new preset" below).
2. Add its name to the `presets` array in the project's `trellis.config.json`:

   ```json
   {
     "trellis_root": "/abs/path/to/trellis-instance",
     "projects_root": "/abs/path/to/projects",
     "...": "...",
     "presets": ["compliance-strict"]
   }
   ```

3. Link `<project>/.claude/rules/preset-<name>.md` and `<project>/.agents/rules/preset-<name>.md` to `<trellis-runtime>/core-rules/presets/<name>.md` (or re-run `onboard-project.sh` on a freshly-onboarded project). Claude Code and Codex load those links natively; pi shares the Codex `.agents` surface and reads the same managed `preset-*.md` links.

Remove a preset by deleting its entry from the array and removing any preset symlinks no longer declared in the config.

---

## Authoring a new preset

Presets are short, opinionated, scoped. A good preset:

- Is **single-purpose** — covers one axis of discipline (compliance, experimentation, performance, accessibility). Two unrelated changes belong in two presets.
- Is **short** — under 50 lines. Anything longer probably belongs in `engineering-process.md` or a project-local rule.
- **Cites a reason** — what's the customer contract / risk / experiment context that justifies the layer? Future-you needs the context.
- **Doesn't fight the parent** — extends or carves out, never directly contradicts. If you find yourself overriding a parent rule wholesale, the parent rule itself probably needs revision.

Conventional structure:

```markdown
# Preset: <name>

**Posture:** strict | loose | balanced
**Purpose:** one-sentence reason this preset exists
**Use when:** the conditions a project should match before enabling this

---

## Additions

Rules that extend the parent discipline. Each rule has a one-line *why*.

## Carve-outs

Parent rules this preset relaxes or makes optional. Each carve-out names the parent rule by section and gives the reason.

## Notes

Anything that doesn't fit elsewhere. Refer to ADRs or `gotchas.md` entries that motivated this preset, if any.
```

Drop the new preset at `core-rules/presets/<name>.md`. Add a row to the "Available presets" table in this README. Open a PR; reviewers check that the preset is single-purpose, short, doesn't contradict the parent, and has a real reason to exist.

---

## Always-ask additions in presets (optional)

Presets MAY declare YAML frontmatter at the top of their file to add classes of work to the always-ask list (`core-rules/autonomy.md`):

```yaml
---
always_ask_add:
  - production deploys
---
```

- `always_ask_add` — one entry per line, each naming work the agent must bring to the owner before acting while the preset is active. Entries are additive across active presets and can only widen the owner list, never narrow it.

Keep a `---` frontmatter block even when a preset adds nothing (`always_ask_add: []`): 1.6.x `show-config.sh` exits 4 on an active preset without one, and the Mac and laptop may run different releases during rollout.

| Preset | always_ask_add |
|---|---|
| `compliance-strict` | architectural changes, production deploys, external or customer-facing changes |
| `experimental-loose` | (none) |

---

## Drift audit

An optional operator preset-drift check can compare each registered project's `presets` array against the symlinks actually present under `.claude/rules/` and `.agents/rules/`. Mismatches are reported:

- **critical** — config declares a preset but the symlink is missing (or points somewhere unexpected). The preset's discipline isn't loading.
- **warning** — symlink exists but the config doesn't list the preset (stale; remove the unused preset symlink).
- **info** — project has no `presets` array. Acceptable; most projects don't need a preset.

The drift audit is read-only.
