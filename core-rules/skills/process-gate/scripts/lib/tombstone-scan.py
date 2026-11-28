#!/usr/bin/env python3
"""Warn about recognizable absence-only Git-source sweeps in touched Bats blocks.

Deliberately not a Bash parser: unknown statements, compound assertions, and
nontrivial helpers make a block ineligible. No candidate code is executed.
"""

import os
import re
import shlex
import subprocess
import sys
from itertools import groupby

HUNK = re.compile(rb"^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@", re.M)
HEADER = re.compile(r"^([ \t]*)@test\s+.+\s+\{\s*$")
HELPER = re.compile(r"^([A-Za-z_][A-Za-z_0-9]*)\(\)\s*\{\s*\n([^{}]+)^}\s*$", re.M)
NAME = r"[A-Za-z_][A-Za-z_0-9]*"
REPORT = r'(?:\s*\|\|\s*(?:false|return 1|\{ echo "\$\w+"; false; \}))?'
CURRENT_REPO = {"", ".", "$REPO", "${REPO}", "$REPO_ROOT", "${REPO_ROOT}"}


def git(*args):
    return subprocess.check_output(["git", "--no-replace-objects", *args], stderr=subprocess.DEVNULL)


def statements(lines):
    pending = ""
    for line in map(str.strip, lines):
        if not line or line.startswith("#"):
            continue
        pending += line
        if line.endswith("\\"):
            pending = pending[:-1] + " "
        elif line.endswith("|"):
            pending += " "
        else:
            yield pending
            pending = ""
    if pending:
        yield pending


def words(statement):
    lexer = shlex.shlex(statement, posix=True, punctuation_chars=True)
    lexer.whitespace_split = True
    try:
        return list(lexer)
    except ValueError:
        return []


def git_command(argv, command):
    if argv[1:2] == ["-C"]:
        # Only recognize conventional checkout roots; other paths may be fixtures.
        if len(argv) < 3 or argv[2] not in CURRENT_REPO:
            return False
        argv = argv[:1] + argv[3:]
    nontracked = {"--no-index", "--untracked", "--others"}
    return argv[:2] == ["git", command] and not any(
        arg in nontracked or (command == "ls-files" and re.fullmatch(r"-[A-Za-z]*o[A-Za-z]*", arg))
        for arg in argv[2:]
    )


def simple_words(argv):
    return not any(t in {"&&", "||", ";", "&", "(", ")", "<", "<<", "<<<", ">", ">>"}
                   or "`" in t or "$(" in t for t in argv)


def grep_flags(args):
    args = iter(args)
    for arg in args:
        if arg == "--":
            break
        if arg.startswith("--"):
            yield arg
            if arg in {"--regexp", "--file"}:
                next(args, None)
        elif arg.startswith("-"):
            # A short option taking a value ends the flag cluster (e.g. -ePATTERN).
            flags, *operand = re.split(r"[ABCDefdm]", arg[1:], maxsplit=1)
            yield from flags
            if operand == [""]:
                next(args, None)


def source_grep(command, helpers):
    argv = words(command)
    if argv[-2:] == ["||", "true"]:
        argv = argv[:-2]
    if len(argv) >= 4 and argv[0] == "cd" and argv[2] == "&&":
        argv = argv[3:]
    pipes = [list(stage) for bar, stage in groupby(argv, lambda t: t == "|") if not bar]
    for stage in pipes:
        if stage[-3:] == ["2", ">", "/dev/null"]:
            del stage[-3:]
    if not pipes or not all(simple_words(stage) for stage in pipes):
        return False
    source, *filters = pipes
    if git_command(source, "grep"):
        first = [source[4 if source[1] == "-C" else 2 :]]
    elif git_command(source, "ls-files") or (len(source) == 1 and source[0] in helpers):
        first = []
        if filters and filters[0][:1] == ["xargs"]:
            filters[0] = filters[0][2 if filters[0][1:2] == ["-0"] else 1 :]
    else:
        return False
    if not (first or filters) or not all(f[:1] == ["grep"] for f in filters):
        return False
    for index, args in enumerate(first + [f[1:] for f in filters]):
        flags = set(grep_flags(args))
        # Missing-file lists and initial inversions check presence/layout.
        # Later inversions can exempt known hits without changing the contract.
        if flags & {"L", "--files-without-match"} or (
            index == 0 and flags & {"v", "--invert-match"}
        ):
            return False
    return True


def absence_only(body, helpers):
    pending = set()
    checked = False
    for stmt in statements(body):
        capture = re.fullmatch(rf'(?:local )?({NAME})="\$\((.*)\)"', stmt)
        if capture and source_grep(capture[2], helpers):
            pending.add(capture[1])
            continue
        if re.fullmatch(rf"local {NAME}(?: {NAME})*", stmt):
            continue
        if stmt.startswith("run ") and source_grep(stmt[4:], helpers):
            pending.add("status")
            continue
        negated = re.fullmatch(r"(?:! |run (?:!|-1) )(.*)", stmt)
        if negated and source_grep(negated[1], helpers):
            checked = True
            continue
        assertion = re.fullmatch(rf'\[{{1,2}} (?:-z "\$({NAME})"|"\$(status)" -eq 1) \]{{1,2}}{REPORT}', stmt)
        key = (assertion[1] or assertion[2]) if assertion else None
        if key not in pending:
            return False
        pending.remove(key)
        checked = True
    return checked and not pending


def scan(base, head, excluded):
    for raw in git("diff", "--name-only", "-z", "--no-relative", "--no-renames", "--diff-filter=AMT", base, head,
                   "--", "*.bats").split(b"\0"):
        path = os.fsdecode(raw)
        if not path or path in excluded:
            continue
        try:
            patch = git("diff", "--no-renames", "--no-ext-diff", "--no-textconv", "--no-color", "-U0",
                        base, head, "--", f":(top,literal){path}")
            hunks = [(int(p), int(n or b"1")) for p, n in HUNK.findall(patch)]
            if not hunks:
                continue
            blob = git("show", f"{head}:{path}").decode("utf-8")
        except (subprocess.CalledProcessError, UnicodeDecodeError):
            continue
        helpers = set()
        for helper in HELPER.finditer(blob):
            body = list(statements(helper[2].split("\n")))
            if len(body) == 1:
                argv = words(body[0])
                if simple_words(argv) and "|" not in argv and git_command(argv, "ls-files"):
                    helpers.add(helper[1])
        start, closing = 0, ""
        lines = blob.split("\n")
        for end, line in enumerate(lines, 1):
            header = HEADER.match(line)
            if header:
                start, closing = end, header[1] + "}"
            elif start and line.rstrip() == closing:
                # Added/replaced lines intersect [start, end]; a deletion-only
                # hunk marks the gap after p, which must be inside this block.
                if any((p <= end and p + n > start) if n else (start <= p < end) for p, n in hunks):
                    if absence_only(lines[start : end - 1], helpers):
                        print(f"{path if path.isprintable() else ascii(path)}:{start}")
                start = 0


if __name__ == "__main__":
    try:
        scan(*sys.argv[1:], set(sys.stdin.read().splitlines()))
    except subprocess.CalledProcessError:
        pass  # Best-effort advisory; never block the Tests row.
