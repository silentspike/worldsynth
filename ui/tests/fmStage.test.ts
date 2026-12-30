import test from 'node:test';
import assert from 'node:assert/strict';
import { fmArc, fmPoint, fmStage, GROWS, HANDLE } from '../src/lib/utils/fmStage.ts';

const ROUTES = [0, 1, 2].flatMap((from) => [0, 1, 2].map((to) => [from, to] as const));
// The room for the drawing: beside two cards, beside one, alone, and in a larger window.
const CARDS = [[165, 54], [280, 54], [410, 82], [900, 200]] as const;

test('the letters stay readable and no two points of the matrix share a handle', () => {
  for (const [width, height] of CARDS) {
    const stage = fmStage(width, height), at = `${width} x ${height}`;
    assert.ok(stage.font >= 10, `${at}: letters of ${stage.font} px`);
    assert.ok(stage.font <= stage.boxHeight, `${at}: the letter fits its box`);
    assert.ok(stage.x[0] - stage.boxWidth / 2 >= 0 && stage.x[2] + stage.boxWidth / 2 <= width, `${at}: the boxes are in the card`);
    assert.ok(stage.x[1] - stage.x[0] > stage.boxWidth, `${at}: the boxes stand apart`);
    const points = ROUTES.map(([from, to]) => fmPoint(stage, from, to));
    const full = stage.radius * (1 + GROWS);
    points.forEach((point, i) => {
      assert.ok(point.y - full >= 0 && point.y + full <= height, `${at}: point ${ROUTES[i]} is in the card at its full index, ${point.y}`);
      points.slice(i + 1).forEach((other, j) => {
        const apart = Math.hypot(point.x - other.x, point.y - other.y);
        assert.ok(apart >= HANDLE, `${at}: ${ROUTES[i]} and ${ROUTES[i + 1 + j]} are ${apart.toFixed(1)} px apart`);
      });
    });
  }
});

test('at its full size the matrix is the drawing it was, its outer points 2 px nearer to the row', () => {
  const stage = fmStage(420, 84);
  assert.deepEqual([stage.x, stage.boxWidth, stage.boxHeight, stage.font, stage.radius], [[70, 210, 350], 64, 24, 13, 5]);
  assert.deepEqual([[0, 1], [0, 2], [2, 0], [1, 1]].map(([from, to]) => fmPoint(stage, from, to)),
    [{ x: 140, y: 19 }, { x: 210, y: 9 }, { x: 210, y: 75 }, { x: 230, y: 42 }]);
});

test('an arc goes through the point it is held at', () => {
  const stage = fmStage(280, 54);
  const [x1, y1, cx, cy, x2, y2] = fmArc(stage, 0, 2).match(/-?[\d.]+/g)!.map(Number);
  const point = fmPoint(stage, 0, 2);
  assert.ok(Math.abs((x1 + 2 * cx + x2) / 4 - point.x) < 1e-9 && Math.abs((y1 + 2 * cy + y2) / 4 - point.y) < 1e-9);
});
