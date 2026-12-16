"""A copy that is silent while the engine sounds passes no test of the suites that judge their copies by their own analysis."""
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
    assert path_scoring.fail_silent_copies(results, {}, {}) == 0 and results[0]["ur22_score"] == 10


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


def _run(monkeypatch, suite, name, recording, copy):
    """The suite's own run, from its takes to its verdicts, with no engine: one test whose take sounds and comes back as `copy`."""
    import importlib
    from types import SimpleNamespace
    from unittest.mock import MagicMock

    from audio_ears.core import calibrate, capture, ur22
    module = importlib.import_module(f"audio_ears.suites.{suite}")
    _loop(monkeypatch, TONE, {recording: (copy, copy, SR)})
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
    results = run(MagicMock(client=None), {}, test_filter={name})
    return next(r for r in results if r["name"] == name)


@pytest.mark.parametrize("suite, name, recording", [("oscillators", "osc_pitch_saw_A4", "osc_pitch_saw_A4"),
                                                    ("filters_v2", "9-CutoffAcc", "cutoff_500")])
def test_both_suites_give_a_silent_copy_a_zero_in_their_own_run(monkeypatch, suite, name, recording):
    # The whole run: a call in the wrong place, before the copies are judged, would be written over.
    silent = _run(monkeypatch, suite, name, recording, np.zeros(SR, np.float32))
    assert silent["ur22_score"] == 0.0 and silent["ur22_detail"] == f"loopback recording silent: {recording}"
    sounds = _run(monkeypatch, suite, name, recording, 0.5 * TONE)
    assert "silent" not in sounds["ur22_detail"], sounds
