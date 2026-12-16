#!/usr/bin/env python3
"""Does the genome editor play the engine's genome?

End-to-end: needs the engine and one UI window with the test harness
(WORLDSYNTH_WS_HOST). The genetic oscillator plays a genome of 32 partial
genes and five control genes, the parameters 830 to 866 of a layer. Each step
is done in the UI (keys on a bar, a field, the buttons of the editor) and read
back from the engine over a second, raw WebSocket; genes another client sends
have to show in the editor.

Run: WORLDSYNTH_WS_HOST=127.0.0.1 python3 -m unittest test_ui_genome -v
"""
import json
import pathlib
import subprocess
import time
import unittest

from audio_ears.core.ws import engine_param_values, ws_connect, ws_send_text
from ui_bundle import node
from ui_test import UITestClient

BASE = 830
PARTIALS = 32
GENES = list(range(BASE, BASE + PARTIALS + 5))
TILT, ODD_EVEN, FORMANT, PEAK, MOTION = (BASE + PARTIALS + i for i in range(5))
OSC_ENGINES = (10, 15, 20)
OSC1_ENGINE, GENETIC, SUBTRACTIVE = OSC_ENGINES[0], 15, 0
DEFAULTS = {**{BASE + n: 1 / (n + 1) for n in range(PARTIALS)}, TILT: 0.0, ODD_EVEN: -0.3, FORMANT: 0.5, PEAK: 0.5, MOTION: 0.0}


MUTATE_RATE = 0.2  # GenomeEditor.svelte


def genes_moved(now: dict[int, float], before: dict[int, float] = DEFAULTS) -> list[int]:
    return [i for i in GENES if abs(now[i] - before[i]) > 1e-6]


def not_a_relative(before: dict[int, float], after: dict[int, float], rate: float) -> list[str]:
    """What the rule of mutateGenome (ui/src/lib/params/genome.ts) promises and `after` breaks.

    Each promise holds for every draw: the peak of the partials stays, one
    partial more or less sounds at most, the brightness takes one step of at
    most `rate` on its scale without ends, every gene stays in its range. The
    tolerances are the 32-bit floats the engine answers with.
    """
    js = """
const { brightness } = await import(process.argv[1]);
const b = JSON.parse(process.argv[2]).map((g) => brightness(g) / 5);
console.log(Math.abs(Math.log(b[1] / (1 - b[1])) - Math.log(b[0] / (1 - b[0]))));
"""
    module = (pathlib.Path(__file__).resolve().parent / "ui/src/lib/params/genome.ts").as_uri()
    a, b = [before[i] for i in GENES], [after[i] for i in GENES]
    out = subprocess.run([node(), "--no-warnings", "--input-type=module", "-e", js, module, json.dumps([a, b])],
                         capture_output=True, text=True, check=True, timeout=60)
    step, problems = float(out.stdout), []
    peaks = [max(abs(v) for v in g[:PARTIALS]) for g in (a, b)]
    sounding = [sum(abs(v) >= peak / 1000 for v in g[:PARTIALS]) for g, peak in zip((a, b), peaks)]
    if abs(peaks[1] - peaks[0]) > 1e-6:
        problems.append(f"the peak of the partials went from {peaks[0]:.6f} to {peaks[1]:.6f}")
    if abs(sounding[1] - sounding[0]) > 1:
        problems.append(f"{sounding[0]} partials sounded, now {sounding[1]}")
    if step > rate + 1e-4:
        problems.append(f"the brightness moved by {step:.4f} steps of at most {rate}")
    if not all(-1 <= v <= 1 for v in b) or not all(0 <= after[i] <= 1 for i in (FORMANT, PEAK)):
        problems.append("a gene left its range")
    return problems


def other_client(*params):
    s = ws_connect()
    try:
        for pid, val in params:
            ws_send_text(s, json.dumps({"cmd": "set_param", "id": pid, "val": val}))
        time.sleep(0.4)
    finally:
        s.close()


class GenomeInTheUi(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.c = UITestClient()

    @classmethod
    def tearDownClass(cls):
        other_client((OSC1_ENGINE, SUBTRACTIVE), *DEFAULTS.items())
        cls.c.close()

    def setUp(self):
        self.failed = []

    def check(self, name, ok, detail=""):
        print(("PASS " if ok else "FAIL ") + name + (f"  [{detail}]" if detail else ""), flush=True)
        if not ok:
            self.failed.append(f"{name}: {detail}")

    def test_genome(self):
        """The editor appears with the genetic oscillator, edits the engine's genes and follows another client's."""
        c = self.c
        other_client((OSC1_ENGINE, SUBTRACTIVE), *DEFAULTS.items())
        time.sleep(0.6)
        self.check("no genome editor without a genetic oscillator", c.control_state(["genome-editor"])["genome-editor"] is None)

        other_client((OSC1_ENGINE, GENETIC))
        time.sleep(1.0)
        st = c.control_state(["genome-editor", "handle-genome-partial-0", "handle-genome-partial-2"])
        self.check("the genome editor appears when oscillator 1 is Genetic", st["genome-editor"] is not None, str(st))
        self.check("it shows the engine's genes (partial 1 at 1, partial 3 at 1/3)",
                   st["handle-genome-partial-0"] and st["handle-genome-partial-0"]["value"] == 1
                   and abs(st["handle-genome-partial-2"]["value"] - 1 / 3) < 1e-6, str(st))

        # Genetic reads its table the wavetable's way: frame, spread and Fade/Travel act on it.
        st = c.control_state(["select-wt-morph"])
        self.check("the WT controls are there for the genetic oscillator", st["select-wt-morph"] is not None, str(st))

        c.key("ArrowUp", testid="handle-genome-partial-2"); time.sleep(0.5)
        v = engine_param_values([BASE + 2])
        self.check("arrow up on partial 3 raises its gene by 0.05 in the engine", abs(v[BASE + 2] - 0.38) < 1e-6, str(v))
        c.set_knob(testid="handle-genome-partial-7", value=-0.42); time.sleep(0.5)
        v = engine_param_values([BASE + 7])
        self.check("a bar takes a value as a drag sets it", abs(v[BASE + 7] + 0.42) < 1e-6, str(v))
        for _ in range(9):
            c.key("ArrowDown", testid="handle-genome-partial-5")
        time.sleep(0.5)
        v = engine_param_values([BASE + 5])
        self.check("arrows down take partial 6 below zero (a sine with the other sign)", abs(v[BASE + 5] - (1 / 6 - 0.45)) < 0.006, str(v))

        c.set_knob(testid="field-genome-tilt", value=-0.5); time.sleep(0.3)
        c.set_knob(testid="field-genome-odd-even", value=-1); time.sleep(0.3)
        c.set_knob(testid="field-genome-formant", value=0.2); time.sleep(0.3)
        c.set_knob(testid="field-genome-peak", value=1); time.sleep(0.3)
        c.set_knob(testid="field-genome-motion", value=0.75); time.sleep(0.5)
        v = engine_param_values([TILT, ODD_EVEN, FORMANT, PEAK, MOTION])
        self.check("the five control genes from their fields in the engine",
                   [round(v[i], 4) for i in (TILT, ODD_EVEN, FORMANT, PEAK, MOTION)] == [-0.5, -1, 0.2, 1, 0.75], str(v))

        other_client((BASE + 9, -0.7))
        time.sleep(0.8)
        st = c.control_state(["handle-genome-partial-9"])
        self.check("a gene another client sends shows in the editor (partial 10 at -0.7)", abs(st["handle-genome-partial-9"]["value"] + 0.7) < 1e-6, str(st))

        c.click(testid="btn-genome-reset"); time.sleep(0.8)
        v = engine_param_values(GENES)
        worst = max(abs(v[i] - DEFAULTS[i]) for i in GENES)
        self.check("RESET gives the engine the genome a layer starts with", worst < 1e-6, f"worst {worst:.2e}")

        c.click(testid="btn-genome-mutate"); time.sleep(0.8)
        v = engine_param_values(GENES)
        problems = not_a_relative(DEFAULTS, v, MUTATE_RATE)
        self.check("MUTATE gives a near relative: peak, number of partials, brightness, ranges",
                   len(genes_moved(v)) >= 30 and problems == [], f"{len(genes_moved(v))} moved {problems}")

        # One click, one step: undo puts all 37 genes back, redo brings the mutation again.
        mutated = {i: v[i] for i in GENES}
        c.click(testid="btn-header-undo"); time.sleep(0.8)
        u = engine_param_values(GENES)
        worst = max(abs(u[i] - DEFAULTS[i]) for i in GENES)
        self.check("one undo takes the whole mutation back", worst < 1e-6, f"worst {worst:.2e}")
        c.click(testid="btn-header-redo"); time.sleep(0.8)
        r = engine_param_values(GENES)
        worst = max(abs(r[i] - mutated[i]) for i in GENES)
        self.check("one redo brings it again", worst < 1e-6, f"worst {worst:.2e}")

        c.click(testid="btn-genome-frame-4"); time.sleep(0.3)
        st = c.control_state(["btn-genome-frame-4", "btn-genome-frame-1"])
        self.check("key frame 4 chosen to be shown", st["btn-genome-frame-4"]["on"] and not st["btn-genome-frame-1"]["on"], str(st))

        self.assertEqual(self.failed, [])


if __name__ == "__main__":
    unittest.main()
