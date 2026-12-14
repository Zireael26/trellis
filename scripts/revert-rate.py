#!/usr/bin/env python3
"""Per-week revert rate for merged PRs on a repo's default branch (spec 087, W13/T3).

A merged PR is a merge commit on the default branch's first-parent chain.
A merged PR counts as reverted when a later commit reachable from the
default tip reverts it, proven one of two ways:

- standard revert: a commit whose body carries ``This reverts commit <sha>``
  (the target may name the merge commit, the PR head, or a commit the PR
  brought in), or
- revert PR title: a commit subject, or a first-parent merge's PR title
  (the first body line of a ``Merge pull request #N ...`` commit, which is
  how the fleet records PR titles), of the form ``Revert "<original>"``
  (also ``Revert: ...`` / ``Revert ...`` for commit subjects) where the
  quoted text names a commit or merge title that the merged PR brought in.

A revert that landed in the same merge as the commit it reverts does not
count: the PR was never reverted after it merged. The merge that brought
the revert commit in is compared with the target's owning merge, and the target is
skipped when they are the same merge.

The default branch resolves, first hit wins: ``--branch``, the
``origin/HEAD`` symref, then ``main``, then ``master`` (local or remote
ref). Spec 087 W15 replaces this with the shared gh-plus-ls-remote helper
once T46 lands; until then a repo whose default is neither main nor
master needs ``--branch``.

Usage: revert-rate.py --repo PATH [--weeks N] [--branch NAME]
                      [--until ISO8601] [--format text|json]
Exit 0 on success (including zero merges), 2 on usage or repo errors.
"""
from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path

REVERT_BODY_RE = re.compile(r"^This reverts commit ([0-9a-fA-F]{7,64})\b", re.M)
REVERT_SUBJECT_RE = re.compile(r'^Revert(?::\s*|\s+)"([^"]+)"')
REVERT_SUBJECT_BARE_RE = re.compile(r"^Revert(?::\s*|\s+)(.+?)\s*(?:\(#[0-9]+\)\s*)?$")
FIELD_SEP = "\x1f"
RECORD_SEP = "\x1e"


def _git(repo: Path, *args: str, check: bool = True) -> str:
    proc = subprocess.run(
        ["git", "-C", str(repo), *args],
        capture_output=True, text=True,
    )
    if check and proc.returncode != 0:
        raise ValueError(produce_error(proc.stderr))
    return proc.stdout


def produce_error(stderr: str) -> str:
    return (stderr or "git failed").strip().splitlines()[-1]


def resolve_branch(repo: Path, explicit: str | None) -> tuple[str, str]:
    """Return (branch name, ref to walk)."""
    if explicit:
        for ref in (explicit, f"refs/remotes/origin/{explicit}"):
            if _git(repo, "rev-parse", "--verify", "-q", f"{ref}^{{commit}}", check=False).strip():
                return explicit, ref
        raise ValueError(f"branch {explicit!r} not found in {repo}")

    head = _git(repo, "symbolic-ref", "-q", "refs/remotes/origin/HEAD", check=False).strip()
    if head.startswith("refs/remotes/origin/"):
        name = head[len("refs/remotes/origin/"):]
        if _git(repo, "rev-parse", "--verify", "-q", f"refs/remotes/origin/{name}^{{commit}}", check=False).strip():
            return name, f"refs/remotes/origin/{name}"

    for name in ("main", "master"):
        for ref in (f"refs/remotes/origin/{name}", name):
            if _git(repo, "rev-parse", "--verify", "-q", f"{ref}^{{commit}}", check=False).strip():
                return name, ref
    raise ValueError(f"no default branch found in {repo} (pass --branch)")


def load_commits(repo: Path, ref: str) -> dict[str, dict]:
    fmt = "%H%x1f%P%x1f%ct%x1f%s%x1f%b%x1e"
    raw = _git(repo, "log", "--format=" + fmt, ref)
    commits: dict[str, dict] = {}
    for record in raw.split(RECORD_SEP):
        record = record.strip("\n")
        if not record.strip():
            continue
        parts = record.split(FIELD_SEP, 4)
        if len(parts) < 5:
            continue
        sha, parents, ct, subject, body = parts
        commits[sha] = {
            "sha": sha,
            "parents": parents.split() if parents.strip() else [],
            "time": int(ct),
            "subject": subject.strip(),
            "body": body,
        }
    return commits


def first_parent_merges(commits: dict[str, dict], tip: str) -> list[dict]:
    merges = []
    seen = set()
    cur: str | None = tip
    while cur and cur in commits and cur not in seen:
        seen.add(cur)
        commit = commits[cur]
        if len(commit["parents"]) >= 2:
            merges.append(commit)
        cur = commit["parents"][0] if commit["parents"] else None
    return merges


def _is_ancestor(repo: Path, anc: str, desc: str) -> bool:
    proc = subprocess.run(
        ["git", "-C", str(repo), "merge-base", "--is-ancestor", anc, desc],
        capture_output=True,
    )
    return proc.returncode == 0


def _expand_sha(repo: Path, short: str, commits: dict[str, dict]) -> str | None:
    short = short.lower()
    hits = [sha for sha in commits if sha.startswith(short)]
    if len(hits) == 1:
        return hits[0]
    full = _git(repo, "rev-parse", "--verify", "-q", f"{short}^{{commit}}", check=False).strip()
    return full or None


def _pr_title(commit: dict) -> str | None:
    """First body line of a GitHub merge commit is the PR title."""
    if not commit["subject"].startswith("Merge pull request"):
        return None
    for line in commit["body"].splitlines():
        if line.strip():
            return line.strip()
    return None


def _quoted_revert(text: str, bare: bool) -> str | None:
    match = REVERT_SUBJECT_RE.match(text)
    if match:
        return match.group(1).strip().strip('"')
    if bare:
        match = REVERT_SUBJECT_BARE_RE.match(text)
        if match:
            return match.group(1).strip().strip('"')
    return None


def find_reverted_merges(repo: Path, commits: dict[str, dict], merges: list[dict], until_ts: int) -> set[str]:
    merge_by_sha = {m["sha"]: m for m in merges}
    head_to_merge = {m["parents"][1]: m["sha"] for m in merges if len(m["parents"]) >= 2}
    subject_to_shas: dict[str, list[str]] = {}
    for sha, commit in commits.items():
        subject_to_shas.setdefault(commit["subject"], []).append(sha)
    # Merge titles name PRs even when no commit carries that subject.
    title_to_shas: dict[str, list[str]] = {}
    for merge in merges:
        for title in (merge["subject"], _pr_title(merge)):
            if title:
                title_to_shas.setdefault(title, []).append(merge["sha"])

    cache: dict[str, str | None] = {}

    def merge_for_commit(sha: str) -> str | None:
        if sha in cache:
            return cache[sha]
        owner: str | None = None
        if sha in merge_by_sha:
            owner = sha
        elif sha in head_to_merge:
            owner = head_to_merge[sha]
        else:
            for merge in merges:
                first, second = merge["parents"][0], merge["parents"][1]
                if _is_ancestor(repo, sha, second) and not _is_ancestor(repo, sha, first):
                    owner = merge["sha"]
                    break
        cache[sha] = owner
        return owner

    def targets_for_quoted(quoted: str, self_sha: str) -> list[str]:
        hits: list[str] = []
        for sha in subject_to_shas.get(quoted, []):
            if sha != self_sha:
                hits.append(sha)
        for sha in title_to_shas.get(quoted, []):
            if sha != self_sha and sha not in hits:
                hits.append(sha)
        return hits

    reverted: set[str] = set()
    for commit in commits.values():
        if commit["time"] > until_ts:
            continue
        targets: list[str] = []
        body_match = REVERT_BODY_RE.search(commit["body"])
        if body_match:
            targets.append(body_match.group(1))
        if commit["subject"].startswith("Revert"):
            quoted = _quoted_revert(commit["subject"], bare=True)
            if quoted:
                targets.extend(targets_for_quoted(quoted, commit["sha"]))
        title = _pr_title(commit)
        if title and title.startswith("Revert"):
            quoted = _quoted_revert(title, bare=False)
            if quoted:
                targets.extend(targets_for_quoted(quoted, commit["sha"]))
        if not targets:
            continue
        # The merge that brought this revert commit in, if any. Computed
        # lazily: most commits carry no revert evidence.
        rev_owner = merge_for_commit(commit["sha"])
        for target in targets:
            full = _expand_sha(repo, target, commits)
            if not full:
                continue
            owner = merge_for_commit(full)
            if not owner or owner == commit["sha"]:
                continue
            # A revert contained in the same merge as its target never
            # reverted a merged PR; it was undone before merge.
            if rev_owner and rev_owner == owner:
                continue
            reverted.add(owner)
    return reverted


def parse_until(value: str | None) -> datetime:
    if not value:
        return datetime.now(timezone.utc)
    text = value.strip()
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    dt = datetime.fromisoformat(text)
    return dt.astimezone(timezone.utc) if dt.tzinfo else dt.replace(tzinfo=timezone.utc)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", required=True, help="path to a git checkout")
    parser.add_argument("--weeks", type=int, default=8, help="window length in weeks (default 8)")
    parser.add_argument("--branch", default=None, help="default branch override")
    parser.add_argument("--until", default=None, help="window end, ISO 8601 (default now, UTC)")
    parser.add_argument("--format", choices=("text", "json"), default="text")
    args = parser.parse_args(argv)

    if args.weeks < 1:
        print("error: --weeks must be >= 1", file=sys.stderr)
        return 2

    repo = Path(args.repo).expanduser().resolve()
    if not repo.is_dir():
        print(f"error: repo {repo} is not a directory", file=sys.stderr)
        return 2
    probe = subprocess.run(
        ["git", "-C", str(repo), "rev-parse", "--git-dir"], capture_output=True, text=True)
    if probe.returncode != 0:
        print(f"error: {repo} is not a git checkout", file=sys.stderr)
        return 2

    try:
        branch, ref = resolve_branch(repo, args.branch)
        tip = _git(repo, "rev-parse", f"{ref}^{{commit}}").strip()
        commits = load_commits(repo, tip)
    except ValueError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2

    until = parse_until(args.until)
    until_ts = int(until.timestamp())
    window_start = until - timedelta(weeks=args.weeks)

    merges = first_parent_merges(commits, tip)
    in_window = [m for m in merges
                 if window_start.timestamp() <= m["time"] <= until_ts]
    in_window.sort(key=lambda m: m["time"])
    reverted = find_reverted_merges(repo, commits, merges, until_ts)

    weeks = []
    for i in range(args.weeks):
        lo = window_start + timedelta(weeks=i)
        hi = lo + timedelta(weeks=1)
        bucket = [m for m in in_window if lo.timestamp() <= m["time"] < hi.timestamp()
                  or (i == args.weeks - 1 and m["time"] == until_ts and lo.timestamp() <= m["time"] <= hi.timestamp())]
        n_rev = sum(1 for m in bucket if m["sha"] in reverted)
        weeks.append({
            "week_start": lo.date().isoformat(),
            "merged": len(bucket),
            "reverted": n_rev,
            "rate": (n_rev / len(bucket)) if bucket else None,
        })

    total_merged = len(in_window)
    total_reverted = sum(1 for m in in_window if m["sha"] in reverted)
    result = {
        "repo": str(repo),
        "branch": branch,
        "tip": tip,
        "window_start": window_start.isoformat(),
        "window_end": until.isoformat(),
        "weeks": args.weeks,
        "merged_prs": total_merged,
        "reverted_prs": total_reverted,
        "revert_rate": (total_reverted / total_merged) if total_merged else None,
        "per_week": weeks,
        "reverted_merge_shas": sorted(m["sha"] for m in in_window if m["sha"] in reverted),
    }

    if args.format == "json":
        print(json.dumps(result, indent=2))
    else:
        print(f"repo: {result['repo']}")
        print(f"branch: {branch}  tip: {tip[:12]}")
        print(f"window: {result['window_start']} .. {result['window_end']} ({args.weeks} weeks)")
        print(f"{'week of':<12} {'merged':>7} {'reverted':>9} {'rate':>7}")
        for row in weeks:
            rate = f"{row['rate']:.1%}" if row["rate"] is not None else "n/a"
            print(f"{row['week_start']:<12} {row['merged']:>7} {row['reverted']:>9} {rate:>7}")
        rate = f"{result['revert_rate']:.1%}" if result["revert_rate"] is not None else "n/a"
        print(f"total: {total_merged} merged, {total_reverted} reverted, baseline revert rate {rate}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
