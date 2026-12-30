"""The reading of a held chord's notes (analyzers/chord_notes.py), on chords computed as the engine plays them."""
import numpy as np
import pytest
from scipy.interpolate import CubicSpline

from audio_ears.analyzers import chord_notes
from audio_ears.analyzers.chord_notes import hz
from audio_ears.suites.osc_analyzers import analyze_osc_recording
from audio_ears.suites.osc_test_registry import RECORDINGS
from audio_ears.suites.oscillators import _build_context

SR = 48000
TAKES = ["osc_chord_4note", "osc_chord_8note", "osc_chord_uni_chord"]


def chord(name, gains=None, more=(), seed=0):
    """The take `name`: rising saws at any phase, up to 20 kHz; `gains` by key, `more` keys that should not sound (66.5: between two)."""
    ctx = _build_context(name)
    rng = np.random.default_rng(seed)
    t = np.arange(int((ctx["held_s"] + 0.3) * SR)) / SR
    x = np.zeros(t.size)
    for key in [*ctx["chord"], *more]:
        for cents in ctx["voice_cents"]:
            freq = hz(key) * 2.0 ** (cents / 1200.0)
            turn = np.exp(1j * (2.0 * np.pi * freq * t + rng.uniform(0, 2 * np.pi)))
            gain = ctx["note_level"] / np.sqrt(len(ctx["voice_cents"])) * (gains or {}).get(key, 1.0)
            saw = np.zeros(t.size, dtype=complex)
            for m in range(int(20000 / freq), 0, -1):
                saw = (saw + 1.0 / m) * turn
            x -= gain * saw.imag
    return x * np.clip(t / 0.005, 0.0, 1.0) * (t < ctx["held_s"])


def judged(name, x, **more):
    return analyze_osc_recording(name, x, SR, RECORDINGS[name].group, **{**_build_context(name), **more})


@pytest.mark.parametrize("name", TAKES)
def test_the_whole_chord_passes_at_any_phase(name):
    for seed in range(3):
        result = judged(name, chord(name, seed=seed))
        assert result["notes_ok"] and result["notes_off_db"] < 0.1, result["detail"]


@pytest.mark.parametrize("name", TAKES)
def test_a_missing_note_fails_whichever_it_is(name):
    for key in _build_context(name)["chord"]:
        result = judged(name, chord(name, {key: 0.0}))
        assert result["score"] == 3 and result["note_levels_db"][key] < -20.0, result["detail"]


@pytest.mark.parametrize("name", TAKES)
def test_a_note_2_db_softer_fails_and_half_a_db_costs_the_full_score(name):
    for key in _build_context(name)["chord"]:
        assert judged(name, chord(name, {key: 10 ** (-2.0 / 20)}))["score"] == 3
        softer = judged(name, chord(name, {key: 10 ** (-0.7 / 20)}))
        assert softer["notes_ok"] and softer["score"] < 10, softer["detail"]


@pytest.mark.parametrize("name", TAKES)
def test_a_note_too_many_fails_also_on_a_partial_of_the_chord(name):
    # 79 and 84 lie on partials of the chord, 62 and 70 on none.
    for key in (62, 70, 79, 84):
        result = judged(name, chord(name, {key: 0.1}, more=(key,)))
        assert result["score"] == 3 and key in result["other_notes"], result["detail"]


@pytest.mark.parametrize("name", TAKES)
def test_a_note_between_the_keys_fails_loud_or_40_db_softer(name):
    for key in (66.5, 66.3):
        for gain in (1.0, 0.01):
            result = judged(name, chord(name, {key: gain}, more=(key,)))
            assert result["score"] == 3 and result["line_between_hz"] is not None, result["detail"]
            # This and nothing else: the notes themselves stand where they have to.
            assert result["notes_off_db"] < 0.5 and not result["other_notes"], result["detail"]


def test_a_chord_too_soft_as_a_whole_or_without_a_channel_fails():
    for name in TAKES:
        x = chord(name)
        for take in (x * 10 ** (-30.0 / 20), x * 10 ** (-1.2 / 20), np.column_stack([x, np.zeros_like(x)]).mean(axis=1)):
            result = judged(name, take)
            assert result["score"] == 3 and result["chord_level_db"] < -1.0, result["detail"]
            assert result["notes_apart_db"] < 0.1 and not result["other_notes"] and result["line_between_hz"] is None, result["detail"]


def test_two_groups_of_notes_do_not_hide_behind_the_middle_between_them():
    name = "osc_chord_4note"
    keys = _build_context(name)["chord"]
    up, down = 10 ** (0.9 / 20), 10 ** (-0.9 / 20)
    result = judged(name, chord(name, {k: up if i % 2 else down for i, k in enumerate(keys)}))
    assert result["score"] == 3 and abs(result["notes_apart_db"] - 1.8) < 0.05, result["detail"]
    assert abs(result["chord_level_db"]) < 0.1 and max(map(abs, result["note_levels_db"].values())) < 1.0, result["detail"]
    assert not result["other_notes"] and result["line_between_hz"] is None, result["detail"]


def test_over_a_loop_its_response_is_not_taken_for_the_notes():
    # A loop that falls by 3 dB an octave: the notes are 1 dB and more apart, in it and not in the engine.
    name = "osc_chord_8note"
    x = chord(name)
    spectrum = np.fft.rfft(x)
    f = np.fft.rfftfreq(x.size, 1 / SR)
    looped = np.fft.irfft(spectrum * np.interp(f, [0, 100, 1600, SR / 2], [1.0, 1.0, 0.7, 0.7]), x.size)
    without = chord_notes.read(looped, SR, _build_context(name)["chord"], 2.0)
    assert not without["notes_ok"], without["notes_detail"]
    result = judged(name, looped, engine_signal=x)
    assert result["notes_off_db"] < 0.5, result["detail"]
    missing = judged(name, np.zeros_like(looped) + looped - np.fft.irfft(
        np.fft.rfft(x - chord(name, {64: 0.0})) * np.interp(f, [0, 100, 1600, SR / 2], [1.0, 1.0, 0.7, 0.7]), x.size), engine_signal=x)
    assert missing["score"] == 3, missing["detail"]


# A pair of converters as it was read from takes of the three chords: Hz, dB, degrees.
LOOP = np.array([(130.8, -0.105, 1.75), (196.0, -0.088, -0.06), (261.6, -0.079, -1.0), (392.0, -0.070, -2.0), (588.0, -0.064, -2.8),
                 (988.9, -0.061, -3.5), (1568.0, -0.063, -3.7), (2093.0, -0.068, -3.2), (2966.6, -0.080, -1.3), (3920.0, -0.100, 1.4),
                 (5095.9, -0.133, 3.8), (6279.0, -0.176, 3.6), (7587.1, -0.236, 0.8), (8899.9, -0.310, -1.6), (11511.5, -0.493, -0.9)])


def looped(x, delay=0.3):
    """`x` through that loop, `delay` samples late, over its noise and its hum."""
    f = np.fft.rfftfreq(x.size, 1 / SR)
    curve = CubicSpline(np.log(LOOP[:, 0]), LOOP[:, 1:])(np.log(np.clip(f, LOOP[0, 0], LOOP[-1, 0])))
    response = 10 ** (curve[:, 0] / 20) * np.exp(1j * (np.radians(curve[:, 1]) - 2 * np.pi * f * delay / SR))
    t = np.arange(x.size) / SR
    return (np.fft.irfft(np.fft.rfft(x) * response, x.size) + np.random.default_rng(5).normal(0, 3e-5, x.size)
            + 1e-4 * np.sin(2 * np.pi * 50 * t))


@pytest.mark.parametrize("name", TAKES)
def test_over_a_loop_that_turns_the_phase_the_whole_chord_passes(name):
    # Its few degrees left a thirtieth of each partial behind: ten keys that nobody played, and notes 1 dB apart.
    x = chord(name)
    for delay in (0.3, -1.4):
        result = judged(name, looped(x, delay), engine_signal=x)
        assert result["notes_ok"] and result["notes_off_db"] < 0.05, result["detail"]


def over_the_loop(name, wrong, engine):
    ctx = _build_context(name)
    return chord_notes.read(looped(wrong), SR, ctx["chord"], ctx["held_s"], ctx["voice_cents"], engine)


@pytest.mark.parametrize("name", TAKES)
def test_over_a_loop_a_note_too_many_fails_whether_the_engine_or_the_loop_plays_it(name):
    # 40 dB under the others. 79 and 84 lie on partials of the chord, 62 on none.
    x = chord(name)
    for key in (62, 79, 84):
        wrong = chord(name, {key: 0.01}, more=(key,))
        for engine in (wrong, x):
            result = over_the_loop(name, wrong, engine)
            assert not result["notes_ok"] and key in result["other_notes"], result["notes_detail"]


@pytest.mark.parametrize("name", TAKES)
def test_over_a_loop_a_note_2_db_softer_fails_whether_the_engine_or_the_loop_loses_it(name):
    x = chord(name)
    keys = _build_context(name)["chord"]
    for key in keys:
        wrong = chord(name, {key: 10 ** (-2.0 / 20)})
        for engine in (wrong, x):
            result = over_the_loop(name, wrong, engine)
            assert not result["notes_ok"], result["notes_detail"]
            # Nothing else lies near the lowest fundamental: there the curve follows the note, and its other partials give it away.
            assert result["notes_off_db"] > 1.5 or (engine is x and key == min(keys)), result["notes_detail"]


@pytest.mark.parametrize("name", TAKES)
def test_a_loop_that_is_not_flat_fails_though_every_note_is_there(name):
    # Smooth, so all of it goes into the curve and the notes read as they should: it is the loop that is told of.
    x = chord(name)
    f = np.maximum(np.fft.rfftfreq(x.size, 1 / SR), 1.0)
    octave = np.log2(np.clip(f, 65.0, 10000.0) / 800.0)
    ctx = _build_context(name)

    def through(response):
        bent = looped(np.fft.irfft(np.fft.rfft(x) * response, x.size))
        return chord_notes.read(bent, SR, ctx["chord"], ctx["held_s"], ctx["voice_cents"], x)

    broken = {"3 dB an octave": 10 ** (-3.0 * octave / 20), "a low-pass at 1 kHz": 1 / (1 + 1j * f / 1000), "a high-pass at 100 Hz": 1 / (1 - 1j * 100 / f)}
    for what, response in broken.items():
        result = through(response)
        assert not result["notes_ok"] and "THE LOOP IS BROKEN" in result["notes_detail"], f"{what}: {result['notes_detail']}"
    result = through(-np.ones(f.size))
    assert result["notes_ok"], f"the other polarity: {result['notes_detail']}"
    # Between the two bounds the notes read as they should, and the take gets a 9.
    tilted = looped(np.fft.irfft(np.fft.rfft(x) * 10 ** (-0.2 * octave / 20), x.size))
    result = judged(name, tilted, engine_signal=x)
    assert result["score"] == 9 and 0.5 < result["loop_bent_db"] < 1.0 and result["notes_off_db"] < 0.05, result["detail"]


def test_silence_fails():
    assert judged("osc_chord_4note", np.zeros(SR * 2))["score"] == 3
