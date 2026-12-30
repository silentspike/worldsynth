"""Where a take's notes landed, against the check's plan (2026-12-02).

The events file is the engine's (src/io/capture_writer.zig), used as it is and once with its note_on 50 ms late.
"""
import json
import re
import threading
import time
from types import SimpleNamespace

import pytest

from audio_ears.core import capture, checks, midi_wire, take_events
from audio_ears.core.take_events import MOVED_S, TOLERANCE_S, Planned, TakeTimingError, check_take
from audio_ears.core.transport import TransportAdapter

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


def _steal(first_s: float, second_s: float = 0.03) -> dict:
    """Three notes of one message, 30 ms apart, as the engine played them."""
    return {"sample_rate": SR, "dropped": 0, "events": [
        {"kind": "note_on", "note": note, "velocity": 100, "frame": int(round((first_s + at) * SR))}
        for note, at in ((60, 0.0), (64, second_s), (67, 0.06))]}


STEAL = [Planned("note_on", 60, 0.15), Planned("note_on", 64, 0.18), Planned("note_on", 67, 0.21)]


def test_a_take_read_from_its_onset_may_begin_late_as_a_whole():
    # What the window's way took on 2026-12-25: 23 to 57 ms, the same for every note of a take.
    line = check_take("t", "take", STEAL, _steal(0.15 + 0.0571), moved_s=MOVED_S)
    assert "3 note event(s) within 0.0 ms" in line and "the take +57.1 ms as a whole" in line
    # Read from the planned places it is still no measurement.
    with pytest.raises(TakeTimingError, match=r"\+57.1 ms"):
        check_take("t", "take", STEAL, _steal(0.15 + 0.0571))


def test_the_notes_of_a_take_that_begins_late_keep_their_distances():
    # 5 ms off its place among the others: within the 20 ms of a note by itself, not within those of one message.
    with pytest.raises(TakeTimingError, match=r"note_on 64 planned at 0.180 s, expected at 0.210 s as late as its take, came at 0.215 s \(\+5.0 ms\)"):
        check_take("t", "take", STEAL, _steal(0.18, second_s=0.035), moved_s=MOVED_S)


@pytest.mark.parametrize("moved", [0.143, 0.226, -0.030])
def test_a_take_that_begins_later_than_that_or_too_early_is_no_measurement(moved):
    with pytest.raises(TakeTimingError, match=re.escape(f"the take begins {1000 * moved:+.1f} ms from its plan, 100 ms are allowed")):
        check_take("t", "take", STEAL, _steal(0.15 + moved), moved_s=MOVED_S)


def test_the_report_of_a_take_says_how_late_it_began(tmp_path):
    (tmp_path / "ui_steal.events.json").write_text(json.dumps(_steal(0.15 + 0.0571)))
    assert take_events.began(tmp_path, "ui_steal", STEAL[0]) == "; its notes began +57.1 ms from their plan, all together"
    assert take_events.began(tmp_path, "no_such_take", STEAL[0]) == ""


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


def test_rig_record_checks_the_notes_it_played_against_the_engine(monkeypatch, capsys):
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
    assert "stood still" not in capsys.readouterr().out

    # The output stood still behind the note: the take counts, and the log says so.
    stood = {"count": 1, "total_ms": 8.1, "longest_ms": 8.1, "longest_frame": 14400}
    monkeypatch.setattr(take_events, "fetch", lambda run_id, local_dir, name: {**on_time, "stood": stood})
    rig.record("onset_take", 0.5, play)
    assert "onset_take: the output stood still once, 8.1 ms in all, the longest 8.1 ms at 0.30 s" in capsys.readouterr().out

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
    monkeypatch.setattr(take_events, "check_take", lambda test, name, planned, events, **_: seen.append(planned) or "")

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
    monkeypatch.setattr(rig, "record", lambda name, seconds, during, from_onset: during(time.time()))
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


def test_midi_notes_are_planned_and_a_message_that_goes_out_late_makes_the_take_invalid(monkeypatch):
    # By a clock of its own: by the machine's, a test held up by another for 20 ms failed.
    sent, slow, now = [], [0.0], [100.0]

    def passes(seconds):
        now[0] += seconds

    class Wire:
        def send(self, *messages):
            passes(slow[0])
            sent.extend(messages)

    monkeypatch.setattr(checks, "time", SimpleNamespace(time=lambda: now[0], sleep=passes))

    monkeypatch.setattr(midi_wire, "shared", lambda: Wire())
    monkeypatch.setattr(capture, "record_raw", lambda send, name, seconds: f"/nowhere/{name}")
    monkeypatch.setattr(capture, "get_run_id", lambda name: "run_x")
    monkeypatch.setattr(take_events, "fetch", lambda run_id, local_dir, name: None)
    planned = []
    monkeypatch.setattr(take_events, "check_take", lambda test, take, plan, events, **_: planned.extend(plan) or "")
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
    with pytest.raises(TakeTimingError, match=r"O24, take take: MIDI planned at 0.050 s went out 50.0 ms late"):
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


class Window(FakeAdapter):
    """Leads a control itself: `late` says how late each value goes, None that it leads none."""

    def __init__(self, late):
        super().__init__()
        self.late, self.rides = late, []

    def ride(self, name, points, groups=()):
        self.rides.append((name, points, groups))
        return None if self.late is None else [self.late.get(i, 0.0) for i in range(len(points))][:self.late.get("only")]


def _rides(monkeypatch, window, note_late_s=0.03):
    from audio_ears.suites import oscillators
    from audio_ears.suites.osc_test_registry import RECORDINGS
    monkeypatch.setattr(capture, "record_raw", lambda send, name, seconds: f"/nowhere/{name}")
    monkeypatch.setattr(capture, "get_run_id", lambda name: "run_x")
    monkeypatch.setattr(take_events, "fetch", lambda *_: {"sample_rate": 48000, "events": [
        {"kind": "note_on", "note": 45, "frame": round((0.15 + note_late_s) * 48000)}]})
    spec = RECORDINGS["osc_wt_morph_slow"]
    assert oscillators.led_from_a_note(spec) and not oscillators.led_from_a_note(RECORDINGS["osc_chord_steal_fast"])
    rig = checks.Rig(window)
    monkeypatch.setattr(rig, "settle", lambda seconds=0.05: None)
    *notes, (at, _, name, *way) = spec.steps
    led = []

    def play(started):
        rig.at(started, notes[0][0])
        led.append(rig.ride(oscillators.keys_of(notes), name, at - notes[0][0], *way))

    rig.record("take", 0.2, play)
    return led[0]


def test_the_window_leads_the_position_from_the_note(monkeypatch):
    window = Window({})
    assert _rides(monkeypatch, window) is True and window.sent == []
    ((name, points, groups),) = window.rides
    assert name == "wt_frame_pos" and groups == [("on", 0.0, 100, [45])]
    assert len(points) == 81 and points[0] == (pytest.approx(0.4), 0.0) and points[-1] == (pytest.approx(2.4), 1.0)
    assert all(b[0] - a[0] == pytest.approx(checks.LEAD_STEP_S) for a, b in zip(points, points[1:]))


@pytest.mark.parametrize("window, held, sent", [("leads", [45], []), ("does not answer", [45], []), ("leads none", [45], [("on", 45)])])
def test_a_note_that_went_out_with_a_ride_is_known_whatever_becomes_of_it(window, held, sent):
    from audio_ears.suites import oscillators
    from audio_ears.suites.osc_test_registry import RECORDINGS
    adapter = Window(None if window == "leads none" else {})
    if window == "does not answer":
        def ride(*_args):
            raise TimeoutError("No response for 'ride'")
        adapter.ride = ride
    rig, sounding = checks.Rig(adapter), []
    rig.at, rig.lead = lambda *_: None, lambda *_: None
    try:
        oscillators.play_steps(rig, RECORDINGS["osc_wt_morph_slow"], 0.0, sounding)
    except TimeoutError:
        assert window == "does not answer"
    assert sounding == held and adapter.sent == sent


def test_a_page_that_stood_still_on_the_way_makes_the_take_invalid(monkeypatch):
    with pytest.raises(TakeTimingError, match=r"value 39 of 81 of wt_frame_pos went out 60.0 ms late in the window"):
        _rides(monkeypatch, Window({38: 0.060, 39: 0.035, 40: 0.010}))
    assert _rides(monkeypatch, Window({38: TOLERANCE_S}))


@pytest.mark.parametrize("off_s, said", [(0.025, "value 6 of 81 of wt_frame_pos went out 25.0 ms late"),
                                         (-0.025, "value 6 of 81 of wt_frame_pos went out 25.0 ms early")])
def test_one_value_a_little_over_the_tolerance_makes_the_take_invalid(monkeypatch, off_s, said):
    with pytest.raises(TakeTimingError, match=said):
        _rides(monkeypatch, Window({5: off_s}))


def test_the_log_says_how_late_the_take_and_its_worst_value_came(monkeypatch, capsys):
    assert _rides(monkeypatch, Window({7: 0.004, 9: -0.002}), note_late_s=0.03)
    said = capsys.readouterr().out
    assert "value 8 of 81 of wt_frame_pos went out 4.0 ms late" in said and "the take +30.0 ms as a whole" in said


def test_a_ride_that_ended_early_makes_the_take_invalid(monkeypatch):
    with pytest.raises(TakeTimingError, match="through 40 of 81 values"):
        _rides(monkeypatch, Window({"only": 40}))


def test_a_ride_may_begin_late_as_a_whole_but_no_later_than_a_plan_of_notes(monkeypatch):
    with pytest.raises(TakeTimingError, match=r"the take begins \+120.0 ms from its plan"):
        _rides(monkeypatch, Window({}), note_late_s=0.12)


def test_without_a_window_that_leads_nothing_was_played(monkeypatch):
    window = Window(None)
    assert _rides(monkeypatch, window) is False and window.sent == []


def test_a_control_that_cannot_follow_makes_the_take_invalid():
    rig = checks.Rig(Engine(takes_s=0.015).adapter)
    rig.lead(time.time(), 0.0, "wt_frame_pos", 0.0, 1.0, 0.25)
    assert len(rig._late) == 1 and "of 11 of wt_frame_pos went out" in rig._late[0], rig._late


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


def _plays_steps(monkeypatch, steps, play_plan):
    from audio_ears.suites import oscillators
    monkeypatch.setattr(capture, "record_raw", lambda send, name, seconds: f"/nowhere/{name}")
    monkeypatch.setattr(capture, "get_run_id", lambda name: "run_x")
    adapter, planned = FakeAdapter(), []
    if play_plan is not None:
        adapter.play_plan = play_plan
    rig = checks.Rig(adapter)
    monkeypatch.setattr(rig, "settle", lambda seconds=0.05: None)
    monkeypatch.setattr(take_events, "fetch", lambda *_: None)
    monkeypatch.setattr(take_events, "check_take", lambda test, name, plan, events, **_: planned.extend(plan) or "")

    def play(started):
        rig.at(started, steps[0][0])
        rig.play_keys(oscillators.keys_of(steps))

    rig.record("steps", 0.2, play)
    return adapter, planned


def test_notes_of_a_take_go_as_one_message_with_the_distances_of_its_steps(monkeypatch):
    steps = [(0.05, "on", 60), (0.08, "on", 64, 70), (0.11, "off", 60)]
    expected = [Planned("note_on", 60, pytest.approx(0.05)), Planned("note_on", 64, pytest.approx(0.08)), Planned("note_off", 60, pytest.approx(0.11))]
    plans = []
    adapter, planned = _plays_steps(monkeypatch, steps, plans.append)
    assert adapter.sent == [] and planned == expected
    assert plans == [[("on", 0.0, 100, [60]), ("on", pytest.approx(0.03), 70, [64]), ("off", pytest.approx(0.06), 0, [60])]]
    # An engine that takes no plan is played note by note, and held to the same places.
    adapter, planned = _plays_steps(monkeypatch, steps, None)
    assert adapter.sent == [("on", 60), ("on", 64), ("off", 60)] and planned == expected


class _Run:
    def __init__(self, monkeypatch, folder, late: int):
        """A take whose notes come late the first `late` times; every one leaves files."""
        from audio_ears.core.ui_ledger import UiLedger
        from audio_ears.suites import oscillators
        monkeypatch.setattr(oscillators, "WAV_DIR", folder)
        monkeypatch.setattr(oscillators, "_plog", lambda line: None)
        monkeypatch.setattr(oscillators.time, "sleep", lambda seconds: None)
        self.ledger, self.takes, self.late, self.folder = UiLedger(), 0, late, folder
        self.ledger.suite = "oscillators"
        self.went_on = oscillators._take_on_time(self, "osc_chord_steal_fast", "ui_osc_chord_steal_fast", self.take)

    def silence(self):
        pass

    def take(self):
        self.takes += 1
        for ending in ("f32raw", "run_id", "sr"):
            (self.folder / f"ui_osc_chord_steal_fast.{ending}").write_text(str(self.takes))
        if self.takes <= self.late:
            raise TakeTimingError(f"came {20 + self.takes} ms late")


def test_a_take_with_a_late_note_is_made_again_and_nothing_else(monkeypatch, tmp_path):
    run = _Run(monkeypatch, tmp_path, late=0)
    assert run.went_on and run.takes == 1 and run.ledger.repeats == []
    run = _Run(monkeypatch, tmp_path, late=2)
    assert run.went_on and run.takes == 3 and run.ledger.unmeasured == {}
    assert (tmp_path / "ui_osc_chord_steal_fast.f32raw").read_text() == "3"
    assert len(run.ledger.repeats) == 2 and "came 21 ms late" in run.ledger.repeats[0]
    # Good in the end, the log still says how often and why.
    told = [line for line in run.ledger.lines() if line.startswith("ran again 2 times")]
    assert len(told) == 1 and "came 21 ms late" in told[0] and "came 22 ms late" in told[0]


def test_a_take_that_is_late_every_time_gives_its_tests_no_verdict(monkeypatch, tmp_path):
    from audio_ears.__main__ import NOT_MEASURED, _open_code
    direct = tmp_path / "osc_chord_steal_fast.f32raw"
    direct.write_text("the direct take")
    run = _Run(monkeypatch, tmp_path, late=99)
    assert not run.went_on and run.takes == 4
    assert list(tmp_path.iterdir()) == [direct]  # nothing left to be judged, the other path's take is
    late = [{"name": name, "suite": "oscillators", "objective_score": 10.0, "passed": True} for name in ("osc_chord_steal_fast", "O22-ChordPoly")]
    beside = {"name": "O1-Pitch", "suite": "oscillators", "objective_score": 10.0, "passed": True}
    assert all("late in each of 4 takes" in run.ledger.why_unmeasured(result) for result in late)
    assert run.ledger.why_unmeasured(beside) is None
    # Not green with a 10 on every other path, and not red for it either; what did fail beside it is.
    assert _open_code([*late, beside], run.ledger) == NOT_MEASURED != 0
    assert _open_code([*late, beside | {"passed": False}], run.ledger) == 1


def test_any_other_error_of_a_take_still_ends_the_run(monkeypatch, tmp_path):
    monkeypatch.setattr(_Run, "take", lambda self: (_ for _ in ()).throw(RuntimeError("the engine is gone")))
    with pytest.raises(RuntimeError, match="the engine is gone"):
        _Run(monkeypatch, tmp_path, late=0)


def test_where_the_output_stood_still_is_named_with_length_and_place():
    stood = {"count": 20, "total_ms": 186.5, "longest_ms": 38.2, "longest_frame": 272640}
    line = take_events.stood_still({**EXAMPLE, "stood": stood})
    assert "20 times, 186.5 ms in all, the longest 38.2 ms at 5.68 s" in line
    assert "stood still once" in take_events.stood_still({**EXAMPLE, "stood": {**stood, "count": 1}})


@pytest.mark.parametrize("events", [
    None, EXAMPLE, {**EXAMPLE, "stood": {"count": 0, "total_ms": 0.0, "longest_ms": 0.0, "longest_frame": 0}}])
def test_a_take_without_a_standstill_says_nothing_of_one(events):
    assert take_events.stood_still(events) == ""
