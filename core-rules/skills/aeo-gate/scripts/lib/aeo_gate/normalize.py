from __future__ import annotations

from typing import Any, Iterable

from .html import DocumentParser
from .jsonld import ABSENT, POPULATED, VACUOUS, classify_key, parse_jsonld_blocks
from .models import Disposition, EvidenceGrade, Finding, Impact
from .probe import (
    AliasProbeResult,
    NegotiationProbeResult,
    ProbeObservation,
    SearchProbeResult,
)


def _csp_blocks_cloudflare_beacon(csp_header: str) -> bool:
    if not csp_header:
        return False
    directives: dict[str, str] = {}
    for chunk in csp_header.split(";"):
        parts = chunk.strip().split(None, 1)
        if not parts:
            continue
        directives[parts[0].lower()] = parts[1] if len(parts) > 1 else ""
    script_policy = directives.get("script-src", directives.get("default-src", ""))
    if not script_policy:
        return False
    lowered = script_policy.lower()
    if "*" in lowered.split() or "https:" in lowered.split():
        return False
    return "static.cloudflareinsights.com" not in lowered


def normalize(
    *,
    url: str,
    document: DocumentParser,
    scanner_payload: dict[str, Any],
    probes: Iterable[ProbeObservation],
    html_evidence: str,
    scanner_evidence: str,
    raw_html: str = "",
) -> tuple[list[Finding], list[str]]:
    findings: list[Finding] = []
    errors: list[str] = []
    probe_list = list(probes)
    documents, jsonld_errors = parse_jsonld_blocks(document.jsonld_blocks)
    errors.extend(jsonld_errors)

    if len(document.visible_text) < 200:
        findings.append(
            Finding(
                detector="trellis-no-js",
                rule="substantive-content",
                subject="raw HTML visible content",
                state="insufficient",
                severity="high",
                evidence_grade=EvidenceGrade.STRONG,
                seo_impact=Impact.HURTS,
                aeo_impact=Impact.HURTS,
                disposition=Disposition.KEPT,
                rationale="AI retrieval crawlers do not execute page JavaScript; the raw response has insufficient visible text.",
                raw_evidence=html_evidence,
                url=url,
                suggested_action="Render substantive answer content in the initial HTML response.",
            )
        )

    if not documents:
        findings.append(
            Finding(
                detector="trellis-jsonld",
                rule="schema-presence",
                subject="JSON-LD graph",
                state=ABSENT,
                severity="medium",
                evidence_grade=EvidenceGrade.MODERATE,
                seo_impact=Impact.HURTS,
                aeo_impact=Impact.UNKNOWN,
                disposition=Disposition.KEPT,
                rationale="No valid JSON-LD document is present in the raw HTML.",
                raw_evidence=html_evidence,
                url=url,
                suggested_action="Add schema that truthfully describes the page and its publisher.",
            )
        )
    else:
        same_as_state, _ = classify_key(documents, "sameAs")
        if same_as_state != POPULATED:
            vacuous = same_as_state == VACUOUS
            findings.append(
                Finding(
                    detector="trellis-jsonld",
                    rule="entity-same-as",
                    subject="sameAs entity claims",
                    state=same_as_state,
                    severity="high" if vacuous else "medium",
                    evidence_grade=EvidenceGrade.MODERATE,
                    seo_impact=Impact.HURTS,
                    aeo_impact=Impact.UNKNOWN,
                    disposition=Disposition.KEPT,
                    rationale=(
                        "The JSON-LD graph makes an explicit but vacuous sameAs claim."
                        if vacuous
                        else "The full JSON-LD graph contains no sameAs claim."
                    ),
                    raw_evidence=html_evidence,
                    url=url,
                    suggested_action=(
                        "Populate or remove the vacuous sameAs claim."
                        if vacuous
                        else "Add verified entity URLs when the publisher has authoritative profiles."
                    ),
                )
            )

    for image in document.images:
        if image.decorative or image.alt_present:
            continue
        findings.append(
            Finding(
                detector="trellis-html",
                rule="image-alt-ambiguity",
                subject=image.src or "image without src",
                state="ambiguous",
                severity="info",
                evidence_grade=EvidenceGrade.MODERATE,
                seo_impact=Impact.UNKNOWN,
                aeo_impact=Impact.UNKNOWN,
                disposition=Disposition.AMBIGUOUS,
                rationale="The rendered markup does not prove whether this image is meaningful or decorative.",
                raw_evidence=html_evidence,
                url=url,
            )
        )

    if raw_html and (
        "/cdn-cgi/l/email-protection" in raw_html or "__cf_email__" in raw_html
    ):
        findings.append(
            Finding(
                detector="trellis-html",
                rule="email-obfuscation",
                subject="public contact email obfuscation",
                state="obfuscated",
                severity="medium",
                evidence_grade=EvidenceGrade.MODERATE,
                seo_impact=Impact.NEUTRAL,
                aeo_impact=Impact.HURTS,
                disposition=Disposition.KEPT,
                rationale=(
                    "Cloudflare email obfuscation replaces public mailto links with JS-only "
                    "/cdn-cgi/l/email-protection endpoints that no-JS AI agents cannot read."
                ),
                raw_evidence=html_evidence,
                url=url,
                suggested_action=(
                    "Disable Cloudflare email obfuscation on reviewed public role-address "
                    "pages while retaining form spam controls."
                ),
            )
        )

    primary_headers: dict[str, str] = {}
    for item in probe_list:
        if item.agent in {"neutral", "gptbot"} and item.headers:
            primary_headers = item.headers
            if item.agent == "neutral":
                break
    enforced_csp = primary_headers.get("content-security-policy", "")
    if (
        raw_html
        and "static.cloudflareinsights.com/beacon.min.js" in raw_html
        and _csp_blocks_cloudflare_beacon(enforced_csp)
    ):
        findings.append(
            Finding(
                detector="trellis-delivery",
                rule="csp-blocks-analytics-beacon",
                subject="enforced CSP vs Cloudflare RUM beacon",
                state="blocked",
                severity="high",
                evidence_grade=EvidenceGrade.STRONG,
                seo_impact=Impact.NEUTRAL,
                aeo_impact=Impact.NEUTRAL,
                disposition=Disposition.KEPT,
                rationale=(
                    "The page loads static.cloudflareinsights.com/beacon.min.js, but the "
                    "enforced Content-Security-Policy header omits static.cloudflareinsights.com "
                    "from script-src/default-src, blinding browser RUM collection."
                ),
                raw_evidence=html_evidence,
                url=url,
                suggested_action=(
                    "Allowlist https://static.cloudflareinsights.com narrowly in script-src "
                    "(and connect-src 'self' for /cdn-cgi/rum) or disable beacon injection."
                ),
            )
        )

    for probe in probe_list:
        if 200 <= probe.status < 400:
            continue
        findings.append(
            Finding(
                detector="trellis-crawler",
                rule="crawler-access",
                subject=probe.agent,
                state=f"http-{probe.status}" if probe.status else "unreachable",
                severity="high",
                evidence_grade=EvidenceGrade.STRONG,
                seo_impact=Impact.UNKNOWN,
                aeo_impact=Impact.HURTS,
                disposition=Disposition.KEPT,
                rationale=(
                    f"{probe.agent} could not retrieve the page. Cloudflare cannot reliably allow search crawlers while blocking training crawlers as separate policy classes."
                ),
                raw_evidence=f"raw/probe-{probe.agent}.json",
                url=url,
                suggested_action="Review the observed crawler response and the site's bot policy without assuming a search/training split.",
            )
        )

    findings.extend(_scanner_findings(scanner_payload, url, scanner_evidence))
    return findings, errors


def normalize_delivery_probes(
    *,
    url: str,
    alias_probes: Iterable[AliasProbeResult] = (),
    negotiation: NegotiationProbeResult | None = None,
    search: SearchProbeResult | None = None,
    raw_evidence: str = "raw/delivery-probes.json",
) -> list[Finding]:
    findings: list[Finding] = []
    for item in alias_probes:
        if item.ok:
            continue
        findings.append(
            Finding(
                detector="trellis-delivery",
                rule="alias-redirect",
                subject=item.requested_url,
                state=f"http-{item.status}" if item.status else "error",
                severity="high",
                evidence_grade=EvidenceGrade.STRONG,
                seo_impact=Impact.HURTS,
                aeo_impact=Impact.HURTS,
                disposition=Disposition.KEPT,
                rationale=(
                    f"Expected permanent 301/308 redirect to {item.expected_prefix}, "
                    f"observed status={item.status} location={item.location or '(none)'}."
                ),
                raw_evidence=raw_evidence,
                url=item.requested_url,
                suggested_action=(
                    f"Configure a single-hop 308 edge redirect from {item.requested_url} "
                    f"to {item.expected_prefix} preserving path and query string."
                ),
            )
        )
    if negotiation is not None and not negotiation.error:
        if (
            negotiation.md_status == 200
            and "text/markdown" in negotiation.md_content_type.lower()
            and "accept" not in negotiation.md_vary.lower()
        ):
            findings.append(
                Finding(
                    detector="trellis-agent-readiness",
                    rule="markdown-vary-missing",
                    subject="Accept: text/markdown Vary header",
                    state="missing-vary-accept",
                    severity="high",
                    evidence_grade=EvidenceGrade.STRONG,
                    seo_impact=Impact.HURTS,
                    aeo_impact=Impact.HURTS,
                    disposition=Disposition.KEPT,
                    rationale=(
                        "Markdown representation returned without Vary: Accept, risking "
                        "cross-representation cache contamination between browsers and agents."
                    ),
                    raw_evidence=raw_evidence,
                    url=url,
                    suggested_action="Emit Vary: Accept on both HTML and Markdown responses.",
                )
            )
        if "text/markdown" in negotiation.q0_content_type.lower():
            findings.append(
                Finding(
                    detector="trellis-agent-readiness",
                    rule="markdown-q0-violation",
                    subject="Accept: text/html, text/markdown;q=0",
                    state="served-markdown-on-q0",
                    severity="high",
                    evidence_grade=EvidenceGrade.STRONG,
                    seo_impact=Impact.HURTS,
                    aeo_impact=Impact.HURTS,
                    disposition=Disposition.KEPT,
                    rationale=(
                        "Server returned text/markdown when Accept explicitly rejected it "
                        "with q=0 (RFC 9110 content-negotiation violation)."
                    ),
                    raw_evidence=raw_evidence,
                    url=url,
                    suggested_action=(
                        "Replace substring Accept checks with RFC 9110 q-value parsing "
                        "comparing text/markdown vs text/html."
                    ),
                )
            )
    if search is not None and not search.error:
        cc = search.query_cache_control.lower()
        if search.query_status == 200 and ("public" in cc or "max-age=" in cc):
            findings.append(
                Finding(
                    detector="trellis-agent-readiness",
                    rule="query-public-cache",
                    subject="RFC 10008 QUERY /.well-known/search caching",
                    state="public-cacheable-query",
                    severity="high",
                    evidence_grade=EvidenceGrade.STRONG,
                    seo_impact=Impact.NEUTRAL,
                    aeo_impact=Impact.HURTS,
                    disposition=Disposition.KEPT,
                    rationale=(
                        f"QUERY /.well-known/search returned Cache-Control: "
                        f"{search.query_cache_control!r}; body-bearing QUERY responses "
                        "must not be publicly cached unless body-aware keying is proven."
                    ),
                    raw_evidence=raw_evidence,
                    url=search.endpoint,
                    suggested_action="Return Cache-Control: no-store for QUERY and POST search responses.",
                )
            )
    return findings


def _scanner_findings(
    payload: dict[str, Any], url: str, raw_evidence: str
) -> list[Finding]:
    raw_findings = payload.get("findings")
    if not isinstance(raw_findings, list):
        raw_findings = _failed_scanner_checks(payload.get("checks"))
    normalized: list[Finding] = []
    for index, raw in enumerate(raw_findings):
        if not isinstance(raw, dict):
            continue
        rule = str(raw.get("rule") or raw.get("id") or f"raw-{index}")
        message = str(raw.get("message") or raw.get("title") or rule)
        llms = "llms.txt" in f"{rule} {message}".casefold().replace("_", ".")
        normalized.append(
            Finding(
                detector="geo-optimizer",
                rule=rule,
                subject=str(raw.get("subject") or rule),
                state=str(raw.get("state") or "observed"),
                severity="info" if llms else str(raw.get("severity") or "info").lower(),
                evidence_grade=EvidenceGrade.SPECULATIVE,
                seo_impact=Impact.NEUTRAL if llms else Impact.UNKNOWN,
                aeo_impact=Impact.NEUTRAL if llms else Impact.UNKNOWN,
                disposition=Disposition.DROPPED if llms else Disposition.NO_LLM_PASS,
                rationale=(
                    "llms.txt has no confirmed retrieval benefit and cannot affect gate status."
                    if llms
                    else "Raw scanner observation retained for triage; it is not a work order."
                ),
                raw_evidence=raw_evidence,
                url=url,
            )
        )
    return normalized


def _failed_scanner_checks(checks: Any) -> list[dict[str, str]]:
    if not isinstance(checks, dict):
        return []
    findings: list[dict[str, str]] = []
    for rule, result in sorted(checks.items()):
        if not isinstance(result, dict) or result.get("passed") is not False:
            continue
        findings.append(
            {
                "rule": str(rule),
                "message": f"Scanner check {rule} failed",
                "state": "failed",
                "severity": "info",
            }
        )
    return findings
