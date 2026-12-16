import assert from 'node:assert/strict';
import { test } from 'node:test';
import { mkdirSync, readFileSync, realpathSync, symlinkSync, writeFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { localPostAction, slopPolicy, scanSlop } from '../extensions/trellis.ts';
import { resolve } from 'node:path';
import { deliveredFixture } from './delivered-fixture.mjs';
import { mockDispatchExec } from './dispatch-test-transport.mjs';

for (const tool of ['read', 'bash']) {
  test(`ordinary ${tool} result stays local and preserves native content`, async t => {
    const f = await deliveredFixture(t);
    const event = f.call(tool, tool === 'read' ? { path: 'file' } : { command: 'printf ok' });
    assert.equal(await f.fire('tool_call', event), undefined);
    f.pi.exec = async () => { throw new Error('ordinary post must not dispatch'); };
    const content = [{ type: 'text', text: 'exact\r\n\0é' }, { type: 'image', data: 'AA==', mimeType: 'image/png' }];
    const patch = await f.fire('tool_result', { ...event, content, isError: false, details: {} });
    assert.equal(patch, undefined);
    assert.equal(f.calls.length, 0);
    assert.equal(content.length, 2);
    assert.equal(f.notifications.length, 0);
  });
}

test('read credit is branch-bound and a late prior-branch result earns no new credit', async t => {
  const f = await deliveredFixture(t);
  mkdirSync(resolve(f.cwd, '.git'));
  const head = resolve(f.cwd, '.git/HEAD');
  writeFileSync(head, 'ref: refs/heads/first\n');
  writeFileSync(resolve(f.cwd, 'file'), 'x');
  const event = f.call('read', { path: 'file' });
  await f.fire('tool_call', event);
  writeFileSync(head, 'ref: refs/heads/second\n');
  await f.result(event);
  for (let i = 0; i < 2; i++) assert.equal(await f.fire('tool_call', f.call('edit', { path: 'file' })), undefined);
  assert.equal((await f.fire('tool_call', f.call('edit', { path: 'file' }))).block, true);
});

for (const tool of ['edit', 'write']) {
  test(`${tool} prose batch stays local without duplicate read credit`, async t => {
    const f = await deliveredFixture(t);
    writeFileSync(resolve(f.cwd, 'file.md'), 'text');
    const event = f.call(tool, { path: 'file.md', content: 'new text' });
    assert.equal(await f.fire('tool_call', event), undefined);
    f.pi.exec = async () => { throw new Error('prose post must not dispatch'); };
    await f.result(event);
    for (let i = 0; i < 3; i++) assert.equal(await f.fire('tool_call', f.call(tool, { path: 'file.md' })), undefined);
    assert.equal(f.notifications.length, 1, 'only the original reread warning; no hidden failed dispatcher');
    assert.equal(f.calls.length, 0);
  });
}

const batchEvent = (f, path, extra = {}) => ({ schema_version: 1, harness: 'pi', phase: 'post_action', native_event: 'tool_result', cwd: f.cwd, session_id: 'fixture-session', action: { id: 'batch', family: 'file_mutation', tool_name: 'edit', input: { path }, targets: [{ operation: 'update', path }], target_coverage: 'complete' }, result: { status: 'succeeded', is_error: false, output: [] }, ...extra });
const batchContext = f => ({ cwd: f.cwd, signal: f.ctx.signal });
const ok = { stdout: '', stderr: '', code: 0, killed: false };

for (const language of ['ts', 'py', 'go', 'rs', 'java']) {
  test(`local slop parser and scanner match shared ${language} literal rows and red/green samples`, () => {
    const path = new URL('../../hooks/lib/slop-patterns.sh', import.meta.url).pathname;
    const run = command => {
      const result = spawnSync('bash', ['-c', '. "$1"; ' + command, 'slop-parity', path, language], { encoding: 'utf8', env: { ...process.env, LC_ALL: 'C' } });
      assert.equal(result.status, 0, result.stderr);
      return result.stdout;
    };
    const policy = slopPolicy(readFileSync(path, 'utf8'), language);
    assert.deepEqual(policy.rows, run('slop_patterns_for_lang "$2"').trimEnd().split('\n').map(line => { const [id, match, suppress] = line.split('\t'); return { id, match, suppress }; }));
    assert.deepEqual(policy.globs, run('slop_carve_out_globs').trimEnd().split('\n'));
    for (const color of ['red', 'green']) {
      const sample = run(`slop__${color}_sample "$2"`);
      const expected = run(`slop__${color}_sample "$2" | slop_scan_text "$2" || true`).trimEnd();
      const findings = scanSlop(policy.rows, sample.trimEnd().split('\n').map((text, index) => ({ number: index + 1, text })));
      assert.deepEqual(findings, expected ? expected.split('\n').map(line => { const [number, id] = line.split('\t'); return { id, line: Number(number) }; }) : []);
    }
  });
}

test('ordered edit batch joins delayed formatter when opted in, continues after failure, then tracks', async t => {
  const f = await deliveredFixture(t);
  writeFileSync(resolve(f.cwd, '.trellis.json'), JSON.stringify({ schema_version: 1, project_id: 'pi-fx', post_edit: { format_on_save: true } }));
  mkdirSync(resolve(f.cwd, 'node_modules/.bin'), { recursive: true });
  writeFileSync(resolve(f.cwd, 'node_modules/.bin/prettier'), '#!/bin/sh\nexit 0\n', { mode: 0o755 });
  writeFileSync(resolve(f.cwd, '.prettierrc'), '{}');
  writeFileSync(resolve(f.cwd, 'file.ts'), 'const bad = value as any;\n');
  const calls = [];
  let release, completed = false, credits = 0;
  f.pi.exec = async (command, args) => {
    if (command.endsWith('/prettier')) {
      if (args[0] === '--version') return ok;
      calls.push('format');
      return new Promise(done => { release = () => done({ ...ok, code: 1, stdout: 'format sentinel' }); });
    }
    calls.push('slop');
    if (args.includes('--show-prefix')) return { ...ok, stdout: '' };
    if (args.includes('--verify')) return { ...ok, code: 1 };
    return ok;
  };
  const event = batchEvent(f, './file.ts');
  const pending = localPostAction(f.pi, event, batchContext(f), () => { calls.push('track'); credits++; }).then(value => { completed = true; return value; });
  assert.equal(completed, false);
  assert.deepEqual(calls, ['format']);
  release();
  const decision = await pending;
  assert.equal(decision.decision, 'warn');
  assert.match(decision.reason, /format sentinel/);
  assert.match(decision.context, /ts-as-any/);
  assert.ok(calls.indexOf('slop') > calls.indexOf('format'));
  assert.ok(calls.indexOf('track') > calls.lastIndexOf('slop'));
  assert.equal(credits, 1);
  assert.equal(completed, true);
});

test('crashed member does not skip later tracking; skip flag and failed edit never duplicate credit', async t => {
  const f = await deliveredFixture(t);
  writeFileSync(resolve(f.cwd, 'file.ts'), 'const bad = value as any;\n');
  let credits = 0;
  f.pi.exec = async () => { throw new Error('slop crash sentinel'); };
  const event = batchEvent(f, './file.ts');
  const result = await localPostAction(f.pi, event, batchContext(f), () => { credits++; throw new Error('track crash sentinel'); });
  assert.equal(result.capability_status, 'unknown');
  assert.equal(result.decision, 'warn');
  assert.match(result.reason, /slop-tripwire.sh: unknown — slop crash sentinel[\s\S]*track-read.sh: unknown — track crash sentinel/);
  assert.equal(credits, 1);
  await localPostAction(f.pi, { ...event, in_process_read_tracking: true }, batchContext(f), () => credits++);
  await localPostAction(f.pi, { ...event, result: { status: 'failed' } }, batchContext(f), () => credits++);
  assert.equal(credits, 1);
});

test('slop uses added-line numbers, caps context, and ignores repo-relative test carve-outs', async t => {
  const f = await deliveredFixture(t);
  writeFileSync(resolve(f.cwd, 'file.ts'), 'preexisting as any\n');
  f.pi.exec = async (_command, args) => ({ ...ok, stdout: args.includes('--show-prefix') ? '' : args.includes('diff') ? '@@ -1 +37,7 @@\n' + Array(7).fill('+added as any').join('\n') : 'HEAD' });
  const decision = await localPostAction(f.pi, batchEvent(f, 'file.ts', { in_process_read_tracking: true }), batchContext(f));
  assert.equal(decision.decision, 'allow');
  assert.match(decision.context, /file.ts:37/);
  assert.match(decision.context, /\(\+2 more\)/);
  assert.equal((decision.context.match(/slop-tripwire:/g) ?? []).length, 5);
  f.pi.exec = async () => ({ ...ok, stdout: 'tests/' });
  assert.equal((await localPostAction(f.pi, batchEvent(f, 'file.ts', { in_process_read_tracking: true }), batchContext(f))).context, undefined);
});

for (const path of ['file.md', 'file.ts', 'gotchas.md', './gotchas.md']) {
  test(`local batch preserves compatibility verdict and context for ${path}`, async t => {
    const f = await deliveredFixture(t);
    const init = spawnSync('git', ['-c', 'init.defaultBranch=main', 'init', '-q', f.cwd], { encoding: 'utf8' });
    assert.equal(init.status, 0, init.stderr);
    writeFileSync(resolve(f.cwd, path), path.endsWith('.ts') ? 'const value = data as any;\n' : 'text\n');
    const event = batchEvent(f, path, { in_process_read_tracking: true });
    const local = await localPostAction(f.pi, event, batchContext(f));
    const legacy = spawnSync('bash', [resolve(f.runtime, 'core-rules/pi/hooks/dispatch.sh'), '--base64', Buffer.from(JSON.stringify(event)).toString('base64')], { cwd: f.cwd, encoding: 'utf8', timeout: 30_000, env: { PATH: process.env.PATH, HOME: f.cwd, TRELLIS_HOME: resolve(f.cwd, 'trellis'), TMPDIR: process.env.TMPDIR } });
    assert.equal(legacy.status, 0, legacy.stderr);
    assert.deepEqual(local, JSON.parse(legacy.stdout));
    assert.ok(f.calls.every(call => !call.script.endsWith('dispatch.sh')));
  });
}

test('real formatter retains the shared 300 second dispatcher budget and late diagnostics when opted in', async t => {
  const f = await deliveredFixture(t);
  writeFileSync(resolve(f.cwd, '.trellis.json'), JSON.stringify({ schema_version: 1, project_id: 'pi-fx', post_edit: { format_on_save: true } }));
  mkdirSync(resolve(f.cwd, 'node_modules/.bin'), { recursive: true });
  writeFileSync(resolve(f.cwd, 'node_modules/.bin/prettier'), '#!/bin/sh\nexit 0\n', { mode: 0o755 });
  writeFileSync(resolve(f.cwd, '.prettierrc'), '{}');
  writeFileSync(resolve(f.cwd, 'file.ts'), 'const value = 1;');
  let now = 1000;
  t.mock.method(Date, 'now', () => now);
  const budgets = [];
  f.pi.exec = async (command, args, options) => {
    budgets.push(options.timeout);
    if (command.endsWith('/prettier') && args[0] === '--write') {
      if (options.timeout <= 20_000) return { ...ok, killed: true, code: 1 };
      now += 25_000; // Virtual elapsed time, not a timing measurement/sleep.
      return { ...ok, code: 1, stdout: 'slow-formatter finding sentinel', stderr: 'formatter stderr sentinel' };
    }
    return { ...ok, code: command.endsWith('/prettier') ? 0 : 1 };
  };
  const result = await localPostAction(f.pi, batchEvent(f, 'file.ts', { in_process_read_tracking: true }), batchContext(f));
  assert.equal(result.capability_status, 'advisory');
  assert.equal(result.decision, 'warn');
  assert.match(result.reason, /slow-formatter finding sentinel/);
  assert.match(result.reason, /formatter stderr sentinel/);
  assert.equal(budgets[0], 300_000);
  assert.ok(budgets.slice(1).every(timeout => timeout === 275_000), 'all later external work shares the remaining batch deadline');
});

test('prettier keeps non-installing canonical npx resolution when local binary is absent', async t => {
  const f = await deliveredFixture(t);
  writeFileSync(resolve(f.cwd, '.trellis.json'), JSON.stringify({ schema_version: 1, project_id: 'pi-fx', post_edit: { format_on_save: true } }));
  writeFileSync(resolve(f.cwd, '.prettierrc'), '{}');
  writeFileSync(resolve(f.cwd, 'file.ts'), 'text');
  mkdirSync(resolve(f.cwd, 'tools'));
  writeFileSync(resolve(f.cwd, 'tools', 'npx'), '#!/bin/sh\nexit 0\n', { mode: 0o755 });
  const previous = process.env.PATH;
  process.env.PATH = resolve(f.cwd, 'tools');
  t.after(() => { process.env.PATH = previous; });
  const calls = [];
  f.pi.exec = async (command, args) => { calls.push({ command, args }); return args.includes('--write') ? { ...ok, code: 1, stdout: 'resolved-prettier sentinel' } : ok; };
  const result = await localPostAction(f.pi, batchEvent(f, 'file.ts', { in_process_read_tracking: true }), batchContext(f));
  assert.match(result.reason, /resolved-prettier sentinel/);
  assert.deepEqual(calls.filter(call => call.command.endsWith('/npx')).map(call => call.args.slice(0, 3)), [['--no-install', 'prettier', '--version'], ['--no-install', 'prettier', '--write']]);
});

test('one crashed target cannot discard earlier diagnostics or skip later targets', async t => {
  const f = await deliveredFixture(t);
  writeFileSync(resolve(f.cwd, '.trellis.json'), JSON.stringify({ schema_version: 1, project_id: 'pi-fx', post_edit: { format_on_save: true } }));
  mkdirSync(resolve(f.cwd, 'node_modules/.bin'), { recursive: true });
  writeFileSync(resolve(f.cwd, 'node_modules/.bin/prettier'), '#!/bin/sh\nexit 0\n', { mode: 0o755 });
  writeFileSync(resolve(f.cwd, '.prettierrc'), '{}');
  for (const name of ['first', 'second', 'third']) writeFileSync(resolve(f.cwd, `${name}.ts`), 'data as any\n');
  f.pi.exec = async (command, args) => {
    if (command.endsWith('/prettier')) {
      if (args[0] === '--version') return ok;
      if (args[1].endsWith('second.ts')) throw new Error('second-target crash');
      return { ...ok, code: 1, stdout: `fmt-${args[1]}` };
    }
    if (args.includes('--show-prefix') && args.at(-1) === '--show-prefix') return ok;
    return { ...ok, code: 1 };
  };
  const event = batchEvent(f, 'first.ts', { in_process_read_tracking: true });
  event.action.targets.push(...['second', 'third'].map(name => ({ operation: 'update', path: `${name}.ts` })));
  const result = await localPostAction(f.pi, event, batchContext(f));
  assert.equal(result.capability_status, 'unknown');
  assert.match(result.reason, /second-target crash/);
  assert.match(result.reason, /fmt-.*first.ts/);
  assert.match(result.reason, /fmt-.*third.ts/);
  assert.match(result.context, /first.ts[\s\S]*third.ts/);
});

test('tracking promises are joined and failures remain visible before batch returns', async t => {
  const f = await deliveredFixture(t);
  writeFileSync(resolve(f.cwd, 'file.md'), 'text');
  let release, finished = false;
  const pending = localPostAction(f.pi, batchEvent(f, 'file.md'), batchContext(f), () => new Promise((_, reject) => { release = () => reject(new Error('async tracking sentinel')); })).then(result => { finished = true; return result; });
  await new Promise(done => setImmediate(done));
  assert.equal(finished, false);
  release();
  const result = await pending;
  assert.equal(result.capability_status, 'unknown');
  assert.match(result.reason, /async tracking sentinel/);
  const absent = await localPostAction(f.pi, batchEvent(f, 'file.md'), batchContext(f));
  assert.match(absent.reason, /tracking callback unavailable/);
});

test('hunk trailing function text cannot replace the added-line coordinate', async t => {
  const f = await deliveredFixture(t);
  writeFileSync(resolve(f.cwd, 'file.ts'), 'text');
  f.pi.exec = async (_command, args) => ({ ...ok, stdout: args.includes('--show-prefix') ? '' : args.includes('diff') ? '@@ -1 +37,1 @@ function f(x = +123) {\n+value as any\n' : 'HEAD' });
  const result = await localPostAction(f.pi, batchEvent(f, 'file.ts', { in_process_read_tracking: true }), batchContext(f));
  assert.match(result.context, /file.ts:37/);
});

test('unsupported advisory policy syntax is visible and never evaluated', () => {
  const path = new URL('../../hooks/lib/slop-patterns.sh', import.meta.url);
  const source = readFileSync(path, 'utf8').replace("'ts-as-any'", '"$(touch /untrusted)"');
  assert.throws(() => slopPolicy(source, 'ts'), /nonliteral/);
});

test('a read completed on another branch cannot credit the original branch on return', async t => {
  const f = await deliveredFixture(t);
  mkdirSync(resolve(f.cwd, '.git'));
  const head = resolve(f.cwd, '.git/HEAD');
  writeFileSync(head, 'ref: refs/heads/A\n');
  writeFileSync(resolve(f.cwd, 'file'), 'x');
  const event = f.call('read', { path: 'file' });
  await f.fire('tool_call', event);
  writeFileSync(head, 'ref: refs/heads/B\n');
  await f.result(event);
  writeFileSync(head, 'ref: refs/heads/A\n');
  for (let i = 0; i < 2; i++) assert.equal(await f.fire('tool_call', f.call('edit', { path: 'file' })), undefined);
  assert.equal((await f.fire('tool_call', f.call('edit', { path: 'file' }))).block, true);
});

test('detached HEAD movement deliberately invalidates prior read credit', async t => {
  const f = await deliveredFixture(t);
  mkdirSync(resolve(f.cwd, '.git'));
  const head = resolve(f.cwd, '.git/HEAD');
  writeFileSync(head, 'a'.repeat(40) + '\n');
  writeFileSync(resolve(f.cwd, 'file'), 'x');
  const event = f.call('read', { path: 'file' });
  await f.fire('tool_call', event);
  await f.result(event);
  writeFileSync(head, 'b'.repeat(40) + '\n');
  for (let i = 0; i < 2; i++) assert.equal(await f.fire('tool_call', f.call('edit', { path: 'file' })), undefined);
  assert.equal((await f.fire('tool_call', f.call('edit', { path: 'file' }))).block, true);
});

test('post metadata failure preserves pre advisory and visibly degrades instead of throwing', async t => {
  const f = await deliveredFixture(t);
  f.pi.exec = mockDispatchExec(async () => ({ ...ok, stdout: JSON.stringify({ schema_version: 1, capability_status: 'advisory', decision: 'allow', context: 'captured pre sentinel' }) }));
  const event = f.call('bash', { command: 'gh pr create' });
  await f.fire('tool_call', event);
  writeFileSync(resolve(f.cwd, '.git'), 'gitdir: missing-worktree\n');
  const post = await f.result(event);
  assert.match(post.content.at(-1).text, /captured pre sentinel/);
  assert.match(post.content.at(-1).text, /capability: unknown[\s\S]*post-action evaluation failed/);
  assert.equal(f.notifications.at(-1)[1], 'warning');
  assert.equal((await f.fire('tool_call', f.call('bash', { command: 'echo ok' }))).block, true);
});

test('orphan post with unavailable rules produces a visible unknown result', async t => {
  const f = await deliveredFixture(t);
  // First resource use is the result, not a successful pre-action gate.
  const path = resolve(f.runtime, 'core-rules/hooks/rules/destructive.json');
  writeFileSync(path, '{');
  const post = await f.result(f.call('read', { path: 'file' }));
  assert.match(post.content.at(-1).text, /guard rules are unavailable/);
  assert.match(post.content.at(-1).text, /capability: unknown/);
});

test('post snapshot errors remain model-visible even when notification also throws', async t => {
  const f = await deliveredFixture(t);
  const ctx = { ...f.ctx, sessionManager: { getSessionId() { throw new Error('post snapshot sentinel'); } }, ui: { notify() { throw new Error('notify crash'); } } };
  const original = [{ type: 'text', text: 'original result' }];
  const post = await f.fire('tool_result', { ...f.call('read', { path: 'file' }), content: original, isError: false }, ctx);
  assert.deepEqual(post.content.slice(0, 1), original);
  assert.match(post.content.at(-1).text, /capability: unknown[\s\S]*post snapshot sentinel/);
});

test('Go without gofmt on PATH retains its degradation diagnostic when opted in', async t => {
  const f = await deliveredFixture(t);
  writeFileSync(resolve(f.cwd, '.trellis.json'), JSON.stringify({ schema_version: 1, project_id: 'pi-fx', post_edit: { format_on_save: true } }));
  writeFileSync(resolve(f.cwd, 'file.go'), 'package main\n');
  const previous = process.env.PATH;
  process.env.PATH = '';
  t.after(() => { process.env.PATH = previous; });
  f.pi.exec = async () => ({ ...ok, code: 1 });
  const result = await localPostAction(f.pi, batchEvent(f, 'file.go', { in_process_read_tracking: true }), batchContext(f));
  assert.equal(result.decision, 'warn');
  assert.match(result.reason, /post-edit-verify\.sh stderr: post-edit-verify: gofmt not found on PATH; Go format skipped/);
});

test('without post_edit.format_on_save true, post-action skips formatters and linters', async t => {
  const f = await deliveredFixture(t);
  mkdirSync(resolve(f.cwd, 'node_modules/.bin'), { recursive: true });
  writeFileSync(resolve(f.cwd, 'node_modules/.bin/prettier'), '#!/bin/sh\nexit 1\n', { mode: 0o755 });
  writeFileSync(resolve(f.cwd, 'node_modules/.bin/eslint'), '#!/bin/sh\nexit 1\n', { mode: 0o755 });
  writeFileSync(resolve(f.cwd, '.prettierrc'), '{}');
  writeFileSync(resolve(f.cwd, 'eslint.config.js'), 'export default []');
  writeFileSync(resolve(f.cwd, 'file.ts'), 'const ok = 1;\n');
  const tools = [];
  f.pi.exec = async (command) => { tools.push(command); return ok; };
  const result = await localPostAction(f.pi, batchEvent(f, 'file.ts', { in_process_read_tracking: true }), batchContext(f));
  assert.equal(result.decision, 'allow');
  assert.equal(result.reason, undefined);
  assert.ok(tools.every(cmd => !cmd.includes('prettier') && !cmd.includes('eslint')));
});

test('localPostAction formats JS/TS files inside a linked git worktree when opted in', async t => {
  const f = await deliveredFixture(t);
  const git = (cwd, args) => {
    const r = spawnSync('git', ['-C', cwd, ...args], { encoding: 'utf8' });
    assert.equal(r.status, 0, r.stderr);
  };
  git(f.cwd, ['init', '-q']);
  git(f.cwd, ['config', 'user.email', 'pi-wt@example.invalid']);
  git(f.cwd, ['config', 'user.name', 'Pi Worktree']);
  writeFileSync(resolve(f.cwd, '.prettierrc'), '{}');
  git(f.cwd, ['add', '.prettierrc']);
  git(f.cwd, ['commit', '-qm', 'init prettier config']);
  // Keep .trellis.json untracked at the main checkout so common-root opt-in fallback is also exercised.
  writeFileSync(resolve(f.cwd, '.trellis.json'), JSON.stringify({ schema_version: 1, project_id: 'pi-wt', post_edit: { format_on_save: true } }));

  const wt = resolve(f.base, 'linked-worktree');
  git(f.cwd, ['worktree', 'add', '-q', '-b', 'bpev-pi-wt', wt]);
  mkdirSync(resolve(wt, '.trellis'), { recursive: true });
  symlinkSync(f.runtime, resolve(wt, '.trellis/runtime'));
  mkdirSync(resolve(wt, 'node_modules/.bin'), { recursive: true });
  mkdirSync(resolve(wt, 'src'), { recursive: true });
  writeFileSync(resolve(wt, 'node_modules/.bin/prettier'), '#!/bin/sh\n[ "$1" = "--version" ] && exit 0\nprintf "wt-formatted\\n" > "$2"\n', { mode: 0o755 });
  writeFileSync(resolve(wt, 'src/a.ts'), 'const   x =  1;\n');

  const prettierCalls = [];
  const origExec = f.pi.exec;
  f.pi.exec = async (command, args, options) => {
    if (command.endsWith('/prettier')) prettierCalls.push({ command, args, cwd: options.cwd });
    return origExec(command, args, options);
  };

  const result = await localPostAction(
    f.pi,
    { ...batchEvent(f, 'src/a.ts', { in_process_read_tracking: true }), cwd: wt },
    { cwd: wt, signal: f.ctx.signal },
  );
  assert.equal(result.decision, 'allow');
  assert.equal(prettierCalls.length, 1);
  assert.equal(prettierCalls[0].cwd, realpathSync.native(wt));
  assert.deepEqual(prettierCalls[0].args, ['--write', resolve(wt, 'src/a.ts')]);
  assert.equal(readFileSync(resolve(wt, 'src/a.ts'), 'utf8'), 'wt-formatted\n');
});

test('a result without its matching pending input cannot grant read credit', async t => {
  const f = await deliveredFixture(t);
  writeFileSync(resolve(f.cwd, 'file'), 'x');
  const event = f.call('read', { path: 'file' });
  await f.fire('tool_call', event);
  await f.result({ ...event, input: { ...event.input } });
  for (let i = 0; i < 2; i++) assert.equal(await f.fire('tool_call', f.call('edit', { path: 'file' })), undefined);
  assert.equal((await f.fire('tool_call', f.call('edit', { path: 'file' }))).block, true);
});

test('G10: Pi detects core.hooksPath drift after package-install bash commands while keeping ordinary bash local', async t => {
  const { createHash } = await import('node:crypto');
  const f = await deliveredFixture(t);
  const git = args => {
    const r = spawnSync('git', ['-C', f.cwd, ...args], { encoding: 'utf8', env: { PATH: process.env.PATH, GIT_CONFIG_GLOBAL: '/dev/null' } });
    assert.equal(r.status, 0, r.stderr);
    return r.stdout.trim();
  };
  git(['init', '-q', '-b', 'main']);
  const root = realpathSync.native(f.cwd);
  const common = realpathSync.native(resolve(root, '.git'));
  const checkout = createHash('sha256').update(common).digest('hex');
  const worktree = createHash('sha256').update(root).digest('hex');
  const trellisHome = resolve(f.cwd, 'trellis');
  const managed = resolve(trellisHome, 'state/git-hooks', checkout);
  mkdirSync(resolve(trellisHome, 'state/attachments', checkout), { recursive: true });
  mkdirSync(managed, { recursive: true });
  writeFileSync(
    resolve(trellisHome, 'state/attachments', checkout, `${worktree}.json`),
    JSON.stringify({ git_hooks: { enabled: true, managed_hooks_path: managed } }),
  );
  // Displace local core.hooksPath to .husky/_ (simulating pnpm install's husky prepare).
  git(['config', '--local', 'core.hooksPath', '.husky/_']);

  // 1. Extension tool_result for pnpm install surfaces the drift advisory while preserving tool output.
  const installEvent = f.call('bash', { command: 'pnpm install' });
  assert.equal(await f.fire('tool_call', installEvent), undefined);
  const patch = await f.fire('tool_result', {
    ...installEvent, content: [{ type: 'text', text: 'Packages: +1' }], isError: false, details: {},
  });
  assert.ok(patch, 'expected drift advisory patch after pnpm install');
  assert.equal(patch.content[0].text, 'Packages: +1');
  assert.match(patch.content.at(-1).text, /core\.hooksPath.*\.husky\/_.*trellis doctor --fix/s);

  // 2. git -c core.hooksPath=/dev/null worktree add ../wt also surfaces the unseeded-worktree notice.
  const wtEvent = f.call('bash', { command: 'git -c core.hooksPath=/dev/null worktree add ../wt' });
  assert.equal(await f.fire('tool_call', wtEvent), undefined);
  const wtPatch = await f.fire('tool_result', {
    ...wtEvent, content: [{ type: 'text', text: 'Preparing worktree' }], isError: false, details: {},
  });
  assert.ok(wtPatch, 'expected unseeded-worktree advisory patch');
  assert.match(wtPatch.content.at(-1).text, /trellis worktree sync \.\.\/wt/);

  // 3. Bridge dispatch.sh post_action/shell also reports drift on pnpm install.
  const bridgeEvent = {
    schema_version: 1, harness: 'pi', phase: 'post_action', native_event: 'tool_result',
    cwd: root, session_id: 'g10-bridge',
    action: { id: 'b1', family: 'shell', tool_name: 'bash', input: { command: 'pnpm install' }, targets: [], target_coverage: 'none' },
    result: { status: 'succeeded', is_error: false, output: [] },
  };
  const bridge = spawnSync('bash', [resolve(f.runtime, 'core-rules/pi/hooks/dispatch.sh'), '--base64', Buffer.from(JSON.stringify(bridgeEvent)).toString('base64')], {
    cwd: root, encoding: 'utf8', timeout: 30_000,
    env: { PATH: process.env.PATH, HOME: f.base, TRELLIS_HOME: trellisHome, TMPDIR: process.env.TMPDIR },
  });
  assert.equal(bridge.status, 0, bridge.stderr);
  const bridgeDecision = JSON.parse(bridge.stdout);
  assert.match(bridgeDecision.context ?? '', /core\.hooksPath.*\.husky\/_.*trellis doctor --fix/s);
});

test('J3: Pi dispatch validates native post_action members by tool family (singleton shell and 3-member mutation)', async t => {
  const { createHash } = await import('node:crypto');
  const { chmodSync, unlinkSync } = await import('node:fs');
  const f = await deliveredFixture(t);
  const root = realpathSync.native(f.cwd);
  const target = `${process.platform === 'darwin' ? 'aarch64-apple-darwin' : (process.arch === 'arm64' ? 'aarch64-unknown-linux-musl' : 'x86_64-unknown-linux-musl')}`;

  // Install a stub native companion under TRELLIS_HOME/bin/native/9.9.9/<target>/<sha>/trellis-hooks
  // that emits valid native batches for shell (1 member: hookspath-guard) and file_mutation (3 members).
  const trellisHome = resolve(f.base, 'trellis-j3');
  const stubBody = `#!/bin/sh
payload="$(cat)"
case "$payload" in
  *'"family":"shell"'*|*'"family": "shell"'*)
    printf '%s\\n' '{"schema_version":1,"harness":"pi","phase":"post_action","boundary":null,"batch":{"decision":"warn","members":[{"member":"hookspath-guard","result":{"status":"advice","exit_code":0,"context":"native-shell-drift-sentinel","reason":""}}]}}'
    exit 0
    ;;
  *'"family":"file_mutation"'*|*'"family": "file_mutation"'*)
    printf '%s\\n' '{"schema_version":1,"harness":"pi","phase":"post_action","boundary":null,"batch":{"decision":"warn","members":[{"member":"post-edit-verify","result":{"status":"no_op","exit_code":0,"context":"","reason":""}},{"member":"slop-tripwire","result":{"status":"advice","exit_code":0,"context":"native-mutation-slop-sentinel","reason":""}},{"member":"track-read","result":{"status":"no_op","exit_code":0,"context":"","reason":""}}]}}'
    exit 0
    ;;
esac
exit 1
`;
  const digest = createHash('sha256').update(stubBody).digest('hex');
  const binDir = resolve(trellisHome, 'bin/native/9.9.9', target, digest);
  mkdirSync(binDir, { recursive: true });
  for (const dir of [
    trellisHome,
    resolve(trellisHome, 'bin'),
    resolve(trellisHome, 'bin/native'),
    resolve(trellisHome, 'bin/native/9.9.9'),
    resolve(trellisHome, 'bin/native/9.9.9', target),
    binDir,
  ]) chmodSync(dir, 0o700);
  const companion = resolve(binDir, 'trellis-hooks');
  writeFileSync(companion, stubBody);
  chmodSync(companion, 0o500);

  mkdirSync(resolve(f.runtime, 'core-rules/native'), { recursive: true });
  writeFileSync(
    resolve(f.runtime, 'core-rules/native/artifacts.json'),
    JSON.stringify({ schema_version: 1, version: '9.9.9', assets: { [target]: { sha256: digest, size: Buffer.byteLength(stubBody) } } }),
  );

  // Remove the shell fallback wrappers so fallback cannot hide a rejected native response!
  for (const wrapper of ['hookspath-guard.sh', 'post-edit-verify.sh', 'slop-tripwire.sh', 'track-read.sh']) {
    const p = resolve(f.runtime, 'core-rules/codex/hooks', wrapper);
    try { unlinkSync(p); } catch {}
  }

  const runBridge = ev => spawnSync(
    'bash',
    [resolve(f.runtime, 'core-rules/pi/hooks/dispatch.sh'), '--base64', Buffer.from(JSON.stringify(ev)).toString('base64')],
    { cwd: root, encoding: 'utf8', timeout: 30_000, env: { PATH: process.env.PATH, HOME: f.base, TRELLIS_HOME: trellisHome, TMPDIR: process.env.TMPDIR } },
  );

  // 1. Singleton shell native response must be accepted without falling back to unavailable wrapper.
  const shellRes = runBridge({
    schema_version: 1, harness: 'pi', phase: 'post_action', native_event: 'tool_result',
    cwd: root, session_id: 'j3-shell',
    action: { id: 's1', family: 'shell', tool_name: 'bash', input: { command: 'pnpm install' }, targets: [], target_coverage: 'none' },
    result: { status: 'succeeded', is_error: false, output: [] },
  });
  assert.equal(shellRes.status, 0, shellRes.stderr);
  const shellOut = JSON.parse(shellRes.stdout);
  assert.equal(shellOut.decision, 'warn', shellRes.stdout);
  assert.match(shellOut.context ?? '', /native-shell-drift-sentinel/, shellRes.stdout);
  assert.doesNotMatch(shellRes.stderr, /fallback/i, shellRes.stderr);

  // 2. Three-member mutation native response must also be accepted without fallback.
  const mutRes = runBridge({
    schema_version: 1, harness: 'pi', phase: 'post_action', native_event: 'tool_result',
    cwd: root, session_id: 'j3-mut',
    action: { id: 'm1', family: 'file_mutation', tool_name: 'edit', input: { path: 'a.ts' }, targets: [{ operation: 'update', path: 'a.ts' }], target_coverage: 'complete' },
    result: { status: 'succeeded', is_error: false, output: [] },
    in_process_read_tracking: true,
  });
  assert.equal(mutRes.status, 0, mutRes.stderr);
  const mutOut = JSON.parse(mutRes.stdout);
  assert.equal(mutOut.decision, 'warn', mutRes.stdout);
  assert.match(mutOut.context ?? '', /native-mutation-slop-sentinel/, mutRes.stdout);
  assert.doesNotMatch(mutRes.stderr, /fallback/i, mutRes.stderr);
});
