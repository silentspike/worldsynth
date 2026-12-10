"""Pitch analysis — F0, cents error, drift, tracking."""
import numpy as np


def pitch_track(signal: np.ndarray, sr: int, expected_freq: float = None) -> dict:
    """Pitch tracking via librosa.pyin. Returns cents error, voicing %, glitches."""
    import librosa
    f0, voiced, _ = librosa.pyin(
        signal.astype(np.float32), fmin=50, fmax=8000, sr=sr,
        frame_length=4096, hop_length=512,
    )
    voiced_mask = voiced & (f0 > 0)
    if np.sum(voiced_mask) < 5:
        return {"mean_f0": 0, "cents_error": 0, "voicing_pct": 0, "error": "no voiced frames"}

    f0_voiced = f0[voiced_mask]
    voicing_pct = float(np.sum(voiced_mask) / len(voiced) * 100)
    mean_f0 = float(np.median(f0_voiced))

    cents_error = 0.0
    if expected_freq and expected_freq > 0:
        cents_error = float(1200 * np.log2(mean_f0 / expected_freq))

    # Drift: std of F0 over time
    drift_cents = float(np.std(1200 * np.log2(f0_voiced / mean_f0)))

    # Glitches: sudden jumps > 100 cents
    f0_cents = 1200 * np.log2(f0_voiced / mean_f0)
    glitches = int(np.sum(np.abs(np.diff(f0_cents)) > 100))

    return {
        "mean_f0": mean_f0,
        "cents_error": cents_error,
        "drift_cents": drift_cents,
        "voicing_pct": voicing_pct,
        "glitches": glitches,
    }


def measure_comb_fundamental(signal: np.ndarray, sr: int) -> dict:
    """Measure comb filter fundamental via peak-spacing in spectrum."""
    from scipy.signal import find_peaks
    from .spectrum import flattop_fft
    freqs, mag = flattop_fft(signal, sr)
    mag_db = 20 * np.log10(mag + 1e-30)
    peaks, _ = find_peaks(mag_db, height=np.max(mag_db) - 20, distance=5)
    if len(peaks) < 2:
        return {"fundamental_hz": 0, "peak_count": len(peaks)}
    peak_freqs = freqs[peaks]
    spacings = np.diff(peak_freqs)
    fundamental = float(np.median(spacings))
    return {
        "fundamental_hz": fundamental,
        "peak_count": len(peaks),
        "spacing_std": float(np.std(spacings)),
    }


def fundamental_hz(signal: np.ndarray, sr: int, near_hz: float, min_share_db: float = -30.0) -> dict:
    """The frequency of the partial near `near_hz`, to a fraction of a cent.

    The signal is mixed down by `near_hz`; three moving averages of two
    periods each (zeros at every multiple of half the frequency) keep only
    what lies within a quarter of it, and the slope of the phase of what is
    left is how far the partial is from `near_hz`. pyin, used before, steps
    in tenths of a semitone (a sine exactly on A4 read +5.00 cents), and of
    it and a second estimate the one closer to the target was taken (#538,
    A5). Nothing here leans towards the target.

    Returns {"hz", "cents_off", "share_db"}: `share_db` is the partial's level
    against the whole signal; under `min_share_db` there is no partial near
    `near_hz` and "hz" is 0.
    """
    x = np.asarray(signal, dtype=np.float64)
    n = len(x)
    period = sr / float(near_hz)
    length = max(2, int(round(2.0 * period)))
    if n < 4 * length or near_hz <= 0:
        return {"hz": 0.0, "cents_off": 0.0, "share_db": -200.0}
    t = np.arange(n) / sr
    z = x * np.exp(-2j * np.pi * near_hz * t)
    kernel = np.ones(length) / length
    for _ in range(3):
        z = np.convolve(z, kernel, mode="valid")
    tz = t[: len(z)] + 1.5 * (length - 1) / sr
    amplitude = 2.0 * np.abs(z)
    share_db = float(20 * np.log10(np.median(amplitude) / np.sqrt(2) / (np.sqrt(np.mean(x ** 2)) + 1e-30) + 1e-30))
    if share_db < min_share_db:
        return {"hz": 0.0, "cents_off": 0.0, "share_db": share_db}
    phase = np.unwrap(np.angle(z))
    slope = np.polyfit(tz, phase, 1)[0]
    hz = float(near_hz + slope / (2.0 * np.pi))
    return {"hz": hz, "cents_off": float(1200.0 * np.log2(hz / near_hz)), "share_db": share_db}


def comb_pitch_hz(signal: np.ndarray, sr: int, near_hz: float, nperseg: int = 16384) -> dict:
    """The pitch of a comb excited by noise, near `near_hz`: from the period
    of the ripple its peaks make in the spectrum.

    The real cepstrum of the averaged power spectrum has its peak at the
    comb's period; a parabola over the three quefrencies around it gives the
    period to a fraction of a sample. One peak of a comb is broad and its top
    is noise, and fundamental_hz reads the band's power-weighted middle,
    which wanders with the noise: a comb whose transfer function peaks at
    439.99 Hz read 435.4 Hz in a 2 s recording (#538, A5).
    Returns {"hz", "cents_off"}; "hz" is 0 without a period within a quarter
    of the one of `near_hz`.
    """
    from scipy.signal import welch

    x = np.asarray(signal, dtype=np.float64)
    if len(x) < nperseg:
        nperseg = 1 << int(np.log2(max(len(x), 256)))
    _, p = welch(x, fs=sr, nperseg=nperseg)
    cep = np.fft.irfft(np.log(p + 1e-30))
    lo = int(np.floor(sr / (near_hz * 1.25)))
    hi = int(np.ceil(sr / (near_hz * 0.75)))
    if hi + 1 >= len(cep) // 2 or lo < 2:
        return {"hz": 0.0, "cents_off": 0.0}
    q = lo + int(np.argmax(cep[lo:hi + 1]))
    if q in (lo, hi):
        return {"hz": 0.0, "cents_off": 0.0}
    y0, y1, y2 = cep[q - 1], cep[q], cep[q + 1]
    denom = y0 - 2.0 * y1 + y2
    shift = 0.5 * (y0 - y2) / denom if denom < 0 else 0.0
    hz = float(sr / (q + shift))
    return {"hz": hz, "cents_off": float(1200.0 * np.log2(hz / near_hz))}
