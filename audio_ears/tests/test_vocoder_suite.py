"""The vocoder suite's shape measure (WP-451): noise through the true envelope
of a vowel comes out within 1 dB of it (the floor of the measure), the same
noise through another vowel's envelope does not."""
import math

import numpy as np
from scipy import signal as sg

from audio_ears.suites import vocoder as v

SR = 44100


def _shaped(vowel: str) -> np.ndarray:
    x = np.random.default_rng(1).standard_normal(2 * SR)
    pole = math.exp(-2 * math.pi * 100 / SR)
    for _ in range(2):
        x = sg.lfilter([1 - pole], [1, -pole], x)
    for f, bw in zip(*v.VOWELS[vowel]):
        b, a = v._resonator(f, bw, SR)
        x = sg.lfilter(b, a, x)
    return x[SR // 2:]


def test_noise_through_a_vowels_envelope_is_that_vowel():
    for vowel in "aiu":
        assert v.shape_off_db(_shaped(vowel), SR, vowel) < 1.0


def test_another_vowel_is_far_from_it():
    assert v.shape_off_db(_shaped("i"), SR, "a") > 5.0


def test_the_envelope_shift_is_measured_over_the_whole_envelope():
    # Noise through /a/'s envelope moved by s semitones: the measure gives s,
    # where the first peak jumped (its second harmonic is 1.1 dB under F1).
    import numpy as np
    from audio_ears.suites import vocoder as v
    sr = 48000
    n = np.random.default_rng(1).standard_normal(2 * sr)
    f = np.fft.rfftfreq(len(n), 1 / sr)
    spec = np.fft.rfft(n)

    def shaped(s):
        return np.fft.irfft(spec * 10 ** (v.true_db("a", np.maximum(f, 1.0) * 2 ** (-s / 12), sr) / 20), len(n))

    base = shaped(0)
    for s in (-5, 2, 5):
        assert abs(v.envelope_shift_cents(shaped(s), base, sr) - 100 * s) <= 10


def test_the_modulator_loops_without_a_seam():
    import numpy as np
    from audio_ears.suites import vocoder as v
    for f0 in (110.0, 220.0):
        x = v.voice("u", f0, 48000)
        period = int(round(48000 / f0))
        looped = np.concatenate([x, x[:period]])
        assert np.max(np.abs(looped[len(x):] - x[len(x) - period:])) < 1e-9


def test_the_floor_of_the_shape_measure_still_finds_a_floor_that_is_heard():
    # /u/'s envelope on noise: under 1 dB. The same with white noise 40 dB
    # under its strongest formant (a click or a leak would add as much): far
    # over the 60-dB floor, and so far off.
    import numpy as np
    from audio_ears.suites import vocoder as v
    sr = 48000
    n = np.random.default_rng(2).standard_normal(2 * sr)
    f = np.fft.rfftfreq(len(n), 1 / sr)
    shaped = np.fft.irfft(np.fft.rfft(n) * 10 ** ((v.true_db("u", np.maximum(f, 1.0), sr) - v.true_db("u", np.array([300.0]), sr)[0]) / 20), len(n))
    assert v.shape_off_db(shaped, sr, "u") < 1.0
    leak = shaped + 10 ** (-40 / 20) * np.random.default_rng(3).standard_normal(len(n))
    assert v.shape_off_db(leak, sr, "u") > 5.0


class _Takes:
    """Takes from arrays, as the judges read them."""

    def __init__(self, sr: int, **takes):
        self.sr = sr
        self.takes = takes

    def mono(self, name):
        return self.takes[name], self.sr

    def stereo(self, name):
        take = self.takes[name]
        return (*(take if isinstance(take, tuple) else (take, take)), self.sr)


def _saw_notes(sr: int, burst: float = 1.0) -> np.ndarray:
    """A saw at C2: a note, silence, the note again (as 6-Onset plays them); `burst` on the second note's first period."""
    n = int(v.ONSET_SECONDS * sr)
    t = np.arange(n) / sr
    f0 = 440.0 * 2 ** ((v.ONSET_NOTE - 69) / 12)
    x = (2 * ((t * f0) % 1.0) - 1) * 0.2
    gate = ((t >= v.ONSET_TIMES[0]) & (t < v.ONSET_TIMES[1])) | (t >= v.ONSET_TIMES[2])
    x = x * gate
    start = int(v.ONSET_TIMES[2] * sr)
    x[start:start + int(sr / f0)] *= burst
    return x


def test_the_onset_judge_finds_an_overshoot_and_nothing_on_a_steady_note():
    sr = 48000
    calm = v.judge_onset(_Takes(sr, voc_onset_classic=_saw_notes(sr), voc_onset_clear=_saw_notes(sr)))
    assert all(r.measured < 0.5 for r in calm)
    loud = v.judge_onset(_Takes(sr, voc_onset_classic=_saw_notes(sr), voc_onset_clear=_saw_notes(sr, burst=10.0)))
    clear_onset = [r for r in loud if r.what.startswith("clear: the loudest period")][0]
    assert 15.0 < clear_onset.measured < 21.0


def test_the_onset_judge_finds_a_hole_in_the_first_note_from_rest():
    sr = 48000
    holed = _saw_notes(sr)
    f0 = 440.0 * 2 ** ((v.ONSET_NOTE - 69) / 12)
    first = int(v.ONSET_TIMES[0] * sr)
    holed[first + int(sr / f0):first + 3 * int(sr / f0)] *= 0.5  # its second and third period at -6 dB
    found = {r.what: r.measured for r in v.judge_onset(_Takes(sr, voc_onset_classic=_saw_notes(sr), voc_onset_clear=holed))}
    hole = found["clear: the first note from rest, the quietest period from its second to 150 ms against the steady level"]
    assert -7.0 < hole < -5.0
    assert abs(found["classic: the first note from rest, the quietest period from its second to 150 ms against the steady level"]) < 0.5


def test_the_switch_judge_finds_a_hole_a_bump_and_a_click():
    sr = 48000
    noise = np.random.default_rng(5).standard_normal(int(v.SWITCH_SECONDS * sr)) * 0.1
    calm = v.judge_switch(_Takes(sr, voc_switch_kind=noise, voc_switch_bands=noise))
    assert all(abs(r.measured) < 0.8 for r in calm)
    holed = noise.copy()
    at = int(1.3 * sr)
    holed[at:at + int(0.03 * sr)] *= 0.3  # 30 ms at -10 dB
    holed[int(1.5 * sr)] = 1.0  # a click
    found = {r.what.split(": ")[1][:20]: r.measured for r in v.judge_switch(_Takes(sr, voc_switch_kind=holed, voc_switch_bands=noise)) if r.what.startswith("Classic to Clear")}
    assert found["the quietest 1024 sa"] < -3.0
    assert found["the largest step fro"] > 3.0


def test_the_sibilance_band_measure_sees_noise_above_4_khz():
    sr = 48000
    s = v.s_modulator(sr, 1.0)
    assert v.band_db(s, sr, *v.SIB_BAND) - v.band_db(s, sr, 100.0, 3000.0) > 30.0
    assert abs(20 * math.log10(np.sqrt(np.mean(s.astype(np.float64) ** 2))) - v.MOD_REF_DBFS) < 0.1


def test_the_partials_measure_reads_a_saw_as_partials_and_noise_as_none():
    sr = 48000
    f0 = 130.81
    t = np.arange(2 * sr) / sr
    saw = 2 * ((t * f0) % 1.0) - 1
    noise = np.random.default_rng(6).standard_normal(len(t))
    pure = v.partials_over_noise_db(saw, sr, f0, *v.SIB_BAND)
    assert pure > 20.0
    assert abs(v.partials_over_noise_db(noise, sr, f0, *v.SIB_BAND)) < 1.0
    # Noise of the saw's power in the band: between the two.
    noise *= 10 ** ((v.band_db(saw, sr, *v.SIB_BAND) - v.band_db(noise, sr, *v.SIB_BAND)) / 20)
    assert 1.0 < v.partials_over_noise_db(saw + noise, sr, f0, *v.SIB_BAND) < pure - 3.0


def test_the_onsets_noise_holds_one_level_from_period_to_period():
    for sr in (44100, 48000):
        x = v.noise_modulator(sr, 6.0).astype(np.float64)
        period = int(round(sr / 65.406))
        n = len(x) // period
        levels = 10 * np.log10(np.mean(x[: n * period].reshape(n, period) ** 2, axis=1)) - v.MOD_REF_DBFS
        # White noise at the same seed: -0.81 to +0.69 dB, sigma 0.23.
        assert np.max(np.abs(levels)) < 0.3
        assert np.std(levels) < 0.08
        hops = x[: len(x) // v.NOISE_HOP * v.NOISE_HOP].reshape(-1, v.NOISE_HOP)
        assert np.allclose(10 * np.log10(np.mean(hops**2, axis=1)), v.MOD_REF_DBFS, atol=1e-4)
        rng = np.random.default_rng(451)
        white = rng.standard_normal(n * period) * 10 ** (v.MOD_REF_DBFS / 20)
        white_levels = 10 * np.log10(np.mean(white.reshape(n, period) ** 2, axis=1)) - v.MOD_REF_DBFS
        assert np.max(np.abs(white_levels)) > 0.5


def _switched_tone(sr: int, glide_s: float, off_db: float = 6.0, turns=v.ONOFF_TURNS) -> np.ndarray:
    """A held sine whose level goes up by `off_db` while the effect is off, through two lowpasses of `glide_s` each."""
    t = np.arange(int(v.ONOFF_SECONDS * sr)) / sr
    off = np.zeros(len(t))
    for start, end in zip(turns[::2], turns[1::2]):
        off[(t >= start) & (t < end)] = 1.0
    if glide_s > 0.0:
        a = 1.0 - math.exp(-1.0 / (glide_s * sr))
        for _ in range(2):
            off = sg.lfilter([a], [1.0, a - 1.0], off)
    return 0.1 * (1.0 + (10 ** (off_db / 20) - 1.0) * off) * np.sin(2.0 * np.pi * v.ONOFF_HZ * t)


def _onoff(sr: int, **takes) -> dict[str, float]:
    held = _switched_tone(sr, 0.0, turns=())
    good = _switched_tone(sr, 0.004)
    four = {f"voc_onoff_{tag}_{how}": take for tag in ("classic", "clear") for how, take in (("held", held), ("switched", good))}
    return {" ".join(r.what.split()[:4]).rstrip(":"): r.score for r in v.judge_onoff(_Takes(sr, **{**four, **takes}))}


def test_the_on_and_off_judge_finds_a_hard_cut_on_either_side_and_nothing_on_a_glide():
    sr = 48000
    good = _switched_tone(sr, 0.004)
    hard = _switched_tone(sr, 0.0)
    assert all(score == 10 for score in _onoff(sr).values())
    for tag in ("classic", "clear"):
        for side, take in (("left", (hard, good)), ("right", (good, hard))):
            found = _onoff(sr, **{f"voc_onoff_{tag}_switched": take})
            bad = [name for name, score in found.items() if score < 9]
            assert bad == [f"{tag}, {side}: switched off"], found


def test_the_on_and_off_judge_takes_no_take_that_was_not_switched_and_no_silence():
    sr = 48000
    held = _switched_tone(sr, 0.0, turns=())
    for take in (held, np.zeros(len(held))):
        found = _onoff(sr, voc_onoff_clear_switched=take)
        assert min(score for name, score in found.items() if name.startswith("clear, left")) < 9
        assert min(score for name, score in found.items() if name.startswith("classic")) == 10
