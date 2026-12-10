"""The TB-303 diode ladder of src/dsp/diode_filter.zig, as a model.

Run: python3 docs/models/diode_ladder.py   (numpy)

1. The nodes: four RC nodes, each coupled to both neighbours through a diode
   pair, the top capacitor half the others' (Stinchcombe, "Diode ladder
   filters", timstinchcombe.co.uk). With unit R and C the nodes'
   characteristic polynomial is s^4 + 8 s^3 + 20 s^2 + 16 s + 2; normalised
   (s -> s * 2^(1/4)) it is Stinchcombe's s^4 + 6.727 s^3 + 14.142 s^2 +
   9.514 s + 1. With the halved capacitor at the input instead, or all
   equal, it is not (both printed below).
2. The loop: H = G / (1 + k G) rings where the phase is -180 degrees, at
   sqrt(2) (units of 1/RC), at k = 17 (four equal uncoupled stages: 4).
3. Why 1-Dispatch and 4-ResoChar measure at half the drive (every type is
   clean at the drive's rest): linear, the diode
   ladder and the ladder (four equal poles, k up to 4.2) differ by 1.0 to
   1.5 dB in the levels of a saw's partials (C4 through 1 kHz, the overall
   level taken out), the SVF and the Sallen-Key (two poles, damping 2 - 2r
   and 2 - 1.7r) by less; the test asks 2 dB. What sets them apart is the
   curve of each, which the drive brings out.
"""
import numpy as np

A = np.array([[-2, 1, 0, 0], [1, -2, 1, 0], [0, 1, -2, 1], [0, 0, 2, -2]], float)


def normalised(poly):
    w = poly[-1] ** 0.25
    return poly / np.array([w ** i for i in range(len(poly))])


def nodes(caps):
    c1, c2, c3, c4 = caps
    m = np.array([[-2 / c1, 1 / c1, 0, 0], [1 / c2, -2 / c2, 1 / c2, 0],
                  [0, 1 / c3, -2 / c3, 1 / c3], [0, 0, 1 / c4, -1 / c4]])
    return normalised(np.poly(m))


def main():
    print("Stinchcombe (TB-303):     ", np.round([1, 2 ** (11 / 4), 10 * np.sqrt(2), 2 ** (13 / 4), 1], 3))
    print("half capacitor on top:    ", np.round(nodes((1, 1, 1, 0.5)), 3))
    print("half capacitor at input:  ", np.round(nodes((0.5, 1, 1, 1)), 3))
    print("all equal:                ", np.round(nodes((1, 1, 1, 1)), 3))
    p = np.poly1d(np.poly(A))
    w = np.logspace(-3, 2, 400001)
    g = np.poly(A)[-1] / p(1j * w)
    i = np.argmin(abs(np.unwrap(np.angle(g)) + np.pi))
    print("phase -180 degrees at w = %.4f (sqrt 2 = %.4f), k to ring = %.3f" % (w[i], np.sqrt(2), 1 / abs(g[i])))
    # 3. partials of a saw at C4 through 1 kHz, the resonance on the cutoff
    f0, fc = 261.63, 1000.0
    n = np.arange(1, int(16000 / f0))
    s = 1j * n * f0 / fc

    def diode(s, r):
        k = 17.0 * 1.05 * r
        g = np.poly(A)[-1] / p(s * np.sqrt(2))
        return g / (1 + k * g)

    def ladder(s, r):
        return 1 / ((1 + s) ** 4 + 4.2 * r)

    def two_pole(s, k):
        return 1 / (s * s + k * s + 1)

    def apart(a, b):
        da, db = 20 * np.log10(abs(a) / n), 20 * np.log10(abs(b) / n)
        keep = (da > -60) | (db > -60)
        d = (da - db)[keep]
        d -= d.mean()
        return np.sqrt(np.mean(d ** 2))

    for r in (0.0, 0.3, 0.5, 0.7):
        print("resonance %.1f: diode against ladder %.2f dB, SVF against Sallen-Key %.2f dB (the test: 2 dB)"
              % (r, apart(diode(s, r), ladder(s, r)), apart(two_pole(s, 2 - 2 * r), two_pole(s, 2 - 1.7 * r))))


if __name__ == "__main__":
    main()
