"""Publish only derived recipe fields. Treat catalog files as untrusted input."""
from __future__ import annotations

import getpass
from pathlib import Path
import re

from . import schema as s
from .store import atomic, home, read

LEAK = re.compile(
    r"[/\\@]|(?:bearer\b|api[_ -]?key|access[_ -]?token|secret\s*[:=]|password\s*[:=]|"
    r"(?<![A-Za-z0-9])sk(?:[-_](?:live|test|proj|ant|or)[-_][A-Za-z0-9_-]{8,}|-[A-Za-z0-9]{20,})|"
    r"gh[pousr]_|github_pat_|AKIA|AIza|xox[baprs]-|prompt\b|<\|im_start\|>|"
    r"(?:system|assistant|user)\s*:|(?:repo|repository|username)\s*[:=])", re.I)


def scrub(card, repo=None):
    private = [getpass.getuser(), Path.home().name]
    if repo:
        private.append(repo.name)
    for value in card.values():
        for item in value if isinstance(value, list) else [value]:
            if isinstance(item, str):
                leaked = LEAK.search(item) or any(
                    name and re.search(r"(?<![a-z0-9])" + re.escape(name) + r"(?![a-z0-9])", item, re.I)
                    for name in private)
                s.require(not leaked, "private content refused in transfer card")
    s.card(card)
    return card


def catalog(directory=None):
    return Path(directory) if directory else home() / "state/hill-climb-cards"


def cards(tag=None, directory=None):
    for path in sorted(catalog(directory).glob("*.json")):
        card = scrub(read(path))
        s.require(card["card_id"] == path.stem, "card identity mismatch")
        if not tag or tag in card["tags"]:
            yield card


def export(trace, tags, directory, repo):
    s.require(trace.active and trace.baseline and not trace.pending, "need completed evidence and nonzero baseline")
    proto = trace.protocols[trace.active]
    metric = proto["primary_metric"]
    sign = 1 if metric["direction"] == "higher_is_better" else -1
    gain = sign * (trace.incumbent - trace.baseline) / abs(trace.baseline)
    results = [r for r in trace.results if r["protocol_sha256"] == trace.active]
    s.require(results, "need an iteration result")
    patterns = [trace.starts[r["iteration"]]["intervention_key"] for r in results]
    limit = trace.closed or results[-1]
    card = dict(tags=tags, surface_class=trace.surface.split(".")[0],
                protocol_mode=proto["protocol_mode"],
                intervention_pattern=", ".join(dict.fromkeys(patterns)),
                relative_gain_pct=round(100 * gain, 6),
                guardrail_pattern=", ".join(g["name"] for g in proto["guardrails"]) or "none",
                ceiling_type=limit["ceiling_type"], reopen_if=limit["reopen_if"],
                lessons=[f"{key} {row['verdict']}" for key, row in zip(patterns, results)])
    card["card_id"] = s.digest(card)[:24]
    scrub(card, repo)
    atomic(catalog(directory) / (card["card_id"] + ".json"), card)
    return card
