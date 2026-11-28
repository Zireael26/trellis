# Reference — Web agent & LLM readiness

Sources:
- https://developers.google.com/search/docs/fundamentals/ai-optimization-guide
- https://developers.google.com/search/docs/appearance/ranking-systems-guide#exact-match-domain-system
- https://developer.chrome.com/docs/lighthouse/agentic-browsing/scoring
- https://isitagentready.com/
- https://developers.cloudflare.com/fundamentals/reference/markdown-for-agents/
- https://developers.cloudflare.com/ai-search/how-to/search-for-agents/
- https://www.rfc-editor.org/rfc/rfc10008.html

Captured: 2026-11-28. **Re-verify quarterly** — next review: 2027-02-28.

## Trellis stance (load-bearing)

**Adopt:**

- For sites with substantive public docs, recommend a root `llms.txt` as
  signage pointing to canonical docs. It is non-scoring in `aeo-gate`:
  its presence or absence cannot change status or trigger remediation.
- Valid `robots.txt` with explicit AI-crawler directives (allow or deny per
  policy) and a `Sitemap:` reference.
- XML `sitemap.xml`.
- Semantic HTML + a clean accessibility tree (defers to `web-a11y.md`).
- OpenGraph metadata (already covered by `web-seo.md`).

**Project opt-in for now:** No mandatory core-gate check for the features
below until n=2 registered projects have enabled the feature in question.
Canonical HTML is sufficient for projects that don't need them.

- WebMCP integration / MCP server card.
- x402, UCP (Universal Commerce Protocol), ACP (Agentic Commerce Protocol),
  Business Agent.
- Markdown content negotiation and agent-discoverable site search.

**Never do (Google's negatives, preserved):**

- AI-rewriting content for LLM-specific phrasing.
- Chunking content into tiny pages to seed AI snippets.
- Fake brand mentions / inauthentic citation farms.

Trellis also rejects Exact Match Domain (EMD) gimmicks: don't choose a
keyword-matching domain as a ranking shortcut.

## Why this stance — Google, Lighthouse, and Cloudflare

| Source | `llms.txt` stance | Other agent-readiness signals |
|---|---|---|
| Google AI Optimization Guide | Google Search ignores it; it neither helps nor hurts visibility. | No AI-specific markup or rewriting required. |
| Lighthouse Agentic Browsing (Chrome team) | Rewards presence under experimental Stability and Discoverability audits. | Audits WebMCP and agent-facing accessibility. |
| Cloudflare `isitagentready.com` | Not listed as a check in the published checklist. | Checks Markdown negotiation, Search for Agents, and protocol discovery. |

A Lighthouse check is not evidence of better retrieval or search ranking.
If a project ships `llms.txt`, keep it a small index of canonical docs.

## `llms.txt` — minimal shape

A `/llms.txt` at the site root. Single file. Markdown. Points to canonical
human-readable docs already on the site; does **not** duplicate them.

```
# <project name>

> One-sentence project description.

## Docs

- [Getting started](https://example.com/docs/getting-started): one-line description.
- [API reference](https://example.com/docs/api): one-line description.

## Optional

- [Changelog](https://example.com/changelog): release history.
```

No `llms-full.txt`. No AI-only Markdown mirrors. The point is signage, not
a new content surface.

## Cloudflare agent-readiness features (project opt-in)

**Markdown for Agents** converts eligible HTML at the edge on the same
canonical URL. Request `Accept: text/markdown`; verify the converted response
has `Content-Type: text/markdown` and `Vary: Accept` (or `Accept` among the
`Vary` values) so caches that honor it keep Markdown and HTML separate.
Check both variants and keep the facts and links aligned with canonical HTML.

**Search for Agents** (beta) indexes public site content in Cloudflare AI
Search. `GET /.well-known/search?q=…` returns raw Markdown chunks with source
references and relevance scores, not a generated answer. HTML advertises it
via `<meta name="agent:instructions">`, `<meta name="agent:endpoint">`,
`<meta name="agent:method">` (`GET`), and `<meta name="agent:documentation">`.
With both features enabled, Markdown carries the same fields under `agent:`
in YAML frontmatter. The endpoint also accepts IETF RFC 10008 HTTP `QUERY`,
a safe, idempotent method that carries the search text in a `text/plain` body
or an `application/json` body with a `q` field.

## `robots.txt` — AI bot directives

Universal recommendation across Cloudflare quick-wins and Lighthouse SEO.
Shape:

```
User-agent: *
Allow: /
Disallow: /api/private/

# AI-related directives — set per project policy
User-agent: GPTBot
Allow: /

User-agent: ClaudeBot
Allow: /

User-agent: Google-Extended
Allow: /

Sitemap: https://example.com/sitemap.xml
```

Default policy per registered project: `Allow` for AI-related `User-agent`
tokens (GPTBot, ClaudeBot, Google-Extended, PerplexityBot). Flip to `Disallow`
only if the project has an explicit reason — paid-content gate,
private-data exposure risk, or product-side decision. Check each provider's
current purpose for the directive; training and search indexing differ.

## Semantic HTML + accessibility tree

Emerging agentic browsers (the category Google's guide flags) parse DOM,
accessibility tree, and screenshots. The best preparation is already in
`web-a11y.md`: WCAG 2.2 AA baseline, semantic landmarks, accessible names
on every interactive control, proper heading hierarchy. No new surface
needed; reuse the a11y work.

Don't add JSON-LD / schema.org markup just for AI consumption. See
`web-seo.md`: ship it only when it earns a rich result you want.

Use `aeo-and-agent-readiness` for Cloudflare Agent Readiness and decision-driven AEO, and `good-css` for modern CSS.
Manage these skills with `trellis skills` in the Spec 049 operator store (`$TRELLIS_HOME/skills/`), not Trellis's always-loaded core.

Cross-references: `web-seo.md` (human-search SEO, the foundation),
`web-a11y.md` (semantic HTML + a11y tree shared with agentic browsers).
