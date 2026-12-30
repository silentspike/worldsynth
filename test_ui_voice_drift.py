#!/usr/bin/env python3
"""DRIFT in the voice card sets how far each voice wanders on its own (parameter 152), for the layer shown.

End-to-end: needs the engine and one UI window with the test harness. What
counts is what the engine holds and what the knob shows.

Run: WORLDSYNTH_WS_HOST=127.0.0.1 WORLDSYNTH_WS_PORT=9190 python3 -m unittest test_ui_voice_drift -v
"""
import json
import time
import unittest

from audio_ears.core.ws import engine_layer_values, engine_param_values, ws_connect, ws_send_text
from ui_test import UITestClient

DRIFT, KNOB, CARD = 152, "knob-voice-drift", "btn-header-voice"


class VoiceDrift(unittest.TestCase):
    def setUp(self):
        self.client = UITestClient()
        self.addCleanup(self.client.close)
        self.client.click(testid="btn-header-init")
        time.sleep(0.5)
        self.card(True)
        self.addCleanup(self.card, False)

    def card(self, wanted):
        """The voice card opened or closed. Its button does both, so a card left open by a test that broke off stays open."""
        if (self.client.control_state([KNOB])[KNOB] is not None) != wanted:
            self.client.click(testid=CARD)
            time.sleep(0.3)

    def test_the_knob_sets_the_drift_of_its_layer_alone(self):
        self.assertEqual(engine_layer_values(0)[DRIFT], 0.0, "a new sound does not drift")
        for value in (0.37, 1.0, 0.0):
            self.client.set_knob(testid=KNOB, value=value)
            time.sleep(0.3)
            self.assertAlmostEqual(engine_layer_values(0)[DRIFT], value, places=5)
            self.assertEqual(engine_layer_values(1)[DRIFT], 0.0)

    def test_the_knob_shows_what_another_client_sets(self):
        sock = ws_connect()
        self.addCleanup(sock.close)
        ws_send_text(sock, json.dumps({"cmd": "set_param", "id": DRIFT, "val": 0.6}))
        time.sleep(0.4)
        self.assertAlmostEqual(engine_param_values([DRIFT])[DRIFT], 0.6, places=5)
        shown = next(control for control in self.client.controls() if control["testid"] == KNOB)
        self.assertAlmostEqual(float(shown["shows"][0]), 0.6, places=2)


if __name__ == "__main__":
    unittest.main()
