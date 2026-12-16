"""A golden take begins when the engine holds every value set for it."""
import json
import time

import numpy as np
import pytest

from audio_ears.core import baselines
from audio_ears.core.capture import CaptureError
from audio_ears.core.transport import NotHeld, TransportAdapter
from audio_ears.suites import golden_runner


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
    tone = 0.2 * np.sin(2 * np.pi * 220 * np.arange(48000) / 48000)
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
    monkeypatch.setattr(baselines, "_engine", {"commit": "0123abc", "build": "ReleaseFast"})
    result, = golden_runner.run_golden_patches(adapter_of(engine), {})
    stored = list(tmp_path.rglob("gp_probe_dry.json"))
    if what == "nothing":
        assert len(stored) == 1 and result["not_checked"]
    else:
        assert stored == [] and not result["passed"] and not result.get("not_checked")
        assert "ERROR" in result["detail"] and ("not 0.4" in result["detail"] or "marked it failed" in result["detail"])
