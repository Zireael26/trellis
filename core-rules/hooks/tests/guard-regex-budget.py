#!/usr/bin/env python3
"""Budget every executable ERE and dense-quote guard path on Bash 3.2.

--self-test is non-timed: it checks ERE inventory completeness, runtime =~ site
boundaries, twin include equality, fixture digests, mutant construction, and
watchdog retry/load-guard logic.
--inventory emits a redacted JSON manifest of all audited patterns and runtime
=~ sites without executing inputs.
--timed runs every inventoried ERE pattern, integrated full-guard routes, dense-
quote full-guard p95 budgets, and the chunked _gr_json_str watchdog + mutant
kill on Bash 3.2. On non-Darwin it exits 77 (skip) unless GUARD_REGEX_BASH3
explicitly selects Bash 3.2; Darwin defaults to /bin/bash. Each attempt starts
only below the load ceiling (default max(40, 4 * ncpu), overridable via
GUARD_REGEX_MAX_LOAD) and enforces a 1.0s per-child watchdog. Exit 75
means INCONCLUSIVE, 77 means unsupported host, and any other nonzero means fail.
"""

from dataclasses import dataclass
import hashlib
import importlib.util
import json
import math
import os
from pathlib import Path
import platform
import re
import select
import subprocess
import sys
import tempfile
import time
from unittest import mock

ROOT = Path(__file__).resolve().parents[3]
INCLUDES = (
    "core-rules/hooks/lib/guard-rules.sh",
    "core-rules/codex/hooks/lib/guard-rules.sh",
)
RUNTIME_PATH = "scripts/lib/guard-rules-runtime.bash"
GENERATOR_PATH = "scripts/gen-guard-rules.py"
DESTRUCTIVE_PATH = "core-rules/hooks/rules/destructive.json"
REREAD_PATH = "core-rules/hooks/rules/reread.json"

# Every =~ site in scripts/lib/guard-rules-runtime.bash, in order. Adding a new
# runtime =~ fails closed until reviewed and registered here.
CORE_SITES = (
    # Quoted heredoc / command-position scanner for gh rules (1.8.0).
    ("_gr_gh_heredocs", "$token", "gh-heredoc"),
    ("_gr_gh_heredocs", "$redirect", "gh-heredoc"),
    ("_gr_gh_word", "$redirect", "gh-word"),
    ("_gr_gh_word", "$assignment", "gh-word"),
    ("_gr_gh_word", "$assignment", "gh-word"),
    ("_gr_gh_word", "$assignment", "gh-word"),
    ("_gr_gh_input", "$re", "gh-word"),
    # A fixed escape test on at most 9 bytes of one piece.
    ("_gr_loose_of", "^(x[0-9A-Fa-f]{1,2}|u[0-9A-Fa-f]{1,4}|U[0-9A-Fa-f]{1,8}|[0-7]{1,3})", "loose-escape"),
    ("_gr_loose_m", "$1", "generated-loose"),
    ("_gr_m", "$1", "generated-match"),
    ("_gr_m", "$2", "generated-text"),
    ("_gr_m", "$1", "generated-match"),
    # Read-only compound allowlist for Trellis-home exemptions (1.8.0).
    ("_gr_exempt_check_decoded", "$re", "exempt-identifier"),
    ("_gr_exempt_check_decoded", "$re", "exempt-identifier"),
    ("_gr_exempt_segment", "$re", "exempt-identifier"),
    ("_gr_exempt_segment", '^/[a-zA-Z0-9_./-]+\\"[[:blank:]]*$', "exempt-identifier"),
    ("_gr_exempt_segment", "$re", "exempt-identifier"),
    ("_gr_exempt_segment", "$re", "exempt-identifier"),
    ("_gr_exempt_segment", "$re", "exempt-identifier"),
)

PREFIX = "git push --force "
NEAR_PREFIX = "git push --forcex "
FRAGMENT = "giptush--force"
FIXTURE_HASHES = {
    "exact": "bd1ac6650b495e7f7e000c5bc3459a126cf3f0b52535e49eff8b69c59ffd984e",
    "1024": "85bf8b79f642a7007810eb27708a52c530822ec8f82c094e318e9ef3c83f230c",
    "2048": "952912911d8365938655473fec5e5e760e525c83a9d88d9165cfc31571bbfdad",
    "4096": "f8cbc03a1335887bc2cb43dce1d6f662fdd79d78606f1cebca1513daa06f1e4d",
    "7168": "7a60047d838709bde138fb3814c27195dfe67237e7646ecc48aaf2119be74dcb",
    "near-exact": "9566a88680b9078481f74934e5e4745024c2ab371a7940511aa9f8099816a2be",
    "near-1024": "a323df620d9606c00d55753409b740009951ac402cc172b32d18c037d53e5575",
    "near-2048": "b849847a54da9b8ed2a438688a345202bc06d6ef55f69f47fce9b6ba3243fd7f",
    "near-4096": "bc7695dc8305658f689580ff9818b4e070b57e81e0c3184d98e59522808b1431",
    "near-7168": "276ff90ca443d7ab13c2f0dd267d0d1e9b44865fe8242e46f9dd0e6eb5607dfb",
}

DENSE_SIZES = (1024, 2048, 4096, 7168, 16383, 65536)
DENSE_HASHES = {
    "single-1024": "eb7363a3381641870d4ad1d4b879dbcc380bdb3521e201a14fb24edc71240ee7",
    "single-2048": "c2a07eb9a5fab1284d23c92009effa2d35e0f6354d6babdb45c66bc9c30774b1",
    "single-4096": "5dd7d97169dc5116c36a9a96638a9b7b4d8f981ef5af2cff183cf28e4c2ac042",
    "single-7168": "eca225cef0748709d734feb1befde38eae3a3bd0d98be80e09ae9844619a93d9",
    "single-16383": "b45444dd00b750636f6abdef9fce3f0be4144118da90ea705f3f8d29b3e95372",
    "single-65536": "eb2984947b9c57030b50f97428203aaae243798a8720260259e21f8fe51b5b40",
    "double-1024": "8b8aafc4626b3d19ff5276bc2c3541682ca7e64a3c10a8de631142fa82b19587",
    "double-2048": "55c88f16d524491c787a173c6f4e76020ad413267dd58ac00af13feced8b3572",
    "double-4096": "7f8c9b96ff6df11ce3f0e81f905d048f7685a382e98091bbabe6f8637a238190",
    "double-7168": "1ddcf6b81575cfa373b0b1ee2e86000ef4fe38eb9982eea4fc065ad508cdb33f",
    "double-16383": "5ff21d38bdc9c0084b27079d2603354143d3ce6cbd5c871516b44c1378c964fe",
    "double-65536": "2e80ebca6168d343f8e7757ce4bfb162f24e8935935e0d5cf916ce514b40c6d4",
}

DEADLINE = 1.0
MAX_LOAD = float(os.environ.get("GUARD_REGEX_MAX_LOAD") or max(40.0, float((os.cpu_count() or 4) * 4)))
MAX_ATTEMPTS = 3
DENSE_SAMPLES = 5
SUB_64K_P95_MS = 250.0
FULL_64K_P95_MS = 500.0

VERSION_WORKER = 'printf "%s.%s" "${BASH_VERSINFO[0]}" "${BASH_VERSINFO[1]}"'

# Static program only; pattern and fixture bytes arrive as NUL-delimited data.
REGEX_WORKER = r'''export LC_ALL=C LANG=C
if [ "$1" = 1 ]; then shopt -s nocasematch; else shopt -u nocasematch; fi
IFS= read -r -d '' pattern || exit 13
IFS= read -r -d '' fixture || exit 13
[[ $fixture =~ $pattern ]]
case $? in 0) exit 10 ;; 1) exit 11 ;; *) exit 12 ;; esac
'''

ROUTE_WORKER = r'''export LC_ALL=C LANG=C
source "$1" || exit 13
IFS= read -r -d '' fixture || exit 13
_gr_destructive "$2" "$fixture" >/dev/null 2>&1; rc=$?
[ "$rc" = 0 ] || [ "$rc" = 1 ] || exit 13
if [ "$3" = deny ]; then
  [ "$rc" = 0 ] && [ "$GR_DENY_ID" = git-force-push ] && exit 10
else
  [ "$rc" = 1 ] && [ -z "$GR_DENY_ID" ] && exit 10
fi
exit 14
'''

# R signals include loaded and fixture ingested; G triggers the timed guard call.
DENSE_WORKER = r'''export LC_ALL=C LANG=C
shopt -u nocasematch
source "$1" || exit 13
IFS= read -r -d '' fixture || exit 13
printf R
IFS= read -r -n 1 go || exit 13
[ "$go" = G ] || exit 13
_gr_destructive "$2" "$fixture" >/dev/null 2>&1; rc=$?
if [ "$rc" = 1 ] && [ -z "$GR_DENY_ID" ]; then printf P; exit 0; fi
if [ "$rc" = 0 ] || [ "$rc" = 1 ]; then printf F; exit 0; fi
printf E; exit 13
'''

JSON_WORKER = r'''export LC_ALL=C LANG=C
source "$1" || exit 13
IFS= read -r -d '' fixture || exit 13
_gr_json_str "$fixture"
[ "${#GR_JSON}" = "$2" ] && exit 10
exit 14
'''

CHUNKED_JSON_BRANCH = '      if [ "${#s}" -gt 256 ]; then'
MUTANT_JSON_BRANCH = '      if false; then'


class BudgetError(Exception):
    pass


class Inconclusive(Exception):
    def __init__(self, load=None):
        self.load = load


class SampleDeadline(Exception):
    pass


@dataclass(frozen=True)
class Pattern:
    origin: str
    form: str
    value: str
    ignore_case: bool


def require(condition, message):
    if not condition:
        raise BudgetError(message)


def dense_limit(size):
    return FULL_64K_P95_MS if size > 16384 else SUB_64K_P95_MS


def fixtures():
    exact = PREFIX + FRAGMENT * 500
    result = {"exact": exact}
    for size in (1024, 2048, 4096, 7168):
        count = size - len(PREFIX)
        result[str(size)] = PREFIX + (FRAGMENT * ((count + len(FRAGMENT) - 1) // len(FRAGMENT)))[:count]
    return result


def route_fixtures():
    result = fixtures()
    result["near-exact"] = NEAR_PREFIX + FRAGMENT * 500
    for size in (1024, 2048, 4096, 7168):
        count = size - len(NEAR_PREFIX)
        result[f"near-{size}"] = NEAR_PREFIX + (FRAGMENT * ((count + len(FRAGMENT) - 1) // len(FRAGMENT)))[:count]
    for name, value in result.items():
        expected_size = {"exact": 7017, "near-exact": 7018}.get(name)
        if expected_size is None:
            expected_size = int(name.removeprefix("near-"))
        require(len(value.encode("ascii")) == expected_size, f"fixture length mismatch: {name}")
        require(hashlib.sha256(value.encode("ascii")).hexdigest() == FIXTURE_HASHES[name],
                f"fixture digest mismatch: {name}")
    return result


def dense_fixture(size, quote):
    require(size >= 10 and quote in ("'", '"'), "invalid dense fixture parameters")
    prefix = "printf /"
    count = size - len(prefix)
    return prefix + quote * (count - count % 2) + " " * (count % 2)


def dense_fixtures():
    result = {}
    for name, quote in (("single", "'"), ("double", '"')):
        for size in DENSE_SIZES:
            label = f"{name}-{size}"
            value = dense_fixture(size, quote)
            require(len(value.encode("ascii")) == size and value.count("/") == 1
                    and value.count(quote) >= size - 9 and value.count(quote) % 2 == 0,
                    f"dense fixture boundary mismatch: {label}")
            require(hashlib.sha256(value.encode("ascii")).hexdigest() == DENSE_HASHES[label],
                    f"dense fixture digest mismatch: {label}")
            result[label] = value
    return result


def load_generator():
    sys.dont_write_bytecode = True
    spec = importlib.util.spec_from_file_location("guard_regex_budget_gen", ROOT / GENERATOR_PATH)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def shell_word(text, pos):
    """Decode only gen-guard-rules.py's literal single-quoted or $'...' word."""
    while pos < len(text):
        if text[pos] in " \t":
            pos += 1
        elif text.startswith("\\\n", pos):
            pos += 2
        else:
            break
    require(pos < len(text), "missing generated shell word")
    if text.startswith("$'", pos):
        pos += 2
        out = []
        named = {"\\": "\\", "'": "'", "t": "\t", "n": "\n", "v": "\x0b", "f": "\f", "r": "\r"}
        while pos < len(text):
            c = text[pos]
            if c == "'":
                return "".join(out), pos + 1
            if c == "\\":
                require(pos + 1 < len(text), "unterminated escape in $'...'")
                nxt = text[pos + 1]
                if nxt in named:
                    out.append(named[nxt])
                    pos += 2
                elif nxt == "x":
                    require(pos + 3 < len(text), "truncated hex escape in $'...'")
                    out.append(chr(int(text[pos + 2:pos + 4], 16)))
                    pos += 4
                else:
                    raise BudgetError(f"unsupported escape \\{nxt} in generated word")
            else:
                out.append(c)
                pos += 1
        raise BudgetError("unterminated $'...' word")
    require(text[pos] == "'", f"unexpected non-literal generated argument at {pos}")
    end = text.find("'", pos + 1)
    require(end > pos, "unterminated single-quoted word")
    return text[pos + 1:end], end + 1


def emitted_calls(text):
    """Identify _gr_m and _gr_exempt calls in generated rule functions; reject direct =~."""
    calls = []
    pos = 0
    while pos < len(text):
        c = text[pos]
        if c == "#" and (pos == 0 or text[pos - 1].isspace()):
            end = text.find("\n", pos)
            pos = len(text) if end < 0 else end + 1
        elif text.startswith("$'", pos) or c == "'":
            _, pos = shell_word(text, pos)
        elif c == '"':
            pos += 1
            while pos < len(text) and text[pos] != '"':
                pos += 2 if text[pos] == "\\" and pos + 1 < len(text) else 1
            require(pos < len(text), "unterminated generated double quote")
            pos += 1
        elif text.startswith("=~", pos):
            raise BudgetError("new direct generated ERE site requires inventory review")
        elif c.isalpha() or c == "_":
            end = pos + 1
            while end < len(text) and (text[end].isalnum() or text[end] == "_"):
                end += 1
            word = text[pos:end]
            if word in ("_gr_m", "_gr_exempt", "_gr_loose_m"):
                args = []
                for _ in range({"_gr_m": 2, "_gr_exempt": 6, "_gr_loose_m": 1}[word]):
                    value, end = shell_word(text, end)
                    args.append(value)
                calls.append((word, tuple(args)))
            pos = end
        else:
            pos += 1
    return calls


def runtime_sites(text):
    """Return ordered (function, rhs) for every =~ site in guard-rules-runtime.bash."""
    result = []
    function = None
    for line in text.splitlines():
        match = re.fullmatch(r"([A-Za-z_][A-Za-z0-9_]*)\(\) \{", line)
        if match:
            function = match.group(1)
        if line.lstrip().startswith("#"):
            continue
        for match in re.finditer(r"=~[ \t]+([^\s;]+)", line):
            require(function is not None, "runtime ERE outside a recognized function")
            result.append((function, match.group(1)))
    return result


def check_runtime_sites(runtime_text):
    actual = runtime_sites(runtime_text)
    expected = [(fn, rhs) for fn, rhs, _ in CORE_SITES]
    require(actual == expected, f"runtime =~ sites changed: got {actual!r}, expected {expected!r}")


def inventory():
    gen = load_generator()
    claude_bytes = (ROOT / INCLUDES[0]).read_bytes()
    codex_bytes = (ROOT / INCLUDES[1]).read_bytes()
    require(claude_bytes == codex_bytes, "Claude and Codex guard-rules.sh includes differ")
    include_text = claude_bytes.decode("utf-8")
    rendered = gen.render(ROOT)
    require(include_text == rendered, "guard-rules.sh is stale against scripts/gen-guard-rules.py")

    runtime_text = (ROOT / RUNTIME_PATH).read_text(encoding="utf-8")
    check_runtime_sites(runtime_text)

    marker = "# --- rules/destructive.json "
    require(include_text.count(marker) == 1, "missing generated rules boundary marker")
    generated_section = include_text.split(marker, 1)[1]
    actual_calls = emitted_calls(generated_section)

    destructive = gen.load_destructive(json.loads((ROOT / DESTRUCTIVE_PATH).read_text(encoding="utf-8")))
    reread = gen.load_reread(json.loads((ROOT / REREAD_PATH).read_text(encoding="utf-8")))

    expected_calls = []
    patterns = []
    seen = set()

    def add_pattern(origin, form, value, icase):
        key = (form, value, icase)
        if key not in seen:
            seen.add(key)
            patterns.append(Pattern(origin, form, value, icase))

    for rule in destructive:
        rid = rule["id"]
        icase = rule.get("ignore_case", False)
        exempt = rule.get("exempt")
        if exempt:
            for idx, (pat, toks) in enumerate(rule["match"]):
                txt = gen.text_pattern(toks)
                expected_calls.append(("_gr_m", (pat, txt)))
                add_pattern(f"{rid}:match[{idx}]", "line", pat, icase)
                add_pattern(f"{rid}:match[{idx}]", "text", txt, icase)
            for idx, (pat, toks) in enumerate(exempt["refuse"]):
                txt = gen.text_pattern(toks)
                expected_calls.append(("_gr_m", (pat, txt)))
                add_pattern(f"{rid}:exempt-refuse[{idx}]", "line", pat, icase)
                add_pattern(f"{rid}:exempt-refuse[{idx}]", "text", txt, icase)
            expected_calls.append(("_gr_exempt", (
                ",".join(exempt["allowed_commands"]),
                " ".join(exempt["command_prefixes"]),
                exempt["boundaries"],
                exempt["regex"],
                exempt["replacement"],
                " ".join(exempt["refuse_short_flags"]),
            )))
            add_pattern(f"{rid}:exempt-id", "exempt", exempt["regex"], icase)
        for idx, (pat, toks) in enumerate(rule["match"]):
            txt = gen.text_pattern(toks)
            expected_calls.append(("_gr_m", (pat, txt)))
            add_pattern(f"{rid}:match[{idx}]", "line", pat, icase)
            add_pattern(f"{rid}:match[{idx}]", "text", txt, icase)
        for idx, (pat, toks) in enumerate(rule["unless"]):
            txt = gen.text_pattern(toks)
            expected_calls.append(("_gr_m", (pat, txt)))
            add_pattern(f"{rid}:unless[{idx}]", "line", pat, icase)
            add_pattern(f"{rid}:unless[{idx}]", "text", txt, icase)
        for idx, pat in enumerate(rule["loose"]):
            expected_calls.append(("_gr_loose_m", (pat,)))
            add_pattern(f"{rid}:loose[{idx}]", "line", pat, icase)

    m_pat = reread["markers"]["pattern"]
    m_txt = gen.text_pattern(reread["marker_tokens"])
    m_icase = reread["markers"]["ignore_case"]
    expected_calls.append(("_gr_m", (m_pat, m_txt)))
    add_pattern("reread:edit_failure_markers", "line", m_pat, m_icase)
    add_pattern("reread:edit_failure_markers", "text", m_txt, m_icase)

    require(actual_calls == expected_calls,
            f"emitted call inventory mismatch: {len(actual_calls)} actual vs {len(expected_calls)} expected")
    return patterns, actual_calls, include_text


def worker_env():
    env = {"LC_ALL": "C", "LANG": "C", "PATH": "/usr/bin:/bin"}
    for key in ("HOME", "TMPDIR", "TRELLIS_HOME"):
        if key in os.environ:
            env[key] = os.environ[key]
    return env


def _resolve_bash_path(sys_name, env):
    explicit = env.get("GUARD_REGEX_BASH3")
    if explicit:
        require(os.path.isabs(explicit) and os.path.isfile(explicit) and os.access(explicit, os.X_OK),
                f"GUARD_REGEX_BASH3 must be an absolute executable file: {explicit!r}")
        return os.path.realpath(explicit)
    return "/bin/bash" if sys_name == "Darwin" else None


def _probe_bash3(shell):
    proc = subprocess.run([shell, "--noprofile", "--norc"], input=VERSION_WORKER, env=worker_env(),
                          capture_output=True, text=True, timeout=5)
    require(proc.returncode == 0 and proc.stdout == "3.2",
            f"expected Bash 3.2 at {shell}, got rc={proc.returncode} ver={proc.stdout!r}")
    return shell


def select_bash(system=None, environ=None):
    sys_name = platform.system() if system is None else system
    env = os.environ if environ is None else environ
    shell = _resolve_bash_path(sys_name, env)
    if shell is None:
        return None
    return _probe_bash3(shell)


def checked_load(sampler):
    load = sampler()
    if load is None or not math.isfinite(load) or load < 0 or load >= MAX_LOAD:
        raise Inconclusive(load)
    return load


def child(argv, payload, timeout):
    start = time.monotonic()
    try:
        proc = subprocess.run(argv, input=payload, env=worker_env(),
                              capture_output=True, timeout=timeout)
        elapsed_ms = (time.monotonic() - start) * 1000.0
        return proc.returncode, elapsed_ms
    except subprocess.TimeoutExpired:
        return None, timeout * 1000.0


def invoke_regex(shell, pattern, fixture, timeout=DEADLINE):
    payload = (pattern.value + "\0" + fixture + "\0").encode("ascii")
    rc, elapsed_ms = child([shell, "-c", REGEX_WORKER, "_", "1" if pattern.ignore_case else "0"],
                           payload, timeout)
    if rc is None:
        return "timeout", elapsed_ms
    if rc in (10, 11):
        return "ok", elapsed_ms
    if rc == 12:
        return "regex-syntax", elapsed_ms
    return "worker-error", elapsed_ms


def invoke_route(shell, include, engine, expected, fixture, timeout=DEADLINE):
    payload = (fixture + "\0").encode("ascii")
    rc, elapsed_ms = child([shell, "-c", ROUTE_WORKER, "_", str(include), engine, expected],
                           payload, timeout)
    if rc is None:
        return "timeout", elapsed_ms
    if rc == 10:
        return "ok", elapsed_ms
    if rc == 14:
        return "wrong-decision", elapsed_ms
    return "worker-error", elapsed_ms


def invoke_json(shell, include, fixture, expected_len, timeout=DEADLINE):
    payload = (fixture + "\0").encode("ascii")
    rc, elapsed_ms = child([shell, "-c", JSON_WORKER, "_", str(include), str(expected_len)],
                           payload, timeout)
    if rc is None:
        return "timeout", elapsed_ms
    if rc == 10:
        return "ok", elapsed_ms
    if rc == 14:
        return "wrong-decision", elapsed_ms
    return "worker-error", elapsed_ms


def fd_ready(fd, writing, deadline):
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise SampleDeadline()
    rlist, wlist, _ = select.select([] if writing else [fd], [fd] if writing else [], [], remaining)
    if not (wlist if writing else rlist):
        raise SampleDeadline()


def write_until(fd, data, deadline):
    view = memoryview(data)
    written = 0
    while written < len(view):
        fd_ready(fd, True, deadline)
        step = os.write(fd, view[written:])
        if step <= 0:
            raise OSError("short write to worker")
        written += step


def read_byte_until(fd, deadline):
    fd_ready(fd, False, deadline)
    data = os.read(fd, 1)
    return data


def invoke_dense_sample(shell, include, engine, fixture):
    deadline = time.monotonic() + DEADLINE
    proc = subprocess.Popen(
        [shell, "-c", DENSE_WORKER, "_", str(include), engine],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        env=worker_env(),
    )
    try:
        write_until(proc.stdin.fileno(), (fixture + "\0").encode("ascii"), deadline)
        ready = read_byte_until(proc.stdout.fileno(), deadline)
        if ready != b"R":
            return "worker-error", 0.0
        t0 = time.monotonic()
        write_until(proc.stdin.fileno(), b"G", deadline)
        verdict = read_byte_until(proc.stdout.fileno(), deadline)
        elapsed_ms = (time.monotonic() - t0) * 1000.0
        remaining = max(0.01, deadline - time.monotonic())
        proc.wait(timeout=remaining)
        if verdict == b"P" and proc.returncode == 0:
            return "ok", elapsed_ms
        if verdict == b"F":
            return "wrong-decision", elapsed_ms
        return "worker-error", elapsed_ms
    except (SampleDeadline, subprocess.TimeoutExpired):
        proc.kill()
        proc.wait()
        return "timeout", DEADLINE * 1000.0
    finally:
        if proc.stdin and not proc.stdin.closed:
            proc.stdin.close()
        if proc.stdout and not proc.stdout.closed:
            proc.stdout.close()
        if proc.poll() is None:
            proc.kill()
            proc.wait()


def percentile95(samples):
    ordered = sorted(samples)
    index = max(0, math.ceil(0.95 * len(ordered)) - 1)
    return ordered[index]


def run_case(label, sampler, runner):
    statuses = []
    for _ in range(MAX_ATTEMPTS):
        checked_load(sampler)
        status, elapsed_ms = runner()
        statuses.append(status)
        if status == "ok":
            return True, statuses, elapsed_ms
    return False, statuses, DEADLINE * 1000.0


def make_json_mutant(include_text):
    require(include_text.count(CHUNKED_JSON_BRANCH) == 1,
            "cannot locate unique 256-char chunked branch in _gr_json_str")
    return include_text.replace(CHUNKED_JSON_BRANCH, MUTANT_JSON_BRANCH, 1)


def report_inventory():
    patterns, calls, _ = inventory()
    manifest = {
        "patterns": len(patterns),
        "emitted_calls": len(calls),
        "runtime_sites": [{"function": fn, "rhs": rhs, "family": fam} for fn, rhs, fam in CORE_SITES],
        "families": [
            {"origin": p.origin, "form": p.form, "ignore_case": p.ignore_case,
             "pattern_sha256": hashlib.sha256(p.value.encode("utf-8")).hexdigest()[:16]}
            for p in patterns
        ],
    }
    print(json.dumps(manifest, indent=2))
    return 0


def timed():
    shell = select_bash()
    if shell is None:
        print("SKIP: non-macOS; set GUARD_REGEX_BASH3 to explicitly select Bash 3.2")
        return 77
    patterns, _, include_text = inventory()
    route_values = route_fixtures()
    matrix_values = {name: route_values[name] for name in fixtures()}
    dense_values = dense_fixtures()
    mutant_text = make_json_mutant(include_text)
    sampler = lambda: os.getloadavg()[0]  # noqa: E731

    failures = []
    with tempfile.TemporaryDirectory(prefix="regex-budget-") as directory:
        include = Path(directory) / "installed.sh"
        mutant = Path(directory) / "mutant.sh"
        include.write_text(include_text, encoding="utf-8")
        mutant.write_text(mutant_text, encoding="utf-8")

        # 1. Every inventoried ERE pattern x backtracking fixtures.
        regex_max_ms = 0.0
        for pat in patterns:
            for fname, fval in matrix_values.items():
                ok, statuses, ms = run_case(
                    f"regex:{pat.origin}:{pat.form}:{fname}",
                    sampler,
                    lambda p=pat, v=fval: invoke_regex(shell, p, v),
                )
                regex_max_ms = max(regex_max_ms, ms)
                if not ok:
                    failures.append(f"regex {pat.origin} ({pat.form}) on {fname}: {statuses}")

        # 2. Integrated full-guard routes across both engines.
        for fname, fval in route_values.items():
            expected = "allow" if fname.startswith("near-") else "deny"
            for engine in ("claude", "codex"):
                ok, statuses, _ = run_case(
                    f"route:{engine}:{fname}",
                    sampler,
                    lambda e=engine, ex=expected, v=fval: invoke_route(shell, include, e, ex, v),
                )
                if not ok:
                    failures.append(f"route {engine} on {fname} (want {expected}): {statuses}")

        # 3. Dense-quote full-guard p95 table across both engines.
        dense_rows = []
        for shape in ("single", "double"):
            for engine in ("claude", "codex"):
                for size in DENSE_SIZES:
                    name = f"{shape}-{size}"
                    fval = dense_values[name]
                    limit_ms = dense_limit(size)
                    samples = []
                    row_ok = False
                    last_status = "unknown"
                    for _ in range(MAX_ATTEMPTS):
                        checked_load(sampler)
                        samples = []
                        aborted = False
                        for _ in range(DENSE_SAMPLES):
                            status, ms = invoke_dense_sample(shell, include, engine, fval)
                            if status != "ok":
                                last_status = status
                                aborted = True
                                break
                            samples.append(ms)
                        if not aborted:
                            p95 = percentile95(samples)
                            if p95 <= limit_ms:
                                row_ok = True
                                dense_rows.append((name, engine, round(p95, 1), limit_ms))
                                break
                            last_status = f"p95={p95:.1f}ms>{limit_ms:.1f}ms"
                    if not row_ok:
                        failures.append(f"dense {name} ({engine}): {last_status}")

        # 4. Chunked _gr_json_str watchdog + unchunked scratch mutant kill.
        for label, ch in (("json-quotes-16384", '"'), ("json-backslashes-16384", "\\")):
            payload = ch * 16384
            ok, statuses, ms = run_case(
                label,
                sampler,
                lambda v=payload: invoke_json(shell, include, v, 32770),
            )
            if not ok:
                failures.append(f"{label}: {statuses}")

        mutant_payload = '"' * 16384
        m_ok, m_statuses, _ = run_case(
            "json-mutant-kill",
            sampler,
            lambda: invoke_json(shell, mutant, mutant_payload, 32770),
        )
        if m_ok or m_statuses != ["timeout"] * MAX_ATTEMPTS:
            failures.append(f"json-mutant-kill did not time out on all attempts: ok={m_ok} statuses={m_statuses}")

    summary = {
        "patterns": len(patterns),
        "regex_cases": len(patterns) * len(matrix_values),
        "regex_max_ms": round(regex_max_ms, 1),
        "dense_rows": len(dense_rows),
        "dense_max_p95_ms": max((r[2] for r in dense_rows), default=0.0),
        "mutant": "killed-by-timeout" if not any("mutant" in f for f in failures) else "not-killed",
        "failures": failures,
    }
    print(json.dumps(summary, indent=2))
    return 1 if failures else 0


def self_test():
    patterns, calls, include_text = inventory()
    require(len(patterns) >= 25, f"unexpectedly small pattern inventory: {len(patterns)}")
    require(len(calls) >= 20, f"unexpectedly small emitted call inventory: {len(calls)}")

    # Unreviewed runtime =~ site fails closed.
    bad_runtime = (ROOT / RUNTIME_PATH).read_text(encoding="utf-8") + "\n_gr_extra() {\n  [[ $1 =~ foo ]]\n}\n"
    try:
        check_runtime_sites(bad_runtime)
    except BudgetError:
        pass
    else:
        raise BudgetError("unreviewed runtime =~ site was accepted")

    # Direct =~ inside generated rule functions fails closed.
    try:
        emitted_calls("_gr_destructive_rules() { [[ $1 =~ foo ]]; }")
    except BudgetError:
        pass
    else:
        raise BudgetError("direct =~ in generated rules was accepted")

    # Fixture digests + tamper check.
    routes = route_fixtures()
    dense = dense_fixtures()
    require(len(routes) == 10 and len(dense) == 12, "fixture counts changed")
    with mock.patch.dict(DENSE_HASHES, {"single-1024": "0" * 64}):
        try:
            dense_fixtures()
        except BudgetError:
            pass
        else:
            raise BudgetError("tampered dense digest was accepted")

    # Mutant construction check.
    mutant = make_json_mutant(include_text)
    require(MUTANT_JSON_BRANCH in mutant and CHUNKED_JSON_BRANCH not in mutant, "mutant replacement failed")

    # select_bash returns None on non-Darwin without explicit GUARD_REGEX_BASH3.
    require(select_bash(system="Linux", environ={}) is None, "Linux without GUARD_REGEX_BASH3 must skip")

    # Load guard raises Inconclusive at >= MAX_LOAD.
    for bad in (None, float("nan"), -1.0, MAX_LOAD, MAX_LOAD + 5.0):
        try:
            checked_load(lambda b=bad: b)
        except Inconclusive:
            pass
        else:
            raise BudgetError(f"load {bad!r} was not rejected")

    # Retry semantics: 2 transient timeouts + 1 ok passes; 3 timeouts fails.
    seq = iter([("timeout", 1000.0), ("timeout", 1000.0), ("ok", 5.0)])
    ok, statuses, _ = run_case("mock-retry", lambda: 1.0, lambda: next(seq))
    require(ok and statuses == ["timeout", "timeout", "ok"], f"unexpected retry result: {ok} {statuses}")
    ok, statuses, _ = run_case("mock-fail", lambda: 1.0, lambda: ("timeout", 1000.0))
    require(not ok and statuses == ["timeout"] * MAX_ATTEMPTS, f"unexpected fail result: {ok} {statuses}")

    print(f"self-test OK: patterns={len(patterns)} calls={len(calls)} runtime_sites={len(CORE_SITES)} fixtures={len(routes) + len(dense)}")
    return 0


def main():
    mode = sys.argv[1] if len(sys.argv) == 2 else ""
    try:
        if mode == "--self-test":
            return self_test()
        if mode == "--inventory":
            return report_inventory()
        if mode == "--timed":
            return timed()
        print("usage: guard-regex-budget.py --self-test|--inventory|--timed", file=sys.stderr)
        return 2
    except Inconclusive as exc:
        print(f"INCONCLUSIVE: host load {exc.load!r} >= {MAX_LOAD}", file=sys.stderr)
        return 75
    except BudgetError as exc:
        print(f"guard-regex-budget: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
