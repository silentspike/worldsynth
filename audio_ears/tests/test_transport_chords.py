"""A chord through the UI is struck as one message, as on the engine path."""
from audio_ears.core.transport import TransportAdapter


class _Client:
    def __init__(self):
        self._seq = 0
        self._event_log = []
        self.sent = []

    def _drain_buffer(self):
        pass

    def _ws_send(self, cmd):
        self.sent.append(cmd)


def _ui_adapter():
    raw = []
    client = _Client()
    adapter = TransportAdapter(ws_send=raw.append, client=client, fixture={})
    adapter.internal_mode = False
    return adapter, client, raw


def test_a_chord_through_the_ui_is_one_harness_command_and_nothing_raw():
    adapter, client, raw = _ui_adapter()
    adapter.note_on_many([48, 55, 60], velocity=90, settle_s=0)
    adapter.note_off_many([48, 55, 60], settle_s=0)
    assert [c["action"] for c in client.sent] == ["chord", "chord_off"]
    assert client.sent[0]["notes"] == [48, 55, 60] and client.sent[0]["velocity"] == 90
    assert client.sent[1]["notes"] == [48, 55, 60]
    # The UI sends the chord to the engine itself: struck twice, a note began again.
    assert raw == []


def test_a_single_note_through_the_ui_stays_a_key():
    adapter, client, raw = _ui_adapter()
    adapter.note_on_many([60], settle_s=0)
    assert [c["action"] for c in client.sent] == ["note_on"]
    assert raw == []


def test_a_chord_and_a_plan_sound_as_a_key_does():
    # A control moved while they do is not tried alone: it would be heard (see _live).
    adapter, _client, _raw = _ui_adapter()
    adapter.note_on_many([48, 55], settle_s=0)
    assert adapter._live()
    adapter.note_off_many([48, 55], settle_s=0)
    assert not adapter._live()
    adapter.play_plan([("on", 0.0, 90, [48]), ("off", 30.0, 0, [48])])
    assert adapter._live()
    adapter._forget()
    assert not adapter._live()


def test_a_take_through_the_ui_goes_as_one_plan_the_ui_hands_on():
    adapter, client, raw = _ui_adapter()
    assert adapter.play_plan([("on", 0.0, 90, [48, 60]), ("off", 0.5, 0, [48, 60])]) is True
    assert [c["action"] for c in client.sent] == ["notes_plan"]
    assert client.sent[0]["events"] == [
        {"ms": 0.0, "on": True, "notes": [48, 60], "val": 90},
        {"ms": 500.0, "on": False, "notes": [48, 60], "val": 0},
    ]
    assert raw == []  # the UI sends it to the engine: once, not as well raw
