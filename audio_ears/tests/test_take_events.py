"""Where a take's notes landed, against the check's plan (2026-12-02).

The events file is the engine's (src/io/capture_writer.zig), used as it is and once with its note_on 50 ms late.
"""
import json
import time
from types import SimpleNamespace

import pytest

from audio_ears.core import capture, checks, take_events
from audio_ears.core.take_events import Planned, TakeTimingError, check_take

SR = 48000
# The engine's example: note_on at frame 50, note_off at frame 1155.
EXAMPLE = {"sample_rate": SR, "dropped": 0,
           "events": [{"kind": "note_on", "note": 64, "velocity": 90, "frame": 50},
                      {"kind": "note_off", "note": 64, "velocity": 0, "frame": 1155}]}
PLAN = [Planned("note_on", 64, 50 / SR), Planned("note_off", 64, 1155 / SR)]


def late(events: dict, seconds: float) -> dict:
    moved = json.loads(json.dumps(events))
    moved["events"][0]["frame"] += int(seconds * SR)
    return moved


def test_notes_where_they_were_planned_pass_and_say_how_close():
    line = check_take("1-EchoTime", "delay_echo", PLAN, EXAMPLE)
    assert "2 note event(s) within 0.0 ms" in line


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

    on_time = {"sample_rate": SR, "dropped": 0,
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


def test_the_burst_of_the_delay_suite_plans_its_release_where_it_lets_go(monkeypatch):
    # Slept out and let go by itself, the release was planned where the note began: 50 ms off in every take.
    from audio_ears.suites import delay
    adapter, plans = FakeAdapter(), []
    adapter.play_plan = lambda groups: plans.append(groups)
    rig = checks.Rig(adapter)
    rig._planned = []
    delay.burst(rig, time.time() - delay.BURST_AT_S)
    assert rig._planned == [Planned("note_on", delay.C4, delay.BURST_AT_S),
                            Planned("note_off", delay.C4, pytest.approx(delay.BURST_AT_S + delay.BURST_S))]
    assert len(plans) == 1 and adapter.sent == []


def test_a_note_held_without_a_plan_of_the_adapter_lets_go_where_it_was_meant_to():
    # No play_plan: both ends by themselves, the release after the time held, not at the place of the beginning.
    adapter = FakeAdapter()
    rig = checks.Rig(adapter)
    rig._planned = []
    rig.at(time.time() - 0.4, 0.4)
    rig.press(60, 100, 0.05)
    assert rig._planned == [Planned("note_on", 60, 0.4), Planned("note_off", 60, pytest.approx(0.45))]
    assert adapter.sent == [("on", 60), ("off", 60)]


def test_two_keys_of_the_voice_range_suite_let_go_at_once_come_in_one_message(monkeypatch):
    # Sent one by one, the second release came 20 ms after the first: the adapter waits after each.
    from audio_ears.suites import voice_range
    adapter, plans = FakeAdapter(), []
    adapter.play_plan = lambda groups: plans.append(groups)
    rig = checks.Rig(adapter)
    monkeypatch.setattr(rig, "record", lambda name, seconds, during: during(time.time()))
    rig._planned = []
    voice_range.keys(rig, "chord", 0.3, [(0.05, 84, 30), (0.08, 90, 127), (0.1, 84, None), (0.1, 90, None)])
    assert plans == [[("on", 0.0, 30, [84]), ("on", pytest.approx(0.03), 127, [90]),
                      ("off", pytest.approx(0.05), 0, [84]), ("off", pytest.approx(0.05), 0, [90])]]
    assert adapter.sent == []
    assert [(p.kind, p.note, round(p.at_s, 3)) for p in rig._planned] == [
        ("note_on", 84, 0.05), ("note_on", 90, 0.08), ("note_off", 84, 0.1), ("note_off", 90, 0.1)]


def test_a_take_without_a_planned_note_does_not_read_as_one_on_time():
    said = check_take("t", "held", [], {"sample_rate": SR, "dropped": 0, "events": []})
    assert "no note planned" in said and "within" not in said


def test_a_take_without_a_run_id_asks_nobody(tmp_path, monkeypatch):
    import subprocess
    monkeypatch.setattr(subprocess, "run", lambda *a, **k: pytest.fail("no copy without a run id"))
    assert take_events.fetch("", tmp_path, "stand_in") is None


@pytest.mark.parametrize("said, outcome", [("scp: /srv/run_x.events.json: No such file or directory", TakeTimingError),
                                           ("no such identity: /keys/rig: No such file or directory\nrig: Permission denied (publickey).",
                                            capture.CaptureError),
                                           ("rig: Permission denied (publickey).", capture.CaptureError)])
def test_a_recording_without_its_events_is_an_error_that_says_whose(said, outcome, tmp_path, monkeypatch):
    monkeypatch.setenv("WORLDSYNTH_EARS_SITE", "remote")
    monkeypatch.setattr(capture.time, "sleep", lambda _s: None)
    monkeypatch.setattr("subprocess.run", lambda *_a, **_k: SimpleNamespace(returncode=1, stdout="", stderr=said))
    with pytest.raises(outcome, match="Permission denied" if outcome is capture.CaptureError else "the engine wrote no run_x.events.json"):
        take_events.fetch("run_x", tmp_path, "take")
