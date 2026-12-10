#!/usr/bin/env python3
"""The mod recorder keeps the corners of a move, and the UI draws what the engine plays.

`ui/src/lib/utils/gesture.ts` is bundled with esbuild and run under node.
Points spread evenly lose a quick wiggle (100 points for a 4 Hz wiggle of
8 s: off by 47 % of its swing, in a model of the recorder); corners
keep every turn of the hand.

Run: python3 -m unittest test_gesture_corners -v
"""
import json
import subprocess
import tempfile
import unittest
from pathlib import Path

import ui_bundle

ROOT = Path(__file__).parent
UI = ROOT / "ui"

SCRIPT = r"""
const g = require(process.argv[2]);
const rate = 60;
function move(seconds, at) {
  const out = [];
  for (let i = 0; i <= Math.round(seconds * rate); i++) { const t = i / rate; const [x, y] = at(t); out.push({ t, x, y }); }
  return out;
}
function swing(knots, from, to, lengthS) {
  let lo = 1, hi = 0;
  for (let i = 0; i <= 4000; i++) { const p = from + (to - from) * i / 4000; const [x] = g.gestureAt(knots, p); lo = Math.min(lo, x); hi = Math.max(hi, x); }
  return hi - lo;
}
const out = {};

// Rest, a straight move, rest.
let samples = move(3, (t) => [t < 1 ? 0.2 : t < 2 ? 0.2 + 0.6 * (t - 1) : 0.8, 0.5]);
let knots = g.cornersOf(samples);
out.hold = { corners: knots.length, miss: g.worstMiss(samples, knots), values: g.knotValues(knots).length,
             padded: g.knotValues(knots).slice(-3), back: g.knotsFrom(g.knotValues(knots)).length };

// A circle in 4 s.
samples = move(4, (t) => [0.5 + 0.4 * Math.sin(2 * Math.PI * t / 4), 0.5 + 0.4 * Math.cos(2 * Math.PI * t / 4)]);
knots = g.cornersOf(samples);
out.circle = { corners: knots.length, miss: g.worstMiss(samples, knots) };

// A sweep with ten cycles of a 5 Hz wiggle in its middle.
samples = move(4, (t) => [0.2 + 0.15 * t + (t >= 1 && t < 3 ? 0.2 * Math.sin(2 * Math.PI * 5 * (t - 1)) : 0), 0.3]);
knots = g.cornersOf(samples);
out.wiggle = { corners: knots.length, miss: g.worstMiss(samples, knots), swing: swing(knots, 1.5 / 4, 1.7 / 4), asked: 0.4 };

// 32 cycles of a 4 Hz wiggle in 8 s: two corners a cycle.
samples = move(8, (t) => [0.5 + 0.3 * Math.sin(2 * Math.PI * 4 * t), 0.5]);
knots = g.cornersOf(samples);
let least = 1;
for (let cycle = 2; cycle < 30; cycle++) least = Math.min(least, swing(knots, cycle / 32, (cycle + 1) / 32));
out.dense = { corners: knots.length, miss: g.worstMiss(samples, knots), least_swing: least, asked: 0.6 };

// The cases of the engine's tests (src/engine/mod_recorder.zig).
const four = [{ when: 0, x: 0.2, y: 0.9 }, { when: 0.25, x: 0.8, y: 0.9 }, { when: 0.5, x: 0.4, y: 0.1 }, { when: 1, x: 0.6, y: 0.5 }];
const jump = [{ when: 0, x: 0.3, y: 0 }, { when: 0.5, x: 0.3, y: 0 }, { when: 0.5, x: 0.9, y: 1 }, { when: 1, x: 0.9, y: 1 }];
const ramp = [{ when: 0, x: 0, y: 1 }, { when: 1, x: 1, y: 0.25 }];
out.engine = {
  mid: g.gestureAt(four, 0.125), at_half: g.gestureAt(four, 0.5), end: g.gestureAt(four, 1),
  before_jump: g.gestureAt(jump, 0.4999), at_jump: g.gestureAt(jump, 0.5),
  loop_end: g.playingAt(ramp, 1, 1, true), once_end: g.playingAt(ramp, 1, 1, false),
  before_seam: [g.playingAt(ramp, 0.96, 1, true), g.gestureAt(ramp, 0.96)],
  in_seam: [g.playingAt(ramp, 0.985, 1, true)[0], g.gestureAt(ramp, 0.985)[0]],
  short_loop: [g.playingAt(ramp, 0.74, 0.06, true), g.gestureAt(ramp, 0.74)],
  beats: [g.wholeBeats(1.102, 120), g.wholeBeats(0.1, 120), g.wholeBeats(3.9, 90)],
  nothing: [g.cornersOf([]).length, g.cornersOf([{ t: 0, x: 0.4, y: 0.6 }]).length, g.gestureAt([], 0.5)],
};
console.log(JSON.stringify(out));
"""


def run() -> dict:
    # TMPDIR names where temporary files go (on the development machines a large disk, not /tmp).
    with tempfile.TemporaryDirectory(dir=None) as work:
        bundle = Path(work) / "gesture.cjs"
        ui_bundle.bundle("src/lib/utils/gesture.ts", bundle)
        script = Path(work) / "run.cjs"
        script.write_text(SCRIPT)
        done = subprocess.run(["node", str(script), str(bundle)], capture_output=True, text=True, check=True)
        return json.loads(done.stdout)


class Corners(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.got = run()
        print("\n  " + "\n  ".join(f"{name}: {value}" for name, value in cls.got.items() if name != "engine"))

    def test_a_rest_a_straight_move_and_a_rest_are_four_corners(self):
        hold = self.got["hold"]
        self.assertEqual(hold["corners"], 4)
        self.assertLess(hold["miss"], 1 / 2048)
        # The engine reads 66 corners of three values; what is left over stands at the end on the last values.
        self.assertEqual(hold["values"], 198)
        self.assertEqual(hold["padded"], [1, 0.8, 0.5])
        self.assertEqual(hold["back"], 66)

    def test_a_smooth_move_is_kept_to_a_thousandth(self):
        circle = self.got["circle"]
        self.assertLessEqual(circle["corners"], 66)
        self.assertLess(circle["miss"], 0.001)

    def test_a_wiggle_keeps_its_swing(self):
        wiggle = self.got["wiggle"]
        self.assertLessEqual(wiggle["corners"], 66)
        self.assertLess(wiggle["miss"], 0.03)
        self.assertGreater(wiggle["swing"], 0.97 * wiggle["asked"])

    def test_a_wiggle_denser_than_the_corners_still_keeps_its_swing(self):
        # Two corners a cycle: a triangle for a sine, but every turn at its place and its full height.
        dense = self.got["dense"]
        self.assertEqual(dense["corners"], 66)
        self.assertGreater(dense["least_swing"], 0.95 * dense["asked"])

    def test_the_ui_draws_what_the_engine_plays(self):
        engine = self.got["engine"]
        close = lambda a, b: all(abs(x - y) < 1e-9 for x, y in zip(a, b))
        self.assertTrue(close(engine["mid"], [0.5, 0.9]))
        self.assertTrue(close(engine["at_half"], [0.4, 0.1]))
        self.assertTrue(close(engine["end"], [0.6, 0.5]))
        self.assertTrue(close(engine["before_jump"], [0.3, 0.0]))
        self.assertTrue(close(engine["at_jump"], [0.9, 1.0]))
        # A loop arrives on its first value; played once the gesture is itself to its end.
        self.assertTrue(close(engine["loop_end"], [0.0, 1.0]))
        self.assertTrue(close(engine["once_end"], [1.0, 0.25]))
        self.assertTrue(close(*engine["before_seam"]))
        self.assertLess(engine["in_seam"][0], engine["in_seam"][1])
        self.assertTrue(close(*engine["short_loop"]))
        self.assertEqual(engine["beats"], [2, 1, 6])
        self.assertEqual(engine["nothing"], [0, 1, [0, 0]])


if __name__ == "__main__":
    unittest.main()
