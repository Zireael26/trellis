# Web search in Pi

The optional `trellis_web_search` extension uses hosted Codex web search. It
works with Pi's `openai-codex` login from any parent model. The extension
sends the query to `https://chatgpt.com/backend-api/codex/responses` with
`gpt-6.2-sol` and enables only the hosted `web_search` tool for that request.

## Install and use

Install `core-rules/pi/extensions/trellis-web-search.ts` as shown in the
[Pi setup guide](../AGENT_PI_SETUP.md) and sign in to `openai-codex` in Pi.
Use one extension copy per profile. Remove any old launch argument for
`core-rules/pi/web-search/index.ts` and its `TRELLIS_WEB_SEARCH_CONFIG` setting
when moving to this extension.

The tool takes a `query` of 1–4,000 characters and an optional `max_results`
of 1–10 links (default 5). It admits one search at a time with a 90-second
deadline. The default budget is 20 attempts per loaded extension instance,
including failed attempts. Set `TRELLIS_WEB_SEARCH_MAX_CALLS` to an integer
from 1 to 100 before starting Pi to override it.

A successful call requires a completed search, a final answer and a usable
citation link. Answers and source links are untrusted third-party content.
Verify the sources before acting. Missing credentials, rate limits, timeouts,
incomplete streams and missing citations produce explicit status and reason
text. The request uses Pi's registry for its OAuth credential and sends no
conversation history. It follows no redirects and starts no local subprocess.

The Codex client source and Responses documentation describe the hosted tool
and streaming events. Account-specific availability of this Pi integration
requires a live check. [Codex hosted web search](https://github.com/openai/codex/blob/rust-v0.173.0/codex-rs/core/src/tools/hosted_spec.rs) ·
[Responses web search](https://developers.openai.com/api/docs/guides/tools-web-search)

## Codex sessions

For work already running on Codex, start the session with `codex --search` to
enable its native search. This uses the session's Codex login and its own tool
configuration.

## Remove the extension

To turn the Pi tool off, run `scripts/install-pi-web-search.sh remove` from a
Trellis source checkout. The installer moves the extension out of Pi's
extension directory and keeps a backup. The installer refuses known retired
builds.
