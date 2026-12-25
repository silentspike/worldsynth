"""Timing analysis — jitter via bandpass + Hilbert instantaneous phase."""
import numpy as np


def measure_jitter(signal: np.ndarray, sr: int, expected_freq: float) -> dict:
    """Period-jitter via bandpass + Hilbert instantaneous phase.

    Bandpass around expected_freq BEFORE Hilbert — otherwise harmonics and
    saturation corrupt the phase estimate. ±40%: it was ±10%, and a tone that
    trembles at 300 Hz had its sidebands taken off and read as steady.
    """
    from scipy.signal import hilbert, butter, sosfilt

    # Narrowband bandpass around target frequency
    f_lo = max(20, expected_freq * 0.6)
    f_hi = min(sr / 2 - 1, expected_freq * 1.4)
    if f_lo >= f_hi:
        return {"jitter_us": 0, "error": "frequency out of range"}
    sos = butter(4, [f_lo, f_hi], btype='band', fs=sr, output='sos')
    filtered = sosfilt(sos, signal)

    # Hilbert → instantaneous phase → instantaneous frequency
    analytic = hilbert(filtered)
    inst_phase = np.unwrap(np.angle(analytic))
    inst_freq = np.diff(inst_phase) / (2 * np.pi) * sr

    # 100 ms off both ends: the bandpass settles at the start, and the
    # transform takes the recording for periodic and bends the phase where it
    # ends. With the end counted an ideal tone read 2 to 14 us.
    settle = int(sr * 0.1)
    stable = inst_freq[settle:-settle]
    if len(stable) < 100:
        return {"jitter_us": 0, "mean_freq": 0, "error": "insufficient data"}

    freq_jitter = float(np.std(stable))
    period_jitter_us = (freq_jitter / expected_freq**2) * 1e6

    return {
        "jitter_us": float(period_jitter_us),
        "mean_freq": float(np.mean(stable)),
        "freq_std_hz": freq_jitter,
    }


# A point of the stopband counts only if it stands this far above the noise of the path.
SLOPE_FLOOR_MARGIN_DB = 10.0


def measure_slope(signal: np.ndarray, sr: int, cutoff_hz: float, floor: np.ndarray | None = None) -> dict:
    """Filter slope in dB/octave via Welch PSD + polyfit.

    `floor` is a recording of the same path with nothing playing. The
    engine's own capture has no noise and needs none. The loop through the
    audio interface has: its converters set a floor about 55 dB below the
    passband of a voice of noise, and a slope of 24 dB an octave is under it
    two octaves on. Fitted through those points the slope came out at 19 dB
    an octave (15.7 once a voice was 9 dB lower, #444), which says where the
    floor of the loop is and nothing about the filter. With a floor given,
    the fit ends where the recording no longer stands SLOPE_FLOOR_MARGIN_DB
    above it, and takes third-octave points, so that the stretch that is left
    still holds enough of them.
    """
    from .spectrum import welch_psd
    freqs, psd = welch_psd(signal, sr, nperseg=4096)
    psd_db = 10 * np.log10(psd + 1e-30)
    floor_db = None
    if floor is not None and len(floor) >= 4096:
        _, floor_psd = welch_psd(np.asarray(floor, dtype=np.float64), sr, nperseg=4096)
        floor_db = 10 * np.log10(floor_psd + 1e-30)

    # Sample points ABOVE cutoff (start 1 octave above to skip transition band)
    octave_freqs = []
    octave_levels = []
    below_floor = 0
    step = 2.0 if floor_db is None else 2.0 ** (1.0 / 3.0)
    f = cutoff_hz * 2  # Start 1 octave above cutoff where rolloff is stable
    while f < sr / 2:
        idx = np.argmin(np.abs(freqs - f))
        if idx < len(psd_db):
            if floor_db is not None:
                # The floor around the point, not at one bin of it: a single recording of noise is ragged.
                near = floor_db[max(0, idx - 8): idx + 9]
                if psd_db[idx] < float(np.median(near)) + SLOPE_FLOOR_MARGIN_DB:
                    # From here on the recording shows the path.
                    below_floor = 1
                    break
            octave_freqs.append(np.log2(f))
            octave_levels.append(psd_db[idx])
        f *= step

    if len(octave_freqs) < 2:
        return {"slope_db_oct": 0, "fit_r2": 0, "points": len(octave_freqs), "ended_at_floor": bool(below_floor)}

    # Linear fit on log2(freq) vs dB
    coeffs = np.polyfit(octave_freqs, octave_levels, 1)
    slope = float(coeffs[0])

    # R² goodness of fit
    predicted = np.polyval(coeffs, octave_freqs)
    ss_res = np.sum((np.array(octave_levels) - predicted) ** 2)
    ss_tot = np.sum((np.array(octave_levels) - np.mean(octave_levels)) ** 2)
    r2 = 1 - ss_res / ss_tot if ss_tot > 0 else 0

    return {
        "slope_db_oct": slope,
        "fit_r2": float(r2),
        "octave_levels": octave_levels,
        "points": len(octave_freqs),
        "ended_at_floor": bool(below_floor),
    }


def measure_cutoff_freq(signal: np.ndarray, sr: int, ref_signal: np.ndarray | None = None) -> float:
    """Find -3dB cutoff point from LP filter output spectrum.

    Two modes:
    1. Direct (ref_signal=None): Find -3dB drop from passband level.
       Uses smoothed PSD with running average to avoid false crossings.
    2. Transfer function (ref_signal given): Compare filtered/unfiltered.
       Much more accurate, especially for non-flat input signals.
    """
    from .spectrum import welch_psd

    freqs, psd = welch_psd(signal, sr, nperseg=8192)
    psd_db = 10 * np.log10(psd + 1e-30)

    if ref_signal is not None:
        # Transfer function mode: filtered / reference
        _, psd_ref = welch_psd(ref_signal, sr, nperseg=8192)
        psd_db = psd_db - 10 * np.log10(psd_ref + 1e-30)

    # Smooth PSD with running median (window=15 bins ≈ 85Hz) to avoid
    # false crossings from FFT noise and discrete harmonics
    from scipy.ndimage import median_filter
    smooth_db = median_filter(psd_db, size=15)

    bin_50 = max(2, int(50 * len(freqs) * 2 / sr))
    if ref_signal is not None:
        # The transfer function's passband: its mean power from 20 to 80 Hz,
        # far under any cutoff measured. From 50 to 300 Hz, as before, it
        # took in the slope itself: at 500 Hz and no resonance the -3 dB
        # point lies at 322 Hz, and the measurement read 380 (#538, A6).
        lo = max(1, int(20 * len(freqs) * 2 / sr))
        hi = max(lo + 3, int(80 * len(freqs) * 2 / sr))
        passband_level = float(10 * np.log10(np.mean(10 ** (psd_db[lo:hi] / 10))))
    else:
        # Passband level = median of smoothed bins 50-300Hz
        # Using 50Hz floor avoids DC artifacts, 300Hz ceiling keeps us in passband
        bin_300 = max(bin_50 + 5, int(300 * len(freqs) * 2 / sr))
        passband_level = float(np.median(smooth_db[bin_50:bin_300]))
    target = passband_level - 3.0

    # Search from 100Hz upward to avoid false crossings at very low frequencies
    bin_100 = max(bin_50, int(100 * len(freqs) * 2 / sr))
    for i in range(bin_100, len(smooth_db) - 1):
        if smooth_db[i] <= target and smooth_db[i - 1] > target:
            if smooth_db[i] != smooth_db[i - 1]:
                frac = (target - smooth_db[i - 1]) / (smooth_db[i] - smooth_db[i - 1])
                return float(freqs[i - 1] + frac * (freqs[i] - freqs[i - 1]))
            return float(freqs[i])
    return 0.0


def svf_lowpass_minus3db_hz(cutoff: float, resonance: float, sr: int) -> float:
    """Where the engine's SVF low-pass is 3 dB down (resonance up to where its
    damping stays linear, src/dsp/filter.zig): |H|^2 = 1 / ((1 - x^2)^2 +
    k^2 x^2) with k = 2 - 2 r is 1/2 at x^2 = (2 - k^2 + sqrt((k^2 - 2)^2 + 4)) / 2,
    and the bilinear transform maps x back through the prewarp."""
    k = 2.0 - 2.0 * max(0.0, min(1.0, resonance))
    x = np.sqrt((2.0 - k * k + np.sqrt((k * k - 2.0) ** 2 + 4.0)) / 2.0)
    return float(sr / np.pi * np.arctan(x * np.tan(np.pi * cutoff / sr)))


# Two takes of noise carry the same noise where their coherence is at least this.
# What is not common is chance in the fitted cutoff: two independent takes of
# 1.4 s spread it by 4.5 % at 500 Hz, and the spread goes with the root of what
# is not common, so at 0.99 it is 0.45 %, four times that within the 2 % of a 10.
SAME_NOISE = 0.99


def same_noise(signal: np.ndarray, ref_signal: np.ndarray, sr: int, up_to_hz: float) -> tuple[np.ndarray, np.ndarray, float]:
    """Two takes of noise laid over each other, and how much of it is the same.

    Returns the part both have, sample on sample (a take begins at another
    place in every run), and the median coherence from 40 Hz to `up_to_hz`,
    the band that passes: 1 for the same noise through two linear filters,
    about one over the number of frames for two noises. 0 for silence.
    """
    from scipy.signal import correlate, csd, welch

    a, b = np.asarray(signal, dtype=np.float64), np.asarray(ref_signal, dtype=np.float64)
    if min(len(a), len(b)) < 8192 or not a.any() or not b.any():
        return signal, ref_signal, 0.0
    lag = int(np.argmax(np.abs(correlate(a, b, method="fft")))) - (len(b) - 1)
    a, b = a[max(0, lag):], b[max(0, -lag):]
    size = min(len(a), len(b))
    a, b = a[:size], b[:size]
    if size < 4 * 4096:
        return a, b, 0.0
    freqs, cross = csd(a, b, sr, nperseg=4096)
    power = welch(a, sr, nperseg=4096)[1] * welch(b, sr, nperseg=4096)[1]
    band = (freqs >= 40.0) & (freqs <= up_to_hz)
    return a, b, float(np.median(np.abs(cross[band]) ** 2 / (power[band] + 1e-60)))


def fit_svf_lowpass(signal: np.ndarray, sr: int, ref_signal: np.ndarray, resonance: float = 0.0,
                    ref_cutoff_hz: float | None = None) -> dict:
    """The cutoff of an SVF low-pass, fitted to its whole transfer function.

    `signal` is noise through the filter, `ref_signal` noise through the open
    one: two runs of noise, whose ratio scatters by about 2 dB a bin. One
    crossing of -3 dB in it was chance, several percent off however much it
    was smoothed (#538, A6). Here the filter's own magnitude (bilinear,
    prewarped, k = 2 - 2 r) is fitted over every bin from 20 Hz to where it is
    30 dB down, with a free offset for the level, by the cutoff alone.
    `ref_cutoff_hz`: the reference went through the same filter set that
    high (an open SVF at 20 kHz is 6 dB down at 20 kHz), and the ratio of the
    two is fitted; taken as flat, it put a cutoff at 8 kHz 11 % high.
    Returns the fitted cutoff, its -3 dB point and the rms of what is left.
    """
    from .spectrum import welch_psd

    freqs, psd = welch_psd(signal, sr, nperseg=8192)
    _, psd_ref = welch_psd(ref_signal, sr, nperseg=8192)
    tf_db = 10 * np.log10((psd + 1e-30) / (psd_ref + 1e-30))
    k = 2.0 - 2.0 * max(0.0, min(1.0, resonance))
    tan_f = np.tan(np.pi * np.minimum(freqs, 0.499 * sr) / sr)

    def lowpass_db(cutoff: float) -> np.ndarray:
        x2 = (tan_f / np.tan(np.pi * min(cutoff, 0.499 * sr) / sr)) ** 2
        return -10 * np.log10((1 - x2) ** 2 + k * k * x2)

    reference_db = lowpass_db(ref_cutoff_hz) if ref_cutoff_hz else 0.0

    def model_db(cutoff: float) -> np.ndarray:
        return lowpass_db(cutoff) - reference_db

    def cost(cutoff: float) -> tuple[float, float]:
        m = model_db(cutoff)
        use = (freqs >= 20.0) & (m > -30.0)
        if use.sum() < 10:
            return float("inf"), 0.0
        r = tf_db[use] - m[use]
        offset = float(np.mean(r))
        return float(np.sqrt(np.mean((r - offset) ** 2))), offset

    grid = np.geomspace(30.0, 0.45 * sr, 240)
    costs = [cost(c)[0] for c in grid]
    i = int(np.argmin(costs))
    lo, hi = grid[max(0, i - 1)], grid[min(len(grid) - 1, i + 1)]
    for _ in range(40):  # golden section on log frequency
        a = np.exp(np.log(lo) + 0.382 * (np.log(hi) - np.log(lo)))
        b = np.exp(np.log(lo) + 0.618 * (np.log(hi) - np.log(lo)))
        if cost(a)[0] < cost(b)[0]:
            hi = b
        else:
            lo = a
    best = float(np.sqrt(lo * hi))
    residual, offset = cost(best)
    return {"cutoff_hz": best, "minus3db_hz": svf_lowpass_minus3db_hz(best, resonance, sr),
            "residual_db": residual, "offset_db": offset}
