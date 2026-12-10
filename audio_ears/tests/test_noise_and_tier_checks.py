"""The judgements of the colored_noise and quality_tiers suites, on takes made here.

Each take is what the engine would record if it did as promised (and, as a
counter-check, as it does where the code says it does not): silence, then the
note from LEAD_S on.
"""
import numpy as np
import pytest

from audio_ears.analyzers.objective.bands import colour_power
from audio_ears.core.reading import judge
from audio_ears.suites import colored_noise as cn
from audio_ears.suites import quality_tiers as qt

SR = 48000


class StandInTakes:
    """The recordings of one path, as a judge reads them."""

    path = "internal"

    def __init__(self, recordings: dict):
        self.recordings = recordings
        self.health_issues = []

    def stereo(self, name):
        left, right = self.recordings[name]
        return left, right, SR

    def mono(self, name):
        left, right, sr = self.stereo(name)
        return 0.5 * (left + right), sr

    def limit(self, internal, ur22):
        return internal


def _take(signal, right=None, lead_s=cn.LEAD_S):
    """Silence for `lead_s`, then the note; the same on both sides unless `right` is given."""
    pad = np.zeros(int(lead_s * SR))
    left = np.concatenate([pad, signal])
    return left, (left if right is None else np.concatenate([pad, right]))


def _noise(seconds, seed):
    return np.random.default_rng(seed).uniform(-1.0, 1.0, int(seconds * SR))


def _through(white, power):
    spectrum = np.fft.rfft(white)
    freqs = np.fft.rfftfreq(len(white), 1.0 / SR)
    return np.fft.irfft(spectrum * np.sqrt(power(freqs)), len(white))


def _t(seconds):
    return np.arange(int(seconds * SR)) / SR


NOISE_S = cn.SETTLE_S + cn.COLOUR_S + 0.3


def test_a_pink_noise_made_from_the_white_one_is_judged_pink():
    white = 0.25 * _noise(NOISE_S, 1)
    pink = 0.5 * _through(white, lambda f: colour_power(f, 1.0, SR, cn.INFRASONIC_HZ))
    takes = StandInTakes({"cn_white_for_pink": _take(white), "cn_pink": _take(pink)})
    result = judge("1-PinkColor", "quality", cn.judge_colour(takes, "pink"))
    assert result["passed"], result["detail"]
    assert len(result["readings"]) == 4


def test_a_brown_noise_flat_under_151_hz_as_the_engine_makes_it_is_not_brown():
    white = 0.25 * _noise(NOISE_S, 2)
    pole = 1.0 / 1.02

    def leaky(f):
        w = 2.0 * np.pi * f / SR
        return (1.0 - pole) ** 2 / (1.0 + pole * pole - 2.0 * pole * np.cos(w)) * colour_power(f, 0.0, SR, 10.0)

    brown = 3.0 * _through(white, leaky)
    takes = StandInTakes({"cn_white_for_brown": _take(white), "cn_brown": _take(brown)})
    result = judge("2-BrownColor", "quality", cn.judge_colour(takes, "brown"))
    assert not result["passed"]
    assert "brown_filter" in result["where"]


def test_the_stereo_noise_louder_than_the_mono_one_is_read_as_3_db_louder():
    seconds = cn.SETTLE_S + cn.STEREO_S + 0.3
    pink_l = _through(0.25 * _noise(seconds, 3), lambda f: colour_power(f, 1.0, SR, cn.INFRASONIC_HZ))
    pink_r = _through(0.25 * _noise(seconds, 4), lambda f: colour_power(f, 1.0, SR, cn.INFRASONIC_HZ))
    brown_l = _through(0.25 * _noise(seconds, 5), lambda f: colour_power(f, 2.0, SR, cn.INFRASONIC_HZ))
    brown_r = _through(0.25 * _noise(seconds, 6), lambda f: colour_power(f, 2.0, SR, cn.INFRASONIC_HZ))
    middle = np.sqrt(0.5)
    mono = _take(middle * pink_l)

    def loudness_reading(stereo_gain):
        takes = StandInTakes({"cn_stereo_pink_mono": mono,
                              "cn_stereo_pink": _take(stereo_gain * pink_l, stereo_gain * pink_r),
                              "cn_stereo_brown": _take(stereo_gain * brown_l, stereo_gain * brown_r)})
        readings = cn.judge_stereo(takes)
        assert len(readings) == 5
        return next(r for r in readings if "loudness" in r.what)

    # Each side at the level of the middle: as loud as mono (the right is
    # another sequence, a few hundredths of a decibel either way).
    assert loudness_reading(middle).measured == pytest.approx(0.0, abs=0.1)
    # Each side at full level, as the engine sends it: 3 dB more.
    louder = loudness_reading(1.0)
    assert louder.measured == pytest.approx(10 * np.log10(2), abs=0.1)
    assert louder.score < 9.0


def test_a_sub_on_the_divider_passes_and_one_half_a_cent_off_does_not():
    def takes(off_cents=0.0, which=None):
        recordings = {}
        for octave, divider in cn.SUB_OCTAVES.items():
            for name, note in cn.SUB_NOTES.items():
                cents = off_cents if (octave, name) == which else 0.0
                hz = cn._note_hz(note) / divider * 2 ** (cents / 1200)
                recordings[cn._sub_take(name, octave)] = _take(0.25 * np.sin(2 * np.pi * hz * _t(cn.SETTLE_S + 2.8)))
        return StandInTakes(recordings)

    good = judge("5-SubOctaves", "quality", cn.judge_sub_octaves(takes()))
    assert good["passed"], good["detail"]
    assert len(good["readings"]) == 6
    bad = judge("5-SubOctaves", "quality", cn.judge_sub_octaves(takes(0.5, (2, "C3"))))
    assert not bad["passed"]
    assert bad["detail"].startswith("sub 3 octaves under C3")


def _square(f0, seconds, naive=False):
    t = _t(seconds)
    amplitude = cn.VOICE_PEAK * cn.SUB_SHAPE_LEVEL
    if naive:
        return amplitude * np.where((t * f0) % 1.0 < 0.5, 1.0, -1.0)
    out = np.zeros(len(t))
    for k in range(1, int(20000.0 / f0) + 1, 2):
        out += 4.0 / (np.pi * k) * np.sin(2 * np.pi * k * f0 * t)
    return amplitude * out


def test_a_band_limited_square_sub_passes_and_one_drawn_naively_folds():
    f0 = cn._note_hz(cn.A4) / 2
    seconds = cn.SETTLE_S + cn.TONE_S + 0.3
    clean = judge("7-SubSquare", "quality", cn.judge_sub_shape(
        StandInTakes({cn._shape_take("square"): _take(_square(f0, seconds))}), "square"))
    assert clean["passed"], clean["detail"]
    naive = judge("7-SubSquare", "quality", cn.judge_sub_shape(
        StandInTakes({cn._shape_take("square"): _take(_square(f0, seconds, naive=True))}), "square"))
    assert not naive["passed"]
    assert "largest line between its harmonics" in naive["detail"]


def _saw(f0, seconds, delay_samples=0.0, phase=0.0, top_hz=16700.0, amplitude=0.18):
    t = _t(seconds) - delay_samples / SR
    out = np.zeros(len(t))
    for k in range(1, int(top_hz / f0) + 1):
        out += np.sin(2 * np.pi * k * (f0 * t + phase)) / k
    return amplitude * out


def test_oscillator_1_half_a_sample_late_at_high_is_found_at_high():
    f0 = qt._note_hz(qt.ALIGN_NOTE)
    seconds = qt.SETTLE_S + qt.TONE_S + 0.3
    right = _saw(f0, seconds, phase=0.37)
    recordings = {qt._align_take(tier): _take(_saw(f0, seconds, delay_samples=0.5 if tier == "high" else 0.0), right)
                  for tier in qt.TIERS}
    result = judge("3-Osc1WithOsc2", "quality", qt.judge_align(StandInTakes(recordings)))
    assert not result["passed"]
    assert result["detail"].startswith("high: how much later oscillator 1 comes")
    late = next(r for r in result["readings"] if r["what"].startswith("high: how much later"))
    assert late["measured"] == pytest.approx(0.5, abs=0.01)
    ultra = next(r for r in result["readings"] if r["what"].startswith("ultra: how much later"))
    assert abs(ultra["measured"]) < 0.005


def test_a_held_note_that_dips_when_the_tier_is_switched_is_found():
    f0 = qt._note_hz(qt.UNDER_NOTE)
    seconds = qt.SETTLE_S + qt.UNDER_S + 0.3
    t = _t(seconds)
    steady = 0.25 * np.sin(1.5 * np.pi * np.sin(2 * np.pi * f0 * t))
    clean = {qt._under_take(kind): _take(steady) for kind in qt.UNDER_SEQUENCES}
    good = judge("4-TierUnderNote", "quality", qt.judge_under(StandInTakes(clean)))
    assert good["passed"], good["detail"]
    # The second switch takes the distortion out for 30 ms and brings it back:
    # a dip of 1 dB, faded over 5 ms each way.
    at = qt.UNDER_AT_S[1]
    gain_db = -1.0 * np.clip(np.minimum((t - at) / 0.005, (at + 0.035 - t) / 0.005), 0.0, 1.0)
    dipped = dict(clean)
    dipped[qt._under_take("distortion")] = _take(steady * 10 ** (gain_db / 20))
    bad = judge("4-TierUnderNote", "quality", qt.judge_under(StandInTakes(dipped)))
    assert not bad["passed"]
    assert "distortion.zig" in bad["where"]


def test_a_tier_that_folds_back_more_than_it_promises_is_named():
    f0 = qt._note_hz(qt.ALIAS_NOTE)
    seconds = qt.SETTLE_S + qt.TONE_S + 0.3
    clean = _saw(f0, seconds, top_hz=20000.0)
    recordings = {qt._alias_take(tier): _take(clean) for tier in qt.TIERS}
    good = judge("1-AliasPerTier", "quality", qt.judge_alias(StandInTakes(recordings)))
    assert good["passed"], good["detail"]
    # Two lines between the harmonics at High, 50 and 56 dB under the strongest.
    t = _t(seconds)
    folded = (clean + 0.18 * 10 ** (-50 / 20) * np.sin(2 * np.pi * 2.5 * f0 * t)
              + 0.18 * 10 ** (-56 / 20) * np.sin(2 * np.pi * 4.5 * f0 * t))
    recordings[qt._alias_take("high")] = _take(folded)
    bad = judge("1-AliasPerTier", "quality", qt.judge_alias(StandInTakes(recordings)))
    assert not bad["passed"]
    assert bad["detail"].startswith("high:")
    readings = {r["what"]: r for r in bad["readings"]}
    largest = readings["high: the largest line between the harmonics, under the strongest"]
    # Read off the bins nearest to each line: up to half a decibel of the
    # window's scalloping (harmonics.py reads bin peaks).
    assert largest["measured"] == pytest.approx(50.0, abs=0.6)
    # The sum against the harmonics: (10^-5 + 10^-5.6) 0.0324 over 0.0324 times the sum of 1/k^2 for k to 9.
    harmonics = sum(1.0 / k ** 2 for k in range(1, 10))
    together = 10 * np.log10((10 ** -5.0 + 10 ** -5.6) / harmonics)
    assert readings["high: all that folds back below 20 kHz, under the harmonics"]["measured"] == pytest.approx(together, abs=0.6)
