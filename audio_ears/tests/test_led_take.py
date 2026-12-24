"""A sweep is recorded whole, and scored by the course it takes (2026-12-24).

Each step waited its length and what `set_param` waits besides: the take was over when the control had gone three
quarters of its way. And a sound that stood still got a 9 from O29 and O30, whose name says it moves.
"""
import json

import numpy as np
import pytest

from audio_ears.suites import led_take
from audio_ears.suites.osc_analyzers import OFF_COURSE_AT_MOST, OscMotionAnalyzer

SR, C4 = 48000, 261.6256


class Clock:
    """time.monotonic and time.sleep of a machine that does nothing else."""

    def __init__(self, monkeypatch):
        self.now = 100.0
        monkeypatch.setattr(led_take.time, "monotonic", lambda: self.now)
        monkeypatch.setattr(led_take.time, "sleep", self.sleep)

    def sleep(self, seconds):
        self.now += max(0.0, seconds)


def _lead(clock, waits=0.02, holds=lambda value: value, steps=60):
    sent = []

    def put(value):
        sent.append((clock.now - 100.0, value))
        clock.sleep(waits)

    return led_take.lead(put, lambda: holds(sent[-1][1]), 0.0, 1.0, 3.0, steps, 100.0), sent


def test_what_a_step_waits_does_not_lengthen_the_way(monkeypatch):
    led, sent = _lead(Clock(monkeypatch))
    assert len(sent) == 61 and sent[-1][1] == 1.0
    assert max(abs(at - value * 3.0) for at, value in sent) < 1e-6
    assert led["held"] == 1.0 and led["led_s"] < 3.1


def test_the_take_is_whole_only_if_the_engine_stood_at_the_end_before_it(tmp_path, monkeypatch):
    clock = Clock(monkeypatch)
    led, _ = _lead(clock)
    led_take.write(tmp_path, "take", led)
    assert led_take.why_not_whole(tmp_path, "take", 3.3) is None
    assert "nothing says" in led_take.why_not_whole(tmp_path, "another", 3.3)
    # The timing of before: 60 steps of 50 ms and 20 ms more each are 4.2 s, the take is 3.3 s long.
    late, _ = _lead(Clock(monkeypatch), waits=0.071)
    led_take.write(tmp_path, "take", late)
    assert "after 4.3" in led_take.why_not_whole(tmp_path, "take", 3.3)
    # The last step never came, or nothing answered.
    for holds, said in ((lambda value: 0.75, "held 0.75"), (lambda value: None, "held None")):
        led, _ = _lead(Clock(monkeypatch), holds=holds)
        assert led["led_s"] is None
        led_take.write(tmp_path, "take", json.loads(json.dumps(led)))
        assert said in led_take.why_not_whole(tmp_path, "take", 3.3)


def _take(kind, amount_at, noise_db=None):
    """The naive saw through the warp as warp.zig has it, at 8 times the rate, then low-passed: 3.3 s of it."""
    from scipy.signal import lfilter, resample_poly
    over = 8
    t = np.arange(int(3.3 * SR * over)) / (SR * over)
    # The engine's smoother of a warp amount: one pole, 20 ms.
    kept = np.exp(-1.0 / (0.020 * SR * over))
    asked = np.clip(amount_at(t), 0.0, 1.0)
    amount, _ = lfilter([1.0 - kept], [1.0, -kept], asked, zi=[kept * asked[0]])
    phase = (t * C4) % 1.0
    if kind == "warp":
        turns = 5.0 * amount
        bent = np.where(turns > 1e-6, np.sin(np.pi * turns * (2.0 * phase - 1.0)), 2.0 * phase - 1.0)
    else:
        width = 0.5 + 0.4 * amount
        bent = 2.0 * np.where(phase < width, 0.5 * phase / width, 0.5 + 0.5 * (phase - width) / (1.0 - width)) - 1.0
    # Without its mean, as the engine puts it out.
    take = 0.2 * lfilter([1, -1], [1, -0.9995], resample_poly(bent, 1, over))
    if noise_db is not None:
        take = take + 10 ** (noise_db / 20) * np.random.default_rng(1).normal(size=take.size)
    return take.astype(np.float32)


EVEN = np.arange(61) * 0.05  # 60 steps over 3 s, as they are sent on a machine that keeps up


def _way(sent=EVEN, moved=0.04, to=1.0):
    """The amount asked for: a step more at each time of `sent`, which lie `moved` later in the take."""
    return lambda t: to * np.searchsorted(np.asarray(sent)[1:] + moved, t, side="right") / (len(sent) - 1)


def _judge(take, kind, sent=EVEN):
    return OscMotionAnalyzer().analyze_and_score(take, SR, expected_freq=C4, motion_kind=kind, sent_s=list(sent))


HUNG = np.where((EVEN > 1.5) & (EVEN < 1.7), 1.7, EVEN)  # nothing for 0.2 s, then all of it at once


@pytest.mark.parametrize("kind", ["warp", "pwm"])
@pytest.mark.parametrize("sent, moved, noise_db", [
    (EVEN, 0.0, None), (EVEN, 0.11, None), (EVEN, 0.04, -94.0), (EVEN, -0.05, None), (EVEN, -0.12, None),
    (np.arange(61) * 0.053, 0.03, None), (np.arange(61) * 0.0483, 0.03, None), (HUNG, 0.04, None),
], ids=["at once", "late", "with the noise of a sound card", "before the take", "well before the take", "slower steps", "faster steps", "a step that hung"])
def test_a_whole_way_is_on_its_course_whenever_its_steps_went_out(kind, sent, moved, noise_db):
    got = _judge(_take(kind, _way(sent, moved), noise_db), kind, sent)
    assert got["off_course"] < 0.5 * OFF_COURSE_AT_MOST[kind] and got["score"] >= 9, got["detail"]


@pytest.mark.parametrize("kind", ["warp", "pwm"])
@pytest.mark.parametrize("fault", [
    _way(np.arange(61) * 0.071),  # the timing of before: the take ends at 0.77
    _way(to=0.75), _way(to=0.5), _way(to=0.9),
    lambda t: 0.0 * t,            # nothing moved
    lambda t: 0.0 * t + 1.0,
    lambda t: 1.0 - _way()(t),    # the wrong way round
], ids=["the timing of before", "to three quarters", "to a half", "to 0.9", "stands at 0", "stands at 1", "backwards"])
def test_a_way_that_is_not_the_whole_one_is_red(kind, fault):
    for noise_db in (None, -94.0):
        got = _judge(_take(kind, fault, noise_db), kind)
        assert got["off_course"] > 1.4 * OFF_COURSE_AT_MOST[kind] and got["score"] <= 3, got["detail"]


@pytest.mark.parametrize("moved", [0.0, 0.04, 0.11])
def test_folding_in_twelve_coarse_steps_is_red(moved):
    # The closest of the faults. The width of a pulse moves the centroid too little to tell 12 steps from 60 (0.7 % at most).
    got = _judge(_take("warp", _way(np.arange(13) * 0.25, moved)), "warp")
    assert got["off_course"] > 1.4 * OFF_COURSE_AT_MOST["warp"] and got["score"] <= 3, got["detail"]


def test_the_steps_are_noted_when_they_go_out_and_an_answer_that_fails_is_asked_again(monkeypatch):
    clock, asked = Clock(monkeypatch), []

    def holds(value):
        asked.append(value)
        if len(asked) == 1:
            raise ConnectionRefusedError
        return value
    led, sent = _lead(clock, waits=0.053, holds=holds)
    assert led["sent_s"] == pytest.approx([at for at, _ in sent]) and led["sent_s"][-1] == pytest.approx(60 * 0.053)
    assert len(asked) == 2 and led["held"] == 1.0


def test_a_take_with_nothing_in_it_is_red():
    got = _judge(np.zeros(int(3.3 * SR), dtype=np.float32), "warp")
    assert got["score"] <= 3, got["detail"]
