"""The reading of a held chord's notes (analyzers/chord_notes.py), on chords computed as the engine plays them."""
import numpy as np
import pytest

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
            turn = 2.0 * np.pi * freq * t + rng.uniform(0, 2 * np.pi)
            gain = ctx["note_level"] / np.sqrt(len(ctx["voice_cents"])) * (gains or {}).get(key, 1.0)
            for m in range(1, int(20000 / freq) + 1):
                x -= gain * np.sin(m * turn) / m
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


def test_silence_fails():
    assert judged("osc_chord_4note", np.zeros(SR * 2))["score"] == 3
