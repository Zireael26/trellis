# gotchas-operational — situational hazards, with the observation count

Fleet-observed gotchas that fire only in a specific situation, kept out of the
per-session rules so they cost nothing on the turns they do not apply to. Each
one below was paid for by a real incident; the observation count is part of the
rule. `core-rules/CLAUDE.md` carries the trigger and points here. Read the
matching entry when you are in that situation.

## Working inside a git worktree

A git worktree is a **tracked-content-only checkout, not a clone**: gitignored
files, inheritance symlinks, `node_modules`, and build caches are absent or
root-scoped, and they silently break skills, lint, and typecheck.

- Confirm which checkout you are in (`git rev-parse --show-toplevel`) before any
  path-sensitive operation.
- Never run `git clean -fd`, `git checkout .`, or `git commit --amend` against
  shared or canonical state without attributing every untracked or staged
  entry — files you do not recognize are almost certainly another worktree's
  in-progress work. *(observed across 4 projects)* On Claude the common
  force forms of `git clean` (named flag clusters carrying `f`, plus
  `--force`), `git checkout .` and its `HEAD`/`--` equivalents, the
  worktree-touching `git restore .` forms, `git commit --amend` and the
  `gh pr merge` squash forms (`--squash`, `-s` and combined clusters such as
  `-ds`/`-sd`) are also denied by the release settings
  (`core-rules/templates/claude-settings.local.json` `permissions.deny`,
  1.6.2 map A8 / F9) — attribution by dry run first (`git clean -nd`) stays
  available, including a scoped dry run whose path or `-e` pattern contains
  an `f` (`git clean -nd frontend/`, `git clean -n -e .fx`): the rules name
  whole `f` clusters, not any later `f` in the command. A dry run whose own
  cluster carries `f` (for example `git clean -fdn`) is still denied, so
  spell it `-nd` or `--dry-run`. Index-only `git restore --staged .` (or
  `-S .`) is not denied. The settings glob cannot tell a mid-command
  `--amend` from a commit message that mentions `--amend`, so
  `git commit <args> --amend <more args>` is not settings-denied (this prose
  still forbids amending) and messages naming `--amend` stay committable;
  the short `gh` clusters are anchored to a flag position (start, end, or
  before another flag), so merge-message text naming `-s` after `--body` or
  `-t` stays committable too.
  Native guard parity on every harness is still pending (N6); until it
  lands, the settings deny is the Claude-side backstop and this prose
  carries the rest.
- Never undo a probe with `git checkout -- <file>` (it discards every unstaged
  edit in the file, not just the probe) or `git stash -u` in a live or shared
  worktree (`-u` sweeps up other agents' untracked files, and every worktree of
  a repo shares one stash stack). Remove the probe by hand or copy the file
  aside first; if you must stash, record the stash commit SHA and restore by it.
  Neither form is settings-denied: the hazard is the live/shared-worktree
  condition, which a command glob cannot see, so both stay prose until the
  native guard (N6) can condition on checkout state.
  *(3 projects, 2026-08-27 to 2026-11-19)*
- In a pnpm workspace, pin `enableGlobalVirtualStore: false` in
  `pnpm-workspace.yaml`. A machine-global `true` reaches the gate too, and its
  links drop peer-resolved subpaths in fresh worktrees: hundreds of phantom
  type errors that a cached green typecheck hides. After the pin lands,
  reinstall each existing worktree with a frozen lockfile.
  *(5 projects, 2026-10-04 to 2026-11-24)*

## Cloud provisioning: region, zone, and quota

Before committing to a region, zone, or machine family, verify the **specific**
capability you need is available there: model serving, machine-type and disk
support, and the per-region quota bucket.

Global signals (`effectiveLimit=-1`) and other regions lie about the target
region. `asia-south1` in particular is on limited rollouts.

*(observed across 3 GCP projects)*

## Container runtime

The Mac runs **no container runtime**: do not start Colima or Docker Desktop
there. Colima runs only on the Linux laptop. A Docker-backed suite runs on the
laptop, or the Mac run records it as a scoped skip with reason
`colima-laptop-only` — never as a pass. An installed but dormant Docker Desktop
is not a problem; starting it can silently flip the global context to
`desktop-linux`.

On the laptop, export `DOCKER_HOST` as the Colima socket (`colima status`
prints it) in the login shell environment. Trellis forwards it to project hooks
but deliberately does not forward `DOCKER_CONTEXT`. GUI and IDE git clients may
not inherit the login-shell export; configure their environment separately.

*(owner ruling 2026-12-02; earlier, a Colima migration and a Docker Desktop
context flip)*

- A suite that starts a disposable container removes it, in a trap that also
  fires on interrupt, with `docker rm -fv` so its anonymous volumes go too, and
  clears a stale one of the same run-owned name before starting. Otherwise a
  killed gate leaves its database running and the next run fails "unreachable",
  and anonymous volumes pile up by the hundred. Remove only what the run
  created, by name or label — never a shared or named data volume.
  *(4 projects, 2026-09-02 to 2026-12-01)*

## Shell: exit status and wait loops

- Never read `$?` after `cmd | tail` or `cmd | head`: it is the last stage's
  status, so a failed gate, push, or adopt reports 0, and the trim can drop a
  gate's first-line `BLOCKED:` reason. Keep the full output in a log and check
  the command's own status (`set -o pipefail` or `${PIPESTATUS[0]}`). Confirm a
  push with `git ls-remote <remote> refs/heads/<branch>` against the SHA you
  meant to push. *(3 projects, 2026-08-31 to 2026-11-19)*
- A full-argv substring wait loop (matching command lines instead of a PID or
  exact executable name) matches its own shell argv and unrelated processes
  carrying the string, so it never exits or reports a dead process alive. Wait
  on a recorded PID (`while kill -0 "$pid" 2>/dev/null`) or match the exact
  executable name (`pgrep -x <name>`). *(3 projects, 2026-07-29 to 2026-10-03)*

## Test receipts and verification scope

- A required test receipt shows nonzero executed and collected counts plus the
  failure summary. Exit 0 with zero tests, a collection or import abort, a
  filter that selected nothing, or exit 127 (runner not found) is a non-result,
  not green. A deliberately empty optional selection says so.
  *(5 projects, 2026-07-03 to 2026-11-01)*
- Verification covers every consumer of a changed shared artifact (fixture
  helper, schema, payload, shared type), not only the owning module, plus the
  gate's own command set (the root targets pre-push or CI runs), not only the
  lane's checks. *(3 projects, 2026-08-27 to 2026-12-01)*

## Scratch files and the home directory

Fires whenever an agent needs a file outside the repo, on the Mac or the laptop.

- Never create a new top-level directory in the home folder (`~`).
- Throwaway, same-session files go in the session scratchpad.
- Anything that must survive a reboot goes in `~/scratch/<project>/<YYYYMMDD>-<topic>/`
  (policy: `~/scratch/README.md`). Create `~/scratch` if it is missing; it is the
  sanctioned location.
- Durable results go in the repo (`notes/`, `docs/`), not in `~/scratch`.
- `~/scratch/reap.sh` lists top-level `~/scratch` entries idle for 14 days that
  have no `.keep` file; `--apply` moves them to the Trash. An entry that must
  stay gets a `.keep` holding a one-line reason. `trellis doctor` runs the dry
  run and reports its list as a warning; only the operator applies it.

*(owner rule 2026-12-07, after agent scratch piled up as top-level directories in `~`)*

## Shared credentials

Fires before a deploy, and only then — which is why it lives here rather than in
the always-injected constitution.

- A token shared by several projects (one deploy token for a hosting team account serving several sites) has ONE canonical source: exported from your shell profile (`~/.zshenv` or equivalent), Keychain-backed where the platform supports it. Never duplicate it into per-project `.env.local` — copies go stale independently and the freshest one becomes unfindable.
- Per-project `.env.local` is only for credentials scoped to that one project or account.
- Before any deploy, verify the token works (the provider CLI's `whoami` equivalent, against that token). If it is invalid the canonical source is stale — tell the operator to refresh it (macOS Keychain: `security add-generic-password -U -a "$USER" -s <service> -w <token>`); never silently fall back to a token found in some project's env file.
- Stale copies of a now-centralized token in `.env.local` files are cleanup candidates — flag them, don't use them.

*(one canonical source per shared token; observed after copies in three project `.env.local` files diverged)*
