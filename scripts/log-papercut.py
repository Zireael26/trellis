#!/usr/bin/env python3
"""Append one sanitized papercut JSON object from stdin to private Trellis state."""

import argparse
import datetime as dt
import json
import os
import re
import stat
import sys
from pathlib import Path

FIELDS = ('project', 'skill_or_hook', 'tried', 'expected', 'actual', 'suggested_fix')
REDACTIONS = (
    re.compile(r'-----BEGIN [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----.*?(?:-----END [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----|\Z)', re.S),
    re.compile(r'(?i)\bBearer\s+[^\s,;"\']+'),
    re.compile(r'://[^\s/@]+:[^\s/@]+@'),
    re.compile(r'\b(?:A(?:KIA|SIA)[A-Z0-9]{16}|gh[pousr]_[\w]{20,}|github_pat_[\w]{20,}|'
               r'sk[-_][\w-]{16,}|xox[baprs]-[\w-]{10,}|eyJ[\w-]+\.[\w-]+\.[\w-]+)'),
    re.compile(r'''(?ix)\b[\w-]*(?:password|passwd|secret|token|api[_-]?key|access[_-]?key|authorization)[\w-]*
                   ["']?\s*[:=]\s*(?:"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|[^\s"',;]+)'''),
)


def redact(value):
    for pattern in REDACTIONS:
        value = pattern.sub('[REDACTED]', value)
    return value


def make_row(payload):
    if not isinstance(payload, dict) or set(payload) != set(FIELDS):
        raise ValueError('expected exactly: ' + ', '.join(FIELDS))
    row = {'ts': dt.datetime.now(dt.timezone.utc).isoformat(timespec='seconds')}
    for key in FIELDS:
        value = payload[key]
        if not isinstance(value, str) or not value.strip() or len(value) > 2000 or '\x00' in value:
            raise ValueError(f'{key} must be nonblank text (1–2000 characters, no NUL)')
        row[key] = redact(value.strip())
    return (json.dumps(row, ensure_ascii=True) + '\n').encode('ascii')


def append(home, row):
    if not home.is_absolute():
        raise ValueError('TRELLIS_HOME must be an absolute path to an existing private directory')
    directory = os.open(home, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        status = os.fstat(directory)
        if status.st_uid != os.getuid() or status.st_mode & 0o022:
            raise ValueError('TRELLIS_HOME must be owned by you and not writable by group or others')
        fd = os.open('papercuts.jsonl', os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW | os.O_NONBLOCK,
                     0o600, dir_fd=directory)
        try:
            status = os.fstat(fd)
            if not stat.S_ISREG(status.st_mode) or status.st_uid != os.getuid() or status.st_nlink != 1:
                raise ValueError('papercuts.jsonl must be an owned regular file with one link')
            os.fchmod(fd, 0o600)
            if os.write(fd, row) != len(row):
                raise OSError('short append to papercuts.jsonl')
        finally:
            os.close(fd)
    finally:
        os.close(directory)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.parse_args()
    home = os.environ.get('TRELLIS_HOME')
    try:
        raw = sys.stdin.buffer.read(65537)
        if len(raw) > 65536:
            raise ValueError('input exceeds 64 KiB')
        row = make_row(json.loads(raw))
        append(Path(home) if home else Path.home() / '.trellis', row)
    except (UnicodeError, json.JSONDecodeError):
        parser.exit(1, 'log-papercut: invalid UTF-8 JSON\n')
    except (ValueError, OSError) as error:
        parser.exit(1, f'log-papercut: {error}\n')


if __name__ == '__main__':
    main()
