import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / 'log-papercut.py'
ROW = {'project': 'fixture', 'skill_or_hook': 'fixture-hook', 'tried': 'open the report',
       'expected': 'report opens', 'actual': 'read failed', 'suggested_fix': 'improve error text'}


class PapercutTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name)
        self.log = self.home / 'papercuts.jsonl'

    def call(self, payload, *, use_default=False):
        env = os.environ | {'HOME': str(self.home), 'PYTHONDONTWRITEBYTECODE': '1'}
        if use_default:
            env.pop('TRELLIS_HOME', None)
        else:
            env['TRELLIS_HOME'] = str(self.home)
        return subprocess.run([sys.executable, str(SCRIPT)], text=True, input=json.dumps(payload),
                              env=env, capture_output=True, timeout=10)

    def test_appends_validated_single_lines_at_0600(self):
        self.assertEqual(self.call(ROW).returncode, 0)
        self.assertEqual(self.call(ROW | {'actual': 'é\nnot a second row'}).returncode, 0)
        self.assertEqual(stat.S_IMODE(self.log.stat().st_mode), 0o600)
        first, second = map(json.loads, self.log.read_text().splitlines())
        self.assertEqual(set(first), set(ROW) | {'ts'})
        self.assertTrue(first['ts'].endswith('+00:00'))
        self.assertEqual(second['actual'], 'é\nnot a second row')

    def test_falls_back_to_dot_trellis_when_unset(self):
        trellis = self.home / '.trellis'
        trellis.mkdir(mode=0o700)
        result = self.call(ROW, use_default=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        log = trellis / 'papercuts.jsonl'
        self.assertEqual(stat.S_IMODE(log.stat().st_mode), 0o600)
        self.assertEqual(json.loads(log.read_text())['project'], ROW['project'])
        self.assertFalse(self.log.exists())

    def test_refuses_group_or_other_writable_trellis_home(self):
        for mode in (0o720, 0o702):
            with self.subTest(mode=oct(mode)):
                self.home.chmod(mode)
                result = self.call(ROW)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn('not writable by group or others', result.stderr)
                self.assertFalse(self.log.exists())

    def test_redacts_keys_and_payloads(self):
        samples = ['EXAMPLE_PASSWORD=example-do-not-save', 'Bearer example-do-not-save',
                   'https://u:example-do-not-save@example.invalid',
                   '-----BEGIN ' + 'PRIVATE KEY-----\nexample-do-not-save\n-----END ' + 'PRIVATE KEY-----']
        self.assertEqual(self.call(ROW | {'actual': '\n'.join(samples)}).returncode, 0)
        data = self.log.read_text()
        self.assertNotIn('example-do-not-save', data)
        self.assertIn('[REDACTED]', data)

    def test_invalid_payload_does_not_create_log(self):
        for value in ({}, ROW | {'actual': None}, ROW | {'actual': '\0'}, ROW | {'extra': 1}):
            self.assertNotEqual(self.call(value).returncode, 0)
            self.assertFalse(self.log.exists())

    def test_refuses_symlink_and_hardlink_destinations(self):
        target = self.home / 'target'
        target.write_text('do not change')
        for link in (self.log.symlink_to, lambda path: os.link(path, self.log)):
            link(target)
            self.assertNotEqual(self.call(ROW).returncode, 0)
            self.assertEqual(target.read_text(), 'do not change')
            self.log.unlink()


if __name__ == '__main__':
    unittest.main()
