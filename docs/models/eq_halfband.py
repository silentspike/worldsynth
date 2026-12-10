"""The half-band FIR of the master EQ (src/dsp/utilities/halfband_eq.zig), WP-483.

Run: python3 docs/models/eq_halfband.py [--table]   (numpy, scipy)

1. Why 95 taps: the way up to twice the rate and down again, its response at
   the base rate and what it lets through of the images, for equiripple
   filters (remez) and Kaiser windows of 47 to 127 taps. The voice's 47-tap
   Kaiser loses 2.1 dB at 20 kHz (44.1 kHz).
2. The taps of the Zig file: remez over 0 to 20 kHz and 24.1 to 44.1 kHz at
   88.2 kHz, the taps at an even distance from the middle set to 0, the
   middle to 0.5, the rest scaled to sum to 0.5. They are compared with the
   table in the Zig file; --table prints it anew.
"""
import re
import sys
from pathlib import Path

import numpy as np
from scipy.signal import freqz, remez

ZIG = Path(__file__).resolve().parents[2] / "src/dsp/utilities/halfband_eq.zig"


def half_band(h):
    """`h` made a half-band: every second tap 0, the middle 0.5, sum 1."""
    n = len(h)
    c = (n - 1) // 2
    h = np.array(h, dtype=float)
    d = np.arange(n) - c
    h[(d != 0) & (d % 2 == 0)] = 0.0
    h[c] = 0.5
    h[d != 0] *= 0.5 / (h.sum() - 0.5)
    return h


def equiripple(n):
    edge = 20000 / 88200
    return half_band(remez(n, [0, edge, 0.5 - edge, 0.5], [1, 0], fs=1.0))


def kaiser(n, beta):
    d = np.arange(n) - (n - 1) // 2
    return half_band(0.5 * np.sinc(d / 2) * np.kaiser(n, beta))


def report(name, h):
    print(f"{name}: {len(h)} taps, the way up and down {(len(h) - 1) // 2} samples late")
    for fs in (44100.0, 48000.0):
        f = np.array([10000, 16000, 18000, 19000, 20000.0])
        _, there = freqz(h, worN=np.pi * f / fs)
        _, image = freqz(h, worN=np.pi * np.linspace(fs - 20000, fs, 2000) / fs)
        up_down = "  ".join(f"{int(a / 1000)}k {20 * np.log10(abs(b) ** 2):+.4f}" for a, b in zip(f, there))
        print(f"   {int(fs)} Hz: {up_down} dB; images of 0 to 20 kHz {20 * np.log10(abs(image).max()):.1f} dB")


def main():
    taps = equiripple(95)[:48:2]
    if "--table" in sys.argv:
        print("\n".join(f"    {float(t)!r}," for t in taps))
        return 0
    report("the voice's Kaiser", kaiser(47, 8.0))
    for n in (63, 79, 95, 111, 127):
        report("equiripple", equiripple(n))
    table = ZIG.read_text().split("pub const TAPS = [_]f64{")[1].split("};")[0]
    in_zig = np.array([float(v) for v in re.findall(r"-?\d+\.\d+(?:e-?\d+)?", table)])
    off = np.abs(in_zig - taps).max() if len(in_zig) == len(taps) else np.inf
    print(f"the table of {ZIG.name}: {len(in_zig)} taps, off these by {off:.1e} at most")
    # remez is iterated: another scipy may end a last place apart.
    return 0 if off < 1e-9 else 1


if __name__ == "__main__":
    sys.exit(main())
