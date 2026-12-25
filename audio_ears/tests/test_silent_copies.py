"""A copy that is silent while the engine sounds, or sounds while it is silent, passes no test of the suites that judge their copies by their own analysis."""
import re

import numpy as np
import pytest

from audio_ears.core import path_scoring

SR = 48000
TONE = 0.1 * np.sin(2 * np.pi * 440.0 * np.arange(SR) / SR).astype(np.float32)
NOISE = (np.random.default_rng(1).standard_normal(SR) * 10.0 ** (-90.0 / 20.0)).astype(np.float32)


def _loop(monkeypatch, engine, copies):
    """`engine`: what every take sounds like inside, on both sides, or a pair of them."""
    sides = engine if isinstance(engine, tuple) else (engine, engine)
    monkeypatch.setattr(path_scoring, "_steady_sides_from_capture", lambda name, sr=SR: sides)
    monkeypatch.setattr(path_scoring, "load_ur22_segment", lambda name, sr=SR, calibration=None: copies.get(name))


@pytest.mark.parametrize("copy", [np.zeros(SR, np.float32), NOISE])
def test_a_silent_copy_of_a_sound_is_zero(monkeypatch, copy):
    _loop(monkeypatch, TONE, {"a": (TONE, TONE, SR), "b": (copy, copy, SR)})
    results = [{"name": "a", "ur22_score": 10}, {"name": "b", "ur22_score": 10}, {"name": "group", "ur22_score": 9}]
    assert path_scoring.fail_silent_copies(results, {"group": ["a", "b"]}, {}) == 2
    assert [r["ur22_score"] for r in results] == [10, 0.0, 0.0]
    assert "silent: b" in results[2]["ur22_detail"]


def test_what_is_silent_in_the_engine_may_be_silent_over_the_loop(monkeypatch):
    _loop(monkeypatch, NOISE, {"a": (NOISE, NOISE, SR)})
    results = [{"name": "a", "ur22_score": 10}]
    floors = dict.fromkeys(path_scoring.FLOORS.values(), -90.0)
    assert path_scoring.fail_silent_copies(results, {}, floors) == 0 and results[0]["ur22_score"] == 10


@pytest.mark.parametrize("copy, side", [((TONE, NOISE, SR), "right"), ((NOISE, TONE, SR), "left")])
def test_a_side_that_is_gone_is_zero(monkeypatch, copy, side):
    # One cable out, or one output of the engine that plays nothing.
    _loop(monkeypatch, TONE, {"a": copy})
    results = [{"name": "a", "ur22_score": 10}]
    assert path_scoring.fail_silent_copies(results, {}, {}) == 1 and results[0]["ur22_score"] == 0.0
    assert f"silent: a ({side} side)" in results[0]["ur22_detail"]


def test_a_sound_on_one_side_may_be_one_on_its_copy(monkeypatch):
    _loop(monkeypatch, (TONE, NOISE), {"a": (TONE, NOISE, SR), "other": (NOISE, TONE, SR)})
    results = [{"name": "a", "ur22_score": 9}, {"name": "other", "ur22_score": 9}]
    assert path_scoring.fail_silent_copies(results, {}, {}) == 1
    # The sides changed over: the one that sounds is gone.
    assert [r["ur22_score"] for r in results] == [9, 0.0]


def test_a_missing_score_stays_missing(monkeypatch):
    _loop(monkeypatch, TONE, {"b": (NOISE, NOISE, SR)})
    results = [{"name": "b", "ur22_score": None}, {"name": "gone", "ur22_score": 7}]
    assert path_scoring.fail_silent_copies(results, {}, {}) == 0
    assert [r["ur22_score"] for r in results] == [None, 7]


def _run(monkeypatch, suite, name, recording, copy, engine=TONE, calibration=None):
    """The suite's own run, from its takes to its verdicts, with no engine: one test whose take sounds and comes back as `copy`."""
    import importlib
    from types import SimpleNamespace
    from unittest.mock import MagicMock

    from audio_ears.core import calibrate, capture, ur22
    module = importlib.import_module(f"audio_ears.suites.{suite}")
    _loop(monkeypatch, engine, {recording: (copy, copy, SR)})
    monkeypatch.setattr(capture, "load_ur22_segment", lambda n, sr=SR, calibration=None: (copy, copy, SR) if n == recording else None)
    monkeypatch.setattr(ur22, "get_ur22_start_time", lambda: 1.0)
    monkeypatch.setattr(ur22, "ur22_capture_stop", lambda: None)
    monkeypatch.setattr(calibrate, "recalibrate_ur22", lambda calibration: None)
    monkeypatch.setattr("socket.socket", MagicMock())
    monkeypatch.setattr("subprocess.run", lambda *a, **k: SimpleNamespace(returncode=0, stdout="UR22", stderr=""))
    monkeypatch.setattr("time.sleep", lambda seconds: None)
    monkeypatch.setattr(module, "_capture_all", lambda *a, **k: [])
    monkeypatch.setattr(module, "_analyze_all", lambda *a, **k: [
        {"name": name, "objective_score": 10, "passed": True, "gate": "quality", "weight": 1.0, "detail": "as it should be"}])
    run = module.run_oscillator_suite if suite == "oscillators" else module.run_filter_suite
    results = run(MagicMock(client=None), calibration or {}, test_filter={name})
    return next(r for r in results if r["name"] == name)


@pytest.mark.parametrize("suite, name, recording", [("oscillators", "osc_pitch_saw_A4", "osc_pitch_saw_A4"),
                                                    ("filters_v2", "9-CutoffAcc", "cutoff_500")])
def test_both_suites_give_a_silent_copy_a_zero_in_their_own_run(monkeypatch, suite, name, recording):
    # The whole run: a call in the wrong place, before the copies are judged, would be written over.
    silent = _run(monkeypatch, suite, name, recording, np.zeros(SR, np.float32))
    assert silent["ur22_score"] == 0.0 and silent["ur22_detail"] == f"loopback recording silent: {recording}"
    sounds = _run(monkeypatch, suite, name, recording, 0.5 * TONE)
    assert "silent" not in sounds["ur22_detail"], sounds


# The loop's own noise as it is measured, and the limits that follow from it: 10 dB above.
FLOOR = {"ur22_noise_floor_db": -99.4, "ur22_noise_floor_l_db": -96.4, "ur22_noise_floor_r_db": -96.6, "gain_offset_db": -5.9}
STILL = np.zeros(2 * SR, np.float32)
AT_S = np.arange(2 * SR) / SR


def _noise(level_db, seed):
    return (np.random.default_rng(seed).standard_normal(2 * SR) * 10.0 ** (level_db / 20.0)).astype(np.float32)


def _tone(level_db, hz=1000.0):
    return (np.sqrt(2.0) * 10.0 ** (level_db / 20.0) * np.sin(2 * np.pi * hz * AT_S)).astype(np.float32)


LEFT, RIGHT = _noise(-96.4, 3), _noise(-96.6, 4)


def _recorded(monkeypatch, tmp_path, engine, copy):
    """The comparison of a capture with its copy, on files: the way of the other suites."""
    from audio_ears.core import capture
    np.stack(engine, axis=1).astype(np.float32).tofile(tmp_path / "a.f32raw")
    monkeypatch.setattr(path_scoring, "WAV_DIR", tmp_path)
    monkeypatch.setattr(capture, "WAV_DIR", tmp_path)
    monkeypatch.setattr(path_scoring, "load_ur22_segment", lambda name, sr=SR, calibration=None: (*copy, SR))
    monkeypatch.setattr(path_scoring, "get_ur22_alignment", lambda name: None)
    return lambda calibration: path_scoring.score_ur22_recording("a", calibration)


@pytest.fixture(params=["own analysis", "comparison"])
def judged(request, monkeypatch, tmp_path):
    """(score, detail) of a take over the loop, on either of the two ways a suite's copies are judged."""
    def judge(left, right, engine=STILL, calibration=FLOOR):
        engine = engine if isinstance(engine, tuple) else (engine, engine)
        if request.param == "comparison":
            found = _recorded(monkeypatch, tmp_path, engine, (left, right))(calibration)
            return found["score"], found["detail"]
        skip = int(0.3 * SR)
        _loop(monkeypatch, tuple(side[skip:] for side in engine), {"a": (left, right, SR)})
        results = [{"name": "a", "ur22_score": 10, "ur22_detail": "ok"}]
        path_scoring.fail_silent_copies(results, {}, calibration)
        return results[0]["ur22_score"], results[0]["ur22_detail"]
    return judge


@pytest.mark.parametrize("added", [0.0, _tone(-75.0, 3.0)], ids=["the floor", "wandering below 20 Hz"])
def test_the_loop_alone_passes_where_the_engine_is_silent(judged, added):
    score, detail = judged(LEFT + added, RIGHT + added)
    assert score == 10 and "silent" not in detail, detail


# Just above the limits: -86.4 dB on the left, -86.6 on the right, -89.4 in the mean of both.
@pytest.mark.parametrize("left, right, where", [(_tone(-85.4), 0.0, "left"), (0.0, _tone(-85.6), "right"), (_tone(-85.4), -_tone(-85.4), "right"),
                                                (_tone(-88.0), _tone(-88.0), "mean of both sides"), (_tone(-71.0, 50.0), _tone(-71.0, 50.0), "mean of both sides"),
                                                (_noise(-71.0, 7), _noise(-71.0, 8), "right")],
                         ids=["left alone", "right alone", "against each other", "both", "hum", "noise"])
def test_what_the_loop_adds_to_silence_is_zero(judged, left, right, where):
    score, detail = judged(LEFT + left, RIGHT + right)
    assert score == 0.0 and "on the loopback while the engine is silent" in detail and f"({where}, limit -8" in detail, detail


def test_the_note_before_may_ring_into_the_first_third_of_a_second(judged):
    before = np.where(AT_S < 0.25, 100.0 * _tone(-71.0), 0.0).astype(np.float32)
    assert judged(LEFT + before, RIGHT + before)[0] == 10


@pytest.mark.parametrize("level_db", [-80.5, -84.0, -88.0, -94.0])
def test_a_tone_the_engine_does_play_may_arrive(judged, level_db):
    # At -80.5 dB it comes back at -86.4, over the limit of the mean, and is right.
    arrived = _tone(level_db - 5.9)
    assert judged(LEFT + arrived, RIGHT + arrived, _tone(level_db))[0] == 10
    louder = _tone(level_db + 6.0)
    assert judged(LEFT + louder, RIGHT + louder, _tone(level_db))[0] == 0.0


@pytest.mark.parametrize("level_db", [-79.0, -73.0, -67.6, -61.0])
def test_what_the_loop_adds_to_a_quiet_sound_is_held_to_its_level(judged, level_db):
    """Above -80 dB the engine is not silent any more, and up to -60 nothing compared the copy with the capture."""
    arrived, foreign = _tone(level_db - 5.9), _tone(level_db - 5.9, 3000.0)
    assert judged(LEFT + arrived, RIGHT + arrived, _tone(level_db))[0] == 10
    # As loud as the engine's own tone it adds 3 dB; 10 dB under that it adds 0.4 dB, which is within the tolerance.
    assert judged(LEFT + arrived + foreign, RIGHT + arrived + foreign, _tone(level_db))[0] < 9
    assert judged(LEFT + arrived + foreign, RIGHT + arrived, _tone(level_db))[0] < 9
    assert judged(LEFT + arrived + 0.316 * foreign, RIGHT + arrived + 0.316 * foreign, _tone(level_db))[0] == 10


@pytest.mark.parametrize("floor_db", [-99.0, -99.6, -105.0])
@pytest.mark.parametrize("offset_db", [-5.9, 0.0, 6.0])
def test_the_limit_has_no_step_where_the_engine_counts_as_silent(offset_db, floor_db):
    """The same copy does not pass at -80.01 dB and fail at -79.99: what may arrive grows with the engine, and by no more than it."""
    floors = {**dict.fromkeys(path_scoring.FLOORS.values(), floor_db), "gain_offset_db": offset_db}
    def may(level_db):
        loud = _tone(0.0)
        return float(re.search(r"limit (-?[\d.]+)dB", path_scoring.heard_in_silence((_tone(level_db),) * 2, (loud, loud), SR, floors))[1])
    held = [may(level_db) for level_db in np.arange(-84.0, -76.0, 0.1)]
    steps = np.diff(held)
    assert steps.min() >= -0.101 and steps.max() <= 0.201, steps  # the text rounds to 0.1 dB


@pytest.mark.parametrize("engine, copy", [((_tone(-20.0), STILL), (_tone(-25.9), RIGHT + _tone(-80.0))),
                                          ((_tone(-20.0), -_tone(-20.0)), (_tone(-25.8), -_tone(-26.0)))],
                         ids=["one side leaks into the other", "one side against the other"])
def test_a_sound_is_not_held_to_silence(judged, engine, copy):
    assert "while the engine is silent" not in judged(*copy, engine)[1]


@pytest.mark.parametrize("gone", ["ur22_noise_floor_l_db", "ur22_noise_floor_r_db", "ur22_noise_floor_db"])
def test_a_calibration_without_the_floor_of_each_side_is_told(judged, gone):
    score, detail = judged(LEFT, RIGHT, calibration={k: v for k, v in FLOOR.items() if k != gone})
    assert score == 0.0 and f"the calibration holds no {gone}" in detail


def test_a_run_that_recorded_no_silence_says_so(judged):
    """Its calibration holds -200 for every floor, and silence was held to -75 dB without a word."""
    score, detail = judged(LEFT, RIGHT, calibration={**FLOOR, **dict.fromkeys(path_scoring.FLOORS.values(), -200.0)})
    assert score == 0.0 and "cannot be judged, calibrate again" in detail


def test_a_quiet_tone_on_one_side_against_the_other_does_arrive(monkeypatch, tmp_path):
    """In the mean of both sides it is nothing, and was called silent."""
    engine, copy = _tone(-70.0), _tone(-75.9)
    # With the level of each side, as every run calibrates it: of the mean of both there is none to compare.
    sides = {**FLOOR, "ur22_ref_db": -26.0, "gain_offset_l_db": -5.9, "gain_offset_r_db": -5.9}
    found = _recorded(monkeypatch, tmp_path, (engine, -engine), (LEFT + copy, RIGHT - copy))(sides)
    assert found["score"] >= 9 and "silent" not in found["detail"], found["detail"]
    gone = _recorded(monkeypatch, tmp_path, (engine, -engine), (LEFT + _tone(-75.0, 3.0), RIGHT + _tone(-75.0, 3.0)))(FLOOR)
    assert gone["score"] == 0.0 and "silent -9" in gone["detail"], gone["detail"]


def test_the_calibration_measures_the_floor_of_each_side():
    from audio_ears.core import calibrate
    cal = {}
    calibrate._loop_floors(cal, LEFT + _tone(-75.0, 3.0), RIGHT, SR)
    assert [round(cal[k], 1) for k in path_scoring.FLOORS.values()] == pytest.approx([-99.5, -96.4, -96.6], abs=0.15)
    assert cal["noise_floor_l_dbfs"] == pytest.approx(-75.0, abs=0.1)  # the plain level, wandering and all


def test_an_empty_copy_that_wanders_below_20_hz_is_silent(monkeypatch):
    _loop(monkeypatch, _tone(-20.0), {"a": (LEFT + _tone(-75.0, 3.0), RIGHT + _tone(-75.0, 3.0), SR)})
    results = [{"name": "a", "ur22_score": 10}]
    assert path_scoring.fail_silent_copies(results, {}, FLOOR) == 1 and results[0]["ur22_detail"] == "loopback recording silent: a"


@pytest.mark.parametrize("suite, name, recording", [("oscillators", "osc_nf_silent", "osc_nf_silent"), ("oscillators", "osc_perf_denormal", "osc_perf_denormal"),
                                                    ("filters_v2", "12-Stability", "stab_Ladder_20_0")])
@pytest.mark.parametrize("added, heard_db", [(0.0, None), (_tone(-75.0, 3.0), None), (_tone(-71.0, 50.0), -71.0), (_tone(-71.0), -71.0), (_noise(-71.0, 7), -71.0),
                                             (_tone(-62.0), -62.0)], ids=["the floor", "wandering below 20 Hz", "hum", "tone", "noise", "a louder tone"])
def test_both_suites_hold_silence_to_the_limit_in_their_own_run(monkeypatch, suite, name, recording, added, heard_db):
    found = _run(monkeypatch, suite, name, recording, LEFT + added, STILL, FLOOR)
    if heard_db is None:
        assert "while the engine is silent" not in found["ur22_detail"]
    else:
        said = re.search(rf"{recording}: (-[\d.]+)dB above 20 Hz", found["ur22_detail"])
        assert found["ur22_score"] == 0.0 and float(said[1]) == pytest.approx(heard_db, abs=0.15)
