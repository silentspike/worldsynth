#!/usr/bin/env python3
"""The bars of the wavetable editor against the engine: all 32 of a key frame, and a bar stands where the pointer is.

End-to-end: needs the engine and one UI window with the test harness.

Run: WORLDSYNTH_WS_HOST=127.0.0.1 python3 -m unittest test_ui_wavetable_bars -v
"""
import json
import time
import unittest

from audio_ears.core.engine_defaults import engine_defaults
from audio_ears.core.ws import engine_param_values, start_drain, ws_connect, ws_send_text
from ui_test import UITestClient

ENGINE, WAVETABLE = 10, 7
FIRST, OF_A_KEY = 700, 32


class WavetableBars(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.client = UITestClient()
        cls.addClassCleanup(cls.client.close)
        cls.ws = ws_connect()
        start_drain(cls.ws)
        cls.addClassCleanup(cls.ws.close)
        cls.addClassCleanup(lambda: ws_send_text(cls.ws, json.dumps({"cmd": "reset"})))

    def setUp(self):
        ws_send_text(self.ws, json.dumps({"cmd": "reset"}))
        time.sleep(0.4)
        ws_send_text(self.ws, json.dumps({"cmd": "set_param", "id": ENGINE, "val": WAVETABLE}))
        time.sleep(0.6)
        self.client.click(testid="btn-wavetable-key-1")
        time.sleep(0.2)

    def partials(self, key: int = 1) -> list[float]:
        numbers = [FIRST + (key - 1) * OF_A_KEY + n for n in range(OF_A_KEY)]
        held = engine_param_values(numbers)
        return [held[number] for number in numbers]

    def press(self, n: int, size: float) -> None:
        self.client.draw([[0.5, 1.0 - size], [0.5, 1.0 - size]], testid=f"handle-wavetable-harmonic-{n}")

    def test_every_partial_has_a_bar_and_sets_its_own(self):
        names = [f"handle-wavetable-harmonic-{n}" for n in range(OF_A_KEY)]
        shown = self.client.control_state(names, reach=True)
        self.assertEqual([name for name in names if shown.get(name) is None], [])
        for key in (1, 2):
            self.client.click(testid=f"btn-wavetable-key-{key}")
            time.sleep(0.2)
            for n in (0, 7, 15, 16, 31):
                with self.subTest(key=key, partial=n + 1):
                    before = self.partials(key)
                    self.press(n, 0.6)
                    time.sleep(0.3)
                    after = self.partials(key)
                    self.assertAlmostEqual(after[n], 0.6, delta=1.5 / shown[names[n]]["height"])
                    self.assertEqual(after[:n] + after[n + 1:], before[:n] + before[n + 1:])

    def test_the_bar_stands_where_the_pointer_is(self):
        height = self.client.control_state(["handle-wavetable-harmonic-4"], reach=True)["handle-wavetable-harmonic-4"]["height"]
        self.assertGreater(height, 40.0)  # the room of the bar, not the bar: a bar of 0 was 2 px high
        for size in (0.9, 0.5, 0.1):
            with self.subTest(size=size):
                self.press(4, size)
                time.sleep(0.3)
                off = (self.partials()[4] - size) * height
                print(f"  pressed at {size}: the top of the bar is {off:+.2f} pixels from the pointer ({height:.0f} px high)")
                self.assertLessEqual(abs(off), 1.0)

    def test_the_foot_turns_a_partial_off_and_home_brings_its_default(self):
        self.press(5, 0.7)
        self.press(5, 0.0)
        time.sleep(0.3)
        self.assertEqual(self.partials()[5], 0.0)
        self.press(0, 0.3)
        self.client.key("Home", testid="handle-wavetable-harmonic-0")
        time.sleep(0.3)
        self.assertEqual(self.partials()[0], engine_defaults()[FIRST])

    def test_a_press_on_the_number_below_a_bar_leaves_the_partial(self):
        self.press(0, 0.7)
        time.sleep(0.3)
        before = self.partials()
        height = self.client.control_state(["handle-wavetable-harmonic-0"], reach=True)["handle-wavetable-harmonic-0"]["height"]
        below = 1.0 + 5.0 / height  # five pixels under the foot: on the number, which is 12 px high
        self.client.draw([[0.5, below], [0.5, below]], testid="handle-wavetable-harmonic-0")
        time.sleep(0.3)
        self.assertEqual(self.partials(), before)
        # The same place at the end of a stroke is the foot: a hand that runs out below turns the partial off.
        self.client.draw([[0.5, 0.5], [0.5, below]], testid="handle-wavetable-harmonic-0")
        time.sleep(0.3)
        self.assertEqual(self.partials()[0], 0.0)

    def test_one_stroke_draws_the_bars_it_passes(self):
        # From the first bar's middle three bars on (a bar is as wide as its own element), from low to high.
        self.client.draw([[0.5, 0.9], [3.5, 0.1]], testid="handle-wavetable-harmonic-8")
        time.sleep(0.3)
        held = self.partials()[8:12]
        self.assertEqual(held, sorted(held))
        self.assertAlmostEqual(held[0], 0.1, delta=0.02)
        self.assertAlmostEqual(held[3], 0.9, delta=0.02)

    def test_a_partial_that_swings_the_other_way_keeps_its_sign(self):
        ws_send_text(self.ws, json.dumps({"cmd": "set_param", "id": FIRST + 2, "val": -0.5}))
        time.sleep(0.4)
        self.press(2, 0.8)
        time.sleep(0.3)
        self.assertLess(self.partials()[2], -0.75)
        # In one stroke down to the foot and up again: off in between, and the same way round after it.
        self.client.draw([[0.5, 0.5], [0.5, 1.0], [0.5, 1.0], [0.5, 0.3]], testid="handle-wavetable-harmonic-2")
        time.sleep(0.3)
        self.assertAlmostEqual(self.partials()[2], -0.7, delta=0.02)


if __name__ == "__main__":
    unittest.main()
