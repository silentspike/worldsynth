#!/usr/bin/env python3
"""The oscillator card shows and sends what the engine plays (#539: PWM, warps and unison per engine).

End-to-end: needs the engine and one UI window with the test harness. What
the UI sends is logged by the harness (ws_log); the sound is recorded from
the engine (audio_ears.core.capture.record_and_load).

Before #539 the PWM button set nothing the engine read (no change in the
sound), and the warp and unison controls showed on engines that ignore
them.

Run: WORLDSYNTH_WS_HOST=127.0.0.1 python3 -m unittest test_ui_osc_controls -v
"""
import json
import time
import unittest

import numpy as np

from audio_ears.core.capture import record_and_load
from audio_ears.core.ws import start_drain, ws_connect, ws_send_text
from ui_test import UITestClient

WARP1_MODE, WARP1_AMOUNT, WARP2_MODE, WARP2_AMOUNT = 140, 141, 196, 197
PWM = 4

# engine (waveform): (warps and PWM shown, unison shown)
SHOWN = {
    ("Subtractive", "Saw"): (True, True),
    ("Subtractive", "Noise"): (True, False),
    ("Wavetable", None): (True, True),
    ("Phase Distortion", None): (False, True),
    ("Granular", None): (False, False),
    ("Physical", None): (False, False),
    ("Formant", None): (False, False),
}


def sent(log):
    return [(int(e["id"]), float(e["value"])) for e in log.get("log", []) if e.get("type") == "set_param"]


def harmonic_db(sig, sr, f0, k):
    spec = np.abs(np.fft.rfft(sig * np.hanning(len(sig))))
    freqs = np.fft.rfftfreq(len(sig), 1.0 / sr)
    band = (freqs > f0 * k * 0.97) & (freqs < f0 * k * 1.03)
    return 20 * np.log10(spec[band].max() + 1e-12)


class OscControls(unittest.TestCase):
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

    def take(self, name):
        send = lambda t: ws_send_text(self.sock, t)
        self.engine_note(True)
        time.sleep(0.3)
        sig, sr = record_and_load(send, name, 0.5)
        self.engine_note(False)
        time.sleep(0.2)
        return sig, sr

    def engine_note(self, on):
        ws_send_text(self.sock, json.dumps({"cmd": "note_on" if on else "note_off", "id": 57, "val": 100}))

    def test_the_pwm_button_puts_the_warp_in_a_slot_and_the_sound_follows(self):
        ws_send_text(self.sock, json.dumps({"cmd": "reset"}))
        time.sleep(1.0)
        for pid in (WARP1_MODE, WARP1_AMOUNT, WARP2_MODE, WARP2_AMOUNT):
            self.engine(pid, 0.0)
        time.sleep(0.6)
        self.client.click(testid="radio-layer-a")
        plain, sr = self.take("ui539_pwm_off")
        self.client.ws_log_start("set_param")
        self.client.click(testid="btn-osc-1-pwm")
        time.sleep(0.4)
        on = sent(self.client.ws_log_stop())
        state = self.client.control_state(["btn-osc-1-pwm", "select-osc-1-warp-1"])
        pulsed, _ = self.take("ui539_pwm_on")
        self.client.ws_log_start("set_param")
        self.client.click(testid="btn-osc-1-pwm")
        time.sleep(0.4)
        off = sent(self.client.ws_log_stop())

        self.assertEqual([(WARP1_MODE, float(PWM)), (WARP1_AMOUNT, 0.5)], on)
        self.assertTrue((state["btn-osc-1-pwm"] or {}).get("on"))
        self.assertEqual(str(PWM), str((state["select-osc-1-warp-1"] or {}).get("value")))
        self.assertEqual([(WARP1_MODE, 0.0)], off)
        # The sound: a saw at 220 Hz has its second partial 6 dB under the
        # first; a pulse of width 0.25 (PWM at 0.5) moves it.
        f0 = 220.0
        for sig in (plain, pulsed):
            self.assertGreater(20 * np.log10(np.sqrt(np.mean(sig ** 2)) + 1e-12), -60.0, "a take is silent")
        d_plain = harmonic_db(plain, sr, f0, 2) - harmonic_db(plain, sr, f0, 1)
        d_pulsed = harmonic_db(pulsed, sr, f0, 2) - harmonic_db(pulsed, sr, f0, 1)
        self.assertGreater(abs(d_pulsed - d_plain), 1.0,
                           f"h2 against h1: {d_plain:.2f} dB without PWM, {d_pulsed:.2f} dB with it")

    def test_warps_pwm_and_unison_show_on_the_engines_that_take_them(self):
        self.client.click(testid="radio-layer-a")
        try:
            for (engine, wave), (warps, unison) in SHOWN.items():
                with self.subTest(engine=engine, wave=wave):
                    self.client.select(testid="select-osc-1-engine", value=engine)
                    if wave:
                        time.sleep(0.2)
                        self.client.select(testid="select-osc-1-waveform", value=wave)
                    time.sleep(0.4)
                    # control_state reaches every control; the layout stops at a depth of
                    # eight, deeper than the PWM button (TestHarness handleControlState).
                    wanted = ["select-osc-1-warp-1", "btn-osc-1-pwm", "knob-osc-1-uni",
                              "select-osc-1-uni-curve", "knob-osc-1-level", "knob-osc-1-detune"]
                    ids = {k for k, v in self.client.control_state(wanted).items() if v is not None}
                    self.assertEqual(warps, "select-osc-1-warp-1" in ids, "warp 1")
                    self.assertEqual(warps, "btn-osc-1-pwm" in ids, "PWM")
                    self.assertEqual(unison, "knob-osc-1-uni" in ids, "unison")
                    self.assertEqual(unison, "select-osc-1-uni-curve" in ids, "unison curve")
                    self.assertIn("knob-osc-1-level", ids)
                    self.assertIn("knob-osc-1-detune", ids)
        finally:
            self.client.select(testid="select-osc-1-engine", value="Subtractive")
            time.sleep(0.2)
            self.client.select(testid="select-osc-1-waveform", value="Saw")


if __name__ == "__main__":
    unittest.main()
