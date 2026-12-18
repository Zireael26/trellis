"""Closed version-one record schemas. Reject ambiguous JSON before hashing."""
from __future__ import annotations

import datetime
import hashlib
import json
import math
import re

from . import SCHEMA_VERSION


class Failure(Exception):
    def __init__(self, message, code=1):
        super().__init__(message)
        self.code = code


def require(condition, message, code=1):
    if not condition:
        raise Failure(message, code)


def canonical(obj):
    return json.dumps(obj, sort_keys=True, separators=(",", ":"), ensure_ascii=True, allow_nan=False)


def digest(obj):
    return hashlib.sha256(canonical(obj).encode()).hexdigest()


def loads(data):
    def unique(pairs):
        obj = dict(pairs)
        if len(obj) != len(pairs):
            raise ValueError("duplicate JSON key")
        return obj

    obj = json.loads(data, object_pairs_hook=unique)
    canonical(obj)  # rejects non-finite numbers, including exponent overflow
    return obj


def now():
    return datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="microseconds").replace("+00:00", "Z")


def timestamp(s):
    if not isinstance(s, str) or not re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,6})?Z", s):
        return False
    datetime.datetime.fromisoformat(s[:-1].split(".")[0])
    return True


def text(x):
    return isinstance(x, str) and bool(x.strip())


def slug(x):
    return text(x) and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", x)


def climb(x):
    return text(x) and re.fullmatch(r"HC-(0|[1-9][0-9]*)", x)


def sha(x):
    return text(x) and re.fullmatch("[0-9a-f]{64}", x)


def commit(x):
    return text(x) and re.fullmatch("[0-9a-f]{7,64}", x)


def number(x):
    return type(x) in (int, float) and math.isfinite(x)


def positive(x):
    return type(x) is int and x > 0


def amount(x):
    return number(x) and x >= 0


def boolean(x):
    return type(x) is bool


def choices(words):
    return lambda x: x in words.split()


def array(check):
    return lambda xs: isinstance(xs, list) and all(check(x) for x in xs)


def nullable(check):
    return lambda x: x is None or check(x)


def fields(obj, *, optional=(), **rules):
    if not isinstance(obj, dict):
        raise ValueError("expected a JSON object")
    invalid = (obj.keys() - rules.keys()) | (rules.keys() - obj.keys() - set(optional))
    if invalid:
        raise ValueError("missing or unexpected fields: " + ", ".join(sorted(invalid)))
    for key, value in obj.items():
        if not rules[key](value):
            raise ValueError("invalid " + key)
    return True


def version(x):
    return type(x) is int and x == SCHEMA_VERSION


direction = choices("lower_is_better higher_is_better")
mode = choices("deterministic paired_performance stochastic_quality observational")
ceiling = choices("physical pareto economic measurement search_exhausted")
lifecycle = choices("experiment_kept integrated merged deployed production_verified")
condition = choices("quiet paired_contended contaminated unknown")
assurance = choices("declared reserved controlled")
COSTS = ("agent_usd", "external_api_usd", "compute_minutes")


def cost(obj):
    return fields(obj, **dict.fromkeys(COSTS, amount))


def surface(obj):
    fields(obj, surface_id=slug, climb_id=climb,
           bucket=choices("prerequisite ablation candidate deferred saturated"),
           provenance=choices("M P C H"), requires=array(text), conflicts=array(text),
           resource=text, invalidates=array(text), targets=lambda t: fields(
               t, optional=("minimum_effect",), unit=text, direction=direction, baseline=number, wave=number,
               stretch=number, minimum_effect=amount),
           reopen_if=nullable(text), prior_campaign=nullable(slug))
    return True


def plan(obj):
    fields(obj, schema_version=version, campaign_id=slug, created_at=timestamp,
           approved_by=text, approved_at=timestamp, max_parallel_workers=positive,
           budgets=lambda b: fields(b, agent_budget_ceiling_usd=amount, external_api_usd=amount,
                                    compute_minutes=amount, max_iterations=positive,
                                    no_progress_iterations=positive),
           surfaces=array(surface))
    for key in ("climb_id", "surface_id"):
        if not obj["surfaces"] or len({s[key] for s in obj["surfaces"]}) != len(obj["surfaces"]):
            raise ValueError("missing or duplicate " + key)


def protocol(obj):
    fields(obj, schema_version=version, campaign_id=slug, climb_id=climb, surface_id=slug,
           protocol_mode=mode, harness_command=text, harness_sha256=sha,
           dataset_sha256=nullable(sha), holdout_sha256=nullable(sha),
           sampling=lambda s: fields(s, repetitions=positive, paired_interleaving=nullable(text)),
           primary_metric=lambda m: fields(m, optional=("mde",), name=text, unit=text,
                                           direction=direction, mde=amount),
           guardrails=array(lambda g: fields(g, name=text, op=text,
                                             threshold=lambda x: number(x) or text(x) or boolean(x))),
           judge=nullable(lambda x: isinstance(x, dict)), lineage=positive,
           parent_protocol_sha256=nullable(sha))
    if (obj["lineage"] == 1) != (obj["parent_protocol_sha256"] is None):
        raise ValueError("invalid lineage parent")


def snapshot(obj):
    return fields(obj, host_hash=lambda x: text(x) and re.fullmatch("[a-f0-9]{16}", x),
                  load_avg_1m=nullable(amount), free_disk_gib=amount, thermal_state=slug)


COMMON = dict(schema_version=version, seq=positive, event_id=slug, ts=timestamp,
              type=text, protocol_sha256=sha, surface_id=slug, climb_id=climb)
CEILING = dict(ceiling_type=nullable(ceiling), reopen_if=nullable(text))
MEASURED = dict(condition=condition, env_snapshot=snapshot)
VARIANTS = {
    "baseline": dict(value=number, repetitions=lambda x: array(number)(x) and bool(x),
                     noise_floor=amount, mde=amount, commit_sha=commit, cost=cost, **MEASURED),
    "iteration_started": dict(iteration=positive, intervention_key=slug,
                              scope=choices("single_variable compound"), hypothesis=text,
                              predicted_delta=number, prior_attempt=nullable(text),
                              changed_assumption=nullable(text)),
    "iteration_result": dict(iteration=positive, verdict=choices("keep revert dead_end ceiling inconclusive"),
                             value=number, incumbent_before=number, incumbent_after=number,
                             delta_vs_incumbent=number, guardrails_passed=boolean,
                             guardrail_details=lambda x: isinstance(x, (dict, list)),
                             commit_sha=commit, cost=cost, **MEASURED, **CEILING),
    "integration": dict(integration_head_sha=commit, baseline_remeasured=number,
                        candidate_remeasured=number, delta_integrated=number,
                        guardrails_passed=boolean, cost=cost, **MEASURED),
    "holdout_reserved": dict(holdout_sha256=sha, assurance=assurance, reserved_at_head_sha=commit),
    "holdout_result": dict(holdout_sha256=sha, assurance=assurance, evaluated_head_sha=commit,
                           value=number, delta_vs_baseline=number, guardrails_passed=boolean,
                           invalidated=boolean, cost=cost),
    "correction": dict(target_event_id=slug, reason=text, amended_fields=lambda x: isinstance(x, dict) and x),
    "campaign_closed": dict(lifecycle_state=lifecycle, **CEILING),
}
OPTIONAL_FIELDS = {
    "baseline": ("mde", "cost"),
    "integration": ("cost",),
    "holdout_result": ("cost",),
}


def check_ceiling(obj):
    if obj.get("verdict") == "ceiling" or obj.get("ceiling_type") is not None:
        require(ceiling(obj["ceiling_type"]) and text(obj["reopen_if"]), "ceiling requires type and reopen_if")


def event(obj):
    if not isinstance(obj, dict) or not text(obj.get("type")) or obj["type"] not in VARIANTS:
        raise ValueError("unknown event type")
    kind = obj["type"]
    fields(obj, optional=OPTIONAL_FIELDS.get(kind, ()), **COMMON, **VARIANTS[kind])
    check_ceiling(obj)


def result(obj):
    fields(obj, climb_id=climb, surface_id=slug, lifecycle_state=lifecycle,
           baseline=number, incumbent=number, integrated_value=nullable(number),
           holdout_value=nullable(number), iterations_run=lambda x: type(x) is int and x >= 0,
           spent=cost, **CEILING)
    check_ceiling(obj)
    return True


def outcome(obj):
    fields(obj, schema_version=version, campaign_id=slug, closed_at=timestamp, climbs=array(result))


def card(obj):
    fields(obj, card_id=slug, tags=lambda x: bool(x) and array(slug)(x), surface_class=slug,
           protocol_mode=mode, intervention_pattern=text, relative_gain_pct=number,
           guardrail_pattern=text, lessons=array(text), **CEILING)
    check_ceiling(obj)
