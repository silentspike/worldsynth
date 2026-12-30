"""A golden take begins when the engine holds every value set for it."""
import json
import threading
import time

import numpy as np
import pytest

from audio_ears.core import baselines
from audio_ears.core.capture import CaptureError
from audio_ears.core.transport import NotHeld, TransportAdapter
from audio_ears.suites import golden_runner
from audio_ears.tests.test_ui_path_controls import FIXTURE, RESO, SPAN, SUB, controls, raw_sets, rig


class Engine:
    """Holds what it is sent, but for the first `lose` sends of each parameter."""

    def __init__(self, lose=(), never=()):
        self.values = {number: 0.0 for number in range(100)}
        self.lose, self.never, self.sent = set(lose), set(never), []

    def __call__(self, text):
        message = json.loads(text)
        if message["cmd"] != "set_param":
            return
        self.sent.append(message["id"])
        if message["id"] in self.lose:
            self.lose.discard(message["id"])
        elif message["id"] not in self.never:
            self.values[message["id"]] = message["val"]


def adapter_of(engine):
    return TransportAdapter(engine, read_layer=lambda _layer: dict(engine.values))


@pytest.fixture(autouse=True)
def no_waiting(monkeypatch):
    monkeypatch.setattr(time, "sleep", lambda _s: None)


def test_a_value_that_was_lost_is_sent_again_and_named():
    engine = Engine(lose=[31])
    adapter = adapter_of(engine)
    adapter.set_param(31, 800.0)
    adapter.set_param(32, 0.4)
    said = adapter.ready()
    assert engine.values[31] == 800.0 and engine.sent == [31, 32, 31]
    assert len(said) == 1 and "at 0, not 800; sent again" in said[0]
    assert adapter.ready() == []


def test_a_value_the_engine_does_not_take_ends_the_take():
    engine = Engine(lose=[31], never=[32])
    adapter = adapter_of(engine)
    adapter.set_param(31, 800.0)
    adapter.set_param(32, 0.4)
    with pytest.raises(NotHeld, match=r"is at 0, not 0\.4$") as raised:
        adapter.ready()
    assert "800" not in str(raised.value) and engine.values[31] == 800.0


def test_what_was_set_before_a_reset_is_not_asked_for():
    engine = Engine(lose=[31])
    adapter = adapter_of(engine)
    adapter.set_param(31, 800.0)
    adapter.reset()
    assert adapter.ready() == [] and engine.sent == [31]


def test_the_values_are_there_before_the_clock_of_the_take_starts(monkeypatch):
    log = []

    class Adapter:
        ws_send = staticmethod(lambda text: None)
        ready = staticmethod(lambda: log.append("ready") or ["cutoff was at 0, not 800; sent again"])
        note_on_many = staticmethod(lambda notes, velocity=100: log.append("note"))
        note_off_many = note_off = staticmethod(lambda notes: None)

    monkeypatch.setattr("audio_ears.core.capture.record_raw", lambda *_: log.append("record") or {})
    monkeypatch.setattr(golden_runner, "BEAT_S", 0.01)
    pattern = {"bars": 1, "notes": [{"bar": 1, "beat": 1, "note": 60, "velocity": 100, "length_beats": 1}]}
    golden_runner._play_midi_pattern(Adapter(), pattern, "probe", warmup_ms=0)
    assert log[0] == "ready" and set(log[1:]) == {"record", "note"}


@pytest.mark.parametrize("what", ["a value the engine does not take", "a recording that failed", "nothing"])
def test_a_take_that_went_wrong_is_no_baseline_and_not_the_one_before(what, monkeypatch, tmp_path):
    """Two runs had to agree, and the second one judged the file the first had left when its own recording failed."""
    tone = 0.2 * np.sin(2 * np.pi * 220 * np.arange(2 * 48000) / 48000)
    np.column_stack([tone, tone]).astype(np.float32).tofile(tmp_path / "gp_probe_dry.f32raw")  # of the run before
    engine = Engine(never=[32] if what.startswith("a value") else [])

    def record(*_):
        if what.startswith("a recording"):
            raise CaptureError("the engine marked it failed")

    pack = {"patches": [{"id": "probe", "midi_pattern_id": "one"}], "render_variants": {"dry": {}},
            "midi_patterns": {"one": {"bars": 1, "notes": [{"bar": 1, "beat": 1, "note": 60, "length_beats": 1}]}}}
    monkeypatch.chdir(tmp_path)
    for name, stand_in in {"WAV_DIR": tmp_path, "BEAT_S": 0.01, "load_pack": lambda: pack, "hard_reset": lambda _a: None,
                           "apply_patch": lambda a, _p: a.set_param(32, 0.4), "apply_variant": lambda *_: None}.items():
        monkeypatch.setattr(golden_runner, name, stand_in)
    monkeypatch.setattr("audio_ears.core.capture.record_raw", record)
    monkeypatch.setattr(golden_runner.take_events, "fetch", lambda *_: {
        "sample_rate": 48000, "dropped": 0, "events": [{"kind": "note_on", "note": 60, "frame": 0}]})
    monkeypatch.setattr(baselines, "_engine", {"commit": "0123abc", "build": "ReleaseFast"})
    result, = golden_runner.run_golden_patches(adapter_of(engine), {})
    stored = list(tmp_path.rglob("gp_probe_dry.json"))
    if what == "nothing":
        assert len(stored) == 1 and result["not_checked"]
    else:
        assert stored == [] and not result["passed"] and not result.get("not_checked")
        assert "ERROR" in result["detail"] and ("not 0.4" in result["detail"] or "marked it failed" in result["detail"])


PATTERN = {"bars": 1, "notes": [{"bar": 1, "beat": 1, "note": 60, "velocity": 100, "length_beats": 1}]}


class Player:
    """Takes the notes of a pattern; `fails` is raised by the first."""
    ws_send = staticmethod(lambda _text: None)
    ready = staticmethod(lambda: [])
    note_off_many = staticmethod(lambda _notes: None)

    def __init__(self, fails=None):
        self.fails, self.played, self.released = fails, [], []

    def note_on_many(self, notes, _velocity=100):
        if self.fails:
            raise self.fails
        self.played += notes

    def note_off(self, note):
        self.released.append(note)


@pytest.fixture
def slow_recording(monkeypatch):
    """A recording that goes on until it is told to end; it is at the end of the test."""
    ends = threading.Event()
    monkeypatch.setattr(golden_runner, "BEAT_S", 0.01)
    monkeypatch.setattr(golden_runner, "_recording", None)
    monkeypatch.setattr("audio_ears.core.capture.record_raw", lambda *_: ends.wait(10))
    yield ends
    ends.set()


def test_no_take_plays_while_the_recording_before_it_goes_on(slow_recording, monkeypatch):
    """It would wait behind that one and begin somewhere in its own notes."""
    monkeypatch.setattr(golden_runner, "RECORDING_ENDS_S", 0.0)
    first, second = Player(), Player()
    with pytest.raises(RuntimeError, match="recording one did not end"):
        golden_runner._play_midi_pattern(first, PATTERN, "one", warmup_ms=0)
    with pytest.raises(RuntimeError, match="the recording before this one has not ended"):
        golden_runner._play_midi_pattern(second, PATTERN, "two", warmup_ms=0)
    assert first.played == [60] and second.played == []
    slow_recording.set()
    golden_runner._recording.join(10)
    golden_runner._play_midi_pattern(second, PATTERN, "two", warmup_ms=0)
    assert second.played == [60]


def test_a_take_whose_playing_failed_ends_its_recording_and_lets_its_notes_go(slow_recording):
    player = Player(fails=OSError("the connection is gone"))
    threading.Timer(0.2, slow_recording.set).start()
    with pytest.raises(OSError, match="the connection is gone"):
        golden_runner._play_midi_pattern(player, PATTERN, "one", warmup_ms=0)
    assert not golden_runner._recording.is_alive() and player.released == [60]


def test_a_recording_is_given_the_time_its_marker_and_its_copy_may_take():
    from audio_ears.core import capture
    # The check that begins just before the deadline, then three attempts of 30 s with 1, 2 and 3 s after them.
    assert golden_runner.RECORDING_ENDS_S >= capture.CAPTURE_READY_DEADLINE_S + capture.READY_CHECK_TIMEOUT_S + 3 * 30 + 6


def test_in_the_window_a_value_without_a_control_is_read_back_too(monkeypatch):
    adapter, desk = rig()
    send, lost = desk.send, []

    def once_lost(text):
        if json.loads(text)["cmd"] == "set_param" and not lost:
            lost.append(text)
        else:
            send(text)
    adapter._send = once_lost
    adapter.set_param("sub_level", 0.5)
    adapter.set_param("filter_resonance", 0.333)
    (said,) = adapter.ready()
    assert "sub_level" in said and "sent again" in said
    assert desk.engine[SUB] == 0.5 and adapter.ready() == []
    # What has a control is never put right past it: that would hide that the control does not work.
    desk.engine[RESO] = 0.9
    assert adapter.ready() == [] and raw_sets(desk) == [(SUB, 0.5)]


def test_a_value_sent_past_the_window_is_forgotten_once_its_control_is_asked(monkeypatch):
    # Three buttons and none for 5, so 5 goes past them. Then 2 is asked for, and its button brings 0: its failure, and no loss of the 5.
    monkeypatch.setitem(FIXTURE, "ui_selects", {number: entry for number, entry in FIXTURE["ui_selects"].items() if number != SPAN})
    monkeypatch.setitem(FIXTURE, "ui_window", {SPAN: {"testid": "btn-tier-0", "kind": "choice", "choices": {str(n): f"btn-tier-{n}" for n in range(3)}}})
    page = controls()
    del page["select-tier"]
    page |= {f"btn-tier-{n}": {"param": 99, "kind": "choice", "sets": float(n), "brings": {SPAN: 0.0}} for n in range(3)}
    adapter, desk = rig(page)
    adapter.set_param(SPAN, 5)
    adapter.set_param(SPAN, 2)
    assert adapter.ready() == []
    assert raw_sets(desk) == [(SPAN, 5)] and desk.engine[SPAN] == 0.0
    assert any("btn-tier-2" in error and "moved parameter 99" in error for error in adapter.ledger.errors)
