"""Pure shard selection and historical record validation; no gate processes."""
import contextlib
import importlib.util
import io
import json
import math
import os
from pathlib import Path
import tempfile
import types
import unittest
from unittest import mock

SPEC = importlib.util.spec_from_file_location(
    "gate_shard_count", Path(__file__).resolve().parents[1] / "run-tests-local.py")
GATE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(GATE)


class ShardCountTests(unittest.TestCase):
    def test_cpu_derivation_floor_reserve_and_cap(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            for cpus, expected in ((None, 8), (1, 8), (2, 8), (8, 8), (10, 8),
                                   (11, 9), (12, 10), (13, 11), (14, 12), (64, 12)):
                with self.subTest(cpus=cpus), mock.patch.object(GATE.os, "cpu_count", return_value=cpus):
                    self.assertEqual(GATE.select_shard_count(), expected)

    def test_valid_overrides_ignore_cpu_count(self):
        for value in ("1", "4", "8", "12", "16", "08"):
            with self.subTest(value=value), mock.patch.dict(os.environ, {"TRELLIS_TEST_SHARDS": value}), \
                    mock.patch.object(GATE.os, "cpu_count", side_effect=AssertionError("override must win")):
                self.assertEqual(GATE.select_shard_count(), int(value))

    def test_invalid_overrides_reject_before_admission_or_receipts(self):
        for value in ("", "0", "17", "-1", "+8", " 8", "8 ", "8.0", "True", "eight", "８", "9" * 5000):
            with self.subTest(value=value), mock.patch.dict(os.environ, {"TRELLIS_TEST_SHARDS": value}), \
                    mock.patch.object(GATE, "RunState") as state, \
                    mock.patch.object(GATE, "safe_capture") as capture, \
                    mock.patch.object(GATE, "emit") as emit, \
                    contextlib.redirect_stderr(io.StringIO()) as stderr:
                self.assertEqual(GATE.main([]), 64)
                self.assertIn("TRELLIS_TEST_SHARDS must be an integer from 1 to 16", stderr.getvalue())
                state.assert_not_called()
                capture.assert_not_called()
                emit.assert_not_called()

    def test_valid_main_selects_override_before_status(self):
        with tempfile.TemporaryDirectory() as directory, \
                mock.patch.dict(os.environ, {"TRELLIS_TEST_SHARDS": "16", "TRELLIS_GATE_STATE_DIR": directory}), \
                mock.patch.object(GATE, "SHARD_COUNT", 8), \
                contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(GATE.main(["--runs-status"]), 0)
            self.assertEqual(GATE.SHARD_COUNT, 16)


class LoadGuardTests(unittest.TestCase):
    def _env(self, directory, load=None, **extra):
        env = {"TRELLIS_HOME": directory, "TRELLIS_HEAVY_GATE_OVERFLOW_LOAD_PER_CPU": "6"}
        if load is not None:
            path = Path(directory) / "loadavg"
            path.write_text("{} 0.00 0.00\n".format(load))
            env["TRELLIS_LOAD_GUARD_TEST_LOADAVG"] = str(path)
        env.update(extra)
        return mock.patch.dict(os.environ, env, clear=True)

    def test_fake_load_caps_concurrency_and_never_below_one(self):
        with tempfile.TemporaryDirectory() as directory, self._env(directory, load=38.0), \
                mock.patch.object(GATE.os, "getloadavg", side_effect=AssertionError("fake load must win")):
            # Guard 40 (default) on 14 CPUs: heavy threshold is 6*14=84, so 40 binds.
            self.assertEqual(GATE.load_guard(cpus=14), 40.0)
            self.assertEqual(GATE.load_capped_concurrency(12), 2)
        for load, expected in ((39.5, 1), (40.0, 1), (999.0, 1), (0.0, 12), (37.9, 2)):
            with self.subTest(load=load), tempfile.TemporaryDirectory() as directory, self._env(directory, load=load):
                self.assertEqual(GATE.load_capped_concurrency(12), expected)

    def test_guard_never_exceeds_heavy_load_per_cpu_threshold(self):
        with tempfile.TemporaryDirectory() as directory, self._env(directory, load=6.0, TRELLIS_LOAD_GUARD="100"):
            self.assertEqual(GATE.load_guard(cpus=14), 84.0)
        with tempfile.TemporaryDirectory() as directory, self._env(
                directory, load=6.0, TRELLIS_HEAVY_GATE_OVERFLOW_LOAD_PER_CPU="1"):
            self.assertEqual(GATE.load_guard(cpus=14), 14.0)
            self.assertEqual(GATE.load_capped_concurrency(12), 8)

    def test_guard_reads_heavy_config_key_and_rejects_bad_guard_env(self):
        with tempfile.TemporaryDirectory() as directory:
            Path(directory, "config.json").write_text('{"process_gate_overflow_load_per_cpu": 2}')
            with mock.patch.dict(os.environ, {"TRELLIS_HOME": directory}, clear=True):
                self.assertEqual(GATE.load_guard(cpus=10), 20.0)
        with tempfile.TemporaryDirectory() as directory, self._env(directory, load=1.0, TRELLIS_LOAD_GUARD="lots"):
            with self.assertRaises(ValueError):
                GATE.load_guard(cpus=14)
        with tempfile.TemporaryDirectory() as directory, self._env(directory, load=1.0, TRELLIS_LOAD_GUARD="0"):
            with self.assertRaises(ValueError):
                GATE.load_guard(cpus=14)

    def test_non_object_config_fails_safe(self):
        # heavy-supervisor.pl refuses the overflow for any non-HASH
        # config; here that means load_guard 0.0 and one shard, not 6.0.
        for text in ("[]", "null", '"bad"', "123"):
            with self.subTest(config=text), tempfile.TemporaryDirectory() as directory:
                Path(directory, "config.json").write_text(text)
                with mock.patch.dict(os.environ, {"TRELLIS_HOME": directory}, clear=True):
                    self.assertEqual(GATE.load_guard(cpus=14), 0.0)
                    self.assertEqual(GATE.load_capped_concurrency(12, load=1.0), 1)
        # An object without the key keeps the 6.0 default.
        with tempfile.TemporaryDirectory() as directory:
            Path(directory, "config.json").write_text("{}")
            with mock.patch.dict(os.environ, {"TRELLIS_HOME": directory}, clear=True):
                self.assertEqual(GATE.load_guard(cpus=14), 40.0)

    def test_negative_load_fails_safe(self):
        # A negative load must never expand guard-load into headroom.
        with tempfile.TemporaryDirectory() as directory, self._env(directory, load=-10.0):
            self.assertEqual(GATE.load_capped_concurrency(12), 1)
        # The review repro: invalid heavy tuning (guard 0.0) plus a
        # negative fake load used to admit 10 shards.
        with tempfile.TemporaryDirectory() as directory, self._env(
                directory, load=-10.0, TRELLIS_HEAVY_GATE_OVERFLOW_LOAD_PER_CPU="6.0000"):
            self.assertEqual(GATE.load_guard(cpus=14), 0.0)
            self.assertEqual(GATE.load_capped_concurrency(12), 1)
        self.assertEqual(GATE.load_capped_concurrency(12, load=-10.0, guard=40.0), 1)
        self.assertEqual(GATE.load_capped_concurrency(12, load=math.inf, guard=40.0), 1)
        self.assertEqual(GATE.load_capped_concurrency(12, load=1.0, guard=math.inf), 1)

    def test_symlinked_config_fails_safe_before_env(self):
        # heavy-supervisor.pl opens config.json with O_NOFOLLOW and
        # validates it before the env var, so any symlinked config --
        # dangling or pointing at a valid object -- caps to one shard
        # even when TRELLIS_HEAVY_GATE_OVERFLOW_LOAD_PER_CPU is valid.
        for target in ("real-config.json", "missing-target.json"):
            for env in ({}, {"TRELLIS_HEAVY_GATE_OVERFLOW_LOAD_PER_CPU": "6"}):
                with self.subTest(target=target, env=env), tempfile.TemporaryDirectory() as directory:
                    Path(directory, "real-config.json").write_text(
                        '{"process_gate_overflow_load_per_cpu": 2}')
                    os.symlink(target, Path(directory, "config.json"))
                    with mock.patch.dict(os.environ, {"TRELLIS_HOME": directory, **env}, clear=True):
                        self.assertEqual(GATE.load_guard(cpus=14), 0.0)
                        self.assertEqual(GATE.load_capped_concurrency(12, load=1.0), 1)
        # Ordering also covers non-object configs when env is set.
        with tempfile.TemporaryDirectory() as directory:
            Path(directory, "config.json").write_text("[]")
            with mock.patch.dict(os.environ, {
                    "TRELLIS_HOME": directory,
                    "TRELLIS_HEAVY_GATE_OVERFLOW_LOAD_PER_CPU": "6"}, clear=True):
                self.assertEqual(GATE.load_guard(cpus=14), 0.0)
        # A valid object config does not block env precedence, and a
        # missing config still falls through to env/default.
        with tempfile.TemporaryDirectory() as directory:
            Path(directory, "config.json").write_text('{"process_gate_overflow_load_per_cpu": 2}')
            with mock.patch.dict(os.environ, {
                    "TRELLIS_HOME": directory,
                    "TRELLIS_HEAVY_GATE_OVERFLOW_LOAD_PER_CPU": "1"}, clear=True):
                self.assertEqual(GATE.load_guard(cpus=14), 14.0)
        with tempfile.TemporaryDirectory() as directory:
            with mock.patch.dict(os.environ, {
                    "TRELLIS_HOME": directory,
                    "TRELLIS_HEAVY_GATE_OVERFLOW_LOAD_PER_CPU": "6"}, clear=True):
                self.assertEqual(GATE.load_guard(cpus=14), 40.0)

    def test_invalid_heavy_tuning_caps_to_one(self):
        with tempfile.TemporaryDirectory() as directory, self._env(
                directory, load=1.0, TRELLIS_HEAVY_GATE_OVERFLOW_LOAD_PER_CPU="6.0000"):
            self.assertEqual(GATE.load_guard(cpus=14), 0.0)
            self.assertEqual(GATE.load_capped_concurrency(12), 1)


class QueueOrderTests(unittest.TestCase):
    def test_queue_order_leads_with_cargo_then_weight_then_registration(self):
        stages = [("bats a", 5.0), ("cargo x", 1.0), ("bats b", 9.0), ("cargo y", 2.0), ("bats c", 5.0)]
        self.assertEqual(GATE._queue_order(stages), [4, 2, 3, 1, 5])


class ProgressTests(unittest.TestCase):
    """The live view reads receipts, never decides anything, and survives bad input."""

    def test_failure_is_reported_once_from_complete_rows_with_its_own_output(self):
        with tempfile.TemporaryDirectory() as directory, contextlib.redirect_stdout(io.StringIO()) as stdout:
            root = Path(directory).resolve()
            root.chmod(0o700)
            state = types.SimpleNamespace(root=root, entry={"branch": "b"})
            entry = {"shard": 2, "receipt": root / "w.tsv", "output": root / "w.out"}
            entry["output"].write_text("\n=== one ===\nfine\n>>> one: ok\n\n=== two ===\nwhy\n>>> two: FAILED (exit 7)\n\n=== three ===\nlater\n")
            view = GATE.Progress(state, {"token": "a" * 32, "head": "c" * 40}, 3, 1)
            entry["receipt"].write_text(GATE.RECEIPT_HEADER + "\n1\tone\t4\t0\n2\ttwo\t5")
            view.poll([entry], force=True)
            self.assertEqual((view.record["done"], view.record["failed"]), (1, []))
            with entry["receipt"].open("a") as stream:
                stream.write("\t7\nnot a row\n")
            view.poll([entry], force=True)
            view.poll([entry], force=True)
            saved = json.loads((root / "battery-status.json").read_text())
            self.assertEqual((saved["done"], saved["state"], len(saved["failed"])), (2, "running", 1))
            self.assertEqual(saved["failed"][0]["stage"], "two")
            self.assertEqual(Path(saved["failed"][0]["output"]).read_text(), "\n=== two ===\nwhy")
            self.assertEqual(stdout.getvalue().count("FAILED so far: two (exit 7, 5s, shard 2)"), 1)

    def test_unreadable_receipt_or_status_never_raises(self):
        with tempfile.TemporaryDirectory() as directory, contextlib.redirect_stderr(io.StringIO()) as stderr:
            state = types.SimpleNamespace(root=Path(directory) / "missing", entry={})
            view = GATE.Progress(state, {"token": "a" * 32, "head": "c" * 40}, 1, 1)
            view.poll([{"shard": 1, "receipt": Path(directory) / "none", "output": Path(directory) / "none"}], force=True)
            view.save()
            self.assertIn("progress unavailable for shard 1", stderr.getvalue())
            self.assertIn("could not write", stderr.getvalue())

    def test_failure_is_still_reported_when_its_output_cannot_be_copied(self):
        with tempfile.TemporaryDirectory() as directory, contextlib.redirect_stdout(io.StringIO()) as stdout:
            root = Path(directory).resolve()
            (root / "failed-shards").write_text("in the way")
            entry = {"shard": 1, "receipt": root / "w.tsv", "output": root / "w.out"}
            entry["output"].write_text("")
            entry["receipt"].write_text(GATE.RECEIPT_HEADER + "\n1\tone\t4\t7\n2\ttwo\t5\t9\n")
            view = GATE.Progress(types.SimpleNamespace(root=root, entry={}), {"token": "a" * 32, "head": "c" * 40}, 2, 1)
            view.poll([entry], force=True)
            self.assertEqual([item["stage"] for item in view.record["failed"]], ["one", "two"])
            self.assertEqual((view.record["done"], stdout.getvalue().count("unavailable: ")), (2, 2))


class HistoricalRecordTests(unittest.TestCase):
    def test_output_path_validation_does_not_use_todays_shard_count(self):
        # Legacy records carry no shard_count. A 16-shard run must remain
        # inspectable/reapable on a later 1-shard host, with no schema migration.
        with tempfile.TemporaryDirectory(prefix="tg-shards-", dir="/tmp") as directory, \
                mock.patch.object(GATE, "SHARD_COUNT", 1):
            root = Path(directory).resolve()
            token = "a" * 32
            path = root / (token + ".json")
            data = {"token": token, "run_root": str(root), "sentinel": str(root / "sentinel"),
                    "boot_session": "fixture", "sentinel_id": {"dev": 0, "ino": 0},
                    "uid": os.getuid(), "owner": {"pid": os.getpid(), "start_us": 1},
                    "groups": [], "head": "b" * 40}
            for output in ("planner.out", "shard-1.out", "shard-8.out", "shard-12.out", "shard-16.out"):
                with self.subTest(output=output):
                    data["output_ids"] = [{"path": str(root / output), "dev": 0, "ino": 0}]
                    path.write_text(json.dumps(data))
                    path.chmod(0o600)
                    self.assertEqual(GATE._read_record(path), data)
            for output in ("shard-0.out", "shard-17.out", "other.out", "../shard-1.out"):
                with self.subTest(rejected=output):
                    data["output_ids"] = [{"path": str(root / output), "dev": 0, "ino": 0}]
                    path.write_text(json.dumps(data))
                    with self.assertRaises(GATE.ContainmentError):
                        GATE._read_record(path)


if __name__ == "__main__":
    unittest.main()
