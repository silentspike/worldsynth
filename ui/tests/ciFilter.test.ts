// The UI's tests read ranges and tables from the engine's sources. A change of one of those has to run them:
// each file they read is in the filter `ui` of .github/workflows/ci.yml.
// Run: node --test ui/tests/ciFilter.test.ts
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, readdirSync } from 'node:fs';

const at = (path: string) => new URL(`../../${path}`, import.meta.url);
const SOURCES = readdirSync(at('src/'), { recursive: true, encoding: 'utf8' }).filter((f) => f.endsWith('.zig')).map((f) => `src/${f}`);

/** The sources a test names outside its comments, by the end of their path: every file it can mean. */
function sourcesIn(code: string): string[] {
  const bare = code.replace(/\/\*[\s\S]*?\*\//g, '').replace(/(^|\s)\/\/.*$/gm, '');
  const names = [...bare.matchAll(/[\w./-]+\.zig\b/g)].map((m) => m[0].replace(/^(\.\.?\/)+/, ''));
  return names.flatMap((name) => {
    const meant = SOURCES.filter((f) => f === name || f.endsWith(`/${name}`));
    assert.ok(meant.length > 0, `no source ${name}`);
    return meant;
  });
}

/** The paths of one filter of the workflow. */
function filterOf(workflow: string, name: string): string[] {
  const list = new RegExp(`^ {12}${name}:\\n((?: {14}- '[^']*'\\n)+)`, 'm').exec(workflow);
  assert.ok(list, `no filter ${name}`);
  return [...list[1].matchAll(/'([^']*)'/g)].map((m) => m[1]);
}

const lacking = (files: string[], filter: string[]) =>
  files.filter((f) => !filter.some((p) => p === f || (p.endsWith('/**') && f.startsWith(p.slice(0, -2)))));

test('a change of a source the UI tests read runs the UI tests', () => {
  const read = new Set<string>();
  for (const file of readdirSync(new URL('.', import.meta.url))) {
    if (file.endsWith('.test.ts') && file !== 'ciFilter.test.ts') {
      for (const source of sourcesIn(readFileSync(new URL(file, import.meta.url), 'utf8'))) read.add(source);
    }
  }
  const workflow = readFileSync(at('.github/workflows/ci.yml'), 'utf8');
  assert.deepEqual(lacking([...read], filterOf(workflow, 'ui')), [], 'missing in the filter `ui`');
  // It finds them: without the sources in the filter each is missing.
  assert.ok(read.has('src/engine/genome.zig') && read.has('src/dsp/lfo.zig'));
  assert.deepEqual(lacking([...read], ['ui/**']), [...read]);
});

test('a source is found however a test names it, and not in a comment', () => {
  assert.deepEqual(sourcesIn("read('genome.zig')"), ['src/engine/genome.zig']);
  assert.deepEqual(sourcesIn("new URL('../../src/dsp/lfo.zig', here)"), ['src/dsp/lfo.zig']);
  assert.deepEqual(sourcesIn("// as param.zig has it\n/* and lfo.zig */ const a = 1; // engine.zig"), []);
  assert.throws(() => sourcesIn("read('gone.zig')"), /no source gone\.zig/);
});

test('no workflow leaves tests out by name', () => {
  // --skip-filter of src/test_runner.zig is for a quick look at a change: CI runs every test.
  const folder = at('.github/');
  const texts = readdirSync(folder, { recursive: true, encoding: 'utf8' }).filter((f) => /\.(ya?ml|sh)$/.test(f));
  assert.ok(texts.includes('workflows/ci.yml'));
  for (const f of texts) assert.doesNotMatch(readFileSync(new URL(f, folder), 'utf8'), /--skip-filter/, f);
  assert.match(readFileSync(at('src/test_runner.zig'), 'utf8'), /"--skip-filter="/);
});
