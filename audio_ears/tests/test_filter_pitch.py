"""23-SelfPitch reads a pitch to a hundredth of a cent, and fails what is off, sways or falls silent."""
from __future__ import annotations

from unittest.mock import MagicMock

import numpy as np
import pytest

from audio_ears.suites import filters_v2
from audio_ears.suites.filter_pitch import CUTOFFS_HZ, HEARD_CT, SINGING, TREMBLE_CT, by_recording, cents_off, in_tune, judge_pitch, recording, tremble_ct, worse_side

SR = 48000


def tone(hz: float, cents: float = 0.0, sway: float = 0.0, seconds: float = 1.0, rate: float = 1.5) -> np.ndarray:
    t = np.arange(int(seconds * SR)) / SR
    now = hz * 2.0 ** ((cents + sway * np.sin(2.0 * np.pi * rate * t)) / 1200.0)
    phase = 2.0 * np.pi * np.cumsum(now) / SR
    # The third harmonic a saturated filter has, some mean, and the loop's noise.
    noise = np.random.default_rng(7).normal(0.0, 1.6e-5, len(t))
    return 0.1 * np.sin(phase) + 0.005 * np.sin(3.0 * phase) + 0.002 + noise


def takes(**changed: np.ndarray) -> dict[str, tuple[np.ndarray, int]]:
    found = {recording(name, hz): (tone(hz), SR) for name in SINGING for hz in CUTOFFS_HZ}
    return found | {key: (x, SR) for key, x in changed.items()}


@pytest.mark.parametrize("hz", CUTOFFS_HZ)
@pytest.mark.parametrize("cents", [-5.0, 0.0, 2.0])
def test_a_pitch_is_read_as_it_is(hz: float, cents: float) -> None:
    found, _ = cents_off(tone(hz, cents), SR, hz)
    assert found == pytest.approx(cents, abs=0.1)


def test_filters_on_their_cutoff_pass() -> None:
    found = judge_pitch(takes())
    assert in_tune(found) and found["off_ct"] < 0.1 and found["tremble_ct"] < 0.3, found["detail"]


@pytest.mark.parametrize("fault", [{"cents": 5.0}, {"cents": -5.0}, {"sway": 6.0}])
def test_one_filter_off_or_swaying_fails_the_test(fault: dict[str, float]) -> None:
    assert judge_pitch(takes(pitch_Diode_1760=tone(1760.0, **fault)))["off_ct"] > HEARD_CT


@pytest.mark.parametrize("hz, rate, sway", [
    # A 1 kHz tone that moves by 3 Hz twice a second, and by 60 Hz three
    # hundred times, as 23-Jitter was tested before this: the windows of
    # 200 ms average the second out.
    (1000.0, 2.0, 5.2), (1000.0, 300.0, 100.0), (1000.0, 30.0, 4.5), (440.0, 60.0, 4.5), (110.0, 20.0, 4.5), (7040.0, 300.0, 4.5),
])
def test_what_trembles_is_read_and_fails(hz: float, rate: float, sway: float) -> None:
    # 1.4 s, so that what is left between the two ends holds whole turns of the slowest.
    found = tremble_ct(tone(hz, sway=sway, rate=rate, seconds=1.4), SR, hz)
    assert found == pytest.approx(sway / 2 ** 0.5, rel=0.1) and found > TREMBLE_CT
    assert tremble_ct(tone(hz), SR, hz) < 0.3


def test_a_fast_tremble_fails_the_test_though_every_window_is_in_tune() -> None:
    found = judge_pitch(takes(pitch_K35_1760=tone(1760.0, sway=100.0, rate=300.0)))
    assert found["off_ct"] <= HEARD_CT and not in_tune(found), found["detail"]


@pytest.mark.parametrize("take", [np.zeros(SR), np.zeros(100), tone(1760.0, seconds=0.15)])
def test_silence_and_a_take_that_is_too_short_have_no_pitch(take: np.ndarray) -> None:
    assert not in_tune(judge_pitch(takes(pitch_Ladder_1760=take)))


@pytest.mark.parametrize("take", [tone(1760.0, sway=120.0, rate=300.0, seconds=0.5), tone(1760.0, seconds=0.5)], ids=["trembles", "steady"])
def test_a_take_too_short_for_its_tremble_is_not_passed_by_its_pitch_alone(take: np.ndarray) -> None:
    # Its windows are in tune; what trembles cannot be read, and a value that is no number was lost among the others.
    found = judge_pitch(takes(pitch_Ladder_1760=take))
    assert not in_tune(found) and "off_ct" not in found, found
    assert "Ladder at 1760 Hz" in found["detail"] and "too short to judge" in found["detail"], found["detail"]
    assert "off_ct" not in by_recording(found, judge_pitch(takes()))["pitch_Ladder_1760"]


def test_a_filter_that_dies_away_is_not_in_tune() -> None:
    x = tone(440.0)
    x[int(0.6 * SR):] *= 1e-4
    found = judge_pitch(takes(pitch_SVF_440=x))
    assert "off_ct" not in found and "SVF at 440 Hz" in found["detail"]


def test_a_missing_recording_is_named() -> None:
    some = takes()
    del some["pitch_K35_7040"]
    found = judge_pitch(some)
    assert "off_ct" not in found and "K35 at 7040 Hz" in found["detail"]


@pytest.mark.parametrize("fault", [tone(1760.0, 5.0), tone(1760.0, sway=100.0, rate=300.0), np.zeros(SR)], ids=["off", "trembles", "silent"])
@pytest.mark.parametrize("side", [0, 1])
def test_one_channel_is_enough_to_fail(fault: np.ndarray, side: int) -> None:
    good, bad = judge_pitch(takes()), judge_pitch(takes(pitch_SVF_1760=fault))
    assert in_tune(worse_side(good, good))
    found = worse_side(*((bad, good) if side == 0 else (good, bad)))
    assert not in_tune(found), found["detail"]


@pytest.mark.parametrize("fault, score", [(tone(1760.0), 10), (tone(1760.0, 5.0), 3), (tone(1760.0, sway=100.0, rate=300.0), 3)],
                         ids=["on its cutoff", "off", "trembles"])
def test_each_recording_is_judged_by_the_bounds_of_the_test(fault: np.ndarray, score: int) -> None:
    good, one = judge_pitch(takes()), judge_pitch(takes(pitch_Diode_1760=fault))
    found = by_recording(good, one)  # one channel is enough
    scores = {key: filters_v2.score_recording(key, measured) for key, measured in found.items()}
    assert len(scores) == 16 and scores.pop("pitch_Diode_1760") == score and set(scores.values()) == {10}


def test_a_recording_that_is_silent_on_one_channel_has_no_verdict() -> None:
    found = by_recording(judge_pitch(takes()), judge_pitch(takes(pitch_SVF_440=np.zeros(SR))))
    assert "off_ct" not in found["pitch_SVF_440"] and "off_ct" in found["pitch_SVF_110"]
    with pytest.raises(KeyError):
        filters_v2.score_recording("pitch_SVF_440", found["pitch_SVF_440"])


def test_what_is_recorded_is_the_voice_that_was_struck(monkeypatch: pytest.MonkeyPatch) -> None:
    """A second key would be a voice of its own, with nothing to set its filter off."""
    adapter, told = MagicMock(), []
    adapter.fixture = {}
    adapter.note_on.side_effect = lambda note, *_: told.append("strike")
    adapter.note_off.side_effect = lambda note: told.append("let go")
    adapter.set_param.side_effect = lambda name, value: told.append(f"level {value:g}") if name == "osc_level" else None
    monkeypatch.setattr(filters_v2.time, "sleep", lambda _: None)
    monkeypatch.setattr(filters_v2, "_plog", lambda _: None)
    monkeypatch.setattr(filters_v2, "record_and_load", lambda _, name, dur: told.append(name))
    captures = filters_v2._capture_all(adapter, False, {"23-SelfPitch"})
    names = [recording(name, hz) for name in SINGING for hz in CUTOFFS_HZ]
    assert [c["name"] for c in captures] == names
    assert told == [step for name in names for step in ("level 1", "level 1", "strike", "level 0", name, "let go")]
