"""Distortion analysis — THD, IMD, aliasing, SFDR."""
import numpy as np
from .spectrum import flattop_fft


def measure_thd(signal: np.ndarray, sr: int, expected_freq: float = None) -> dict:
    """Measure THD, THD+N, SNR, SINAD, SFDR, ENOB."""
    from scipy.signal.windows import flattop
    n = len(signal)
    win = flattop(n)
    fft_vals = np.fft.rfft(signal * win)
    magnitude = np.abs(fft_vals) * 2 / np.sum(win)
    freqs = np.fft.rfftfreq(n, 1.0 / sr)

    # Find fundamental
    min_bin = max(1, int(30 * n / sr))
    max_bin = min(len(magnitude) - 1, int(20000 * n / sr))
    fund_bin = min_bin + np.argmax(magnitude[min_bin:max_bin])
    fund_amp = magnitude[fund_bin]
    fund_freq = freqs[fund_bin]

    if expected_freq and abs(fund_freq - expected_freq) > expected_freq * 0.1:
        fund_bin = int(expected_freq * n / sr)
        fund_amp = magnitude[fund_bin]
        fund_freq = freqs[fund_bin]

    if fund_amp < 1e-20:
        return {"thd_pct": 0, "thd_db": -200, "snr_db": -200, "fund_freq": 0}

    # Harmonics
    harm_power = 0
    harmonics = []
    for h in range(2, 51):
        hbin = int(fund_freq * h * n / sr)
        if hbin >= len(magnitude):
            break
        w = 3  # ±3 bins window
        lo, hi = max(0, hbin - w), min(len(magnitude), hbin + w + 1)
        hamp = np.max(magnitude[lo:hi])
        harm_power += hamp ** 2
        harmonics.append({"harmonic": h, "freq": float(fund_freq * h), "amplitude": float(hamp)})

    thd = np.sqrt(harm_power) / fund_amp
    thd_pct = thd * 100
    thd_db = 20 * np.log10(thd) if thd > 1e-20 else -200

    # Noise: the bins outside the main lobes of the fundamental and its
    # harmonics. The flat-top window's main lobe is about ±5 bins wide; with
    # only the peak bin taken out, the rest of the fundamental's lobe counted
    # as noise and a pure sine read SNR -4.4 dB (#538, A16). The bins taken
    # out are made up for by the mean of the others, and the sum is turned
    # into a power with the window's noise bandwidth.
    lobe = 6
    noise_bins = np.ones(len(magnitude), dtype=bool)
    noise_bins[:min_bin] = False
    for centre in [fund_bin] + [int(round(fund_freq * h * n / sr)) for h in range(2, 51)]:
        if centre - lobe >= len(magnitude):
            break
        noise_bins[max(0, centre - lobe):min(len(magnitude), centre + lobe + 1)] = False
    considered = len(magnitude) - min_bin
    enbw = n * float(np.sum(win ** 2)) / float(np.sum(win)) ** 2
    if noise_bins.any():
        noise_sum = float(np.sum(magnitude[noise_bins] ** 2)) * considered / int(noise_bins.sum())
    else:
        noise_sum = 0.0
    noise_power = max(noise_sum / (2.0 * enbw), 1e-40)  # the noise's variance
    signal_power = fund_amp ** 2 / 2.0
    snr_db = 10 * np.log10(signal_power / noise_power)
    sinad_db = 10 * np.log10(signal_power / (harm_power / 2.0 + noise_power))

    # SFDR
    all_spurs = magnitude.copy()
    w = 5
    lo_f, hi_f = max(0, fund_bin - w), min(len(all_spurs), fund_bin + w + 1)
    all_spurs[lo_f:hi_f] = 0
    sfdr_db = 20 * np.log10(fund_amp / (np.max(all_spurs) + 1e-30))

    enob = (sinad_db - 1.76) / 6.02

    return {
        "thd_pct": float(thd_pct),
        "thd_db": float(thd_db),
        "snr_db": float(snr_db),
        "sinad_db": float(sinad_db),
        "sfdr_db": float(sfdr_db),
        "enob": float(enob),
        "fund_freq": float(fund_freq),
        "fund_amp": float(fund_amp),
        "harmonics": harmonics[:10],
    }


def measure_aliasing(signal: np.ndarray, sr: int, expected_freq: float = None) -> dict:
    """Measure aliasing rejection ratio — energy at fold-back frequencies."""
    freqs, magnitude = flattop_fft(signal, sr)
    mag_db = 20 * np.log10(magnitude + 1e-30)
    nyquist = sr / 2

    if expected_freq is None:
        min_bin = max(1, int(30 * len(magnitude) * 2 / sr))
        expected_freq = freqs[min_bin + np.argmax(mag_db[min_bin:])]

    fund_db = np.max(mag_db)

    # Every harmonic above Nyquist folds back to its distance from the
    # nearest multiple of the rate. Looked at up to four times Nyquist (at
    # most 400 harmonics): with the harmonics 2 to 29 only, and the first fold
    # only, nothing was looked at below 828 Hz and a naive saw on C5 read as
    # clean as a band-limited one (#538, A4). A fold that lands on a harmonic
    # of the tone is not told apart from it and is passed over.
    bin_hz = freqs[1] - freqs[0] if len(freqs) > 1 else 1.0
    guard_hz = max(9.0 * bin_hz, 2.0)  # the flat top's lobe (±5 bins) and the window read (±3)
    h_max = int(min(400, max(30, 4.0 * nyquist / expected_freq)))
    alias_peaks = []
    for h in range(2, h_max + 1):
        hf = expected_freq * h
        if hf < nyquist:
            continue
        alias_f = hf % sr
        if alias_f > nyquist:
            alias_f = sr - alias_f
        if alias_f < 20 or alias_f > nyquist - 20:
            continue
        nearest = round(alias_f / expected_freq) * expected_freq
        if nearest > 0 and abs(alias_f - nearest) < guard_hz:
            continue
        abin = int(round(alias_f / bin_hz))
        if 0 < abin < len(mag_db):
            w = 3
            lo, hi = max(0, abin - w), min(len(mag_db), abin + w + 1)
            alias_db = float(np.max(mag_db[lo:hi]))
            alias_peaks.append({"harmonic": h, "alias_freq": float(alias_f), "level_db": alias_db})

    worst_alias = max((p["level_db"] for p in alias_peaks), default=-200)
    rejection_db = fund_db - worst_alias

    return {
        "rejection_db": float(rejection_db),
        "worst_alias_db": float(worst_alias),
        "fund_db": float(fund_db),
        "alias_count": len(alias_peaks),
        "alias_peaks": alias_peaks[:10],
    }
