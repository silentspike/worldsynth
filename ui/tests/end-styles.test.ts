// node --test ui/tests/
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { atTheirEnd } from '../src/lib/utils/end-styles.ts';

/** A document whose head holds the texts of its style elements. */
function page() {
  const held: { textContent: string }[] = [];
  const doc = {
    createElement: () => {
      const style = { textContent: '', remove: () => void held.splice(held.indexOf(style), 1) };
      return style;
    },
    head: { append: (style: { textContent: string }) => void held.push(style) },
  } as unknown as Document;
  return { doc, rules: () => held.map((style) => style.textContent) };
}

test('no transition runs while the styles are read, and all run again after', () => {
  const { doc, rules } = page();
  assert.equal(atTheirEnd(doc, () => rules().join()), '*, *::before, *::after { transition: none !important; }');
  assert.deepEqual(rules(), []);
});

test('they run again also where the reading breaks off', () => {
  const { doc, rules } = page();
  assert.throws(() => atTheirEnd(doc, () => { throw new Error('detached'); }), /detached/);
  assert.deepEqual(rules(), []);
});
