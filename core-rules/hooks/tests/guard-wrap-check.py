#!/usr/bin/env python3
"""A command the guard refuses stays refused when something precedes or follows it.

Wraps every refused one-line row of parity-cases.json in each `wrapping` form of
that file and asks the generated bash include, once per engine. The commands are matched as text and
never run. The native and pi suites run the same forms through their own engines.
Usage: guard-wrap-check.py INCLUDE PARITY-CASES. Exit 1 names each form let through.
"""
import json
import subprocess
import sys

BODY = """. "$1"
while IFS= read -r -d '' c; do
  if _gr_destructive "$2" "$c" >/dev/null 2>&1; then echo "$GR_DENY_ID"; else echo allow; fi
done"""


def main(include, cases_path):
    with open(cases_path, encoding="utf-8") as handle:
        cases = json.load(handle)
    return max(check(include, cases, engine) for engine in ("claude", "codex"))


def check(include, cases, engine):
    forms, skip = cases["wrapping"]["forms"], cases["wrapping"]["skip"]
    asked = []
    for row in cases["destructive"]:
        expect, command = row["expect"], row["command"]
        expect = expect if isinstance(expect, str) else expect[engine]
        # A here-doc, a comment or an open ending changes what the added text means.
        if "deny:" not in expect or row["id"] in skip or "\n" in command or "<<" in command \
                or "#" in command or command.rstrip()[-1] in "\\&|;":
            continue
        asked += [(row["id"], before + command + after) for before, after in forms]
    data = b"".join(text.encode() + b"\0" for _, text in asked)
    out = subprocess.run(["/bin/bash", "-c", BODY, "_", include, engine], input=data, stdout=subprocess.PIPE, check=True)
    answers = out.stdout.decode().split()
    if len(answers) != len(asked) or len(asked) < 500:
        sys.exit(f"{engine}: {len(answers)} answers to {len(asked)} commands")
    leaks = [f"allowed {name}: {text}" for (name, text), answer in zip(asked, answers) if answer == "allow"]
    print(*leaks, f"{engine}: {len(asked)} wrapped commands, {len(leaks)} allowed", sep="\n")
    return 1 if leaks else 0


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:]))
