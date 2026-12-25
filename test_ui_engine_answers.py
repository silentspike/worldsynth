#!/usr/bin/env python3
"""Scenes, presets, MIDI learn, the load and the late blocks: the window shows what the engine did, and nothing of its own.

End-to-end: needs the engine and one UI window with the test harness on the same machine. Each of these once looked right
and was not: the scenes were empty after a reload of the page, a recall with the morph off changed the sound and left the
knobs where they were, LOAD changed the name of the preset and no sound, a learned controller was played by the page, the
load was counted against 128 frames whatever the engine ran, and the late blocks stood at 0 for ever.

What the engine holds is read over a connection the window knows nothing of. The test saves one preset and learns one
controller, and takes both away again. Scene B it overwrites: nothing in the engine empties a scene, not INIT either.

The engine has to run blocks of another length than 128: there a load counted against 128 looks right. The test asks it for
32; where it cannot change (PipeWire), start it with PIPEWIRE_QUANTUM=32/48000.

Run: WORLDSYNTH_WS_HOST=127.0.0.1 python3 -m unittest test_ui_engine_answers -v
"""
import json
import statistics
import time
import unittest

from audio_ears.core import site
from audio_ears.core.engine_info import engine_info
from audio_ears.core.ws import engine_param_values, start_drain, ws_connect, ws_recv, ws_send_text
from test_ui_preset_search import until, users
from ui_test import UITestClient

LEVEL, LEVEL_2, MORPH_ON, VOLUME = 13, 18, 212, 5  # parameter numbers of the engine; a scene holds the first two
LEVEL_KNOB, LEVEL_2_KNOB = "knob-osc-1-level", "knob-osc-2-level"
PRESET = "Engine Answers Test"
FREE_CONTROLLERS = range(20, 32)  # MIDI leaves these to the player
UNISON = {155: 16, 161: 16, 167: 16, 156: 0.3, 162: 0.3, 168: 0.3}  # sixteen voices for each of the three oscillators
COUNTED_AGAINST = 128  # frames: the block the window once took for granted
SMALL_BLOCK = 32  # there the load would show a quarter, and a heavy sound makes blocks late


def ask(command: str, answer: str, seconds: float = 5.0) -> dict:
    """The engine's own answer to a question, on a connection of its own."""
    sock = ws_connect()
    try:
        ws_send_text(sock, json.dumps({"cmd": command}))
        end = time.monotonic() + seconds
        while (left := end - time.monotonic()) > 0:
            data = ws_recv(sock, timeout=left)
            if data is None:
                break
            if data[:1] == b"{" and (message := json.loads(data)).get("type") == answer:
                return message
    finally:
        sock.close()
    raise AssertionError(f"the engine gave no {answer}")


def near(value: float | None, wanted: float) -> bool:
    return value is not None and abs(value - wanted) <= 0.01 * max(1.0, abs(wanted))


class EngineAnswers(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.client = UITestClient()
        cls.addClassCleanup(cls.client.close)
        cls.sock = ws_connect()
        cls.addClassCleanup(cls.sock.close)
        start_drain(cls.sock)
        cls.addClassCleanup(cls.client.init)

    def setUp(self):
        self.client.init()

    def tell(self, **command) -> None:
        ws_send_text(self.sock, json.dumps(command))
        time.sleep(0.02)

    def held(self, number: int) -> float | None:
        return engine_param_values([number]).get(number)

    def shown(self, testid: str, key: str = "value"):
        return (self.client.control_state([testid]).get(testid) or {}).get(key)

    def set_both(self, level: float, level_2: float) -> None:
        self.tell(cmd="set_param", id=LEVEL, val=level)
        self.tell(cmd="set_param", id=LEVEL_2, val=level_2)
        self.stands(level, level_2, "before")

    def stands(self, level: float, level_2: float, when: str) -> None:
        """The engine holds the two values, and the two knobs show them."""
        for number, knob, wanted in ((LEVEL, LEVEL_KNOB, level), (LEVEL_2, LEVEL_2_KNOB, level_2)):
            held = until(lambda: self.held(number), lambda v: near(v, wanted), 3.0)
            self.assertTrue(near(held, wanted), f"{when}: the engine holds {held} for {knob}, not {wanted}")
            shown = until(lambda: self.shown(knob), lambda v: near(v, wanted), 3.0)
            self.assertTrue(near(shown, wanted), f"{when}: {knob} shows {shown}, the engine holds {held}")

    def recall_buttons(self) -> dict[str, bool]:
        """Which scenes can be recalled, as the window shows it."""
        first = "btn-scene-recall-"
        return {c["testid"].removeprefix(first): not c["disabled"] for c in self.client.controls() if (c["testid"] or "").startswith(first)}

    # ── Scenes ────────────────────────────────────────────────────────────

    def save_scene_b(self) -> None:
        self.assertEqual(0.0, self.held(MORPH_ON), "the morph is off")
        self.set_both(0.3, 0.7)
        self.tell(cmd="scene_save", idx=1)
        saved = until(self.recall_buttons, lambda b: b.get("b"), 3.0)
        self.assertTrue(saved.get("b"), f"scene B was saved, the window shows {saved}")

    def test_a_saved_scene_is_shown_after_a_reload_of_the_page(self):
        self.save_scene_b()
        before = self.recall_buttons()
        self.client.reload()
        after = until(self.recall_buttons, lambda b: b == before, 8.0)
        self.assertEqual({"a", "b", "c", "d"}, set(after))
        self.assertEqual(before, after, "scenes that can be recalled: before the reload, after it")
        # The button does what it says, also in the new page.
        self.set_both(0.9, 0.2)
        self.client.click(testid="btn-scene-recall-b", instant=True)
        self.stands(0.3, 0.7, "scene B recalled after the reload")

    def test_a_recall_with_the_morph_off_moves_the_knobs(self):
        self.save_scene_b()
        self.set_both(0.9, 0.2)
        self.client.click(testid="btn-scene-recall-b", instant=True)
        self.stands(0.3, 0.7, "scene B recalled")
        self.assertEqual(0.0, self.held(MORPH_ON), "the recall left the morph off")

    # ── Presets ───────────────────────────────────────────────────────────

    @unittest.skipUnless(site.engine_is_here(), "the engine runs on another machine: its preset folder is out of reach")
    def test_a_preset_saved_in_the_window_brings_its_sound_back(self):
        self.assertNotIn(PRESET, users(), "left over from another run, or the player's own: take it away first")
        self.addCleanup(lambda: PRESET in users() and self.tell(cmd="preset_delete", id_str=PRESET))
        self.set_both(0.3, 0.7)
        self.client.click(testid="btn-header-presets", instant=True)
        self.addCleanup(self.close_browser)
        until(lambda: self.shown("btn-preset-bank-user", "on"), lambda on: on is not None, 5.0)
        self.client.click(testid="btn-preset-bank-user", instant=True)
        self.client.fill("input-preset-name", PRESET)
        until(lambda: self.visible().get("btn-preset-save", {}), lambda b: b.get("disabled") is False, 5.0)
        self.client.click(testid="btn-preset-save", instant=True)
        self.assertIn(PRESET, until(users, lambda found: PRESET in found, 10.0), "the engine has the preset")
        self.set_both(0.9, 0.2)
        self.client.fill("input-preset-search", PRESET)
        row = "btn-preset-item-user-" + PRESET.lower().replace(" ", "-")
        until(self.visible, lambda found: row in found, 5.0)
        self.client.click(testid=row, instant=True)
        until(self.visible, lambda found: "btn-preset-load" in found, 5.0)
        self.client.click(testid="btn-preset-load", instant=True)
        self.stands(0.3, 0.7, "the preset loaded")
        self.assertIn(PRESET, self.shown("label-preset-current", "text") or "")

    def visible(self) -> dict[str, dict]:
        return {c["testid"]: c for c in self.client.controls() if c["testid"] and c["visible"]}

    def close_browser(self) -> None:
        if "btn-preset-close" in self.visible():
            self.client.fill("input-preset-search", "")
            self.client.click(testid="btn-preset-close", instant=True)

    # ── MIDI learn ────────────────────────────────────────────────────────

    def test_a_controller_learned_in_the_window_is_played_by_the_engine(self):
        taken = {m["cc"] for m in ask("midi_map_get", "midi_map")["mappings"]}
        cc = next(c for c in FREE_CONTROLLERS if c not in taken)
        self.addCleanup(lambda: self.tell(cmd="midi_unmap", cc=cc))
        self.set_both(0.9, 0.2)
        self.client.click(testid="btn-header-learn", instant=True)
        self.addCleanup(lambda: self.shown("btn-header-learn", "on") and self.client.click(testid="btn-header-learn", instant=True))
        self.client.key("Enter", testid=LEVEL_KNOB, instant=True)
        learning = until(lambda: ask("midi_map_get", "midi_map").get("learning"), lambda number: number == LEVEL, 3.0)
        self.assertEqual(LEVEL, learning, "the engine learns the parameter of the knob")
        self.tell(cmd="control_change", cc=cc, val=64)
        mapped = until(lambda: {m["cc"]: m["id"] for m in ask("midi_map_get", "midi_map")["mappings"]}, lambda m: cc in m, 3.0)
        self.assertEqual(LEVEL, mapped.get(cc), "the engine has the mapping")
        listed = until(self.visible, lambda found: f"btn-midi-unmap-{cc}" in found, 3.0)
        self.assertTrue(f"btn-midi-unmap-{cc}" in listed, f"the window does not list controller {cc}")
        for value in (127, 0):
            self.tell(cmd="control_change", cc=cc, val=value)
            self.stands(value / 127, 0.2, f"controller {cc} at {value}")
        self.client.click(testid=f"btn-midi-unmap-{cc}", instant=True)
        left = until(lambda: {m["cc"] for m in ask("midi_map_get", "midi_map")["mappings"]}, lambda m: cc not in m, 3.0)
        self.assertEqual(taken, left, "removed in the window, gone in the engine")

    # ── The load and the late blocks ──────────────────────────────────────

    def heavy(self, notes: range) -> None:
        """`notes` of three oscillators with sixteen voices each, in blocks of another length than the window once took for granted."""
        frames = engine_info()["period_frames"]
        if frames == COUNTED_AGAINST:
            self.addCleanup(lambda: self.tell(cmd="set_buffer_size", val=COUNTED_AGAINST))
            self.tell(cmd="set_buffer_size", val=SMALL_BLOCK)
            frames = until(lambda: engine_info()["period_frames"], lambda n: n != COUNTED_AGAINST, 5.0)
        self.assertNotEqual(COUNTED_AGAINST, frames, "NOT MEASURED: the block stays at 128 frames, a load counted against 128 would "
                            "look right. Start the engine with 32 (PipeWire: PIPEWIRE_QUANTUM=32/48000)")
        self.addCleanup(lambda: self.tell(cmd="midi_panic"))
        for number, value in {**UNISON, VOLUME: 0.0}.items():  # unheard: the volume comes after all the work
            self.tell(cmd="set_param", id=number, val=value)
        self.tell(cmd="notes_on", notes=list(notes), val=90)
        time.sleep(1.0)

    def test_the_load_is_the_engines_whatever_its_block(self):
        self.heavy(range(48, 60))
        shown, engine = [], []
        for _ in range(25):
            engine.append(ask("metering", "metering")["cpu"])
            shown.append(float((self.shown("label-cpu", "text") or "nan").rstrip("%")))
            time.sleep(0.1)
        said, seen = statistics.median(engine), statistics.median(shown)
        print(f"load of a block of {engine_info()['period_frames']}: the engine {said:.1f} %, the window {seen:.0f} %")
        self.assertGreater(said, 4.0, "the engine has too little to do to tell the load from another one")
        self.assertLess(abs(seen - said), max(1.0, 0.25 * said), f"the window shows {seen} %, the engine measures {said} %")

    def test_the_late_blocks_are_the_engines(self):
        def counted() -> int:
            said = ask("metering", "metering")
            return said["xruns"] + said["device_xruns"]

        self.heavy(range(24, 88))
        count = until(counted, lambda n: n > 0, 15.0)
        self.tell(cmd="midi_panic")
        self.assertGreater(count, 0, "NOT MEASURED: no block came late, a counter that stands at 0 would pass")

        def both() -> tuple[str, str]:
            count = counted()
            return f"XR:{count}", self.shown("label-xruns", "text")

        said, seen = until(both, lambda pair: pair[0] == pair[1], 5.0)
        print(f"late blocks and underruns: the engine {said}, the window {seen}")
        self.assertEqual(said, seen)


if __name__ == "__main__":
    unittest.main()
