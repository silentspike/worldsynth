// node --test ui/tests/ (Node 26 runs TypeScript directly)
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { rank, similar, targetOf, scoreOf, words, type SemanticEntry } from '../src/lib/stores/presetSemantic.ts';

const e = (name: string, category: string, tags: string[], character: number[] | null, engines: string[] = []): SemanticEntry => ({
  name, category, tags, engines, description: '', character,
});

// brightness, warmth, movement, richness, attack
const warmPad = e('Velvet Choir', 'pad', ['warm', 'evolving'], [0.25, 0.85, 0.7, 0.5, 0.15], ['wavetable']);
const brightPad = e('Glass Air', 'pad', ['airy'], [0.85, 0.2, 0.6, 0.6, 0.2]);
const growlBass = e('Growl', 'bass', ['aggressive'], [0.7, 0.4, 0.3, 0.85, 0.9], ['fm']);
const subBass = e('Deep Sub', 'bass', ['sub'], [0.08, 1.0, 0.05, 0.1, 0.8]);
const pluck = e('Tick', 'pluck', [], [0.6, 0.4, 0.1, 0.4, 0.98]);
const unanalysed = e('Mystery', 'pad', [], null);
const all = [warmPad, brightPad, growlBass, subBass, pluck, unanalysed];

test('timbre words pull the axes; other words pull nothing', () => {
  assert.deepEqual(targetOf('warm pad'), { warmth: 1, brightness: -0.3 });
  assert.equal(targetOf('pad bass'), null);
});

test('"warm pad" finds the warm pad first, the bright pad after it, no bass', () => {
  const found = rank(all, 'warm pad');
  assert.equal(found[0], warmPad);
  assert.ok(found.indexOf(brightPad) > 0);
  assert.ok(!found.includes(growlBass));
});

test('"aggressive bass" puts the growl above the sub; "deep bass" the sub above the growl', () => {
  const aggressive = rank(all, 'aggressive bass');
  assert.ok(aggressive.indexOf(growlBass) < aggressive.indexOf(subBass));
  const deep = rank(all, 'deep bass');
  assert.ok(deep.indexOf(subBass) < deep.indexOf(growlBass));
});

test('"slow evolving" by character alone ranks the swelling pads first', () => {
  const found = rank(all, 'slow evolving');
  assert.deepEqual(found.slice(0, 2).sort((a, b) => a.name.localeCompare(b.name)), [brightPad, warmPad].sort((a, b) => a.name.localeCompare(b.name)));
  assert.ok(!found.includes(pluck));
});

test('an engine or a tag named finds its presets; a query of nothing finds nothing', () => {
  assert.deepEqual(rank(all, 'fm'), [growlBass]);
  assert.deepEqual(rank(all, ''), []);
  assert.equal(scoreOf(unanalysed, 'bright'), 0);
});

test('words: letters of any script, one letter is no word yet', () => {
  assert.deepEqual(words('Glöckchen warm'), ['glöckchen', 'warm']);
  assert.deepEqual(words('w'), []);
  assert.equal(scoreOf(e('Glöckchen Pad', 'pad', [], null), 'glöckchen'), 0.5);
});

test('similar: the anchor first, then the nearest; the unanalysed left out', () => {
  const near = similar(all, warmPad);
  assert.equal(near[0], warmPad);
  assert.equal(near[1], brightPad);
  assert.ok(!near.includes(unanalysed));
  // A variant of the growl only a little brighter is nearer to it than any other sound.
  const brighterGrowl = e('Growl Bright', 'bass', [], [0.78, 0.38, 0.3, 0.85, 0.9]);
  const n2 = similar([...all, brighterGrowl], growlBass);
  assert.equal(n2[1], brighterGrowl);
  assert.deepEqual(similar(all, unanalysed), []);
});
