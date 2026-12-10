"""O24 (MPE with unison, a scale and a filter that moves) and the legato take of O22, on takes computed as the engine plays them."""
import math

import numpy as np
import pytest

from audio_ears.suites.osc_analyzers import analyze_osc_recording
from audio_ears.suites.osc_test_registry import LEGATO_KEYS, MPE_AT, MPE_DETUNE_CT, MPE_HZ, RECORDINGS, _mpe_wanted
from audio_ears.suites.oscillators import _build_context

SR = 48000
PLAYED = ["osc_mpe_pressure", "osc_mpe_slide", "osc_mpe_bend", "osc_mpe_combo"]


def note(t, hz, plays):
    """Three saws of the first ten partials, their top moved at 2.5 Hz; `plays`: (cents, dB) in each stretch, reached in 5 ms."""
    since = t - MPE_AT[0]
    cents, db = np.zeros(len(t)), np.zeros(len(t))
    for (c0, d0), (c1, d1), at in zip(plays, plays[1:], MPE_AT[1:]):
        there = 1.0 - np.exp(-np.maximum(t - at, 0.0) / 0.005)
        cents += (c1 - c0) * there
        db += (d1 - d0) * there
    gain = 10.0 ** (db / 20.0) * np.clip(since / 0.005, 0.0, 1.0)
    top = 1.0 + 0.3 * np.sin(2 * np.pi * 2.5 * since)
    x = np.zeros(len(t))
    for detune in MPE_DETUNE_CT:
        phase = 2 * np.pi * np.cumsum(np.where(since >= 0, hz * 2.0 ** ((cents + detune) / 1200.0), 0.0)) / SR
        for k in range(1, 11):
            x += np.sin(k * phase) / k * (1.0 if k == 1 else top)
    return 0.05 * gain * x


REST = [(0.0, 0.0)] * 3


def take(played=REST, other=REST, hz=MPE_HZ):
    t = np.arange(int(RECORDINGS["osc_mpe_bend"].dur * SR)) / SR
    return note(t, hz[0], played) + note(t, hz[1], other)


@pytest.fixture(scope="module")
def plain():
    return take()


def judged(name, x, plain):
    ctx = _build_context(name, ref_signal=plain)
    return analyze_osc_recording(name, x, SR, RECORDINGS[name].group, **ctx)


def test_what_is_asked_follows_from_what_is_sent():
    assert _mpe_wanted({}) == (0.0, 0.0)
    assert _mpe_wanted({"pressure": 127})[1] == pytest.approx(20 * math.log10(2.0))
    assert _mpe_wanted({"slide": 0})[1] == pytest.approx(20 * math.log10(0.5))
    assert _mpe_wanted({"bend": 3.0})[0] == pytest.approx(300.0, abs=0.4)
    with pytest.raises(ValueError, match="outside what the engine plays"):
        _mpe_wanted({"pressure": 127, "slide": 127})


@pytest.mark.parametrize("name", PLAYED)
def test_the_expression_as_it_was_sent_passes(name, plain):
    result = judged(name, take(RECORDINGS[name].wanted["played"]), plain)
    assert result["score"] >= 9.0 and len(result["readings"]) == 12, result["detail"]


@pytest.mark.parametrize("name", PLAYED)
def test_an_engine_that_hears_no_expression_fails(name, plain):
    result = judged(name, plain, plain)
    assert result["score"] < 5.0 and "the note played" in result["detail"], result["detail"]


@pytest.mark.parametrize("name", ["osc_mpe_pressure", "osc_mpe_bend"])
def test_expression_that_reaches_the_other_note_fails(name, plain):
    plays = RECORDINGS[name].wanted["played"]
    result = judged(name, take(plays, plays), plain)
    assert result["score"] < 5.0 and "the other note" in result["detail"], result["detail"]


def test_without_the_scale_it_fails(plain):
    twelve = tuple(440.0 * 2.0 ** ((key - 69) / 12.0) for key in RECORDINGS["osc_mpe_bend"].note)
    plays = RECORDINGS["osc_mpe_bend"].wanted["played"]
    result = judged("osc_mpe_bend", take(plays, hz=twelve), take(hz=twelve))
    assert result["score"] < 5.0, result["detail"]


def test_silence_is_no_take(plain):
    assert judged("osc_mpe_bend", np.zeros(len(plain)), plain)["score"] == 0.0


# ── legato ──

def legato(retrigger=False, stuck=False):
    t = np.arange(int(RECORDINGS["osc_chord_legato"].dur * SR)) / SR
    begin = LEGATO_KEYS[0][0]
    hz, gain = np.zeros(len(t)), np.zeros(len(t))
    for at, key in LEGATO_KEYS:
        if at == begin or not stuck:
            hz[t >= at] = 440.0 * 2.0 ** ((key - 69) / 12.0)
        if at == begin or retrigger:
            since = t[t >= at] - at
            start = 0.0 if at == begin else 0.5
            attack = start + (1.0 - start) * since / 0.05
            gain[t >= at] = np.where(since < 0.05, attack, 0.5 + 0.5 * np.exp(-np.maximum(since - 0.05, 0.0) / 0.04))
    return 0.2 * gain * np.sin(2 * np.pi * np.cumsum(hz) / SR)


def judged_legato(x):
    return analyze_osc_recording("osc_chord_legato", x, SR, "O22-ChordPoly", **_build_context("osc_chord_legato"))


def test_legato_as_it_should_be_passes():
    result = judged_legato(legato())
    assert result["score"] == 10.0 and len(result["readings"]) == 5, result["detail"]


def test_an_envelope_that_starts_again_is_not_legato():
    result = judged_legato(legato(retrigger=True))
    assert result["score"] < 5.0 and "the level after key" in result["detail"], result["detail"]


def test_a_key_that_is_not_taken_up_fails():
    assert judged_legato(legato(stuck=True))["score"] < 5.0
