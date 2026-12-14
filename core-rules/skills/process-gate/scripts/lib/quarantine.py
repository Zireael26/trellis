#!/usr/bin/env python3
"""Flaky-test quarantine list (Spec 087 W15; owner answer 2026-12-11).

The list is gate config, read from the base commit and never from the tree
under test: .claude/skills/process-gate-local/quarantine.tsv (or its .agents
twin). One entry per line, tab separated:

    <test id>  <reason>  <added YYYY-MM-DD>  <expires YYYY-MM-DD>

A test id is <test file>::<full test name>, as Bats reports a failure (the
"not ok" line and its "in test file <path>, line <n>" comment). Blank lines
and lines starting with # are ignored. An entry expires at most 14
days after it was added. The list holds at most 10 entries, and at most 2% of
the suite's tests when the suite size is known. Quarantined tests still run;
their failures are reported, never hidden.

  quarantine.py validate --list FILE --today DATE [--total N]
      exit 0 when the list is valid and nothing in it has expired
  quarantine.py classify --list FILE --today DATE --output FILE --tree DIR
      split the failing TAP tests in FILE into quarantined and not
Both print one JSON object. A missing list file is an empty list.

classify trusts nothing it cannot check, since the output comes from the code
under test: the output must be TAP and nothing else (an optional "TAP version"
line, plans, results and "#" diagnostics; any other line, such as a second
runner's output or a truncation note, is an integrity error); every TAP
stream must open with a plan 1..N and number its tests 1..N exactly once; every failure must name its test file; a failing TODO or
SKIP test, a failure with no test file, or a quarantined name that is not
defined exactly once in its file in DIR is an integrity error, and with any
integrity error nothing is quarantined.
"""

import argparse
import datetime
import json
import os
import re
import sys

MAX_ENTRIES = 10
MAX_DAYS = 14
TAP = re.compile(r"^(not ok|ok)[ \t]+([0-9]+)[ \t]*(.*)$")
PLAN = re.compile(r"^1\.\.([0-9]+)$")
VERSION = re.compile(r"^TAP version [0-9]+$")
WHERE = re.compile(r"in test file (.+), line [0-9]+\)?$")


def parse_date(text):
    try:
        return datetime.date.fromisoformat(text)
    except ValueError:
        return None


def read_list(path):
    try:
        with open(path, encoding="utf-8") as fh:
            return fh.read().splitlines()
    except FileNotFoundError:
        return []


def check(lines, today, total):
    errors, active, expired, seen = [], [], [], set()
    entries = 0
    for n, line in enumerate(lines, 1):
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        entries += 1
        fields = line.split("\t")
        if len(fields) != 4 or not all(f.strip() for f in fields):
            errors.append(f"line {n}: want 4 tab-separated fields: id, reason, added, expires")
            continue
        test_id, _reason, added, expires = (f.strip() for f in fields)
        if "::" not in test_id or test_id.startswith("::") or test_id.endswith("::"):
            errors.append(f"line {n}: {test_id}: a test id is <test file>::<test name>")
            continue
        a, e = parse_date(added), parse_date(expires)
        if a is None or e is None:
            errors.append(f"line {n}: dates must be YYYY-MM-DD")
            continue
        if e < a or (e - a).days > MAX_DAYS:
            errors.append(f"line {n}: {test_id}: expiry must be 0-{MAX_DAYS} days after the date added")
            continue
        if test_id in seen:
            errors.append(f"line {n}: {test_id}: listed twice")
            continue
        seen.add(test_id)
        if e < today:
            expired.append({"id": test_id, "expires": expires})
        else:
            active.append(test_id)
    cap = MAX_ENTRIES if total <= 0 else min(MAX_ENTRIES, total * 2 // 100)
    if entries > cap:
        errors.append(f"{entries} entries exceed the cap of {cap} (10 entries or 2% of {total or 'unknown'} tests)")
    return {"errors": errors, "active": active, "expired": expired, "cap": cap, "entries": entries}


def tap(path):
    """(total, failed ids, integrity errors) for the TAP streams in path."""
    errors, failed, total = [], [], 0
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            lines = fh.read().splitlines()
    except OSError:
        return 0, [], ["test output unreadable"]
    plan, seen, pending = None, set(), None

    def close_stream():
        if plan is not None and seen != set(range(1, plan + 1)):
            errors.append(f"a TAP stream planned 1..{plan} but numbered {len(seen)} distinct tests")

    def settle():
        if pending is not None:
            errors.append(f"failure without a test file: {pending}")

    for line in lines:
        if not line.strip() or VERSION.match(line):
            continue
        if not (PLAN.match(line) or TAP.match(line) or line.startswith("#")):
            errors.append("output that is not TAP: " + line[:80])
            continue
        m = PLAN.match(line)
        if m:
            settle()
            pending = None
            close_stream()
            plan, seen = int(m.group(1)), set()
            total += plan
            continue
        m = TAP.match(line)
        if m:
            settle()
            pending = None
            if plan is None:
                errors.append("a TAP result before any plan")
                continue
            number = int(m.group(2))
            if number in seen or number > plan:
                errors.append(f"TAP test number {number} repeated or outside 1..{plan}")
            seen.add(number)
            desc = m.group(3)
            directive = re.search(r" # (TODO|SKIP)\b.*$", desc, re.I)
            if directive:
                desc = desc[:directive.start()]
            if m.group(1) == "not ok":
                if directive:
                    errors.append(f"failing TODO or SKIP test: {desc.strip()}")
                else:
                    desc = re.sub(r" in [0-9]+ ?ms$", "", desc.strip())
                    pending = (desc[2:] if desc.startswith("- ") else desc).strip()
            continue
        if pending is not None and line.startswith("#"):
            w = WHERE.search(line)
            if w:
                failed.append(w.group(1).strip() + "::" + pending)
                pending = None
    settle()
    close_stream()
    return total, failed, errors


def defined_once(tree, test_id):
    path, name = test_id.split("::", 1)
    try:
        with open(os.path.join(tree, path), encoding="utf-8", errors="replace") as fh:
            text = fh.read()
    except OSError:
        return False
    found = re.findall(r'^[ \t]*@test[ \t]+(?:"((?:[^"\\]|\\.)*)"|' + r"'([^']*)')", text, re.M)
    return sum(1 for dq, sq in found if (dq or sq) == name) == 1


def main():
    p = argparse.ArgumentParser()
    p.add_argument("command", choices=("validate", "classify"))
    p.add_argument("--list", required=True)
    p.add_argument("--today", required=True)
    p.add_argument("--total", type=int, default=0)
    p.add_argument("--output")
    p.add_argument("--tree")
    args = p.parse_args()
    today = parse_date(args.today)
    if today is None:
        print(json.dumps({"errors": ["--today must be YYYY-MM-DD"]}))
        return 2
    lines = read_list(args.list)
    if args.command == "validate":
        doc = check(lines, today, args.total)
        print(json.dumps(doc))
        return 1 if doc["errors"] or doc["expired"] else 0
    if not args.output or not args.tree:
        p.error("classify needs --output and --tree")
    total, failed, integrity = tap(args.output)
    doc = check(lines, today, total)
    honoured = set() if doc["errors"] else set(doc["active"])
    for test_id in failed:
        if test_id in honoured and not defined_once(args.tree, test_id):
            integrity.append(f"{test_id}: not defined exactly once in the tree under test")
    if integrity or not failed:
        honoured = set()
    print(json.dumps({
        "total": total,
        "failed": failed,
        "quarantined": [t for t in failed if t in honoured],
        "unquarantined": [t for t in failed if t not in honoured],
        "integrity_errors": integrity,
        "list_errors": doc["errors"],
        "expired": doc["expired"],
    }))
    return 0


if __name__ == "__main__":
    sys.exit(main())
