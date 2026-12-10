"""The reading of a mix's oscillators (analyzers/mix_parts.py), on mixes computed as the engine plays them."""
import numpy as np
import pytest

from audio_ears.analyzers import mix_parts
from audio_ears.analyzers.mix_parts import VOICE_PEAK, mixer_gain, series
from audio_ears.suites.osc_analyzers import analyze_osc_recording
from audio_ears.suites.osc_test_registry import RECORDINGS
from audio_ears.suites.oscillators import _build_context

SR = 48000
GROUP = "O12-MultiOsc"
MIXES = [name for name, spec in RECORDINGS.items() if spec.group == GROUP]
PARTS = [(name, part["name"]) for name in MIXES for part in _build_context(name)["mix"]]


def mix(name, gains=None, lead_s=0.1, skip_s=0.0):
    """The take `name`: each oscillator leaves at its own phase after `lead_s`; `gains` by part. `skip_s`: cut off its start."""
    ctx = _build_context(name)
    t = np.arange(int(1.4 * SR) + int(skip_s * SR)) / SR
    x = np.zeros(t.size)
    size = VOICE_PEAK * ctx["mix_gain"] * mixer_gain([p["level"] for p in ctx["mix"]])
    for part in ctx["mix"]:
        f = ctx["mix_hz"] * part["ratio"]
        for m in range(1, int(20000 / f) + 1):
            x += size * part["level"] * (gains or {}).get(part["name"], 1.0) * series(part["wave"], m) * np.sin(2 * np.pi * m * (f * t + part["start"]))
    x *= np.clip(t / 0.005, 0.0, 1.0)
    return np.concatenate([np.zeros(int(lead_s * SR)), x[int(skip_s * SR):]])


def judged(name, x, **more):
    return analyze_osc_recording(name, x, SR, GROUP, **{**_build_context(name), **more})


def test_a_saw_and_a_square_are_a_saw_half_a_period_later():
    for m in range(1, 40):
        shifted = series("saw", m) * (-1) ** m
        assert series("saw", m) + series("square", m) == pytest.approx(shifted, abs=1e-12)


@pytest.mark.parametrize("name", MIXES)
def test_the_whole_mix_gets_the_full_score(name):
    result = judged(name, mix(name))
    assert result["score"] == 10 and result["parts_off_db"] < 0.1, result["detail"]


@pytest.mark.parametrize("name,part", PARTS)
def test_a_missing_part_fails_whichever_it_is(name, part):
    result = judged(name, mix(name, {part: 0.0}))
    assert result["score"] == 3, result["detail"]


@pytest.mark.parametrize("name,part", PARTS)
def test_a_part_2_db_off_fails_and_0_7_db_costs_the_full_score(name, part):
    for db in (-2.0, 2.0):
        result = judged(name, mix(name, {part: 10 ** (db / 20)}))
        assert result["score"] == 3 and result["part_levels_db"][part] == pytest.approx(db, abs=0.1), result["detail"]
    softer = judged(name, mix(name, {part: 10 ** (-0.7 / 20)}))
    assert softer["part_levels_db"][part] == pytest.approx(-0.7, abs=0.05)
    # A square 0.7 dB short takes 1.5 dB off the fundamental of a saw and a
    # square, where the two stand against each other: that band fails.
    assert softer["score"] == (3 if (name, part) == ("osc_mix_2osc", "osc2") else 9), softer["detail"]


def test_a_take_without_the_start_of_the_note_is_read_as_well():
    for name in MIXES:
        result = judged(name, mix(name, lead_s=0.0, skip_s=0.3137))
        assert not result["two_readings"] and result["score"] == 10, result["detail"]


def test_a_saw_and_a_square_that_leave_at_one_phase_stay_open_without_the_start_of_the_note(monkeypatch):
    monkeypatch.setattr(mix_parts, "start_phase", lambda note, oscillator: 0.0)
    assert judged("osc_mix_2osc", mix("osc_mix_2osc"))["score"] == 10
    result = judged("osc_mix_2osc", mix("osc_mix_2osc", lead_s=0.0, skip_s=0.3137))
    assert result["two_readings"] and result["score"] == 3, result["detail"]


def test_the_oscillators_leave_where_the_engine_lets_them():
    # Seen in a take of the engine: the square 0.0329 periods behind the saw at C4.
    assert mix_parts.start_phase(60, 2) - mix_parts.start_phase(60, 1) == pytest.approx(-0.0329, abs=1e-4)
    # An oscillator somewhere else is not taken for one of another level that stands right.
    ctx = _build_context("osc_mix_2osc")
    ctx["mix"][1]["start"] += 0.1
    assert analyze_osc_recording("osc_mix_2osc", mix("osc_mix_2osc"), SR, GROUP, **ctx)["score"] == 3


def test_over_a_loop_its_response_is_taken_out():
    # Half a dB an octave, a delay and a gain: what the loop does, not the mixer.
    f = lambda x: np.fft.rfftfreq(x.size, 1 / SR)  # noqa: E731

    def loop(take):
        x = np.concatenate([take, np.zeros(SR)])     # room for what the filter leaves after the end
        x = np.fft.irfft(np.fft.rfft(x) * 0.8 * (np.maximum(f(x), 20.0) / 261.0) ** -0.083, x.size)
        return np.concatenate([np.zeros(37), x[:take.size]])
    saw = mix("osc_mix_1osc")
    for name in MIXES:
        result = judged(name, loop(mix(name)), loop_saw=(loop(saw), saw))
        assert result["score"] >= 9, (name, result["detail"])
        for part in _build_context(name)["mix"]:
            if len(_build_context(name)["mix"]) > 1:
                missing = judged(name, loop(mix(name, {part["name"]: 0.0})), loop_saw=(loop(saw), saw))
                assert missing["score"] == 3, (name, part["name"], missing["detail"])


def test_silence_fails():
    assert judged("osc_mix_all", np.zeros(SR * 2))["score"] == 3
