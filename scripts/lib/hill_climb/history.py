"""Deterministic human and machine views over replayed campaigns."""
from __future__ import annotations

from . import schema as s
from .validation import ordered


def history(campaigns, surface):
    return [dict(row, campaign_id=t.campaign) for t, row in ordered(campaigns) if t.surface == surface]


def next_step(t, campaign):
    if campaign.outcome or t.closed:
        return "closed"
    if t.pending:
        return "record iteration_result"
    if not t.current:
        return "freeze protocol"
    if t.current != t.active:
        return "record baseline"
    if t.holdout:
        return "retire invalidated holdout" if t.holdout["invalidated"] else "close"
    if t.reservation:
        return "record holdout_result"
    if t.integration:
        return "reserve holdout or close"
    if t.results and t.results[-1]["verdict"] == "ceiling":
        return "review ceiling"
    if not campaign.remaining["max_iterations"] or not campaign.remaining["no_progress_iterations"]:
        return "review budget limit"
    return "record iteration_started"


def status(campaigns):
    return [dict(campaign_id=c.id, closed=bool(c.outcome), remaining_budgets=c.remaining,
                 climbs=[dict(climb_id=t.id, surface_id=t.surface, incumbent=t.incumbent,
                              open_iterations=list(t.pending), next_action=next_step(t, c))
                         for t in c.traces.values()]) for c in campaigns.values()]


def entries(campaigns, cards):
    recent = list(reversed(ordered(campaigns)))
    for t, r in recent:
        label = f"{t.campaign}/{t.id} {t.surface}"
        if r["type"] == "iteration_started" and r["iteration"] in t.pending:
            yield f"{label} open iteration {r['iteration']} {r['intervention_key']} -> record iteration_result"
        if r["type"] == "holdout_reserved" and not t.holdout:
            yield f"{label} open holdout -> record holdout_result"
        if r["type"] == "iteration_result" and (r.get("verdict") == "inconclusive" or r.get("guardrails_passed") is False):
            if not any(later.get("verdict") == "keep" and later["seq"] > r["seq"] for later in t.results):
                yield f"{label} unresolved failure {r['event_id']}"
        elif r["type"] != "iteration_result" and r.get("guardrails_passed") is False:
            yield f"{label} unresolved failure {r['event_id']}"
        if r["type"] == "holdout_result" and t.holdout["invalidated"]:
            yield f"{label} invalidated holdout"
    for t, r in recent:
        if r.get("verdict") in ("dead_end", "revert"):
            start = t.starts[r["iteration"]]
            yield f"{t.campaign}/{t.id} {t.surface} {r['verdict']} {start['intervention_key']} {r['event_id']}"
    seen = set()
    for t, r in recent:
        if t in seen or t.incumbent is None:
            continue
        seen.add(t)
        line = f"{t.campaign}/{t.id} {t.surface} incumbent {t.incumbent}"
        if t.results and t.results[-1]["protocol_sha256"] == t.active:
            result = t.results[-1]
            start = t.starts[result["iteration"]]
            line += f" predicted {start['predicted_delta']} achieved {result['delta_vs_incumbent']}"
        yield line
    for t, r in recent:
        if r.get("ceiling_type"):
            yield f"{t.campaign}/{t.id} {t.surface} ceiling {r['ceiling_type']} reopen_if {r['reopen_if']}"
    for card in cards:
        yield "transfer " + s.canonical(card)


def digest(campaigns, cards, limit, as_json):
    lines = list(entries(campaigns, cards))
    total = len(lines)

    def render(count):
        omitted = total - count
        if as_json:
            return s.canonical(dict(entries=lines[:count], omitted_entries=omitted)) + "\n"
        footer = [f"omitted_entries: {omitted}"] if omitted else []
        return "".join(line + "\n" for line in lines[:count] + footer)

    if len(render(total).encode()) <= limit:
        return render(total)
    # Count the UTF-8 footer, delimiters and final newline against the same cap.
    lo, hi = 0, total
    while hi - lo > 1:
        mid = (lo + hi) // 2
        if len(render(mid).encode()) <= limit:
            lo = mid
        else:
            hi = mid
    data = render(lo)
    s.require(len(data.encode()) <= limit, "max-bytes cannot fit omission count", 2)
    return data


def summary(outcome, plan=None):
    lines = ["# " + outcome["campaign_id"], "", "Closed " + outcome["closed_at"]]
    executed = set()
    for row in outcome["climbs"]:
        executed.add(row["climb_id"])
        lines.extend(["", f"## {row['climb_id']} {row['surface_id']}", ""])
        lines.extend(f"- {k} = {s.canonical(v)}" for k, v in sorted(row.items())
                     if k not in ("surface_id", "climb_id"))
    if plan and plan.get("surfaces"):
        unrun = [surf for surf in plan["surfaces"] if surf["climb_id"] not in executed]
        deferred_sat = [surf for surf in unrun if surf.get("bucket") in ("deferred", "saturated")]
        other_unrun = [surf for surf in unrun if surf.get("bucket") not in ("deferred", "saturated")]
        for heading, group in (("## Deferred and saturated surfaces", deferred_sat),
                               ("## Unexecuted surfaces", other_unrun)):
            if group:
                lines.extend(["", heading])
                for surf in group:
                    lines.extend(["", f"### {surf['climb_id']} {surf['surface_id']}", ""])
                    lines.append(f"- bucket = {s.canonical(surf.get('bucket'))}")
                    lines.append(f"- baseline = {s.canonical((surf.get('targets') or {}).get('baseline'))}")
                    lines.append(f"- reopen_if = {s.canonical(surf.get('reopen_if'))}")
    return "\n".join(lines) + "\n"
