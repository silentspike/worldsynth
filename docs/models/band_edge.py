"""The low-pass of src/dsp/utilities/band_edge.zig: it runs at twice the sample rate and is closed at half of it.

An elliptic low-pass of odd order is half the sum of two all-passes; its poles, in the order of their angle, go to the one and the other in turn. This
prints the sections and checks the sum against the filter it came from.

Run: python docs/models/band_edge.py (numpy, scipy)"""
import numpy as np
from scipy import signal

DESIGNS = {"DEEP": (0.008, 99.5), "FLAT": (0.001, 90.0)}  # ripple and stop band in dB
ORDER, (RIPPLE_DB, STOP_DB), PASS = 13, DESIGNS["DEEP"], 20000.0 / 44100.0  # PASS: share of the sample rate, the filter runs at twice that


def sections(order=ORDER, ripple=RIPPLE_DB, stop=STOP_DB, edge=PASS):
    """(branch with the real pole, the other one), each a list of (c1, c2) of (c2 + c1/z + 1/z^2)/(1 + c1/z + c2/z^2); and the real pole."""
    _, poles, _ = signal.ellip(order, ripple, stop, edge, output="zpk")
    real = [p.real for p in poles if abs(p.imag) < 1e-9]
    pairs = sorted((p for p in poles if p.imag > 1e-9), key=np.angle)
    as_section = lambda p: (-2 * p.real, abs(p) ** 2)
    return [as_section(p) for p in pairs[1::2]], [as_section(p) for p in pairs[0::2]], real[0]


def response(w, branches):
    a, b, real = branches
    z = np.exp(-1j * w)
    chain = lambda cs: np.prod([(c2 + c1 * z + z * z) / (1 + c1 * z + c2 * z * z) for c1, c2 in cs], axis=0)
    return 0.5 * (chain(a) * (z - real) / (1 - real * z) + chain(b))


def report(**design):
    branches = sections(**design)
    w = np.linspace(1e-4, np.pi, 1 << 16)
    h = response(w, branches)
    share = w / np.pi  # of the sample rate below (half of it: 0.5)
    level = 20 * np.log10(np.abs(h) + 1e-30)
    delay = -np.diff(np.unwrap(np.angle(h))) / np.diff(w) / 2
    stop = design.get("stop", STOP_DB)
    slowest = max(np.sqrt(c2) for c1, c2 in branches[0] + branches[1])
    at = lambda f: np.interp(f, share[1:], delay)
    return branches, (
        f"order {design.get('order', ORDER)}, {design.get('ripple', RIPPLE_DB)} dB, {stop} dB: to {design.get('edge', PASS):.4f} of the rate within {-level[share <= design.get('edge', PASS)].min():.5f} dB, "
        f"{stop - .5:.1f} dB down from {share[level > -stop + .5].max():.4f}; late by {at(1 / 48):.3f} samples at 1 kHz, {at(10 / 48):.3f} at 10, {at(18 / 48):.3f} at 18; slowest pole {slowest:.5f}"
    )


if __name__ == "__main__":
    for order in (11, 13, 15):
        for ripple in (0.008, 0.001):
            for stop in (80.0, 90.0, 99.5):
                print(report(order=order, ripple=ripple, stop=stop)[1])
    for name, (ripple, stop) in DESIGNS.items():
        (a, b, real), line = report(ripple=ripple, stop=stop)
        print(f"\n{name}: {line}")
        # The same filter from scipy: level at 200 places.
        w = np.linspace(0.01, 3.13, 200)
        _, sos = signal.sosfreqz(signal.ellip(ORDER, ripple, stop, PASS, output="sos"), worN=w)
        print(f"off scipy's by {np.abs(np.abs(response(w, (a, b, real))) - np.abs(sos)).max():.1e}")
        for (a1, a2), (b1, b2) in zip(a, b):
            print(f"    .{{ .{{ {a1:.16f}, {b1:.16f} }}, .{{ {a2:.16f}, {b2:.16f} }} }},")
        print(f"real pole {real:.16f}")
