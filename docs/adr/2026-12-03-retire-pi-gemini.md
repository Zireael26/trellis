# Retire Gemini routes through Pi

- Status: accepted
- Date: 2026-12-03

## Context

The owner retired the account used for Gemini through Pi on 2026-12-03.
Gemini occupied authoring, scouting, and independent review seats in the
Herdr foreman. Pi setup also installed the provider and had two extensions
that sent web searches through the same account.

## Decision

1. Remove the Gemini seats, effort rules, Pi agent definition, and setup
   steps. Stop polling Antigravity quota.
   Keep Trellis project attachment for the standalone `agy` CLI. Use the
   subscription directly through that CLI. Roster discovery omits `agy`,
   and the resolver marks `agy` routes for seats still in the active
   catalog as `standalone-agy-only` before checking credentials or quota.
   Older quota reports remain historical data.
2. Use the remaining roster for authoring and reviews. Keep the existing
   independence rules and refutation quorum; a roster with too few
   independent seats reports degraded coverage instead of relaxing them.
   On the portable roster, bounded review comes from a seat outside the
   producer's family, drawn from Sol, Muse (Meta) and DeepSeek, and
   Claude-produced work gets security review from an eligible OpenAI seat
   whose family is not the bounded reviewer's. When no such seat is
   eligible, `security_reviewer` is reported DEGRADED, never silently
   filled. Machine rosters may bind further reviewed seats under the same
   independence rules. This record does not restate eligibility or chain
   order: `resolve-roles.py` and `roles.json` in
   `core-rules/skills/herdr-foreman/` are the authoritative rule. The cases "verdict roles reuse families only where
   independence permits" and "SC6 each portable producer has an
   independent first-pass reviewer and an explicit panel ceiling" in
   `scripts/tests/herdr-task-routing.bats` are worked examples.
3. Use Codex hosted web search in Pi's existing search tool, authenticated
   through Pi's ChatGPT Codex login. Require a completed search and a cited
   answer. Surface failures through the tool result. The extension runs no
   local Codex agent.
4. Retire the separate opt-in search extension. Install the maintained
   `trellis-web-search.ts` from the Pi setup guide.

## Consequences

- Attached projects pick up the agent removal when adopting the release.
  Adoption removes owned links the new plan no longer selects.
- Existing usage records stay in the local store. Active availability
  snapshots and OpenUsage reports exclude Antigravity quota.
- The release needs a native rebuild for the embedded reviewer and session
  context sources. Search transport tests use fixtures. A live Codex
  search receipt is still pending.
