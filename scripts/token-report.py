#!/usr/bin/env python3
"""Weekly token-versus-output report across Claude Code, Codex and pi.

Reads local transcripts under --home and git history of the repos you name,
for the window [--now minus --days, --now), and writes <ISO-week>.md and
<ISO-week>.json atomically to $TRELLIS_HOME/reports/token-report/ (the ISO
week is the week the window starts in). No model is called and nothing
outside the output directory is written.

Sources:
  claude  <home>/.claude/projects/**/*.jsonl, one usage per assistant message,
          deduplicated on (message.id, requestId). A file under /subagents/ or
          a message with isSidechain is subagent work.
  codex   <home>/.codex/sessions/**/*.jsonl; cumulative total_token_usage, so a
          session contributes the growth of its total inside the window.
  pi      <home>/.pi/agent/sessions/**/*.jsonl, one usage per message; the cwd
          comes from the session header.
A harness with no transcript directory is reported as absent, not as zero.

Projects. A cwd maps to the longest --repo root that contains it, then to
the repository its git common directory belongs to (so a linked worktree
counts under its main checkout), then to <name> in /worktrees/<name>/, then to
<name> in /projects/<name>; otherwise "other". Commits come from git log --all in each repo (worktrees of one
repository counted once); the project key is the repo directory name.

Pricing, USD per million tokens, list prices as of 2026-12-30 (Anthropic pricing
page): Opus 5.5/5.6, Sonnet 5.5/5.6, Haiku 5.5, Fable 5.2, with 5-minute and
1-hour cache writes priced separately when the transcript records the split.
Every other model is unpriced: its tokens are counted and its cost is null,
never 0.

Review rounds per PR are not recorded anywhere; review-hook sessions (Claude
sessions started by core-rules/hooks/lib/code-reviewer.sh) are the proxy.

Usage:
  token-report.py [--home DIR] [--trellis-home DIR] [--out-dir DIR]
                  [--now ISO|EPOCH] [--days N] [--repo DIR ...] [--repos-file F]
                  [--print]
Exit: 0 written; 2 usage error.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
import time
from collections import defaultdict
from datetime import datetime, timedelta, timezone
from pathlib import Path

REVIEW_MARKER = "code reviewer for a single turn"
FIELDS = ("input", "cache_write", "cache_write_1h", "cache_read", "output")
# (input, 5m write, 1h write, cache read, output) per million tokens.
PRICES = {
    "opus-5-6": (4.0, 5.0, 8.0, 0.20, 20.0),
    "opus-5-5": (4.0, 5.0, 8.0, 0.20, 20.0),
    "sonnet-5-6": (2.0, 2.50, 4.0, 0.10, 10.0),
    "sonnet-5-5": (2.0, 2.50, 4.0, 0.10, 10.0),
    "haiku-5-5": (0.10, 0.125, 0.20, 0.01, 0.50),
    "fable-5-2": (8.0, 10.0, 16.0, 0.20, 40.0),
}
LOCKFILES = ("pnpm-lock.yaml", "package-lock.json", "uv.lock", "yarn.lock", "Cargo.lock", "poetry.lock", "bun.lock", ".snap")


def price_key(model: str) -> str | None:
    for key in PRICES:
        if re.search(rf"(?<![0-9A-Za-z]){re.escape(key)}(?![0-9A-Za-z])", model):
            return key
    return None


def cost_of(model: str, u: dict) -> float | None:
    key = price_key(model)
    if key is None:
        return None
    p_in, p_5m, p_1h, p_read, p_out = PRICES[key]
    w1h = u.get("cache_write_1h", 0)
    w5m = max(u.get("cache_write", 0) - w1h, 0)
    total = u.get("input", 0) * p_in + w5m * p_5m + w1h * p_1h + u.get("cache_read", 0) * p_read + u.get("output", 0) * p_out
    return total / 1_000_000


def parse_ts(value) -> datetime | None:
    if isinstance(value, (int, float)):
        return datetime.fromtimestamp(value / 1000 if value > 1e11 else value, timezone.utc)
    if not isinstance(value, str) or not value:
        return None
    try:
        t = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None
    return t if t.tzinfo else t.replace(tzinfo=timezone.utc)


def parse_now(value: str | None) -> datetime:
    if value is None:
        return datetime.now(timezone.utc)
    if re.fullmatch(r"\d+(\.\d+)?", value):
        return datetime.fromtimestamp(float(value), timezone.utc)
    t = parse_ts(value)
    if t is None:
        raise ValueError(f"--now is neither ISO-8601 nor epoch seconds: {value}")
    return t


def git_common_dir(path: str) -> str | None:
    if not os.path.isdir(path):
        return None
    try:
        out = subprocess.run(["git", "-C", path, "rev-parse", "--path-format=absolute", "--git-common-dir"],
                             capture_output=True, text=True, timeout=30, check=True).stdout.strip()
    except (subprocess.SubprocessError, OSError):
        return None
    return os.path.realpath(out)


def repo_name(common: str) -> str:
    """A repository's name: its main checkout's directory, shared by every worktree."""
    if os.path.basename(common) == ".git":
        return os.path.basename(os.path.dirname(common))
    return os.path.basename(common).removesuffix(".git")


class Mapper:
    def __init__(self, repos: list[Path]):
        roots = []
        for r in repos:
            common = git_common_dir(str(r))
            roots.append((str(r), repo_name(common) if common else r.name))
        self.roots = sorted(roots, key=lambda x: -len(x[0]))
        self.git_names: dict[str, str | None] = {}

    def _git_name(self, cwd: str) -> str | None:
        if cwd not in self.git_names:
            common = git_common_dir(cwd)
            self.git_names[cwd] = repo_name(common) if common else None
        return self.git_names[cwd]

    def project(self, cwd: str | None) -> str:
        if not cwd:
            return "unknown"
        real = os.path.realpath(cwd) if os.path.exists(cwd) else cwd
        for root, name in self.roots:
            for c in (cwd, real):
                if c == root or c.startswith(root + os.sep):
                    return name
        name = self._git_name(cwd)
        if name:
            return name
        m = re.search(r"/worktrees/([^/]+)/", cwd + "/")
        if m:
            return m.group(1)
        m = re.search(r"/projects/([^/]+)", cwd)
        return m.group(1) if m else "other"


class Ledger:
    """Token rows keyed by (harness, project, model, kind)."""

    def __init__(self):
        self.rows: dict = defaultdict(lambda: defaultdict(int))
        self.sessions: dict = defaultdict(set)
        self.span: dict = {}
        self.present: set = set()
        self.skipped: dict = defaultdict(int)
        self.review = {"sessions": 0, "cost_usd": 0.0, "priced_tokens": 0, "unpriced_tokens": 0, **{f: 0 for f in FIELDS}}
        self.claude_main_sessions = 0

    def add(self, harness, project, model, kind, usage, sid, t):
        row = self.rows[(harness, project, model, kind)]
        for f in FIELDS:
            row[f] += usage.get(f, 0)
        row["messages"] += 1
        self.sessions[(harness, project, model, kind)].add(sid)
        lo, hi = self.span.get(harness, (t, t))
        self.span[harness] = (min(lo, t), max(hi, t))


def _jsonl_files(base: Path, since: datetime):
    cutoff = since.timestamp()
    for root, _dirs, files in os.walk(base):
        for fn in sorted(files):
            if not fn.endswith(".jsonl"):
                continue
            p = Path(root) / fn
            try:
                if p.stat().st_mtime < cutoff:
                    continue
            except OSError:
                continue
            yield p


def _lines(p: Path, ledger: Ledger, harness: str):
    with open(p, errors="replace") as f:
        for line in f:
            try:
                yield json.loads(line)
            except ValueError:
                ledger.skipped[harness] += 1


def read_claude(home: Path, since, until, mapper: Mapper, ledger: Ledger):
    base = home / ".claude" / "projects"
    if not base.is_dir():
        return
    ledger.present.add("claude")
    for p in _jsonl_files(base, since):
        subagent_file = "/subagents/" in str(p)
        seen = set()
        first_user = None
        session = {f: 0 for f in FIELDS}
        session_cost = 0.0
        session_unpriced = session_priced = 0
        main_in_window = False
        for o in _lines(p, ledger, "claude"):
            if first_user is None and o.get("type") == "user":
                first_user = json.dumps(o.get("message"))
            if o.get("type") != "assistant":
                continue
            m = o.get("message") or {}
            u = m.get("usage")
            t = parse_ts(o.get("timestamp"))
            if not isinstance(u, dict) or t is None or not (since <= t < until):
                continue
            key = (m.get("id"), o.get("requestId"))
            if key != (None, None):
                if key in seen:
                    continue
                seen.add(key)
            usage = {
                "input": u.get("input_tokens") or 0,
                "cache_write": u.get("cache_creation_input_tokens") or 0,
                "cache_write_1h": (u.get("cache_creation") or {}).get("ephemeral_1h_input_tokens") or 0,
                "cache_read": u.get("cache_read_input_tokens") or 0,
                "output": u.get("output_tokens") or 0,
            }
            model = m.get("model") or "?"
            if model == "<synthetic>":
                continue
            kind = "subagent" if subagent_file or o.get("isSidechain") else "main"
            ledger.add("claude", mapper.project(o.get("cwd")), model, kind, usage, str(p), t)
            main_in_window = main_in_window or kind == "main"
            for f in FIELDS:
                session[f] += usage[f]
            c = cost_of(model, usage)
            if c is None:
                session_unpriced += sum(usage[f] for f in FIELDS if f != "cache_write_1h")
            else:
                session_cost += c
                session_priced += 1
        if not main_in_window:
            continue
        ledger.claude_main_sessions += 1
        if first_user and REVIEW_MARKER in first_user:
            r = ledger.review
            r["sessions"] += 1
            r["cost_usd"] += session_cost
            r["unpriced_tokens"] += session_unpriced
            r["priced_tokens"] += session_priced
            for f in FIELDS:
                r[f] += session[f]


def read_codex(home: Path, since, until, mapper: Mapper, ledger: Ledger):
    base = home / ".codex" / "sessions"
    if not base.is_dir():
        return
    ledger.present.add("codex")
    for p in _jsonl_files(base, since):
        before = None
        last = None
        last_t = None
        model, cwd = "?", None
        for o in _lines(p, ledger, "codex"):
            pl = o.get("payload") or {}
            if o.get("type") in ("session_meta", "turn_context"):
                cwd = pl.get("cwd") or cwd
                model = pl.get("model") or model
                continue
            tu = ((pl.get("info") or o.get("info") or {}) if isinstance(pl, dict) else {}).get("total_token_usage")
            t = parse_ts(o.get("timestamp"))
            if not tu or t is None or t >= until:
                continue
            if t < since:
                before = tu
            else:
                last, last_t = tu, t
        if last is None:
            continue

        def grown(field, last=last, before=before):
            return max((last.get(field) or 0) - ((before or {}).get(field) or 0), 0)

        cached = grown("cached_input_tokens")
        usage = {"input": max(grown("input_tokens") - cached, 0), "cache_read": cached, "output": grown("output_tokens")}
        ledger.add("codex", mapper.project(cwd), model, "lane", usage, str(p), last_t)


def read_pi(home: Path, since, until, mapper: Mapper, ledger: Ledger):
    base = home / ".pi" / "agent" / "sessions"
    if not base.is_dir():
        return
    ledger.present.add("pi")
    for p in _jsonl_files(base, since):
        cwd = None
        for o in _lines(p, ledger, "pi"):
            if o.get("type") == "session":
                cwd = o.get("cwd")
                continue
            m = o.get("message") or {}
            u = m.get("usage")
            if not isinstance(u, dict):
                continue
            t = parse_ts(o.get("timestamp")) or parse_ts(m.get("timestamp"))
            if t is None or not (since <= t < until):
                continue
            usage = {
                "input": u.get("input") or 0,
                "cache_write": u.get("cacheWrite") or 0,
                "cache_write_1h": u.get("cacheWrite1h") or 0,
                "cache_read": u.get("cacheRead") or 0,
                "output": u.get("output") or 0,
            }
            model = f"{m.get('provider') or '?'}/{m.get('model') or '?'}"
            ledger.add("pi", mapper.project(cwd), model, "lane", usage, str(p), t)


def read_git(repos: list[Path], since, until) -> dict:
    out: dict = {}
    seen_common = set()
    for repo in repos:
        common = git_common_dir(str(repo))
        if common is None:
            out.setdefault(repo.name, {"commits": None, "merges": None, "ins": None, "del": None, "error": "not a git repository"})
            continue
        if common in seen_common:
            continue
        seen_common.add(common)
        log = subprocess.run(["git", "-C", str(repo), "log", "--all", f"--since={since.isoformat()}", f"--until={until.isoformat()}",
                              "--format=@@%H|%P", "--numstat"], capture_output=True, text=True, timeout=600, check=True).stdout
        row = out.setdefault(repo_name(common), {"commits": 0, "merges": 0, "ins": 0, "del": 0})
        for line in log.splitlines():
            if line.startswith("@@"):
                _h, parents = (line[2:].split("|", 1) + [""])[:2]
                row["merges" if len(parents.split()) > 1 else "commits"] += 1
            elif line.strip():
                parts = line.split("\t")
                if len(parts) == 3 and parts[0].isdigit() and not parts[2].endswith(LOCKFILES):
                    row["ins"] += int(parts[0])
                    row["del"] += int(parts[1])
    return out


def _total(row) -> int:
    return sum(row.get(f, 0) for f in FIELDS if f != "cache_write_1h")


def _sum(rows) -> dict:
    acc = {f: 0 for f in FIELDS}
    acc.update(messages=0, cost_usd=0.0, unpriced_tokens=0)
    priced = unpriced = 0
    for (_h, _p, model, _k), row in rows:
        for f in FIELDS:
            acc[f] += row.get(f, 0)
        acc["messages"] += row.get("messages", 0)
        c = cost_of(model, row)
        if c is None:
            acc["unpriced_tokens"] += _total(row)
            unpriced += 1
        else:
            acc["cost_usd"] += c
            priced += 1
    acc["total_tokens"] = _total(acc)
    # Null only when every row is an unpriced model: a priced part still shows.
    acc["cost_usd"] = None if unpriced and not priced else round(acc["cost_usd"], 6)
    return acc


def _ratio(a, b):
    return round(a / b, 4) if b else None


def build(ledger: Ledger, commits: dict, since, until, week) -> dict:
    items = list(ledger.rows.items())
    harnesses = {}
    for h in ("claude", "codex", "pi"):
        if h not in ledger.present:
            harnesses[h] = {"status": "absent"}
            continue
        rows = [(k, v) for k, v in items if k[0] == h]
        s = _sum(rows)
        s["sessions"] = len({sid for k, sids in ledger.sessions.items() if k[0] == h for sid in sids})
        s["status"] = "ok" if rows else "no-activity"
        s["skipped_lines"] = ledger.skipped.get(h, 0)
        if h in ledger.span:
            s["first"], s["last"] = (t.isoformat().replace("+00:00", "Z") for t in ledger.span[h])
        harnesses[h] = s
    claude_rows = [(k, v) for k, v in items if k[0] == "claude"]
    c = _sum(claude_rows)
    sub = _sum([(k, v) for k, v in claude_rows if k[3] == "subagent"])
    prompt = c["input"] + c["cache_write"] + c["cache_read"]
    cache = {
        "hit_rate": _ratio(c["cache_read"], prompt),
        "write_share": _ratio(c["cache_write"], prompt),
        "write_1h_share": _ratio(c["cache_write_1h"], c["cache_write"]),
    }
    claude = "claude" in ledger.present
    # A share over partly unpriced cost would read as measured; it is null instead.
    partial = sub["cost_usd"] is None or c["cost_usd"] is None or c["unpriced_tokens"] > 0
    subagent = {
        "token_share": _ratio(sub["total_tokens"], c["total_tokens"]),
        "cost_share": None if partial else _ratio(sub["cost_usd"], c["cost_usd"]),
        "total_tokens": sub["total_tokens"] if claude else None,
        "unpriced_tokens": sub["unpriced_tokens"] if claude else None,
    }
    models = {}
    for model in sorted({k[2] for k, _ in items}):
        models[model] = _sum([(k, v) for k, v in items if k[2] == model])
    projects = {}
    for name in sorted({k[1] for k, _ in items} | set(commits)):
        s = _sum([(k, v) for k, v in items if k[1] == name])
        g = commits.get(name)
        n = g.get("commits") if g else None
        projects[name] = {
            "output_tokens": s["output"], "total_tokens": s["total_tokens"], "cost_usd": s["cost_usd"],
            "unpriced_tokens": s["unpriced_tokens"],
            "commits": n, "merges": g.get("merges") if g else None,
            "ins": g.get("ins") if g else None, "del": g.get("del") if g else None,
            "output_per_commit": round(s["output"] / n) if n else None,
        }
    review = dict(ledger.review)
    review["total_tokens"] = _total(review)
    priced = review.pop("priced_tokens")
    review["cost_usd"] = None if review["unpriced_tokens"] and not priced else round(review["cost_usd"], 6)
    review["share_of_main_sessions"] = _ratio(review["sessions"], ledger.claude_main_sessions)
    review = {**review, "status": "ok"} if claude else {**{k: None for k in review}, "status": "absent"}
    return {
        "week": week,
        "window": {"since": since.isoformat().replace("+00:00", "Z"), "until": until.isoformat().replace("+00:00", "Z")},
        "harnesses": harnesses, "claude_cache": cache, "subagent": subagent,
        "models": models, "projects": projects, "review_hook": review,
    }


def _usd(v) -> str:
    return "unpriced" if v is None else "$" + f"{v:,.2f}"


def _cost(s: dict) -> str:
    """A cost, marked partial when some of its tokens are unpriced."""
    if s["cost_usd"] is not None and s.get("unpriced_tokens"):
        return f"{_usd(s['cost_usd'])} (partial: {s['unpriced_tokens']:,} unpriced tokens)"
    return _usd(s["cost_usd"])


def _pct(v) -> str:
    return "n/a" if v is None else f"{v * 100:.1f}%"


def _n(v) -> str:
    return "n/a" if v is None else f"{v:,}"


def render(r: dict) -> str:
    w = r["window"]
    out = [f"# Token report {r['week']}", "", f"Window: {w['since']} to {w['until']}.", "",
           "## Harnesses", "", "| Harness | Status | Sessions | Input | Cache write | Cache read | Output | Cost | Unpriced tokens | Span |",
           "|---|---|---|---|---|---|---|---|---|---|"]
    for h, s in r["harnesses"].items():
        if s["status"] == "absent":
            out.append(f"| {h} | absent | | | | | | | | |")
            continue
        span = f"{s['first']} to {s['last']}" if "first" in s else ""
        out.append(f"| {h} | {s['status']} | {s['sessions']} | {_n(s['input'])} | {_n(s['cache_write'])} | {_n(s['cache_read'])} "
                   f"| {_n(s['output'])} | {_cost(s)} | {_n(s['unpriced_tokens'])} | {span} |")
    c, sub = r["claude_cache"], r["subagent"]
    cost_share = _pct(sub["cost_share"])
    if sub["cost_share"] is None and sub["total_tokens"]:
        cost_share += f" (Claude cost is partial: {sub['unpriced_tokens']:,} subagent tokens unpriced)"
    out += ["", "## Claude cache", "", f"- Hit rate (cache reads / prompt tokens): {_pct(c['hit_rate'])}",
            f"- Cache-write share of prompt tokens: {_pct(c['write_share'])}",
            f"- 1-hour share of cache writes: {_pct(c['write_1h_share'])}",
            "", "## Subagents (Claude)", "", f"- Token share: {_pct(sub['token_share'])}", f"- Cost share: {cost_share}",
            "", "## Model mix", "", "| Model | Messages | Total tokens | Output | Cost |", "|---|---|---|---|---|"]
    for m, s in r["models"].items():
        out.append(f"| {m} | {_n(s['messages'])} | {_n(s['total_tokens'])} | {_n(s['output'])} | {_usd(s['cost_usd'])} |")
    out += ["", "## Projects", "", "| Project | Output tokens | Commits | Merges | +/- lines | Output per commit | Cost | Unpriced tokens |",
            "|---|---|---|---|---|---|---|---|"]
    for p, s in r["projects"].items():
        lines = "n/a" if s["ins"] is None else f"+{s['ins']:,}/-{s['del']:,}"
        out.append(f"| {p} | {_n(s['output_tokens'])} | {_n(s['commits'])} | {_n(s['merges'])} | {lines} | {_n(s['output_per_commit'])} | {_cost(s)} | {_n(s['unpriced_tokens'])} |")
    rv = r["review_hook"]
    out += ["", "## Review-hook sessions", "", "Proxy for review rounds: Claude sessions started by the turn code reviewer.", ""]
    if rv["status"] == "absent":
        out += ["- n/a: no Claude transcripts (claude absent)", ""]
    else:
        out += [f"- Sessions: {rv['sessions']} ({_pct(rv['share_of_main_sessions'])} of Claude main sessions)",
                f"- Tokens: {_n(rv['total_tokens'])}, output {_n(rv['output'])}", f"- Cost: {_cost(rv)}", ""]
    return "\n".join(out)


def _write_atomic(path: Path, text: str):
    fd, tmp = tempfile.mkstemp(dir=str(path.parent), prefix=f".{path.name}.")
    try:
        with os.fdopen(fd, "w") as f:
            f.write(text)
        os.replace(tmp, path)
    except BaseException:
        Path(tmp).unlink(missing_ok=True)
        raise


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Weekly token-versus-output report.")
    ap.add_argument("--home", default=os.path.expanduser("~"))
    ap.add_argument("--trellis-home", default=os.environ.get("TRELLIS_HOME"))
    ap.add_argument("--out-dir")
    ap.add_argument("--now")
    ap.add_argument("--days", type=int, default=7)
    ap.add_argument("--repo", action="append", default=[])
    ap.add_argument("--repos-file")
    ap.add_argument("--print", action="store_true", help="also print the markdown report")
    a = ap.parse_args(argv)
    try:
        until = parse_now(a.now)
    except ValueError as e:
        print(f"token-report: {e}", file=sys.stderr)
        return 2
    if a.days < 1:
        print("token-report: --days must be at least 1", file=sys.stderr)
        return 2
    since = until - timedelta(days=a.days)
    repos = [Path(r).expanduser() for r in a.repo]
    if a.repos_file:
        try:
            text = Path(a.repos_file).expanduser().read_text()
        except OSError as e:
            print(f"token-report: cannot read --repos-file: {e}", file=sys.stderr)
            return 2
        repos += [Path(s.strip()).expanduser() for s in text.splitlines() if s.strip() and not s.lstrip().startswith("#")]
    repos = [Path(os.path.realpath(r)) for r in repos]
    home = Path(a.home).expanduser()
    trellis_home = Path(a.trellis_home).expanduser() if a.trellis_home else home / ".trellis"
    out_dir = Path(a.out_dir).expanduser() if a.out_dir else trellis_home / "reports" / "token-report"

    mapper, ledger = Mapper(repos), Ledger()
    read_claude(home, since, until, mapper, ledger)
    read_codex(home, since, until, mapper, ledger)
    read_pi(home, since, until, mapper, ledger)
    iso = since.isocalendar()
    week = f"{iso[0]}-W{iso[1]:02d}"
    report = build(ledger, read_git(repos, since, until), since, until, week)
    report["generated"] = datetime.fromtimestamp(time.time(), timezone.utc).isoformat().replace("+00:00", "Z")
    md = render(report)

    out_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
    _write_atomic(out_dir / f"{week}.json", json.dumps(report, indent=2, sort_keys=True) + "\n")
    _write_atomic(out_dir / f"{week}.md", md)
    if a.print:
        print(md)
    print(f"token-report: wrote {out_dir / (week + '.md')}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
