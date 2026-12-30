#!/usr/bin/env bats

@test "postjob scans allow 60 seconds but share the remaining fixture deadline" {
  python3 -I -B - "$BATS_TEST_DIRNAME/helpers/wait-fixture-postjobs.py" "$BATS_TEST_TMPDIR" <<'PY'
import os, runpy, sys
from unittest.mock import patch

main = runpy.run_path(sys.argv[1])["main"]
sys.argv = [sys.argv[1], os.path.realpath(sys.argv[2]), "90"]
with patch("subprocess.run") as scan, patch("time.sleep"), \
        patch("time.monotonic", side_effect=[0, 0, 83, 83]):
    scan.return_value.stdout = f"{os.getpid()} S Tue Jan 1 00:00:00 2030 python"
    assert main() == 0
    limits = [call.kwargs["timeout"] for call in scan.call_args_list]
    assert limits == [60, 7], limits
PY
}

@test "run cleanup removes protected fixtures and leaves symlink targets alone" {
  python3 -I -B - "$BATS_TEST_DIRNAME/../run-tests-local.py" "$BATS_TEST_TMPDIR" <<'PY'
import os, runpy, stat, sys
from pathlib import Path

cleanup = runpy.run_path(sys.argv[1])["_delete_empty_record"]
base = Path(sys.argv[2]).resolve()
root, record, outside = base / "run", base / "record", base / "outside"
root.mkdir(mode=0o700)
record.touch()
folder = root / "logs"
folder.mkdir()
log = folder / "session.jsonl"
log.touch()
outside.touch()
(root / "link").symlink_to(outside)
try:
    if hasattr(os, "chflags"):
        os.chflags(outside, stat.UF_IMMUTABLE)
        os.chflags(log, stat.UF_APPEND)
        os.chflags(folder, stat.UF_IMMUTABLE)
    cleanup(record, {"run_root": str(root)})
    assert not root.exists() and not record.exists()
    assert outside.exists()
    if hasattr(os, "chflags"):
        assert outside.stat().st_flags & stat.UF_IMMUTABLE
finally:
    if hasattr(os, "chflags"):
        for path in (folder, log, outside):
            if path.exists():
                os.chflags(path, 0, follow_symlinks=False)
PY
}

@test "stale cleanup refuses a different device before chmod or recursive removal" {
  # Exercise only a temporary copy of the cleanup function. No runner imports,
  # mount operations or real recursive deletion.
  python3 -I -B - "$BATS_TEST_DIRNAME/../run-tests-local.py" "$BATS_TEST_TMPDIR" <<'PY'
import ast, os, shutil, stat, sys
from pathlib import Path
from types import SimpleNamespace
from typing import Any, Dict
from unittest.mock import patch

class ContainmentError(Exception):
    pass

root = Path(sys.argv[2]).resolve() / "run"
root.mkdir(mode=0o700)
mount = root / "image"
mount.mkdir()
def _private_directory(path):
    assert path == root

tree = ast.parse(Path(sys.argv[1]).read_text())
cleanup = next(n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name == "_remove_run_root")
exec(compile(ast.Module(body=[cleanup], type_ignores=[]), "<cleanup unit>", "exec"))
real_lstat = os.lstat
def fake_stat(path, *args, **kwargs):
    info = real_lstat(path, *args, **kwargs)
    if Path(path) == mount:
        return SimpleNamespace(st_dev=info.st_dev + 1, st_uid=info.st_uid, st_mode=info.st_mode, st_flags=0)
    return info

for kind in ("directory", "regular file"):
    if kind == "regular file":
        # Linux lacks chflags. Simulate that branch on Darwin too.
        if hasattr(os, "chflags"):
            del os.chflags
        mount.rmdir()
        mount.touch()
    with patch.object(os, "lstat", fake_stat), patch.object(os, "chmod") as chmod, \
            patch.object(shutil, "rmtree") as remove:
        try:
            _remove_run_root({"run_root": str(root)})
        except ContainmentError as exc:
            assert str(mount) in str(exc)
        else:
            raise AssertionError("cleanup accepted a mounted " + kind)
        chmod.assert_not_called()
        remove.assert_not_called()
PY
}
