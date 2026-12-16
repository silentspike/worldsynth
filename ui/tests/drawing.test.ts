// A handle of a drawing stays under the pointer, whatever shape the field of the drawing has.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, readdirSync } from 'node:fs';
import { pointIn } from '../src/lib/utils/drawing.ts';

const [W, H] = [300, 83]; // the envelopes' drawing

/** A drawing in a field as the browser lays it out: in proportion, in the middle of what the border leaves. */
function drawingIn(field: { left: number; top: number; width: number; height: number; border: number }) {
  const inner = { width: field.width - 2 * field.border, height: field.height - 2 * field.border };
  const scale = Math.min(inner.width / W, inner.height / H);
  const e = field.left + field.border + (inner.width - W * scale) / 2;
  const f = field.top + field.border + (inner.height - H * scale) / 2;
  return {
    getScreenCTM: () => ({ a: scale, d: scale, e, f }),
    getBoundingClientRect: () => field,
    /** Where a point of the drawing is on the screen. */
    onScreen: (x: number, y: number) => ({ clientX: e + x * scale, clientY: f + y * scale }),
  };
}

const FIELDS = [
  { left: 0, top: 0, width: W, height: H, border: 0 }, // as drawn
  { left: 40, top: 300, width: 262, height: 72, border: 1 }, // about its proportions, with a border
  { left: 40, top: 300, width: 420, height: 72, border: 1 }, // a wide window
  { left: 40.5, top: 300.25, width: 180, height: 72, border: 1 }, // a narrow one
  { left: 10, top: 10, width: 840, height: 144, border: 2 }, // twice the size
];
const POINTS = [[10, 10], [45, 33.5], [150, 41.5], [290, 73]];

test('a point of the drawing under the pointer is that point, in a field of any shape', () => {
  for (const field of FIELDS) {
    const drawing = drawingIn(field);
    for (const [x, y] of POINTS) {
      const at = pointIn(drawing, drawing.onScreen(x, y));
      assert.ok(Math.abs(at.x - x) < 1e-9 && Math.abs(at.y - y) < 1e-9, `${JSON.stringify(field)}: ${x},${y} read as ${at.x},${at.y}`);
    }
  }
});

test('counted in shares of the field, as before, the handle ran away from the pointer', () => {
  const off = FIELDS.map((field) => {
    const drawing = drawingIn(field);
    return Math.max(...POINTS.map(([x, y]) => {
      const { clientX, clientY } = drawing.onScreen(x, y);
      return Math.hypot(((clientX - field.left) / field.width) * W - x, ((clientY - field.top) / field.height) * H - y);
    }));
  });
  assert.equal(off[0], 0);
  assert.ok(off[1] > 0.5 && off[2] > 30 && off[3] > 10, off.join(' '));
});

test('every drawing with handles reads the pointer this way', () => {
  const components = new URL('../src/lib/components/', import.meta.url);
  const drawn = readdirSync(components).filter((name) => name.endsWith('.svelte'))
    .map((name) => ({ name, source: readFileSync(new URL(name, components), 'utf8') }))
    .filter(({ source }) => /<svg[^>]*bind:this=\{svgEl\}/s.test(source));
  assert.deepEqual(drawn.map(({ name }) => name).sort(), ['EnvelopeSection.svelte', 'EqEditor.svelte', 'MSEG.svelte', 'ModEnvelopeView.svelte']);
  for (const { name, source } of drawn) {
    assert.match(source, /pointIn\(svgEl, e\)/, name);
    assert.doesNotMatch(source, /svgEl\??\.getBoundingClientRect/, name);
  }
});

test('without a drawing in the page the pointer is nowhere', () => {
  assert.deepEqual(pointIn(undefined, { clientX: 5, clientY: 5 }), { x: 0, y: 0 });
  assert.deepEqual(pointIn({ getScreenCTM: () => null }, { clientX: 5, clientY: 5 }), { x: 0, y: 0 });
});
