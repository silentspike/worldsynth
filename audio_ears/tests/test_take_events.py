"""Where a take's notes landed, against the check's plan (2026-12-02).

The events file is the engine's (feat/wp-538-lag-frames): its example from the engine's test is used
as it is, and once with its note_on acknowledged 50 ms late.
"""
import json
import threading
import time
from types import SimpleNamespace

import pytest

from audio_ears.core import capture, checks, midi_wire, take_events
from audio_ears.core.take_events import TOLERANCE_S, Planned, TakeTimingError, check_take
from audio_ears.core.transport import TransportAdapter

SR = 48000
# The engine's example: note_on at frame 50, note_off at frame 1155.
EXAMPLE = {"run_id": "with_record", "sample_rate": SR, "lag_frames": 128, "dropped": 0,
           "events": [{"kind": "note_on", "note": 64, "velocity": 90, "frame": 50},
                      {"kind": "note_off", "note": 64, "velocity": 0, "frame": 1155}]}
PLAN = [Planned("note_on", 64, 50 / SR), Planned("note_off", 64, 1155 / SR)]


def late(events: dict, seconds: float) -> dict:
    moved = json.loads(json.dumps(events))
    moved["events"][0]["frame"] += int(seconds * SR)
    return moved


def test_notes_where_they_were_planned_pass_and_say_how_close():
    line = check_take("1-EchoTime", "delay_echo", PLAN, EXAMPLE)
    assert "2 note event(s) within 0.0 ms" in line and "lag 2.7 ms" in line


def test_a_note_acknowledged_50_ms_late_stops_the_run_with_test_plan_and_place():
    with pytest.raises(TakeTimingError) as error:
        check_take("1-EchoTime", "delay_echo", PLAN, late(EXAMPLE, 0.050))
    text = str(error.value)
    assert "1-EchoTime" in text and "delay_echo" in text
    assert "note_on 64 planned at 0.001 s, came at 0.051 s (+50.0 ms)" in text


def test_within_the_window_is_no_error():
    check_take("t", "take", PLAN, late(EXAMPLE, 0.015))


def test_a_planned_note_the_engine_did_not_play_is_an_error():
    with pytest.raises(TakeTimingError, match="note_on 67 planned at 0.500 s, not played"):
        check_take("t", "take", PLAN + [Planned("note_on", 67, 0.5)], EXAMPLE)


def test_dropped_events_are_an_error():
    dropped = dict(EXAMPLE, dropped=3)
    with pytest.raises(TakeTimingError, match="dropped 3"):
        check_take("t", "take", PLAN, dropped)


def test_an_engine_without_the_file_is_unchecked_not_an_error():
    assert "timing unchecked" in check_take("t", "take", PLAN, None)
    assert "lag 0.0 ms" in check_take("t", "take", [], dict(EXAMPLE, lag_frames=None, events=[]))


class FakeAdapter:
    fixture = None

    def __init__(self):
        self.sent = []

    def note_on(self, note, velocity):
        self.sent.append(("on", note))

    def note_off(self, note):
        self.sent.append(("off", note))

    def ws_send(self, text):
        pass


def test_rig_record_checks_the_notes_it_played_against_the_engine(monkeypatch):
    # The check waits 0.2 s for its note; the engine says it landed at 0.2 s, then 50 ms late.
    monkeypatch.setattr(capture, "record_raw", lambda send, name, seconds: f"/nowhere/{name}")
    monkeypatch.setattr(capture, "get_run_id", lambda name: "run_x")
    rig = checks.Rig(FakeAdapter())
    rig.test = "2-Onset"
    monkeypatch.setattr(rig, "settle", lambda seconds=0.05: None)

    def play(started):
        rig.at(started, 0.2)
        rig.note_on(60)

    on_time = {"sample_rate": SR, "lag_frames": 128, "dropped": 0,
               "events": [{"kind": "note_on", "note": 60, "velocity": 100, "frame": int(0.2 * SR)}]}
    monkeypatch.setattr(take_events, "fetch", lambda run_id, local_dir, name: on_time)
    rig.record("onset_take", 0.5, play)

    monkeypatch.setattr(take_events, "fetch", lambda run_id, local_dir, name: late(on_time, 0.050))
    with pytest.raises(TakeTimingError) as error:
        rig.record("onset_take", 0.5, play)
    assert "2-Onset, take onset_take" in str(error.value)
    assert "planned at 0.200 s, came at 0.250 s" in str(error.value)
    # A note played outside a take is planned nowhere.
    rig.note_on(61)
    assert rig._planned is None


def test_a_note_held_for_a_time_goes_as_one_message_with_both_its_ends(monkeypatch):
    monkeypatch.setattr(capture, "record_raw", lambda send, name, seconds: f"/nowhere/{name}")
    monkeypatch.setattr(capture, "get_run_id", lambda name: "run_x")
    adapter, plans, seen = FakeAdapter(), [], []
    adapter.play_plan = lambda groups: plans.append(groups)
    rig = checks.Rig(adapter)
    monkeypatch.setattr(rig, "settle", lambda seconds=0.05: None)
    monkeypatch.setattr(take_events, "fetch", lambda *_: None)
    monkeypatch.setattr(take_events, "check_take", lambda test, name, planned, events: seen.append(planned) or "")

    def play(started):
        rig.at(started, 0.05)
        rig.press(60, 100, 0.1)

    rig.record("held", 0.2, play)
    assert plans == [[("on", 0.0, 100, [60]), ("off", 0.1, 0, [60])]] and adapter.sent == []
    assert seen == [[Planned("note_on", 60, 0.05), Planned("note_off", 60, pytest.approx(0.15))]]


def test_a_take_without_a_run_id_asks_nobody(tmp_path, monkeypatch):
    import subprocess
    monkeypatch.setattr(subprocess, "run", lambda *a, **k: pytest.fail("no copy without a run id"))
    assert take_events.fetch("", tmp_path, "stand_in") is None


def test_midi_notes_are_planned_and_a_message_that_goes_out_late_makes_the_take_invalid(monkeypatch):
    sent, slow = [], [0.0]

    class Wire:
        def send(self, *messages):
            time.sleep(slow[0])
            sent.extend(messages)

    monkeypatch.setattr(midi_wire, "shared", lambda: Wire())
    monkeypatch.setattr(capture, "record_raw", lambda send, name, seconds: f"/nowhere/{name}")
    monkeypatch.setattr(capture, "get_run_id", lambda name: "run_x")
    monkeypatch.setattr(take_events, "fetch", lambda run_id, local_dir, name: None)
    planned = []
    monkeypatch.setattr(take_events, "check_take", lambda test, take, plan, events: planned.extend(plan) or "")
    rig = checks.Rig(FakeAdapter())
    rig.test = "O24"
    monkeypatch.setattr(rig, "settle", lambda seconds=0.05: None)

    def play(started):
        rig.at(started, 0.05)
        rig.midi([midi_wire.note_on(2, 60, 100), midi_wire.note_on(3, 88, 100)], midi_wire.pitch_bend(2, 9000))
        rig.midi(midi_wire.note_off(2, 60), midi_wire.note_on(3, 88, 0))

    rig.record("take", 0.1, play)
    assert planned == [Planned("note_on", 60, 0.05), Planned("note_on", 88, 0.05), Planned("note_off", 60, 0.05), Planned("note_off", 88, 0.05)]
    assert len(sent) == 5

    slow[0] = 0.05
    with pytest.raises(TakeTimingError, match=r"O24, take take: MIDI planned at 0.050 s went out \d+.\d ms late"):
        rig.record("take", 0.1, play)
    # The next take starts clean.
    slow[0] = 0.0
    rig.record("take", 0.1, play)


class Engine:
    """Takes what the real `set_param` sends straight to it, and when; every value takes `takes_s`."""

    def __init__(self, takes_s=0.0):
        self.sent, self.takes_s = [], takes_s
        self.adapter = adapter = TransportAdapter.__new__(TransportAdapter)
        adapter.client, adapter.ui_asked, adapter.fixture = None, False, {"wt_frame_pos": 214}
        adapter._lock, adapter._values, adapter._event_log = threading.RLock(), {}, []
        adapter._ui_active = lambda: False
        adapter._direct = self._direct

    def _direct(self, _number, value):
        self.sent.append((time.time(), value))
        time.sleep(self.takes_s)


@pytest.mark.parametrize("seconds", [0.1, 1.0])
def test_a_control_is_led_in_the_time_the_take_has_for_it(seconds):
    engine = Engine()
    rig = checks.Rig(engine.adapter)
    started = time.time()
    rig.lead(started, 0.05, "wt_frame_pos", 0.2, 0.8, seconds)
    count = round(seconds / checks.LEAD_STEP_S) + 1
    assert len(engine.sent) == count
    for i, (when, value) in enumerate(engine.sent):
        assert value == pytest.approx(0.2 + 0.6 * i / (count - 1))
        # On a machine that is held up a value is late: then the take is told to be invalid.
        assert -0.001 < when - started - 0.05 - seconds * i / (count - 1) < TOLERANCE_S + 0.005 or rig._late


def test_a_control_that_cannot_follow_makes_the_take_invalid():
    rig = checks.Rig(Engine(takes_s=0.015).adapter)
    rig.lead(time.time(), 0.0, "wt_frame_pos", 0.0, 1.0, 0.25)
    assert len(rig._late) == 1 and "of 11 of wt_frame_pos went out" in rig._late[0], rig._late


@pytest.mark.parametrize("said, outcome", [("scp: /srv/run_x.events.json: No such file or directory", None),
                                           ("no such identity: /keys/rig: No such file or directory\nrig: Permission denied (publickey).",
                                            capture.CaptureError),
                                           ("rig: Permission denied (publickey).", capture.CaptureError)])
def test_an_events_file_that_did_not_arrive_is_not_one_the_engine_did_not_write(said, outcome, tmp_path, monkeypatch):
    monkeypatch.setenv("WORLDSYNTH_EARS_SITE", "remote")
    monkeypatch.setattr(capture.time, "sleep", lambda _s: None)
    monkeypatch.setattr("subprocess.run", lambda *_a, **_k: SimpleNamespace(returncode=1, stdout="", stderr=said))
    if outcome is None:
        assert take_events.fetch("run_x", tmp_path, "take") is None
    else:
        with pytest.raises(outcome, match="Permission denied"):
            take_events.fetch("run_x", tmp_path, "take")
