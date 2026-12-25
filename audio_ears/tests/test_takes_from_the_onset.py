"""A take that is read from where it begins to sound says so, and may come late as a whole (core/take_events.py).

Through the window the one message with the notes of a take is 23 to 57 ms on its way. Suites that read from the onset and
did not say so were stopped by it: `mod_shapes`, with both ends of its note 24.4 ms late and their distance kept.
"""
import ast
import inspect
import re
from pathlib import Path

import pytest

from audio_ears.core import capture, checks, take_events
from audio_ears.core.offline import OfflineRig
from audio_ears.core.take_events import TakeTimingError

SUITES = Path(__file__).parents[1] / "suites"
SR = 48000
# What finds in a recording where it begins to sound: burst_onset, capture_onset, second_onset, _onset, burst_start, first_sound.
FINDS_THE_ONSET = re.compile(r"(^|_)onsets?$|^burst_start$|^first_sound$")


def _called(call: ast.Call) -> str:
    return call.func.attr if isinstance(call.func, ast.Attribute) else getattr(call.func, "id", "")


def takes_that_do_not_say(source: str) -> list[int]:
    """The lines of `source` that record while something is played without saying whether the take is read from its onset,
    in a suite that looks for one. A suite that reads from fixed places has nothing to say."""
    calls = [node for node in ast.walk(ast.parse(source)) if isinstance(node, ast.Call)]
    if not any(FINDS_THE_ONSET.search(_called(call)) for call in calls):
        return []
    return [call.lineno for call in calls if _called(call) == "record"
            and (len(call.args) > 2 or any(k.arg == "during" for k in call.keywords))
            and not any(k.arg == "from_onset" for k in call.keywords)]


def _suites() -> list[Path]:
    return sorted(path for path in SUITES.glob("*.py") if "rig.record(" in path.read_text())


@pytest.mark.parametrize("path", _suites(), ids=lambda path: path.stem)
def test_every_suite_that_looks_for_the_onset_says_of_each_take_whether_it_is_read_from_there(path):
    assert takes_that_do_not_say(path.read_text()) == []


def test_the_rule_reaches_the_suites_it_is_for_and_sees_a_take_that_says_nothing():
    assert {"colored_noise", "delay", "mod_shapes", "quality_tiers", "reverb", "vocoder", "voice_range"} <= {p.stem for p in _suites()}
    silent = "def play(rig):\n    rig.record('a', 1.0, during=strike)\n    rig.record('b', 1.0, strike)\n    rig.record('c', 1.0)\n"
    reads = "def judge(x):\n    return echoes.burst_onset(x)\n"
    assert takes_that_do_not_say(silent) == [] and takes_that_do_not_say(silent + reads) == [2, 3]
    assert takes_that_do_not_say(silent.replace("strike)", "strike, from_onset=True)") + reads) == []


def test_a_take_is_recorded_offline_with_the_same_words():
    assert list(inspect.signature(OfflineRig.record).parameters) == list(inspect.signature(checks.Rig.record).parameters)


class Clock:
    """The time of the checks, slept through at once."""

    def __init__(self):
        self.now = 1000.0

    def time(self):
        return self.now

    def sleep(self, seconds):
        self.now += max(0.0, seconds)


class Window:
    """An adapter whose messages are `late` on their way: what the engine played, on the clock of the take."""
    fixture = None

    def __init__(self, clock, late, apart=0.0):
        self.clock, self.late, self.apart = clock, late, apart
        self.played = []

    def _event(self, kind, note, at):
        self.played.append((f"note_{kind}", note, at + self.late + (self.apart if kind == "off" else 0.0)))

    def play_plan(self, groups):
        for kind, at, _velocity, notes in groups:
            for note in notes:
                self._event(kind, note, self.clock.now + at)

    def note_on(self, note, _velocity=100):
        self._event("on", note, self.clock.now)

    def note_off(self, note):
        self._event("off", note, self.clock.now)

    def set_param(self, _name, _value):
        pass

    def ws_send(self, _text):
        pass


@pytest.fixture
def window(monkeypatch):
    """play(function of a rig, late, apart): the function plays its takes through such a window."""
    def play(plays, late, apart=0.0):
        clock = Clock()
        adapter = Window(clock, late, apart)
        rig = checks.Rig(adapter)
        rig.test = "the check"
        monkeypatch.setattr(checks, "time", clock)
        monkeypatch.setattr(capture, "record_raw", lambda _send, name, _seconds: f"/nowhere/{name}")
        monkeypatch.setattr(capture, "get_run_id", lambda _name: "run_x")
        monkeypatch.setattr(take_events, "fetch", lambda *_: {"sample_rate": SR, "dropped": 0, "events": [
            {"kind": kind, "note": note, "velocity": 100, "frame": round((at - rig._started) * SR)} for kind, note, at in adapter.played]})
        plays(rig)
    return play


def _delay(rig):
    from audio_ears.suites import delay
    delay.play_time(rig)


def _freeze(rig):
    from audio_ears.suites import delay
    delay.play_freeze(rig)


def _reverb(rig):
    from audio_ears.suites import reverb
    reverb.play_idle(rig)


def _mod_shapes(rig):
    from audio_ears.suites import mod_shapes
    mod_shapes.hold(rig, "ms_sustain", 2.5, 1.5)


def _voice_range(rig):
    from audio_ears.suites import voice_range
    voice_range.glide_take(rig, "vr_glide", 72, 84, 1.05)


def _colored_noise(rig):
    from audio_ears.suites import colored_noise
    colored_noise.hold(rig, "cn_white", 1.0)


def _quality_tiers(rig):
    from audio_ears.suites import quality_tiers
    quality_tiers.hold(rig, "qt_same", 1.0, 60)


def _tier_under_the_note(rig):
    from audio_ears.suites import quality_tiers
    quality_tiers.hold(rig, "qt_under", 1.0, 60, during=lambda _started: rig.set("quality", 1))


ONE_MESSAGE = [_delay, _reverb, _mod_shapes, _voice_range, _colored_noise, _quality_tiers]


@pytest.mark.parametrize("plays", ONE_MESSAGE)
@pytest.mark.parametrize("late", [0.0, 0.0244, 0.057])
def test_a_take_in_one_message_may_come_as_late_as_the_window_takes(window, plays, late):
    window(plays, late)


@pytest.mark.parametrize("plays", ONE_MESSAGE)
def test_later_than_any_window_takes_it_is_no_measurement(window, plays):
    with pytest.raises(TakeTimingError, match=r"the take begins \+150.0 ms from its plan"):
        window(plays, 0.150)


@pytest.mark.parametrize("plays", [_delay, _reverb, _mod_shapes, _voice_range])
def test_a_note_let_go_late_against_its_beginning_is_no_measurement(window, plays):
    with pytest.raises(TakeTimingError, match="as late as its take"):
        window(plays, 0.040, apart=0.005)


@pytest.mark.parametrize("plays", [_freeze, _tier_under_the_note])
def test_a_control_turned_in_the_take_found_its_own_way_and_the_note_keeps_to_its_plan(window, plays):
    window(plays, 0.015)
    with pytest.raises(TakeTimingError, match=r"\+24.4 ms"):
        window(plays, 0.0244)


def test_the_second_note_of_the_vocoder_is_found_from_the_first_however_late_the_take():
    import numpy as np
    from audio_ears.suites import vocoder
    first, off, again = vocoder.ONSET_TIMES
    for late in (0.0, 0.057, 0.100):
        t = np.arange(int(vocoder.ONSET_SECONDS * SR)) / SR - late
        # The first note rings on for 60 ms after it was let go.
        x = np.where(((t >= first) & (t < off + 0.06)) | (t >= again), 0.5, 0.0)
        assert abs(vocoder.second_onset(x, SR) - (again + late) * SR) <= 1
