#!/usr/bin/env python3
"""Render the SessionStart roster digest from herdr-foreman/roles.json.

The fallback digest carries Claude routing and caps. With a safe roster pointer
only the caps and scratch rule are printed. The pi role heads were
dropped (owner ruling 2026-12-07); roles.json and its live resolver own them.

The digest is a generated block inside core-rules/hooks/lib/session-context-core.sh,
so every harness that reaches the shared SessionStart core (Claude, Codex, and the
pi/antigravity native bundle) prints the current roster without running Python at
session start. roles.json stays the single source; this script only renders it.

  roster-digest.py           print the digest block
  roster-digest.py --write   rewrite the generated block in place
  roster-digest.py --check   exit 1 when the generated block is stale
"""
import argparse
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ROLES = ROOT / "core-rules/skills/herdr-foreman/roles.json"
CORE = ROOT / "core-rules/hooks/lib/session-context-core.sh"
BEGIN = "# BEGIN GENERATED roster digest (scripts/roster-digest.py --write; do not edit)\n"
END = "# END GENERATED roster digest\n"
# The digest body, header included, must stay this small: SessionStart prints it
# after the 2,000-byte capped context, outside that cap, under this budget.
MAX_BYTES = 700
# Owner rule 2026-12-07; the full rule is in core-rules/references/gotchas-operational.md.
SCRATCH_RULE = "Scratch: scratchpad or ~/scratch/<project>/<YYYYMMDD>-<topic>/, never a new ~/ dir."


def render_lines(cfg):
    routing = cfg["claude_roles"]["routing"]
    as_of = routing["as_of"]
    # as_of lands inside a single-quoted printf format string.
    if not re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}", as_of):
        raise SystemExit(f"roster-digest: as_of is not a YYYY-MM-DD date: {as_of!r}")
    rows = []
    for row in routing["rows"]:
        text = f"{row['id'].replace('_', ' ')} {row['model']} {row['effort']}"
        if "max_context_tokens" in row:
            text += f" (<={row['max_context_tokens'] // 1000}K ctx)"
        if "escalate_to" in row:
            text += f", {row['escalate_to']} if quality dips"
        rows.append(text)
    by_level = {}
    for model, level in routing["effort_cap"].items():
        by_level.setdefault(level, []).append(model)
    order = ["low", "medium", "high", "xhigh", "max"]
    caps = "; ".join(f"{'/'.join(sorted(models))} never above {level}"
                     for level, models in sorted(by_level.items(), key=lambda item: order.index(item[0])))
    never = "/".join(f"{p['model']} {p['effort']}" for p in routing["never_for_cost"])
    return as_of, [
        "Claude: " + "; ".join(rows) + ".",
        f"Caps: {caps}; never {never} for cost.",
        "Source: core-rules/references/model-routing.md + roles.json; point to them, never copy this roster into project memory or CLAUDE.md/AGENTS.md.",
        SCRATCH_RULE,
    ]


def render_block(cfg):
    as_of, lines = render_lines(cfg)
    body = "\n".join(lines)
    for line in lines:
        if "'" in line or "\\" in line:
            raise SystemExit(f"roster-digest: unsafe character in digest line: {line}")
    return (
        BEGIN
        + "_se_roster_digest() {\n"
        + "  if [ \"$2\" = compact ]; then\n"
        + "    printf -- '--- Roster (Trellis %s) ---\\n' \"$1\"\n"
        + "    printf '%s\\n' '" + lines[1] + "' '" + SCRATCH_RULE + "'\n"
        + "    return\n"
        + "  fi\n"
        + f"  printf -- '--- Roster (Trellis %s, Claude fallback {as_of}) ---\\n' \"$1\"\n"
        + "  cat <<'ROSTER'\n"
        + body + "\n"
        + "ROSTER\n"
        + "}\n"
        + END
    ), as_of, lines


def digest_bytes(as_of, lines, version="0.0.0"):
    header = f"--- Roster (Trellis {version}, Claude fallback {as_of}) ---\n"
    return len((header + "\n".join(lines) + "\n").encode())


def main():
    parser = argparse.ArgumentParser()
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--write", action="store_true")
    mode.add_argument("--check", action="store_true")
    parser.add_argument("--roles", type=Path, default=ROLES)
    parser.add_argument("--core", type=Path, default=CORE)
    args = parser.parse_args()
    block, as_of, lines = render_block(json.loads(args.roles.read_text(encoding="utf-8")))
    size = digest_bytes(as_of, lines)
    if size > MAX_BYTES:
        print(f"roster-digest: digest is {size} bytes, over the {MAX_BYTES}-byte cap", file=sys.stderr)
        return 1
    if not (args.write or args.check):
        sys.stdout.write(block)
        return 0
    text = args.core.read_text(encoding="utf-8")
    start, end = text.find(BEGIN), text.find(END)
    if start < 0 or end < start:
        print(f"roster-digest: no generated block in {args.core}", file=sys.stderr)
        return 1
    current = text[start:end + len(END)]
    if args.check:
        if current != block:
            print(f"roster-digest: generated block in {args.core} is stale; run scripts/roster-digest.py --write", file=sys.stderr)
            return 1
        print(f"roster-digest: current ({size} bytes)")
        return 0
    args.core.write_text(text[:start] + block + text[end + len(END):], encoding="utf-8")
    print(f"roster-digest: wrote {args.core} ({size} bytes)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
