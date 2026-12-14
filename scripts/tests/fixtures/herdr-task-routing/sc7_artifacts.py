#!/usr/bin/env python3
"""Build the spec 052 SC7 crafted-artifact fixture set.

One fixture set runs through every place that enforces verdict independence:
the resolver (`family_collapse` over each case's `roles`) and
`hooks/lib/code-reviewer.sh`. The SessionStart hooks plant the same set to prove
none is adopted at startup. Every artifact is internally
consistent -- trails, seats, chosen rows, degraded lists, and the policy SHA
all agree -- so an accept/reject verdict isolates the independence layout.

Usage: sc7_artifacts.py POLICY OUTDIR WORKSPACE PANE NONCE
Writes OUTDIR/<case>.json per case and OUTDIR/manifest.json, a list of
{case, expect: accept|reject, resolver: bool, implementer, why}.
`resolver: false` marks cases that only an artifact validator can judge
(policy binding, degraded bookkeeping).
"""
import datetime as dt
import hashlib
import json
import os
import sys

SINGLE = ("reviewer", "security_reviewer", "merge_reviewer")
VERDICT = set(SINGLE) | {"refuter"}


def entry(cfg, agent, eligible=True, reason="eligible", launcher=True):
    facts = cfg["agents"][agent]
    row = {
        "agent": agent,
        "model": facts["model"],
        "provider": facts["provider"],
        "eligible": eligible,
        "reason": reason,
        "remaining": 0.9,
        "note": "reported",
    }
    if launcher:
        row["launcher"] = "apex" if facts["harness"] == "claude-code" else "pi"
    return row


def chosen_of(row):
    return {key: value for key, value in row.items()
            if key not in ("eligible", "reason")}


def build(cfg, policy_bytes, implementer, verdicts, refuter, scope, terminal,
          nonce, launcher=True, refusals=None):
    """Return one consistent scoped artifact.

    ``verdicts`` maps each single verdict role to None, an agent, or a list
    of eligible trail agents whose first entry is chosen.
    ``refuter`` is ``(trail_agents, seat_agents)``.
    """
    refusals = refusals or {}
    roles = {}
    degraded = []
    for role, spec in cfg["roles"].items():
        if role == "refuter":
            trail_agents, seat_agents = refuter
            trail = [entry(cfg, a, launcher=launcher) for a in trail_agents]
            seats = [entry(cfg, a, launcher=launcher) for a in seat_agents]
            roles[role] = {
                "purpose": spec["purpose"],
                "chosen": chosen_of(seats[0]) if seats else None,
                "trail": trail,
                "refusals": [
                    entry(cfg, a, False, why, launcher)
                    for a, why in refusals.get(role, [])
                ],
                "overflow": None,
                "seats": seats,
                "required_seats": spec["required_seats"],
            }
            if len(seats) < spec["required_seats"]:
                degraded.append(role)
            continue
        if role == "implementer":
            agent = implementer
        elif role in VERDICT:
            agent = verdicts[role]
        else:
            agent = spec["chain"][0]["agent"]
        agents = agent if isinstance(agent, list) else [agent] if agent else []
        trail = [entry(cfg, a, launcher=launcher) for a in agents]
        row = trail[0] if trail else None
        roles[role] = {
            "purpose": spec["purpose"],
            "chosen": chosen_of(row) if row else None,
            "trail": trail,
            "refusals": [
                entry(cfg, a, False, why, launcher)
                for a, why in refusals.get(role, [])
            ],
            "overflow": None,
        }
        if row is None:
            degraded.append(role)
    degraded_verdict = [role for role in degraded if role in VERDICT]
    ready = not degraded_verdict
    facts = cfg["agents"][implementer]
    return {
        "resolved_at": dt.datetime.now(dt.timezone.utc).isoformat(
            timespec="seconds"
        ),
        "resolution_nonce": nonce,
        "roles_policy": {
            "roles_sha256": hashlib.sha256(policy_bytes).hexdigest(),
            "cache_ttl_seconds": cfg["cache_ttl_seconds"],
        },
        "usage_source": "fixture",
        "resolution_scope": {
            "scoped": True,
            "implementer": implementer,
            "implementer_model": facts["model"],
            "implementer_provider": facts["provider"],
            "implementer_family": facts["family"],
            "cross_family_enforced": True,
            "verdict_families_distinct": ready,
            "hc_scope": scope,
            "hc_terminal_id": terminal,
        },
        "approval_ready": ready,
        "degraded_roles": degraded,
        "degraded_verdict_roles": degraded_verdict,
        "family_collapse": [],
        "roles": roles,
        "claude_roles": cfg.get("claude_roles"),
        "secrets_policy": cfg.get("secrets_policy"),
    }


def cases(cfg, policy_bytes, scope, terminal, nonce):
    def art(implementer, reviewer, security, merge, trail, seats=None, **kw):
        return build(
            cfg, policy_bytes, implementer,
            {"reviewer": reviewer, "security_reviewer": security,
             "merge_reviewer": merge},
            (trail, trail if seats is None else seats),
            scope, terminal, nonce, **kw,
        )

    # The portable roster leaves two refuter families after the producer and
    # reviewer are excluded. A short panel can still have independent seats.
    ember_refuters = ["deepseek", "opus"]
    non_meta_refuters = ["deepseek", "muse"]
    out = []

    def add(case, expect, implementer, why, artifact, resolver=True):
        out.append((case, expect, resolver, implementer, why, artifact))

    add("a", "accept", "ember",
        "merge reviewer opus shares the security reviewer opus's family (anthropic)",
        art("ember", "ultra-neon-high", "opus", "opus", ember_refuters))
    add("b", "accept", "haiku",
        "merge reviewer ultra-neon-high shares the reviewer's family (google); "
        "security stays None and the two remaining families form a short panel",
        art("haiku", "ultra-neon-high", None, "ultra-neon-high", non_meta_refuters))
    add("c", "accept", "ember",
        "security reviewer ultra-neon-high shares the reviewer ultra-neon-medium's family (google); "
        "portable security differs from the producer only",
        art("ember", "ultra-neon-medium", "ultra-neon-high", "opus", ember_refuters))
    add("d-reviewer", "reject", "ultra-carbon-medium",
        "reviewer ultra-neon-high shares the producer ultra-carbon-medium's family",
        art("ultra-carbon-medium", "ultra-neon-high", "opus", "opus", non_meta_refuters))
    add("d-merge", "reject", "ultra-carbon-medium",
        "merge reviewer ultra-neon-high shares the producer ultra-carbon-medium's family",
        art("ultra-carbon-medium", "opus", None, "ultra-neon-high", non_meta_refuters))
    add("d-refuter", "reject", "ultra-carbon-medium",
        "refuter seat ultra-neon-high shares the producer ultra-carbon-medium's family",
        art("ultra-carbon-medium", "opus", None, "opus", ["deepseek", "ultra-neon-high"]))
    add("e", "reject", "ember",
        "refuter seat ultra-neon-high shares the reviewer ultra-neon-medium's family (google)",
        art("ember", "ultra-neon-medium", "opus", "opus", ["deepseek", "ultra-neon-high"]))
    add("f", "reject", "ultra-carbon-medium",
        "refuter seats muse and muse-2 are both family meta",
        art("ultra-carbon-medium", None, "opus", "opus", ["muse", "muse-2", "opus"]))
    # 1.3.4 layout: every verdict family distinct from every other, so the
    # merge reviewer had no candidate and, with the families then left,
    # the refuter none either. No launcher field, as in an artifact written before
    # spec 052.
    old_refusals = {
        "merge_reviewer": [
            ("ultra-neon-high", "verdict-family-in-use"),
            ("opus", "verdict-family-in-use"),
        ],
        "refuter": [
            ("muse", "same-family"),
            ("muse-2", "same-family"),
            ("ultra-neon-high", "verdict-family-in-use"),
            ("opus", "verdict-family-in-use"),
        ],
    }
    old = art("ember", "ultra-neon-high", "opus", None, [],
              launcher=False, refusals=old_refusals)
    assert old["degraded_roles"] == ["merge_reviewer", "refuter"]
    add("g", "accept", "ember",
        "1.3.4 layout: independence holds; merge and refuter stay DEGRADED",
        old)
    # Launcher binding (SC4): optional, but when present it is the catalog
    # harness's value and a chosen row agrees with its trail.
    forged = art("ember", "ultra-neon-high", "opus", "opus", ember_refuters)
    forged["roles"]["merge_reviewer"]["chosen"]["launcher"] = "pi"
    forged["roles"]["merge_reviewer"]["trail"][0]["launcher"] = "pi"
    add("h-launcher-forged", "reject", "ember",
        "the opus merge row claims launcher pi; its catalog harness is "
        "claude-code", forged)
    split = art("ember", "ultra-neon-high", "opus", "opus", ember_refuters)
    del split["roles"]["merge_reviewer"]["trail"][0]["launcher"]
    add("h-launcher-split", "reject", "ember",
        "the opus merge chosen row says apex but its trail entry has no "
        "launcher", split)
    # Every eligible verdict fallback obeys the rules, not only the chosen row.
    add("i-fallbacks-ok", "accept", "ember",
        "eligible fallbacks in allowed families: reviewer Opus behind Neon",
        art("ember", ["ultra-neon-high", "opus"], ["opus"], ["opus"], ember_refuters))
    add("i-reviewer-trail", "reject", "haiku",
        "reviewer ultra-neon-high is chosen but opus, the producer's family, is an "
        "eligible fallback",
        art("haiku", ["ultra-neon-high", "opus"], None, "ultra-neon-high", non_meta_refuters))
    # Exercise rule 1 on security_reviewer's eligible fallback trail.
    add("i-security-trail", "reject", "ultra-carbon-medium",
        "security reviewer's eligible fallback ultra-neon-high shares the "
        "producer's family",
        art("ultra-carbon-medium", None, ["opus", "ultra-neon-high"], "opus", non_meta_refuters))
    add("i-merge-trail", "reject", "ultra-carbon-medium",
        "merge reviewer's eligible fallback ultra-neon-high shares the producer's "
        "family",
        art("ultra-carbon-medium", "opus", None, ["opus", "ultra-neon-high"], non_meta_refuters))
    add("e-late", "reject", "ember",
        "valid refuter seats followed by an eligible entry in the reviewer's "
        "family",
        art("ember", "ultra-neon-medium", "opus", "opus",
            ember_refuters + ["ultra-neon-high"], ember_refuters))
    unbound = json.loads(json.dumps(old))
    unbound["roles_policy"]["roles_sha256"] = hashlib.sha256(
        policy_bytes + b"\n"
    ).hexdigest()
    add("g-policy-sha", "reject", "ember",
        "1.3.4 layout bound to another policy's bytes", unbound,
        resolver=False)
    undegraded = json.loads(json.dumps(old))
    undegraded["degraded_roles"] = []
    undegraded["degraded_verdict_roles"] = []
    undegraded["approval_ready"] = True
    undegraded["resolution_scope"]["verdict_families_distinct"] = True
    add("g-missing-seats", "reject", "ember",
        "1.3.4 layout claiming its missing seats are not DEGRADED", undegraded,
        resolver=False)
    return out


def main():
    policy_path, outdir, scope, terminal, nonce = sys.argv[1:]
    with open(policy_path, "rb") as source:
        policy_bytes = source.read()
    cfg = json.loads(policy_bytes)
    os.makedirs(outdir, exist_ok=True)
    manifest = []
    for case, expect, resolver, implementer, why, artifact in cases(
        cfg, policy_bytes, scope, terminal, nonce
    ):
        with open(os.path.join(outdir, f"{case}.json"), "w") as sink:
            json.dump(artifact, sink, indent=1)
        manifest.append({
            "case": case,
            "expect": expect,
            "resolver": resolver,
            "implementer": implementer,
            "why": why,
        })
    with open(os.path.join(outdir, "manifest.json"), "w") as sink:
        json.dump(manifest, sink, indent=1)


if __name__ == "__main__":
    main()
