#!/usr/bin/env python3
"""The EQ of the surface stands where the engine filters, and sends what the engine takes.

The engine's classic EQ has eight bands at fixed frequencies and one parameter
for each, its gain (88 to 95); the analog one a frequency and a Q for each as
well (#483). The surface drew its points at other frequencies and sent the
frequency of a dragged point to 80 plus the band: the distortion mode, the
reverb type and four parameters of the delay.

Run: python3 -m unittest test_eq_bands -v
"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).parent
ENGINE = (ROOT / "src/dsp/effects/eq.zig").read_text()
PARAMS = (ROOT / "src/engine/param.zig").read_text()
SURFACE = (ROOT / "ui/src/lib/components/EqEditor.svelte").read_text()
SURFACE_EQ = (ROOT / "ui/src/lib/utils/eq.ts").read_text()


def numbers(text: str) -> list[float]:
    return [float(value) for value in re.findall(r"[\d.]+", text)]


class EqBands(unittest.TestCase):
    def test_the_points_stand_at_the_frequencies_of_the_engine(self):
        engine = numbers(re.search(r"pub const BAND_FREQS = \[NUM_BANDS\]f32\{([^}]*)\}", ENGINE).group(1))
        surface = numbers(re.search(r"const EQ_BAND_FREQS: readonly number\[\] = \[([^\]]*)\]", SURFACE_EQ).group(1))
        self.assertEqual(len(engine), 8)
        self.assertEqual(surface, engine)

    def test_the_gains_are_where_the_surface_sends_them(self):
        # The surface names the first band and counts on from it.
        self.assertRegex(SURFACE, r"const GAIN_PARAM = P\.eq_band_0_gain;")
        first = int(re.search(r"eq_band_0_gain = (\d+),", PARAMS).group(1))
        for band in range(8):
            self.assertRegex(PARAMS, rf"eq_band_{band}_gain = {first + band},")

    def test_a_point_sends_its_gain_frequency_and_q_and_nothing_else(self):
        # Each of the three goes through one function that names its own
        # parameter; the rest of what the editor sends are the three switches.
        sent = re.findall(r"paramStore\.send\(([^,]+),", SURFACE)
        self.assertEqual(sorted(set(sent)), sorted(["GAIN_PARAM + b", "EQ_FREQ_PARAMS[b]", "EQ_Q_PARAMS[b]",
                                                    "EQ_DESIGN_PARAM", "EQ_LOW_SHELF_PARAM", "EQ_HIGH_SHELF_PARAM"]))
        for own in ("GAIN_PARAM + b", "EQ_FREQ_PARAMS[b]", "EQ_Q_PARAMS[b]"):
            self.assertEqual(sent.count(own), 1, own)
        self.assertNotIn("sendDiscrete", SURFACE)

    def test_frequency_and_q_of_a_band_are_the_engine_s_own(self):
        for name, what in (("EQ_FREQ_PARAMS", "freq"), ("EQ_Q_PARAMS", "q")):
            listed = re.search(rf"const {name}[^=]*= \[([^\]]*)\]", SURFACE).group(1)
            self.assertEqual(re.findall(r"P\.(\w+)", listed), [f"eq_band_{band}_{what}" for band in range(8)])


class EqLine(unittest.TestCase):
    """The line the surface draws is the bell the engine is matched to."""

    def test_the_q_is_the_q_of_the_engine(self):
        engine = re.search(r"pub const BAND_Q: f64 = ([\d.]+) / ([\d.]+);", ENGINE)
        surface = re.search(r"export const EQ_Q = ([\d.]+) / ([\d.]+);", SURFACE_EQ)
        self.assertEqual(float(engine.group(1)) / float(engine.group(2)), float(surface.group(1)) / float(surface.group(2)))

    def test_the_line_is_the_sum_of_the_bells(self):
        import json
        import shutil
        import subprocess

        from audio_ears.suites.eq import analog_bell_db

        if shutil.which("node") is None:
            self.skipTest("node is not installed")
        gains = [12.0, -3.5, 0.0, 6.0, -12.0, 9.0, 0.0, 12.0]
        freqs = [20.0, 61.7, 250.0, 1000.0, 4186.0, 9000.0, 12000.0, 16744.0, 20000.0]
        script = (
            "import('./ui/src/lib/utils/eq.ts').then((eq) => console.log(JSON.stringify("
            f"{json.dumps(freqs)}.map((f) => eq.responseDb(f, {json.dumps(gains)})))))"
        )
        run = subprocess.run(["node", "--no-warnings", "-e", script], cwd=ROOT, capture_output=True, text=True, timeout=60)
        self.assertEqual(run.returncode, 0, run.stderr)
        drawn = json.loads(run.stdout)
        bands = numbers(re.search(r"pub const BAND_FREQS = \[NUM_BANDS\]f32\{([^}]*)\}", ENGINE).group(1))
        for freq, value in zip(freqs, drawn):
            should = sum(analog_bell_db(freq, band_hz, gain_db) for band_hz, gain_db in zip(bands, gains) if gain_db != 0.0)
            self.assertAlmostEqual(value, should, places=9)


if __name__ == "__main__":
    unittest.main()
