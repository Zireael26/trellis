"""End-to-end tests for the read-only lean-audit report."""

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[1]

class LeanAuditTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="lean-audit-")
        self.addCleanup(temp.cleanup)
        self.root, self.bin = Path(temp.name) / "sample project", Path(temp.name) / "bin"
        self.root.mkdir()
        self.bin.mkdir()
        self.env = dict(os.environ, PATH=str(self.bin), TRELLIS_HOME=str(Path(temp.name) / "trellis-home"))

    def file(self, name, contents):
        p = self.root / name
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(contents, encoding="utf-8")
        return p

    def run_audit(self, *args, via_shell=False, code=0, stderr=False):
        if via_shell:
            if not (self.bin / "python3").exists():
                (self.bin / "python3").symlink_to(sys.executable)
            (self.bin / "dirname").symlink_to("/usr/bin/dirname")
            cmd = [str(SCRIPTS / "lean-audit.sh")]
        else:
            cmd = [sys.executable, "-I", str(SCRIPTS / "lean-audit.py")]
        proc = subprocess.run([*cmd, *args, str(self.root)], cwd=self.root, env=self.env, capture_output=True, text=True, timeout=15)
        self.assertEqual(proc.returncode, code, proc.stderr)
        return (proc.stdout, proc.stderr) if stderr else proc.stdout

    def report(self):
        return json.loads(self.run_audit("--json"))

    def candidates(self):
        return {i["path"]: i for i in self.report()["findings"]}

    def git_init(self, where=None):
        git = shutil.which("git")
        self.assertTrue(git)
        if not (self.bin / "git").exists():
            (self.bin / "git").symlink_to(git)
        subprocess.run([git, "init", "-q", str(where or self.root)], check=True, env=self.env)

    def test_json_schema_and_missing_analyzers(self):
        for n, c in (("package.json", "{}"), ("pyproject.toml", "[project]\nname='w'\n"), ("Cargo.toml", "[package]\nname='w'\n"), ("go.mod", "module x/w\n"), ("src/unused_util.ts", "export const v = 1;\n"), ("src/dead_helper.py", "def h(): return 1\n")):
            self.file(n, c)
        rep = self.report()
        self.assertEqual((set(rep), rep["schema_version"], rep["summary"]["stacks"], rep["summary"]["counts"]),
                         ({"schema_version", "analyzers", "summary", "test_diet", "findings"}, 1, ["javascript", "python", "rust", "go"], {"HIGH": 2, "MEDIUM": 0, "LOW": 0}))
        for n in ("knip", "vulture", "cargo-machete", "go"):
            self.assertEqual(rep["analyzers"][n]["analyzer_status"], "unavailable")
        self.assertEqual([i["path"] for i in rep["findings"]], ["src/dead_helper.py", "src/unused_util.ts"])
        for i in rep["findings"]:
            self.assertEqual((set(i), i["kind"], i["confidence"], bool(i["reason"])), ({"kind", "confidence", "path", "reason"}, "orphan_module", "HIGH", True))
        self.assertEqual(rep, self.report())

    def test_entry_points_and_static_reachability(self):
        self.file("package.json", json.dumps({"main": "./server.ts", "module": "./module.ts", "types": "./types.d.ts", "bin": {"widget": "./bin/cli.mjs"}, "exports": {"./parts/*": "./parts/*.js"}, "scripts": {"seed": "python3 scripts/seed.py && node scripts/verify.mjs"}}))
        self.file("app/dashboard/page.tsx", "import {boot} from '../../src/boot.js';\nboot();\n")
        self.file("src/boot.ts", "import './startup';\nexport const boot = () => {};\n")
        self.file("next.config.js", "export default {};\n")
        self.file("app/dashboard/layout.tsx", "export default function L() {}\n")
        self.file("scripts/dispatch", '#!/bin/bash\ncase "$1" in leaf) shift; exec "$SCRIPT_DIR/leaf.sh" "$@" ;; esac\n')
        for n in ("src/startup.ts", "src/pages/api/status.ts", "src/instrumentation.ts", "drizzle/migrations/runner.ts", "prisma/refresh.py", "sql/migrations/run.sh", ".claude/hooks/check.py", ".agents/hooks/agent.sh", ".pi/extensions/plugin.ts", ".opencode/plugin/setup.mjs", "server.ts", "module.ts", "types.d.ts", "bin/cli.mjs", "parts/one.js", "scripts/seed.py", "scripts/verify.mjs", "scripts/leaf.sh"):
            self.file(n, "")
        self.file("scripts/stale.sh", "#!/bin/bash\ntrue\n")
        c = self.candidates()
        self.assertEqual((set(c), c["scripts/stale.sh"]["kind"], c["scripts/stale.sh"]["confidence"]), ({"scripts/stale.sh"}, "unused_script", "HIGH"))

    def test_dynamic_weak_zero_import_and_analyzers(self):
        self.file("app/page.tsx", "import('./literal_target');\nimport(`../src/loaders/${name}.ts`);\nimport.meta.glob('../src/globs/*.ts');\n// import('./comment_only');\nimport '../src/barrel';\n")
        self.file("src/barrel.ts", "export {item} from './reexported';\n")
        self.file("src/unused_root.py", "from . import unused_child\n")
        self.file("src/register.py", "adapter = 'persistent_adapter'\n")
        self.file(".github/workflows/unit.yml", "steps:\n  - run: bash scripts/ci.sh\n")
        for n in ("app/literal_target.ts", "app/comment_only.ts", "src/loaders/child.ts", "src/globs/item.ts", "src/reexported.ts", "src/unused_child.py", "src/persistent_adapter.py", "scripts/ci.sh"):
            self.file(n, "")
        c = self.candidates()
        for p in ("app/literal_target.ts", "src/loaders/child.ts", "src/globs/item.ts", "src/persistent_adapter.py"):
            self.assertEqual(c[p]["confidence"], "LOW")
        for p in ("app/comment_only.ts", "src/reexported.ts", "src/unused_child.py", "scripts/ci.sh"):
            self.assertEqual(c[p]["confidence"], "MEDIUM")
        self.assertEqual((c["src/unused_root.py"]["confidence"], "src/barrel.ts" in c), ("HIGH", False))

    def test_zero_import_tests_analyzers_and_markdown_wrapper(self):
        self.file("src/data.py", "VALUE = 1\n")
        self.file("tests/test_real.py", "from src.data import VALUE\n")
        self.file("tests/test_empty.py", "import unittest\n")
        self.file("tests/check.spec.ts", "import './utils';\n")
        self.file("tests/utils.ts", "export const h = 1;\n")
        for s in ("a", "b"):
            self.file(f"tests/{s}/helpers/factory.py", "VALUE = 2\n")
        c = self.candidates()
        self.assertTrue("tests/test_real.py" not in c and "src/data.py" not in c)
        for p in ("tests/test_empty.py", "tests/check.spec.ts"):
            self.assertEqual((c[p]["kind"], c[p]["confidence"]), ("zero_production_imports", "MEDIUM"))
        self.assertEqual((c["tests/b/helpers"]["kind"], c["tests/b/helpers"]["duplicate_of"]), ("duplicate_test_helpers", "tests/a/helpers"))
        for n in ("requirements.txt", "Cargo.toml", "module.py"):
            self.file(n, "")
        self.file("package.json", "{}")
        self.file("node_modules/.bin/knip", '#!/bin/bash\n[[ "$*" == "--production --reporter json" && -f package.json ]] || exit 2\nprintf \'%s\\n\' \'{"files":["unused.ts"],"issues":[]}\'\nexit 1\n').chmod(0o755)
        for n, body in {"knip": "exit 9\n", "vulture": '[[ "$*" == "--min-confidence 80"*"module.py"* ]] || exit 2\nprintf "vulture finding\\n"\nexit 3\n', "cargo": '[[ "$*" == machete && "$CARGO_NET_OFFLINE" == true ]] || exit 2\nexit 0\n', "cargo-machete": "exit 0\n"}.items():
            p = self.bin / n
            p.write_text("#!/bin/bash\n" + body, encoding="utf-8")
            p.chmod(0o700)
        a = self.report()["analyzers"]
        self.assertEqual((a["knip"]["analyzer_status"], a["vulture"]["analyzer_status"], a["cargo-machete"]["analyzer_status"], a["knip"]["output"]["files"], a["vulture"]["output"]), ("ok", "ok", "ok", ["unused.ts"], "vulture finding"))
        self.file("node_modules/.bin/knip", "#!/bin/bash\nexit 0\n").chmod(0o755)
        self.assertEqual(self.report()["analyzers"]["knip"]["analyzer_status"], "error")
        md = self.run_audit(via_shell=True)
        self.assertTrue("# Lean Audit" in md and "knip:" in md and "test-diet:" in md)

    def test_diet_metrics_and_ceremony(self):
        self.file("src/app.py", "a = 1\nb = 2\n")
        self.file("tests/test_small.py", "from src.app import a\nassert a == 1\n")
        self.file("tests/test_mocky.spec.ts", "vi.mock('a')\njest.mock('b')\nwaitForTimeout(1)\ntime.sleep(1)\n@patch('x')\n")
        diet = self.report()["test_diet"]
        self.assertEqual((diet["source_loc"], diet["test_loc"], diet["test_to_source_ratio"]), (2, 7, 3.5))
        self.assertEqual(diet["largest_test_files"][0], {"path": "tests/test_mocky.spec.ts", "loc": 5})
        self.assertEqual(diet["high_ceremony_tests"], [{"path": "tests/test_mocky.spec.ts", "markers": 5, "loc": 5}])
        self.assertIn("test-diet: source_loc=2 test_loc=7 ratio=3.50 high_ceremony=1", self.run_audit())

    def test_git_checkout_enumerates_tracked_and_unignored_files_only(self):
        self.git_init()
        self.file(".gitignore", "generated/\n")
        self.file("generated/orphan.ts", "")
        self.file("src/stray.ts", "")
        self.assertEqual(set(self.candidates()), {"src/stray.ts"})

    def test_walk_skips_framework_build_output(self):
        for d in (".svelte-kit", ".open-next", ".astro", ".vercel", ".wrangler", ".output", "out", "dist-gate"):
            self.file(f"{d}/orphan.ts", "")
        self.file("src/stray.ts", "")
        self.assertEqual(set(self.candidates()), {"src/stray.ts"})

    def test_oversized_files_are_listed_with_size(self):
        self.file("big.ts", "x" * (2 * 1024 * 1024 + 7))
        self.file("small.ts", "")
        s = self.report()["summary"]
        self.assertEqual((s["oversized"], s["oversized_files"]), (1, [{"path": "big.ts", "bytes": 2 * 1024 * 1024 + 7}]))

    def test_guards_end_with_scoped_truncated_status(self):
        for n in range(5):
            self.file(f"src/m{n}.ts", "")
        self.assertIn("summary", json.loads(self.run_audit("--json", "--max-files", "5")))
        for args in (("--max-files", "4"), ("--timeout", "0.000001")):
            rep = json.loads(self.run_audit("--json", *args, code=3))
            self.assertEqual((rep["status"], "summary" in rep, "findings" in rep), ("truncated", False, False))
            self.assertIn(args[0], rep["reason"])
        self.assertIn("truncated", self.run_audit("--max-files", "1", code=3).lower())

    def test_sveltekit_routes_and_hooks_are_entries(self):
        for n in ("src/routes/+page.ts", "src/routes/cards/[id]/+page.server.ts", "src/routes/api/+server.js", "src/hooks.server.ts", "src/hooks.client.js"):
            self.file(n, "")
        self.file("src/lib/stray.ts", "")
        self.assertEqual(set(self.candidates()), {"src/lib/stray.ts"})

    def test_storybook_stories_are_entries(self):
        self.file("src/Button.stories.tsx", "")
        self.file("src/stray.tsx", "")
        self.assertEqual(set(self.candidates()), {"src/stray.tsx"})

    def test_ambient_declarations_are_entries(self):
        self.file("src/fengari.d.ts", "declare module 'fengari';\n")
        self.file("src/stray.ts", "")
        self.assertEqual(set(self.candidates()), {"src/stray.ts"})

    def test_e2e_specs_are_tests(self):
        self.file("e2e/login.e2e.ts", "import { test } from '@playwright/test';\n")
        c = self.candidates()
        self.assertEqual((set(c), c["e2e/login.e2e.ts"]["kind"]), ({"e2e/login.e2e.ts"}, "zero_production_imports"))

    def test_alembic_versions_are_migrations(self):
        self.file("alembic/versions/0001_initial.py", "revision = '0001'\n")
        self.file("app/stray.py", "")
        self.assertEqual(set(self.candidates()), {"app/stray.py"})

    def test_next_hooks_and_alembic_versions_are_anchored(self):
        self.file("apps/web/package.json", "{}")
        for n in ("middleware.ts", "src/proxy.ts", "apps/web/instrumentation.ts", "db/alembic.ini", "db/versions/0002_more.py"):
            self.file(n, "")
        for n in ("lib/proxy.ts", "src/versions/x.ts", "src/routes/helper.ts"):
            self.file(n, "")
        self.assertEqual(set(self.candidates()), {"lib/proxy.ts", "src/versions/x.ts", "src/routes/helper.ts"})

    def test_empty_git_listing_falls_back_to_walk(self):
        self.git_init()
        self.file(".gitignore", "*\n")
        self.file("src/stray.ts", "")
        rep = self.report()
        self.assertEqual((rep["summary"]["file_source"], [i["path"] for i in rep["findings"]]), ("walk-fallback", ["src/stray.ts"]))
        self.assertIn("no files", rep["summary"]["file_source_reason"])

    def test_git_error_falls_back_visibly(self):
        self.git_init(self.root.parent / "unused")
        self.file(".git", "gitdir: /nonexistent/lean-audit\n")
        self.file("src/stray.ts", "")
        s = self.report()["summary"]
        self.assertEqual(s["file_source"], "walk-fallback")
        self.assertIn("exit 128", s["file_source_reason"])

    def test_nothing_scanned_is_a_failure_not_a_clean_zero(self):
        rep = json.loads(self.run_audit("--json", code=4))
        self.assertEqual((rep["status"], "summary" in rep, "findings" in rep), ("failed", False, False))
        self.assertIn("no text files", rep["reason"])
        self.assertIn("failed", self.run_audit(code=4).lower())

    def test_markdown_names_file_source(self):
        self.file("src/stray.ts", "")
        md = self.run_audit()
        self.assertIn("Files: walk", md)
        self.assertNotIn("gitignored", md)
        self.git_init()
        md = self.run_audit()
        self.assertIn("Files: git", md)
        self.assertIn("gitignored", md)

    def test_git_mode_skips_build_dirs_like_walk(self):
        self.git_init()
        for d in ("dist", ".svelte-kit", "dist-gate", "node_modules/pkg"):
            self.file(f"{d}/orphan.ts", "")
        self.file("src/stray.ts", "")
        self.assertEqual(set(self.candidates()), {"src/stray.ts"})

    def test_git_mode_counts_nested_repos(self):
        self.git_init()
        self.git_init(self.root / "vendor/lib")
        self.file("vendor/lib/a.ts", "")
        self.file("src/stray.ts", "")
        s = self.report()["summary"]
        self.assertEqual((s["file_source"], s["nested_repos"]), ("git", 1))

    @unittest.skipIf(sys.version_info < (3, 12), "invalid escapes warn as SyntaxWarning from 3.12")
    def test_python_parse_warnings_stay_off_stderr(self):
        self.file("src/escape.py", 'PATTERN = "\\d+"\n')
        out, err = self.run_audit("--json", stderr=True)
        self.assertEqual((err, json.loads(out)["summary"]["parse_errors"]), ("", 0))

    def test_wrapper_skips_a_broken_python3_shim(self):
        shims, real = self.bin / "shims", self.bin / "real"
        shims.mkdir()
        real.mkdir()
        (shims / "python3").write_text("#!/bin/sh\necho broken shim >&2\nexit 9\n", encoding="utf-8")
        (shims / "python3").chmod(0o755)
        (real / "python3").symlink_to(sys.executable)
        (self.bin / "python3").symlink_to(shims / "python3")
        self.env.pop("TRELLIS_PYTHON", None)
        self.env.update(PATH=f"{shims}:{real}:{self.bin}", TRELLIS_PYTHON_CANDIDATES="/nonexistent/python3")
        self.file("src/app.ts", "")
        self.assertIn("# Lean Audit", self.run_audit(via_shell=True))

if __name__ == "__main__":
    unittest.main()
