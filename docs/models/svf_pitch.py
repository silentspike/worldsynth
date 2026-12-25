"""The pitch and the level of the voice's SVF sounding by itself (src/dsp/filter.zig, `solve`).

Its damping grows with the level, k + nl*v1^2. Read from the state (v1 half a sample late) it has a part in quadrature with
the band-pass and turns the pitch by nl*A^2/8*sin(w), a share of the cutoff; solved for the same sample it does not. One
step of Newton's from the band-pass without the damping is as good as the solution.

Run: python docs/models/svf_pitch.py
"""
import math

K, A = -0.05, 0.5
NL = -4.0 * K / (3.0 * A * A)


def sing(how, hz, rate, seconds=1.5):
    g = math.tan(math.pi * hz / rate)
    d, b = 1.0 + g * (g + K), g * NL
    z1, z2, before, first, last, rises, peak = A, 0.0, 0.0, None, 0.0, 0, 0.0
    for n in range(int(seconds * rate)):
        free = z1 - g * z2
        if how == "state":
            v = free / (d + b * z1 * z1)
        else:
            v = free / d
            for _ in range(1 if how == "one step" else 30):
                v = (free + 2.0 * b * v ** 3) / (d + 3.0 * b * v * v)
        low = z2 + g * v
        z1, z2 = 2.0 * v - z1, 2.0 * low - z2
        if n > 0.5 * seconds * rate:
            peak = max(peak, abs(low))
            if before < 0.0 <= low:
                last = n - 1 + before / (before - low)
                if first is None:
                    first = last
                else:
                    rises += 1
        before = low
    return 1200.0 * math.log2(rises * rate / (last - first) / hz), peak


if __name__ == "__main__":
    print("cutoff  rate   state                one step             to the end           nl*A^2/8*sin(w)")
    for rate in (44100.0, 96000.0):
        for hz in (440.0, 1760.0, 7040.0):
            row = ["%+8.3f ct %.3f" % sing(how, hz, rate) for how in ("state", "one step", "to the end")]
            late = 1200.0 * math.log2(1.0 + NL * A * A / 8.0 * math.sin(2.0 * math.pi * hz / rate))
            print("%6.0f %6.0f %s %+8.3f ct" % (hz, rate, "   ".join(row), late))
