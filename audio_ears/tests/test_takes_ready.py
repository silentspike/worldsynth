"""A golden take begins when the engine holds every value set for it."""
import json
import time

import pytest

from audio_ears.core.transport import TransportAdapter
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
    assert len(said) == 1 and "at 0, not 800; sent again" in said[0] and "it is at" not in said[0]
    assert adapter.ready() == []


def test_a_value_the_engine_does_not_take_is_named_with_what_it_holds():
    engine = Engine(never=[32])
    adapter = adapter_of(engine)
    adapter.set_param(32, 0.4)
    assert "it is at 0" in adapter.ready()[0]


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
