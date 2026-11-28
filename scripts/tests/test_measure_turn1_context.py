import importlib.util
from pathlib import Path
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / 'measure-turn1-context.py'
SPEC = importlib.util.spec_from_file_location('turn1', SCRIPT)
TURN1 = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(TURN1)


class Turn1Tests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.project, self.home = (Path(temp.name).resolve() / p for p in ('project', 'home'))
        TURN1.materialize(self.project, self.home)

    def test_exact_bytes_from_materialized_rule_targets(self):
        parent = (TURN1.ROOT / 'core-rules/AGENTS.md').read_bytes()
        project = (self.project / 'CLAUDE.md').read_bytes()
        self.assertEqual((self.project / 'AGENTS.md').resolve(), self.project / 'CLAUDE.md')
        self.assertEqual((self.project / '.agents/rules/trellis.md').read_bytes(), parent)
        self.assertEqual((self.project / '.claude/rules/trellis.md').read_bytes(), parent)
        rows = TURN1.receipt(self.project, self.home)['harnesses']
        self.assertEqual({name: r['autoloaded_bodies']['bytes'] for name, r in rows.items()},
                         {'claude': len(parent) + len(project), 'codex': len(project),
                          'pi': len(parent) + len(project), 'agy': len(parent)})
        self.assertEqual(rows['pi']['autoloaded_bodies']['estimated_tokens'],
                         len((project + parent).decode()) / 4)
        self.assertTrue(all(row['unknowns'] for row in rows.values()))

    def test_pi_skips_duplicate_policy_and_ignores_unloaded_manifest_leaf(self):
        root = self.project / 'AGENTS.md'
        root.unlink()
        root.symlink_to(self.project / '.agents/rules/trellis.md')
        count = root.stat().st_size
        rows = TURN1.receipt(self.project, self.home)['harnesses']
        self.assertEqual(rows['pi']['autoloaded_bodies']['bytes'], count)
        self.assertEqual(rows['codex']['autoloaded_bodies']['bytes'], count)
        (self.project / '.pi/extensions/trellis.ts').unlink()
        root.unlink()
        rows = TURN1.receipt(self.project, self.home)['harnesses']
        self.assertEqual(rows['pi']['autoloaded_bodies']['bytes'], (self.project / 'CLAUDE.md').stat().st_size)

    def test_skills_and_commands_report_metadata_not_skill_body(self):
        self.assertFalse((self.project / '.agents/skills/herdr-foreman').exists())
        self.assertFalse((self.project / '.claude/skills/herdr-foreman').exists())
        source = b'---\r\nname: demo\r\ndescription: >-\r\n  first\r\n  second\r\nother: no\r\n---\r\n' + b'x' * 500
        self.assertEqual(TURN1.metadata_bytes(source), b'name: demo\r\ndescription: >-\r\n  first\r\n  second\r\n')
        data = TURN1.receipt(self.project, self.home)['harnesses']
        self.assertTrue(any(p['path'] == '.claude/commands/primer.md' for p in data['claude']['discovery_metadata']['files']))
        self.assertFalse(any('/commands/' in p['path'] for p in data['pi']['discovery_metadata']['files']))
        if (TURN1.ROOT / 'core-rules/skills/herdr-foreman/SKILL.md').is_file():
            self.assertTrue(all(any(p['path'].startswith('~/') and 'herdr-foreman' in p['path']
                                    for p in row['discovery_metadata']['files']) for row in data.values()))

    def test_observed_launch_overrides_inferred_rules(self):
        inventory = {name: {'evidence': 'synthetic host v1 trace', 'autoloaded_bodies': ['.agents/rules/trellis.md'],
                            'discovery_metadata': ['.claude/commands/primer.md']} for name in TURN1.HARNESSES}
        report = TURN1.receipt(self.project, self.home, inventory)
        self.assertIn('observed', report['evidence'])
        for row in report['harnesses'].values():
            self.assertEqual(row['autoloaded_bodies']['bytes'], (TURN1.ROOT / 'core-rules/AGENTS.md').stat().st_size)
            self.assertEqual(row['launch_evidence'], 'synthetic host v1 trace')


if __name__ == '__main__':
    unittest.main()
