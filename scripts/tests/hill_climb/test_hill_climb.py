from __future__ import annotations

import base64
from contextlib import contextmanager, redirect_stderr, redirect_stdout
import hashlib
import io
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "lib"))

from hill_climb import cli, history, measurement, schema as s, transfer
from hill_climb.store import Store, append, atomic, git, read
from hill_climb.validation import Campaign, append_only, validate

SCRIPTS = Path(__file__).resolve().parents[2]
SHA = "a" * 64
HEAD = "b" * 40
TIME = "2026-12-17T00:00:00Z"
SNAP = dict(host_hash="a" * 16, load_avg_1m=0, free_disk_gib=30, thermal_state="unknown")
BASE = dict(value=10, repetitions=[10], noise_floor=0, mde=1, condition="quiet",
            env_snapshot=SNAP, commit_sha=HEAD)
COST = dict(agent_usd=1, external_api_usd=1, compute_minutes=1)
CLOSED = dict(lifecycle_state="experiment_kept", ceiling_type=None, reopen_if=None)
INTEGRATION = dict(integration_head_sha=HEAD, baseline_remeasured=10, candidate_remeasured=9,
                   delta_integrated=-1, guardrails_passed=True, condition="quiet", env_snapshot=SNAP)


def plan(name="wave", count=1):
    return dict(schema_version=1, campaign_id=name, approved_at=TIME, created_at=TIME,
                approved_by="owner", max_parallel_workers=2,
                budgets=dict(max_iterations=4, no_progress_iterations=2,
                             agent_budget_ceiling_usd=4, external_api_usd=4, compute_minutes=4),
                surfaces=[dict(surface_id=f"cpu.speed{i}", climb_id=f"HC-{i}", bucket="candidate",
                               provenance="M", resource="cpu-exclusive", requires=[], conflicts=[],
                               invalidates=[], prior_campaign=None, reopen_if=None,
                               targets=dict(unit="s", direction="lower_is_better", baseline=10,
                                            wave=7, stretch=5, minimum_effect=1))
                          for i in range(1, count + 1)])


def protocol(name="wave", i=1):
    return dict(schema_version=1, campaign_id=name, climb_id=f"HC-{i}", surface_id=f"cpu.speed{i}",
                protocol_mode="paired_performance", harness_command="fixture", harness_sha256=SHA,
                dataset_sha256=None, holdout_sha256=SHA, lineage=1, parent_protocol_sha256=None,
                sampling=dict(repetitions=1, paired_interleaving="AB_BA"), judge=None,
                primary_metric=dict(name="time", unit="s", direction="lower_is_better", mde=1),
                guardrails=[dict(name="inventory", op="eq", threshold=SHA)])


def start(i=1, **changes):
    return {**dict(iteration=i, intervention_key="batch", scope="single_variable", hypothesis="faster",
                   predicted_delta=-3, prior_attempt=None, changed_assumption=None), **changes}


def result(i=1, verdict="keep", **changes):
    return {**dict(iteration=i, verdict=verdict, value=8, incumbent_before=10, delta_vs_incumbent=-2,
                   incumbent_after=8 if verdict == "keep" else 10, guardrails_passed=True,
                   guardrail_details={}, condition="quiet", env_snapshot=SNAP, commit_sha=HEAD,
                   ceiling_type=None, reopen_if=None, cost=COST), **changes}


def outcome():
    return dict(schema_version=1, closed_at=TIME, campaign_id="wave",
                climbs=[dict(climb_id="HC-1", surface_id="cpu.speed1", baseline=10, incumbent=8,
                             integrated_value=None, holdout_value=None, iterations_run=1, spent=COST, **CLOSED)])


def fixtures():
    for name, obj in dict(plan=plan(), protocol=protocol(), baseline=BASE, iteration_started=start(),
                          iteration_result=result(), campaign_closed=CLOSED, outcome=outcome()).items():
        atomic(Path(name + ".json"), obj)


@contextmanager
def working(path):
    before = Path.cwd()
    os.chdir(path)
    try:
        yield
    finally:
        os.chdir(before)


class HillClimb(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        env = patch.dict(os.environ, HOME=str(self.root), TRELLIS_HOME=str(self.root / "local"),
                         GIT_CONFIG_GLOBAL=str(self.root / "gitconfig"), GIT_CONFIG_NOSYSTEM="1",
                         PYTHONDONTWRITEBYTECODE="1")
        env.start()
        self.addCleanup(env.stop)
        cwd = working(self.root)
        cwd.__enter__()
        self.addCleanup(cwd.__exit__, None, None, None)
        with patch("hill_climb.store.git", return_value=None):
            self.store = Store()
        self.c = self.make()
        self.t = self.c.traces["HC-1"]

    def make(self, name="wave", count=1):
        config = plan(name, count)
        path = self.store.campaign(name)
        atomic(path / "plan.json", config)
        for i in range(1, count + 1):
            atomic(path / f"HC-{i}/protocol.json", protocol(name, i))
        return Campaign(self.store, config)

    def check(self, *campaigns, **kwargs):
        validate(self.store, {c.id: c for c in campaigns or (self.c,)}, **kwargs)

    def run_cli(self, expected, *args):
        stderr = io.StringIO()
        with redirect_stdout(io.StringIO()), redirect_stderr(stderr):
            code = cli.main(args)
        self.assertEqual(code, expected, stderr.getvalue())
        return stderr.getvalue()

    def attempt(self, verdict="keep", **changes):
        self.t.propose("baseline", BASE)
        self.t.propose("iteration_started", start())
        self.t.propose("iteration_result", result(verdict=verdict, **changes))

    def repo(self):
        git("init", "-q")
        Path("code").write_text("original")
        self.commit()
        self.store = Store()
        return git("rev-parse", "HEAD")

    def commit(self):
        git("add", ".")
        git("-c", "user.email=fixture@example.invalid", "-c", "user.name=Fixture", "commit", "-qm", "fixture")

    def test_closed_schemas_and_canonical_digest(self):
        self.assertEqual(s.digest({"b": 2, "a": "é"}), hashlib.sha256(b'{"a":"\\u00e9","b":2}').hexdigest())
        for fn, obj in ((s.plan, plan()), (s.protocol, protocol()), (s.outcome, outcome())):
            fn(obj)
            for key in obj:
                with self.assertRaises(ValueError):
                    fn({k: v for k, v in obj.items() if k != key})
        for raw in ['{"a":1,"a":2}', 'NaN', '1e9999']:
            with self.assertRaises(ValueError):
                s.loads(raw)
        with self.assertRaises(ValueError):
            s.plan(dict(plan(), schema_version=True))

    def test_store_rejects_dot_trellis(self):
        Path(".trellis").mkdir()
        Path("link").symlink_to(".trellis")
        with patch("hill_climb.store.git", return_value=None):
            for path in [".trellis", ".trellis/sub", "link/sub"]:
                with self.assertRaises(ValueError):
                    Store(path)

    def test_validate_rejects_deleted_or_edited_event(self):
        self.repo()
        append(self.t.log, self.t.propose("baseline", BASE))
        self.commit()
        base = git("rev-parse", "HEAD")
        append(self.t.log, self.t.propose("iteration_started", start()))
        self.commit()
        with patch("hill_climb.validation.git", wraps=git) as calls:
            append_only(self.store, base + "..HEAD")
        for args, _ in calls.call_args_list:
            if args[0] == "diff":
                self.assertIn("--no-renames", args)
                self.assertFalse(any(arg.startswith("--output-indicator-old") for arg in args))
        self.t.log.write_text(self.t.log.read_text().replace("faster", "slower"))
        self.commit()
        with self.assertRaisesRegex(s.Failure, "append-only"):
            append_only(self.store, "HEAD~1..HEAD")
        self.t.log.unlink()
        self.commit()
        with self.assertRaisesRegex(s.Failure, "append-only"):
            append_only(self.store, "HEAD~1..HEAD")

    def test_validate_rejects_unpaired_start(self):
        self.t.propose("baseline", BASE)
        self.t.propose("iteration_started", start())
        with self.assertRaisesRegex(s.Failure, "unpaired"):
            self.check()

    def test_staged_rewrite_hidden_by_worktree_restore(self):
        append(self.t.log, self.t.propose("baseline", BASE))
        self.repo()
        original = self.t.log.read_bytes()
        self.t.log.write_bytes(original.replace(b'quiet', b'unknown'))
        git("add", ".")
        self.t.log.write_bytes(original)
        for flags in [(), ("--staged",), ("--range", "HEAD..HEAD", "--staged")]:
            self.assertIn("append-only", self.run_cli(1, "validate", *flags))

    def test_cli_protocol_amendment_and_tampering(self):
        climb = ("--campaign", "wave", "--climb", "HC-1")
        baseline = ("record", *climb, "--type", "baseline", "--data", "baseline.json")
        atomic(Path("baseline.json"), BASE)
        self.run_cli(0, *baseline)
        self.repo()

        amended = dict(protocol(), lineage=2, parent_protocol_sha256=self.t.current,
                       harness_command="second fixture")
        atomic(Path("amendment.json"), amended)
        self.run_cli(0, "protocol", *climb, "--file", "amendment.json")
        self.run_cli(0, *baseline)
        self.run_cli(0, "validate")
        git("add", ".")
        self.run_cli(0, "validate", "--staged")
        self.commit()
        check_range = ("validate", "--range", "HEAD~1..HEAD")
        self.run_cli(0, *check_range)

        archive = self.t.path / "protocols" / (self.t.current + ".json")
        self.assertEqual(read(archive), protocol())
        # Whitespace preserves the canonical digest but still rewrites history.
        archive.write_bytes(archive.read_bytes() + b"\n")
        self.commit()
        self.assertIn("immutable", self.run_cli(1, *check_range))

        atomic(self.t.path / "protocol.json", dict(amended, harness_command="silent edit"))
        self.commit()
        self.assertIn("immutable within a lineage", self.run_cli(1, *check_range))

    def test_protocol_files_immutable_in_index_worktree_and_range(self):
        paths = [self.t.path / "protocol.json", self.t.path / "protocol-old.json",
                 self.t.path / "protocols" / (SHA + ".json")]
        for path in paths[1:]:
            atomic(path, protocol())
        self.repo()
        for path in paths:
            with self.subTest(path=path):
                original = path.read_bytes()
                # Only the planned live file can advance its lineage.
                if path.name == "protocol.json":
                    path.write_bytes(original + b"\n")
                else:
                    atomic(path, dict(protocol(), lineage=2, parent_protocol_sha256=self.t.current))
                self.assertIn("immutable", self.run_cli(1, "validate"))
                git("add", ".")
                path.write_bytes(original)
                self.assertIn("immutable", self.run_cli(1, "validate", "--staged"))
                path.unlink()
                path.symlink_to("missing")
                self.assertIn("immutable", self.run_cli(1, "validate"))
                path.unlink()
                self.commit()
                self.assertIn("immutable", self.run_cli(1, "validate", "--range", "HEAD~1..HEAD"))
                path.write_bytes(original)
                self.commit()
                self.run_cli(0, "validate", "--range", "HEAD~1..HEAD")

    def test_keep_integrity_record_and_validate(self):
        for row in [result(delta_vs_incumbent=2), result(value=11, incumbent_after=11,
                                                        delta_vs_incumbent=1),
                    result(value=9.9, incumbent_after=9.9, delta_vs_incumbent=-0.1)]:
            with self.subTest(row=row):
                self.t.log.unlink(missing_ok=True)
                t = self.make().traces["HC-1"]
                append(t.log, t.propose("baseline", BASE))
                append(t.log, t.propose("iteration_started", start()))
                atomic(Path("result.json"), row)
                self.run_cli(1, "record", "--campaign", "wave", "--climb", "HC-1",
                             "--type", "iteration_result", "--data", "result.json")
                self.assertEqual(len(t.log.read_text().splitlines()), 2)
                append(t.log, t.propose("iteration_result", row))
                self.run_cli(1, "validate")

    def test_keep_uses_strictest_matching_threshold_and_exact_decimal(self):
        for limit in ("plan", "protocol", "baseline", None):
            with self.subTest(limit=limit):
                c = self.make(count=2)
                c.plan["surfaces"][1]["targets"].update(direction="higher_is_better",
                                                        minimum_effect=0.2 if limit == "plan" else 0.1)
                proto = protocol(i=2)
                proto["primary_metric"].update(direction="higher_is_better",
                                               mde=0.2 if limit == "protocol" else 0.1)
                atomic(c.traces["HC-2"].path / "protocol.json", proto)
                c = Campaign(self.store, c.plan)
                t = c.traces["HC-2"]
                t.propose("baseline", dict(BASE, mde=0.2 if limit == "baseline" else 0.1))
                t.propose("iteration_started", start())
                t.propose("iteration_result", result(value=10.1, incumbent_after=10.1,
                                                     delta_vs_incumbent=0.1))
                if limit:
                    with self.assertRaisesRegex(s.Failure, "improvement"):
                        self.check(c)
                else:
                    self.check(c)

    def test_keep_defaults_missing_thresholds_to_zero(self):
        config, proto, base = plan(), protocol(), BASE.copy()
        del config["surfaces"][0]["targets"]["minimum_effect"]
        del proto["primary_metric"]["mde"]
        del base["mde"]
        atomic(self.c.path / "plan.json", config)
        atomic(self.t.path / "protocol.json", proto)
        t = Campaign(self.store, config).traces["HC-1"]
        for kind, data in [("baseline", base), ("iteration_started", start()),
                           ("iteration_result", result())]:
            append(t.log, t.propose(kind, data))
        self.run_cli(0, "validate")

    def test_validate_rejects_baseline_after_intervention(self):
        self.t.propose("iteration_started", start())
        self.t.propose("baseline", BASE)
        with self.assertRaisesRegex(s.Failure, "baseline"):
            self.check()

    def test_validate_rejects_protocol_drift(self):
        self.t.propose("baseline", BASE)["protocol_sha256"] = "0" * 64
        with self.assertRaisesRegex(s.Failure, "digest"):
            self.check()

    def test_new_lineage_requires_new_baseline(self):
        append(self.t.log, self.t.propose("baseline", BASE))
        atomic(self.t.path / "protocols" / (self.t.current + ".json"), protocol())
        atomic(self.t.path / "protocol.json", dict(protocol(), lineage=2, parent_protocol_sha256=self.t.current))
        c = Campaign(self.store, plan())
        c.traces["HC-1"].propose("iteration_started", start())
        with self.assertRaisesRegex(s.Failure, "baseline"):
            self.check(c, allow_open=True)
        good = Campaign(self.store, plan())
        good.traces["HC-1"].propose("baseline", BASE)
        self.check(good)

    def test_validate_rejects_unjustified_repeat(self):
        for prior, change in [(None, None), ("HC-1-8", "changed"), ("HC-1-3", None)]:
            self.c = self.make()
            self.t = self.c.traces["HC-1"]
            self.attempt("dead_end")
            self.t.propose("iteration_started", start(2, prior_attempt=prior, changed_assumption=change))
            with self.assertRaisesRegex(s.Failure, "repeat"):
                self.check(allow_open=True)

    def test_validate_rejects_budget_exceeded(self):
        for key in plan()["budgets"]:
            c = self.make()
            c.plan["budgets"][key] = 1
            t = c.traces["HC-1"]
            t.propose("baseline", BASE)
            for i in (1, 2):
                t.propose("iteration_started", start(i, intervention_key=f"try{i}"))
                t.propose("iteration_result", result(i, "revert"))
            with self.assertRaisesRegex(s.Failure, key):
                self.check(c)

    def test_typed_ceiling(self):
        with self.assertRaises(s.Failure):
            self.attempt("ceiling", ceiling_type="economic")
        self.t.propose("iteration_result", result(verdict="ceiling", ceiling_type="pareto", reopen_if="change"))
        self.check()

    def test_repeat_tracks_ceiling_and_all_prior_failures(self):
        self.attempt("ceiling", ceiling_type="economic", reopen_if="cheaper")
        self.t.propose("iteration_started", start(2, intervention_key="other"))
        self.t.propose("iteration_result", result(2, "revert"))
        self.t.propose("iteration_started", start(3))
        with self.assertRaisesRegex(s.Failure, "repeat"):
            self.check(self.make_from_events(), allow_open=True)
        self.t.events[-1].update(prior_attempt="HC-1-3", changed_assumption="less memory")
        self.t.propose("iteration_result", result(3, "dead_end"))
        self.c.plan["budgets"]["no_progress_iterations"] = 3
        self.t.propose("iteration_started", start(4, prior_attempt="HC-1-3",
                                                  changed_assumption="lower prices"))
        self.check(allow_open=True)

    def test_progress_streak_in_campaign_order_and_peak_limit(self):
        for order in [(1, 2, 1), (1, 1, 2)]:
            c = self.make(count=2)
            c.plan["budgets"]["no_progress_iterations"] = 1
            for t in c.traces.values():
                t.propose("baseline", BASE)
            for i, climb in enumerate(order, 1):
                t = c.traces[f"HC-{climb}"]
                t.propose("iteration_started", start(i, intervention_key=f"try{i}"))
                t.propose("iteration_result", result(i, "keep" if climb == 2 else "revert"))
            if order[-1] == 2:
                with self.assertRaisesRegex(s.Failure, "no_progress_iterations"):
                    self.check(c)
            else:
                self.check(c)
                self.assertEqual(c.remaining["no_progress_iterations"], 0)

    def test_all_measured_costs_count_in_budget_and_outcome(self):
        self.attempt()
        self.t.events[0]["cost"] = COST
        self.t.propose("integration", dict(INTEGRATION, cost=COST))
        self.t.propose("holdout_reserved", dict(holdout_sha256=SHA, reserved_at_head_sha=HEAD,
                                                assurance="reserved"))
        self.t.propose("holdout_result", dict(holdout_sha256=SHA, assurance="reserved",
                                              evaluated_head_sha=HEAD, invalidated=False, value=9,
                                              delta_vs_baseline=-1, guardrails_passed=True, cost=COST))
        self.t.propose("campaign_closed", CLOSED)
        self.c.outcome = outcome()
        self.c.outcome["climbs"][0].update(integrated_value=9, holdout_value=9,
                                          spent=dict.fromkeys(s.COSTS, 4))
        self.check()
        for key in ("agent_budget_ceiling_usd", "external_api_usd", "compute_minutes"):
            self.assertEqual(self.c.remaining[key], 0)
            c = self.make_from_events()
            c.plan["budgets"][key] = 3
            with self.assertRaisesRegex(s.Failure, key):
                self.check(c)

    def test_close_preflights_all_climbs_and_appends_once(self):
        c = self.make(count=2)
        data = outcome()
        for i, t in enumerate(c.traces.values(), 1):
            for kind, row in [("baseline", BASE), ("iteration_started", start()),
                              ("iteration_result", result())]:
                append(t.log, t.propose(kind, row))
            if i == 2:
                data["climbs"].append(dict(data["climbs"][0], climb_id=t.id, surface_id=t.surface,
                                            ceiling_type="economic", reopen_if="cheaper", incumbent=5))
        args = ("close", "--campaign", "wave", "--outcome", "out.json")
        atomic(Path("out.json"), data)
        self.run_cli(1, *args)
        self.assertFalse((c.path / "outcome.json").exists())
        self.assertEqual(len(self.t.log.read_text().splitlines()), 3)
        data["climbs"][1]["incumbent"] = 8
        atomic(Path("out.json"), data)
        first = c.traces["HC-1"]
        append(first.log, first.propose("campaign_closed", CLOSED))
        self.run_cli(0, *args)
        for t, row in zip(c.traces.values(), data["climbs"]):
            events = t.log.read_text().splitlines()
            self.assertEqual(len(events), 4)
            closed = s.loads(events[-1])
            self.assertEqual(closed["type"], "campaign_closed")
            self.assertEqual({k: closed[k] for k in CLOSED}, {k: row[k] for k in CLOSED})
        self.run_cli(0, "validate")

    def test_close_replays_proposed_event_before_writing(self):
        self.attempt()
        for event in self.t.events:
            append(self.t.log, event)
        atomic(Path("out.json"), outcome())
        with patch("hill_climb.schema.now", return_value="2000-01-01T00:00:00Z"):
            error = self.run_cli(1, "close", "--campaign", "wave", "--outcome", "out.json")
        self.assertIn("backdated", error)
        self.assertFalse((self.c.path / "outcome.json").exists())
        self.assertEqual(len(self.t.log.read_text().splitlines()), 3)

    def test_outcome_denominators(self):
        self.attempt()
        self.c.outcome = outcome()
        self.c.outcome["climbs"][0]["iterations_run"] = 0
        with self.assertRaisesRegex(s.Failure, "outcome"):
            self.check()

    def test_holdout_reserve_atomic_and_irreversible_across_worktrees(self):
        self.repo()
        git("worktree", "add", "--detach", "-q", "other")
        def record(kind, data):
            return self.t.propose(kind, data), self.t.log
        self.store.reserve("wave", "HC-1", SHA, "reserved", record)
        with working("other"), self.assertRaises(s.Failure) as err:
            Store().reserve("next", "HC-2", SHA, "reserved", record)
        self.assertEqual(err.exception.code, 4)
        self.assertEqual(read(self.t.log)["type"], "holdout_reserved")

    def hold(self, head, reserved=True, invalidated=False):
        self.t.propose("baseline", BASE)
        if reserved:
            self.t.propose("holdout_reserved", dict(holdout_sha256=SHA, reserved_at_head_sha=head, assurance="reserved"))
        self.t.propose("holdout_result", dict(holdout_sha256=SHA, assurance="reserved",
                                              evaluated_head_sha=head, invalidated=invalidated, value=9,
                                              delta_vs_baseline=-1, guardrails_passed=True))

    def test_unreserved_holdout(self):
        self.hold(HEAD, False)
        with self.assertRaisesRegex(s.Failure, "unreserved"):
            self.check()

    def test_committed_holdout_reuse_rejected_in_fresh_clone(self):
        self.hold(HEAD, invalidated=True)
        for event in self.t.events:
            append(self.t.log, event)
        t = self.make("next").traces["HC-1"]
        append(t.log, t.propose("baseline", BASE))
        self.repo()
        git("clone", "-q", ".", "fresh")
        with working("fresh"):
            store = Store()
            self.assertFalse(store.registry.exists())
            self.run_cli(0, "validate")
            self.run_cli(4, "holdout", "reserve", "--campaign", "next", "--climb", "HC-1",
                         "--digest", SHA)
            self.assertFalse(store.registry.exists())
            append(store.campaign("next") / "HC-1/events.jsonl",
                   t.propose("holdout_reserved", dict(holdout_sha256=SHA, assurance="reserved",
                                                       reserved_at_head_sha=git("rev-parse", "HEAD"))))
            self.assertIn("reused", self.run_cli(1, "validate", "--campaign", "next"))

    def test_recorded_holdouts_rejects_malformed_events(self):
        for row in (None, {}, {"type": "holdout_reserved"}, {"type": "holdout_result"}):
            with self.subTest(row=row):
                atomic(self.t.log, row)
                with self.assertRaises(ValueError):
                    list(self.store.recorded_holdouts())
                error = self.run_cli(2, "holdout", "reserve", "--campaign", "wave",
                                     "--climb", "HC-1", "--digest", SHA)
                self.assertRegex(error, "unknown event type|missing or unexpected fields")
                self.assertFalse(self.store.registry.exists())

    def test_each_holdout_event_burns_digest_outside_selected_campaign(self):
        self.hold(HEAD, invalidated=True)
        for row in self.t.events[1:]:
            with self.subTest(kind=row["type"]):
                atomic(self.t.log, row)
                c = self.make("next")
                t = c.traces["HC-1"]
                t.propose("baseline", BASE)
                t.propose("holdout_reserved", dict(holdout_sha256=SHA, assurance="reserved",
                                                  reserved_at_head_sha=HEAD))
                with self.assertRaisesRegex(s.Failure, "reused"):
                    self.check(c)
                with self.assertRaises(s.Failure) as err:
                    self.store.reserve("next", "HC-1", SHA, "reserved", self.fail)
                self.assertEqual(err.exception.code, 4)

    def test_holdout_commit_mismatch_requires_irreversible_invalidation(self):
        self.hold(HEAD)
        self.t.events[-1]["evaluated_head_sha"] = "c" * 40
        with self.assertRaisesRegex(s.Failure, "head mismatch"):
            self.check()
        c = self.make_from_events()
        correction = dict(target_event_id="HC-1-3", reason="behavior changed",
                          amended_fields={"invalidated": True})
        c.traces["HC-1"].propose("correction", correction)
        self.check(c)
        self.assertTrue(c.traces["HC-1"].holdout["invalidated"])
        self.assertFalse(c.traces["HC-1"].events[2]["invalidated"])
        c = self.make_from_events()
        c.traces["HC-1"].propose("correction", dict(correction, amended_fields={"invalidated": False}))
        with self.assertRaisesRegex(s.Failure, "restore blindness"):
            self.check(c)

    def test_post_holdout_intervention_invalidates_blind_claim(self):
        self.hold(HEAD)
        self.t.propose("iteration_started", start())
        with self.assertRaisesRegex(s.Failure, "intervention invalidates"):
            self.check(allow_open=True)

    def test_integration_remeasurement_reconciles_at_close(self):
        self.attempt()
        self.t.propose("integration", INTEGRATION)
        self.t.propose("campaign_closed", dict(CLOSED, lifecycle_state="integrated"))
        self.c.outcome = outcome()
        self.c.outcome["climbs"][0].update(lifecycle_state="integrated", integrated_value=9)
        self.check()

    def test_post_holdout_edit_invalidates_blind_claim(self):
        head = self.repo()
        self.hold(head)
        Path("code").write_text("changed")
        with self.assertRaisesRegex(s.Failure, "invalidate"):
            self.check()
        self.commit()
        with self.assertRaisesRegex(s.Failure, "invalidate"):
            self.check(self.make_from_events())

    def make_from_events(self):
        c = Campaign(self.store, plan())
        c.traces["HC-1"].events = self.t.events.copy()
        return c

    def test_invalidated_holdout_cannot_claim_value(self):
        self.hold(HEAD, invalidated=True)
        self.c.outcome = outcome()
        self.c.outcome["climbs"][0].update(incumbent=10, iterations_run=0,
                                         spent=dict.fromkeys(s.COSTS, 0), holdout_value=9)
        with self.assertRaisesRegex(s.Failure, "outcome"):
            self.check()

    def test_surface_history_cross_campaign(self):
        self.attempt("revert")
        c = self.make("next")
        t = c.traces["HC-1"]
        t.propose("baseline", BASE)
        t.propose("iteration_started", start(prior_attempt="HC-1-3", changed_assumption="different hardware"))
        self.check(self.c, c, allow_open=True)
        rows = history.history({c.id: c, self.c.id: self.c}, t.surface)
        self.assertEqual([r["campaign_id"] for r in rows], ["wave"] * 3 + ["next"] * 2)

    def test_status_and_digest_resume_mid_wave(self):
        c = self.make(count=3)
        done, active, pending = c.traces.values()
        done.propose("baseline", BASE)
        done.propose("campaign_closed", CLOSED)
        active.propose("baseline", BASE)
        active.propose("iteration_started", start())
        pending.current = None
        self.check(c, allow_open=True)
        campaigns = {c.id: c}
        status = history.status(campaigns)[0]
        self.assertEqual([t["next_action"] for t in status["climbs"]],
                         ["closed", "record iteration_result", "freeze protocol"])
        self.assertEqual(status["remaining_budgets"]["max_iterations"], 3)
        self.assertIn("HC-2 cpu.speed2 open", history.digest(campaigns, [], 2048, False))

    def test_digest_bounded_and_prioritized(self):
        self.attempt("dead_end")
        self.t.propose("iteration_started", start(2, intervention_key="second"))
        self.check(allow_open=True)
        for fmt in [True, False]:
            data = history.digest({"wave": self.c}, [], 128, fmt)
            self.assertLessEqual(len(data.encode()), 128)
            self.assertIn("open", data)
            self.assertIn("omitted_entries", data)
            if fmt:
                self.assertEqual(json.loads(data)["omitted_entries"], 2)
        full = history.digest({"wave": self.c}, [], 2048, False)
        self.assertLess(full.index("dead_end"), full.index("predicted -3 achieved -2"))

    def test_transfer_export_scrubs_and_rejects_leaks(self):
        self.attempt()
        self.check()
        card = transfer.export(self.t, ["cpu"], None, self.root)
        self.assertEqual(card["relative_gain_pct"], 20)
        transfer.scrub(dict(card, lessons=["task-based", "disk_temp"]), self.root)
        for leak in ["/" + "Users/example", "/home/test", "D:\\path", "name@example.invalid",
                     "git@example", "Bearer credential", "api_key=bad", "https://github.com/example",
                     "system prompt", self.root.name, "sk-test-abcdefgh", "sk-live-abcdefgh",
                     "token sk-proj-12345678", "sk_ant_12345678", "sk-" + "a" * 20]:
            with self.assertRaises(s.Failure):
                transfer.scrub(dict(card, lessons=[leak]), self.root)
        with self.assertRaises(ValueError):
            transfer.scrub(dict(card, extra="private"))

    def test_digest_include_transfers_by_tag(self):
        self.attempt()
        self.check()
        transfer.export(self.t, ["cpu"], None, None)
        self.assertIn("transfer", history.digest({}, transfer.cards("cpu"), 2048, False))
        self.assertFalse(list(transfer.cards("gpu")))

    def test_measure_exclusive_lock_serializes_callers(self):
        command = [sys.executable, "-B", "-S", str(SCRIPTS / "lib/hill_climb/cli.py"),
                   "measure", "--exclusive", "--", "/bin/sh", "-c",
                   "mkdir running || exit 9; sleep 0.05; rmdir running"]
        jobs = [subprocess.Popen(command, stdout=subprocess.DEVNULL) for _ in range(2)]
        self.assertEqual([job.wait(timeout=10) for job in jobs], [0, 0])
        self.assertIn("host_hash", read(self.root / "local/state/hill-climb/measure.lock"))
        del os.environ["TRELLIS_HOME"]
        jobs = [subprocess.Popen(command, stdout=subprocess.DEVNULL,
                                 env=dict(os.environ, TMPDIR=str(self.root / name)))
                for name in ("tmp1", "tmp2")]
        self.assertEqual([job.wait(timeout=10) for job in jobs], [0, 0])
        self.assertIn("host_hash", read(self.root / ".trellis/state/hill-climb/measure.lock"))
        del os.environ["HOME"]
        with patch("hill_climb.measurement.lock", side_effect=s.Failure("stop", 3)) as locked:
            self.run_cli(3, "measure", "--exclusive", "--", "true")
            locked.assert_called_once_with(Path(f"/tmp/trellis-hill-climb-{os.getuid()}.lock"))

    def test_env_snapshot_has_no_pii_or_paths(self):
        snap = measurement.snapshot()
        s.snapshot(snap)
        self.assertNotIn(socket.gethostname(), s.canonical(snap))
        self.assertNotIn("/", s.canonical(snap))
        blob = "v1:" + base64.b64encode(b"TEST=a=b\nc\0").decode()
        with patch.dict(os.environ, {measurement.CALLER_ENV: blob}):
            self.assertEqual(measurement.environment(), {"TEST": "a=b\nc"})

    def test_noise_floor_mde_computation(self):
        stats = measurement.stats([1, 2, 3])
        self.assertEqual([stats[k] for k in ("mean", "median", "stdev", "noise_floor")], [2, 2, 1, 1])
        self.assertGreater(stats["mde"], 1)
        self.assertFalse(measurement.stats([1])["mde_eligible"])

    def test_disk_admission_atomic_floor(self):
        from argparse import Namespace
        os.environ.pop("TRELLIS_VERIFIED_PAYLOAD", None)
        os.environ["TRELLIS_HILL_CLIMB_ALLOW_TEST_OVERRIDES"] = "1"
        args = Namespace(lease_id="one", reserve_gib=5, ttl_sec=1, release=False)
        for total, floor in [(100, 20), (1000, 50)]:
            os.environ["TRELLIS_HILL_CLIMB_STATVFS_OVERRIDE"] = f"{total << 30}:{(floor+5) << 30}"
            args.lease_id = "one"
            with patch("time.time", return_value=1):
                self.assertEqual(measurement.disk(args)["available_after"], floor << 30)
                leases = read(self.root / "local/state/hill-climb/disk-leases.json")
                self.assertIs(leases["one"]["statvfs_override"], True)
                args.lease_id = "two"
                with self.assertRaises(s.Failure) as err:
                    measurement.disk(args)
                self.assertEqual(err.exception.code, 3)
            with patch("time.time", return_value=3):
                self.assertEqual(list(measurement.disk(args)["leases"]), ["two"])
            args.release, args.reserve_gib = True, None
            self.assertFalse(measurement.disk(args)["leases"])
            args.release, args.reserve_gib = False, 5

    def test_disk_override_ignored_without_opt_in_or_in_verified_payload(self):
        os.environ["TRELLIS_HILL_CLIMB_STATVFS_OVERRIDE"] = "invalid"
        os.environ.pop("TRELLIS_VERIFIED_PAYLOAD", None)
        os.environ.pop("TRELLIS_HILL_CLIMB_ALLOW_TEST_OVERRIDES", None)
        self.run_cli(0, "admit-disk", "--status")
        os.environ["TRELLIS_HILL_CLIMB_ALLOW_TEST_OVERRIDES"] = "1"
        for value in ("installed", ""):
            os.environ["TRELLIS_VERIFIED_PAYLOAD"] = value
            self.run_cli(0, "admit-disk", "--status")

    def test_corrupt_disk_leases_fail_closed_without_overwriting(self):
        path = self.root / "local/state/hill-climb/disk-leases.json"
        entry = dict(bytes=1, started_at=1, ttl_sec=5)
        for raw in ["{", "[]", '{"one":{}}', '{"one":null}',
                    s.canonical({"one": dict(entry, bytes=-1)}),
                    s.canonical({"one": dict(entry, statvfs_override=1)}),
                    s.canonical({"one": dict(entry, ttl_sec=True)})]:
            with self.subTest(raw=raw):
                atomic(path, raw, raw=True)
                error = self.run_cli(3, "admit-disk", "--status")
                self.assertIn("disk-leases.json", error)
                self.assertNotIn("Traceback", error)
                self.assertEqual(path.read_text(), raw)

    def test_close_summary_includes_deferred_surfaces_and_float_spent_rounding(self):
        p = plan(count=3)
        p["budgets"]["compute_minutes"] = 100
        p["surfaces"][1].update(bucket="deferred", reopen_if="Campaign 2 trigger")
        p["surfaces"][2].update(bucket="candidate", reopen_if=None)
        c = Campaign(self.store, p)
        t = c.traces["HC-1"]
        t.propose("baseline", dict(BASE, cost=dict(agent_usd=0.0, external_api_usd=0.0, compute_minutes=61.879833411095508)))
        t.propose("iteration_started", start(1))
        t.propose("iteration_result", dict(result(1, "revert", guardrails_passed=False),
                                           cost=dict(agent_usd=0.0, external_api_usd=0.0, compute_minutes=0.0)))
        t.propose("integration", dict(INTEGRATION, guardrails_passed=False,
                                      cost=dict(agent_usd=0.0, external_api_usd=0.0, compute_minutes=0.0)))
        t.propose("iteration_started", start(2, intervention_key="fixed"))
        t.propose("iteration_result", dict(result(2, "keep"),
                                           cost=dict(agent_usd=0.0, external_api_usd=0.0, compute_minutes=10.9)))
        t.propose("campaign_closed", CLOSED)
        # IEEE-754 float sum rounds 72.779833411095508 -> 72.77983341109551; reconcile must accept 1e-9 rounding.
        c.outcome = outcome()
        c.outcome["climbs"][0].update(
            iterations_run=2,
            integrated_value=INTEGRATION["candidate_remeasured"],
            spent=dict(agent_usd=0.0, external_api_usd=0.0, compute_minutes=72.77983341109551),
        )
        self.check(c)
        # Superseded HC-1-3 iteration failure is omitted once HC-1-6 kept,
        # but failed integration HC-1-4 MUST remain visible as unresolved.
        lines = list(history.entries({"2026-12-17-demo": c}, []))
        self.assertFalse(any("unresolved failure HC-1-3" in line for line in lines))
        self.assertTrue(any("unresolved failure HC-1-4" in line for line in lines))
        # SUMMARY.md separates deferred/saturated surfaces from unexecuted candidate surfaces.
        rendered = history.summary(c.outcome, c.plan)
        self.assertIn("## Deferred and saturated surfaces", rendered)
        self.assertIn("### HC-2 cpu.speed2", rendered)
        self.assertIn('- reopen_if = "Campaign 2 trigger"', rendered)
        self.assertIn("## Unexecuted surfaces", rendered)
        self.assertIn("### HC-3 cpu.speed3", rendered)
        self.assertGreater(rendered.index("## Unexecuted surfaces"), rendered.index("### HC-2 cpu.speed2"))
