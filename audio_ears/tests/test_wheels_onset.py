"""The recordings of the wheels are read from the onset of their note on, by where the engine had the commands."""
import json

import numpy as np
import pytest

from audio_ears.core import take_events
from audio_ears.suites import wheels

SR = 48000
PEDAL = ("Sustain-Holds", "Controllers-Reset")
ONSETS = (0.05, 0.2, 0.5, 0.8, 1.1)


def take(onset=0.5, key=1.0, pedal=0.6, held=1.0, rings=0.0, cents=0.0, length=3.6):
    """A sine from `onset` on. After `key` seconds it goes to `held` of its level and by `cents`, `pedal` later to `rings`."""
    t = np.arange(int(length * SR)) / SR - onset
    since = np.maximum(t - key - pedal, 0.0)
    level = np.where(t < key, 1.0, held)
    level = np.where(since > 0.0, rings + (held - rings) * np.exp(-since / 0.01), level)
    hz = wheels.note_hz(wheels.NOTE) * 2.0 ** (np.where(t < key, 0.0, cents) / 1200.0)
    return np.where(t < 0.0, 0.0, 0.1 * level * np.sin(2.0 * np.pi * np.cumsum(hz) / SR))


def judged(signal, name="Sustain-Holds"):
    """As the suite judges what it recorded."""
    load = lambda recording: (signal, signal, SR) if recording == wheels.RECORDINGS[name] else None
    return next(r for r in wheels.judge(load, SR / 128) if r["name"] == name)


def written(on=0.5, key=None, marks=(1.0, 1.001), note=wheels.NOTE, dropped=0):
    """The events the engine writes beside a recording: the note at `on`, the others so many seconds after it."""
    at = [("note_on", note, 0.0), *(("note_off", wheels.MARK_KEY, s) for s in marks), *([("note_off", note, key)] if key else [])]
    return {"sample_rate": SR, "dropped": dropped,
            "events": [{"kind": kind, "channel": 0, "note": n, "velocity": 0, "frame": round((on + s) * SR)} for kind, n, s in at]}


@pytest.fixture(autouse=True)
def came(monkeypatch):
    """The commands where a run has them; a test may have the engine take them elsewhere."""
    def taking(key=1.0, pedal=0.6, moved=1.0):
        for name in wheels.RECORDINGS:
            events = written(key=key, marks=(key + pedal, key + pedal + 0.001)) if name in PEDAL else written(marks=(moved, moved + 0.001))
            monkeypatch.setitem(wheels.CAME, name, wheels.came_of(events, wheels.NOTE))
    taking()
    return taking


@pytest.mark.parametrize("onset", ONSETS)
@pytest.mark.parametrize("name, cents", (("Bend-Up", 200.0), ("Bend-Octave-Down", -1200.0)))
def test_a_bend_in_a_recording_that_begins_late_is_read_to_the_cent(name, cents, onset):
    found = judged(take(onset, pedal=9.0, cents=cents), name)
    assert found["objective_score"] == 10 and found["bend_cents"] == pytest.approx(cents, abs=0.5), found


@pytest.mark.parametrize("onset", ONSETS)
@pytest.mark.parametrize("name", PEDAL)
def test_a_held_note_in_a_recording_that_begins_late_is_read_at_its_level(name, onset):
    found = judged(take(onset), name)
    assert found["objective_score"] == 10 and found["held_ratio"] == pytest.approx(1.0, abs=0.01), found


@pytest.mark.parametrize("key, pedal", ((0.86, 0.55), (1.0, 0.5), (1.02, 0.7)))
def test_commands_that_came_early_or_late_in_the_sound_are_no_fault_of_the_note(came, key, pedal):
    # The first is what a loaded machine gave: 1.6 s by the clock of the sender, 1.41 s of sound.
    came(key=key, pedal=pedal)
    assert judged(take(key=key, pedal=pedal))["objective_score"] == 10


@pytest.mark.parametrize("moved", (0.7, 1.3))
def test_a_wheel_that_came_early_or_late_in_the_sound_is_read_where_it_came(came, moved):
    came(moved=moved)
    assert judged(take(key=moved, pedal=9.0, cents=-1200.0), "Bend-Octave-Down")["bend_cents"] == pytest.approx(-1200.0, abs=0.5)
    glides = judged(take(key=moved, pedal=9.0, cents=200.0), "Bend-Glide")
    assert glides["largest_step_cents"] > 90.0 and glides["passed"] is False  # a jump, and it is found


@pytest.mark.parametrize("key, pedal", ((0.3, 0.6), (1.0, 0.3), (1.6, 0.5)))
def test_commands_with_no_room_to_read_between_them_are_no_measurement(came, key, pedal):
    came(key=key, pedal=pedal)
    found = judged(take(key=key, pedal=pedal))
    assert found["detail"].startswith("NOT MEASURED") and found["passed"] is False


@pytest.mark.parametrize("off", (-0.25, -0.05, 0.1, 0.25))
def test_a_note_that_ends_before_or_after_its_command_is_red(off):
    found = judged(take(pedal=0.6 + off))
    assert found["objective_score"] <= 5 and not found["detail"].startswith("NOT MEASURED"), found


def test_a_note_let_go_a_little_early_is_red_by_its_length_alone():
    found = judged(take(pedal=0.55))
    assert found["objective_score"] == 0 and "the commands asked for" in found["detail"]


@pytest.mark.parametrize("name", PEDAL)
def test_a_pedal_that_does_not_hold_is_red(name):
    found = judged(take(pedal=0.0), name)
    assert found["objective_score"] == 0 and "did not hold" in found["detail"]


@pytest.mark.parametrize("name", PEDAL)
@pytest.mark.parametrize("rings", (0.2, 1.0))
def test_a_note_that_sounds_on_after_the_pedal_or_the_reset_is_red(name, rings):
    found = judged(take(rings=rings), name)
    assert found["objective_score"] == 0 and "sounds on" in found["detail"]


def test_a_note_held_too_quietly_is_red():
    # What the fixed times read of a recording that began late (0.65) is red where it is the note's own level.
    assert judged(take(held=0.65))["objective_score"] == 5


@pytest.mark.parametrize("signal, why", (
    (take(onset=0.0), "onset is missing"),
    (take(onset=1.5), "end is missing"),
    (np.zeros(3 * SR), "no tone"),
))
def test_a_note_that_is_not_whole_in_the_recording_is_not_measured(signal, why):
    found = judged(signal)
    assert found["objective_score"] == 0 and found["passed"] is False and why in found["detail"]


@pytest.mark.parametrize("name", ("Bend-Up", "Bend-Glide", "ModWheel-Level", "Frame-By-Matrix", *PEDAL))
def test_without_the_places_of_the_commands_nothing_is_measured(monkeypatch, name):
    monkeypatch.delitem(wheels.CAME, name)
    assert judged(take(), name)["detail"].startswith("NOT MEASURED")


def test_the_places_of_the_commands_are_those_of_the_events():
    found = wheels.came_of(written(on=0.3, key=1.0, marks=(1.6, 1.602)), wheels.NOTE)
    assert (found.key_s, found.least_s, found.most_s) == pytest.approx((1.0, 1.6, 1.602), abs=1e-4)
    assert wheels.came_of(written(), wheels.NOTE).key_s is None


@pytest.mark.parametrize("events", (
    None, written(dropped=1), written(marks=(1.0,)), written(marks=()), written(note=wheels.NOTE + 1),
), ids=("none", "dropped", "one mark", "no mark", "another note"))
def test_events_that_do_not_say_where_the_commands_came_give_no_places(events):
    assert wheels.came_of(events, wheels.NOTE) is None


@pytest.mark.parametrize("name, key", (*((name, None) for name in PEDAL), ("Bend-Up", 0.7), ("ModWheel-Level", 0.7)))
def test_a_note_off_that_is_lost_or_too_many_is_not_measured(monkeypatch, name, key):
    # A lost one is no place to read from: the suite ended there with an error.
    monkeypatch.setitem(wheels.CAME, name, wheels.came_of(written(key=key, marks=(1.6, 1.601)), wheels.NOTE))
    found = judged(take(), name)
    assert found["passed"] is False and found["detail"].startswith("NOT MEASURED") and "note off" in found["detail"]


def test_what_the_engine_is_behind_the_clock_stands_with_the_result(monkeypatch):
    # 1.41 s of sound in 1.6 s: the note is right, and the line says that the engine lost 190 ms.
    monkeypatch.setitem(wheels.CAME, "Sustain-Holds", wheels.came_of(written(key=0.86, marks=(1.41, 1.411)), wheels.NOTE, clock_s=1.6))
    found = judged(take(key=0.86, pedal=0.55))
    assert found["objective_score"] == 10 and found["engine_behind_clock_ms"] == pytest.approx(190.0, abs=0.2)


class Engine:
    """Stands in for the adapter: notes what is sent, by the clock."""
    fixture: dict = {}

    def __init__(self):
        self.sent = []

    def ws_send(self, text):
        self.sent.append(json.loads(text))

    def note_on(self, note, velocity=100):
        self.sent.append({"cmd": "note_on", "id": note})

    def note_off(self, note):
        self.sent.append({"cmd": "note_off", "id": note})

    def set_param(self, *_):
        pass

    reset = flush_ui = lambda self: None


@pytest.mark.parametrize("events, outcome", (
    (take_events.TakeTimingError("the engine wrote no events"), "NOT MEASURED"),
    (written(key=1.0, marks=(1.6, 1.601), dropped=2), "NOT MEASURED"),
    (written(key=1.0, marks=(1.6, 1.601)), "held at"),
), ids=("no file", "dropped", "whole"))
def test_a_run_without_the_events_of_the_engine_measures_nothing_by_the_clock(monkeypatch, tmp_path, events, outcome):
    def fetch(*_):
        if isinstance(events, Exception):
            raise events
        return events
    monkeypatch.setattr(wheels.take_events, "fetch", fetch)
    monkeypatch.setattr(wheels, "record_raw", lambda *_: tmp_path / "take")
    monkeypatch.setattr(wheels, "load_capture", lambda _: (take(), take(), SR))
    monkeypatch.setattr(wheels.time, "sleep", lambda _: None)
    engine = Engine()
    found = {r["name"]: r for r in wheels.run_wheels_suite(engine, {})}
    for name in PEDAL:
        assert found[name]["detail"].startswith(outcome) and found[name]["passed"] is (outcome == "held at")
    pedal = engine.sent.index({"cmd": "control_change", "cc": wheels.CC_RESET_ALL, "val": 0})
    mark = {"cmd": "note_off", "id": wheels.MARK_KEY}
    assert engine.sent[pedal - 1] == engine.sent[pedal + 1] == mark
