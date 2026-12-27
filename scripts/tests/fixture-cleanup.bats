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
