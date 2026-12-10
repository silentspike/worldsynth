"""The UR22 copies of the filter suite are judged by the same analysis as the captures (#538)."""
import numpy as np
import pytest

from audio_ears.core import capture
from audio_ears.suites import filters_v2


def test_the_copy_comes_back_at_the_engines_level_and_polarity(monkeypatch):
    left = np.full(1000, -0.5, dtype=np.float32)   # the loop: 6 dB down, inverted
    right = np.full(1000, -0.25, dtype=np.float32)
    monkeypatch.setattr(capture, "load_ur22_segment", lambda name, sr, calibration=None: (left, right, sr))
    monkeypatch.setattr(capture, "_calibration_gains", lambda cal: (-0.5, -0.25))
    mono, sr = filters_v2._load_ur22_copy("x", {"any": 1})
    assert np.allclose(mono, 1.0)


def test_load_reads_the_copy_only_while_the_second_pass_runs(monkeypatch):
    calls = []
    monkeypatch.setattr(filters_v2, "_load_ur22_copy", lambda name, cal: (calls.append(name) or np.ones(10, np.float32), 48000))
    filters_v2._UR22_SOURCE["calibration"] = {"c": 1}
    try:
        filters_v2._load("rec")
    finally:
        filters_v2._UR22_SOURCE["calibration"] = None
    assert calls == ["rec"]
    # Outside the second pass the engine capture is read, not the copy; and
    # a capture that is not there is no silence (it was 100 zeros).
    with pytest.raises(RuntimeError, match="missing or empty"):
        filters_v2._load("rec_not_there")
    assert calls == ["rec"]


def test_each_test_takes_the_score_of_the_same_analysis_on_the_copies(monkeypatch):
    seen = {}

    def fake_analyze(captures, calibration, test_filter=None):
        seen["source"] = filters_v2._UR22_SOURCE["calibration"]
        return [{"name": "13-VowelMorph", "objective_score": 3, "passed": False, "detail": "F1=0Hz"}]

    monkeypatch.setattr(filters_v2, "_analyze_all", fake_analyze)
    results = [{"name": "13-VowelMorph", "objective_score": 9, "ur22_score": 8},
               {"name": "only-internal", "objective_score": 9, "ur22_score": 8}]
    n = filters_v2._add_ur22_same_analysis(results, [], {"cal": 1})
    assert n == 1 and seen["source"] == {"cal": 1}
    assert results[0]["ur22_score"] == 3 and not results[0]["ur22_passed"]
    assert results[1]["ur22_score"] == 8  # the atomic analyzers' score stays
    assert filters_v2._UR22_SOURCE["calibration"] is None


def test_the_slopes_of_the_copies_end_at_the_loops_floor_at_the_level_of_the_copies(monkeypatch):
    # The second pass fitted the copies' slopes through the loop's floor (#538).
    loaded = []
    monkeypatch.setattr(filters_v2, "_load_ur22_copy", lambda name, cal: (loaded.append(name) or np.full(8192, 0.5, np.float32), 48000))
    assert filters_v2._path_floor() is None  # the engine's capture: no floor
    filters_v2._UR22_SOURCE["calibration"] = {"c": 1}
    filters_v2._UR22_SOURCE["floor"] = None
    try:
        first = filters_v2._path_floor()
        again = filters_v2._path_floor()
    finally:
        filters_v2._UR22_SOURCE["calibration"] = None
        filters_v2._UR22_SOURCE["floor"] = None
    assert loaded == ["cal_silence"]  # read once, brought to the copies' level as they are
    assert first is again and np.allclose(first, 0.5)


def test_without_a_recording_of_the_silence_the_floor_is_the_calibrations_level_at_the_copies_scale(monkeypatch):
    monkeypatch.setattr(filters_v2, "_load_ur22_copy", lambda name, cal: (np.zeros(100, np.float32), 48000))
    monkeypatch.setattr(capture, "_calibration_gains", lambda cal: (0.5, -0.5))
    filters_v2._UR22_SOURCE["calibration"] = {"noise_floor_l_dbfs": -100.0, "noise_floor_r_dbfs": -96.0}
    filters_v2._UR22_SOURCE["floor"] = None
    try:
        floor = filters_v2._path_floor()
    finally:
        filters_v2._UR22_SOURCE["calibration"] = None
        filters_v2._UR22_SOURCE["floor"] = None
    level_db = 20 * np.log10(np.sqrt(np.mean(floor.astype(np.float64) ** 2)))
    assert abs(level_db - (-100.0 + 6.02)) < 0.2  # -100 dBFS at the loop, the copies 6 dB up


def test_both_channels_come_from_the_loop_on_the_second_pass_and_a_missing_copy_is_named(monkeypatch):
    # 19-Stereo and the split pair of 15-DualRouting read the engine's capture
    # on both passes.
    left = np.full(1000, -0.5, dtype=np.float32)
    right = np.full(1000, 0.25, dtype=np.float32)
    monkeypatch.setattr(capture, "load_ur22_segment",
                        lambda name, sr, calibration=None: (left, right, sr) if name == "stereo_SVF" else None)
    monkeypatch.setattr(capture, "_calibration_gains", lambda cal: (-0.5, 0.5))
    monkeypatch.setattr(filters_v2, "load_capture", lambda path: pytest.fail("the engine's capture was read"))
    filters_v2._UR22_SOURCE["calibration"] = {"c": 1}
    filters_v2._UR22_SOURCE["missing"] = set()
    try:
        l, r, sr = filters_v2._load_stereo("stereo_SVF")
        assert np.allclose(l, 1.0) and np.allclose(r, 0.5)
        assert filters_v2._load_stereo("stereo_Ladder") is None
        assert filters_v2._UR22_SOURCE["missing"] == {"stereo_Ladder"}
    finally:
        filters_v2._UR22_SOURCE["calibration"] = None
        filters_v2._UR22_SOURCE["missing"] = set()


def test_a_test_that_is_a_recording_gets_no_ur22_score_without_its_copy(monkeypatch):
    monkeypatch.setattr(filters_v2, "_analyze_all", lambda captures, calibration, test_filter=None: (
        filters_v2._UR22_SOURCE["missing"].add("nf_Ladder") or
        [{"name": "nf_Ladder", "objective_score": 7, "passed": True, "detail": "f64 precision limit"}]))
    monkeypatch.setattr(filters_v2, "get_result_recording_map", lambda: {})
    results = [{"name": "nf_Ladder", "objective_score": 7, "detail": "f64 precision limit"}]
    filters_v2._add_ur22_same_analysis(results, [], {"c": 1})
    assert results[0]["ur22_score"] is None
    assert "no UR22 copy of: nf_Ladder" in results[0]["ur22_detail"]


def test_the_warning_of_a_copy_looks_at_the_values_measured():
    same = {"detail": "corr=0.2464", "ur22_detail": filters_v2.UR22_SAME_ANALYSIS_PREFIX + "corr=0.2464"}
    other = {"detail": "centroid 2419 Hz", "ur22_detail": filters_v2.UR22_SAME_ANALYSIS_PREFIX + "centroid 2384 Hz"}
    assert filters_v2._same_measurement(same) is True
    assert filters_v2._same_measurement(other) is False
    assert filters_v2._same_measurement({"detail": "x", "ur22_detail": "no UR22 copy of: x"}) is False
