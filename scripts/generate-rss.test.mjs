import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';

const GENERATOR = new URL('./generate-rss.mjs', import.meta.url).pathname;

function generate(changelog) {
  const dir = mkdtempSync(join(tmpdir(), 'rss-'));
  const input = join(dir, 'CHANGELOG.md');
  const output = join(dir, 'rss.xml');
  writeFileSync(input, changelog);
  const run = spawnSync('node', [GENERATOR, '--input', input, '--output', output], { encoding: 'utf8' });
  return { run, xml: run.status === 0 ? readFileSync(output, 'utf8') : null };
}

test('link labels keep inline code and bold, and URLs keep balanced parentheses', () => {
  const { xml } = generate('## [1.0.0] - 2026-01-02\n\n- See [**the** `fix`](https://example.com/a_(b)) now\n');
  assert.ok(xml.includes('&lt;a href=&quot;https://example.com/a_(b)&quot;&gt;&lt;strong&gt;the&lt;/strong&gt; &lt;code&gt;fix&lt;/code&gt;&lt;/a&gt;'), xml);
  assert.ok(!xml.includes('\uE000'));
});

test('release headings with other dashes or trailing text are still dated releases', () => {
  const { xml } = generate('## [2.0.0] – 2026-02-03 (yanked)\n\n- b\n\n## [1.0.0] - 2026-01-02\n\n- a\n');
  assert.equal(xml.match(/<item>/g).length, 2);
});

test('a dated-looking heading without a date fails instead of merging into the previous release', () => {
  const { run } = generate('## [2.0.0] - soon\n\n- b\n\n## [1.0.0] - 2026-01-02\n\n- a\n');
  assert.notEqual(run.status, 0);
});
