"""S4-LongRun: a minute of one note under a moving cutoff. The sweep once ran between the recordings, and the test passed."""
import time
import types

import numpy as np
import pytest

from audio_ears.suites import stress

SR = 48000
SECONDS = 15.0


def swept(depth_db=18.0, level_db=-18.0):
    """The sine of the suite, its level going up and down with the cutoff every three seconds."""
    t = np.arange(int(SR * SECONDS)) / SR
    way = 0.5 - 0.5 * np.cos(2 * np.pi * t / stress.LONG_RUN_CYCLE_S)
    return (10 ** ((level_db - depth_db * way) / 20) * np.sin(2 * np.pi * 261.6256 * t)).astype(np.float32)


def judged(*takes):
    return stress.judge_long_run([(take, SR) for take in takes])


def test_four_segments_modulated_while_they_are_recorded_pass():
    r = judged(*[swept()] * 4)
    assert r["passed"] and r["objective_score"] >= 9 and min(r["segment_moved_db"]) > 15, r


def test_a_note_held_still_is_no_modulated_one():
    r = judged(*[swept(depth_db=0.0)] * 4)
    # A window of 50 ms holds 13.08 periods of this note: its level swings by up to 0.11 dB without any sweep.
    assert not r["passed"] and r["objective_score"] < 9 and max(r["segment_moved_db"]) < 0.2, r


def jump(take):
    take = take.copy()
    take[len(take) // 2:] *= -1
    return take


def still_after(seconds):
    take = swept()
    at = int(SR * seconds)
    take[at:] = swept(depth_db=0.0)[at:]
    return take


@pytest.mark.parametrize("last", [swept(depth_db=0.0), still_after(3.0), still_after(12.0), swept(level_db=-20.0), jump(swept()), np.zeros(int(SR * SECONDS), np.float32)],
                         ids=["still", "still after one cycle", "still in the last cycle", "quieter", "a jump", "silent"])
def test_one_segment_of_the_four_is_enough_to_fail(last):
    r = judged(swept(), swept(), swept(), last)
    assert not r["passed"] and r["objective_score"] < 9, r


def test_less_than_the_minute_is_not_the_minute():
    for takes in ([swept()[:3 * SR]] * 4, [swept()] * 3):
        r = judged(*takes)
        assert not r["passed"] and r["objective_score"] < 9 and "were asked for" in r["detail"], r


class Engine:
    """Plays the sine through a ladder at the cutoffs that reach it while it is recorded."""
    ws_send = None

    def __init__(self):
        self.cutoffs = []

    def set_param(self, number, value):
        if number == 31:
            self.cutoffs.append(value)

    def reset(self): pass
    def note_on(self, note, velocity): pass
    def note_off(self, note): pass

    def record(self, _send, _name, _seconds):
        begin, until = len(self.cutoffs), time.monotonic() + 2.0
        while len(self.cutoffs) < begin + 60 and time.monotonic() < until:  # one turn of the sweep is 60 steps
            time.sleep(0.005)
        # What is heard is that turn, as often as it fits into the recording.
        heard = np.tile(np.log2(self.cutoffs[begin - 1:]), int(SECONDS / stress.LONG_RUN_CYCLE_S))
        t = np.arange(int(SR * SECONDS)) / SR
        cutoff = 2 ** np.interp(t / SECONDS, np.linspace(0, 1, len(heard)), heard)
        return (0.12 * (1 + (261.6256 / cutoff) ** 2) ** -2 * np.sin(2 * np.pi * 261.6256 * t)).astype(np.float32), SR


def test_the_cutoff_moves_while_each_segment_is_recorded(monkeypatch):
    engine = Engine()
    monkeypatch.setattr(stress, "record_and_load", engine.record)
    monkeypatch.setattr(stress, "time", types.SimpleNamespace(sleep=lambda s: time.sleep(s / 10), time=lambda: time.time() * 10))
    r = stress.long_run(engine)
    assert min(r["segment_moved_db"]) > stress.LONG_RUN_MOVED_DB, r


def test_a_segment_that_breaks_off_leaves_no_note(monkeypatch):
    engine, released = Engine(), []
    engine.note_off = released.append

    def breaks_off(*_):
        raise RuntimeError("no recording")
    monkeypatch.setattr(stress, "record_and_load", breaks_off)
    with pytest.raises(RuntimeError, match="no recording"):
        stress.long_run(engine)
    assert released == [60]
