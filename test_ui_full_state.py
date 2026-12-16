#!/usr/bin/env python3
"""A whole state from the engine builds the UI once, and a page made anew sends nothing (#539 B1, the FX tab).

End-to-end: needs the engine and one UI window with the test harness.

Before #539 one whole state (four layer messages) built every section four
times, INIT five; and making the FX tab anew wrote the delay's right time
from its left while the engine held them linked.

Run: WORLDSYNTH_WS_HOST=127.0.0.1 python3 -m unittest test_ui_full_state -v
"""
import json
import time
import unittest

from audio_ears.core.ws import engine_param_values, start_drain, ws_connect, ws_send_text
from ui_test import UITestClient

DELAY_L, DELAY_R, DELAY_LINK, DELAY_RESONATOR = 66, 84, 85, 111
EQ_GAIN_2, EQ_DESIGN = 89, 680  # engine.ts: eq_band_1_gain, eq_design (1: parametric, its number fields take values)


class FullState(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.client = UITestClient()
        cls.sock = ws_connect()
        start_drain(cls.sock)

    @classmethod
    def tearDownClass(cls):
        try:
            ws_send_text(cls.sock, json.dumps({"cmd": "reset"}))
            cls.sock.close()
        finally:
            cls.client.close()

    def test_one_whole_state_builds_the_sections_once(self):
        before = self.client.get_state().get("full_sync_epoch")
        ws_send_text(self.sock, json.dumps({"cmd": "reset"}))  # the engine sends every value of every layer
        time.sleep(1.5)
        after = self.client.get_state().get("full_sync_epoch")
        self.assertIsNotNone(before)
        self.assertEqual(1, after - before, f"sections made anew {after - before} times for one whole state")

    def epoch(self):
        return self.client.get_state().get("full_sync_epoch")

    def wait_for(self, what, message):
        end = time.monotonic() + 5
        while not what():
            self.assertLess(time.monotonic(), end, message)
            time.sleep(0.05)

    def a_state_while_typing(self, key):
        """Opens a number field of the EQ, lets a whole state come, types, and ends with `key`. Returns what the engine holds."""
        parametric = json.dumps({"cmd": "set_param", "id": EQ_DESIGN, "val": 1})
        self.client.init()
        ws_send_text(self.sock, parametric)
        self.wait_for(lambda: not self.client.control_state(["field-eq-gain"])["field-eq-gain"]["disabled"], "the window does not show Analog")
        self.client.click(testid="radio-eq-band-2")
        before = self.epoch()
        self.client.dblclick(testid="field-eq-gain")
        ws_send_text(self.sock, json.dumps({"cmd": "reset"}))
        ws_send_text(self.sock, parametric)
        time.sleep(0.7)
        self.client.fill("field-eq-gain-typed", "-6.5")  # the field is still there
        ws_send_text(self.sock, json.dumps({"cmd": "reset"}))
        ws_send_text(self.sock, parametric)
        time.sleep(0.7)
        self.assertEqual(before, self.epoch(), "the sections wait for the number")
        self.client.key(key, testid="field-eq-gain-typed")
        self.wait_for(lambda: self.epoch() > before, "the sections are made anew once the field is closed")
        time.sleep(0.3)
        self.assertEqual(before + 1, self.epoch(), "once for both states")
        return engine_param_values([EQ_GAIN_2])[EQ_GAIN_2]

    def test_a_number_being_typed_is_not_lost_to_a_whole_state(self):
        self.assertAlmostEqual(-6.5, self.a_state_while_typing("Enter"), places=3)
        self.assertAlmostEqual(0.0, self.a_state_while_typing("Escape"), places=3)

    def test_the_fx_tab_made_anew_sends_nothing(self):
        for pid, val in ((DELAY_LINK, 1.0), (DELAY_L, 200.0), (DELAY_R, 300.0), (DELAY_RESONATOR, 0.0)):
            ws_send_text(self.sock, json.dumps({"cmd": "set_param", "id": pid, "val": val}))
        time.sleep(0.3)
        right_before = engine_param_values([DELAY_R]).get(DELAY_R)
        self.client.reload()
        time.sleep(6)
        self.client.click(testid="radio-layer-a")
        right_after = engine_param_values([DELAY_R]).get(DELAY_R)
        self.assertEqual(300.0, right_before)
        self.assertEqual(300.0, right_after, "the page made anew wrote the delay's right time")


if __name__ == "__main__":
    unittest.main()
