#!/usr/bin/env python3
"""The LFO section sends and plays what it says (#539: ratios, tabs, Step, chaos, a full sync).

End-to-end: needs the engine and one UI window with the test harness. What
the UI sends is logged by the harness (ws_log); the sound is recorded from
the engine.

Before #539 the ratios were off by one ("1/1" played 3/4 of the rate), the
tabs wrote into the matrix (slot 0 cleared, chaos on the cutoff, DRAW
switched the LFO on), and a full sync of the engine's values put the
section back to its first tab and LFO.

Run: WORLDSYNTH_WS_HOST=127.0.0.1 python3 -m unittest test_ui_lfo -v
"""
import json
import time
import unittest

import numpy as np

from audio_ears.core.capture import record_and_load
from audio_ears.core.ws import engine_param_values, start_drain, ws_connect, ws_send_text
from ui_test import UITestClient

LFO_WAVE, LFO_RATE, LFO_DEPTH, LFO_SYNC, LFO_RATIO = 50, 51, 52, 53, 54
TEMPO = 126
WAVES = {"Sine": 0, "Saw": 1, "Square": 2, "Triangle": 3, "S&H": 4, "Step": 5, "Draw": 6, "Random": 7}
LFO2_WAVE = 130
KEYTRACK, AUDIO = (375, 376), (377, 378)  # of LFO 1 and of LFO 2
SLOT0 = 220  # source, target, amount; slot 1 at 223
SRC_LFO1, DST_LEVEL = 0, 3
RATIOS = {"1/1": (0.0, 1.0), "3/4": (1.0, 0.75), "5/4": (2.0, 1.25), "7/8": (3.0, 0.875), "11/8": (4.0, 1.375)}


def sent(log):
    return [(int(e["id"]), float(e["value"])) for e in log.get("log", []) if e.get("type") == "set_param"]


def wobble_hz(sig, sr):
    """The frequency the level of a take swings at (its envelope's strongest line under 20 Hz)."""
    env = np.abs(sig)
    hop = sr // 200
    env = env[: len(env) // hop * hop].reshape(-1, hop).mean(axis=1)  # 200 values a second
    env = env - env.mean()
    spec = np.abs(np.fft.rfft(env * np.hanning(len(env)), n=len(env) * 8))
    freqs = np.fft.rfftfreq(len(env) * 8, 1.0 / 200)
    band = (freqs > 0.5) & (freqs < 20)
    return float(freqs[band][np.argmax(spec[band])])


class Lfo(unittest.TestCase):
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
            cls.client.click(testid="tab-lfo-lfo")
        finally:
            cls.client.close()

    def engine(self, *pairs):
        for pid, val in pairs:
            ws_send_text(self.sock, json.dumps({"cmd": "set_param", "id": pid, "val": val}))
        ws_send_text(self.sock, json.dumps({"cmd": "sync_params"}))
        time.sleep(0.8)

    def setUp(self):
        ws_send_text(self.sock, json.dumps({"cmd": "reset"}))
        time.sleep(1.0)
        self.client.click(testid="radio-layer-a")
        self.client.click(testid="tab-lfo-lfo")
        self.client.click(testid="radio-lfo-1")  # the one before may have left the other LFO in sight

    def test_each_ratio_sends_its_number_and_the_level_swings_at_it(self):
        # LFO 1 synced at 240 BPM, 4 Hz, on the level, full depth: a ratio acts
        # only on the synced rate (engine.zig, the base is BPM / 60), and the UI
        # shows it only then.
        self.engine((LFO_WAVE, 0.0), (LFO_SYNC, 1.0), (TEMPO, 240.0), (LFO_DEPTH, 1.0),
                    (SLOT0, SRC_LFO1), (SLOT0 + 1, DST_LEVEL), (SLOT0 + 2, 1.0))
        for label, (number, factor) in RATIOS.items():
            with self.subTest(label):
                self.client.ws_log_start("set_param")
                self.client.select(testid="select-lfo-ratio", value=label)
                time.sleep(0.3)
                ratio = [v for i, v in sent(self.client.ws_log_stop()) if i == LFO_RATIO]
                self.assertEqual([number], ratio[-1:], f"'{label}' sends")
                if label in ("1/1", "3/4"):
                    ws_send_text(self.sock, json.dumps({"cmd": "note_on", "id": 57, "val": 100}))
                    time.sleep(0.3)
                    sig, sr = record_and_load(lambda t: ws_send_text(self.sock, t), f"ui539_lfo_{number:.0f}", 3.0)
                    ws_send_text(self.sock, json.dumps({"cmd": "note_off", "id": 57}))
                    time.sleep(0.3)
                    self.assertGreater(20 * np.log10(np.sqrt(np.mean(sig ** 2)) + 1e-12), -60.0, "the take is silent")
                    hz = wobble_hz(sig, sr)
                    self.assertAlmostEqual(4.0 * factor, hz, delta=0.1, msg=f"'{label}': the level swings at {hz:.2f} Hz")
        self.client.select(testid="select-lfo-ratio", value="1/1")

    def test_each_waveform_reaches_the_engine_and_the_engines_is_the_one_shown(self):
        # Read back from the engine on a connection of its own. "Random" sent
        # 4, the number of S&H: two entries for one waveform, and 7 showed as
        # the waveform before it.
        for lfo, pid in ((1, LFO_WAVE), (2, LFO2_WAVE)):
            self.client.click(testid=f"radio-lfo-{lfo}")
            for name, number in WAVES.items():
                with self.subTest(lfo=lfo, waveform=name):
                    self.engine((pid, (number + 3) % 8))  # another one first
                    self.client.select(testid="select-lfo-waveform", value=name)
                    time.sleep(0.3)
                    self.assertEqual(number, engine_param_values([pid]).get(pid))
            for name, number in WAVES.items():
                with self.subTest(lfo=lfo, engine=number):
                    self.engine((pid, number))
                    shown = self.client.control_state(["select-lfo-waveform"])["select-lfo-waveform"] or {}
                    self.assertEqual(name, shown.get("value"))
        self.client.click(testid="radio-lfo-1")

    def test_audio_rate_and_keytrack_of_each_lfo_reach_the_engine_and_only_its_own(self):
        knobs = ("knob-lfo-keytrack", "knob-lfo-2-keytrack")
        for lfo in (0, 1):
            with self.subTest(lfo=lfo + 1):
                self.client.click(testid=f"radio-lfo-{lfo + 1}")
                before = engine_param_values([*KEYTRACK, *AUDIO])
                self.client.click(testid="btn-lfo-audio")
                self.client.set_knob(testid=knobs[lfo], value=0.75)
                time.sleep(0.4)
                held = engine_param_values([*KEYTRACK, *AUDIO])
                self.assertEqual({**before, AUDIO[lfo]: 1.0, KEYTRACK[lfo]: 0.75}, held)
                self.client.click(testid="btn-lfo-audio")
                time.sleep(0.4)
                self.assertEqual(0.0, engine_param_values([AUDIO[lfo]])[AUDIO[lfo]])

    def test_the_rate_is_shown_as_it_is_played_and_the_beat_takes_it_back(self):
        def rate():
            return self.client.control_state(["knob-lfo-rate"], valuetext=True)["knob-lfo-rate"]["valuetext"]
        self.engine((LFO_RATE, 2.0))
        self.assertTrue(rate().startswith("2.0"), rate())
        self.engine((AUDIO[0], 1.0))  # set from elsewhere: the button and the number follow
        self.assertTrue(rate().startswith("500"), rate())
        self.assertTrue(self.client.control_state(["btn-lfo-audio"])["btn-lfo-audio"]["on"])
        self.engine((LFO_SYNC, 1.0))
        self.assertTrue(rate().startswith("2.0"), rate())

    def test_the_six_knobs_stand_in_one_row_and_the_routes_under_them_are_in_sight(self):
        # A sixth knob in a row for five went to a row of its own, cut in half, and the routes under it were gone.
        for lfo, keytrack in ((1, "knob-lfo-keytrack"), (2, "knob-lfo-2-keytrack")):
            with self.subTest(lfo=lfo):
                self.client.click(testid=f"radio-lfo-{lfo}")
                time.sleep(0.3)
                shown = {c["testid"]: c for c in self.client.controls()}
                key = shown[keytrack]
                row = [name for name, c in shown.items() if name.startswith("knob-lfo") and abs(c["y"] - key["y"]) < 2]
                self.assertEqual(6, len(row), row)
                below = shown["btn-lfo-dest-cut"]
                pad = shown["pad-xy"]  # in the card under it
                self.assertLess(below["y"] + below["h"] / 2, pad["y"] - pad["h"] / 2, "the routes are under the edge of their card")

    def test_the_tabs_change_nothing_step_is_a_waveform_and_chaos_takes_a_free_slot(self):
        # A route of the player in slot 0: LFO 1 on the resonance, 0.5.
        self.engine((SLOT0, SRC_LFO1), (SLOT0 + 1, 1.0), (SLOT0 + 2, 0.5), (LFO_WAVE, 0.0))
        self.client.ws_log_start("set_param")
        for tab in ("step", "draw", "chaos", "mseg", "matrix", "lfo"):
            self.client.click(testid=f"tab-lfo-{tab}")
            time.sleep(0.25)
        self.assertEqual([], sent(self.client.ws_log_stop()), "six tab clicks sent something")
        self.client.ws_log_start("set_param")
        self.client.select(testid="select-lfo-waveform", value="Step")
        time.sleep(0.3)
        self.assertEqual([5.0], [v for i, v in sent(self.client.ws_log_stop()) if i == LFO_WAVE][-1:])
        self.client.select(testid="select-lfo-waveform", value="Sine")
        self.client.click(testid="tab-lfo-chaos")
        time.sleep(0.3)
        self.client.ws_log_start("set_param")
        self.client.click(testid="btn-chaos-route-cutoff")
        time.sleep(0.4)
        self.assertEqual([(SLOT0 + 3, 2.0), (SLOT0 + 4, 0.0), (SLOT0 + 5, 2.0)], sent(self.client.ws_log_stop()),
                         "chaos into slot 1 (source chaos, target cutoff, 2.0); slot 0 stays")
        amount = (self.client.control_state(["knob-chaos-amount"])["knob-chaos-amount"] or {}).get("value")
        self.assertAlmostEqual(2.0, amount, delta=1e-6)

    def test_a_full_sync_keeps_the_tab_and_the_lfo_shown(self):
        self.client.click(testid="tab-lfo-step")
        self.client.click(testid="radio-lfo-2")
        time.sleep(0.3)
        ws_send_text(self.sock, json.dumps({"cmd": "reset"}))  # the engine sends every value
        time.sleep(1.5)
        after = self.client.control_state(["tab-lfo-step", "tab-lfo-lfo", "radio-lfo-2"])
        try:
            self.assertTrue((after["tab-lfo-step"] or {}).get("on"), after)
            self.assertTrue((after["radio-lfo-2"] or {}).get("on"), after)
            self.assertFalse((after["tab-lfo-lfo"] or {}).get("on"), after)
        finally:
            self.client.click(testid="radio-lfo-1")
            self.client.click(testid="tab-lfo-lfo")


if __name__ == "__main__":
    unittest.main()
