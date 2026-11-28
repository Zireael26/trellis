#!/usr/bin/env python3
"""Count the Trellis-visible portion of a root launch, not the provider prompt."""

import argparse
import json
import re
import shutil
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
HARNESSES = ('claude', 'codex', 'pi', 'agy')
UNKNOWN = [
    'Host-private system prompt, tool schemas, serialization and tokenizer',
    'Dynamic hook/extension context, external imports, plugins and resources outside the measured launch inventory',
    'Conditional or explicitly invoked rule/skill/command bodies are not turn-1 discovery metadata',
]


def materialize(project, home, root=ROOT, overlay=None, project_rules=True):
    """Materialize manifest links over the real files (no release install or hooks)."""
    runtime = project / '.trellis/runtime'
    leaves = [root / p for p in ('core-rules/AGENTS.md', 'trellis.config.json',
                                  'core-rules/pi/extensions/trellis.ts')]
    leaves += list(root.glob('core-rules/skills/*/SKILL.md')) + list(root.glob('core-rules/commands/*.md'))
    for source in leaves:
        dest = runtime / source.relative_to(root)
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source, dest)
    if overlay:
        for rel in ('core-rules/AGENTS.md', 'core-rules/skills/herdr-foreman/SKILL.md'):
            if (overlay / rel).is_file():
                shutil.copyfile(overlay / rel, runtime / rel)
    if project_rules:
        (project / 'CLAUDE.md').write_bytes(b'# Fixture project rules\n\nUse the local test fixtures.\n')

    def link(target, dest):
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.symlink_to(target)

    manifest = json.loads((root / 'core-rules/inheritance-manifest.json').read_text())
    for group in ('claude', 'shared_agents', 'pi', 'user'):
        for row in manifest['harnesses'][group]['links']:
            if 'project_target' in row:
                target = project / row['project_target']
                link(target if target.exists() else runtime / row['fallback_source'], project / row['destination'])
            elif 'source' in row and (runtime / row['source']).exists():
                location = home if row.get('destination_home') else project
                link(runtime / row['source'], location / row['destination'])
            elif 'source_children' in row and (runtime / row['source_children']).is_dir():
                for child in sorted((runtime / row['source_children']).iterdir()):
                    if child.name in row.get('exclude_dirs', []):
                        continue
                    if ('required_file' in row and (child / row['required_file']).is_file()
                            or 'suffix' in row and child.is_file() and child.name.endswith(row['suffix'])):
                        link(child, project / row['destination_dir'] / child.name)


def default_launch(project, home, harness):
    """The Trellis root launch model; use --launch for an observed inventory."""
    def files(pattern):
        return sorted(p for p in project.glob(pattern) if p.is_file())

    project_rule = project / 'AGENTS.md'
    shared_skills = files('.agents/skills/*/SKILL.md')
    user_skills = {
        'claude': '.claude/skills', 'codex': '.agents/skills',
        'pi': '.agents/skills', 'agy': '.gemini/config/skills',
    }[harness]
    # Limit default user discovery to the Trellis-owned lane. Other user
    # resources require launch evidence; never walk the operator's home.
    skills = [home / user_skills / 'herdr-foreman/SKILL.md']
    if harness == 'claude':
        rules = [project / 'CLAUDE.md', project / 'CLAUDE.local.md']
        rules += [p for p in files('.claude/rules/**/*.md') if not re.search(
            rb'(?m)^paths\s*:', frontmatter(p.read_bytes()))]
        skills += files('.claude/skills/*/SKILL.md')
        commands = files('.claude/commands/**/*.md')
    elif harness == 'agy':
        rules = [project / '.agents/AGENTS.md']
        skills += shared_skills
        commands = files('.agents/workflows/*.md')
    elif harness == 'codex':
        rules = [project / 'AGENTS.override.md' if (project / 'AGENTS.override.md').is_file() else project_rule]
        skills += shared_skills
        commands = []  # .agents/commands and .agents/workflows are attachment leaves, not native Codex discovery.
    else:
        rules = [project_rule if project_rule.is_file() else project / 'CLAUDE.md']
        if (project / '.trellis/runtime/trellis.config.json').is_file() and (project / '.pi/extensions/trellis.ts').is_file():
            for rel in ('.agents/AGENTS.md', '.agents/rules/trellis.md'):
                policy = project / rel
                if policy.is_file() and policy.read_bytes().strip():
                    if not rules[0].is_file() or policy.read_bytes().strip() not in rules[0].read_bytes():
                        rules.append(policy)
                    break
        skills += shared_skills + files('.pi/skills/*/SKILL.md')
        commands = files('.pi/prompts/*.md')
    return [p for p in rules if p.is_file()], [p for p in skills + commands if p.is_file()]


def frontmatter(data):
    lines = data.splitlines(keepends=True)
    if not lines or lines[0].strip() != b'---':
        return b''
    for i, line in enumerate(lines[1:], 1):
        if line.strip() in (b'---', b'...'):
            return b''.join(lines[1:i])
    return b''


def metadata_bytes(data):
    """Exact source bytes of top-level YAML fields, including continuation lines.

    This measures the frontmatter spelling, not host-specific YAML decoding or
    prompt wrappers. Do not count delimiters, other keys, or file bodies.
    """
    kept = []
    selected = False
    for line in frontmatter(data).splitlines(keepends=True):
        if not line.strip():
            continue
        if line[:1] not in (b' ', b'\t'):
            selected = bool(re.match(rb'(?:name|description):', line))
        if selected:
            kept.append(line)
    return b''.join(kept)


def estimate(data):
    return {'bytes': len(data), 'estimated_tokens': round(len(data.decode('utf-8')) / 4, 2)}


def bucket(paths, project, home, measure):
    rows, chunks = [], []
    for path in dict.fromkeys(paths):
        data = measure(path.read_bytes())
        if path == home or home in path.parents:
            label = '~/' + path.relative_to(home).as_posix()
        else:
            label = path.relative_to(project).as_posix() if project in path.parents else str(path)
        rows.append({'path': label, **estimate(data)})
        chunks.append(data)
    return {**estimate(b''.join(chunks)), 'files': rows}


def receipt(project, home, launch=None):
    result = {'schema_version': 1, 'evidence': 'observed inventory supplied by caller' if launch else 'modeled root launch',
              'token_estimate': 'Unicode characters / 4; not provider tokens',
              'scope': 'Exact source bytes, not wrappers or host truncation. Shared skill globs exclude herdr-foreman; measure its user leaf separately.',
              'harnesses': {}}
    if launch is not None and set(launch) != set(HARNESSES):
        raise ValueError('launch inventory must name claude, codex, pi and agy')
    for harness in HARNESSES:
        if launch is None:
            rules, metadata = default_launch(project, home, harness)
            evidence = None
        else:
            row = launch[harness]
            evidence = row['evidence']
            if not isinstance(evidence, str) or not evidence.strip():
                raise ValueError(f'{harness}: observed inventory requires a version and evidence description')

            def paths(key):
                values = row[key]
                if not isinstance(values, list) or not all(isinstance(value, str) and value for value in values):
                    raise ValueError(f'{harness}: {key} must be a list of paths')
                return [home / v[2:] if v.startswith('~/') else project / v for v in values]

            rules, metadata = paths('autoloaded_bodies'), paths('discovery_metadata')
        result['harnesses'][harness] = {
            'launch_evidence': evidence,
            'autoloaded_bodies': bucket(rules, project, home, lambda b: b),
            'discovery_metadata': bucket(metadata, project, home, metadata_bytes),
            'unknowns': UNKNOWN,
        }
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument('--project', type=Path)
    source.add_argument('--fixture', action='store_true')
    parser.add_argument('--home', type=Path, help='user surface (default: no user leaves for --project)')
    parser.add_argument('--overlay', type=Path, help='fixture-only A1/A2 directory')
    parser.add_argument('--launch', type=Path, help='observed JSON launch inventory for --project')
    parser.add_argument('--json', action='store_true')
    args = parser.parse_args()
    if (args.overlay and (not args.fixture or not args.overlay.is_dir())
            or args.fixture and (args.launch or args.home)):
        parser.error('--overlay requires --fixture and an existing directory; --home and --launch require --project')
    try:
        with tempfile.TemporaryDirectory(prefix='trellis-turn1-') as temp:
            project = Path(temp) / 'project' if args.fixture else args.project.resolve(strict=True)
            home = args.home.resolve() if args.home else Path(temp) / 'home'
            if not args.fixture and not project.is_dir():
                raise ValueError('--project must be a directory')
            if args.fixture:
                materialize(project, home, overlay=args.overlay)
            result = receipt(project, home, json.loads(args.launch.read_text()) if args.launch else None)
    except (OSError, ValueError, TypeError, KeyError) as error:
        parser.error(str(error))
    if args.json:
        print(json.dumps(result, indent=2))
    else:
        print(f"Trellis turn-1 context ({result['evidence']}; {result['token_estimate']})")
        for harness, row in result['harnesses'].items():
            print(harness + ': ' + '; '.join(f'{key}: {row[key]["bytes"]} B (~{row[key]["estimated_tokens"]} tokens)'
                                            for key in ('autoloaded_bodies', 'discovery_metadata')))
        print(result['scope'])
        print('Unknown: ' + '; '.join(UNKNOWN))


if __name__ == '__main__':
    main()
