"""O24 (MPE with unison, a scale and a filter that moves) and the legato take of O22, on takes computed as the engine plays them."""
import json
import math

import numpy as np
import pytest

from audio_ears.analyzers import expression
from audio_ears.suites import oscillators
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


# What is said of a note that is not within 32 ct of where it should be: not there, or not bent (or bent unasked).
MISSED = "the {} note is not in the take"


def bent(name):
    return any(cents for cents, _db in RECORDINGS[name].wanted["played"])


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
    assert result["score"] >= 9.0 and len(result["readings"]) == 13, result["detail"]


@pytest.mark.parametrize("name", PLAYED)
def test_an_engine_that_hears_no_expression_fails(name, plain):
    result = judged(name, plain, plain)
    assert result["score"] < 5.0 and (MISSED.format("lower") if bent(name) else "the note played") in result["detail"], result["detail"]


@pytest.mark.parametrize("note", [0, 1])
@pytest.mark.parametrize("off", [-28.0, -15.0, -12.0, 5.0, 24.0])
def test_a_note_off_by_more_than_its_voices_lie_apart_is_read_where_it_is(off, note):
    # Three voices 12 ct apart: moved by 12 or 24 ct, two or one of them lie where another should be.
    cents = tuple(off if n == note else 0.0 for n in range(2))
    x = take(hz=tuple(hz * 2.0 ** (ct / 1200.0) for hz, ct in zip(MPE_HZ, cents)))[int(0.3 * SR):int(1.1 * SR)]
    got = expression.read_stretch(x, SR, MPE_HZ, MPE_DETUNE_CT)
    assert got["cents"] == pytest.approx(cents, abs=0.6)


@pytest.mark.parametrize("name", ["osc_mpe_pressure", "osc_mpe_bend"])
def test_expression_that_reaches_the_other_note_fails(name, plain):
    plays = RECORDINGS[name].wanted["played"]
    result = judged(name, take(plays, plays), plain)
    assert result["score"] < 5.0 and (MISSED.format("upper") if bent(name) else "the other note") in result["detail"], result["detail"]


def test_without_the_scale_it_fails(plain):
    twelve = tuple(440.0 * 2.0 ** ((key - 69) / 12.0) for key in RECORDINGS["osc_mpe_bend"].note)
    plays = RECORDINGS["osc_mpe_bend"].wanted["played"]
    result = judged("osc_mpe_bend", take(plays, hz=twelve), take(hz=twelve))
    assert result["score"] < 5.0, result["detail"]


def test_silence_is_no_take(plain):
    assert judged("osc_mpe_bend", np.zeros(len(plain)), plain)["score"] == 0.0


@pytest.mark.parametrize("name", ["osc_mpe_plain", "osc_mpe_bend"])
@pytest.mark.parametrize("gone", [0, 1])
def test_a_note_that_sounds_in_no_take_is_missed(name, gone):
    t = np.arange(int(RECORDINGS[name].dur * SR)) / SR
    noise = 1e-4 * np.random.default_rng(3).standard_normal((2, len(t)))
    hz = MPE_HZ[1 - gone]
    result = judged(name, note(t, hz, RECORDINGS[name].wanted["played"] if gone else REST) + noise[0], note(t, hz, REST) + noise[1])
    assert result["score"] == 0.0 and f"the {('lower', 'upper')[gone]} note is not in the take" in result["detail"], result["detail"]


@pytest.mark.parametrize("softer", [0, 1])
@pytest.mark.parametrize("both", [True, False])
def test_a_note_20_db_too_soft_is_there_and_fails(plain, softer, both):
    # Too soft in both takes it is as loud as without expression; in this one alone it is not.
    t = np.arange(int(RECORDINGS["osc_mpe_bend"].dur * SR)) / SR
    plays = [RECORDINGS["osc_mpe_bend"].wanted["played"], REST]
    gains = [0.1 if n == softer else 1.0 for n in (0, 1)]
    x = sum(g * note(t, hz, p) for g, hz, p in zip(gains, MPE_HZ, plays))
    against = sum(g * note(t, hz, REST) for g, hz in zip(gains, MPE_HZ)) if both else plain
    result = judged("osc_mpe_bend", x, against)
    # Told of the upper against the lower: with the lower too soft it is the upper that is louder.
    off = "off by +20" if both and softer == 0 else "off by -20"
    assert result["score"] < 9.0 and off in result["detail"] and "not in the take" not in result["detail"], result["detail"]
    assert ("the upper note against the lower" in result["detail"]) == both, result["detail"]


def test_what_is_called_gone_lies_far_under_the_softest_note_a_take_asks_for():
    t = np.arange(int(0.8 * SR)) / SR + MPE_AT[0] + 0.1
    lowest = min(db for name in PLAYED for _cents, db in RECORDINGS[name].wanted["played"])
    highest = max(db for name in PLAYED for _cents, db in RECORDINGS[name].wanted["played"])
    assert (lowest, highest) == (pytest.approx(-6.02, abs=0.05), pytest.approx(6.02, abs=0.05))
    for db, share in ((0.0, -5.0), (lowest, -9.0), (highest, -2.5)):
        x = 10.0 ** (db / 20.0) * note(t, MPE_HZ[0], REST) + note(t, MPE_HZ[1], REST)
        level = expression.read_stretch(x, SR, MPE_HZ, MPE_DETUNE_CT)["level"]
        shares = [20.0 * math.log10(one / math.sqrt(2.0 * np.mean(x ** 2))) for one in level]
        assert shares[0] == pytest.approx(share, abs=1.0), shares
        # The softer of the two, over the line under which a note is called gone.
        assert min(shares) - expression.THERE_DB > 18.0, shares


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


def test_a_take_that_begins_late_as_a_whole_is_judged_the_same_and_its_line_says_so(monkeypatch, tmp_path):
    late_s = 0.057
    x = np.concatenate([np.zeros(int(late_s * SR)), legato()])
    first = int((LEGATO_KEYS[0][0] + late_s) * SR)
    (tmp_path / "osc_chord_legato.events.json").write_text(json.dumps(
        {"sample_rate": SR, "dropped": 0, "events": [{"kind": "note_on", "note": LEGATO_KEYS[0][1], "frame": first}]}))
    monkeypatch.setattr(oscillators, "WAV_DIR", tmp_path)
    monkeypatch.setattr(oscillators, "_plog", lambda line: None)
    monkeypatch.setattr(oscillators, "_load", lambda name, stereo=False: (x.astype(np.float32), SR))
    got = {r["name"]: r for r in oscillators._analyze_all([], {}, test_filter={"osc_chord_legato"})}["osc_chord_legato"]
    assert got["objective_score"] == 10.0 and got["passed"], got["detail"]
    assert got["detail"].endswith("; its notes began +57.0 ms from their plan, all together"), got["detail"]
