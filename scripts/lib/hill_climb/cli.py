"""Trellis hill-climb command line."""
from __future__ import annotations

import argparse
import contextlib
from pathlib import Path
import sys

if not __package__:
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
    __package__ = "hill_climb"

from . import history, measurement, schema as s, transfer
from .store import Store, append, atomic, lock
from .validation import Campaign, append_only, validate


def parser():
    root = argparse.ArgumentParser(prog="trellis hill-climb")
    commands = root.add_subparsers(dest="action", required=True)

    def command(name, *, group=commands, campaign=False, climb=False, view=False):
        p = group.add_parser(name)
        p.add_argument("--store", metavar="DIR")
        if campaign or climb or name in ("validate", "status"):
            p.add_argument("--campaign", required=campaign or climb)
        if climb:
            p.add_argument("--climb", required=True)
        if view:
            p.add_argument("--format", choices=["text", "json"], default="text")
        return p

    p = command("digest", view=True)
    p.add_argument("--max-bytes", type=int, default=2048)
    p.add_argument("--include-transfers", action="store_true")
    p.add_argument("--tag")
    p.add_argument("--catalog")
    command("history", view=True).add_argument("--surface", required=True)
    command("status", view=True)
    p = command("init", campaign=True)
    p.add_argument("--plan", required=True)
    p.add_argument("--approved-by")
    command("protocol", climb=True).add_argument("--file", required=True)
    p = command("record", climb=True)
    p.add_argument("--type", required=True, choices=list(s.VARIANTS))
    p.add_argument("--data", required=True)
    p = command("close", campaign=True)
    p.add_argument("--outcome", required=True)
    p.add_argument("--render-summary", action="store_true")
    p = command("validate")
    p.add_argument("--range", metavar="BASE..HEAD")
    p.add_argument("--staged", action="store_true")
    p.add_argument("--allow-open", action="store_true")

    hold = commands.add_parser("holdout").add_subparsers(dest="op", required=True)
    p = command("reserve", group=hold, climb=True)
    p.add_argument("--digest", required=True)
    p.add_argument("--assurance", choices=("reserved", "controlled"), default="reserved")
    command("status", group=hold).add_argument("--digest")
    cards = commands.add_parser("transfer").add_subparsers(dest="op", required=True)
    p = command("export", group=cards, climb=True)
    p.add_argument("--tags", required=True)
    p.add_argument("--catalog")
    p = command("list", group=cards)
    p.add_argument("--tag")
    p.add_argument("--catalog")
    p = commands.add_parser("measure")
    p.add_argument("--exclusive", action="store_true", required=True)
    p.add_argument("--lane", default="default")
    p.add_argument("--timeout", type=float, default=0)
    p.add_argument("--repetitions", type=int, default=1)
    p.add_argument("--json", action="store_true")
    p.add_argument("command", nargs=argparse.REMAINDER)
    p = commands.add_parser("admit-disk")
    modes = p.add_mutually_exclusive_group(required=True)
    modes.add_argument("--reserve-gib", type=float)
    modes.add_argument("--release", action="store_true")
    modes.add_argument("--status", action="store_true")
    p.add_argument("--lease-id")
    p.add_argument("--ttl-sec", type=int, default=14400)
    return root


def load(source):
    return s.loads(sys.stdin.read() if source == "-" else Path(source).read_text(encoding="utf-8"))


def emit(rows, fmt):
    if fmt == "json":
        print(s.canonical(rows))
    else:
        for row in rows:
            print(" ".join(f"{k}={s.canonical(v)}" for k, v in row.items()))


def run(args, store):
    action = args.action
    selected = getattr(args, "campaign", None)
    if selected is not None:
        path = store.campaign(selected)
    if action == "init":
        plan = load(args.plan)
        s.require(isinstance(plan, dict) and not path.exists(), "invalid or existing campaign", 2)
        if args.approved_by is not None:
            plan.update(approved_by=args.approved_by, approved_at=s.now())
        s.plan(plan)
        s.require(plan["campaign_id"] == selected, "campaign mismatch", 2)
        atomic(path / "plan.json", plan)
        return
    if action == "holdout" and args.op == "status":
        s.require(args.digest is None or s.sha(args.digest), "invalid digest", 2)
        print(s.canonical({k: dict(v, retired=True) for k, v in store.holds().items()
                           if not args.digest or k == args.digest}))
        return
    if action == "transfer" and args.op == "list":
        print(s.canonical(list(transfer.cards(args.tag, args.catalog))))
        return
    if action == "validate":
        append_only(store, args.range, args.staged)
    campaigns = {plan["campaign_id"]: Campaign(store, plan) for plan in store.plans()}
    if selected is not None:
        s.require(selected in campaigns, "unknown campaign", 2)
        campaign = campaigns[selected]
        if hasattr(args, "climb"):
            s.require(args.climb in campaign.traces, "unknown climb", 2)
            trace = campaign.traces[args.climb]
        if action not in ("validate", "status", "transfer"):
            s.require(campaign.outcome is None, "campaign already closed", 2)
    if action == "validate":
        validate(store, campaigns, selected, args.allow_open)
        print("ok")
    elif action == "protocol":
        obj = load(args.file)
        trace.check_protocol(obj)
        validate(store, campaigns, selected, allow_open=True, drafting=True)
        s.require(not (trace.pending or trace.closed or trace.reservation)
                  and trace.active == trace.current and obj["parent_protocol_sha256"] == trace.current
                  and obj["lineage"] == len(trace.protocols) + 1, "expected fresh protocol lineage", 2)
        if trace.current:
            archive = store.child("campaigns", selected, trace.id, "protocols", trace.current + ".json")
            atomic(archive, trace.protocols[trace.current])
        atomic(trace.path / "protocol.json", obj)
        print(s.digest(obj))
    elif action in ("record", "holdout"):
        def propose(kind, data):
            event = trace.propose(kind, data)
            validate(store, campaigns, selected, allow_open=True, drafting=True)
            return event, trace.log

        if action == "holdout":
            print(store.reserve(selected, trace.id, args.digest, args.assurance, propose))
        else:
            s.require(args.type != "holdout_reserved", "use holdout reserve", 2)
            event, log = propose(args.type, load(args.data))
            append(log, event)
            print(event["event_id"])
    elif action == "close":
        campaign.outcome = load(args.outcome)
        s.outcome(campaign.outcome)
        append_only(store, None)
        # Replay all proposed closures before writing. An interrupted close may
        # already have logged some climbs, which replay reconciles on retry.
        closures = []
        for row in campaign.outcome["climbs"]:
            trace = campaign.traces.get(row["climb_id"])
            s.require(trace and trace.events, "outcome climb denominator mismatch")
            if not any(event["type"] == "campaign_closed" for event in trace.events):
                data = {key: row[key] for key in ("lifecycle_state", *s.CEILING)}
                closures.append((trace.log, trace.propose("campaign_closed", data)))
        validate(store, campaigns, selected)
        for log, event in closures:
            append(log, event)
        if args.render_summary:
            atomic(path / "SUMMARY.md", history.summary(campaign.outcome, campaign.plan), raw=True)
        atomic(path / "outcome.json", campaign.outcome)
    else:
        validate(store, campaigns, selected, allow_open=True, check_tree=action == "transfer", drafting=True)
        if action == "status":
            emit(history.status({selected: campaign} if selected else campaigns), args.format)
        elif action == "history":
            emit(history.history(campaigns, args.surface), args.format)
        elif action == "digest":
            cards = transfer.cards(args.tag, args.catalog) if args.include_transfers else []
            data = history.digest(campaigns, cards, args.max_bytes, args.format == "json")
            sys.stdout.buffer.write(data.encode())
        elif action == "transfer":
            print(s.canonical(transfer.export(trace, args.tags.split(","), args.catalog, store.repo)))


def main(argv=None):
    args = parser().parse_args(argv)
    try:
        if args.action == "measure":
            s.require(args.command[:1] == ["--"] and len(args.command) > 1 and s.slug(args.lane)
                      and args.repetitions > 0 and s.amount(args.timeout), "invalid measurement options", 2)
            args.command.pop(0)
            return measurement.measure(args)
        if args.action == "admit-disk":
            s.require(args.ttl_sec > 0 and (args.status or s.slug(args.lease_id))
                      and (args.reserve_gib is None or (s.number(args.reserve_gib) and args.reserve_gib > 0)),
                      "invalid lease", 2)
            print(s.canonical(measurement.disk(args)))
            return 0
        try:
            store = Store(args.store)
        except ValueError as exc:
            raise s.Failure(str(exc), 2) from exc
        writing = args.action in ("init", "protocol", "record", "close") or (
            args.action == "holdout" and args.op == "reserve")
        with lock(store.local / "records.lock") if writing else contextlib.nullcontext():
            run(args, store)
        return 0
    except s.Failure as exc:
        print("hill-climb:", exc, file=sys.stderr)
        return exc.code
    except (ValueError, OverflowError, KeyError, TypeError, FileNotFoundError) as exc:
        print("hill-climb:", exc, file=sys.stderr)
        if args.action == "measure":
            return 5
        return 1 if args.action == "validate" else 2
    except OSError as exc:
        print("hill-climb:", exc, file=sys.stderr)
        return 5


if __name__ == "__main__":
    sys.exit(main())
