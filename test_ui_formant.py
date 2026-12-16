#!/usr/bin/env python3
"""The filter section shows the formant filter as it now plays (WP-444).

End-to-end: needs the engine of this tree and one UI window with the test
harness. Two things are held:

1. Names. With filter 1 on Formant the cutoff knob says "Place" and the
   resonance knob "Sharp" (they move and narrow the formants); a label over
   the curve names the vowel the morph stands nearest to, following the
   engine's morph also when another client sets it. Back on SVF they say
   "Cutoff" and "Reso" again and the vowel is gone.
2. The curve is what the engine plays. The curve is drawn from
   ui/src/lib/utils/formant.ts; white noise goes through the engine's
   formant filter at three settings (vowel, place, sharpness), and the
   spectrum of what comes out, against that of the same noise through the
   filter as sung, must have the shape formant.ts computes for the
   difference: the two curves' difference against the recordings' (both in
   dB, 200 Hz..6 kHz, a third of an octave each, the curve's power averaged
   over the same FFT bins) at most 1.5 dB apart. The noise and everything
   after the filter divide out.

Run: WORLDSYNTH_WS_HOST=127.0.0.1 WORLDSYNTH_WS_PORT=9190 python3 -m unittest test_ui_formant -v
"""
import json
import os
import pathlib
import subprocess
import time
import unittest

import numpy as np

from audio_ears.core.capture import record_and_load
from audio_ears.core.ws import engine_param_values, start_drain, ws_connect, ws_send_text
from ui_test import UITestClient

OSC1_ENGINE, NOISE = 10, 4
NOISE_COLOR = 191
FILTER_TYPE, CUTOFF, RESO, DRIVE, MORPH, KEYTRACK = 30, 31, 32, 33, 39, 48
FENV_AMOUNT = 273
FORMANT = 3

HERE = pathlib.Path(__file__).resolve().parent
NODE = os.environ.get("NODE", str(pathlib.Path.home() / ".local/opt/node-v26.13.1-linux-x64/bin/node"))


def curve_db(morph, cutoff, reso, freqs):
    """formant.ts's level in dB at `freqs`: what the curve draws."""
    js = (
        "import('" + str(HERE / "ui/src/lib/utils/formant.ts") + "').then(({formantShape, formantLevelDb}) => {"
        f"const s = formantShape({morph}, {cutoff}, {reso});"
        f"console.log(JSON.stringify({json.dumps(list(map(float, freqs)))}.map(f => formantLevelDb(s, f))));"
        "});"
    )
    out = subprocess.run([NODE, "--input-type=module", "-e", js], capture_output=True, text=True, check=True, timeout=30)
    return np.array(json.loads(out.stdout))


N_FFT = 8192


def bin_freqs(sr):
    return np.fft.rfftfreq(N_FFT, 1.0 / sr)


def third_octave_power_db(power, freqs, centres):
    """The mean of `power` (per FFT bin) in a third of an octave around each centre, in dB."""
    out = []
    for c in centres:
        band = (freqs >= c * 2 ** (-1 / 6)) & (freqs < c * 2 ** (1 / 6))
        out.append(10 * np.log10(power[band].mean() + 1e-30))
    return np.array(out)


def third_octave_db(sig, sr, centres):
    """The level of `sig` in a third of an octave around each centre (Welch, 8192, half overlap)."""
    win = np.hanning(N_FFT)
    frames = [sig[i:i + N_FFT] * win for i in range(0, len(sig) - N_FFT, N_FFT // 2)]
    power = np.mean([np.abs(np.fft.rfft(f)) ** 2 for f in frames], axis=0)
    return third_octave_power_db(power, bin_freqs(sr), centres)


def curve_third_octave_db(morph, cutoff, reso, sr, centres):
    """The curve's power averaged over the same bins as a recording's: a sharp
    formant narrower than a third of an octave counts as it sounds in it."""
    freqs = bin_freqs(sr)
    lo, hi = centres[0] * 2 ** (-1 / 6), centres[-1] * 2 ** (1 / 6)
    sel = (freqs >= lo) & (freqs < hi)
    power = np.zeros_like(freqs)
    power[sel] = 10 ** (curve_db(morph, cutoff, reso, freqs[sel]) / 10)
    return third_octave_power_db(power, freqs, centres)


class FormantDisplay(unittest.TestCase):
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

    def shown(self):
        return self.client.control_state(["knob-label-filter-cutoff", "knob-label-filter-reso", "label-filter-vowel"])

    @staticmethod
    def text(entry):
        return (entry or {}).get("text")

    def test_the_knobs_and_the_vowel_say_what_the_formant_filter_does(self):
        ws_send_text(self.sock, json.dumps({"cmd": "reset"}))
        time.sleep(0.5)
        self.client.click(testid="tab-filter-1")
        self.client.select(testid="select-filter-1-type", value="Formant")
        time.sleep(0.4)
        self.assertEqual(engine_param_values([FILTER_TYPE]).get(FILTER_TYPE), FORMANT, "the select puts the engine's filter on Formant")
        s = self.shown()
        self.assertEqual("Place", self.text(s["knob-label-filter-cutoff"]), s)
        self.assertEqual("Sharp", self.text(s["knob-label-filter-reso"]), s)
        self.assertEqual("VOWEL A", self.text(s["label-filter-vowel"]), s)
        # Another client moves the morph: the label follows the engine.
        for morph, vowel in ((0.25, "E"), (0.5, "I"), (0.7, "O"), (1.0, "U")):
            self.engine(MORPH, morph)
            time.sleep(0.4)
            self.assertEqual(f"VOWEL {vowel}", self.text(self.shown()["label-filter-vowel"]), f"morph {morph}")
        self.client.screenshot("wp444-formant-filter")
        self.client.select(testid="select-filter-1-type", value="SVF")
        time.sleep(0.4)
        s = self.shown()
        self.assertEqual("Cutoff", self.text(s["knob-label-filter-cutoff"]), s)
        self.assertEqual("Reso", self.text(s["knob-label-filter-reso"]), s)
        self.assertIsNone(s["label-filter-vowel"], "no vowel without the formant filter")

    def take(self, name, morph, cutoff, reso):
        for pid, val in ((FILTER_TYPE, FORMANT), (MORPH, morph), (CUTOFF, cutoff), (RESO, reso)):
            self.engine(pid, val)
        time.sleep(0.4)
        send = lambda t: ws_send_text(self.sock, t)
        ws_send_text(self.sock, json.dumps({"cmd": "note_on", "id": 60, "val": 100}))
        time.sleep(0.4)
        sig, sr = record_and_load(send, name, 6.0)
        ws_send_text(self.sock, json.dumps({"cmd": "note_off", "id": 60, "val": 0}))
        time.sleep(0.4)
        mono = sig.mean(axis=1) if sig.ndim == 2 else sig
        self.assertGreater(20 * np.log10(np.sqrt(np.mean(mono ** 2)) + 1e-12), -60, f"{name}: the take is not silent")
        return mono, sr

    def test_the_curve_is_what_the_engine_plays(self):
        ws_send_text(self.sock, json.dumps({"cmd": "reset"}))
        time.sleep(0.5)
        # White noise, the filter alone shapes it: no key tracking, no envelope, no drive.
        for pid, val in ((OSC1_ENGINE, NOISE), (NOISE_COLOR, 0), (KEYTRACK, 0), (FENV_AMOUNT, 0), (DRIVE, 0)):
            self.engine(pid, val)
        centres = 200 * 2 ** (np.arange(0, 15) / 3)  # 200 Hz .. 6.4 kHz
        ref_sig, sr = self.take("wp444-formant-sung", 0.0, 1000, 0.0)
        ref_rec = third_octave_db(ref_sig, sr, centres)
        ref_curve = curve_third_octave_db(0.0, 1000, 0.0, sr, centres)
        worst = []
        for name, morph, cutoff, reso in (("wp444-formant-o-sharp", 0.75, 1000, 0.8),
                                          ("wp444-formant-i-high", 0.5, 2500, 0.3),
                                          ("wp444-formant-ae-low", 0.125, 400, 0.5)):
            sig, sr = self.take(name, morph, cutoff, reso)
            rec = third_octave_db(sig, sr, centres) - ref_rec
            want = curve_third_octave_db(morph, cutoff, reso, sr, centres) - ref_curve
            # A gain both share (the level after the filter) divides out.
            off = np.median(rec - want)
            err = np.abs(rec - want - off)
            worst.append((name, float(err.max()), float(centres[err.argmax()])))
            self.assertLessEqual(err.max(), 1.5, f"{name}: the curve is {err.max():.2f} dB from the engine at {centres[err.argmax()]:.0f} Hz "
                                 f"(recorded {np.round(rec - off, 1).tolist()}, curve {np.round(want, 1).tolist()})")
        print("curve against engine (dB, worst third-octave):", worst)


if __name__ == "__main__":
    unittest.main()
