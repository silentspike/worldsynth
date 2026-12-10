#!/usr/bin/env python3
"""The spectrum shows a sine at its frequency at the engine's rate (#539 A7, UI side).

test_ui_spectrum_frame reads the engine's metering frame; this one reads the
UI's mapping of that frame (ui/src/lib/utils/spectrum.ts, used by
Spectrum.svelte): which FFT bins a display point shows. Before #539 the UI
took 44100 Hz for every engine, and a peak of a 48 kHz engine sat 147 cents
low. Node imports the TypeScript module; no window, no engine.

Run: python3 -m unittest test_spectrum_bins -v
"""
import json
import os
import pathlib
import subprocess
import unittest

from ui_bundle import node

HERE = pathlib.Path(__file__).resolve().parent
SPECTRUM_TS = os.environ.get("WORLDSYNTH_SPECTRUM_TS") or str(HERE / "ui/src/lib/utils/spectrum.ts")
FFT_SIZE = 1024  # the engine's FFT: 512 bins from 0 to Nyquist


def mapping(rate: int) -> dict:
    """The display point nearest 880 Hz and the bins it shows, at `rate`."""
    js = (
        "import('" + SPECTRUM_TS + "').then(({displayFreqs, computeBinRanges}) => {"
        f"const ranges = computeBinRanges({rate});"
        "let best = 0; for (let i = 1; i < displayFreqs.length; i++)"
        " if (Math.abs(displayFreqs[i] - 880) < Math.abs(displayFreqs[best] - 880)) best = i;"
        "console.log(JSON.stringify({point: best, freq: displayFreqs[best], bins: ranges[best]}));});"
    )
    out = subprocess.run([node(), "--input-type=module", "-e", js], capture_output=True, text=True, check=True, timeout=60)
    return json.loads(out.stdout)


class SpectrumBins(unittest.TestCase):
    def test_880_hz_is_shown_where_the_engine_puts_it_at_each_rate(self):
        for rate in (44100, 48000, 96000):
            with self.subTest(rate=rate):
                m = mapping(rate)
                engine_bin = 880.0 * FFT_SIZE / rate  # 20.43, 18.77, 9.39
                low, high = m["bins"]
                self.assertLessEqual(low, engine_bin, f"{rate} Hz: point {m['point']} ({m['freq']:.1f} Hz) shows bins {low}..{high}, 880 Hz is bin {engine_bin:.2f}")
                self.assertGreaterEqual(high, engine_bin, f"{rate} Hz: point {m['point']} ({m['freq']:.1f} Hz) shows bins {low}..{high}, 880 Hz is bin {engine_bin:.2f}")


if __name__ == "__main__":
    unittest.main()
