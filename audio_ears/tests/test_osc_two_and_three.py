"""The takes of what only oscillators 2 and 3, or a source beside the oscillators, got wrong.

Each is computed as the engine plays it now and as it played it before: the
limits have to tell the two apart.
"""
import numpy as np
import pytest

from audio_ears.suites import wheels
from audio_ears.suites.osc_analyzers import analyze_osc_recording
from audio_ears.suites.osc_test_registry import RECORDINGS
from audio_ears.suites.oscillators import _build_context
from audio_ears.tests.test_unison_voices import judged as judged_unison, law, play, wave

SR = 48000
C4 = 440.0 * 2.0 ** (-9.0 / 12.0)


def judged(name, mono):
    return analyze_osc_recording(name, mono, SR, RECORDINGS[name].group, **_build_context(name))


# ── a unison on oscillator 2 ─────────────────────────────────────────────────

def test_a_unison_on_oscillator_2_is_held_to_the_law_of_oscillator_1():
    assert law("osc_uni_8_osc2") == law("osc_uni_8_default")
    assert judged_unison("osc_uni_8_osc2", play("osc_uni_8_osc2", law("osc_uni_8_osc2")))["score"] == 10


@pytest.mark.parametrize("louder_db", [0.0, 3.0, 10.5])
def test_a_unison_summed_before_it_is_panned_is_red(louder_db):
    # Every voice in the middle, and the sum too loud by 3 to 10.5 dB; in the middle alone is enough.
    middle = [{**v, "left": 10 ** (louder_db / 20) * np.hypot(v["left"], v["right"]) / np.sqrt(2.0),
               "right": 10 ** (louder_db / 20) * np.hypot(v["left"], v["right"]) / np.sqrt(2.0)} for v in law("osc_uni_8_osc2")]
    assert judged_unison("osc_uni_8_osc2", play("osc_uni_8_osc2", middle))["score"] == 3


# ── a unison as the slave of a hard sync ─────────────────────────────────────

def synced_unison(free):
    """The master, a saw, and seven slaves on their own pitches: reset with it, or (`free`) all but the middle one running on."""
    n = int(RECORDINGS["osc_sync_uni7"].dur * SR)
    master = wave(C4, 0.0, n, frozenset())
    out = master.copy()
    for i, cents in enumerate((0.0, -50.0, 50.0, -30.0, 30.0, -12.0, 12.0)):
        ratio = 2.0 * 2.0 ** ((100.0 + cents) / 1200.0)
        if free and i:
            out += wave(C4 * ratio, 0.1 * i, n, frozenset()) / np.sqrt(7.0)
        else:  # what repeats with the master is its harmonics, whatever their levels
            m = np.arange(1, int(20000.0 / C4))
            level = np.abs(np.sinc(m - ratio)) + 1.0 / m
            t = np.arange(n) / SR
            out += 0.2 * sum(a * np.sin(2.0 * np.pi * k * C4 * t + i * k) for k, a in zip(m, level)) / np.sqrt(7.0)
    return 0.1 * out


def test_a_synced_unison_lies_on_the_harmonics_of_the_master():
    assert judged("osc_sync_uni7", synced_unison(free=False))["score"] >= 9


def test_side_voices_the_master_does_not_reset_are_red():
    assert judged("osc_sync_uni7", synced_unison(free=True))["score"] < 9


# ── FM on two oscillators ────────────────────────────────────────────────────

def fm_pair(second_hz, second_level=1.0):
    t = np.arange(int(RECORDINGS["osc_fm_two_octaves"].dur * SR)) / SR

    def voice(hz):
        return np.sin(2.0 * np.pi * hz * t + 1.2 * np.sin(2.0 * np.pi * 2.0 * hz * t))
    return 0.15 * (voice(C4) + second_level * voice(second_hz))


def test_two_oscillators_of_fm_an_octave_apart_have_the_same_lines():
    assert judged("osc_fm_two_octaves", fm_pair(2.0 * C4))["score"] == 10


@pytest.mark.parametrize("second_hz, level", [(C4, 1.0), (4.0 * C4, 1.0), (2.0 * C4 * 2.0 ** (20.0 / 1200.0), 1.0), (2.0 * C4, 0.85), (2.0 * C4, 0.0)])
def test_an_oscillator_of_fm_that_misses_its_octave_or_its_level_is_red(second_hz, level):
    # The octave unheard, taken twice, 20 cents beside it, 1.4 dB too soft, silent.
    assert judged("osc_fm_two_octaves", fm_pair(second_hz, level))["score"] < 9


def test_silence_is_no_pair():
    assert judged("osc_fm_two_octaves", np.zeros(2 * SR))["score"] < 9


# ── a vibrato on every source ────────────────────────────────────────────────

SOURCES = [name for name in wheels.RECORDINGS if name.startswith("Vibrato-")]


def vibrato(every, partials):
    """6 Hz, 50 cents either way, at the high note; the pitch taken anew every `every` samples."""
    t = np.arange(int(wheels.RECORD_S * SR))
    held = t // every * every
    hz = wheels.note_hz(wheels.HIGH_NOTE) * 2.0 ** (50.0 / 1200.0 * np.sin(2.0 * np.pi * 6.0 * held / SR))
    phase = 2.0 * np.pi * np.cumsum(hz) / SR
    return 0.2 * sum(a * np.sin(k * phase) for k, a in enumerate(partials, start=1))


@pytest.mark.parametrize("partials", [(1.0,), (1.0, 0.5, 0.3, 0.2)])
def test_a_vibrato_that_glides_passes_and_one_in_steps_of_a_block_does_not(partials):
    assert len(SOURCES) == 5
    for name in SOURCES:
        assert wheels.judge_one(name, vibrato(1, partials), SR, SR / 128)["objective_score"] == 10
        assert not wheels.judge_one(name, vibrato(128, partials), SR, SR / 128)["passed"]


@pytest.mark.parametrize("partials", ((1.0,), (1.0, 0.5, 0.3, 0.2)))
def test_steps_of_64_samples_are_red_by_a_rate_of_their_own(partials):
    # At the block rate alone (-89.8 dB and less) these passed.
    read = wheels.judge_one("Vibrato-FM", vibrato(64, partials), SR, SR / 128)
    assert read["sidebands_db"] < -80.0 < -65.0 < read["step_sidebands_db"]
    assert not read["passed"]


def test_steps_of_16_samples_are_read_and_lie_under_the_limit():
    # What a staircase leaves goes with the square of its step: at 16 samples it is 88 dB under the tone.
    read = wheels.judge_one("Vibrato-Clean", vibrato(16, (1.0,)), SR, SR / 128)
    assert read["step_sidebands_db"] == pytest.approx(-87.7, abs=1.0)
    # Without steps the window of the reading leaves -138 dB beside the tone.
    assert wheels.judge_one("Vibrato-Clean", vibrato(1, (1.0,)), SR, SR / 128)["step_sidebands_db"] < -130.0


def test_a_pitch_that_stands_is_no_vibrato():
    t = np.arange(int(wheels.RECORD_S * SR)) / SR
    for name in SOURCES:
        assert wheels.judge_one(name, 0.2 * np.sin(2.0 * np.pi * wheels.note_hz(wheels.HIGH_NOTE) * t), SR, SR / 128)["objective_score"] == 0
