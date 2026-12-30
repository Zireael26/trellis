#!/usr/bin/env bats

@test "Pi shows one live hooksPath warning at startup without changing Git config" {
  cd "$BATS_TEST_DIRNAME/../.."
  TMPDIR="$BATS_TEST_TMPDIR" node --input-type=module <<'JS'
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdirSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";
import { deliveredFixture } from "./core-rules/pi/tests/delivered-fixture.mjs";

const f = await deliveredFixture();
const root = realpathSync(f.cwd);
const git = (...args) => execFileSync("git", args, { cwd: root });
git("init", "-q");
const hash = path => createHash("sha256").update(path).digest("hex");
const checkout = hash(resolve(root, ".git"));
const owners = resolve(root, "trellis/state/attachments", checkout);
const managed = resolve(root, "trellis/state/git-hooks", checkout);
mkdirSync(owners, { recursive: true });
writeFileSync(resolve(owners, hash(root) + ".json"), JSON.stringify({
  git_hooks: { enabled: true, managed_hooks_path: managed, previous_hooks_path: null }
}));
const prefix = "Trellis git hooks are not running in this worktree: ";
mkdirSync(resolve(root, ".claude"));
writeFileSync(resolve(root, ".claude/audit-digest.md"), prefix + "quoted history\n");
for (const path of [managed, ".husky/_"]) {
  git("config", "--local", "core.hooksPath", path);
  const config = () => readFileSync(resolve(root, ".git/config"));
  const before = config();
  const notices = ["core-rules/hooks", "core-rules/codex/hooks"].map(dir => {
    const out = execFileSync("bash", [resolve(dir, "session-start.sh"), root], {
      cwd: root, input: '{"source":"startup"}', encoding: "utf8",
      env: { PATH: process.env.PATH, HOME: root, TRELLIS_HOME: resolve(root, "trellis") }
    });
    return JSON.parse(out).systemMessage;
  });
  const calls = f.calls.length;
  await f.fire("session_start", { reason: "startup" });
  assert.deepEqual(config(), before);
  assert.equal(f.calls.length - calls, 1);
  const context = f.fire("before_agent_start", { systemPrompt: "parent" }).message.content;
  assert.ok(context.includes("quoted history"));
  if (path === managed) {
    assert.deepEqual(notices, [undefined, undefined]);
    assert.deepEqual(f.notifications, []);
  } else {
    const line = context.split("\n").find(s => s.startsWith(prefix));
    assert.match(line, /\.husky\/_.*pushes are ungated.*trellis doctor --fix/);
    const notice = line.replace(" (report it; never run it yourself)", "");
    assert.deepEqual(notices, [notice, notice]);
    assert.deepEqual(f.notifications, [[notice, "warning"]]);
  }
}
JS
}
