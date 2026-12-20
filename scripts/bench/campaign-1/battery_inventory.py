#!/usr/bin/env python3
"""Pin the local runner and tracked Bats declarations. Additions are allowed."""
from __future__ import annotations

import argparse
from collections import Counter
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[3]
PIN = Path(__file__).with_name("pinned-inventory.json")
SKIP_FAMILIES = [
    "/".join(("scripts", "tests", f"{name}.bats"))
    for name in ("disk-janitor-lib", "native-hooks-delivery", "attach-fastpath", "owner-verify-batch")
]
# Keep the exact source spelling, including escaped quotes in a title.
TEST = re.compile(r'^[ \t]*@test[ \t]+"((?:[^"\\\n]|\\.)*)"[ \t]*\{', re.MULTILINE)


def sha256(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def digest(lines) -> str:
    return sha256("".join(line + "\n" for line in sorted(lines)))


def scan() -> tuple[list[str], dict[str, list[str]]]:
    stages = subprocess.check_output(
        ["bash", "scripts/run-tests.sh", "--scope=local", "--list"], cwd=ROOT,
        encoding="utf-8",
    ).splitlines()
    paths = subprocess.check_output(
        ["git", "ls-files", "-z", "--", "*.bats"], cwd=ROOT, encoding="utf-8",
    )
    tests = {}
    for path in sorted(filter(None, paths.split("\0"))):
        try:
            source = (ROOT / path).read_text(encoding="utf-8")
        except FileNotFoundError:
            # Unstaged deletions still appear in the index.
            continue
        tests[path] = sorted(TEST.findall(source))
    return stages, tests


def snapshot(stages, tests) -> dict:
    if not stages or not any(tests.values()):
        raise ValueError("refusing to pin an empty inventory")
    # Titles can quote private paths and release commands. Only their fingerprints
    # belong in the published pin. The canonical digest still uses original text.
    return {
        "stage_count": len(stages),
        "stages_sha256": digest(stages),
        "bats_file_count": len(tests),
        "bats_test_count": sum(map(len, tests.values())),
        "bats_tests_sha256": digest(
            f"{path}\t{title}" for path, titles in tests.items() for title in titles
        ),
        "macos_skip_families": SKIP_FAMILIES,
        "stages": stages,
        "bats_title_sha256": {
            path: [sha256(title) for title in titles] for path, titles in tests.items()
        },
    }


def verify(pin, stages, tests) -> dict:
    expected = pin["stages"]
    titles = pin["bats_title_sha256"]
    if not (
        isinstance(expected, list) and expected
        and len(expected) == pin["stage_count"]
        and digest(expected) == pin["stages_sha256"]
        and isinstance(titles, dict) and titles
        and all(isinstance(v, list) for v in titles.values())
        and sum(map(len, titles.values())) == pin["bats_test_count"] > 0
        and len(titles) == pin["bats_file_count"]
        and pin["macos_skip_families"] == SKIP_FAMILIES
    ):
        raise ValueError("inconsistent inventory pin")

    # Count occurrences so losing one of two identical declarations also fails.
    old, new = Counter(expected), Counter(stages)
    missing = []
    added = []
    matched = []
    for path in sorted(titles.keys() | tests.keys()):
        remaining = Counter(titles.get(path, []))
        for title in tests.get(path, []):
            key = sha256(title)
            if remaining[key]:
                remaining[key] -= 1
                matched.append(f"{path}\t{title}")
            else:
                added.append({"relative_path": path, "title": title})
        for key in remaining.elements():
            missing.append({"relative_path": path, "title_sha256": key})
    if not missing and digest(matched) != pin["bats_tests_sha256"]:
        raise ValueError("pinned Bats digest mismatch")
    return {
        "ok": not (old - new or missing),
        "stage_count": len(stages),
        "bats_test_count": sum(map(len, tests.values())),
        "missing_stages": sorted((old - new).elements()),
        "missing_tests": missing,
        "added_stages": sorted((new - old).elements()),
        "added_tests": added,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("snapshot").add_argument("--output", type=Path)
    commands.add_parser("verify").add_argument("--pinned", type=Path, default=PIN)
    args = parser.parse_args()
    try:
        stages, tests = scan()
        if args.command == "snapshot":
            # JSON-escape path separators: these names are data, never runtime
            # references to files in the stripped release payload.
            data = json.dumps(snapshot(stages, tests), indent=2).replace("/", r"\/") + "\n"
            if args.output:
                args.output.write_text(data, encoding="utf-8")
            else:
                sys.stdout.write(data)
            return 0
        result = verify(json.loads(args.pinned.read_text(encoding="utf-8")), stages, tests)
    except (OSError, subprocess.CalledProcessError, ValueError, TypeError, KeyError) as exc:
        result = {"ok": False, "error": str(exc)}
    print(json.dumps(result, separators=(",", ":")))
    return 0 if result["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
