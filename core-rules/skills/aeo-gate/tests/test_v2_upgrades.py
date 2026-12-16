from __future__ import annotations

import json
import sys
import tempfile
import unittest
from pathlib import Path

LIB_DIR = Path(__file__).resolve().parents[1] / "scripts" / "lib"
if str(LIB_DIR) not in sys.path:
    sys.path.insert(0, str(LIB_DIR))

from aeo_gate.fleet import run_fleet  # noqa: E402
from aeo_gate.html import parse_document  # noqa: E402
from aeo_gate.mapping import parse_v2_roster  # noqa: E402
from aeo_gate.normalize import normalize, normalize_delivery_probes  # noqa: E402
from aeo_gate.probe import (  # noqa: E402
    AliasProbeResult,
    NegotiationProbeResult,
    ProbeObservation,
    SearchProbeResult,
)
from aeo_gate.readiness import check_readiness  # noqa: E402
from aeo_gate.telemetry import (  # noqa: E402
    PromptObservation,
    generate_decision_sheet,
    record_prompt_observation,
    upsert_metric,
)


def _obs(
    agent: str = "neutral",
    status: int = 200,
    headers: dict[str, str] | None = None,
) -> ProbeObservation:
    return ProbeObservation(
        agent=agent,
        user_agent=agent,
        requested_url="https://example.com/",
        final_url="https://example.com/",
        status=status,
        headers=headers or {"content-type": "text/html; charset=utf-8"},
        fetched_at="2026-12-16T00:00:00Z",
        body_bytes=400,
        truncated=False,
    )


class TestAeoGateV2Upgrades(unittest.TestCase):
    def test_detects_cloudflare_email_obfuscation(self) -> None:
        html = (
            "<html><body><main>"
            + "Substantive marketing copy " * 15
            + '<a href="/cdn-cgi/l/email-protection#1234">email</a>'
            + "</main></body></html>"
        )
        findings, _ = normalize(
            url="https://example.com/",
            document=parse_document(html),
            scanner_payload={"findings": []},
            probes=[_obs()],
            html_evidence="raw/probe-neutral.html",
            scanner_evidence="raw/geo-optimizer.stdout",
            raw_html=html,
        )
        rules = {f.rule for f in findings}
        self.assertIn("email-obfuscation", rules)

    def test_detects_enforced_csp_blocking_cloudflare_rum_beacon(self) -> None:
        html = (
            "<html><body><main>"
            + "Substantive marketing copy " * 15
            + '</main><script src="https://static.cloudflareinsights.com/beacon.min.js/v1"></script>'
            + "</body></html>"
        )
        strict_csp = {
            "content-type": "text/html",
            "content-security-policy": "default-src 'self'; object-src 'none'",
        }
        findings, _ = normalize(
            url="https://example.com/",
            document=parse_document(html),
            scanner_payload={"findings": []},
            probes=[_obs("neutral", 200, strict_csp)],
            html_evidence="raw/probe-neutral.html",
            scanner_evidence="raw/geo-optimizer.stdout",
            raw_html=html,
        )
        self.assertIn("csp-blocks-analytics-beacon", {f.rule for f in findings})

        # Allowed CSP should NOT trigger
        allowed_csp = {
            "content-type": "text/html",
            "content-security-policy": "default-src 'self'; script-src 'self' https://static.cloudflareinsights.com",
        }
        findings_ok, _ = normalize(
            url="https://example.com/",
            document=parse_document(html),
            scanner_payload={"findings": []},
            probes=[_obs("neutral", 200, allowed_csp)],
            html_evidence="raw/probe-neutral.html",
            scanner_evidence="raw/geo-optimizer.stdout",
            raw_html=html,
        )
        self.assertNotIn("csp-blocks-analytics-beacon", {f.rule for f in findings_ok})

    def test_detects_alias_200_markdown_q0_and_query_public_cache(self) -> None:
        findings = normalize_delivery_probes(
            url="https://example.com/",
            alias_probes=[
                AliasProbeResult(
                    requested_url="https://www.example.com/",
                    expected_prefix="https://example.com/",
                    status=200,
                    location="",
                )
            ],
            negotiation=NegotiationProbeResult(
                url="https://example.com/",
                md_status=200,
                md_content_type="text/markdown; charset=utf-8",
                md_vary="",
                q0_status=200,
                q0_content_type="text/markdown; charset=utf-8",
            ),
            search=SearchProbeResult(
                endpoint="https://example.com/.well-known/search",
                get_status=200,
                get_content_type="text/markdown",
                query_status=200,
                query_content_type="text/markdown",
                query_cache_control="public, max-age=120",
            ),
        )
        rules = {f.rule for f in findings}
        self.assertEqual(
            rules,
            {
                "alias-redirect",
                "markdown-vary-missing",
                "markdown-q0-violation",
                "query-public-cache",
            },
        )

    def test_v2_monorepo_roster_supports_multiple_sites_per_checkout(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            checkout = root / "example-project"
            checkout.mkdir()
            (checkout / "a.txt").write_text(
                "Distinctive studio alpha marker string!", encoding="utf-8"
            )
            (checkout / "b.txt").write_text(
                "Distinctive studio beta marker string!!", encoding="utf-8"
            )
            roster = root / "roster-v2.json"
            roster.write_text(
                json.dumps(
                    {
                        "version": 2,
                        "targets": [
                            {
                                "project": "example-project",
                                "checkout": str(checkout),
                                "sites": [
                                    {
                                        "site_id": "studio-alpha",
                                        "url": "https://alpha.example.com",
                                        "aliases": ["www.alpha.example.com"],
                                        "marker_file": "a.txt",
                                        "marker": "Distinctive studio alpha marker string!",
                                    },
                                    {
                                        "site_id": "studio-beta",
                                        "url": "https://beta.example.com",
                                        "aliases": ["www.beta.example.com"],
                                        "marker_file": "b.txt",
                                        "marker": "Distinctive studio beta marker string!!",
                                    },
                                ],
                            },
                            {
                                "project": "internal-app",
                                "checkout": str(checkout),
                                "skip_reason": "Internal app",
                            },
                        ],
                    }
                ),
                encoding="utf-8",
            )
            active, skipped = parse_v2_roster(roster)
            self.assertEqual(len(active), 2)
            self.assertEqual(
                [t.effective_site_id for t in active], ["studio-alpha", "studio-beta"]
            )
            self.assertEqual(skipped, {"internal-app": "Internal app"})

            html_dir = root / "html"
            scan_dir = root / "scan"
            html_dir.mkdir()
            scan_dir.mkdir()
            for sid, marker in [
                ("studio-alpha", "Distinctive studio alpha marker string!"),
                ("studio-beta", "Distinctive studio beta marker string!!"),
            ]:
                (html_dir / f"{sid}.html").write_text(
                    f'<html><head><script type=\'application/ld+json\'>{{"@type":"Organization","sameAs":["https://example.org/{sid}"]}}</script></head>'
                    f"<body><main>{marker} "
                    + ("Visible editorial text " * 20)
                    + "</main></body></html>",
                    encoding="utf-8",
                )
                (scan_dir / f"{sid}.json").write_text(
                    json.dumps({"findings": []}), encoding="utf-8"
                )

            out = root / "fleet-out"
            rollup = run_fleet(
                targets_path=roster,
                registry_path=None,
                blacklist_path=None,
                output_dir=out,
                timeout=10,
                html_fixture_dir=html_dir,
                scanner_fixture_dir=scan_dir,
                v2_roster=True,
            )
            self.assertEqual(rollup["status"], "PASS")
            self.assertEqual(rollup["counts"]["active"], 2)
            self.assertEqual(rollup["counts"]["pass"], 2)
            self.assertTrue((out / "studio-alpha" / "baseline.json").is_file())
            self.assertTrue((out / "studio-beta" / "baseline.json").is_file())

    def test_readiness_detects_planned_error_vs_ready(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            manifest = root / "manifest.json"
            manifest.write_text(
                json.dumps(
                    {
                        "status": "planned-error",
                        "aeo_compatibility": "unavailable",
                        "source": {"release_version": "1.6.0"},
                        "requirements": {"planned_errors": ["missing targets"]},
                    }
                ),
                encoding="utf-8",
            )
            bad = check_readiness(manifest, expected_release="1.7.3")
            self.assertFalse(bad.ready)
            self.assertGreaterEqual(len(bad.issues), 3)

            (root / "aeo-targets.md").write_text(
                "## Active targets\n"
                "| project | url | checkout | marker_file | marker |\n"
                "|---|---|---|---|---|\n"
                "| demo | https://example.com | /tmp/demo | index.html | 0123456789abcdef |\n",
                encoding="utf-8",
            )
            manifest.write_text(
                json.dumps(
                    {
                        "status": "ready",
                        "aeo_compatibility": "ready",
                        "source": {"release_version": "1.7.3"},
                        "requirements": {"planned_errors": []},
                    }
                ),
                encoding="utf-8",
            )
            good = check_readiness(manifest, expected_release="1.7.3")
            self.assertTrue(good.ready)
            self.assertEqual(good.active_target_count, 1)

    def test_telemetry_sqlite_and_decision_sheet(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            db = root / "telemetry.sqlite"
            upsert_metric(
                db,
                site_id="example-site",
                period_date="2026-12-15",
                source="gsc_overall",
                metric="clicks",
                value=120,
            )
            upsert_metric(
                db,
                site_id="example-site",
                period_date="2026-12-15",
                source="gsc_generative_ai",
                metric="clicks",
                value=18,
            )
            upsert_metric(
                db,
                site_id="example-site",
                period_date="2026-12-15",
                source="ga4",
                metric="total_users",
                value=None,
                status="missing",
            )
            record_prompt_observation(
                db,
                PromptObservation(
                    site_id="example-site",
                    observed_at="2026-12-15",
                    surface="perplexity",
                    prompt_id="p1",
                    segment="decision",
                    cited_target=True,
                    wrong_entity=False,
                    refusal_or_unavailable=False,
                    cited_urls="https://example.com/tools/",
                ),
            )
            report_md = root / "decision-sheet.md"
            summary = generate_decision_sheet(db, report_md)
            self.assertEqual(
                summary["sites"]["example-site"]["gsc_overall_clicks"], "120"
            )
            self.assertEqual(
                summary["sites"]["example-site"]["gsc_generative_ai_clicks"], "18"
            )
            self.assertEqual(summary["sites"]["example-site"]["ga4_users"], "missing")
            self.assertIn("1/1", report_md.read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
