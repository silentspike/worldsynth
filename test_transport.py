import json
import unittest
from unittest.mock import patch

from audio_ears.core.fixtures import load_fixture
from audio_ears.core.transport import TransportAdapter
from audio_ears.suites.advanced_engines import _apply_setup, _reset_patch


class FakeClient:
    def __init__(self):
        self._seq = 0
        self._event_log = []
        self.commands = []
        self.batches = []
        self.timeline = []
        self.reject_testids = set()
        self.fail_batches = 0  # number of batches that get no acknowledgement
        self.fail_clicks = 0

    def _drain_buffer(self):
        pass

    def _ws_send(self, cmd):
        self.commands.append(cmd)
        # What the UI is told to play, it sends to the engine itself.
        if cmd.get("action") in ("note_on", "note_off"):
            self.timeline.append(("ui", cmd["action"], cmd.get("note")))
        # A chord it strikes and lets go as one message.
        if cmd.get("action") in ("chord", "chord_off"):
            self.timeline.append(("ui", cmd["action"], tuple(cmd.get("notes", ()))))

    def click(self, text=None, selector=None, *, testid=None):
        if self.fail_clicks > 0:
            self.fail_clicks -= 1
            raise TimeoutError("No response for 'click'")
        self.commands.append({"action": "click", "testid": testid})
        self.timeline.append(("ui", "click", testid))
        return {"ok": True}

    def run_batch(self, commands, timeout=20.0):
        if self.fail_batches > 0:
            self.fail_batches -= 1
            raise TimeoutError("UI did not acknowledge")
        self.batches.append([dict(command) for command in commands])
        errors = []
        for command in commands:
            self.commands.append(dict(command))
            self.timeline.append(("ui", command["action"], command.get("testid")))
            if command.get("testid") in self.reject_testids:
                errors.append({**command, "error": "Knob not found"})
        return {"ok": True, "count": len(commands), "errors": errors}


class TransportAdapterChordTests(unittest.TestCase):
    def test_note_on_many_bursts_notes_without_intermediate_actions(self):
        sent = []
        adapter = TransportAdapter(sent.append, client=None, fixture={})

        adapter.note_on_many([48, 55, 60], velocity=90, settle_s=0.0)

        # One message for the chord: the engine stamps its notes once and they
        # begin on one sample (ws_server notes_on, #513); nothing between them.
        payloads = [json.loads(msg) for msg in sent]
        self.assertEqual(payloads, [{"cmd": "notes_on", "notes": [48, 55, 60], "val": 90}])

    def test_note_off_many_bursts_releases(self):
        sent = []
        adapter = TransportAdapter(sent.append, client=None, fixture={})

        adapter.note_off_many([48, 55, 60], settle_s=0.0)

        payloads = [json.loads(msg) for msg in sent]
        self.assertEqual(payloads, [{"cmd": "notes_off", "notes": [48, 55, 60]}])



class UiSyncBarrierTests(unittest.TestCase):
    """UI mode must wait for the UI before a note starts (no fire-and-forget setup)."""

    def _adapter(self):
        fixture = load_fixture("worldsynth")
        client = FakeClient()

        def raw_send(message):
            payload = json.loads(message)
            client.timeline.append(("raw", payload["cmd"], payload.get("id")))

        adapter = TransportAdapter(raw_send, client=client, fixture=fixture)
        adapter.build_param_map()
        adapter.internal_mode = False
        return adapter, client, fixture

    def test_note_on_waits_for_ui_and_reasserts_raw_values(self):
        adapter, client, fixture = self._adapter()
        with patch("audio_ears.core.transport.time.sleep", lambda _: None):
            adapter.set_param("osc1_engine", fixture["engine_granular"])
            adapter.set_param("gran_density", 65.0)
            self.assertEqual(client.batches, [], "UI commands must be queued, not fired")
            adapter.note_on(60, 100)

        engine_id, density_id = fixture["osc1_engine"], fixture["gran_density"]
        kinds = [entry[:2] for entry in client.timeline]
        last_ui = max(i for i, kind in enumerate(kinds) if kind[0] == "ui" and kind[1] != "note_on")
        note_index = client.timeline.index(("ui", "note_on", 60))
        reasserted = [e for e in client.timeline[last_ui + 1:note_index] if e[:2] == ("raw", "set_param")]
        self.assertEqual([e[2] for e in reasserted], [engine_id, density_id])
        self.assertLess(last_ui, note_index)

    def test_a_note_on_the_ui_path_is_struck_once(self):
        # The UI sends the note to the engine itself: sent straight as well,
        # every key was struck twice a few milliseconds apart.
        adapter, client, _fixture = self._adapter()
        with patch("audio_ears.core.transport.time.sleep", lambda _: None):
            adapter.note_on(60, 100)
            adapter.note_off(60)
            adapter.note_on_many([48, 55], velocity=90, settle_s=0.0)
            adapter.note_off_many([48, 55], settle_s=0.0)
        # A chord goes as one message, so that its notes begin in one block.
        notes = [entry for entry in client.timeline if entry[1] in ("note_on", "note_off", "chord", "chord_off")]
        self.assertEqual(notes, [
            ("ui", "note_on", 60), ("ui", "note_off", 60),
            ("ui", "chord", (48, 55)), ("ui", "chord_off", (48, 55)),
        ])
        struck = [command for command in client.commands if command.get("action") in ("note_on", "chord")]
        self.assertEqual([(c.get("note") or tuple(c["notes"]), c["velocity"]) for c in struck], [(60, 100), ((48, 55), 90)])

    def test_selects_are_applied_before_knobs(self):
        adapter, client, fixture = self._adapter()
        with patch("audio_ears.core.transport.time.sleep", lambda _: None):
            adapter.set_param("gran_density", 65.0)
            adapter.set_param("osc1_engine", fixture["engine_granular"])
            adapter.flush_ui()

        self.assertEqual([[c["action"] for c in batch] for batch in client.batches], [["select"], ["set_knob"]])

    def test_last_value_per_control_wins(self):
        adapter, client, _fixture = self._adapter()
        with patch("audio_ears.core.transport.time.sleep", lambda _: None):
            adapter.set_param("gran_density", 10.0)
            adapter.set_param("gran_density", 65.0)
            adapter.flush_ui()

        self.assertEqual(client.batches, [[{"action": "set_knob", "testid": "knob-gran-density", "value": 65.0}]])

    def test_rejected_ui_commands_are_reported(self):
        adapter, client, _fixture = self._adapter()
        client.reject_testids = {"knob-gran-density"}
        with patch("audio_ears.core.transport.time.sleep", lambda _: None), \
             patch("builtins.print"):
            adapter.set_param("gran_density", 65.0)
            adapter.flush_ui()

        self.assertEqual(adapter.ui_command_errors, ["set_knob knob-gran-density: Knob not found"])

    def test_missing_acknowledgement_aborts_instead_of_recording(self):
        adapter, client, _fixture = self._adapter()
        client.fail_batches = 99
        with patch("audio_ears.core.transport.time.sleep", lambda _: None), \
             patch("builtins.print"):
            adapter.set_param("gran_density", 65.0)
            with self.assertRaises(TimeoutError):
                adapter.note_on(60, 100)
        self.assertNotIn(("raw", "note_on", 60), client.timeline)
        self.assertNotIn(("ui", "note_on", 60), client.timeline)

    def test_unacknowledged_batch_and_click_are_resent(self):
        adapter, client, _fixture = self._adapter()
        client.fail_batches = 2
        client.fail_clicks = 1
        with patch("audio_ears.core.transport.time.sleep", lambda _: None), \
             patch("builtins.print"):
            adapter.set_param("gran_density", 65.0)
            adapter.flush_ui()
            adapter.reset()

        self.assertEqual(client.batches, [[{"action": "set_knob", "testid": "knob-gran-density", "value": 65.0}]])
        self.assertIn(("ui", "click", "btn-header-init"), client.timeline)
        self.assertEqual(adapter.ui_sync_retries, 3)

    def test_master_volume_and_pan_map_to_existing_sliders(self):
        for fixture in (load_fixture("worldsynth"),):
            self.assertEqual(fixture["ui_knobs"][fixture["master_volume"]], "slider-volume")
            self.assertEqual(fixture["ui_knobs"][fixture["master_pan"]], "slider-pan")

    def test_reset_waits_for_init_click_before_raw_reset(self):
        adapter, client, _fixture = self._adapter()
        with patch("audio_ears.core.transport.time.sleep", lambda _: None):
            adapter.reset()

        self.assertEqual(client.timeline, [("ui", "click", "btn-header-init"), ("raw", "reset", None)])

    def test_internal_mode_never_touches_the_ui(self):
        adapter, client, _fixture = self._adapter()
        adapter.internal_mode = True
        with patch("audio_ears.core.transport.time.sleep", lambda _: None):
            adapter.set_param("gran_density", 65.0)
            adapter.reset()
            adapter.note_on(60, 100)

        self.assertEqual(client.batches, [])
        self.assertEqual([e[0] for e in client.timeline], ["raw", "raw", "raw"])


class AdvancedEngineUiTransportTests(unittest.TestCase):
    def test_advanced_engine_ui_knobs_exist_in_both_fixture_paths(self):
        expected = {
            202: "knob-gran-density",
            203: "knob-gran-size",
            204: "knob-gran-scatter",
            205: "knob-gran-pitch-rand",
            206: "knob-spectral-freeze",
            207: "knob-spectral-blur",
            208: "knob-spectral-shift",
        }
        for fixture in (load_fixture("worldsynth"),):
            self.assertEqual(
                {pid: fixture["ui_knobs"].get(pid) for pid in expected},
                expected,
            )

    def test_advanced_engine_setup_routes_visible_ui_controls(self):
        fixture = load_fixture("worldsynth")
        sent = []
        client = FakeClient()
        adapter = TransportAdapter(sent.append, client=client, fixture=fixture)
        adapter.build_param_map()
        adapter.internal_mode = False

        with patch("audio_ears.suites.advanced_engines.time.sleep", lambda _: None), \
             patch("audio_ears.core.transport.time.sleep", lambda _: None):
            _apply_setup(
                adapter,
                {
                    "osc1_engine": fixture["engine_granular"],
                    "gran_density": 65.0,
                    "gran_size": 0.14,
                    "gran_scatter": 0.9,
                    "gran_pitch_rand": 0.35,
                    "spec_freeze": 1.0,
                    "spec_blur": 0.9,
                    "spec_shift": 12.0,
                },
            )

        ui_actions = [(cmd["action"], cmd.get("testid"), cmd.get("value")) for cmd in client.commands]
        self.assertIn(("select", "select-osc-1-engine", "Granular"), ui_actions)
        self.assertIn(("set_knob", "knob-gran-density", 65.0), ui_actions)
        self.assertIn(("set_knob", "knob-gran-size", 0.14), ui_actions)
        self.assertIn(("set_knob", "knob-gran-scatter", 0.9), ui_actions)
        self.assertIn(("set_knob", "knob-gran-pitch-rand", 0.35), ui_actions)
        self.assertIn(("set_knob", "knob-spectral-freeze", 1.0), ui_actions)
        self.assertIn(("set_knob", "knob-spectral-blur", 0.9), ui_actions)
        self.assertIn(("set_knob", "knob-spectral-shift", 12.0), ui_actions)

        raw_params = [json.loads(msg) for msg in sent if json.loads(msg).get("cmd") == "set_param"]
        raw_ids = {msg["id"] for msg in raw_params}
        for param_id in range(202, 209):
            self.assertIn(param_id, raw_ids)

    def test_advanced_engine_reset_keeps_ui_transport_mode(self):
        fixture = load_fixture("worldsynth")
        sent = []
        client = FakeClient()
        adapter = TransportAdapter(sent.append, client=client, fixture=fixture)
        adapter.build_param_map()
        adapter.internal_mode = False

        with patch("audio_ears.suites.advanced_engines.time.sleep", lambda _: None), \
             patch("audio_ears.core.transport.time.sleep", lambda _: None):
            _reset_patch(adapter)

        ui_actions = [(cmd["action"], cmd.get("testid")) for cmd in client.commands]
        self.assertIn(("click", "btn-header-init"), ui_actions)
        self.assertIn(("set_knob", "knob-osc-1-level"), ui_actions)
        self.assertIn(("set_knob", "slider-volume"), ui_actions)
        self.assertIn(("set_knob", "slider-pan"), ui_actions)
        self.assertFalse(adapter.internal_mode)


if __name__ == "__main__":
    unittest.main()
