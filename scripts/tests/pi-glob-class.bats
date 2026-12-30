#!/usr/bin/env bats

@test "Pi command names keep exactly the four glob openers without a useless escape" {
  node - "$BATS_TEST_DIRNAME/../../core-rules/pi/extensions/trellis.ts" <<'JS'
const assert = require("node:assert/strict");
const source = require("node:fs").readFileSync(process.argv[2], "utf8");
const branch = source.match(/else if \(\/(.+)\/\.test\(name\)\) \{\s+if [^\n]+\s+mode = "gh_raw";/);
assert.ok(branch, "missing Pi glob branch");
const pattern = new RegExp(branch[1]);
for (let code = 0; code <= 0xffff; code++) {
  const ch = String.fromCharCode(code);
  assert.equal(pattern.test(ch), "*?[{".includes(ch), "code unit " + code);
}
assert.ok(!branch[1].includes("\\["), "no-useless-escape: remove the backslash before [");
JS
}
