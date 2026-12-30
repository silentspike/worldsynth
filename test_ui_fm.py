#!/usr/bin/env python3
"""The FM matrix reaches the engine's index 0..10, and a second FM oscillator says where its operators are (#539).

End-to-end: needs the engine and one UI window with the test harness. The
engine has one set of FM operators for the layer; the first FM oscillator
shows their ratios, a second one names where they are. The sound is
recorded from the engine.

Before #539 the matrix sent 0..1 of the engine's 0..10 and showed 0
whatever the engine had, and a second FM oscillator showed no controls and
no word why.

Run: WORLDSYNTH_WS_HOST=127.0.0.1 python3 -m unittest test_ui_fm -v
"""
import json
import time
import unittest

import numpy as np

from audio_ears.core.capture import record_and_load
from audio_ears.core.ws import engine_param_values, start_drain, ws_connect, ws_send_text
from ui_test import TestError, UITestClient

FM_A_A = 181  # fm_matrix_00: operator A into itself
FM_A_B = 182  # fm_matrix_01: operator A into B
FM_B_C = 186  # fm_matrix_12: operator B into C, the one that sounds
OSC1_ENGINE, OSC2_ENGINE, ENGINE_FM = 10, 15, 6
FILTER_CUTOFF = 31  # filter_cutoff: the voice filter, a 1 kHz low-pass by default


def sent(log):
    return [(int(e["id"]), round(float(e["value"]), 3)) for e in log.get("log", []) if e.get("type") == "set_param"]


def spread_hz(sig, sr):
    """How wide the spectrum is: the frequency under which 95 % of the energy lies."""
    spec = np.abs(np.fft.rfft(sig * np.hanning(len(sig)))) ** 2
    cum = np.cumsum(spec) / (spec.sum() + 1e-20)
    return float(np.fft.rfftfreq(len(sig), 1.0 / sr)[np.searchsorted(cum, 0.95)])


class Fm(unittest.TestCase):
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

    def engine(self, pid, val):
        ws_send_text(self.sock, json.dumps({"cmd": "set_param", "id": pid, "val": val}))
        ws_send_text(self.sock, json.dumps({"cmd": "sync_params"}))
        time.sleep(0.8)

    def take(self, name):
        ws_send_text(self.sock, json.dumps({"cmd": "note_on", "id": 57, "val": 100}))
        time.sleep(0.3)
        sig, sr = record_and_load(lambda t: ws_send_text(self.sock, t), name, 0.5)
        ws_send_text(self.sock, json.dumps({"cmd": "note_off", "id": 57}))
        time.sleep(0.2)
        return sig, sr

    def setUp(self):
        ws_send_text(self.sock, json.dumps({"cmd": "reset"}))
        time.sleep(1.0)
        self.client.click(testid="radio-layer-a")
        self.engine(OSC1_ENGINE, ENGINE_FM)

    def test_the_matrix_shows_the_engines_index_and_reaches_ten(self):
        self.engine(FM_A_B, 4.0)
        # The handle's value (aria-valuenow) through control_state: the layout carries no text.
        value = (self.client.control_state(["handle-fm-a-b"]).get("handle-fm-a-b") or {}).get("value")
        self.assertEqual(4.0, value, "the handle shows the engine's value")
        self.client.ws_log_start("set_param")
        self.client.key("ArrowUp", testid="handle-fm-a-b")
        time.sleep(0.3)
        self.assertEqual([(FM_A_B, 4.1)], sent(self.client.ws_log_stop()), "a step above 1")
        self.engine(FM_A_B, 9.5)
        self.client.ws_log_start("set_param")
        for _ in range(8):
            self.client.key("ArrowUp", testid="handle-fm-a-b")
        time.sleep(0.3)
        top = [v for _, v in sent(self.client.ws_log_stop())]
        self.assertTrue(top)
        self.assertEqual(10.0, max(top), "held at the engine's top, not at 1")

    def test_each_route_is_set_as_the_suites_set_it_and_taken_out(self):
        names = [f"handle-fm-{a}-{b}" for a in "abc" for b in "abc"]
        for n, name in enumerate(names):
            self.client.set_knob(testid=name, value=1.25 + n / 2)
        time.sleep(0.3)
        routes = range(FM_A_A, FM_A_A + 9)
        held = engine_param_values(list(routes))
        self.assertEqual([1.25 + n / 2 for n in range(9)], [round(held[number], 4) for number in routes])
        self.client.key("Home", testid=names[0])
        self.client.dblclick(testid=names[8])
        time.sleep(0.3)
        held = engine_param_values(list(routes))
        self.assertEqual([0.0, *(1.25 + n / 2 for n in range(1, 8)), 0.0], [round(held[number], 4) for number in routes])

    def test_a_choice_that_the_list_does_not_have_is_refused(self):
        self.engine(OSC1_ENGINE, 1)  # the saw: the warps are shown
        self.client.ws_log_start("set_param")
        with self.assertRaises(TestError):
            self.client.select(testid="select-osc-1-warp-1", value="None", instant=True)
        time.sleep(0.3)
        self.assertEqual([], sent(self.client.ws_log_stop()))

    def test_an_index_from_the_matrix_widens_the_sound(self):
        # Only operator C sounds (fm_engine.zig): A into B is heard through B into C.
        # The voice filter open: behind its default 1 kHz low-pass a wider
        # spectrum reads narrower, since what the index adds above 1 kHz is
        # taken away (model of fm_engine.zig: 95 % under 1980 Hz at index 0,
        # 660 Hz at index 4 through 1 kHz, as the engine measured; open, 2861
        # and 22921 Hz).
        self.engine(FILTER_CUTOFF, 20000.0)
        self.engine(FM_B_C, 1.0)
        self.engine(FM_A_B, 0.0)
        plain, sr = self.take("ui539_fm_0")
        self.client.ws_log_start("set_param")
        for _ in range(40):
            self.client.key("ArrowUp", testid="handle-fm-a-b")  # 0 -> 4 in steps of 0.1
        time.sleep(0.3)
        self.client.ws_log_stop()
        modulated, _ = self.take("ui539_fm_4")
        for sig in (plain, modulated):
            self.assertGreater(20 * np.log10(np.sqrt(np.mean(sig ** 2)) + 1e-12), -60.0, "a take is silent")
        a, b = spread_hz(plain, sr), spread_hz(modulated, sr)
        self.assertGreater(b, 2.0 * a, f"95 % of the energy under {a:.0f} Hz at index 0, {b:.0f} Hz at index 4")

    def test_the_matrix_says_which_operator_sounds(self):
        state = self.client.control_state(["note-fm-carrier"])
        self.assertEqual("OUT = C", (state.get("note-fm-carrier") or {}).get("text"), str(state))

    def test_a_second_fm_oscillator_names_where_its_operators_are(self):
        self.engine(OSC2_ENGINE, ENGINE_FM)
        # control_state reaches every control and gives a display's text (data-test-text).
        state = self.client.control_state(["knob-fm-ratio-1", "note-osc-2-fm-shared"])
        ids = {k for k, v in state.items() if v is not None}
        note = (state.get("note-osc-2-fm-shared") or {}).get("text", "")
        self.assertIn("knob-fm-ratio-1", ids, "the ratios at the first FM oscillator")
        self.assertIn("note-osc-2-fm-shared", ids)
        self.assertIn("Operators at OSC 1", note)


if __name__ == "__main__":
    unittest.main()
