#!/usr/bin/env python3
"""Do the MSEG editor and the step sequencer play what the engine plays? (#540, #29)

End-to-end: needs the engine and one UI window with the test harness
(WORLDSYNTH_WS_HOST, or both on this machine). Each step is done in
the UI (clicks, keys, values set in the fields) and read back from the
engine over a second, raw WebSocket (mseg_get, seq_get, the parameters);
shapes and patterns another client sends have to show in the UI. The
playheads come from the engine's mod_positions: an MSEG runs only when it
is routed in the matrix, the sequencer with a key held.

Run: WORLDSYNTH_WS_HOST=127.0.0.1 python3 -m unittest test_ui_mod_shapes -v
"""
import json
import time
import unittest

from audio_ears.core.ws import engine_param_values, ws_connect, ws_recv, ws_send_text
from ui_test import UITestClient


def ask(cmd, want_type, **match):
    s = ws_connect()
    try:
        ws_send_text(s, json.dumps(cmd))
        end = time.time() + 4
        while time.time() < end:
            raw = ws_recv(s, timeout=1.0)
            if raw is None:
                continue
            try:
                m = json.loads(raw)
            except ValueError:
                continue
            if m.get("type") == want_type and all(m.get(k) == v for k, v in match.items()):
                return m
    finally:
        s.close()
    return None

def mseg(idx, layer=0):
    return ask({"cmd": "mseg_get", "layer": layer, "idx": idx}, "mseg_state", layer=layer, idx=idx)

def seq(pattern, layer=0):
    return ask({"cmd": "seq_get", "layer": layer, "pattern": pattern}, "seq_state", layer=layer, pattern=pattern)

def other_client(cmd):
    s = ws_connect()
    try:
        ws_send_text(s, json.dumps(cmd))
        time.sleep(0.3)
    finally:
        s.close()


class ModShapesInTheUi(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.c = UITestClient()

    @classmethod
    def tearDownClass(cls):
        cls.c.close()

    def setUp(self):
        self.failed = []

    def check(self, name, ok, detail=""):
        print(("PASS " if ok else "FAIL ") + name + (f"  [{detail}]" if detail else ""), flush=True)
        if not ok:
            self.failed.append(f"{name}: {detail}")

    def test_mseg(self):
        """MSEG 2 of layer A: points, kinds, bend, random range, loop, sustain, release, its seven parameters, its playhead."""
        c = self.c
        # Start from the default shapes and an empty pattern A of layer A.
        tri = [[0, 0, 0, 0, 0], [0.5, 1, 0, 0, 0], [1, 0, 0, 0, 0]]
        other_client({"cmd": "mseg_set", "layer": 0, "idx": 1, "points": tri, "loop": None, "release": 0})
        # The settings the checks toggle start where the checks expect them.
        for pid, val in ((323, 0), (324, 0), (328, 0), (344, 0)):
            other_client({"cmd": "set_param", "id": pid, "val": val})
        time.sleep(0.5)

        # ── MSEG ──
        c.click(testid="btn-mseg-tab-2"); time.sleep(0.3)
        st = c.control_state(["btn-mseg-tab-2", "handle-mseg-node-0", "handle-mseg-node-2", "handle-mseg-node-3"])
        self.check("MSEG 2 shows the engine's triangle (3 points)", st["btn-mseg-tab-2"]["on"] and st["handle-mseg-node-2"] is not None and st["handle-mseg-node-3"] is None, str(st))

        c.key("ArrowLeft", testid="handle-mseg-node-1"); time.sleep(0.5)
        m = mseg(1)
        self.check("arrow on point 2 moves it in the engine", m and abs(m["points"][1][0] - 0.48) < 1e-4, m and str(m["points"][1]))

        c.click(testid="btn-mseg-node-add"); time.sleep(0.5)
        m = mseg(1)
        self.check("+ adds a point in the engine", m and len(m["points"]) == 4, m and str(m["points"]))
        sel = c.control_state(["label-mseg-node"])["label-mseg-node"]["text"]
        k = int(sel[1:]) - 1

        c.click(testid="btn-mseg-kind-s"); time.sleep(0.4)
        c.set_knob(testid="field-mseg-bend", value=0.5); time.sleep(0.4)
        c.set_knob(testid="field-mseg-jitter", value=0.2); time.sleep(0.5)
        m = mseg(1)
        p = m["points"][k] if m else None
        self.check(f"kind S, bend 0.5 and random 0.2 of point {k + 1} in the engine", p and p[4] == 1 and abs(p[2] - 0.5) < 1e-4 and abs(p[3] - 0.2) < 1e-4, str(p))

        c.key("ArrowUp", testid=f"handle-mseg-bend-{k}"); time.sleep(0.5)
        m = mseg(1)
        self.check("arrow up on the bend handle bends by 0.1", m and abs(m["points"][k][2] - 0.6) < 1e-4, m and str(m["points"][k]))

        c.click(testid="btn-mseg-loop"); time.sleep(0.5)
        m = mseg(1)
        self.check("LOOP: loop from point 2 to point 3 (4 points)", m and m["loop"] == [1, 2], m and str(m["loop"]))
        c.select(testid="select-mseg-release", value="2"); time.sleep(0.5)
        m = mseg(1)
        self.check("release Jump in the engine", m and m["release"] == 2, m and str(m["release"]))
        c.key("ArrowUp", testid="handle-mseg-node-2", modifiers=["shift"]); c.key("ArrowDown", testid="handle-mseg-node-2", modifiers=["shift"]); c.click(testid="btn-mseg-sustain"); time.sleep(0.5)
        m = mseg(1)
        self.check("SUS at point 3: loop [2, 2]", m and m["loop"] == [2, 2], m and str(m["loop"]))

        c.click(testid="btn-mseg-node-remove"); time.sleep(0.5)
        m = mseg(1)
        self.check("- removes point 3, the sustain goes with it", m and len(m["points"]) == 3 and m["loop"] is None, m and f'{m["points"]} {m["loop"]}')

        # The seven parameters of MSEG 2 (323 to 329).
        c.select(testid="select-mseg-trigger", value="2"); time.sleep(0.3)
        c.click(testid="btn-mseg-sync"); time.sleep(0.3)
        c.select(testid="select-mseg-beats", value="8"); time.sleep(0.3)
        c.click(testid="btn-mseg-bipolar"); time.sleep(0.3)
        c.set_knob(testid="field-mseg-smooth", value=0.02); time.sleep(0.3)
        c.set_knob(testid="field-mseg-phase", value=0.25); time.sleep(0.4)
        v = engine_param_values([323, 324, 326, 327, 328, 329])
        self.check("trigger Free, sync, 1/4, smooth 20 ms, bipolar, phase 90° in the engine",
              v[323] == 2 and v[324] == 1 and v[326] == 8 and abs(v[327] - 0.02) < 1e-6 and v[328] == 1 and abs(v[329] - 0.25) < 1e-6, str(v))
        c.click(testid="btn-mseg-sync"); time.sleep(0.3)
        c.set_knob(testid="field-mseg-time", value=0.25); time.sleep(0.4)
        v = engine_param_values([324, 325])
        self.check("sync off, time 250 ms", v[324] == 0 and abs(v[325] - 0.25) < 1e-6, str(v))

        # The matrix has the rows MSEG 1 to 4; routed to the cutoff, MSEG 2 plays
        # with a key held (the engine runs only an MSEG that is routed).
        rows = c.control_state([f"src-mod-mseg-{k}" for k in range(1, 5)])
        self.check("the matrix shows the rows MSEG 1 to 4", all(v is not None for v in rows.values()), str(rows))
        c.select(testid="select-mseg-trigger", value="0"); time.sleep(0.2)
        c.set_knob(testid="field-mseg-time", value=2.0); time.sleep(0.2)
        c.click(testid="cell-mod-mseg-2-cutoff"); time.sleep(0.4)
        c._send_and_wait("note_on", note=60, velocity=100); time.sleep(0.8)
        ph1 = c.control_state(["mseg-playhead"])["mseg-playhead"]
        (c.screenshot("mseg-playing"))
        time.sleep(0.3)
        c._send_and_wait("note_off", note=60); time.sleep(0.3)
        self.check("MSEG 2 routed and a key held: its playhead is drawn", ph1 is not None, str(ph1))
        c.click(testid="cell-mod-mseg-2-cutoff"); time.sleep(0.2); c.click(testid="btn-mod-delete"); time.sleep(0.3)

        # Another client changes the shape: the editor follows.
        other_client({"cmd": "mseg_set", "layer": 0, "idx": 1, "points": [[0, 0, 0, 0, 0], [0.2, 1, 0, 0, 2], [0.6, 0.3, 0, 0, 0], [0.8, 0.9, 0, 0, 0], [1, 0, 0, 0, 0]], "loop": [1, 3], "release": 1})
        time.sleep(0.5)
        st = c.control_state(["handle-mseg-node-4", "handle-mseg-loop-start", "handle-mseg-loop-end", "select-mseg-release"])
        self.check("a shape from another client shows (5 points, loop 2 to 4, Finish)", st["handle-mseg-node-4"] is not None and st["handle-mseg-loop-start"]["value"] == 2 and st["handle-mseg-loop-end"]["value"] == 4 and st["select-mseg-release"]["value"] == "1", str(st))
        # Reset MSEG 2's trigger to Voice.
        c.select(testid="select-mseg-trigger", value="0"); time.sleep(0.3)
        self.assertEqual(self.failed, [])

    def test_sequencer(self):
        """Pattern A of layer A: steps and all their fields, a lock, length and chain, the eight parameters, the step that plays."""
        c = self.c
        # An empty pattern A, the sequencer off.
        other_client({"cmd": "seq_set", "layer": 0, "pattern": 0, "length": 16, "next": -1, "steps": [], "locks": []})
        other_client({"cmd": "set_param", "id": 344, "val": 0})
        time.sleep(0.5)
        c.click(testid="btn-header-seq"); time.sleep(0.5)
        for i in (0, 4, 8, 12):
            c.click(testid=f"cell-seq-step-{i}"); time.sleep(0.15)
        time.sleep(0.5)
        s = seq(0)
        trigs = [st[0] for st in s["steps"]] if s else []
        self.check("clicks on steps 1, 5, 9, 13 are notes in the engine", s and [i for i, t in enumerate(trigs) if t == 1] == [0, 4, 8, 12], str(trigs))

        c.click(testid="cell-seq-step-4"); c.click(testid="cell-seq-step-4"); time.sleep(0.3)  # off and on again, focused
        c.set_knob(testid="field-seq-note", value=7); time.sleep(0.2)
        c.set_knob(testid="field-seq-velocity", value=64); time.sleep(0.2)
        c.set_knob(testid="field-seq-chance", value=50); time.sleep(0.2)
        c.select(testid="select-seq-cond", value="1"); time.sleep(0.3)
        c.set_knob(testid="field-seq-cond-b", value=4); time.sleep(0.2)
        c.set_knob(testid="field-seq-cond-a", value=3); time.sleep(0.2)
        c.set_knob(testid="field-seq-micro", value=-16); time.sleep(0.2)
        c.set_knob(testid="field-seq-ratchet", value=3); time.sleep(0.2)
        c.set_knob(testid="field-seq-ratchet-velocity", value=-40); time.sleep(0.2)
        c.set_knob(testid="field-seq-step-length", value=2); time.sleep(0.2)
        c.click(testid="btn-seq-slide"); time.sleep(0.5)
        s = seq(0)
        st5 = s["steps"][4] if s else None
        want = [1, 7, 64, 2.0, 50, 1, 3, 4, -16, 3, -40, 1]
        self.check("step 5: note +7, vel 64, length 2, 50 %, 3:4, micro -16, 3 ratchets -40, slide", st5 == want, f"{st5} want {want}")

        # A lock: move the filter cutoff, then +LOCK on step 5.
        c.set_knob(testid="knob-filter-cutoff", value=1000); time.sleep(0.2)
        c.set_knob(testid="knob-filter-cutoff", value=640); time.sleep(0.3)
        c.click(testid="cell-seq-step-4"); c.click(testid="cell-seq-step-4"); time.sleep(0.2)
        c.click(testid="btn-seq-lock-add"); time.sleep(0.5)
        s = seq(0)
        self.check("+LOCK puts the cutoff at 640 on step 5", s and any(l[0] == 4 and abs(l[2] - 640) < 1e-3 for l in s["locks"]), s and str(s["locks"]))

        c.click(testid="radio-seq-steps-32"); time.sleep(0.3)
        c.select(testid="select-seq-next", value="1"); time.sleep(0.5)
        s = seq(0)
        self.check("length 32 and chain A → B in the engine", s and s["length"] == 32 and s["next"] == 1, s and f'{s["length"]} {s["next"]}')
        c.click(testid="radio-seq-steps-16"); time.sleep(0.3)
        c.select(testid="select-seq-next", value="-1"); time.sleep(0.3)

        c.click(testid="btn-seq-on"); time.sleep(0.2)
        c.select(testid="select-seq-rate", value="4"); time.sleep(0.2)
        c.set_knob(testid="field-seq-swing", value=0.3); time.sleep(0.2)
        c.set_knob(testid="field-seq-gate", value=0.8); time.sleep(0.2)
        c.set_knob(testid="field-seq-slide-time", value=0.1); time.sleep(0.4)
        v = engine_param_values([344, 346, 347, 350, 351])
        self.check("seq on, 1/8, swing 30 %, slide 100 ms, gate 80 % in the engine",
              v[344] == 1 and v[346] == 4 and abs(v[347] - 0.3) < 1e-6 and abs(v[350] - 0.1) < 1e-6 and abs(v[351] - 0.8) < 1e-6, str(v))

        # Played with a key held: the engine reports the step that plays.
        lis = ws_connect()
        steps_seen = set()
        try:
            c._send_and_wait("note_on", note=60, velocity=100)
            end = time.time() + 2.5
            while time.time() < end:
                raw = ws_recv(lis, timeout=0.5)
                if not raw:
                    continue
                try:
                    m = json.loads(raw)
                except ValueError:
                    continue
                if m.get("type") == "mod_positions" and m.get("layer") == 0 and m.get("seq_step", -1) >= 0:
                    steps_seen.add(m["seq_step"])
            (c.screenshot("seq-playing"))
            c._send_and_wait("note_off", note=60)
        finally:
            lis.close()
        self.check("while a key is held the sequencer runs through its steps (mod_positions)", len(steps_seen) >= 4, str(sorted(steps_seen)))

        # Another client edits the pattern: the grid follows.
        other_client({"cmd": "seq_set", "layer": 0, "pattern": 0, "length": 8, "next": -1, "steps": [[1, 0, 100, 0.5, 100, 0, 1, 2, 0, 1, 0, 0]] * 8, "locks": []})
        time.sleep(0.5)
        st = c.control_state(["cell-seq-step-7", "cell-seq-step-8"])
        self.check("a pattern from another client shows (8 steps)", st["cell-seq-step-7"] is not None and st["cell-seq-step-8"] is None, str(st))
        c.click(testid="btn-seq-on"); time.sleep(0.2)
        self.assertEqual(self.failed, [])

    def test_typed_numbers_go_to_the_point_and_the_step_they_were_typed_for(self):
        """Typed and not ended with Enter; then another point or step is pressed: that one stays as it was."""
        c = self.c

        def type_and_press(field, text, pressed):
            c.dblclick(testid=field)
            c.fill(f"{field}-typed", text)
            c.draw([[0, 0], [0, 0]], testid=pressed, pixels=True)
            c.key("Tab", testid=pressed)  # the press gives it the keyboard; a key it has no use for
            time.sleep(0.5)

        shape = [[0, 0, 0, 0, 0], [0.3, 1, 0, 0, 0], [0.7, 0.4, 0, 0, 0], [1, 0, 0, 0, 0]]
        c.click(testid="btn-mseg-tab-2")
        for field, at, value in (("field-mseg-bend", 2, 0.37), ("field-mseg-jitter", 3, 0.37)):
            for pressed in ("handle-mseg-node-2", "handle-mseg-bend-2"):
                other_client({"cmd": "mseg_set", "layer": 0, "idx": 1, "points": shape, "loop": None, "release": 0})
                time.sleep(0.2)
                c.key("Tab", testid="handle-mseg-node-1")  # chooses point 2
                type_and_press(field, str(value), pressed)
                points = mseg(1)["points"]
                self.check(f"{field} typed for point 2, then {pressed}: point 2 has it", abs(points[1][at] - value) < 1e-4, str(points))
                self.check(f"{field} typed for point 2, then {pressed}: point 3 has not", abs(points[2][at]) < 1e-4, str(points))

        note = [1, 0, 100, 0.5, 100, 0, 1, 2, 0, 1, 0, 0]
        c.click(testid="btn-header-seq"); time.sleep(0.5)
        for field, text, at, value in (("note", "7", 1, 7), ("velocity", "64", 2, 64), ("step-length", "2", 3, 2), ("chance", "50", 4, 50)):
            other_client({"cmd": "seq_set", "layer": 0, "pattern": 0, "length": 16, "next": -1, "steps": [note] * 16, "locks": []})
            time.sleep(0.2)
            c.key("Tab", testid="cell-seq-step-1")  # chooses step 2
            type_and_press(f"field-seq-{field}", text, "cell-seq-step-5")
            steps = seq(0)["steps"]
            self.check(f"{field} typed for step 2: step 2 has it", abs(steps[1][at] - value) < 1e-4, str(steps[1]))
            self.check(f"{field} typed for step 2, then step 6 pressed: step 6 is as it was", abs(steps[5][at] - note[at]) < 1e-4 and steps[5][0] == 1, str(steps[5]))
        self.assertEqual(self.failed, [])

    def test_undo(self):
        """Shapes and patterns are steps of undo and redo like the knobs: changed in the UI, undone, redone, read from the engine."""
        c = self.c
        tri = [[0, 0, 0, 0, 0], [0.5, 1, 0, 0, 0], [1, 0, 0, 0, 0]]
        other_client({"cmd": "mseg_set", "layer": 0, "idx": 2, "points": tri, "loop": None, "release": 0})
        other_client({"cmd": "seq_set", "layer": 0, "pattern": 0, "length": 16, "next": -1, "steps": [], "locks": []})
        time.sleep(0.5)
        undo = lambda: (c.click(testid="btn-header-undo"), time.sleep(0.6))
        redo = lambda: (c.click(testid="btn-header-redo"), time.sleep(0.6))

        c.click(testid="btn-mseg-tab-3"); time.sleep(0.5)
        c.click(testid="btn-mseg-node-add"); time.sleep(0.6)
        self.check("+ on MSEG 3: 4 points", len(mseg(2)["points"]) == 4)
        undo()
        m = mseg(2)
        self.check("undo: MSEG 3 has its 3 points again", m and len(m["points"]) == 3, m and str(m["points"]))
        redo()
        m = mseg(2)
        self.check("redo: 4 points", m and len(m["points"]) == 4, m and str(m["points"]))

        # Two arrows on a bend within the key's quiet time are one step.
        c.key("ArrowUp", testid="handle-mseg-bend-1"); c.key("ArrowUp", testid="handle-mseg-bend-1"); time.sleep(0.8)
        m = mseg(2)
        self.check("two arrows bend the segment to point 2 by 0.2", m and abs(m["points"][1][2] - 0.2) < 1e-4, m and str(m["points"][1]))
        undo()
        m = mseg(2)
        self.check("one undo takes both back (bend 0)", m and abs(m["points"][1][2]) < 1e-6 and len(m["points"]) == 4, m and str(m["points"]))

        # A knob in between is its own step and comes back on its own.
        c.set_knob(testid="knob-filter-cutoff", value=1000); time.sleep(0.6)
        c.set_knob(testid="knob-filter-cutoff", value=2500); time.sleep(0.6)
        undo()
        v = engine_param_values([31])
        self.check("undo of the cutoff knob: 1000 again, the shape untouched", abs(v[31] - 1000) < 1e-3 and len(mseg(2)["points"]) == 4, str(v))

        c.click(testid="btn-header-seq"); time.sleep(0.5)
        c.click(testid="cell-seq-step-2"); time.sleep(0.6)
        c.set_knob(testid="field-seq-note", value=5); time.sleep(0.6)
        s = seq(0)
        self.check("step 3: a note at +5", s and s["steps"][2][0] == 1 and s["steps"][2][1] == 5, s and str(s["steps"][2]))
        undo()
        s = seq(0)
        self.check("undo: the note at +0, still on", s and s["steps"][2][0] == 1 and s["steps"][2][1] == 0, s and str(s["steps"][2]))
        undo()
        s = seq(0)
        self.check("undo: step 3 off", s and s["steps"][2][0] == 0, s and str(s["steps"][2]))
        redo(); redo()
        s = seq(0)
        self.check("redo twice: the note at +5 again", s and s["steps"][2][0] == 1 and s["steps"][2][1] == 5, s and str(s["steps"][2]))

        # INIT gives the default shape and an empty pattern; undo of INIT
        # puts back the shape and the pattern with the values.
        c.click(testid="btn-header-init"); time.sleep(1.0)
        m, s = mseg(2), seq(0)
        self.check("INIT: MSEG 3 the default triangle, pattern A empty",
                   m and len(m["points"]) == 3 and s and all(st[0] == 0 for st in s["steps"]), m and f'{m["points"]} {s and [st[0] for st in s["steps"]]}')
        undo()
        time.sleep(0.5)
        m, s = mseg(2), seq(0)
        self.check("undo of INIT: MSEG 3 has its 4 points and step 3 its note again",
                   m and len(m["points"]) == 4 and s and s["steps"][2][:2] == [1, 5], m and f'{len(m["points"])} {s and s["steps"][2]}')
        self.assertEqual(self.failed, [])


if __name__ == "__main__":
    unittest.main()
