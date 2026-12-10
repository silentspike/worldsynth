"""The SVF's drive: why a gain inside the loop whistled, and what it did to the cutoff.

The SVF with drive used to take the error v0 - z2 times G = 1 + 3 drive
through a tanh into a loop whose coefficients were solved for a gain of 1.
At a small level that is a linear loop with the gain G. This prints

1. from which cutoff on the largest eigenvalue of that loop is over 1, so that
   it sings by itself (measured in the engine: -14 dBFS and 11 kHz with the
   input silent, drive 1, resonance 0.9, cutoff 12 kHz);
2. the same for the loop without the gain: never;
3. where the resonance's peak stands against the cutoff's knob.

python docs/models/svf_drive.py      (numpy)
"""
import numpy as np


def loop(cutoff, resonance, gain, rate):
    """State matrix, input and output of the low-pass, the error times `gain`."""
    g = np.tan(np.pi * cutoff / rate)
    k = 2.0 - 2.0 * resonance
    a1 = 1.0 / (1.0 + g * (g + k))
    a2 = g * a1
    a3 = g * a2
    a = np.array([[2 * a1 - 1, -2 * a2 * gain], [2 * a2, 1 - 2 * a3 * gain]])
    return a, np.array([2 * a2 * gain, 2 * a3 * gain]), np.array([a2, 1 - a3 * gain]), a3 * gain


def radius(*args):
    return np.abs(np.linalg.eigvals(loop(*args)[0])).max()


def unstable_from(resonance, gain, rate):
    for cutoff in np.geomspace(20.0, 20000.0, 2000):
        if radius(cutoff, resonance, gain, rate) > 1.0 + 1e-9:
            return cutoff
    return None


def peak(cutoff, resonance, gain, rate):
    f = np.geomspace(50.0, 0.48 * rate, 4000)
    a, b, c, d = loop(cutoff, resonance, gain, rate)
    z = np.exp(2j * np.pi * f / rate)
    h = np.array([abs(c @ np.linalg.solve(x * np.eye(2) - a, b) + d) for x in z])
    i = h.argmax()
    return f[i], 20.0 * np.log10(h[i] / h[0])


if __name__ == "__main__":
    print("1. The gain in the loop: unstable from this cutoff on (Hz)")
    for rate in (44100.0, 48000.0, 96000.0):
        for resonance in (0.0, 0.5, 0.9):
            row = [unstable_from(resonance, 1.0 + 3.0 * drive, rate) for drive in (0.1, 0.25, 0.5, 1.0)]
            print(f"   {rate:6.0f} Hz, resonance {resonance:.1f}, drive 0.1/0.25/0.5/1: " + " ".join("never" if v is None else f"{v:.0f}" for v in row))
    worst = max(radius(c, r, 1.0, rate) for rate in (44100.0, 48000.0, 96000.0) for r in np.linspace(0.0, 0.99, 34) for c in np.geomspace(20.0, 20000.0, 60))
    print(f"2. Without it: largest eigenvalue {worst:.6f}")
    print("3. The resonance's peak at a small level, resonance 0.7, cutoff 1 kHz, 44.1 kHz")
    for drive in (0.0, 0.25, 0.5, 1.0):
        f, db = peak(1000.0, 0.7, 1.0 + 3.0 * drive, 44100.0)
        print(f"   drive {drive:.2f}: {f:5.0f} Hz, {db:+.1f} dB (the drive in front of the filter: as at 0)")
