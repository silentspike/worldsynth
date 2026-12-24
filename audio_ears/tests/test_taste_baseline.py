"""The taste gate compares a golden patch with its baseline, and a baseline is a sound (#487)."""
import json

import pytest

from audio_ears.core import baselines
from audio_ears.suites.filters import NOT_A_SOUND_DB, judge_against_baseline

BANDS = [-60.0, -40.0, -20.0, -8.0, -3.0, -6.0, -10.0, -14.0, -18.0, -22.0, -26.0, -30.0,
         -34.0, -38.0, -42.0, -46.0, -50.0, -54.0, -58.0, -62.0, -66.0, -70.0, -74.0]
PATCH = {"rms": -23.1, "centroid": 165.0, "flatness": 0.3423, "bands_db": BANDS}
SILENCE = {"rms": -200.0, "centroid": 0.0, "flatness": 1.000001}


@pytest.fixture(autouse=True)
def approved(monkeypatch):
    """Every file here counts as approved; what the registry asks is in test_baseline_registry.py."""
    monkeypatch.setattr(baselines, "unapproved", lambda path: None)


def test_a_run_without_a_baseline_writes_none_and_compares_nothing(tmp_path):
    path = tmp_path / "bass.json"
    for _ in range(2):  # the second run used to pass against the first
        verdict = judge_against_baseline(dict(PATCH), path)
        assert not verdict["passed"] and verdict["score"] == 0
        assert verdict["not_checked"] == "no baseline" and verdict["note"] == "not checked: no baseline"
        assert list(tmp_path.iterdir()) == []


def test_silence_is_never_stored_as_a_baseline(tmp_path):
    # What happened on 2026-11-17: the capture failed, the suite analysed zeros and kept them.
    path = tmp_path / "bass.json"
    verdict = judge_against_baseline(SILENCE, path)
    assert not verdict["passed"] and verdict["score"] == 0
    assert "nothing was recorded" in verdict["note"]
    assert not path.exists()


def test_a_baseline_of_silence_is_named_not_compared_with(tmp_path):
    # The files that were on the laptop and went to the appliance with every run.
    path = tmp_path / "bass.json"
    path.write_text(json.dumps(SILENCE))
    verdict = judge_against_baseline(PATCH, path)
    assert not verdict["passed"] and verdict["score"] == 0
    assert "is silence" in verdict["note"]
    assert json.loads(path.read_text()) == SILENCE  # nothing is overwritten on its own


def test_same_patch_passes_and_a_drift_is_a_drift(tmp_path):
    path = tmp_path / "bass.json"
    path.write_text(json.dumps(PATCH))
    same = judge_against_baseline(dict(PATCH), path)
    assert same["passed"] and same["score"] == 10
    # 3 dB and 500 Hz used to pass: a level 1.9 dB down and the centroid of
    # a bass at 400 Hz for 165 (+1530 cents) passed with 8 (#538, A10).
    assert not judge_against_baseline(dict(PATCH, rms=-25.0), path)["passed"]
    assert not judge_against_baseline(dict(PATCH, centroid=400.0), path)["passed"]
    far = judge_against_baseline(dict(PATCH, rms=-32.1), path)  # the level of a voice moved by 9 dB
    assert not far["passed"] and far["score"] == 5 and "DRIFT" in far["note"]
    assert json.loads(path.read_text()) == PATCH


def test_the_bounds_and_their_grades(tmp_path):
    path = tmp_path / "bass.json"
    path.write_text(json.dumps(PATCH))
    assert judge_against_baseline(dict(PATCH, rms=-23.5), path)["score"] == 10      # 0.4 dB
    assert judge_against_baseline(dict(PATCH, rms=-23.8), path)["score"] == 9       # 0.7 dB
    assert judge_against_baseline(dict(PATCH, centroid=165.0 * 2 ** (40 / 1200)), path)["score"] == 9
    assert not judge_against_baseline(dict(PATCH, centroid=165.0 * 2 ** (60 / 1200)), path)["passed"]


def test_the_shape_is_judged_where_the_centroid_does_not_see_it(tmp_path):
    # One band 3 dB up, its neighbour 3 dB down: the centroid hardly moves.
    path = tmp_path / "bass.json"
    path.write_text(json.dumps(PATCH))
    tilted = list(BANDS)
    tilted[3] += 3.0
    tilted[5] -= 3.0
    verdict = judge_against_baseline(dict(PATCH, bands_db=tilted), path)
    assert not verdict["passed"] and abs(verdict["drift"]["shape_db"] - 3.0) < 1e-9
    # Bands more than 40 dB under the strongest are not judged.
    quiet = list(BANDS)
    quiet[-1] += 10.0
    assert judge_against_baseline(dict(PATCH, bands_db=quiet), path)["passed"]


def test_a_baseline_without_band_levels_gives_no_verdict(tmp_path):
    path = tmp_path / "bass.json"
    old = {k: v for k, v in PATCH.items() if k != "bands_db"}
    path.write_text(json.dumps(old))
    verdict = judge_against_baseline(dict(PATCH), path)
    assert not verdict["passed"] and "no band levels" in verdict["note"]


def test_the_floor_is_far_below_a_voice():
    # A plain voice has an RMS of -17 dBFS; the quietest golden patch about -30.
    assert NOT_A_SOUND_DB <= -70.0
