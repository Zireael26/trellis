---
description: On-demand primer drift report — check pinned SHAs, verify entry points exist, and report FRESH/WARM/STALE drift flags
argument-hint:
---

# Primer audit (on demand)

You are auditing every primer in `<canonical-root>/.claude/primers/` (or `<canonical-root>/.agents/primers/` in a Codex-only attachment) on demand. Primer indices are no longer auto-injected at `SessionStart`; run `/primer-check` whenever you need drift flags across the project's primers. This is a fast structural check, not a content review.

## Steps

### 0. Resolve the canonical project root

Run `git rev-parse --git-common-dir` and take its parent — that is the canonical repo root. All primer file operations happen at `<canonical-root>/.claude/primers/` (falling back to `<canonical-root>/.agents/primers/` when `.claude/primers/INDEX.md` is absent). Same pattern as the context-log hooks (`_se_repo_root` in `core-rules/hooks/lib/deps.sh`).

### 1. Run the deterministic drift library

Use the shared `hooks/lib/inject-primer-index-core.sh --check` library linked into the attached checkout (it enforces bounded brace/glob expansion, skips `INDEX.md` comment/fence blocks, and computes commit-count drift flags):

```bash
root="$(cd "$(git rev-parse --git-common-dir)/.." && pwd -P)"
for core in \
  "$root/.claude/hooks/lib/inject-primer-index-core.sh" \
  "$root/.codex/hooks/lib/inject-primer-index-core.sh" \
  "$root/.trellis/runtime/core-rules/hooks/lib/inject-primer-index-core.sh"; do
  if [ -f "$core" ]; then
    bash "$core" --check
    break
  fi
done
```

If no primers directory exists or it only contains the template `INDEX.md`, the helper reports `"no primers, nothing to audit"` — echo that and stop cleanly. If the helper is unavailable in an unattached repository, perform the equivalent checks in step 2 directly.

### 2. Checks performed for each primer

The goal is fast triage — don't read full primer contents unless something fails.

**a. Frontmatter sanity.** The primer must have:
- `pinned_to: <sha>` (40-char or short SHA)
- `slug: <feature-slug>` matching the filename
- A `purpose:` value (the text after `purpose: `) under 200 characters; ≤180 is the working target, as in the template

Missing or malformed frontmatter → flag as `BROKEN`.

**b. Pinned SHA reachable.** `git cat-file -e <sha>^{commit}` — failure means the SHA was rebased or force-pushed away. Flag as `UNREACHABLE_PIN`.

**c. Entry points exist.** Parse the `## Entry points` section (heading case-insensitive; missing section → `NO_ENTRY_POINTS`). For each path listed, run `test -e <path>`; a `{a,b}` or `*` span counts as present if any expansion exists (bounded to ≤2 brace groups, ≤64 expansions per span, ≤256 pathspecs per primer), and a backticked identifier with no slash and no dot is not a path. Missing files → flag as `MISSING_PATHS` and list which.

**d. Drift volume since pin.** Compare entry points at `<pinned_sha>` and `HEAD` (`git diff-tree --name-only -r <pinned_sha> HEAD -- <entry-point files>`), then count commits touching entry points since the pin (`git rev-list --count <pinned_sha>..HEAD -- <entry-point files>`) when they differ. Bucket:
- identical tree at pin and `HEAD` → `FRESH`
- 1–10 commits (or diverged tree with 0 forward commits) → `WARM`
- 11+ commits → `STALE`

**e. INDEX consistency.** Verify every primer file has a line in `INDEX.md`, and every line in `INDEX.md` points to an existing primer file. Flag mismatches as `INDEX_DRIFT`.

### 3. Report

Output a compact table grouped by status, most-broken first:

```
BROKEN          —  primer-x             (no pinned_to frontmatter)
UNREACHABLE_PIN —  primer-y             (sha abc1234 not in repo)
MISSING_PATHS   —  primer-z             (src/old/foo.py +1 more)
NO_ENTRY_POINTS —  primer-n             (primer missing ## Entry points section)
INDEX_DRIFT     —  primer-w             (file exists but not in INDEX.md)
STALE           —  primer-a             (47 commits since pin)
WARM            —  primer-b             (3 commits since pin)
FRESH           —  primer-c, ...

Suggested actions:
- BROKEN/UNREACHABLE_PIN/MISSING_PATHS/NO_ENTRY_POINTS: run /primer-refresh, may need full /primer rewrite
- INDEX_DRIFT: reconcile INDEX.md with the primers directory
- STALE: run /primer-refresh when next working in this area
- WARM: probably fine, refresh opportunistically
- FRESH: nothing to do
```

### 4. Do not auto-fix

This command reports only. The user decides what to refresh, and refreshes happen through `/primer-refresh` so they can confirm changes.

## Constraints

- Do not modify any primer file.
- Do not modify `INDEX.md` (even if it has drift — surface, don't fix).
- Cap report length. If there are 50+ primers, summarize `FRESH` as a count and show only the non-FRESH ones in detail.
- This should be fast. Spans or entry-point lists exceeding the expansion caps are reported unchecked (`UNKNOWN`), never expanded unbounded.

<!--
Canonical-root lineage: `git rev-parse --git-common-dir`, parallel to
`_se_repo_root` in `core-rules/hooks/lib/deps.sh`.
-->
