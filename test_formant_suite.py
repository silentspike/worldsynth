#!/usr/bin/env python3
"""The formant suite fails a vowel that is not the vowel of the table, and a control that steps.

Three models of the effect are put through the measurements of the suite:

  bells       five bells in series as the engine builds them, controls gliding
  bandpasses  the usual formant filter: five bandpasses side by side with the
              levels of the table
  stepping    the bells, with the controls taken over once a block

Run: python3 -m unittest test_formant_suite -v
"""
import math
import unittest

import numpy as np
from scipy.signal import lfilter

from audio_ears.suites import formant as suite
from audio_ears.suites.chorus_flanger_phaser import _note_hz

SR = 48000
BLOCK = 128
LEVEL = 0.05


def bells_static(signal, setting):
    """The five bells as fixed filters."""
    hz, width, gain, level = suite.shape_at(*setting)
    out = signal
    for peak, bw, gain_db in zip(hz, width, gain):
        g = math.tan(math.pi * peak / SR)
        k = (math.tan(math.pi * (peak + bw / 2) / SR) - math.tan(math.pi * (peak - bw / 2) / SR)) / g
        big = 10.0 ** (gain_db / 20.0)
        b = [1 + k * big * g + g * g, 2 * g * g - 2, 1 - k * big * g + g * g]
        a = [1 + k * g + g * g, 2 * g * g - 2, 1 - k * g + g * g]
        out = lfilter(b, a, out)
    return out * 10.0 ** (level / 20.0)


def bandpasses_static(signal, setting):
    """Five bandpasses side by side with the levels of the table (voice and sharpness as the bells have them)."""
    hz, width, _gain, _level = suite.shape_at(*setting)
    place = min(max(setting[0], 0.0), 1.0) * 4.0
    lower = int(min(3, math.floor(place)))
    levels = suite.VOICES["tenor"][lower][1]
    out = np.zeros_like(signal)
    for peak, bw, level_db in zip(hz, width, levels):
        g = math.tan(math.pi * peak / SR)
        k = (math.tan(math.pi * (peak + bw / 2) / SR) - math.tan(math.pi * (peak - bw / 2) / SR)) / g
        b = [k * g, 0.0, -k * g]
        a = [1 + k * g + g * g, 2 * g * g - 2, 1 - k * g + g * g]
        out = out + setting[3] * 10.0 ** (level_db / 20.0) * lfilter(b, a, signal)
    return out + (1.0 - setting[3]) * signal


def bells_moving(signal, vowel, mix, glide: bool):
    """The bells sample by sample with vowel and mix set as arrays, as the engine runs them."""
    alpha = 1.0 - math.exp(-16.0 / (0.004 * SR))
    alpha_move = 1.0 - math.exp(-16.0 / (0.030 * SR))   # vowel and voice: the formants move slower
    z1 = [0.0] * 5
    z2 = [0.0] * 5
    out = np.empty_like(signal)
    v_first = v_now = float(vowel[0])
    m_first = m_now = float(mix[0])
    now = aim = None
    step = None
    for n in range(len(signal)):
        if glide:
            if n % 16 == 0:
                v_first += alpha_move * (vowel[n] - v_first)
                v_now += alpha_move * (v_first - v_now)
                m_first += alpha * (mix[n] - m_first)
                m_now += alpha * (m_first - m_now)
                aim = tuned(v_now, m_now)
                if now is None:
                    now = list(aim)
                step = [(a - c) / 16.0 for a, c in zip(aim, now)]
            now = [c + s for c, s in zip(now, step)]
        elif n % BLOCK == 0:
            now = list(tuned(float(vowel[n]), float(mix[n])))
        x = signal[n]
        for b in range(5):
            g, k, lift = now[3 * b], now[3 * b + 1], now[3 * b + 2]
            a1 = 1.0 / (1.0 + g * (g + k))
            v3 = k * x - z2[b]
            v1 = a1 * z1[b] + g * a1 * v3
            v2 = z2[b] + g * a1 * z1[b] + g * g * a1 * v3
            z1[b] = 2.0 * v1 - z1[b]
            z2[b] = 2.0 * v2 - z2[b]
            x += lift * v1
        out[n] = x * now[15]
    return out


def tuned(vowel, mix):
    hz, width, gain, level = suite.shape_at(vowel, 0.0, 0.0, mix)
    flat = []
    for peak, bw, gain_db in zip(hz, width, gain):
        g = math.tan(math.pi * peak / SR)
        k = (math.tan(math.pi * (peak + bw / 2) / SR) - math.tan(math.pi * (peak - bw / 2) / SR)) / g
        flat += [g, k, 10.0 ** (gain_db / 20.0) - 1.0]
    return flat + [10.0 ** (level / 20.0)]


def saw(note, seconds):
    hz = _note_hz(note)
    t = np.arange(int(SR * seconds)) / SR
    out = np.zeros_like(t)
    for harmonic in range(1, int(20000 / hz) + 1):
        out += np.sin(2 * np.pi * harmonic * hz * t) / harmonic
    return LEVEL * out


def jumping(start, plan, seconds):
    """A control held at `start` and set to the values of `plan` at its shares of the recording."""
    total = int(SR * seconds)
    out = np.full(total, float(start))
    for share, value in plan:
        out[int(share * total):] = value
    return out


def recordings(model: str) -> dict:
    probe = saw(suite.PROBE, 3.0)
    made = {"fmt_dry": probe}
    for name, setting in suite.SETTINGS:
        made[f"fmt_{name.lower().replace('-', '_')}"] = bandpasses_static(probe, setting) if model == "bandpasses" else bells_static(probe, setting)
    held = LEVEL * np.sin(2 * np.pi * _note_hz(suite.HELD) * np.arange(4 * SR) / SR)
    ones = np.ones(len(held))
    glide = model != "stepping"
    made["fmt_held_steady"] = bells_moving(held, 0.0 * ones, ones, glide)
    made["fmt_held_far"] = bells_moving(held[:3 * SR], ones[:3 * SR], ones[:3 * SR], glide)
    made["fmt_held_off"] = held[:3 * SR].copy()
    made["fmt_held_vowel"] = bells_moving(held, jumping(0.0, suite.VOWEL_JUMPS, 4.0), ones, glide)
    made["fmt_held_mix"] = bells_moving(held, 0.0 * ones, jumping(1.0, suite.MIX_JUMPS, 4.0), glide)
    return made


MODELS = ("bells", "bandpasses", "stepping")


class FormantSuite(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.judged = {}
        for model in MODELS:
            made = recordings(model)
            results = suite._judge(lambda name, made=made: (made[name], made[name], SR))
            cls.judged[model] = {result["name"]: result for result in results}
            for result in results:
                print(f"  {model:<10} {result['name']:<14} {result['objective_score']:>3}  {result['detail']}")

    def test_every_test_is_judged(self):
        for model in MODELS:
            self.assertEqual(set(self.judged[model]), set(suite.RECORDINGS))

    def test_the_gains_solved_here_give_the_levels_of_the_table(self):
        for voice in suite.VOICE_ORDER:
            for index, (freqs, levels, widths) in enumerate(suite.VOICES[voice]):
                gains = suite._SOLVED[voice][index]
                for at, level, gain in zip(freqs, levels, gains):
                    got = sum(10.0 * math.log10(suite._bell_power(at, f, w, 10.0 ** (g / 20.0))) for f, w, g in zip(freqs, widths, gains))
                    wanted = max(0.0, suite.FLOOR_DB + level)
                    if gain > 0.0:
                        self.assertAlmostEqual(got, wanted, places=3)
                    else:
                        self.assertGreaterEqual(got, wanted)
                        self.assertLess(got - wanted, 3.5)

    def test_the_formula_is_the_table_at_the_first_formant(self):
        # Tenor A in full: 24 dB at 650 Hz, less the 9.6 dB the whole is turned down by.
        self.assertAlmostEqual(float(suite.response_db(650.0, SR, 0.0)), 24.0 - 9.6, delta=0.05)
        self.assertAlmostEqual(float(suite.response_db(650.0, SR, 0.0, depth=0.0)), 0.0, places=9)

    def test_the_bells_pass_everything(self):
        for name in suite.RECORDINGS:
            self.assertEqual(self.judged["bells"][name]["objective_score"], 10, name)

    def test_bandpasses_side_by_side_are_not_the_vowel(self):
        failed = [name for name, _ in suite.SETTINGS if self.judged["bandpasses"][name]["objective_score"] < 8]
        self.assertEqual(len(failed), len(suite.SETTINGS))

    def test_controls_that_step_fail_the_jumps(self):
        for name in ("Vowel-Jump", "Mix-Jump"):
            self.assertLess(self.judged["stepping"][name]["objective_score"], 8, name)


if __name__ == "__main__":
    unittest.main()
