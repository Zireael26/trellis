from __future__ import annotations

import sqlite3
from dataclasses import dataclass
from datetime import UTC, datetime
from pathlib import Path
from typing import Any

from .capture import atomic_write

VALID_SOURCES = {
    "gsc_overall",
    "gsc_generative_ai",
    "bing_search",
    "bing_ai_performance",
    "ga4",
    "cf_rum",
    "go_clicks",
    "crm_leads",
    "esp_subscribers",
}

VALID_STATUSES = {"ok", "missing", "suppressed"}


@dataclass(frozen=True)
class PromptObservation:
    site_id: str
    observed_at: str
    surface: str
    prompt_id: str
    segment: str
    cited_target: bool
    wrong_entity: bool
    refusal_or_unavailable: bool
    cited_urls: str = ""
    notes: str = ""


def init_db(db_path: Path) -> None:
    db_path.parent.mkdir(parents=True, exist_ok=True)
    with sqlite3.connect(db_path) as conn:
        conn.executescript(
            """
            CREATE TABLE IF NOT EXISTS metrics (
                site_id TEXT NOT NULL,
                period_date TEXT NOT NULL,
                source TEXT NOT NULL,
                metric TEXT NOT NULL,
                value REAL,
                status TEXT NOT NULL DEFAULT 'ok',
                updated_at TEXT NOT NULL,
                PRIMARY KEY (site_id, period_date, source, metric)
            );

            CREATE TABLE IF NOT EXISTS prompt_observations (
                site_id TEXT NOT NULL,
                observed_at TEXT NOT NULL,
                surface TEXT NOT NULL,
                prompt_id TEXT NOT NULL,
                segment TEXT NOT NULL,
                cited_target INTEGER NOT NULL,
                wrong_entity INTEGER NOT NULL,
                refusal_or_unavailable INTEGER NOT NULL,
                cited_urls TEXT NOT NULL DEFAULT '',
                notes TEXT NOT NULL DEFAULT '',
                PRIMARY KEY (site_id, observed_at, surface, prompt_id)
            );
            """
        )


def upsert_metric(
    db_path: Path,
    *,
    site_id: str,
    period_date: str,
    source: str,
    metric: str,
    value: float | None,
    status: str = "ok",
) -> None:
    if source not in VALID_SOURCES:
        raise ValueError(f"unsupported telemetry source: {source!r}")
    if status not in VALID_STATUSES:
        raise ValueError(f"unsupported telemetry status: {status!r}")
    if status == "ok" and value is None:
        raise ValueError("status='ok' requires a numeric value")
    init_db(db_path)
    now = datetime.now(UTC).replace(microsecond=0).isoformat().replace("+00:00", "Z")
    with sqlite3.connect(db_path) as conn:
        conn.execute(
            """
            INSERT INTO metrics (site_id, period_date, source, metric, value, status, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(site_id, period_date, source, metric)
            DO UPDATE SET value=excluded.value, status=excluded.status, updated_at=excluded.updated_at
            """,
            (site_id, period_date, source, metric, value, status, now),
        )


def record_prompt_observation(db_path: Path, obs: PromptObservation) -> None:
    init_db(db_path)
    with sqlite3.connect(db_path) as conn:
        conn.execute(
            """
            INSERT INTO prompt_observations (
                site_id, observed_at, surface, prompt_id, segment,
                cited_target, wrong_entity, refusal_or_unavailable, cited_urls, notes
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(site_id, observed_at, surface, prompt_id)
            DO UPDATE SET
                segment=excluded.segment,
                cited_target=excluded.cited_target,
                wrong_entity=excluded.wrong_entity,
                refusal_or_unavailable=excluded.refusal_or_unavailable,
                cited_urls=excluded.cited_urls,
                notes=excluded.notes
            """,
            (
                obs.site_id,
                obs.observed_at,
                obs.surface,
                obs.prompt_id,
                obs.segment,
                1 if obs.cited_target else 0,
                1 if obs.wrong_entity else 0,
                1 if obs.refusal_or_unavailable else 0,
                obs.cited_urls,
                obs.notes,
            ),
        )


def generate_decision_sheet(db_path: Path, output_path: Path) -> dict[str, Any]:
    init_db(db_path)
    with sqlite3.connect(db_path) as conn:
        conn.row_factory = sqlite3.Row
        site_rows = conn.execute(
            "SELECT DISTINCT site_id FROM metrics UNION SELECT DISTINCT site_id FROM prompt_observations ORDER BY site_id"
        ).fetchall()
        sites = [str(row[0]) for row in site_rows]
        summary: dict[str, Any] = {"sites": {}, "generated_at": _now()}
        lines = [
            "# Weekly AEO & SEO Hill-Climb Decision Sheet",
            "",
            f"_Generated: {summary['generated_at']} · Separate SEO, AI Search, and Conversion Metrics (no composite score)_",
            "",
            "| Site | GSC Overall Clicks | GSC GenAI Clicks | Bing AI Citations | GA4 Users | CF RUM Visits | Verified Leads/Subs | Prompt Cited / Total | Wrong-Entity | Missing Sources |",
            "|---|---:|---:|---:|---:|---:|---:|---:|---:|---|",
        ]
        for site in sites:
            latest = conn.execute(
                """
                SELECT m.source, m.metric, m.value, m.status
                FROM metrics m
                INNER JOIN (
                    SELECT source, metric, MAX(period_date) AS max_date
                    FROM metrics
                    WHERE site_id = ?
                    GROUP BY source, metric
                ) latest_m
                ON m.source = latest_m.source AND m.metric = latest_m.metric AND m.period_date = latest_m.max_date
                WHERE m.site_id = ?
                """,
                (site, site),
            ).fetchall()
            metric_map: dict[tuple[str, str], tuple[float | None, str]] = {
                (str(r["source"]), str(r["metric"])): (r["value"], str(r["status"]))
                for r in latest
            }
            missing = sorted(
                {
                    f"{src}:{met}({st})"
                    for (src, met), (_, st) in metric_map.items()
                    if st != "ok"
                }
            )
            prompt_stats = conn.execute(
                """
                SELECT COUNT(*) AS total,
                       COALESCE(SUM(cited_target), 0) AS cited,
                       COALESCE(SUM(wrong_entity), 0) AS wrong
                FROM prompt_observations
                WHERE site_id = ?
                """,
                (site,),
            ).fetchone()
            p_total = int(prompt_stats["total"]) if prompt_stats else 0
            p_cited = int(prompt_stats["cited"]) if prompt_stats else 0
            p_wrong = int(prompt_stats["wrong"]) if prompt_stats else 0

            def fmt(src: str, met: str) -> str:
                entry = metric_map.get((src, met))
                if entry is None:
                    return "uncollected"
                val, st = entry
                if st != "ok" or val is None:
                    return st
                return str(int(val)) if float(val).is_integer() else f"{val:.1f}"

            leads_val = fmt("crm_leads", "qualified_delivered")
            if leads_val == "uncollected":
                leads_val = fmt("esp_subscribers", "confirmed_active_30d")

            summary["sites"][site] = {
                "gsc_overall_clicks": fmt("gsc_overall", "clicks"),
                "gsc_generative_ai_clicks": fmt("gsc_generative_ai", "clicks"),
                "bing_ai_citations": fmt("bing_ai_performance", "citations"),
                "ga4_users": fmt("ga4", "total_users"),
                "cf_rum_visits": fmt("cf_rum", "visits"),
                "verified_outcomes": leads_val,
                "prompt_cited": p_cited,
                "prompt_total": p_total,
                "prompt_wrong_entity": p_wrong,
                "missing_or_suppressed": missing,
            }
            lines.append(
                f"| `{site}` | {fmt('gsc_overall', 'clicks')} | {fmt('gsc_generative_ai', 'clicks')} "
                f"| {fmt('bing_ai_performance', 'citations')} | {fmt('ga4', 'total_users')} "
                f"| {fmt('cf_rum', 'visits')} | {leads_val} | {p_cited}/{p_total} | {p_wrong} "
                f"| {', '.join(missing) if missing else 'none'} |"
            )

    atomic_write(output_path, "\n".join(lines) + "\n")
    return summary


def _now() -> str:
    return datetime.now(UTC).replace(microsecond=0).isoformat().replace("+00:00", "Z")
