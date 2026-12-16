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
