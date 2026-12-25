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
ENGINE_2, FM = 15, 6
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

    def height(self, n: int) -> float:
        """The room of a bar in pixels. Enough of them for a hand: a bar of 12 px had twelve steps, and what a test
        allows, a pixel or so, was an eighth of the whole way."""
        name = f"handle-wavetable-harmonic-{n}"
        height = self.client.control_state([name], reach=True)[name]["height"]
        self.assertGreater(height, 40.0)
        return height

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
                    self.assertAlmostEqual(after[n], 0.6, delta=1.5 / self.height(n))
                    self.assertEqual(after[:n] + after[n + 1:], before[:n] + before[n + 1:])

    def test_beside_the_fm_matrix_the_bars_are_for_a_hand_as_well(self):
        # Oscillator 2 plays FM: its matrix stands in the same column. They were 12 px high there.
        ws_send_text(self.ws, json.dumps({"cmd": "set_param", "id": ENGINE_2, "val": FM}))
        time.sleep(0.8)
        matrix = self.client.control_state(["canvas-fm-matrix"], reach=True)["canvas-fm-matrix"]
        print(f"  beside the FM matrix ({matrix['height']:.0f} px high) a bar has {self.height(4):.0f} px")
        self.press(4, 0.6)
        time.sleep(0.3)
        self.assertAlmostEqual(self.partials()[4], 0.6, delta=1.5 / self.height(4))
        # Every route of the matrix is held at a point, and all nine lie inside its card: the lowest was cut off with
        # the card, over the buttons of the wavetable.
        at = {control["testid"]: control for control in self.client.controls()}
        below = min(at[name]["y"] - at[name]["h"] / 2 for name in ("btn-wavetable-user", "btn-wavetable-key-1") if name in at)
        for one in "abc":
            for other in "abc":
                with self.subTest(route=one + other):
                    self.assertLess(at[f"handle-fm-{one}-{other}"]["y"] + 8, below)

    def test_the_bar_stands_where_the_pointer_is(self):
        height = self.height(4)
        for size in (0.9, 0.5, 0.1):
            with self.subTest(size=size):
                self.press(4, size)
                time.sleep(0.3)
                off = (self.partials()[4] - size) * height
                print(f"  pressed at {size}: the top of the bar is {off:+.2f} pixels from the pointer ({height:.0f} px high)")
                self.assertLessEqual(abs(off), 1.0)

    def test_the_foot_turns_a_partial_off_and_home_brings_its_default(self):
        self.press(5, 0.7)
        self.press(5, 0.5 / self.height(5))  # the last pixel; the edge under it is the number's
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
        below = 1.0 + 5.0 / self.height(0)  # five pixels under the foot: on the number, which is 12 px high
        self.client.draw([[0.5, below], [0.5, below]], testid="handle-wavetable-harmonic-0")
        time.sleep(0.3)
        self.assertEqual(self.partials(), before)
        # The same place at the end of a stroke is the foot: a hand that runs out below turns the partial off.
        self.client.draw([[0.5, 0.5], [0.5, below]], testid="handle-wavetable-harmonic-0")
        time.sleep(0.3)
        self.assertEqual(self.partials()[0], 0.0)

    def test_a_hand_that_runs_out_below_turns_a_partial_off(self):
        # Partial 1 has a number under its bar, partial 6 none; ten pixels under the foot, and far below the editor.
        for n in (0, 5):
            for under in (10.0, 200.0):
                with self.subTest(partial=n + 1, pixels_under_the_foot=under):
                    self.press(n, 0.7)
                    time.sleep(0.3)
                    self.assertAlmostEqual(self.partials()[n], 0.7, delta=1.5 / self.height(n))
                    self.client.draw([[0.5, 0.5], [0.5, 1.0 + under / self.height(n)]], testid=f"handle-wavetable-harmonic-{n}")
                    time.sleep(0.3)
                    self.assertEqual(self.partials()[n], 0.0)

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
