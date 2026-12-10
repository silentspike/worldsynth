"""Why the physical string is plucked with 1/k and not with white noise, WP-530.

Run: python3 docs/models/physical_pluck.py   (numpy, scipy)

The string of src/dsp/engines/physical.zig (a burst in the loop, the
two-point average, damping 0.9975) against a saw of the same pitch and RMS,
each as loud as its loudest 400 ms (ITU-R BS.1770 at 48 kHz), without a
filter and under a lowpass at 1 kHz as the init sound has. A white burst
puts its energy into partials the loop and the filter take away; one that
falls with 1/k, as the velocity of a plucked string does, keeps the saw's
balance: the gap under the lowpass goes from 12 to 13 dB to 0.6 to 2.4 dB.
"""
import numpy as np
from scipy.signal import butter, lfilter

FS = 48000
# The K-weighting of BS.1770 at 48 kHz: shelf, then high-pass.
SHELF = ([1.53512485958697, -2.69169618940638, 1.19839281085285], [1, -1.69065929318241, 0.73248077421585])
HIGHPASS = ([1.0, -2.0, 1.0], [1, -1.99004745483398, 0.99007225036621])


def loudest(x):
    """The loudest 400 ms, in LUFS."""
    y = lfilter(*HIGHPASS, lfilter(*SHELF, x))
    n, hop = int(0.4 * FS), int(0.1 * FS)
    power = max(np.mean(y[s:s + n] ** 2) for s in range(0, len(y) - n, hop))
    return -0.691 + 10 * np.log10(power + 1e-30)


def pluck(f0, tilted, rng, seconds=2.0):
    length = int(round(FS / f0))
    burst = rng.uniform(-1, 1, length)
    burst -= burst.mean()
    if tilted:
        spectrum = np.fft.rfft(burst)
        spectrum[0] = 0
        spectrum[1:] /= np.arange(1, len(spectrum))
        burst = np.fft.irfft(spectrum, length)
    # The first period at the RMS of a saw of amplitude 1.
    burst *= np.sqrt(1 / 3) / np.sqrt(np.mean(burst ** 2))
    n = int(seconds * FS)
    out = np.empty(n + length)
    out[:length] = burst
    for i in range(length, n + length):
        out[i] = 0.9975 * 0.5 * (out[i - length] + out[i - length - 1 if i > length else length - 1])
    return out[length:]


def main():
    rng = np.random.default_rng(1)
    lowpass = butter(2, 1000 / (FS / 2))
    for note in (36, 48, 60, 72):
        f0 = 440 * 2 ** ((note - 69) / 12)
        saw = 2 * ((np.arange(2 * FS) * f0 / FS) % 1) - 1
        line = f"key {note} ({f0:.0f} Hz), against the saw:"
        for name, tilted in (("white", False), ("1/k", True)):
            x = pluck(f0, tilted, rng)
            line += f"  {name} {loudest(x) - loudest(saw):+.1f} dB, under 1 kHz {loudest(lfilter(*lowpass, x)) - loudest(lfilter(*lowpass, saw)):+.1f} dB"
        print(line)


if __name__ == "__main__":
    main()
