# Reference — Secrets in diff

Authoritative source: `engineering-process.md` §13.1 (Secrets).

## Hard rules

- Never commit `.env*` files (except `.env.example` with placeholder values, no real secrets).
- Never commit `secrets/**`, `*.pem`, `*.key`, `*.keystore`, `*.p12`, `*.pfx`.
- Never commit cloud credentials (`~/.aws/credentials`, GCP service account JSON with private keys, Cloudflare API tokens).
- Never commit OAuth client secrets, JWT signing keys, or database connection strings with embedded passwords.

Any of the above in the diff: **fail**.

## Patterns the validator scans

The `check-secrets.sh` script greps the diff for these patterns. False positives are common; review carefully before dismissing.

| Pattern | Match |
|---|---|
| AWS access key | `AKIA[0-9A-Z]{16}` |
| AWS secret | `aws_secret_access_key\s*=\s*['"]?[A-Za-z0-9/+=]{40}` |
| Generic API key in code | `(api[_-]?key\|secret[_-]?key\|access[_-]?token)\s*[:=]\s*['"][A-Za-z0-9_\-]{20,}['"]` |
| Private key block | `-----BEGIN [A-Z ]*PRIVATE KEY-----` |
| GitHub token | `ghp_[A-Za-z0-9]{36}`, `github_pat_[A-Za-z0-9_]{82}` |
| Slack token | `xox[baprs]-[A-Za-z0-9-]{10,}` |
| Stripe live key | `sk_live_[A-Za-z0-9]{24,}` |
| Anthropic key | `sk-ant-[A-Za-z0-9_\-]{40,}` |
| OpenAI key | `sk-[A-Za-z0-9]{48}` |
| Signed Google or AWS storage URL | `X-(Goog\|Amz)-Signature(=\|%3[Dd])[0-9A-Fa-f]{64,}` |
| Azure signed URL | `([?&;]\|u0026\|%26\|%3[Ff])sig(=\|%3[Dd])([A-Za-z0-9+/]\|%(25)?2[BbFf]){43}(=\|%(25)?3[Dd])` |
| Signed CDN URL (CloudFront, older Google) | `([?&;]\|u0026\|%26\|%3[Ff])Signature(=\|%3[Dd])([A-Za-z0-9~_+/=-]\|%(25)?(2[BbFf]\|3[Dd]\|7[Ee])){64,}` |
| Connection string with password | `(postgres\|postgresql\|mysql\|mongodb\|redis)://[^:@/]+:[^@/]+@` |

A match: **fail** with the file:line and the pattern name. The contributor is expected to remove the file from the diff and rotate the secret immediately. Added, modified or type-changed paths that Git classifies as binary have no text hunks: the gate scans the complete new Git blob as bytes with the same patterns, reports matching files as `file:binary`, and fails as incomplete if it cannot read or scan the blob. A clean binary passes. This byte scan detects contiguous pattern bytes, not compressed, encrypted or UTF-16-encoded secrets; it may report a pre-existing match in a modified binary because it scans the whole new blob.

## False-positive handling

If a match is a documented test fixture, example placeholder, or pattern that genuinely matches non-secret content, add it to `<project>/.claude/skills/process-gate-local/secrets-allowlist.txt` (Codex uses `<project>/.agents/skills/process-gate-local/secrets-allowlist.txt`; when both exist the active harness wins, same as `local.config.sh`). The old `<project>/.claude/skills/process-gate/secrets-allowlist.txt` path (and its `.agents` twin) is linked read-only to the release runtime at attach time, so a project file there refuses attach — move it to `process-gate-local` before attaching. The legacy path is still read with a one-line deprecation notice naming both paths.

The allowlist is gate config: it is read at the BASE of the gated range, so an entry takes effect only once it is on the base branch. A range that adds an entry for its own secret still fails, and a range that changes the allowlist needs the repo owner's `gate-config-approved: <head sha>` on the PR to merge (see SKILL.md). Example allowlist:

```
# One pattern per line. Lines starting with # are comments.
# Format: <relative-path>:<exact-match-regex>
docs/examples/api.md:sk_live_FAKE_PLACEHOLDER_DOCS_ONLY
fixtures/test-keys.txt:.*
```

Allowlisting is auditable in git history. Reviewers should challenge new entries. An entry with no colon, an empty path, or an empty pattern never matches; use an explicit `.*` only when the whole file has been reviewed.

## Environment variable names

Names alone (`DATABASE_URL=`, `STRIPE_SECRET_KEY=`) without values are fine. The validator only flags actual values that look like secrets.

`.env.example` files SHOULD list keys with placeholder values:

```bash
DATABASE_URL=postgres://user:password@localhost:5432/db
STRIPE_SECRET_KEY=sk_test_replace_with_your_test_key
```

Real keys in `.env.example`: **fail**.

## Lockfiles, build artifacts, generated configs

Lockfiles can contain registry tokens and are scanned like other files. For reviewed false positives, add project-relative, segment-aware glob exclusions in the project-owned `process-gate-local/local.config.sh`. `*`, `?` and character classes match within one path segment only; a whole `**` segment matches zero or more directory levels. For example, `fixtures/*.key` excludes direct children only, while `fixtures/**/*.key` also excludes nested files:

```bash
PROCESS_GATE_SECRETS_SKIP_PATHS=(
  "vendor/lockfile.lock"
  "build/output/manifest.json"
)
```

These exclusions cover both secret-bearing paths and added-line patterns, not other gates or the independent gitleaks scanner. Only config at the range BASE is loaded; environment-only values and exclusions added by the gated range cannot suppress its findings. Keep exclusions narrow: all content in a matching path is exempt from this scanner.

## Remediation

If a secret was committed:

1. Stop. Don't push if you haven't already.
2. Rotate the secret in the source-of-truth system (cloud console, GitHub settings, etc.).
3. Remove from the diff and recommit. If already pushed, the secret is leaked — rotation is the only mitigation; rewriting history won't help (caches, mirrors, scrapers).
4. Document in `gotchas.md` with `**Detection:**` describing how it was caught.

## Anti-patterns that broke earlier runs (do NOT repeat)

- **`producer | consumer-with-early-exit` under `set -e + pipefail`** is a SIGPIPE hazard. The consumer's `exit` closes its stdin while the producer is still emitting; the producer receives SIGPIPE (exit 141); `pipefail` propagates the non-zero; `set -e` aborts the script. The pre-v0.5.0 `check-secrets.sh` ran `loc=$(git diff … | awk '… exit')` per pattern hit and silently degraded to zero findings on diffs above ~5KB (full RCA in the v0.5.0 meta-audit addendum 2026-05-20; fix shipped in v0.5.0 via lookup-table refactor). When the consumer must exit early, land the pattern through a temp-file intermediary (compute the producer's output once into `mktemp`, then `awk` over the file), or guard the consumer with `|| true` so the non-zero from SIGPIPE doesn't trip the script. Never as a raw pipe under `set -e + pipefail` with an early `exit` on the consumer side.
