from __future__ import annotations

import json
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any


@dataclass(frozen=True)
class ReadinessReport:
    manifest_path: str
    status: str
    aeo_compatibility: str
    release_version: str
    planned_error_count: int
    active_target_count: int
    skip_target_count: int
    ready: bool
    issues: tuple[str, ...]

    def as_dict(self) -> dict[str, Any]:
        payload = asdict(self)
        payload["issues"] = list(self.issues)
        return payload


def check_readiness(
    manifest_path: Path, *, expected_release: str = ""
) -> ReadinessReport:
    issues: list[str] = []
    if not manifest_path.is_file():
        return ReadinessReport(
            manifest_path=str(manifest_path),
            status="missing",
            aeo_compatibility="missing",
            release_version="",
            planned_error_count=0,
            active_target_count=0,
            skip_target_count=0,
            ready=False,
            issues=(f"manifest not found: {manifest_path}",),
        )
    try:
        data = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        return ReadinessReport(
            manifest_path=str(manifest_path),
            status="malformed",
            aeo_compatibility="malformed",
            release_version="",
            planned_error_count=0,
            active_target_count=0,
            skip_target_count=0,
            ready=False,
            issues=(f"manifest unreadable: {exc}",),
        )
    status = str(data.get("status") or "")
    compat = str(data.get("aeo_compatibility") or "")
    release_version = str((data.get("source") or {}).get("release_version") or "")
    planned_errors = (data.get("requirements") or {}).get("planned_errors") or []
    if not isinstance(planned_errors, list):
        planned_errors = [str(planned_errors)]

    if status != "ready":
        issues.append(f"manifest status is {status!r}, expected 'ready'")
    if compat != "ready":
        issues.append(f"aeo_compatibility is {compat!r}, expected 'ready'")
    if planned_errors:
        issues.append(f"{len(planned_errors)} planned error(s) present")
    if expected_release and release_version != expected_release:
        issues.append(
            f"release_version {release_version!r} does not match expected {expected_release!r}"
        )

    active_count = 0
    skip_count = 0
    targets_file = manifest_path.parent / "aeo-targets.md"
    if targets_file.is_file():
        from .mapping import parse_targets

        try:
            active, skipped = parse_targets(targets_file)
            active_count = len(active)
            skip_count = len(skipped)
        except ValueError as exc:
            issues.append(f"rendered aeo-targets.md invalid: {exc}")
    else:
        issues.append("rendered aeo-targets.md is missing")

    if active_count == 0:
        issues.append("zero active targets rendered")

    return ReadinessReport(
        manifest_path=str(manifest_path),
        status=status,
        aeo_compatibility=compat,
        release_version=release_version,
        planned_error_count=len(planned_errors),
        active_target_count=active_count,
        skip_target_count=skip_count,
        ready=not issues,
        issues=tuple(issues),
    )
