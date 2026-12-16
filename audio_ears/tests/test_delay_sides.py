"""The ping-pong holds a repeat on the right against a burst on the left: the loop's own difference of the sides is
taken off, and one of the delay is still found, also where the two cancel."""
import numpy as np
import pytest

from audio_ears.core.checks import INTERNAL, UR22, MissingTake, Takes
from audio_ears.core.reading import judge
from audio_ears.suites import delay

SR = 48000
LOOP_DB = -0.27  # the right input of the interface against the left, as calibrated


def _ping_pong(right_db=0.0):
    """Burst and first repeat on the left, the second on the right (`right_db` off), the third on the left."""
    t = np.arange(int(0.03 * SR)) / SR
    burst = 0.2 * (2.0 * ((t * 261.63) % 1.0) - 1.0) * np.minimum(1.0, np.minimum(t / 0.001, (0.03 - t) / 0.005))
    sides = np.zeros((2, int(1.6 * SR)))
    for side, at_s, gain in ((0, 0.4, 1.0), (0, 0.6, 1.0), (1, 0.8, delay.PING_FEEDBACK * 10.0 ** (right_db / 20.0)),
                             (0, 1.0, delay.PING_FEEDBACK ** 2)):
        start = int(at_s * SR)
        sides[side, start:start + len(burst)] += gain * burst
    return sides


def _judged(monkeypatch, path, right_db=0.0, loop_db=0.0, calibration=None):
    left, right = _ping_pong(right_db)
    takes = Takes(path, calibration)
    monkeypatch.setattr(takes, "stereo", lambda name: (left, right * 10.0 ** (loop_db / 20.0), SR))
    return judge("6-PingPong", "quality", delay.judge_ping_pong(takes))


def _calibrated(loop_db):
    return {"ur22_ref_db": -26.1, "engine_ref_l_db": -20.2, "engine_ref_r_db": -20.2,
            "gain_offset_db": -5.92, "gain_offset_l_db": -5.79, "gain_offset_r_db": -5.79 + loop_db}


# Both sides held against one mono level of the engine, as calibrate.py does without a recording of its own.
AGAINST_MONO = {"ur22_ref_db": -26.1, "engine_ref_db": -20.2, "gain_offset_db": -5.92, "gain_offset_l_db": -5.79,
                "gain_offset_r_db": -6.06}


@pytest.mark.parametrize("loop_db", [LOOP_DB, -LOOP_DB, -3.0])
def test_what_the_loop_does_to_one_side_is_not_the_delays(monkeypatch, loop_db):
    result = _judged(monkeypatch, UR22, loop_db=loop_db, calibration=_calibrated(loop_db))
    assert result["objective_score"] == 10.0
    # The detail names the reading nearest to its limit, and here all are at 0 dB: the one on the right says it.
    second = next(r for r in result["readings"] if r["what"].startswith("second repeat"))
    assert f"the loop's {loop_db:+.2f} dB taken off" in second["what"]


@pytest.mark.parametrize("right_db", [0.31, -0.31])
def test_a_delay_that_is_uneven_by_more_than_the_limit_fails_over_a_loop_that_is_uneven_too(monkeypatch, right_db):
    for loop_db in (0.0, LOOP_DB, -LOOP_DB):
        result = _judged(monkeypatch, UR22, right_db, loop_db, _calibrated(loop_db))
        assert result["objective_score"] < 9.0 and not result["passed"], (right_db, loop_db, result["detail"])


def test_the_engines_own_take_is_taken_as_it_is(monkeypatch):
    result = _judged(monkeypatch, INTERNAL)
    assert result["objective_score"] == 10.0 and not any("taken off" in r["what"] for r in result["readings"])
    assert _judged(monkeypatch, INTERNAL, right_db=0.11, calibration=_calibrated(0.11))["objective_score"] < 9.0


@pytest.mark.parametrize("calibration", [None, {}, {"ur22_ref_db": -26.1, "gain_offset_db": -5.92}, AGAINST_MONO,
                                         {**_calibrated(LOOP_DB), "ur22_ref_db": -200.0}])
def test_without_the_level_of_each_side_there_is_no_verdict(monkeypatch, calibration):
    with pytest.raises(MissingTake, match="each side"):
        _judged(monkeypatch, UR22, calibration=calibration)
