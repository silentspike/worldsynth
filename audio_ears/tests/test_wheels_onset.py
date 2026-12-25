"""The recordings of the wheels are read from the onset of their note on, not from their own beginning."""
import numpy as np
import pytest

from audio_ears.suites import wheels

SR = 48000
PEDAL = ("Sustain-Holds", "Controllers-Reset")
ONSETS = (0.05, 0.2, 0.5, 0.8, 1.1)


def take(onset=0.5, key=1.0, pedal=0.6, held=1.0, rings=0.0, cents=0.0, length=3.3):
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


@pytest.fixture(autouse=True)
def sent(monkeypatch):
    """The commands as a run sends them: 20 ms pass with the note on and with the note off."""
    def sending(key=1.0, pedal=0.6):
        for name in PEDAL:
            monkeypatch.setitem(wheels.SENT, name, wheels.Sent(key + 0.02, key + pedal - 0.02, key + pedal + 0.001))
    sending()
    return sending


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


@pytest.mark.parametrize("pedal", (0.5, 0.7))
def test_a_pedal_that_was_sent_early_or_late_is_no_fault_of_the_note(sent, pedal):
    sent(pedal=pedal)
    assert judged(take(pedal=pedal))["objective_score"] == 10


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


def test_without_the_times_of_the_commands_nothing_is_measured(monkeypatch):
    monkeypatch.delitem(wheels.SENT, "Sustain-Holds")
    assert judged(take())["detail"].startswith("NOT MEASURED")
