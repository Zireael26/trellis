# Reference — review tiers

Authoritative for the merge gate's Review row (`core-rules/skills/process-gate/scripts/check-review.sh`, spec 087 W4 and W8). Every change needs a review before merge; how much review depends on the tier the gate computes from the changed paths.

## Tiers

| Tier | Paths | Required for the exact head |
|---|---|---|
| **High** | auth, billing, schema and migrations, credentials and secrets, the gate-config namespace, hook registrations and repo automation, Trellis hooks, native code and its seal, release and publication scripts, the merge path | one cross-family `APPROVE` verdict recorded at tier `high`, and an owner approval |
| **Ordinary** | everything else | one fresh-context verdict (`APPROVE`, or `DEGRADED`) from any family, and a green gate |

A `CHANGES` verdict for the head blocks at either tier.

## How the tier is computed

- Paths come from `git diff --name-only --no-renames -z <range>`, so a deleted file and both sides of a rename count. (`pg_diff_files` is not used: it drops deletions.)
- Each path is folded (NFKC, then casefold) and matched against the map below. A path with any non-ASCII byte is high.
- Patterns match the whole folded path: `**/` is zero or more directories, `*` and `?` stay inside one path component, and a pattern with no `/` matches the file name at any depth.
- Only paths decide. The PR title, body, labels, commit messages and any classifier output are ignored. A stated tier (`tier: high` in the Risk section, or a verdict recorded at `high`) that is higher than the computed one is honoured; a stated tier lower than the computed one is a warning. No model takes part in the decision.

## The map

The release default is `PG_RELEASE_HIGH_RISK_PATHS` in `core-rules/skills/process-gate/scripts/check-review.sh` (read it there; this list summarizes it): `**/auth/**`, `**/authn/**`, `**/authz/**`, `**/oauth/**`, `**/billing/**`, `**/payments/**`, `**/migrations/**`, `**/migrate/**`, `**/alembic/**`, `**/schema/**`, `schema.prisma`, `schema.sql`, `**/secrets/**`, `**/credentials/**`, key files (`*.pem`, `*.key`, `*.p12`), the gate-config namespace (`.claude/**`, `.codex/**`, `.agents`, `.pi` and `.trellis` trees, `.trellis.json`, `.env*`, `.envrc`, the secrets allowlist, scanner config, audit baselines), `.husky/**`, `.githooks/**`, `.github/**`, and the Trellis-owned hooks, native code, VERSION, process-gate and security-gate skills, release, publication and merge scripts (including `scripts/lib/release*`, `scripts/gen-guard-rules.py` and the hook and template sync scripts).

A project adds paths with `PROCESS_GATE_HIGH_RISK_PATHS` in `process-gate-local/local.config.sh`. It is gate config, read from the range base like the rest of that file, so a branch cannot lower its own tier by editing it, and it can only add to the release map. Glob values must be quoted, because `pg_config_token` refuses `*` in a bare word:

```bash
PROCESS_GATE_HIGH_RISK_PATHS=( "infra/**" "**/pricing/**" "src/permissions.ts" )
```

## Verdict format

Reviewers post verdicts as PR comments or reviews (one line each, any number per comment); the gate reads them through `gh` with each poster's login:

```text
review: <tier> <family>/<model> <APPROVE|CHANGES|DEGRADED> <full head sha>
```

For example `review: high google/gemini-4-neon APPROVE 3f86bdcb3…` (the full 40-character SHA). A comment line that starts `review:` but does not parse is ignored with a warning. Dismissed reviews do not count.

- A verdict in the PR body never counts: the PR author edits the body. The gate notes one there and ignores it.
- Lines inside a fenced code block or a blockquote are quoted text, never verdicts. A comment line that merely starts `review:` (chat such as "review: looks clean") is ignored; only a line that starts `review: high` or `review: ordinary` and does not parse warns.
- A verdict counts only from a poster with write, maintain or admin permission on the repo; a deleted account never counts.
- A verdict from a login that wrote the change is refused: the PR author, the head commit's author or committer, or the author of a carried head (below). The exception is a login that speaks for the owner: the owner of a User repo, or an admin of an Organization repo.
- Every lookup (owner, owner type, permission, commit author) that fails refuses, as for owner approvals.

**Residual limit.** Agents post comments and push commits under the owner's GitHub login (or, on an Organization repo, an admin's), so when author, reviewer and owner are one login, a login check cannot tell author from reviewer or one model family from another. The `<family>/<model>` field is then the reviewer's own statement. That is why high tier also needs the owner's approval line, which only the owner writes: the verdict alone never opens a high-tier merge.

- `DEGRADED` is what a same-family reviewer writes (Claude reviewing Claude-produced work, F13b). It counts as the fresh-context review on ordinary tier. On high tier it does not satisfy the cross-family requirement, and the PR waits for a verdict from another family or for the owner.
- A verdict recorded at `ordinary` does not count on a high-tier change: the reviewer held it to the wrong bar.
- An agent's verdict is never an owner approval.

## Owner approval (high tier)

A comment or non-dismissed review on the PR, authored by the repository owner (or, for an organization-owned repo, a login with admin permission), holding the line `owner-approved: <full head sha>`. The existing `gate-config-approved: <full head sha>` line counts too, so a change that is both gate config and high tier needs one owner line. It is read through `gh` exactly like `gate-config-approved`. Only the owner writes it; agents never post, apply or script either line.

## Approvals lapse on a new push

Every verdict and approval names the head SHA, so a new push lapses them all. A re-review covers `old-head..new-head` and records a verdict for the new head; the gate checks the SHA, not the reviewed range. GitHub review approvals play no part in the gate.

One exception (OQ-4): fresh-context verdicts, never owner approvals, carry from head A to head B when B is a two-parent merge whose first parent is A, whose second parent is an ancestor of the repository's default-branch tip (resolved by `lib/default-branch.sh`, never from the left side of `--range` and never as a hardcoded `origin/main`), and `git merge-tree --write-tree A B^2` yields exactly B's tree. That proves B is A plus a clean merge of reviewed default-branch history. An extra line in the merge, a conflict, or an unmerged side branch as the second parent ends the carry; so does a release without the default-branch helper. The merge check still re-runs every suite on B.

## Where it runs

`run-all.sh --mode=merge` runs the Review row after the static rows; a failure is BLOCKED and a warning is NEEDS CHANGES. A payload without `check-review.sh` fails the row. Push mode does not run it. The row fails closed without `gh`, without exactly one open PR at the head, or when `python3 -I` cannot classify the paths. Two kinds of run may leave the row out: a push that targets the default branch (`--target=main`) and `--skip-review`, which herdr-foreman's `accept-branch.sh` passes for local acceptance before a PR exists. Either way run-all first asks gh for open PRs at the gated head (gh resolves the repo through `GH_REPO` or any GitHub remote, whatever its name). If any PR is open, it prints `… ignored: PR #N is open at head <sha>; the Review row runs` and the row runs, whatever flags or target were passed. Only a lookup that succeeds and finds no open PR renders n/a. A missing `lib/pr.sh`, a missing or failing gh, no GitHub remote gh can use, an unresolvable head or a possibly truncated search fails the row closed. A PR merge never passes `--skip-review`. The owner's proven first push to an empty repository renders the row n/a without a lookup (`pr-hygiene.md`, "Reading the PR at merge").

Projects on 1.6.x keep the old rule (cross-family review on everything).
