// node --test ui/tests/
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { settle } from '../src/lib/utils/settle.ts';

test('the transitions of a control and of what is in it are at their end, an animation runs on', () => {
  const ended: string[] = [];
  const running = (name: string, more: object) => ({ ...more, finish: () => ended.push(name) });
  const asked: unknown[] = [];
  settle({
    getAnimations: (options?: GetAnimationsOptions) => {
      asked.push(options);
      return [
        running('colour', { transitionProperty: 'background-color' }),
        running('pulse', { animationName: 'pulse' }),
        running('opacity', { transitionProperty: 'opacity' }),
      ] as unknown as Animation[];
    },
  });
  assert.deepEqual(ended, ['colour', 'opacity']);
  assert.deepEqual(asked, [{ subtree: true }]);
});
