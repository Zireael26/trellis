#!/usr/bin/env python3
"""Read explicit first-party workspace member patterns from repository manifests.

Shared by core-rules/skills/process-gate/scripts/check-tests.sh and
scripts/lib/health-checks.sh so both enforce identical workspace membership
classification.

Reads root package.json, pnpm-workspace.yaml, Cargo.toml, and go.work either
from a working directory (--root DIR) or an immutable Git commit
(--git-dir REPO --rev COMMIT).

Prints one workspace pattern per line on stdout.
Exit codes:
  0: all present workspace manifests parsed unambiguously.
  2: at least one manifest could not be read or parsed unambiguously; callers
     must treat workspace membership as uncertain and retain ambiguous suites.
"""

from __future__ import annotations

import argparse
import json
import os
import posixpath
import re
import subprocess
import sys

try:
    import tomllib  # type: ignore[import-not-found]
except ImportError:  # pragma: no cover - Python < 3.11 fallback
    tomllib = None

MANIFESTS = ("package.json", "pnpm-workspace.yaml", "Cargo.toml", "go.work")

_GIT_ENV_STRIP = {
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_COMMON_DIR",
    "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_PREFIX",
    "GIT_IMPLICIT_WORK_TREE",
    "GIT_GRAFT_FILE",
    "GIT_REPLACE_REF_BASE",
    "GIT_SHALLOW_FILE",
    "GIT_CEILING_DIRECTORIES",
    "GIT_DISCOVERY_ACROSS_FILESYSTEM",
    "GIT_NAMESPACE",
}


class UncertainManifest(Exception):
    """Raised when a workspace manifest cannot be parsed unambiguously."""


def _clean_git_env() -> dict[str, str]:
    return {k: v for k, v in os.environ.items() if k not in _GIT_ENV_STRIP}


_MANIFEST_KIND = {
    "package.json": "js",
    "pnpm-workspace.yaml": "js",
    "Cargo.toml": "other",
    "go.work": "other",
}


def _read_from_root(root: str) -> tuple[dict[str, str], bool, bool]:
    files: dict[str, str] = {}
    js_uncertain = False
    other_uncertain = False
    for name in MANIFESTS:
        path = os.path.join(root, name)
        if not os.path.lexists(path):
            continue
        if os.path.islink(path) or not os.path.isfile(path):
            if _MANIFEST_KIND[name] == "js":
                js_uncertain = True
            else:
                other_uncertain = True
            continue
        try:
            with open(path, "rb") as fh:
                files[name] = fh.read().decode("utf-8")
        except (OSError, UnicodeDecodeError):
            if _MANIFEST_KIND[name] == "js":
                js_uncertain = True
            else:
                other_uncertain = True
    return files, js_uncertain, other_uncertain


def _read_from_git(repo: str, rev: str) -> tuple[dict[str, str], bool, bool]:
    files: dict[str, str] = {}
    js_uncertain = False
    other_uncertain = False
    env = _clean_git_env()
    try:
        proc = subprocess.run(
            ["git", "-C", repo, "--literal-pathspecs", "ls-tree", "-z", rev, "--", *MANIFESTS],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            env=env,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return {}, True, True
    if proc.returncode != 0:
        return {}, True, True

    raw = proc.stdout
    for entry in raw.split(b"\0"):
        if not entry:
            continue
        meta, sep, name_b = entry.partition(b"\t")
        if not sep:
            js_uncertain = True
            other_uncertain = True
            continue
        name = name_b.decode("utf-8", errors="surrogateescape")
        if name not in MANIFESTS:
            continue
        kind = _MANIFEST_KIND[name]
        parts = meta.split(b" ")
        if len(parts) != 3:
            if kind == "js":
                js_uncertain = True
            else:
                other_uncertain = True
            continue
        mode, obj_kind, oid = parts
        if obj_kind != b"blob" or mode not in (b"100644", b"100755"):
            if kind == "js":
                js_uncertain = True
            else:
                other_uncertain = True
            continue
        try:
            blob = subprocess.run(
                ["git", "-C", repo, "cat-file", "blob", oid.decode("ascii")],
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                env=env,
                timeout=10,
                check=False,
            )
            if blob.returncode != 0:
                if kind == "js":
                    js_uncertain = True
                else:
                    other_uncertain = True
                continue
            files[name] = blob.stdout.decode("utf-8")
        except (OSError, subprocess.SubprocessError, UnicodeDecodeError):
            if kind == "js":
                js_uncertain = True
            else:
                other_uncertain = True
    return files, js_uncertain, other_uncertain


def _parse_package_json(text: str) -> list[str]:
    try:
        data = json.loads(text)
    except ValueError as exc:
        raise UncertainManifest("invalid package.json") from exc
    if not isinstance(data, dict):
        raise UncertainManifest("package.json root is not an object")
    if "workspaces" not in data or data["workspaces"] is None:
        return []
    ws = data["workspaces"]
    if isinstance(ws, list):
        if not all(isinstance(x, str) for x in ws):
            raise UncertainManifest("non-string entry in package.json workspaces")
        return list(ws)
    if isinstance(ws, dict):
        pkgs = ws.get("packages")
        if pkgs is None:
            return []
        if isinstance(pkgs, list) and all(isinstance(x, str) for x in pkgs):
            return list(pkgs)
        raise UncertainManifest("unsupported package.json workspaces.packages")
    raise UncertainManifest("unsupported package.json workspaces type")


def _parse_yaml_single_quoted(text: str, pos: int) -> tuple[str, int]:
    assert text[pos] == "'"
    i = pos + 1
    out: list[str] = []
    n = len(text)
    while i < n:
        ch = text[i]
        if ch == "'":
            if i + 1 < n and text[i + 1] == "'":
                out.append("'")
                i += 2
                continue
            return "".join(out), i + 1
        if ch in ("\n", "\r"):
            raise UncertainManifest("multiline single-quoted YAML scalar")
        out.append(ch)
        i += 1
    raise UncertainManifest("unclosed single-quoted YAML scalar")


def _parse_yaml_double_quoted(text: str, pos: int) -> tuple[str, int]:
    assert text[pos] == '"'
    i = pos + 1
    out: list[str] = []
    n = len(text)
    escapes = {
        '"': '"',
        "\\": "\\",
        "/": "/",
        "b": "\b",
        "f": "\f",
        "n": "\n",
        "r": "\r",
        "t": "\t",
        "0": "\0",
        " ": " ",
    }
    while i < n:
        ch = text[i]
        if ch == '"':
            return "".join(out), i + 1
        if ch == "\\":
            if i + 1 >= n:
                raise UncertainManifest("dangling backslash in double-quoted YAML scalar")
            nxt = text[i + 1]
            if nxt in escapes:
                out.append(escapes[nxt])
                i += 2
            elif nxt == "u" and i + 6 <= n:
                hex_part = text[i + 2 : i + 6]
                try:
                    out.append(chr(int(hex_part, 16)))
                except ValueError as exc:
                    raise UncertainManifest("invalid unicode escape") from exc
                i += 6
            else:
                raise UncertainManifest("unsupported escape in double-quoted YAML scalar")
            continue
        if ch in ("\n", "\r"):
            raise UncertainManifest("multiline double-quoted YAML scalar")
        out.append(ch)
        i += 1
    raise UncertainManifest("unclosed double-quoted YAML scalar")


def _strip_yaml_trailing_comment_and_ws(rest: str) -> str:
    """Verify only whitespace or a # comment remains after a YAML token."""
    s = rest.lstrip(" \t")
    if not s or s.startswith("#"):
        return ""
    raise UncertainManifest("unexpected trailing content after YAML scalar")


def _parse_yaml_scalar_line(raw_val: str) -> str:
    s = raw_val.lstrip(" \t")
    if not s or s.startswith("#"):
        raise UncertainManifest("empty YAML sequence item")
    if s[0] == "'":
        val, end = _parse_yaml_single_quoted(s, 0)
        _strip_yaml_trailing_comment_and_ws(s[end:])
        return val
    if s[0] == '"':
        val, end = _parse_yaml_double_quoted(s, 0)
        _strip_yaml_trailing_comment_and_ws(s[end:])
        return val
    if s[0] in ("&", "*", "!", "%", "@", "`", "|", ">", "[", "]", "{", "}", "?"):
        raise UncertainManifest("unsupported YAML node indicator")
    # Strip inline comment (in YAML '#' starts a comment only after whitespace).
    m = re.search(r"[ \t]#", s)
    if m:
        s = s[: m.start()]
    s = s.rstrip(" \t")
    if not s:
        raise UncertainManifest("empty plain YAML scalar")
    if ": " in s or s.endswith(":"):
        raise UncertainManifest("nested mapping inside YAML sequence item")
    return s


def _parse_yaml_flow_sequence(text: str, pos: int) -> tuple[list[str], int]:
    """Parse a YAML flow sequence starting at '[' in text[pos]."""
    assert text[pos] == "["
    i = pos + 1
    n = len(text)
    items: list[str] = []
    expect_item_or_end = True

    def skip_ws_and_comments(idx: int) -> int:
        while idx < n:
            if text[idx] in (" ", "\t", "\n", "\r"):
                idx += 1
            elif text[idx] == "#":
                nl = text.find("\n", idx)
                if nl == -1:
                    return n
                idx = nl + 1
            else:
                break
        return idx

    while True:
        i = skip_ws_and_comments(i)
        if i >= n:
            raise UncertainManifest("unclosed YAML flow sequence")
        ch = text[i]
        if ch == "]":
            return items, i + 1
        if not expect_item_or_end:
            if ch == ",":
                i += 1
                expect_item_or_end = True
                continue
            raise UncertainManifest("expected ',' or ']' in YAML flow sequence")

        if ch == ",":
            raise UncertainManifest("empty element in YAML flow sequence")
        if ch == "'":
            val, i = _parse_yaml_single_quoted(text, i)
            items.append(val)
            expect_item_or_end = False
            continue
        if ch == '"':
            val, i = _parse_yaml_double_quoted(text, i)
            items.append(val)
            expect_item_or_end = False
            continue
        if ch in ("&", "*", "!", "%", "@", "`", "[", "{", "}", "?"):
            raise UncertainManifest("unsupported token in YAML flow sequence")

        # Plain flow scalar: stops at ',', ']', newline, or whitespace + '#'.
        start = i
        while i < n:
            c = text[i]
            if c in (",", "]", "\n", "\r"):
                break
            if c in ("[", "{", "}"):
                raise UncertainManifest("nested structure in YAML flow sequence")
            if c == "#" and i > start and text[i - 1] in (" ", "\t"):
                break
            i += 1
        val = text[start:i].strip(" \t")
        if not val or ": " in val or val.endswith(":"):
            raise UncertainManifest("invalid plain scalar in YAML flow sequence")
        items.append(val)
        expect_item_or_end = False


def _parse_pnpm_workspace_yaml(text: str) -> list[str]:
    if text.startswith("\ufeff"):
        text = text[1:]
    text = text.replace("\r\n", "\n").replace("\r", "\n")
    lines = text.split("\n")
    offsets: list[int] = []
    cur = 0
    for line in lines:
        offsets.append(cur)
        cur += len(line) + 1

    saw_doc_start = False
    saw_doc_end = False
    saw_packages = False
    saw_other_root_key = False
    root_indent: int | None = None
    patterns: list[str] = []

    idx = 0
    num_lines = len(lines)
    while idx < num_lines:
        raw = lines[idx]
        stripped = raw.strip(" \t")
        if not stripped or stripped.startswith("#"):
            idx += 1
            continue
        if raw.startswith("---") and (len(raw) == 3 or raw[3] in (" ", "\t")):
            if saw_doc_start or root_indent is not None or saw_packages or saw_other_root_key:
                raise UncertainManifest("multiple YAML documents in pnpm-workspace.yaml")
            saw_doc_start = True
            after_doc = raw[3:].lstrip(" \t")
            if after_doc and not after_doc.startswith("#"):
                raise UncertainManifest("unsupported content on YAML document start line")
            idx += 1
            continue
        if raw.startswith("...") and (len(raw) == 3 or raw[3] in (" ", "\t")):
            _strip_yaml_trailing_comment_and_ws(raw[3:])
            saw_doc_end = True
            idx += 1
            continue
        if saw_doc_end:
            raise UncertainManifest("content after YAML document end marker")

        leading_ws = raw[: len(raw) - len(raw.lstrip(" \t"))]
        if "\t" in leading_ws:
            raise UncertainManifest("tab indentation in pnpm-workspace.yaml")
        indent = len(leading_ws)
        content = raw[indent:]

        if root_indent is None:
            if content[0:1] in ("{", "[", "&", "*", "!", "%", "?", "-", "|", ">"):
                raise UncertainManifest("unsupported root construct in pnpm-workspace.yaml")
            root_indent = indent
        elif indent < root_indent:
            raise UncertainManifest("outdented content before root indentation in pnpm-workspace.yaml")
        elif indent > root_indent:
            if not saw_other_root_key:
                raise UncertainManifest("unexpected indented content in pnpm-workspace.yaml")
            idx += 1
            continue

        if content[0:1] in ("{", "[", "&", "*", "!", "%", "?", "-", "|", ">"):
            raise UncertainManifest("unsupported root mapping line in pnpm-workspace.yaml")
        if re.match(r"^<<[ \t]*:", content):
            raise UncertainManifest("YAML merge key in pnpm-workspace.yaml")

        # Parse root mapping key cleanly, decoding quoted keys (including escapes
        # like "pack\u0061ges") before comparing against "packages".
        if content[0] == '"':
            key_name, key_end = _parse_yaml_double_quoted(content, 0)
            after_key = content[key_end:]
            colon_m = re.match(r"^[ \t]*:(.*)$", after_key)
            if not colon_m:
                raise UncertainManifest("expected ':' after double-quoted root key in pnpm-workspace.yaml")
            after_colon = colon_m.group(1)
            colon_col = indent + key_end + after_key.index(":")
        elif content[0] == "'":
            key_name, key_end = _parse_yaml_single_quoted(content, 0)
            after_key = content[key_end:]
            colon_m = re.match(r"^[ \t]*:(.*)$", after_key)
            if not colon_m:
                raise UncertainManifest("expected ':' after single-quoted root key in pnpm-workspace.yaml")
            after_colon = colon_m.group(1)
            colon_col = indent + key_end + after_key.index(":")
        else:
            key_m = re.match(r"^([^:#\s][^:#]*?)[ \t]*:(.*)$", content)
            if not key_m:
                raise UncertainManifest("unrecognized root line in pnpm-workspace.yaml")
            key_name = key_m.group(1).rstrip(" \t")
            after_colon = key_m.group(2)
            if after_colon and after_colon[0] not in (" ", "\t"):
                raise UncertainManifest("missing whitespace after ':' in pnpm-workspace.yaml")
            if "\\" in key_name:
                raise UncertainManifest("escaped plain root key in pnpm-workspace.yaml")
            colon_col = indent + content.index(":")

        if key_name != "packages":
            saw_other_root_key = True
            idx += 1
            continue

        if saw_packages:
            raise UncertainManifest("duplicate packages key in pnpm-workspace.yaml")
        saw_packages = True

        rest = after_colon.lstrip(" \t")
        if rest and not rest.startswith("#"):
            if rest.startswith("["):
                bracket_col = colon_col + 1 + (len(after_colon) - len(rest))
                flow_items, end_pos = _parse_yaml_flow_sequence(text, offsets[idx] + bracket_col)
                # Find line containing end_pos and verify trailing text is comment/ws.
                end_line_idx = idx
                while end_line_idx + 1 < num_lines and offsets[end_line_idx + 1] <= end_pos:
                    end_line_idx += 1
                tail = text[end_pos : offsets[end_line_idx] + len(lines[end_line_idx])]
                _strip_yaml_trailing_comment_and_ws(tail)
                patterns.extend(flow_items)
                idx = end_line_idx + 1
                continue
            # Check for explicit null / ~.
            m_comment = re.search(r"[ \t]#", rest)
            scalar = (rest[: m_comment.start()] if m_comment else rest).rstrip(" \t")
            if scalar in ("null", "~"):
                idx += 1
                continue
            raise UncertainManifest("unsupported inline value for packages in pnpm-workspace.yaml")

        # No inline value: inspect subsequent lines for block sequence or next-line flow sequence.
        idx += 1
        seq_indent: int | None = None
        while idx < num_lines:
            nxt = lines[idx]
            nxt_stripped = nxt.strip(" \t")
            if not nxt_stripped or nxt_stripped.startswith("#"):
                idx += 1
                continue
            if (nxt.startswith("---") or nxt.startswith("...")) and (len(nxt) == 3 or nxt[3] in (" ", "\t")):
                break
            nxt_leading_ws = nxt[: len(nxt) - len(nxt.lstrip(" \t"))]
            if "\t" in nxt_leading_ws:
                raise UncertainManifest("tab indentation in pnpm-workspace.yaml")
            nxt_indent = len(nxt_leading_ws)

            if nxt_indent < root_indent:
                raise UncertainManifest("outdented line under packages in pnpm-workspace.yaml")

            if seq_indent is None:
                if nxt_stripped.startswith("["):
                    flow_items, end_pos = _parse_yaml_flow_sequence(text, offsets[idx] + nxt_indent)
                    end_line_idx = idx
                    while end_line_idx + 1 < num_lines and offsets[end_line_idx + 1] <= end_pos:
                        end_line_idx += 1
                    tail = text[end_pos : offsets[end_line_idx] + len(lines[end_line_idx])]
                    _strip_yaml_trailing_comment_and_ws(tail)
                    patterns.extend(flow_items)
                    idx = end_line_idx + 1
                    break
                if re.match(r"^-(?:[ \t]|$)", nxt_stripped):
                    seq_indent = nxt_indent
                elif nxt_indent == root_indent:
                    # Empty/null packages followed by another sibling root key.
                    break
                else:
                    raise UncertainManifest("unexpected indented value under packages:")

            if nxt_indent < seq_indent:
                if nxt_indent == root_indent:
                    break
                raise UncertainManifest("misaligned outdent under packages:")
            if nxt_indent > seq_indent:
                raise UncertainManifest("multiline or nested block item under packages:")
            if not re.match(r"^-(?:[ \t]|$)", nxt_stripped):
                if nxt_indent == root_indent:
                    break
                raise UncertainManifest("unexpected non-sequence line under packages:")
            if nxt_stripped == "-":
                raise UncertainManifest("nested block value under packages sequence item")
            patterns.append(_parse_yaml_scalar_line(nxt_stripped[1:]))
            idx += 1

    return patterns


def _parse_cargo_toml(text: str) -> list[str]:
    if tomllib is None:
        raise UncertainManifest("tomllib unavailable for Cargo.toml")
    try:
        data = tomllib.loads(text)
    except Exception as exc:
        raise UncertainManifest("invalid Cargo.toml") from exc
    ws = data.get("workspace")
    if ws is None:
        return []
    if not isinstance(ws, dict):
        raise UncertainManifest("Cargo.toml workspace is not a table")
    members = ws.get("members")
    if members is None:
        return []
    if isinstance(members, list) and all(isinstance(x, str) for x in members):
        return list(members)
    raise UncertainManifest("unsupported Cargo.toml workspace.members")


def _strip_go_line_comment(raw: str) -> str:
    """Strip // comments outside Go string literals; fail closed on /* or escapes."""
    in_dq = False
    in_raw = False
    i = 0
    n = len(raw)
    while i < n:
        ch = raw[i]
        if in_dq:
            if ch == "\\":
                raise UncertainManifest("escaped character in go.work string")
            if ch == '"':
                in_dq = False
        elif in_raw:
            if ch == "`":
                in_raw = False
        else:
            if ch == '"':
                in_dq = True
            elif ch == "`":
                in_raw = True
            elif ch == "/" and i + 1 < n:
                nxt = raw[i + 1]
                if nxt == "/":
                    return raw[:i]
                if nxt == "*":
                    raise UncertainManifest("block comment in go.work")
        i += 1
    if in_dq or in_raw:
        raise UncertainManifest("unclosed string literal in go.work")
    return raw


def _parse_go_work_path_token(tok: str) -> str:
    s = tok.strip(" \t")
    if not s:
        raise UncertainManifest("empty use path in go.work")
    if s[0] == '"':
        if len(s) < 2 or s[-1] != '"' or '"' in s[1:-1]:
            raise UncertainManifest("malformed quoted path in go.work")
        return s[1:-1]
    if s[0] == "`":
        if len(s) < 2 or s[-1] != "`" or "`" in s[1:-1]:
            raise UncertainManifest("malformed raw path in go.work")
        return s[1:-1]
    if any(ch in s for ch in (" ", "\t", '"', "`", "'")):
        raise UncertainManifest("unexpected token in go.work use entry")
    return s


def _parse_go_work(text: str) -> list[str]:
    if text.startswith("\ufeff"):
        text = text[1:]
    text = text.replace("\r\n", "\n")
    if "\r" in text:
        raise UncertainManifest("bare CR in go.work")
    out: list[str] = []
    in_use = False
    for raw in text.split("\n"):
        s = _strip_go_line_comment(raw).strip(" \t")
        if not s:
            continue
        if in_use:
            if s == ")":
                in_use = False
                continue
            out.append(_parse_go_work_path_token(s))
            continue
        if re.match(r"^use[ \t]*\($", s):
            in_use = True
            continue
        if re.match(r"^use[ \t]+\S", s):
            rest = re.sub(r"^use[ \t]+", "", s).strip(" \t")
            if rest.startswith("("):
                if rest.endswith(")"):
                    inner = rest[1:-1].strip(" \t")
                    if inner:
                        out.append(_parse_go_work_path_token(inner))
                else:
                    in_use = True
                    inner = rest[1:].strip(" \t")
                    if inner:
                        out.append(_parse_go_work_path_token(inner))
            else:
                out.append(_parse_go_work_path_token(rest))
    if in_use:
        raise UncertainManifest("unclosed use block in go.work")
    return out


_MAX_BRACE_EXPANSIONS = 64


def _expand_braces(pattern: str) -> list[str]:
    """Expand comma-separated brace alternatives into plain glob patterns.

    Raises UncertainManifest on unbalanced braces, ranges ({1..5}), extglobs,
    backslashes, bracket syntax ([...]), question marks (?), wildcards inside
    brace alternatives, or expansion blowups so callers treat them conservatively.
    """
    if (
        "\\" in pattern
        or "(" in pattern
        or ")" in pattern
        or "[" in pattern
        or "]" in pattern
        or "?" in pattern
        or '"' in pattern
        or "'" in pattern
        or "|" in pattern
        or "`" in pattern
        or "$" in pattern
    ):
        raise UncertainManifest("unsupported glob syntax in workspace pattern")
    if "{" not in pattern and "}" not in pattern:
        return [pattern]

    # Find the first '{' and its matching '}' while tracking nesting depth.
    start = pattern.find("{")
    close_before = pattern.find("}")
    if start == -1 or (close_before != -1 and close_before < start):
        raise UncertainManifest("unbalanced braces in workspace pattern")

    depth = 0
    end = -1
    parts: list[str] = []
    part_start = start + 1
    for i in range(start, len(pattern)):
        ch = pattern[i]
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth < 0:
                raise UncertainManifest("unbalanced braces in workspace pattern")
            if depth == 0:
                parts.append(pattern[part_start:i])
                end = i
                break
        elif ch == "," and depth == 1:
            parts.append(pattern[part_start:i])
            part_start = i + 1

    if end == -1 or len(parts) < 2:
        raise UncertainManifest("unsupported brace expression in workspace pattern")

    prefix = pattern[:start]
    suffix = pattern[end + 1 :]
    # Expand only whole-segment plain literal alternatives (e.g. `vendor/{a,b}` or
    # `{packages,vendor}/*`): prefix must be empty or end with '/', suffix must be
    # empty or start with '/', and every alternative must match the strict ASCII
    # literal identifier subset without '..' or leading '.'. Any other brace
    # syntax (alternation `|`, quotes `"..."`, ranges `{a..z,b}`, wildcards,
    # empty alternatives, nested braces) fails closed as uncertain.
    if (prefix and not prefix.endswith("/")) or (suffix and not suffix.startswith("/")):
        raise UncertainManifest("non-segment brace expression in workspace pattern")
    for part in parts:
        if ".." in part or not re.fullmatch(r"[A-Za-z0-9_@+-][A-Za-z0-9_.@+-]*", part):
            raise UncertainManifest("unsupported brace alternative in workspace pattern")

    suffix_expanded = _expand_braces(suffix)
    out: list[str] = []
    for part in parts:
        for tail in suffix_expanded:
            out.append(prefix + part + tail)
            if len(out) > _MAX_BRACE_EXPANSIONS:
                raise UncertainManifest("workspace brace expansion limit exceeded")
    return out


def _normalize_workspace_glob(body: str, *, is_neg: bool = False) -> list[str]:
    """Normalize redundant separators / dot segments and zero-depth trailing /**.

    In pnpm / npm workspace matching, `vendor/portal/**` matches both the
    direct package `vendor/portal` (zero intermediate directories) and nested
    packages under `vendor/portal/...`. Emitting both forms keeps downstream
    segment matchers exact without changing approved exclusion glob semantics.
    For negative patterns, reject terminal/internal dot segments, trailing or
    duplicate separators so normalization can never broaden an exclusion.
    """
    if body.startswith("/"):
        raise UncertainManifest("absolute workspace pattern")
    raw_segs = body.split("/")
    if is_neg:
        if body.endswith("/") or "//" in body or "." in raw_segs or ".." in raw_segs:
            raise UncertainManifest("ambiguous negative workspace pattern")
    segs: list[str] = []
    for seg in raw_segs:
        if seg == "" or seg == ".":
            continue
        if seg == "..":
            raise UncertainManifest("parent traversal in workspace pattern")
        segs.append(seg)
    if not segs:
        return []
    # Collapse consecutive '**' segments.
    collapsed: list[str] = []
    for seg in segs:
        if seg == "**" and collapsed and collapsed[-1] == "**":
            continue
        collapsed.append(seg)
    norm = "/".join(collapsed)
    if norm.startswith("!"):
        raise UncertainManifest("normalized workspace pattern begins with '!'")
    if len(collapsed) >= 2 and collapsed[-1] == "**":
        base = "/".join(collapsed[:-1])
        return [base, norm]
    return [norm]


def _expand_workspace_pattern(pat: str, *, manifest_kind: str) -> list[str]:
    if not pat:
        return []
    # Preserve decoded string contents: edge whitespace is meaningful in JSON/YAML/Go
    # and cannot be safely stripped without changing match or negation targets.
    if pat != pat.strip():
        raise UncertainManifest("leading or trailing whitespace in workspace entry")
    if manifest_kind == "go.work":
        # Go `use` paths are literal directories, never globs, negations, or brace expressions.
        if any(ch in pat for ch in ("!", "*", "?", "[", "]", "{", "}", "(", ")", "\\")):
            raise UncertainManifest("shell/glob metacharacter in go.work literal path")
        return _normalize_workspace_glob(pat, is_neg=False)
    if manifest_kind == "Cargo.toml":
        # Cargo workspace.members uses Rust glob (which matches leading dots on wildcards,
        # unlike JS dot:false). Keep exact literal paths certain and fail closed on wildcards
        # or unsupported syntax.
        if any(ch in pat for ch in ("!", "*", "?", "[", "]", "{", "}", "(", ")", "\\")):
            raise UncertainManifest("wildcard or unsupported syntax in Cargo.toml workspace.members")
        return _normalize_workspace_glob(pat, is_neg=False)
    if pat.startswith("!!"):
        raise UncertainManifest("repeated negation prefix in workspace pattern")
    neg = pat.startswith("!")
    body = pat[1:] if neg else pat
    if not body:
        return []
    if "!" in body:
        raise UncertainManifest("embedded '!' in workspace pattern")
    if body != body.strip():
        raise UncertainManifest("whitespace after negation prefix in workspace pattern")
    expanded = _expand_braces(body)
    out: list[str] = []
    for item in expanded:
        for norm in _normalize_workspace_glob(item, is_neg=neg):
            out.append(("!" + norm) if neg else norm)
    return out


def load_patterns_detailed(
    files: dict[str, str],
    initial_js_uncertain: bool,
    initial_other_uncertain: bool,
    *,
    tagged: bool = False,
) -> tuple[list[str], bool, bool]:
    patterns: list[str] = []
    js_uncertain = initial_js_uncertain
    other_uncertain = initial_other_uncertain
    parsers = (
        ("package.json", "js", _parse_package_json),
        ("pnpm-workspace.yaml", "js", _parse_pnpm_workspace_yaml),
        ("Cargo.toml", "other", _parse_cargo_toml),
        ("go.work", "other", _parse_go_work),
    )
    nonempty_manifests = 0
    any_neg_manifest = False
    for name, kind, parser in parsers:
        if name not in files:
            continue
        try:
            parsed = parser(files[name])
        except UncertainManifest:
            if kind == "js":
                js_uncertain = True
            else:
                other_uncertain = True
            continue
        manifest_has_entry = False
        seen_neg_in_manifest = False
        for pat in parsed:
            if "\n" in pat or "\r" in pat or "\0" in pat:
                if kind == "js":
                    js_uncertain = True
                else:
                    other_uncertain = True
                continue
            if not pat:
                continue
            manifest_has_entry = True
            if pat != pat.strip():
                if kind == "js":
                    js_uncertain = True
                else:
                    other_uncertain = True
                continue
            if kind == "js":
                if pat.startswith("!!"):
                    js_uncertain = True
                    continue
                is_neg = pat.startswith("!")
                if is_neg:
                    seen_neg_in_manifest = True
                    any_neg_manifest = True
                elif seen_neg_in_manifest:
                    # Positive pattern after a negation behaves differently across
                    # npm vs pnpm/shell orderings; fail closed as uncertain.
                    js_uncertain = True
                    continue
            try:
                expanded = _expand_workspace_pattern(pat, manifest_kind=name)
            except UncertainManifest:
                if kind == "js":
                    js_uncertain = True
                else:
                    other_uncertain = True
                continue
            if tagged:
                patterns.extend(f"{kind}\t{item}" for item in expanded)
            else:
                patterns.extend(expanded)
        if manifest_has_entry:
            nonempty_manifests += 1
    if any_neg_manifest and nonempty_manifests > 1:
        # Cross-manifest negation can only come from JS manifests (which ignore
        # node_modules), so mark js_uncertain without tainting valid Go/Cargo reads.
        js_uncertain = True
    if tagged:
        if js_uncertain:
            patterns.append("meta\tuncertain:js")
        if other_uncertain:
            patterns.append("meta\tuncertain:other")
    return patterns, js_uncertain, other_uncertain


def load_patterns(
    files: dict[str, str], initial_uncertain: bool, *, tagged: bool = False
) -> tuple[list[str], bool]:
    patterns, js_unc, other_unc = load_patterns_detailed(
        files, initial_uncertain, initial_uncertain, tagged=tagged
    )
    return patterns, (js_unc or other_unc)


def _read_single_from_root(root: str, relpath: str) -> tuple[str, str | None]:
    """Return ('absent', None), ('error', None), or ('ok', text)."""
    path = os.path.join(root, relpath)
    if not os.path.lexists(path):
        return ("absent", None)
    if os.path.islink(path) or not os.path.isfile(path):
        return ("error", None)
    try:
        with open(path, "rb") as fh:
            return ("ok", fh.read().decode("utf-8"))
    except (OSError, UnicodeDecodeError):
        return ("error", None)


def _read_single_from_git(repo: str, rev: str, relpath: str) -> tuple[str, str | None]:
    """Return ('absent', None), ('error', None), or ('ok', text)."""
    env = _clean_git_env()
    try:
        proc = subprocess.run(
            ["git", "-C", repo, "--literal-pathspecs", "ls-tree", "-z", rev, "--", relpath],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            env=env,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return ("error", None)
    if proc.returncode != 0:
        return ("error", None)
    if not proc.stdout:
        return ("absent", None)
    for entry in proc.stdout.split(b"\0"):
        if not entry:
            continue
        meta, sep, name_b = entry.partition(b"\t")
        if not sep:
            return ("error", None)
        if name_b.decode("utf-8", errors="surrogateescape") != relpath:
            continue
        parts = meta.split(b" ")
        if len(parts) != 3:
            return ("error", None)
        mode, kind, oid = parts
        if kind != b"blob" or mode not in (b"100644", b"100755"):
            return ("error", None)
        try:
            blob = subprocess.run(
                ["git", "-C", repo, "cat-file", "blob", oid.decode("ascii")],
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                env=env,
                timeout=10,
                check=False,
            )
            if blob.returncode != 0:
                return ("error", None)
            return ("ok", blob.stdout.decode("utf-8"))
        except (OSError, subprocess.SubprocessError, UnicodeDecodeError):
            return ("error", None)
    return ("absent", None)


def _cargo_dir_covers_relpath(raw_dir: str, rel_under_prefix: str) -> bool:
    # Preserve exact whitespace inside parsed directory strings (do not strip):
    # "vendor " is a different path from "vendor".
    if not raw_dir or "\\" in raw_dir or raw_dir.startswith("/"):
        return False
    if any(ord(c) < 0x20 or ord(c) == 0x7F for c in raw_dir):
        return False
    norm = posixpath.normpath(raw_dir)
    if norm in (".", "..") or norm.startswith("../"):
        return False
    return rel_under_prefix == norm or rel_under_prefix.startswith(norm + "/")


def _cargo_config_vendors_relpath(text: str, rel_under_prefix: str) -> bool:
    if tomllib is None:
        # Fail closed when stdlib tomllib (Python 3.11+) is unavailable:
        # never exclude a nested vendor suite without an authoritative TOML parser.
        return False
    try:
        data = tomllib.loads(text)
    except Exception:
        return False
    if not isinstance(data, dict):
        return False
    sources = data.get("source")
    if not isinstance(sources, dict):
        return False
    for src_val in sources.values():
        if not isinstance(src_val, dict):
            continue
        directory = src_val.get("directory")
        if isinstance(directory, str) and _cargo_dir_covers_relpath(directory, rel_under_prefix):
            return True
    return False


def _is_cargo_vendored_path(
    *,
    root: str | None,
    git_dir: str | None,
    rev: str | None,
    candidate_path: str,
    cargo_prefix: str | None = None,
) -> bool:
    if cargo_prefix == ".":
        if not candidate_path or candidate_path.startswith("/") or ".." in candidate_path.split("/"):
            return False
        rel_under_prefix = candidate_path
        manifest_rel = "Cargo.toml"
        cfg_names = (".cargo/config", ".cargo/config.toml")
    else:
        if cargo_prefix is not None:
            prefix = cargo_prefix
            while prefix.startswith("./"):
                prefix = prefix[2:]
            prefix = prefix.rstrip("/")
            if not prefix:
                return False
            marker = f"{prefix}/"
            if not candidate_path.startswith(marker):
                return False
            rel_under_prefix = candidate_path[len(marker):]
            if not rel_under_prefix:
                return False
        else:
            if "/vendor/" not in candidate_path:
                return False
            prefix, after = candidate_path.split("/vendor/", 1)
            if not prefix or not after:
                return False
            rel_under_prefix = "vendor/" + after
        manifest_rel = f"{prefix}/Cargo.toml"
        cfg_names = (f"{prefix}/.cargo/config", f"{prefix}/.cargo/config.toml")

    def read_rel(rel: str) -> tuple[str, str | None]:
        if root is not None:
            return _read_single_from_root(root, rel)
        assert git_dir is not None and rev is not None
        return _read_single_from_git(git_dir, rev, rel)

    manifest_state, _ = read_rel(manifest_rel)
    if manifest_state != "ok":
        return False

    # Cargo precedence: extensionless `.cargo/config` takes precedence over
    # `.cargo/config.toml` when both exist. Distinguish absence from error:
    # if `.cargo/config` exists (even if unreadable or non-vendoring), never
    # fall through to `.cargo/config.toml`.
    for cfg_name in cfg_names:
        cfg_state, cfg_text = read_rel(cfg_name)
        if cfg_state == "absent":
            continue
        if cfg_state != "ok" or cfg_text is None:
            return False
        return _cargo_config_vendors_relpath(cfg_text, rel_under_prefix)
    return False


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description="Extract workspace member patterns.")
    ap.add_argument("--root", help="Inspect workspace manifests in a filesystem directory.")
    ap.add_argument("--git-dir", help="Inspect workspace manifests in a Git repository.")
    ap.add_argument("--rev", help="Git commit/tree revision to inspect with --git-dir.")
    ap.add_argument(
        "--tagged",
        action="store_true",
        help="Prefix each emitted workspace pattern with '<kind>\\t' (js or other).",
    )
    ap.add_argument(
        "--cargo-vendor-path",
        help="Exit 0 iff <prefix>/.cargo/config(.toml) declares a Cargo source directory covering this nested vendor path.",
    )
    ap.add_argument(
        "--cargo-prefix",
        help="Optional specific <prefix> directory preceding /vendor/ to evaluate with --cargo-vendor-path.",
    )
    args = ap.parse_args(argv)

    if args.cargo_vendor_path:
        if not (args.root or (args.git_dir and args.rev)):
            return 1
        ok = _is_cargo_vendored_path(
            root=args.root,
            git_dir=args.git_dir,
            rev=args.rev,
            candidate_path=args.cargo_vendor_path,
            cargo_prefix=args.cargo_prefix,
        )
        return 0 if ok else 1

    if args.root:
        files, js_uncertain, other_uncertain = _read_from_root(args.root)
    elif args.git_dir and args.rev:
        files, js_uncertain, other_uncertain = _read_from_git(args.git_dir, args.rev)
    else:
        return 2

    patterns, js_uncertain, other_uncertain = load_patterns_detailed(
        files, js_uncertain, other_uncertain, tagged=args.tagged
    )
    for pat in patterns:
        sys.stdout.write(pat + "\n")
    return 2 if (js_uncertain or other_uncertain) else 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
