#!/usr/bin/env python3
"""The distortion suite fails a shaper that folds back and steps, and passes one that does neither.

Two models of the effect are put through the measurements of the suite:

  before   what the engine did: one point between two samples on a straight
           line, the shaper at both, their mean; every control read once a
           block and used as it came
  after    the mean of the shaper between two samples, taken at eight or
           sixteen times the sample rate behind a steep lowpass; every control behind two
           lowpasses in a row, and the constant part of a shaper taken out
           at once when the shaper changes

Run: python3 -m unittest test_fx_distortion_suite -v
"""
import unittest

import numpy as np
from scipy.signal import firwin, resample_poly

from audio_ears.suites import fx_distortion as suite
from audio_ears.suites.chorus_flanger_phaser import _note_hz

SR = 48000
BLOCK = 128
LEVEL = 0.39  # of the tone that goes into the shaper: -8 dBFS


def tube(v):
    return np.where(v >= 0, 1.0 - np.exp(-np.maximum(v, 0)), np.maximum(-1.0, v * (27 + v * v) / (27 + 9 * v * v)))


def diode(v):
    return np.where(v >= 0, 0.85 * (1 - np.exp(-2.5 * np.maximum(v, 0))), -0.7 * (1 - np.exp(1.8 * np.minimum(v, 0))))


def tube_integral(v):
    square = np.minimum(v, 0) ** 2
    middle = square / 18 + (4 / 3) * np.log((27 + 9 * square) / 27)
    below = 0.5 + (4 / 3) * np.log(4.0) - (v + 3)
    return np.where(v >= 0, v + np.exp(-np.maximum(v, 0)) - 1, np.where(v >= -3, middle, below))


def diode_integral(v):
    above = 0.85 * (v + (np.exp(-2.5 * np.maximum(v, 0)) - 1) / 2.5)
    below = -0.7 * (v - (np.exp(1.8 * np.minimum(v, 0)) - 1) / 1.8)
    return np.where(v >= 0, above, below)


def fuzz_integral(v):
    a = np.abs(v)
    inner = 0.5 * a * a + (0.3 / np.pi) * (1 - np.cos(np.pi * a))
    turns = np.floor(a / 2)
    rest = a - 2 * turns
    below = np.where(rest > 1, -(1 + np.cos(np.pi * rest)) / np.pi, 0.0)
    return np.where(a <= 1, inner, 0.5 + 0.6 / np.pi + (a - 1) + 0.3 * (below - (2 / np.pi) * turns))


# name: the shaper and its integral from 0, as in src/dsp/effects/distortion.zig
SHAPERS = {
    "Tube": (tube, tube_integral),
    "Tape": (lambda v: v / (1 + np.abs(v)), lambda v: np.abs(v) - np.log1p(np.abs(v))),
    "Fuzz": (lambda v: np.clip(np.clip(v, -1, 1) + 0.3 * np.sin(np.pi * v), -1, 1), fuzz_integral),
    "Fold": (np.sin, lambda v: 1 - np.cos(v)),
    "Rectify": (lambda v: np.minimum(1.0, np.abs(v)),
                lambda v: np.where(np.abs(v) <= 1, 0.5 * v * np.abs(v), np.where(v > 0, v - 0.5, v + 0.5))),
    "Diode": (diode, diode_integral),
    "Clip": (lambda v: np.clip(v, -1, 1), lambda v: np.where(np.abs(v) <= 1, 0.5 * v * v, np.abs(v) - 0.5)),
}

# Eight times the sample rate, and sixteen for the rectifier, which has a
# corner at every level and needs it for the promise of the highest tier.
FACTORS = {name: 16 if name == "Rectify" else 8 for name in SHAPERS}
# Passes to 20 kHz, stops from 24 kHz by 140 dB.
STEEP = {factor: firwin(factor * 256 + 1, 22_000.0, window=("kaiser", 14.0), fs=SR * factor) for factor in (8, 16)}


def tone(note: int, seconds: float) -> np.ndarray:
    return LEVEL * np.sin(2 * np.pi * _note_hz(note) * np.arange(int(SR * seconds)) / SR)


def drive_of(control):
    return np.exp(3.0 * np.asarray(control, dtype=np.float64))


def behind(wet: np.ndarray, tone_control=1.0) -> np.ndarray:
    """What follows the shaper: the DC blocker at 5 Hz and the tone lowpass."""
    keep = 1.0 - 2.0 * np.pi * 5.0 / SR
    share = 1.0 - np.exp(-2.0 * np.pi * (200.0 + np.broadcast_to(tone_control, wet.shape) * 19800.0) / SR)
    out = np.empty_like(wet)
    before = blocked = toned = 0.0
    for i, value in enumerate(wet):
        blocked = value - before + keep * blocked
        before = value
        toned += share[i] * (blocked - toned)
        out[i] = toned
    return out


def shaped_before(x, shaper, drive):
    """The mean of the shaper at a sample and at the point halfway to the sample before."""
    shape, _ = shaper
    drive = np.broadcast_to(drive, x.shape)
    middle = 0.5 * (x + np.concatenate([[0.0], x[:-1]]))
    return 0.5 * (shape(middle * drive) + shape(x * drive))


def shaped_after(x, shaper, drive):
    """The mean of the shaper between two samples, far above the sample rate."""
    shape, integral = shaper
    factor = next(FACTORS[name] for name, known in SHAPERS.items() if known is shaper)
    drive = np.broadcast_to(drive, x.shape)
    # (resample_poly scales the filter by the factor itself.)
    driven = resample_poly(x, factor, 1, window=STEEP[factor]) * np.repeat(drive, factor)
    before = np.concatenate([[0.0], driven[:-1]])
    moved = driven - before
    apart = np.abs(moved) > 1e-7
    wet = np.where(apart, (integral(driven) - integral(before)) / np.where(apart, moved, 1.0), shape(0.5 * (driven + before)))
    return resample_poly(wet, 1, factor, window=STEEP[factor])


def per_block(control: np.ndarray) -> np.ndarray:
    """Read once a block and used as it came."""
    return np.repeat(control[::BLOCK], BLOCK)[:len(control)]


def smoothed(control: np.ndarray, tau_s=0.004) -> np.ndarray:
    """Two lowpasses in a row, as the engine has them."""
    alpha = 1.0 - np.exp(-1.0 / (tau_s * SR))
    out = np.empty_like(control)
    first = second = control[0]
    for i, value in enumerate(control):
        first += alpha * (value - first)
        second += alpha * (first - second)
        out[i] = second
    return out


def knob_ride(seconds=4.0, steps=160) -> np.ndarray:
    """A control as the suite turns it: 0 -> 1 -> 0 in 160 steps."""
    count = int(SR * seconds)
    index = np.minimum((np.arange(count) / count * steps).astype(int), steps)
    return 1.0 - np.abs(2.0 * index / steps - 1.0)


def recordings(after: bool) -> dict:
    shape = shaped_after if after else shaped_before
    glide = smoothed if after else per_block
    made: dict[str, np.ndarray] = {}

    for name, shaper in SHAPERS.items():
        for note in suite.ALIAS_NOTES:
            made[f"dist_{name.lower()}_n{note}"] = behind(shape(tone(note, 3.0), shaper, drive_of(suite.ALIAS_DRIVE)))

    # Neither model knows of tiers: the one folds back in all of them, the
    # other in none.
    for name in SHAPERS:
        for tier, _, _ in suite.TIERS:
            for note in suite.ALIAS_NOTES:
                made[suite._tier_recording(name, tier, note)] = made[f"dist_{name.lower()}_n{note}"]


    for note in suite.CLEAN_NOTES:
        made[f"dist_plain_n{note}"] = tone(note, 3.0)
        made[f"dist_clean_n{note}"] = behind(shape(tone(note, 3.0), SHAPERS["Clip"], 1.0))

    held = tone(suite.HELD, 4.0)
    for name, _ in suite.SWITCHED:
        made[f"dist_held_{name.lower()}"] = behind(shape(held, SHAPERS[name], drive_of(0.5)))
    made["dist_drive_ride"] = behind(shape(held, SHAPERS["Tape"], drive_of(glide(knob_ride()))))
    made["dist_tone_ride"] = behind(shape(held, SHAPERS["Tape"], drive_of(0.5)), glide(knob_ride()))

    # One shaper in the place of another at 1, 2 and 3 s: from one block to
    # the next, or with the shaped sound taken out for the moment.
    order = [name for name, _ in suite.SWITCHED] + [suite.SWITCHED[0][0]]
    switched = np.zeros_like(held)
    for index, name in enumerate(order):
        wet = shape(held, SHAPERS[name], drive_of(0.5))
        if after:
            wet = wet - wet[SR:].mean()
        present = np.zeros_like(held)
        present[index * SR:(index + 1) * SR if index < 3 else None] = 1.0
        if after:
            # In only once the one before is out: the product of two glides.
            inside = np.zeros_like(held)
            inside[index * SR + int(0.07 * SR):((index + 1) * SR if index < 3 else None)] = 1.0
            present = smoothed(present) * smoothed(inside)
        switched += present * wet
    made["dist_shaper_switch"] = behind(switched)
    return made


class DistortionSuite(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.judged = {}
        for after in (False, True):
            made = recordings(after)
            results = suite._judge(lambda name, made=made: (made[name] * 0.5, made[name] * 0.5, SR))
            cls.judged[after] = {result["name"]: result for result in results}
            for result in results:
                print(f"  {'after ' if after else 'before'} {result['name']:<15} {result['objective_score']:>3}  {result['detail']}")

    def test_every_test_is_judged(self):
        for after in (False, True):
            self.assertEqual(set(self.judged[after]), set(suite.RECORDINGS))

    def test_folding_fails_before_and_passes_after(self):
        for name in SHAPERS:
            self.assertLess(self.judged[False][f"{name}-Alias"]["objective_score"], 8, name)
            self.assertGreaterEqual(self.judged[True][f"{name}-Alias"]["objective_score"], 9, name)

    def test_the_level_of_a_sound_left_alone(self):
        # Before: a quarter of the sample before in every sample, 2.2 dB down at 12.5 kHz.
        self.assertLess(self.judged[False]["Clean-Level"]["objective_score"], 8)
        self.assertGreater(self.judged[False]["Clean-Level"]["level_error_db"], 2.0)
        self.assertGreaterEqual(self.judged[True]["Clean-Level"]["objective_score"], 9)

    def test_a_drive_that_steps_fails_and_one_that_glides_passes(self):
        self.assertLess(self.judged[False]["Drive-Ride"]["objective_score"], 8)
        self.assertEqual(self.judged[True]["Drive-Ride"]["objective_score"], 10)

    def test_a_shaper_put_in_from_one_block_to_the_next_fails(self):
        self.assertLess(self.judged[False]["Shaper-Switch"]["objective_score"], 8)
        self.assertEqual(self.judged[True]["Shaper-Switch"]["objective_score"], 10)

    def test_the_higher_tiers_are_judged_as_the_first(self):
        for tier in ("High", "Ultra"):
            self.assertLess(self.judged[False][f"{tier}-Alias"]["objective_score"], 8)
            self.assertEqual(self.judged[True][f"{tier}-Alias"]["objective_score"], 10)

    def test_a_promise_is_kept_or_not(self):
        self.assertLess(self.judged[False]["Tier-Promise"]["objective_score"], 8)
        self.assertEqual(self.judged[True]["Tier-Promise"]["objective_score"], 10)

    def test_the_tone_gliding_passes(self):
        self.assertEqual(self.judged[True]["Tone-Ride"]["objective_score"], 10)

    def test_a_tone_on_its_line_alone_has_nothing_off_it(self):
        signal = tone(96, 3.0)
        self.assertLess(suite.off_harmonics_db(signal, SR, _note_hz(96)), -150.0)
        # A second tone 300 Hz off the first, 40 dB below it, is found at that level.
        other = 0.01 * LEVEL * np.sin(2 * np.pi * (_note_hz(96) + 300.0) * np.arange(len(signal)) / SR)
        self.assertAlmostEqual(suite.off_harmonics_db(signal + other, SR, _note_hz(96)), -40.0, delta=0.1)


class PeriodAgainstPeriod(unittest.TestCase):
    """The click test of the older distortion suite: edges of the wave are not clicks, a click is."""

    def setUp(self):
        from audio_ears.suites.distortion import off_period_peaks
        self.peaks = off_period_peaks
        self.hz = _note_hz(60)
        # A square of every harmonic up to 20 kHz: two steep edges in every
        # period, as a saw driven hard has them. (Limited to 20 kHz as what
        # the engine puts out is; an edge that is not jumps by a whole
        # sample from one period to another.)
        t = np.arange(int(1.2 * SR)) / SR
        self.wave = np.zeros(len(t))
        for harmonic in range(1, int(20_000.0 / self.hz) + 1, 2):
            self.wave += 0.8 * np.sin(2 * np.pi * harmonic * self.hz * t) / harmonic

    def test_the_edges_of_the_wave_are_not_clicks(self):
        peaks = self.peaks(self.wave, SR, self.hz)
        self.assertEqual(int(np.sum(peaks > 3.0 * np.median(peaks))), 0)

    def test_a_click_is_found(self):
        clicked = self.wave.copy()
        # 0.05 on a wave that swings by 1.3: five times what its periods
        # differ by anyway (0.011, from the fraction of a sample the
        # comparison is off).
        clicked[len(clicked) // 2] += 0.05
        peaks = self.peaks(clicked, SR, self.hz)
        # Once where it is and once a few periods on, where it is missing.
        self.assertEqual(int(np.sum(peaks > 3.0 * np.median(peaks))), 2)


if __name__ == "__main__":
    unittest.main()
