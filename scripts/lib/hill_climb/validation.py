"""Replay the same immutable records for proposed writes and offline validation."""
from __future__ import annotations

from decimal import Decimal
import re

from . import schema as s
from .store import events, git, read


def check_protocol_changes(store, changes):
    live = {store.campaign(plan["campaign_id"]) / surface["climb_id"] / "protocol.json"
            for plan in store.plans() for surface in plan["surfaces"]}
    # With renames disabled, --raw -z returns one header and one path per change.
    records = iter(changes.removesuffix("\0").split("\0"))
    for header, name in zip(records, records):
        _, _, old_oid, new_oid, status = header.split()
        path = store.repo / name
        s.require(status == "M" and path in live, "protocol files are immutable")
        # Check the actual diff endpoints, even before the first baseline or
        # when a worktree restore hides an index edit. Replay checks every link
        # in the chain, which can span multiple amendments in a single range.
        old = s.loads(git("cat-file", "blob", old_oid, cwd=store.repo))
        new = (s.loads(git("cat-file", "blob", new_oid, cwd=store.repo))
               if new_oid.strip("0") else read(path))
        s.protocol(old)
        s.protocol(new)
        s.require(new["lineage"] > old["lineage"], "protocol files are immutable within a lineage")


def append_only(store, revisions, staged=False):
    if not store.repo or not store.path.is_relative_to(store.repo):
        s.require(not (revisions or staged), "range or staged check requires a repository store")
        return
    if revisions:
        s.require(re.fullmatch(r"[^.\s-]\S*?\.\.[^.\s-]\S*", revisions)
                  and revisions.count("..") == 1, "expected BASE..HEAD", 2)
        for ref in revisions.split(".."):
            git("rev-parse", "--verify", ref + "^{commit}", cwd=store.repo)
    elif not git("rev-parse", "--verify", "HEAD", optional=True, cwd=store.repo):
        return
    prefix = ":(glob)" + store.campaigns.relative_to(store.repo).as_posix() + "/**/"
    comparisons = [revisions, "HEAD"] if revisions else ["HEAD"]
    if staged or not revisions:
        comparisons.append("--cached")
    for rev in comparisons:
        args = ("diff", "--no-ext-diff", "--no-textconv", "--no-renames", "--text",
                "--no-color", rev)
        changed = git(*args, "--raw", "-z", "--no-abbrev", "--diff-filter=MDT", "--",
                      prefix + "protocol*.json", prefix + "protocols/*.json", cwd=store.repo)
        if changed:
            check_protocol_changes(store, changed)
        diff = git(*args, "-U0", "--", prefix + "events.jsonl", cwd=store.repo)
        hunk = False
        for line in diff.split("\n"):
            if line.startswith("diff --git "):
                hunk = False
            elif line.startswith("deleted file mode "):
                raise s.Failure("events.jsonl is append-only")
            elif line.startswith("@@ "):
                hunk = True
            elif hunk and line.startswith("-"):
                raise s.Failure("events.jsonl is append-only")


def check_head(store, head):
    if not store.repo:
        return
    paths = ["."]
    if store.campaigns.is_relative_to(store.repo):
        paths.append(":(exclude,literal)" + store.campaigns.relative_to(store.repo).as_posix())
    # Committing evidence alone must not contaminate the measured tree.
    # Looking at just the end trees would miss an edit followed by a revert.
    changed = git("rev-list", "-1", head + "..HEAD", "--", *paths, cwd=store.repo)
    if not changed:
        changed = git("diff", "--no-ext-diff", "--name-only", head, "HEAD", "--", *paths, cwd=store.repo)
    s.require(not changed, "committed post-reservation changes invalidate holdout")
    dirty = git("status", "--porcelain", "--untracked-files=all", "--", *paths, cwd=store.repo)
    s.require(not dirty, "uncommitted changes invalidate holdout")


def spent(rows):
    total = dict.fromkeys(s.COSTS, Decimal(0))
    for row in rows:
        for key, value in row.get("cost", {}).items():
            total[key] += Decimal(str(value))
    return total


class Trace:
    def __init__(self, store, campaign, surface):
        self.campaign = campaign
        self.surface = surface["surface_id"]
        self.minimum_effect = surface["targets"].get("minimum_effect", 0)
        self.id = surface["climb_id"]
        self.path = store.child("campaigns", campaign, self.id)
        self.log = self.path / "events.jsonl"
        self.protocols = {}
        self.current = None
        protocol = self.path / "protocol.json"
        if protocol.exists():
            obj = read(protocol)
            self.current = s.digest(obj)
            while True:
                self.check_protocol(obj)
                self.protocols[s.digest(obj)] = obj
                parent = obj["parent_protocol_sha256"]
                if not parent:
                    break
                archive = store.child("campaigns", campaign, self.id, "protocols", parent + ".json")
                prior = read(archive)
                s.require(s.digest(prior) == parent and prior["lineage"] == obj["lineage"] - 1,
                          "broken protocol lineage")
                obj = prior
        self.events = list(events(self.log)) if self.log.exists() else []
        self.starts = {}
        self.results = []
        self.pending = {}
        self.baseline = self.incumbent = self.integration = self.closed = None
        self.reservation = self.holdout = self.active = None

    def check_protocol(self, obj):
        s.protocol(obj)
        s.require((obj["campaign_id"], obj["climb_id"], obj["surface_id"]) ==
                  (self.campaign, self.id, self.surface), "protocol identity mismatch", 2)

    def propose(self, kind, data):
        s.require(self.current, "freeze protocol first", 2)
        seq = len(self.events) + 1
        row = dict(schema_version=s.SCHEMA_VERSION, seq=seq, ts=s.now(),
                   event_id=f"{self.id}-{seq}", type=kind, protocol_sha256=self.current,
                   surface_id=self.surface, climb_id=self.id)
        s.require(isinstance(data, dict) and not row.keys() & data.keys(), "invalid event payload", 2)
        row.update(data)
        s.event(row)
        self.events.append(row)
        return row

    def replay(self, reservations):
        seen = {}
        threshold = Decimal(0)
        for seq, row in enumerate(self.events, 1):
            s.event(row)
            if seq > 1:
                s.require(row["ts"][:-1] >= self.events[seq-2]["ts"][:-1], "backdated event")
            kind = row["type"]
            sha = row["protocol_sha256"]
            s.require(row["seq"] == seq and row["event_id"] == f"{self.id}-{seq}"
                      and row["surface_id"] == self.surface and row["climb_id"] == self.id,
                      "event identity or sequence mismatch")
            s.require(sha in self.protocols, "protocol digest mismatch")
            proto = self.protocols[sha]
            s.require(not self.closed or kind == "correction", "event after campaign_closed")
            if kind == "baseline":
                s.require(not self.pending and not self.reservation and
                          proto["parent_protocol_sha256"] == self.active and sha != self.active,
                          "baseline must begin a fresh lineage")
                self.active = sha
                self.baseline = self.incumbent = row["value"]
                threshold = max(Decimal(str(v)) for v in (
                    self.minimum_effect, proto["primary_metric"].get("mde", 0), row.get("mde", 0)))
                self.integration = None
            elif kind == "correction":
                target = seen.get(row["target_event_id"])
                changes = row["amended_fields"]
                s.require(target and sha == self.active, "unknown correction target")
                # No rewriting costs, verdicts, identities or reservation history.
                allowed = {"hypothesis", "guardrail_details", "reopen_if", "invalidated"}
                s.require(changes.keys() <= allowed & target.keys(), "unsafe correction")
                if "invalidated" in changes:
                    s.require(changes["invalidated"] is True, "cannot restore blindness")
                amended = {**target, **changes}
                s.event(amended)
                if target["type"] == "holdout_result":
                    self.holdout = amended
                elif target["type"] == "campaign_closed":
                    self.closed = amended
                elif target["type"] == "iteration_started":
                    self.starts[target["iteration"]] = amended
                seen[row["target_event_id"]] = amended
            else:
                s.require(sha == self.active, "missing baseline for protocol")
                if kind == "iteration_started":
                    i = row["iteration"]
                    s.require(i not in self.starts, "duplicate iteration")
                    self.starts[i] = self.pending[i] = row
                elif kind == "iteration_result":
                    s.require(self.pending.pop(row["iteration"], None), "unpaired result")
                    s.require(row["incumbent_before"] == self.incumbent, "incorrect incumbent_before")
                    if row["verdict"] == "keep":
                        s.require(row["guardrails_passed"], "failed guardrails")
                        delta = Decimal(str(row["value"])) - Decimal(str(row["incumbent_before"]))
                        s.require(delta == Decimal(str(row["delta_vs_incumbent"])),
                                  "incorrect delta_vs_incumbent")
                        lower = proto["primary_metric"]["direction"] == "lower_is_better"
                        improvement = -delta if lower else delta
                        s.require(improvement >= threshold, "insufficient improvement for keep")
                        self.incumbent = row["value"]
                    s.require(row["incumbent_after"] == self.incumbent, "incorrect incumbent_after")
                    self.results.append(row)
                elif kind == "integration":
                    s.require(not self.pending, "integration with open iteration")
                    self.integration = row
                elif kind == "holdout_reserved":
                    s.require(not self.pending, "reservation with open iteration")
                    key = row["holdout_sha256"]
                    s.require(not self.reservation and key not in reservations, "holdout reused")
                    s.require(proto["holdout_sha256"] in (None, key), "holdout digest mismatch")
                    reservations.add(key)
                    self.reservation = row
                elif kind == "holdout_result":
                    s.require(self.reservation and not self.holdout and all(
                        self.reservation[k] == row[k] for k in ("holdout_sha256", "assurance")),
                        "unreserved, reused or upgraded holdout")
                    self.holdout = row
                elif kind == "campaign_closed":
                    s.require(not self.pending, "closing with open iterations")
                    self.closed = row
            seen[row["event_id"]] = row

    def check_blind(self, store):
        if not self.reservation or (self.holdout and self.holdout["invalidated"]):
            return
        head = self.reservation["reserved_at_head_sha"]
        if self.holdout:
            s.require(self.holdout["evaluated_head_sha"] == head, "holdout head mismatch")
        for row in self.events[self.reservation["seq"]:]:
            s.require(row["type"] not in ("iteration_started", "iteration_result", "integration"),
                      "post-reservation intervention invalidates holdout")
        check_head(store, head)

    def reconcile(self, row):
        blind = self.holdout and not self.holdout["invalidated"]
        actual_spent = spent(self.events)
        expected_spent = {k: Decimal(str(v)) for k, v in row["spent"].items()}
        spent_ok = (set(actual_spent) == set(expected_spent) and all(
            abs(actual_spent[k] - expected_spent[k]) <= Decimal("1e-9") for k in actual_spent
        ))
        s.require(row["surface_id"] == self.surface and row["iterations_run"] == len(self.results)
                  and row["baseline"] == self.baseline and row["incumbent"] == self.incumbent
                  and row["integrated_value"] == (self.integration or {}).get("candidate_remeasured")
                  and row["holdout_value"] == (self.holdout["value"] if blind else None)
                  and spent_ok,
                  "outcome disagrees with evidence for " + self.id)
        if row["lifecycle_state"] != "experiment_kept":
            s.require(self.integration and self.integration["guardrails_passed"],
                      "missing passing integration evidence")
        if self.closed:
            s.require(all(row[k] == self.closed[k] for k in ("lifecycle_state", *s.CEILING)),
                      "closure mismatch")


class Campaign:
    def __init__(self, store, plan):
        self.plan = plan
        self.id = plan["campaign_id"]
        self.path = store.campaign(self.id)
        self.traces = {r["climb_id"]: Trace(store, self.id, r) for r in plan["surfaces"]}
        expected = {t.log for t in self.traces.values()}
        for path in self.path.rglob("events.jsonl"):
            s.require(path in expected, "unplanned event log")
        outcome = self.path / "outcome.json"
        self.outcome = read(outcome) if outcome.exists() else None

    def check(self, allow_open, require_baseline):
        traces = self.traces.values()
        if not allow_open or self.outcome is not None:
            for t in traces:
                s.require(not t.pending, f"{self.id}/{t.id}: unpaired iteration_started")
        if require_baseline or self.outcome is not None:
            for t in traces:
                if t.events or len(t.protocols) > 1:
                    s.require(t.active == t.current, "protocol change requires fresh baseline")
        usage = spent(row for t in traces for row in t.events)
        usage["agent_budget_ceiling_usd"] = usage.pop("agent_usd")
        usage["max_iterations"] = sum(len(t.starts) for t in traces)
        streak = 0
        for _, row in ordered({self.id: self}):
            if row["type"] == "iteration_result":
                streak = 0 if row["verdict"] == "keep" else streak + 1
                s.require(streak <= self.plan["budgets"]["no_progress_iterations"],
                          f"{self.id}: exceeded no_progress_iterations")
        usage["no_progress_iterations"] = streak
        self.remaining = {}
        for key, limit in self.plan["budgets"].items():
            left = Decimal(str(limit)) - usage[key]
            s.require(left >= 0, f"{self.id}: exceeded {key}")
            self.remaining[key] = float(left)
        if self.outcome is not None:
            s.outcome(self.outcome)
            climbs = self.outcome["climbs"]
            expected = {t.id for t in traces if t.events}
            s.require(self.outcome["campaign_id"] == self.id and expected
                      and len(climbs) == len(expected) and {r["climb_id"] for r in climbs} == expected,
                      "outcome climb denominator mismatch")
            for row in climbs:
                self.traces[row["climb_id"]].reconcile(row)


def ordered(campaigns):
    rows = [(t, row) for c in campaigns.values() for t in c.traces.values() for row in t.events]
    return sorted(rows, key=lambda item: (item[1]["ts"][:-1], item[0].campaign,
                                          item[0].id, item[1]["seq"]))


def validate(store, campaigns, selected=None, allow_open=False, check_tree=True, drafting=False):
    # Replay covers loaded logs and proposed events. Scan the remaining logs
    # for digests outside the caller's selection.
    loaded = {t.log for c in campaigns.values() for t in c.traces.values()}
    reservations = set(store.recorded_holdouts(exclude=loaded))
    for c in campaigns.values():
        for trace in c.traces.values():
            trace.replay(reservations)
            if check_tree and selected in (None, c.id):
                trace.check_blind(store)
        c.check(allow_open or selected not in (None, c.id), not drafting and selected in (None, c.id))
    failures = {}
    for trace, row in ordered(campaigns):
        if row["type"] == "iteration_started":
            failed = failures.get((trace.surface, row["intervention_key"]))
            if failed:
                s.require(row["prior_attempt"] in failed and s.text(row["changed_assumption"]),
                          "repeat requires prior_attempt and changed_assumption")
        elif row.get("verdict") in ("revert", "dead_end", "ceiling"):
            start = trace.starts[row["iteration"]]
            key = (trace.surface, start["intervention_key"])
            failures.setdefault(key, set()).update((row["event_id"], start["event_id"]))
