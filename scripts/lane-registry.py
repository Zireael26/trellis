#!/usr/bin/env python3
"""Lane registry: which owner order each lane serves, and report-first reaping.

A lane is any delegated worker an apex starts: an hc terminal (pi foreman or
worker, Claude or Codex sub-agent, script), a named harness subagent, or a
Dynamic Workflow run. Every lane names the owner order it serves.

  hc lanes        carry labels set at spawn:
                    hc run --bg --label trellis.order=<order> \
                           --label trellis.apex=$HC_TERMINAL_ID ...
                  (or afterwards: lane-registry.py register --kind hc ...)
  subagent and    are appended to $TRELLIS_HOME/state/lane-registry.jsonl by
  workflow lanes  lane-registry.py register and closed by lane-registry.py end.
                  Registering the same lane again refreshes its last-seen time.

Ownership. An hc lane belongs to the apex in its trellis.apex label; an
unlabelled hc lane belongs to its hc parent. A registry lane belongs to the
apex it was registered under. A lane is never the apex itself.

Idle, for an hc lane:
  finished  its program ended and the terminal is still listed; reap = hc rm.
  idle      status done or idle, unchanged for at least --idle-minutes
            (default 30); reap = hc kill, then hc rm.
  settling  status done or idle for less than --idle-minutes; kept.
  active    status working; kept.
  attention status blocked or error; kept, the apex has to answer it.
  unknown   the program never reports a status (a shell, a script); kept.
An idle lane with a descendant that is not itself reapable is kept
(idle-parent), because killing it would end that descendant too.

For a registry lane, open with no register or end event for --idle-minutes
is stale. Scripts cannot stop harness subagents, so its action is TaskStop by
the owning apex, followed by lane-registry.py end; reap never changes it.

Reaping is report-first: reap prints its plan and changes nothing unless
--apply is given; --apply works children before parents, re-reads the lane
table immediately before acting on each lane, and acts only when the lane is
still the apex's own and still reapable. Lanes of
another apex are reported as other and never touched. A lane without an
order is flagged unsanctioned; it is reported, not reaped for that reason.

Usage:
  lane-registry.py register --kind {hc,subagent,workflow} --lane L --order O [--apex A]
  lane-registry.py end --lane L [--apex A] [--reason R]
  lane-registry.py report [--apex A] [--idle-minutes N] [--all] [--json]
  lane-registry.py reap [--apex A] [--idle-minutes N] [--apply] [--all] [--json]
--apex defaults to $HC_TERMINAL_ID. The hc binary is $TRELLIS_HC_BIN or hc.

Exit: 0 done; 1 an applied action failed; 2 usage error or hc unavailable
(report and reap fail closed rather than reading a partial lane table).
"""
from __future__ import annotations

import argparse
import fcntl
import json
import os
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

ORDER_LABEL = "trellis.order"
APEX_LABEL = "trellis.apex"
DEFAULT_IDLE_MINUTES = 30
REAPABLE = ("finished", "idle")


class LaneError(Exception):
    pass


def _now() -> float:
    return float(os.environ.get("TRELLIS_LANE_NOW") or time.time())


def _iso(epoch: float) -> str:
    return datetime.fromtimestamp(epoch, timezone.utc).isoformat().replace("+00:00", "Z")


def _epoch(value: str) -> float:
    return datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()


def _registry_path(home: str | None) -> Path:
    base = home or os.environ.get("TRELLIS_HOME") or os.path.join(os.path.expanduser("~"), ".trellis")
    return Path(base) / "state" / "lane-registry.jsonl"


def _hc(*args: str) -> object:
    hc = os.environ.get("TRELLIS_HC_BIN") or "hc"
    try:
        # TRELLIS_HC_BIN is the operator's own hc override; argv list, no shell.
        proc = subprocess.run([hc, *args, "--json"], capture_output=True, text=True, timeout=60)  # nosemgrep: python.lang.security.audit.dangerous-subprocess-use-tainted-env-args.dangerous-subprocess-use-tainted-env-args
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise LaneError(f"hc {args[0]} failed: {exc}") from exc
    if proc.returncode != 0:
        raise LaneError(f"hc {' '.join(args)} exited {proc.returncode}: {proc.stderr.strip() or proc.stdout.strip()}")
    try:
        return json.loads(proc.stdout or "null")
    except ValueError as exc:
        raise LaneError(f"hc {args[0]} printed invalid JSON") from exc


def _append(path: Path, record: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    # 0o700 is owner-only, stricter than the rule's suggested 0o644.
    os.chmod(path.parent, 0o700)  # nosemgrep: python.lang.security.audit.insecure-file-permissions.insecure-file-permissions
    fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    with os.fdopen(fd, "a", encoding="utf-8") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        f.write(json.dumps(record, sort_keys=True) + "\n")


def _registry_lanes(path: Path) -> dict:
    lanes: dict[tuple, dict] = {}
    if not path.is_file():
        return lanes
    for n, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        if not line.strip():
            continue
        try:
            ev = json.loads(line)
            key = (ev["apex"], ev["lane"])
            if ev["event"] == "register":
                lane = lanes.setdefault(key, {"kind": ev["kind"], "lane": ev["lane"], "apex": ev["apex"], "started": ev["ts"]})
                lane.update(order=ev["order"], kind=ev["kind"], last_seen=ev["ts"], ended=None)
            elif ev["event"] == "end" and key in lanes:
                lanes[key]["ended"] = ev["ts"]
        except (ValueError, KeyError, TypeError) as exc:
            raise LaneError(f"{path}:{n}: corrupt registry line ({exc.__class__.__name__})") from exc
    return lanes


def _hc_snapshot() -> list[dict]:
    listing = _hc("ls", "--all")
    terminals = listing.get("terminals") if isinstance(listing, dict) else None
    if not isinstance(terminals, list):
        raise LaneError("hc ls returned no terminal list")
    return [_hc("get", t["address"]) for t in terminals]


def _activity(term: dict, now: float, idle_s: float) -> tuple[str, float | None]:
    if term.get("state") == "finished":
        finished = term.get("finished_ms")
        return "finished", (now - finished / 1000) if finished else None
    status = term.get("status") or {}
    word = status.get("state") if isinstance(status, dict) else None
    since = term.get("status_ms")
    quiet = (now - since / 1000) if since else None
    if word == "working":
        return "active", quiet
    if word in ("blocked", "error"):
        return "attention", quiet
    if word in ("done", "idle"):
        return ("idle" if quiet is not None and quiet >= idle_s else "settling"), quiet
    return "unknown", quiet


def _classify_hc(terms: list[dict], apex: str, now: float, idle_s: float) -> list[dict]:
    rows = {}
    for t in terms:
        labels = t.get("labels") or {}
        owner = labels.get(APEX_LABEL) or t.get("parent")
        activity, quiet = _activity(t, now, idle_s)
        rows[t["address"]] = {
            "kind": "hc", "lane": t["address"], "name": t.get("name"), "parent": t.get("parent"),
            "apex": owner, "order": labels.get(ORDER_LABEL), "activity": activity,
            "quiet_minutes": None if quiet is None else round(quiet / 60),
            "mine": owner == apex and t["address"] != apex and t.get("name") != apex,
        }
    children: dict[str, list[str]] = {}
    for r in rows.values():
        if r["parent"]:
            children.setdefault(r["parent"], []).append(r["lane"])

    def descendants(addr: str) -> list[str]:
        return [d for child in children.get(addr, []) for d in (child, *descendants(child))]

    def busy_descendant(addr: str) -> bool:
        for child in children.get(addr, []):
            c = rows[child]
            # Another apex's live lane blocks too: killing this one would end it.
            if c["activity"] != "finished" and (not c["mine"] or c["activity"] not in REAPABLE or busy_descendant(child)):
                return True
        return False

    for r in rows.values():
        r["descendants"] = descendants(r["lane"])
        if not r["mine"]:
            r["action"] = "none (other apex)"
        elif r["activity"] == "finished":
            r["action"] = "rm"
        elif r["activity"] == "idle" and busy_descendant(r["lane"]):
            r["activity"], r["action"] = "idle-parent", "keep"
        elif r["activity"] == "idle":
            r["action"] = "kill+rm"
        else:
            r["action"] = "keep"
        r["unsanctioned"] = r["order"] is None
    return sorted(rows.values(), key=lambda r: r["lane"])


def _classify_registry(lanes: dict, apex: str, now: float, idle_s: float) -> list[dict]:
    rows = []
    for lane in lanes.values():
        if lane["ended"]:
            continue
        quiet = now - _epoch(lane["last_seen"])
        mine = lane["apex"] == apex
        stale = quiet >= idle_s
        rows.append({
            "kind": lane["kind"], "lane": lane["lane"], "apex": lane["apex"], "order": lane["order"],
            "activity": "stale" if stale else "open", "quiet_minutes": round(quiet / 60), "mine": mine,
            "action": ("TaskStop, then lane-registry.py end" if stale else "keep") if mine else "none (other apex)",
            "unsanctioned": not lane["order"],
        })
    return sorted(rows, key=lambda r: (r["kind"], r["lane"]))


def _table(args, apex: str) -> list[dict]:
    now, idle_s = _now(), args.idle_minutes * 60
    rows = _classify_hc(_hc_snapshot(), apex, now, idle_s)
    return rows + _classify_registry(_registry_lanes(_registry_path(args.home)), apex, now, idle_s)


def _print(rows: list[dict], apex: str, as_json: bool, show_all: bool, extra: dict | None = None) -> None:
    if as_json:
        print(json.dumps({"apex": apex, "lanes": rows, **(extra or {})}, sort_keys=True, indent=2))
        return
    print(f"apex {apex}: {sum(r['mine'] for r in rows)} own lanes, {sum(not r['mine'] for r in rows)} other (--all lists them)")
    for r in rows:
        if not (r["mine"] or show_all):
            continue
        flag = " UNSANCTIONED" if r["unsanctioned"] else ""
        quiet = "" if r["quiet_minutes"] is None else f" quiet {r['quiet_minutes']}m"
        print(f"{'*' if r['mine'] else ' '} {r['kind']:<8} {r['lane']:<12} {r['activity']:<11} order={r['order'] or '-'}{quiet}{flag} -> {r['action']}")


def cmd_register(args, apex: str) -> int:
    if args.kind == "hc":
        _hc("label", args.lane, f"{ORDER_LABEL}={args.order}", f"{APEX_LABEL}={apex}")
        return 0
    _append(_registry_path(args.home), {"event": "register", "kind": args.kind, "lane": args.lane,
                                         "apex": apex, "order": args.order, "ts": _iso(_now())})
    return 0


def cmd_end(args, apex: str) -> int:
    path = _registry_path(args.home)
    lane = _registry_lanes(path).get((apex, args.lane))
    if lane is None or lane["ended"]:
        print(f"no open lane {args.lane} registered under apex {apex}", file=sys.stderr)
        return 2
    _append(path, {"event": "end", "kind": lane["kind"], "lane": args.lane, "apex": apex,
                   "reason": args.reason, "ts": _iso(_now())})
    return 0


def cmd_report(args, apex: str) -> int:
    _print(_table(args, apex), apex, args.json, args.all)
    return 0


def cmd_reap(args, apex: str) -> int:
    rows = _table(args, apex)
    parents = {r["lane"]: r["parent"] for r in rows if r["kind"] == "hc"}

    def depth(lane: str) -> int:
        return 1 + depth(parents[lane]) if parents.get(lane) in parents else 0

    # Children before parents, so killing a parent never ends a lane still in the plan.
    plan = sorted((r for r in rows if r["mine"] and r["kind"] == "hc" and r["action"] in ("rm", "kill+rm")),
                  key=lambda r: (-depth(r["lane"]), r["lane"]))
    done, failed = [], []
    if args.apply:
        idle_s = args.idle_minutes * 60
        for r in plan:
            try:
                # Re-read the whole table: the lane, or a descendant old or new, may have woken since the plan.
                terms = [t for t in _hc_snapshot() if t["address"] not in done]
                fresh = next((x for x in _classify_hc(terms, apex, _now(), idle_s) if x["lane"] == r["lane"]), None)
                # A lane that ended on its own since the plan is still reaped, with rm alone.
                if fresh is None or not fresh["mine"] or fresh["action"] not in ("rm", "kill+rm"):
                    failed.append({"lane": r["lane"], "error": "changed since the plan; left alone"})
                    continue
                if fresh["action"] == "kill+rm":
                    _hc("kill", r["lane"])
                _hc("rm", r["lane"])
                done.append(r["lane"])
            except LaneError as exc:
                failed.append({"lane": r["lane"], "error": str(exc)})
    _print(rows, apex, args.json, args.all, {"applied": args.apply, "plan": [r["lane"] for r in plan], "reaped": done, "failed": failed})
    if not args.json:
        verb = "reaped" if args.apply else "would reap (dry run; --apply to act)"
        print(f"{verb}: {', '.join(done if args.apply else [r['lane'] for r in plan]) or 'nothing'}")
        for f in failed:
            print(f"not reaped {f['lane']}: {f['error']}")
    return 1 if failed and any(not f["error"].startswith("changed") for f in failed) else 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Lane registry and report-first reaping.")
    parser.add_argument("--home", default=None, help="TRELLIS_HOME override")
    sub = parser.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("register")
    p.add_argument("--kind", choices=("hc", "subagent", "workflow"), required=True)
    p.add_argument("--lane", required=True)
    p.add_argument("--order", required=True)
    p = sub.add_parser("end")
    p.add_argument("--lane", required=True)
    p.add_argument("--reason", default="accepted")
    for name in ("report", "reap"):
        p = sub.add_parser(name)
        p.add_argument("--idle-minutes", type=int, default=DEFAULT_IDLE_MINUTES)
        p.add_argument("--json", action="store_true")
        p.add_argument("--all", action="store_true", help="also list other apexes' lanes")
        if name == "reap":
            p.add_argument("--apply", action="store_true")
    for p in sub.choices.values():
        p.add_argument("--apex", default=os.environ.get("HC_TERMINAL_ID"))
    args = parser.parse_args(argv)
    if not args.apex:
        parser.error("--apex is required outside an hc terminal (HC_TERMINAL_ID unset)")
    if getattr(args, "idle_minutes", 0) < 0:
        parser.error("--idle-minutes must not be negative")
    if getattr(args, "order", "x").strip() == "":
        parser.error("--order must name the owner order the lane serves")
    try:
        return {"register": cmd_register, "end": cmd_end, "report": cmd_report, "reap": cmd_reap}[args.cmd](args, args.apex)
    except LaneError as exc:
        print(f"lane-registry: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
