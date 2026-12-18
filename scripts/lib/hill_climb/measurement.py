"""Host-local benchmark serialization, process supervision and space leases."""
from __future__ import annotations

import base64
import hashlib
import math
import os
from pathlib import Path
import re
import signal
import socket
import statistics
import subprocess
import sys
import time

from . import schema as s
from .store import atomic, home, lock, read

GIB = 1 << 30
CALLER_ENV = "TRELLIS_HILL_CLIMB_CALLER_ENV"


def thermal_state():
    """Report only an observed CPU limit. Never copy host diagnostics to the log."""
    if sys.platform == "darwin":
        try:
            output = subprocess.check_output(["/usr/bin/pmset", "-g", "therm"],
                                             stderr=subprocess.DEVNULL, timeout=1)
        except (OSError, subprocess.SubprocessError):
            return "unknown"
        limit = re.search(rb"CPU_Speed_Limit\s*=\s*(\d+)", output)
        if limit:
            return "limited" if int(limit[1]) < 100 else "unlimited"
    return "unknown"


def snapshot():
    fs = os.statvfs(".")
    try:
        load = os.getloadavg()[0]
    except OSError:
        load = None
    return dict(host_hash=hashlib.sha256(socket.gethostname().encode()).hexdigest()[:16],
                load_avg_1m=load, free_disk_gib=fs.f_bavail * fs.f_frsize / GIB,
                thermal_state=thermal_state())


def stats(times):
    # Use sample dispersion and a two-sided normal approximation to the
    # detectable change between two equally sized, independent batches.
    n = len(times)
    sd = statistics.stdev(times) if n > 1 else 0
    floor = max(time.get_clock_info("perf_counter").resolution, sd)
    return dict(repetitions=times, median=statistics.median(times), mean=statistics.mean(times),
                stdev=sd, noise_floor=floor, mde=max(floor, 1.96 * sd * math.sqrt(2 / n)),
                mde_eligible=n > 1)


def environment():
    blob = os.environ.get(CALLER_ENV)
    if blob is None:
        return dict(os.environ)
    s.require(blob.startswith("v1:"), "unknown caller environment", 5)
    try:
        raw = base64.b64decode("".join(blob[3:].split()), validate=True)
        if not raw.endswith(b"\0"):
            raise ValueError()
        env = {}
        for pair in raw[:-1].split(b"\0"):
            key, value = pair.split(b"=", 1)
            if not key:
                raise ValueError()
            env[os.fsdecode(key)] = os.fsdecode(value)
        env.pop(CALLER_ENV, None)
        return env
    except ValueError as exc:
        raise s.Failure("invalid caller environment", 5) from exc


def send_group(child, sig):
    try:
        os.killpg(child.pid, sig)
        return True
    except ProcessLookupError:
        return False


def drain(child, sig):
    send_group(child, sig)
    deadline = time.monotonic() + 0.5
    while time.monotonic() < deadline:
        child.poll()
        if not send_group(child, 0):
            break
        time.sleep(0.01)
    else:
        send_group(child, signal.SIGKILL)
    child.wait()


def measure(args):
    env = environment()
    path = (home() / "state/hill-climb/measure.lock" if os.getenv("TRELLIS_HOME") or os.getenv("HOME")
            else Path(f"/tmp/trellis-hill-climb-{os.getuid()}.lock"))
    interrupted = None
    waiting = True

    def cancel(sig, frame):
        nonlocal interrupted
        interrupted = interrupted or sig
        if waiting:
            raise s.Failure("measurement interrupted", 128 + sig)

    handlers = {sig: signal.signal(sig, cancel) for sig in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM)}
    try:
        with lock(path) as handle:
            waiting = False
            snap = snapshot()
            handle.truncate(0)
            handle.write(s.canonical(dict(pid=os.getpid(), lane=args.lane, started_at=s.now(),
                                          host_hash=snap["host_hash"])))
            handle.flush()
            times = []
            for _ in range(args.repetitions):
                if interrupted:
                    return 128 + interrupted
                start = time.perf_counter()
                child = subprocess.Popen(args.command, env=env, start_new_session=True,
                                         stdout=sys.stderr if args.json else None)
                try:
                    # Keep the lock until descendants also leave the process group.
                    while child.poll() is None or send_group(child, 0):
                        elapsed = time.perf_counter() - start
                        if interrupted or (args.timeout and elapsed >= args.timeout):
                            drain(child, interrupted or signal.SIGTERM)
                            return 128 + interrupted if interrupted else 124
                        if child.returncode is None:
                            try:
                                wait = min(0.02, args.timeout - elapsed) if args.timeout else 0.02
                                child.wait(timeout=wait)
                            except subprocess.TimeoutExpired:
                                pass
                        else:
                            time.sleep(0.01)
                except BaseException:
                    drain(child, signal.SIGTERM)
                    raise
                if interrupted:
                    return 128 + interrupted
                if child.returncode:
                    return child.returncode if child.returncode > 0 else 128 - child.returncode
                times.append(time.perf_counter() - start)
            condition = "contaminated" if snap["thermal_state"] == "limited" else "unknown"
            result = dict(**stats(times), env_snapshot=snap, condition=condition)
            print(s.canonical(result) if args.json else "\n".join(f"{k}: {v}" for k, v in result.items()))
            return 0
    finally:
        for sig, handler in handlers.items():
            signal.signal(sig, handler)


def read_leases(path):
    try:
        leases = read(path)
        if not isinstance(leases, dict) or not all(s.slug(key) for key in leases):
            raise ValueError("expected leases keyed by lease ID")
        for entry in leases.values():
            s.fields(entry, bytes=s.positive, started_at=s.amount, ttl_sec=s.positive,
                     statvfs_override=s.boolean, optional=("statvfs_override",))
        return leases
    except (ValueError, OverflowError, RecursionError) as exc:
        raise s.Failure(f"invalid disk-leases.json: {exc}", 3) from exc


def disk(args):
    root = home() / "state/hill-climb"
    path = root / "disk-leases.json"
    with lock(root / "disk-leases.lock"):
        now = time.time()
        leases = read_leases(path) if path.exists() else {}
        leases = {k: v for k, v in leases.items() if v["ttl_sec"] > now - v["started_at"]}
        if args.release:
            leases.pop(args.lease_id, None)
        fs = os.statvfs(".")
        total, available = fs.f_blocks * fs.f_frsize, fs.f_bavail * fs.f_frsize
        override = None
        if ("TRELLIS_VERIFIED_PAYLOAD" not in os.environ
                and os.getenv("TRELLIS_HILL_CLIMB_ALLOW_TEST_OVERRIDES") == "1"):
            override = os.getenv("TRELLIS_HILL_CLIMB_STATVFS_OVERRIDE")
        if override is not None:
            total, available = map(int, override.split(":"))
            s.require(0 <= available <= total and total > 0, "invalid test volume", 2)
        floor = max(20 * GIB, (total + 19) // 20)
        free = available - sum(v["bytes"] for v in leases.values())
        if args.reserve_gib is not None:
            size = math.ceil(args.reserve_gib * GIB)
            if args.lease_id in leases or free - size < floor:
                atomic(path, leases)
                raise s.Failure("duplicate lease or insufficient disk headroom", 3)
            leases[args.lease_id] = dict(bytes=size, started_at=now, ttl_sec=args.ttl_sec)
            if override is not None:
                leases[args.lease_id]["statvfs_override"] = True
            free -= size
        atomic(path, leases)
        return dict(available_after=free, floor_bytes=floor, leases=leases)
