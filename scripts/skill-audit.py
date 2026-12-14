#!/usr/bin/env python3
"""Skill, command, hook-member and MCP inventory with 30-day invocation counts
(spec 087, W9/T5).

Release-owned inventory comes from the payload under ``--root``:
skills (``core-rules/skills/*/SKILL.md``), commands
(``core-rules/commands/*.md``), hook members (the native event table in
``native/trellis-hooks/src/event.rs``), and MCP servers declared in the
default settings templates or a root ``.mcp.json``.

Invocation counts are counts only (no transcript content is emitted):
Claude and Pi transcripts under ``--home`` are scanned for Skill tool
calls and slash-command invocations whose timestamp falls in the window.
Hook members fire per event, not per user invocation, and are not recorded
in transcripts, so their count is reported as n/a. A harness with no
transcript directory counts as absent, not zero.

Counting rule for "loaded definitions" (explicit, since spec 087 does not
define the term):

- context-loaded definitions = skills + commands seeded into projects +
  MCP servers. Seeded commands are the ``HC_CANONICAL_COMMANDS`` list in
  ``scripts/lib/health-checks.sh`` intersected with ``core-rules/commands``;
  the remaining command files are control-plane commands that are never
  seeded into projects and are reported separately, not counted here.
  Hook members are not counted here: hooks do not load definitions into
  model context as skills, commands or MCP tools do.
- with-hook-union figure = context-loaded + the union of native hook
  member names across all harnesses (reported as a companion only).
- all-category union = skills + all command files + hook union + MCP,
  retained so the first audit's 51 can be reconciled: 51 = 23
  context-loaded + 7 unseeded commands + 21 hook members (real payload).
- per-harness hook members = guard-evaluated membership from the
  ``members()`` arms in event.rs: whether some arm admitting that harness
  can return the member. This is not a count of members rendered in one
  settings template. The union counts a member once however many
  harnesses admit it.

Until T39 fixes the doctor-warning definition, no ceiling comparison is
made from the union figure; the context-loaded figure is the one comparable
to W9's ~40 loaded-definitions ceiling.

Usage: skill-audit.py [--root PATH] [--home PATH] [--days N]
                      [--now ISO8601] [--format text|json]
Exit 0 on success, 2 on usage or inventory errors.
"""
from __future__ import annotations

import argparse
import json
import re
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path

FRONTMATTER_NAME_RE = re.compile(r"^name:\s*(\S+)\s*$", re.M)
MEMBER_RE = re.compile(r'member\("([a-z0-9][a-z0-9_-]*)",')
COMMAND_NAME_RE = re.compile(r"<command-name>/([a-z0-9][a-z0-9_-]*)</command-name>")
SLASH_RE = re.compile(r"^\s*(?:<command-name>)?/([a-z0-9][a-z0-9_-]*)(?:\s|$)")
FALLBACK_SEEDED_COMMANDS = ("primer", "primer-refresh", "primer-check", "explore", "autonomy", "surgical")
# Lowercase harness ids; the enum spelling is derived at runtime
# (key.capitalize()) so this file carries no capitalised id literal.
HARNESSES = ("claude", "codex", "pi", "antigravity")


def parse_time(value: str | None) -> datetime:
    if not value:
        return datetime.now(timezone.utc)
    text = value.strip()
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    dt = datetime.fromisoformat(text)
    return dt.astimezone(timezone.utc) if dt.tzinfo else dt.replace(tzinfo=timezone.utc)


def row_time(row: dict, fallback_ts: float | None) -> datetime | None:
    for key in ("timestamp", "ts", "time"):
        raw = row.get(key)
        if isinstance(raw, str) and raw:
            try:
                return parse_time(raw)
            except ValueError:
                pass
        if isinstance(raw, (int, float)) and raw:
            return datetime.fromtimestamp(raw, tz=timezone.utc)
    msg = row.get("message")
    if isinstance(msg, dict):
        return row_time(msg, fallback_ts)
    if fallback_ts is not None:
        return datetime.fromtimestamp(fallback_ts, tz=timezone.utc)
    return None


def skill_names_from_frontmatter(path: Path, fallback: str) -> str:
    try:
        text = path.read_text(encoding="utf-8", errors="replace")[:4096]
    except OSError:
        return fallback
    match = FRONTMATTER_NAME_RE.search(text)
    return match.group(1).strip("'\"") if match else fallback


def _eval_guard(expr: str, harness_key: str, harness_name: str) -> bool:
    """Evaluate a members() arm guard for one harness (see module docstring)."""
    text = expr.strip()
    text = re.sub(
        r"matches!\(harness,\s*([^)]+)\)",
        lambda m: "(" + " or ".join(f'harness == "{n.strip().removeprefix("Harness::")}"' for n in m.group(1).split("|")) + ")",
        text,
    )
    text = re.sub(r"Harness::([A-Za-z]+)", r'"\1"', text)
    text = text.replace("&&", " and ").replace("||", " or ")
    text = re.sub(r"!(?!=)", "not ", text)
    env = {
        "pi": harness_key == "pi",
        "agy": harness_key == "antigravity",
        "claude": harness_key == "claude",
        "harness": harness_name,
    }
    try:
        return bool(eval(text, {"__builtins__": {}}, env))  # noqa: S307 - guard text from the release payload itself
    except (SyntaxError, NameError, ValueError):
        return False


def hook_members_by_harness(event_rs: Path) -> tuple[list[str], dict[str, list[str]]]:
    """Union of member names plus guard-evaluated membership per harness."""
    head = event_rs.read_text(encoding="utf-8", errors="replace").split("#[cfg(test)]", 1)[0]
    union: list[str] = []
    per_harness: dict[str, list[str]] = {key: [] for key in HARNESSES}
    block_guard: str | None = None
    for line in head.splitlines():
        names = MEMBER_RE.findall(line)
        if not names:
            arm_head = re.search(r"\)\s+if\s+(.+?)\s*=>", line)
            if arm_head and line.rstrip().endswith("{"):
                block_guard = arm_head.group(1)
            elif line.strip() == "}" and block_guard is not None:
                block_guard = None
            continue
        guard = None
        arm = re.search(r"\)\s+if\s+(.+?)\s*=>", line)
        if arm:
            guard = arm.group(1)
            if line.rstrip().endswith("{"):
                block_guard = guard
        elif "v.push(member(" in line:
            push = re.search(r"if\s+(.+?)\s*\{\s*v\.push", line)
            guard = push.group(1) if push else block_guard
        elif block_guard is not None:
            guard = block_guard
        for name in names:
            if name not in union:
                union.append(name)
        for key in HARNESSES:
            if guard is None or _eval_guard(guard, key, key.capitalize()):
                for name in names:
                    if name not in per_harness[key]:
                        per_harness[key].append(name)
    return union, per_harness


def seeded_command_names(root: Path, commands: list[str]) -> tuple[list[str], list[str]]:
    """Split commands into seeded (HC_CANONICAL_COMMANDS) and control-plane."""
    canonical: tuple[str, ...] = FALLBACK_SEEDED_COMMANDS
    health = root / "scripts" / "lib" / "health-checks.sh"
    if health.is_file():
        match = re.search(r'HC_CANONICAL_COMMANDS="([^"]*)"', health.read_text(encoding="utf-8", errors="replace"))
        if match:
            canonical = tuple(match.group(1).split())
    seeded = [c for c in commands if c in canonical]
    return seeded, [c for c in commands if c not in canonical]


def collect_inventory(root: Path) -> dict:
    skills_dir = root / "core-rules" / "skills"
    skills = []
    if skills_dir.is_dir():
        for skill_md in sorted(skills_dir.glob("*/SKILL.md")):
            skills.append(skill_names_from_frontmatter(skill_md, skill_md.parent.name))

    commands_dir = root / "core-rules" / "commands"
    commands = sorted(p.stem for p in commands_dir.glob("*.md")) if commands_dir.is_dir() else []

    hooks: list[str] = []
    hooks_per_harness: dict[str, list[str]] = {}
    event_rs = root / "native" / "trellis-hooks" / "src" / "event.rs"
    if event_rs.is_file():
        hooks, hooks_per_harness = hook_members_by_harness(event_rs)
    if not hooks:
        hooks_dir = root / "core-rules" / "hooks"
        if hooks_dir.is_dir():
            hooks = sorted(p.stem for p in hooks_dir.glob("*.sh"))
    seeded_commands, unseeded_commands = seeded_command_names(root, commands)

    mcp_servers: list[str] = []

    def scan_mcp(obj) -> None:
        if isinstance(obj, dict):
            servers = obj.get("mcpServers")
            if isinstance(servers, dict):
                for name in servers:
                    if name not in mcp_servers:
                        mcp_servers.append(name)
            for value in obj.values():
                scan_mcp(value)
        elif isinstance(obj, list):
            for value in obj:
                scan_mcp(value)

    template_dirs = [root / "core-rules" / "templates", root / "core-rules" / "legacy-hooks"]
    candidates = [root / ".mcp.json"]
    for directory in template_dirs:
        if directory.is_dir():
            candidates.extend(sorted(directory.glob("*.json")))
    for path in candidates:
        if not path.is_file():
            continue
        try:
            scan_mcp(json.loads(path.read_text(encoding="utf-8")))
        except (ValueError, OSError):
            continue

    owner = "unassigned"
    config = root / "trellis.config.json"
    if config.is_file():
        try:
            maintainer = json.loads(config.read_text(encoding="utf-8")).get("maintainer_name")
            if isinstance(maintainer, str) and maintainer.strip():
                owner = maintainer.strip()
        except (ValueError, OSError):
            pass

    return {"skills": skills, "commands": commands, "hook_members": hooks,
            "hook_members_per_harness": hooks_per_harness,
            "commands_seeded": seeded_commands, "commands_not_seeded": unseeded_commands,
            "mcp_servers": mcp_servers, "owner": owner}


def _record_skill(name: str, counts: dict) -> None:
    name = name.strip()
    if not name:
        return
    for candidate in (name, name.split(":")[-1], name.split("/")[-1]):
        if candidate in counts:
            counts[candidate] += 1
            return
    counts[name] = counts.get(name, 0) + 1


def count_walk(obj, counts: dict, seen_ids: set, line_id: str) -> None:
    if isinstance(obj, dict):
        tool_id = obj.get("id") or obj.get("toolCallId") or obj.get("tool_use_id")
        name = obj.get("name")
        args = obj.get("input") or obj.get("arguments") or obj.get("args") or {}
        if name == "Skill" and isinstance(args, dict):
            skill = args.get("skill") or args.get("name") or args.get("command")
            dedupe_key = str(tool_id) if tool_id else None
            if isinstance(skill, str) and (dedupe_key is None or dedupe_key not in seen_ids):
                if dedupe_key:
                    seen_ids.add(dedupe_key)
                _record_skill(skill, counts)
        for value in obj.values():
            count_walk(value, counts, seen_ids, line_id)
    elif isinstance(obj, list):
        for value in obj:
            count_walk(value, counts, seen_ids, line_id)


def user_texts(obj, out: list[str]) -> None:
    if isinstance(obj, dict):
        if obj.get("role") == "user" or obj.get("type") == "user":
            content = obj.get("content")
            if isinstance(content, str):
                out.append(content)
            elif isinstance(content, list):
                for item in content:
                    if isinstance(item, dict) and isinstance(item.get("text"), str):
                        out.append(item["text"])
                    elif isinstance(item, str):
                        out.append(item)
        for value in obj.values():
            user_texts(value, out)
    elif isinstance(obj, list):
        for value in obj:
            user_texts(value, out)


def count_invocations(home: Path, window_start: datetime, until: datetime,
                      names: set[str]) -> tuple[dict[str, int], list[str]]:
    counts: dict[str, int] = {name: 0 for name in names}
    absent: list[str] = []
    transcript_roots = [
        ("claude", home / ".claude" / "projects"),
        ("pi", home / ".pi" / "agent" / "sessions"),
        ("codex", home / ".codex" / "sessions"),
    ]
    hint = re.compile(rb"Skill|command-name|\"skill\"|" +
                      b"|".join(re.escape(("/" + n).encode()) for n in sorted(names)) if names else rb"Skill")
    seen_ids: set[str] = set()
    slack_start = window_start.timestamp() - 2 * 86400
    for label, base in transcript_roots:
        if not base.is_dir():
            absent.append(label)
            continue
        for path in base.rglob("*.jsonl"):
            try:
                mtime = path.stat().st_mtime
            except OSError:
                continue
            if mtime < slack_start:
                continue
            try:
                with path.open("rb") as handle:
                    for raw_line in handle:
                        if not hint.search(raw_line):
                            continue
                        try:
                            row = json.loads(raw_line)
                        except ValueError:
                            continue
                        if not isinstance(row, dict):
                            continue
                        when = row_time(row, mtime)
                        if when is not None and not (window_start <= when <= until):
                            continue
                        count_walk(row, counts, seen_ids, f"{path}:{row.get('timestamp','')}")
                        texts: list[str] = []
                        user_texts(row, texts)
                        for text in texts:
                            for match in COMMAND_NAME_RE.finditer(text):
                                _record_skill(match.group(1), counts)
                            slash = SLASH_RE.match(text)
                            if slash and "<command-name>" not in text[:slash.end()]:
                                _record_skill(slash.group(1), counts)
            except OSError:
                continue
    return counts, absent


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", default=None, help="payload root (default: repo root inferred from this script)")
    parser.add_argument("--home", default=None, help="home dir holding .claude/.pi/.codex transcripts (default: $HOME)")
    parser.add_argument("--days", type=int, default=30, help="invocation window in days (default 30)")
    parser.add_argument("--now", default=None, help="window end, ISO 8601 (default now, UTC)")
    parser.add_argument("--format", choices=("text", "json"), default="text")
    args = parser.parse_args(argv)

    if args.days < 1:
        print("error: --days must be >= 1", file=sys.stderr)
        return 2

    root = Path(args.root).expanduser().resolve() if args.root else Path(__file__).resolve().parent.parent
    if not (root / "core-rules").is_dir():
        print(f"error: {root} does not look like a Trellis payload root (no core-rules/)", file=sys.stderr)
        return 2
    home = Path(args.home).expanduser().resolve() if args.home else Path.home()

    inventory = collect_inventory(root)
    until = parse_time(args.now)
    window_start = until - timedelta(days=args.days)
    countable = set(inventory["skills"]) | set(inventory["commands"])
    counts, absent = count_invocations(home, window_start, until, countable)

    def rows(names, countable_flag=True):
        return [{"name": n, "owner": inventory["owner"],
                 "invocations_30d" if args.days == 30 else "invocations_window":
                     counts.get(n) if countable_flag else None}
                for n in names]

    result = {
        "root": str(root),
        "owner": inventory["owner"],
        "window_start": window_start.isoformat(),
        "window_end": until.isoformat(),
        "days": args.days,
        "absent_harnesses": absent,
        "skills": rows(inventory["skills"]),
        "commands": rows(inventory["commands"]),
        "hook_members": rows(inventory["hook_members"], countable_flag=False),
        "hook_members_per_harness": {k: list(v) for k, v in inventory["hook_members_per_harness"].items()},
        "commands_seeded": list(inventory["commands_seeded"]),
        "commands_not_seeded": list(inventory["commands_not_seeded"]),
        "mcp_servers": [{"name": n, "owner": inventory["owner"], "invocations_30d": None}
                        for n in inventory["mcp_servers"]],
    }
    # Counting rule: see module docstring. Context-loaded excludes hook
    # members and unseeded control-plane commands.
    result["context_loaded_definitions"] = (len(result["skills"]) + len(result["commands_seeded"]) +
                                            len(result["mcp_servers"]))
    result["loaded_definitions_with_hook_union"] = (result["context_loaded_definitions"] +
                                                    len(result["hook_members"]))
    result["all_category_union_definitions"] = (len(result["skills"]) + len(result["commands"]) +
                                                len(result["hook_members"]) + len(result["mcp_servers"]))
    result["loaded_definitions"] = result["all_category_union_definitions"]
    result["zero_invocation_review_candidates"] = [
        n for n in inventory["skills"] + inventory["commands"] if counts.get(n, 0) == 0]

    if args.format == "json":
        print(json.dumps(result, indent=2))
    else:
        print(f"# Skill and tool audit ({result['window_start']} .. {result['window_end']})")
        print(f"root: {root}  owner: {inventory['owner']}")
        if absent:
            print(f"absent harnesses (no transcripts, not zero): {', '.join(absent)}")
        print(f"context-loaded definitions: {result['context_loaded_definitions']} "
              f"(skills {len(result['skills'])} + seeded commands {len(result['commands_seeded'])} "
              f"{result['commands_seeded']} + mcp servers {len(result['mcp_servers'])})")
        print(f"loaded definitions with hook union: {result['loaded_definitions_with_hook_union']} "
              f"(context-loaded + hook member union {len(result['hook_members'])})")
        print(f"all-category union definitions: {result['all_category_union_definitions']} "
              f"(skills {len(result['skills'])}, commands {len(result['commands'])} "
              f"[seeded {len(result['commands_seeded'])}, not seeded {len(result['commands_not_seeded'])}: "
              f"{result['commands_not_seeded']}], hook members union {len(result['hook_members'])}, "
              f"mcp servers {len(result['mcp_servers'])})")
        if result["hook_members_per_harness"]:
            print("hook members per harness (guard-evaluated): " + ", ".join(
                f"{h} {len(v)}" for h, v in result["hook_members_per_harness"].items()))
        print("counting rule: context-loaded = skills + seeded commands + MCP; "
              "hook members and unseeded control-plane commands are not context-loaded.")
        window_label = "30d" if args.days == 30 else f"{args.days}d"
        for title, key, countable_flag in (
                ("Skills", "skills", True), ("Commands", "commands", True),
                ("Hook members (native event table; invocations n/a)", "hook_members", False),
                ("MCP servers declared in default templates", "mcp_servers", False)):
            print(f"\n## {title}")
            print(f"| name | owner | invocations {window_label} |")
            print("|---|---|---|")
            for row in result[key]:
                value = row.get("invocations_30d", row.get("invocations_window"))
                print(f"| {row['name']} | {row['owner']} | {value if value is not None else 'n/a'} |")
        print("\n## Zero-invocation review candidates (skills and commands)")
        if result["zero_invocation_review_candidates"]:
            for name in result["zero_invocation_review_candidates"]:
                print(f"- {name}")
        else:
            print("- none")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
