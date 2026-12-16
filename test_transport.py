import json
import unittest
from unittest.mock import patch

from audio_ears.core.fixtures import load_fixture
from audio_ears.core.transport import TransportAdapter
from audio_ears.suites.advanced_engines import _apply_setup, _reset_patch
from audio_ears.tests.ui_desk import desk_of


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



def ui_adapter():
    """An adapter on the UI path, with the page of the fixture in front of a small engine."""
    fixture = load_fixture("worldsynth")
    desk = desk_of(fixture)
    adapter = TransportAdapter(desk.send, client=desk, fixture=fixture, read_layer=desk.read)
    adapter.build_param_map()
    adapter._ui_layer = 0
    return adapter, desk, fixture


class UiSyncBarrierTests(unittest.TestCase):
    """UI mode must wait for the UI before a note starts (no fire-and-forget setup)."""

    def test_note_on_waits_for_the_controls(self):
        adapter, desk, fixture = ui_adapter()
        adapter.set_param("osc1_engine", fixture["engine_granular"])
        adapter.set_param("gran_density", 65.0)
        self.assertEqual(desk.log, [], "values wait for their controls, they are not sent past them")
        adapter.note_on(60, 100)

        engine_id, density_id = fixture["osc1_engine"], fixture["gran_density"]
        self.assertEqual([entry[:3] for entry in desk.log], [
            ("ui", "set_param", engine_id), ("ui", "set_param", density_id), ("ui", "note_on", 60)])

    def test_a_note_on_the_ui_path_is_struck_once(self):
        # The UI sends the note to the engine itself: sent straight as well,
        # every key was struck twice a few milliseconds apart.
        adapter, desk, _fixture = ui_adapter()
        adapter.note_on(60, 100)
        adapter.note_off(60)
        adapter.note_on_many([48, 55], velocity=90, settle_s=0.0)
        adapter.note_off_many([48, 55], settle_s=0.0)
        self.assertEqual(desk.log, [
            ("ui", "note_on", 60, 100), ("ui", "note_off", 60, None),
            # A chord goes as one message, so that its notes begin in one block.
            ("ui", "chord", (48, 55), 90), ("ui", "chord_off", (48, 55), None),
        ])

    def test_selects_are_applied_before_knobs(self):
        adapter, desk, fixture = ui_adapter()
        adapter.set_param("gran_density", 65.0)
        adapter.set_param("osc1_engine", fixture["engine_granular"])
        adapter.flush_ui()
        self.assertEqual([[c["action"] for c in batch] for batch in desk.batches], [["select"], ["set_knob"]])

    def test_last_value_per_control_wins(self):
        adapter, desk, _fixture = ui_adapter()
        adapter.set_param("gran_density", 10.0)
        adapter.set_param("gran_density", 65.0)
        adapter.flush_ui()
        self.assertEqual(desk.batches, [[{"action": "set_knob", "testid": "knob-gran-density", "value": 65.0, "instant": True}]])

    def test_a_missing_acknowledgement_aborts_instead_of_recording(self):
        adapter, desk, _fixture = ui_adapter()

        def silent(commands, timeout):
            raise TimeoutError("UI did not acknowledge")
        desk.run_batch = silent
        with patch("builtins.print"):
            adapter.set_param("gran_density", 65.0)
            with self.assertRaises(TimeoutError):
                adapter.note_on(60, 100)
        self.assertNotIn("note_on", [entry[1] for entry in desk.log])

    def test_an_unacknowledged_batch_and_click_are_resent(self):
        adapter, desk, _fixture = ui_adapter()
        failing = {"run_batch": 2, "click": 1}

        def losing(name):
            answer = getattr(desk, name)

            def call(*args, **kwargs):
                if failing[name] > 0:
                    failing[name] -= 1
                    raise TimeoutError(f"no answer to {name}")
                return answer(*args, **kwargs)
            return call
        desk.run_batch, desk.click = losing("run_batch"), losing("click")
        with patch("builtins.print"):
            adapter.set_param("gran_density", 65.0)
            adapter.flush_ui()
            adapter.reset()
        self.assertEqual(desk.batches, [[{"action": "set_knob", "testid": "knob-gran-density", "value": 65.0, "instant": True}]])
        self.assertEqual(desk.clicks, ["btn-header-init"])
        self.assertEqual(adapter.ui_sync_retries, 3)

    def test_master_volume_and_pan_map_to_existing_sliders(self):
        for fixture in (load_fixture("worldsynth"),):
            self.assertEqual(fixture["ui_knobs"][fixture["master_volume"]], "slider-volume")
            self.assertEqual(fixture["ui_knobs"][fixture["master_pan"]], "slider-pan")

    def test_reset_is_the_init_button_alone(self):
        adapter, desk, _fixture = ui_adapter()
        adapter.reset()
        self.assertEqual([entry[:3] for entry in desk.log], [("ui", "click", "btn-header-init")])

    def test_internal_mode_never_touches_the_ui(self):
        adapter, desk, _fixture = ui_adapter()
        adapter.internal_mode = True
        adapter.set_param("gran_density", 65.0)
        adapter.reset()
        adapter.note_on(60, 100)
        self.assertEqual(desk.batches, [])
        self.assertEqual([entry[0] for entry in desk.log], ["raw", "raw", "raw"])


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

    def test_advanced_engine_setup_goes_through_the_controls(self):
        adapter, desk, fixture = ui_adapter()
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
        commands = [(c["action"], c["testid"], c["value"]) for batch in desk.batches for c in batch]
        # This small page shows the knobs of every engine. Those of the spectral one go first: the choice of another takes them away.
        self.assertEqual(commands, [
            ("set_knob", "knob-spectral-freeze", 1.0),
            ("set_knob", "knob-spectral-blur", 0.9),
            ("set_knob", "knob-spectral-shift", 12.0),
            ("select", "select-osc-1-engine", "Granular"),
            ("set_knob", "knob-gran-density", 65.0),
            ("set_knob", "knob-gran-size", 0.14),
            ("set_knob", "knob-gran-scatter", 0.9),
            ("set_knob", "knob-gran-pitch-rand", 0.35)])
        self.assertEqual(adapter.ledger.errors, [])

    def test_advanced_engine_reset_keeps_ui_transport_mode(self):
        adapter, desk, _fixture = ui_adapter()
        _reset_patch(adapter)
        self.assertIn("btn-header-init", desk.clicks)
        turned = [c["testid"] for batch in desk.batches for c in batch]
        for testid in ("knob-osc-1-level", "slider-volume", "slider-pan"):
            self.assertIn(testid, turned)
        self.assertFalse(adapter.internal_mode)


if __name__ == "__main__":
    unittest.main()
