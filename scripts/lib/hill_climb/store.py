"""Repository discovery and durable campaign and machine state."""
from __future__ import annotations

import contextlib
import fcntl
import os
from pathlib import Path
import subprocess
import tempfile

from . import schema as s


def git(*args, optional=False, cwd=None):
    proc = subprocess.run(["git", *args], cwd=cwd, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE)
    if proc.returncode:
        if optional:
            return None
        raise s.Failure("git failed: " + proc.stderr.decode(errors="replace").strip())
    return os.fsdecode(proc.stdout).rstrip("\n")


def home():
    return Path(os.getenv("TRELLIS_HOME") or Path.home() / ".trellis")


def read(path):
    if path.is_symlink():
        raise ValueError("refusing symlink " + str(path))
    return s.loads(path.read_text(encoding="utf-8"))


def atomic(path, data, *, raw=False):
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as tmp:
        try:
            tmp.write((data if raw else s.canonical(data) + "\n").encode())
            tmp.flush()
            os.fsync(tmp.fileno())
            os.replace(tmp.name, path)
        finally:
            Path(tmp.name).unlink(missing_ok=True)


@contextlib.contextmanager
def lock(path):
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    except OSError as exc:
        raise s.Failure(str(exc), 3) from exc
    with os.fdopen(fd, "r+") as handle:
        try:
            fcntl.flock(handle, fcntl.LOCK_EX)
        except OSError as exc:
            raise s.Failure(str(exc), 3) from exc
        yield handle


def append(path, row):
    with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW, 0o600), "ab") as log:
        log.write((s.canonical(row) + "\n").encode())
        log.flush()
        os.fsync(log.fileno())


def events(path):
    s.require(not path.is_symlink(), "symlink log")
    with path.open(encoding="utf-8") as stream:
        for line in stream:
            s.require(line.endswith("\n"), "incomplete log line")
            yield s.loads(line)


class Store:
    def __init__(self, directory=None):
        root = git("rev-parse", "--show-toplevel", optional=True)
        self.repo = Path(root).resolve() if root else None
        path = Path(directory) if directory else (self.repo or Path.cwd()) / "docs/hill-climb"
        self.path = path.resolve()
        if any(p.casefold() == ".trellis" for p in (*path.absolute().parts, *self.path.parts)):
            raise ValueError("store inside .trellis is forbidden")
        self.campaigns = self.child("campaigns")
        if self.repo:
            self.local = Path(git("rev-parse", "--git-common-dir")).resolve() / "trellis-hill-climb"
        else:
            self.local = self.child(".hill-climb-local")
        self.registry = self.local / "holdouts.json"

    def child(self, *parts):
        path = self.path
        for part in parts:
            path /= part
            if path.is_symlink():
                raise ValueError("campaign path contains symlink")
        return path

    def campaign(self, name):
        s.require(s.slug(name), "invalid campaign", 2)
        return self.child("campaigns", name)

    def plans(self):
        if not self.campaigns.exists():
            return
        for entry in sorted(self.campaigns.iterdir()):
            path = self.campaign(entry.name)
            plan = read(path / "plan.json")
            s.plan(plan)
            s.require(plan["campaign_id"] == entry.name, "campaign ID mismatch")
            yield plan

    def holds(self):
        registry = read(self.registry) if self.registry.exists() else {}
        s.require(isinstance(registry, dict), "invalid registry")
        return registry

    def recorded_holdouts(self, exclude=()):
        # A fresh clone has only the campaign logs. Invalidated results still burn the digest.
        for path in self.campaigns.glob("*/*/events.jsonl"):
            if path in exclude:
                continue
            log = self.child(*path.relative_to(self.path).parts)
            for row in events(log):
                s.event(row)
                if row["type"] in ("holdout_reserved", "holdout_result"):
                    yield row["holdout_sha256"]

    def reserve(self, campaign, climb, digest, assurance, record):
        s.require(s.sha(digest), "invalid digest", 2)
        with lock(self.local / "holdouts.lock"):
            registry = self.holds()
            s.require(digest not in registry and digest not in self.recorded_holdouts(),
                      "holdout already reserved", 4)
            head = git("rev-parse", "--verify", "HEAD") if self.repo else "0" * 40
            event, path = record("holdout_reserved", dict(
                holdout_sha256=digest, assurance=assurance, reserved_at_head_sha=head))
            registry[digest] = dict(campaign_id=campaign, climb_id=climb, reserved_at=event["ts"],
                                    head_sha=head, assurance=assurance)
            # Burn the digest first. Even a crash before logging must never enable reuse.
            atomic(self.registry, registry)
            append(path, event)
            return event["event_id"]
