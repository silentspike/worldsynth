#!/usr/bin/env python3
"""The drawn controls and the size of the UI from the keyboard.

End-to-end: needs the engine and one UI window with the test harness. Every
value is read back from the engine, on a connection of its own.

Before they had keys the points of the amp envelope took the focus and did
nothing, the XY pad and the modulation matrix could not be reached, the size
of the UI had no key, and nothing said what had changed. The points of the EQ
are in test_ui_eq_parametric, those of the other envelopes in
test_ui_voice_controls.

Run: WORLDSYNTH_WS_HOST=127.0.0.1 python3 -m unittest test_ui_keys -v
"""
import json
import time
import unittest

from audio_ears.core.ws import engine_param_values, start_drain, ws_connect, ws_send_text
from ui_test import UITestClient

ENV_ATTACK, ENV_SUSTAIN = 40, 42
MACRO_1, MACRO_2 = 250, 251
SLOT0, SLOTS = 220, 8  # source, target, amount of each route
SRC_VEL, DST_PAN = 4, 4


class Keys(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.client = UITestClient()
        cls.sock = ws_connect()
        start_drain(cls.sock)

    @classmethod
    def tearDownClass(cls):
        try:
            cls.client.key("0", modifiers=["ctrl"])
            ws_send_text(cls.sock, json.dumps({"cmd": "reset"}))
            cls.sock.close()
        finally:
            cls.client.close()

    def setUp(self):
        ws_send_text(self.sock, json.dumps({"cmd": "reset"}))
        time.sleep(1.0)
        self.client.click(testid="radio-layer-a")

    def press(self, testid, *keys, modifiers=None):
        for key in keys:
            self.client.key(key, testid=testid, modifiers=modifiers)
        time.sleep(0.2)

    def held(self, *ids):
        values = engine_param_values(list(ids))
        return [values.get(i) for i in ids]

    def said(self):
        time.sleep(0.2)  # the region is emptied first (accessibility.svelte.ts)
        return (self.client.control_state(["live-announcer"])["live-announcer"] or {}).get("text")

    def height(self):
        return self.client.control_state(["pad-xy"], reach=True)["pad-xy"]["height"]

    def test_the_points_of_the_envelope_move_its_level_and_its_time(self):
        before = self.held(ENV_ATTACK, ENV_SUSTAIN)
        self.press("handle-env-sustain", "ArrowDown")
        self.press("handle-env-sustain", "ArrowDown", modifiers=["shift"])
        attack, sustain = self.held(ENV_ATTACK, ENV_SUSTAIN)
        self.assertAlmostEqual(before[1] - 0.025, sustain, places=4)
        self.assertEqual(before[0], attack, "the sustain's keys moved the attack")
        self.press("handle-env-attack", "ArrowRight")
        longer, kept = self.held(ENV_ATTACK, ENV_SUSTAIN)
        self.assertGreater(longer, attack * 1.1)
        self.assertLess(longer, attack * 2.0, "one key is a small step")
        self.assertEqual(sustain, kept)
        self.press("handle-env-attack", "ArrowLeft")
        self.assertAlmostEqual(attack, self.held(ENV_ATTACK)[0], places=4)

    def test_the_dot_of_the_xy_pad_goes_along_both_axes_and_stays_on_the_pad(self):
        x, y = self.held(MACRO_1, MACRO_2)
        self.press("pad-xy", "ArrowRight", "ArrowRight", "ArrowUp")
        self.press("pad-xy", "ArrowUp", modifiers=["shift"])
        now = self.held(MACRO_1, MACRO_2)
        self.assertAlmostEqual(x + 0.04, now[0], places=4)
        self.assertAlmostEqual(y + 0.025, now[1], places=4)
        self.press("pad-xy", *["ArrowDown"] * 3)
        self.assertEqual(max(0.0, round(now[1] - 0.06, 6)), round(self.held(MACRO_2)[0], 6))

    def test_a_route_of_the_matrix_is_made_changed_and_taken_out(self):
        cell = "cell-mod-vel-pan"
        # A new sound may have a route already: the new one takes the first free slot.
        amounts = self.held(*(SLOT0 + 3 * n + 2 for n in range(SLOTS)))
        first = SLOT0 + 3 * next(n for n, amount in enumerate(amounts) if abs(amount) <= 0.001)
        slot = [first, first + 1, first + 2]
        self.press(cell, "Enter")
        self.assertEqual([SRC_VEL, DST_PAN, 0.5], self.held(*slot))
        self.press(cell, "+")
        self.assertAlmostEqual(0.55, self.held(slot[2])[0], places=4)
        self.press(cell, "-", "-")
        self.assertAlmostEqual(0.45, self.held(slot[2])[0], places=4)
        self.assertEqual("cell-mod-vel-level", self.client.key("ArrowLeft", testid=cell).get("focused"),
                         "an arrow goes to the cell beside it")
        self.press(cell, "Delete")
        self.assertEqual(0.0, self.held(slot[2])[0])

    def test_ctrl_plus_minus_and_0_change_the_size_and_say_so(self):
        height = self.height()
        self.client.key("=", modifiers=["ctrl"])
        self.assertEqual("Size 125 percent", self.said())
        self.assertAlmostEqual(1.25, self.height() / height, delta=0.02, msg="said, and not done")
        self.client.key("-", modifiers=["ctrl"])
        self.assertEqual("Size 100 percent", self.said())
        self.client.key("+", modifiers=["ctrl"])
        self.client.key("0", modifiers=["ctrl"])
        self.assertEqual("Size 100 percent", self.said())
        self.assertAlmostEqual(height, self.height(), delta=1)

    def test_a_layer_says_its_name_and_whether_it_is_on(self):
        self.client.click(testid="radio-layer-b")
        self.assertEqual("Layer B", self.said())
        self.client.click(testid="btn-layer-b-on")
        self.assertEqual("Layer B on", self.said())
        self.client.click(testid="btn-layer-b-on")
        self.assertEqual("Layer B off", self.said())


if __name__ == "__main__":
    unittest.main()
