"""A copy that is silent while the engine sounds passes no test of the suites that judge their copies by their own analysis."""
import numpy as np
import pytest

from audio_ears.core import path_scoring

SR = 48000
TONE = 0.1 * np.sin(2 * np.pi * 440.0 * np.arange(SR) / SR).astype(np.float32)
NOISE = (np.random.default_rng(1).standard_normal(SR) * 10.0 ** (-90.0 / 20.0)).astype(np.float32)


def _loop(monkeypatch, engine, copies):
    monkeypatch.setattr(path_scoring, "_steady_mono_from_capture", lambda name, sr=SR: engine)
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


def test_one_channel_is_enough_and_a_missing_score_stays_missing(monkeypatch):
    _loop(monkeypatch, TONE, {"left": (TONE, NOISE, SR), "b": (NOISE, NOISE, SR)})
    results = [{"name": "left", "ur22_score": 9}, {"name": "b", "ur22_score": None}, {"name": "gone", "ur22_score": 7}]
    assert path_scoring.fail_silent_copies(results, {}, {}) == 0
    assert [r["ur22_score"] for r in results] == [9, None, 7]


@pytest.mark.parametrize("suite, run", [("oscillators", "fail_silent_copies(results, {}, calibration)"),
                                        ("filters_v2", "fail_silent_copies(results, get_result_recording_map(), calibration)")])
def test_both_suites_ask_after_their_own_analysis(suite, run):
    import importlib
    from pathlib import Path
    text = Path(importlib.import_module(f"audio_ears.suites.{suite}").__file__).read_text()
    assert text.index("_add_ur22_scores(results, calibration)\n") < text.index(run)
