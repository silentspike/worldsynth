#!/usr/bin/env python3
"""The EQ suite fails an EQ whose bands do something else than is set, and one whose gain steps.

Three models of a band are put through the measurements of the suite:

  before        in + (G - 1) bandpass, with the bandpass of the voice filter
                (1.68 in the middle of the band at this Q, not 1), and a gain
                that is taken over once a block
  transformed   the bell H(s) = (s² + (A/Q) s + 1) / (s² + s/(A Q) + 1),
                A = sqrt(G), through the bilinear transform, with a gain that
                glides (two lowpasses of 4 ms)
  matched       the filter matched to that bell (as the engine works it out,
                at twice the sample rate, its shelves matched z), with the
                same glide on gain, frequency and Q

Run: python3 -m unittest test_eq_suite -v
"""
import math
import unittest

import numpy as np

from audio_ears.suites import eq as suite
from audio_ears.suites.chorus_flanger_phaser import _note_hz

SR = 48000
BLOCK = 128
LEVEL = 0.65 * suite.VOLUME
OLD_K = 0.71
OLD_BANDPASS = 1.0 + (2.0 - OLD_K) * 0.15  # the level compensation of the voice filter


def band(signal: np.ndarray, band_hz, gain_db, model: str, q=suite.EQ_Q, shape: str = "bell", rate: float = SR) -> np.ndarray:
    """One band of the EQ over `signal` (at `rate`), its gain, frequency and Q set sample by sample."""
    n_total = len(signal)
    as_array = lambda v: v if isinstance(v, np.ndarray) else np.full(n_total, float(v))
    gain_db, band_hz, q = as_array(gain_db), as_array(band_hz), as_array(q)
    alpha = 1.0 - math.exp(-1.0 / (0.004 * rate))
    targets = np.stack([10.0 ** (gain_db / 20.0), np.log2(band_hz), np.log2(q)])
    first = targets[:, 0].copy()
    now = targets[:, 0].copy()
    out = np.empty_like(signal)
    z1 = z2 = 0.0
    tuned_for = None
    g = k = m0 = m1 = m2 = 0.0
    for n in range(n_total):
        if model == "before":
            if n % BLOCK == 0:
                now = targets[:, n].copy()
            if tuple(now) != tuned_for:
                g, k, m0, m1, m2 = math.tan(math.pi * band_hz[n] / rate), OLD_K, 1.0, (now[0] - 1.0) * OLD_BANDPASS, 0.0
                tuned_for = tuple(now)
        else:
            first += alpha * (targets[:, n] - first)
            now += alpha * (first - now)
            arrived = np.abs(now - targets[:, n]) < 1e-9
            now[arrived] = first[arrived] = targets[arrived, n]
            if tuple(now) != tuned_for:
                setting = (2.0 ** now[1], 20.0 * math.log10(now[0]))
                if model == "matched":
                    g, k, m0, m1, m2 = suite.band_filter(setting[0], setting[1], SR, 2.0 ** now[2], shape)
                else:
                    g, k, m0, m1, m2 = suite.transformed_filter(setting[0], setting[1], rate, 2.0 ** now[2])
                tuned_for = tuple(now)
        a1 = 1.0 / (1.0 + g * (g + k))
        v3 = signal[n] - z2
        v1 = a1 * z1 + g * a1 * v3
        v2 = z2 + g * a1 * z1 + g * g * a1 * v3
        z1 = 2.0 * v1 - z1
        z2 = 2.0 * v2 - z2
        out[n] = m0 * signal[n] + m1 * v1 + m2 * v2
    return out


def tone_at(hz: float, seconds: float, rate: float = SR) -> np.ndarray:
    return LEVEL * np.sin(2 * np.pi * hz * np.arange(int(rate * seconds)) / rate)


def tone(note: int, seconds: float) -> np.ndarray:
    return tone_at(_note_hz(note), seconds)


def steps(gain_at, seconds: float, count: int, rate: float = SR) -> np.ndarray:
    """A value set `count` + 1 times, evenly over the recording, as the suite does."""
    total = int(rate * seconds)
    index = np.minimum((np.arange(total) / total * count).astype(int), count)
    return np.array([gain_at(i / count) for i in range(count + 1)])[index]


def jumps(seconds: float, rate: float = SR) -> np.ndarray:
    total = int(rate * seconds)
    gain = np.empty(total)
    for share, gain_db in suite.JUMPS:
        gain[int(share * total):] = gain_db
    return gain


def recordings(model: str) -> dict:
    made = {}
    # The matched band runs at twice the rate, as in the engine; a sine far
    # below the half rate comes down by taking every other sample.
    rate = suite.band_rate(SR) if model == "matched" else SR
    down = int(round(rate / SR))

    def put(name, note, band_index, gain_db, seconds=2.0, octaves=0.0, hz=None, q=suite.EQ_Q, shape="bell", whole=None):
        signal = tone_at(_note_hz(note) * 2.0 ** octaves, seconds, rate)
        if band_index is None:
            made[name] = signal[::down]
            return
        gain = gain_db(seconds) if callable(gain_db) else gain_db
        where = suite.EQ_BANDS_HZ[band_index] if hz is None else hz
        made[name] = band(signal, where(seconds) if callable(where) else where, gain, model,
                          q(seconds) if callable(q) else q, shape, rate)[::down]

    for index, note in enumerate(suite.BAND_NOTES):
        put(f"eq_b{index + 1}_flat", note, None, 0.0)
        put(f"eq_b{index + 1}_up", note, index, suite.GAIN_DB)
        put(f"eq_b{index + 1}_down", note, index, -suite.GAIN_DB)
    held = suite.BAND_NOTES[suite.HELD_BAND]
    put("eq_neighbour", held, suite.NEIGHBOUR_BAND, suite.GAIN_DB)
    put("eq_skirt_flat", suite.SKIRT_NOTE, None, 0.0, octaves=suite.SKIRT_OCTAVES)
    put("eq_skirt_up", suite.SKIRT_NOTE, suite.SKIRT_BAND, suite.GAIN_DB, octaves=suite.SKIRT_OCTAVES)
    put("eq_skirt_down", suite.SKIRT_NOTE, suite.SKIRT_BAND, -suite.GAIN_DB, octaves=suite.SKIRT_OCTAVES)
    put("eq_moved_flat", suite.MOVED_NOTE, None, 0.0)
    put("eq_moved", suite.MOVED_NOTE, suite.MOVED_BAND, suite.MOVED_DB, hz=suite.MOVED_HZ, q=suite.MOVED_Q)
    for key, corner, note, shape in (("eq_low", suite.LOW_SHELF_HZ, suite.LOW_SHELF_NOTE, "low"),
                                     ("eq_high", suite.HIGH_SHELF_HZ, suite.HIGH_SHELF_NOTE, "high")):
        # The models without shelves stand for an EQ that cannot do them: a bell there.
        put(f"{key}_flat", note, None, 0.0)
        put(f"{key}_up", note, 0, suite.SHELF_DB, hz=corner, shape=shape)
        put(f"{key}_down", note, 0, -suite.SHELF_DB, hz=corner, shape=shape)
    put("eq_held_steady", held, suite.HELD_BAND, suite.GAIN_DB, 4.0)
    put("eq_held_ride", held, suite.HELD_BAND, lambda sec: steps(suite.ride_gain, sec, 160, rate), 4.0)
    put("eq_held_jump", held, suite.HELD_BAND, lambda sec: jumps(sec, rate), 4.0)
    put("eq_held_freq", held, suite.HELD_BAND, suite.GAIN_DB, 4.0, hz=lambda sec: steps(suite.ride_freq, sec, 160, rate))
    put("eq_held_q", held, suite.HELD_BAND, suite.GAIN_DB, 4.0, q=lambda sec: steps(suite.ride_q, sec, 160, rate))
    return made


MODELS = ("before", "transformed", "matched")


class EqSuite(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.judged = {}
        for model in MODELS:
            made = recordings(model)
            results = suite._judge(lambda name, made=made: (made[name], made[name], SR))
            cls.judged[model] = {result["name"]: result for result in results}
            for result in results:
                print(f"  {model:<11} {result['name']:<10} {result['objective_score']:>3}  {result['detail']}")

    def test_every_test_is_judged(self):
        for model in MODELS:
            self.assertEqual(set(self.judged[model]), set(suite.RECORDINGS))

    def test_the_notes_lie_in_their_bands(self):
        for hz, note in zip(suite.EQ_BANDS_HZ, suite.BAND_NOTES):
            self.assertLess(abs(math.log2(_note_hz(note) / hz)), 1 / 12)

    def test_the_bell_is_the_set_gain_in_the_middle_and_its_own_inverse(self):
        for sr in (44100, 48000, 96000):
            for hz in suite.EQ_BANDS_HZ:
                self.assertAlmostEqual(suite.bell_db(hz, hz, 12.0, sr), 12.0, places=8)
                self.assertAlmostEqual(suite.bell_db(1.3 * hz, hz, 9.0, sr) + suite.bell_db(1.3 * hz, hz, -9.0, sr), 0.0, places=8)
                self.assertAlmostEqual(suite.bell_db(1e-3, hz, 9.0, sr), 0.0, places=8)

    def test_the_bell_is_the_analog_bell_up_to_20_khz(self):
        # Before #483 (at the rate itself, the eight fixed bands): 0.234 dB at
        # 44.1 kHz, 0.144 dB at 48 kHz, 0.006 dB at 96 kHz. At twice the rate
        # below 80 kHz the eight bands are within what 96 kHz gave.
        for sr, limit in ((44100, 0.02), (48000, 0.02), (96000, 0.01)):
            worst = 0.0
            for band_hz in suite.EQ_BANDS_HZ:
                for gain_db in (-12.0, -6.0, 6.0, 12.0):
                    for hz in np.geomspace(20.0, 20000.0, 200):
                        worst = max(worst, abs(suite.bell_db(hz, band_hz, gain_db, sr) - suite.analog_bell_db(hz, band_hz, gain_db)))
            print(f"  matched bell at {sr} Hz: off the analog bell by {worst:.4f} dB at most")
            self.assertLess(worst, limit)

    def test_a_band_that_does_what_is_set_passes(self):
        for name in suite.RECORDINGS:
            self.assertEqual(self.judged["matched"][name]["objective_score"], 10, name)

    def test_a_band_that_does_something_else_fails(self):
        for index in range(len(suite.EQ_BANDS_HZ)):
            result = self.judged["before"][f"Band-{index + 1}"]
            self.assertLess(result["objective_score"], 8)
            # +12 dB set were +15.6 dB in the middle of the band.
            self.assertGreater(result["up_db"], 14.5)
        self.assertLess(self.judged["before"]["Neighbour"]["objective_score"], 8)

    def test_the_transformed_bell_is_right_in_the_middle_and_fails_on_the_skirt(self):
        for index in range(len(suite.EQ_BANDS_HZ) - 1):
            self.assertEqual(self.judged["transformed"][f"Band-{index + 1}"]["objective_score"], 10)
        skirt = self.judged["transformed"]["Skirt"]
        self.assertLess(skirt["objective_score"], 8)
        # 3.5 dB short of the bell at 16.7 kHz.
        self.assertLess(skirt["up_db"], suite.analog_bell_db(_note_hz(suite.SKIRT_NOTE) * 2.0, 12000, 12.0) - 3.0)

    def test_a_moved_band_and_the_shelves_pass_and_an_eq_without_them_fails(self):
        for name in ("Moved-Band", "Low-Shelf", "High-Shelf"):
            self.assertEqual(self.judged["matched"][name]["objective_score"], 10, name)
        # A band that stays a bell where a shelf is asked for is far off.
        for name in ("Low-Shelf", "High-Shelf"):
            self.assertLess(self.judged["transformed"][name]["objective_score"], 8, name)

    def test_a_shelf_is_the_analog_shelf_up_to_20_khz(self):
        for sr in (44100, 48000, 96000):
            worst = 0.0
            for corner in (30.0, 200.0, 1000.0, 5000.0, 12000.0, 19000.0):
                for q in (0.5, suite.EQ_Q, 2.8):
                    for gain_db in (-12.0, -3.0, 6.0, 12.0):
                        for high in (False, True):
                            for hz in np.geomspace(20.0, 20000.0, 120):
                                worst = max(worst, abs(suite.shelf_db(hz, corner, gain_db, sr, high, q) - suite.analog_shelf_db(hz, corner, gain_db, high, q)))
            print(f"  matched-z shelf at {sr} Hz: off the analog shelf by {worst:.3f} dB at most")
            self.assertLess(worst, 0.34)

    def test_a_frequency_or_q_that_glides_passes(self):
        for name in ("Freq-Ride", "Q-Ride"):
            self.assertEqual(self.judged["matched"][name]["objective_score"], 10, name)

    def test_a_gain_that_steps_fails_and_one_that_glides_passes(self):
        for name in ("Gain-Ride", "Gain-Jump"):
            self.assertLess(self.judged["before"][name]["objective_score"], 8, name)
            self.assertEqual(self.judged["matched"][name]["objective_score"], 10, name)


if __name__ == "__main__":
    unittest.main()
