"""Spectral analysis — FFT, PSD, peaks, centroid, flatness, rolloff."""
import numpy as np


def rms_db(signal: np.ndarray) -> float:
    r = np.sqrt(np.mean(signal ** 2))
    return 20 * np.log10(r) if r > 1e-20 else -200.0


# Where hearing begins. Below it the analog loop of the test rig wanders:
# measured on the UR22 with the engine stopped, the band from 1 to 5 Hz
# carries -89 dB, everything above 200 Hz -100 dB, and there is no mains hum
# (-127 dB at 50 Hz). One second of that silence read anything from -99 to
# -67 dB as a plain level; above 20 Hz it reads -99.4 to -98.1 dB.
AUDIBLE_FROM_HZ = 20.0


def audible_rms_db(signal: np.ndarray, sr: int) -> float:
    """Level of what can be heard in `signal`: its part above 20 Hz.

    For judging silence and noise floors. A level that is compared with the
    level of a played sound stays a plain `rms_db`: the sound may have its
    own content below 20 Hz, and both sides have to be measured alike.

    Fourth order, run forwards and backwards (no phase shift, twice the
    slope): 6 dB down at 20 Hz, 0.3 dB at 30 Hz, 41 dB at 10 Hz as measured on
    a tone of four seconds (48 dB in theory; the ends of the piece cost the rest).
    """
    from scipy.signal import butter, sosfiltfilt

    signal = np.asarray(signal, dtype=np.float64)
    # Too short to tell 20 Hz from a constant: nothing to take out.
    if len(signal) < int(0.15 * sr):
        return rms_db(signal)
    sos = butter(4, AUDIBLE_FROM_HZ, btype="high", fs=sr, output="sos")
    return rms_db(sosfiltfilt(sos, signal))


def flattop_fft(signal: np.ndarray, sr: int) -> tuple[np.ndarray, np.ndarray]:
    """Flattop-windowed FFT for accurate amplitude measurement."""
    from scipy.signal.windows import flattop
    n = len(signal)
    win = flattop(n)
    fft_vals = np.fft.rfft(signal * win)
    magnitude = np.abs(fft_vals) * 2 / np.sum(win)
    freqs = np.fft.rfftfreq(n, 1.0 / sr)
    return freqs, magnitude


def welch_psd(signal: np.ndarray, sr: int, nperseg: int = 4096):
    """Welch PSD for smooth spectral estimation."""
    from scipy.signal import welch
    return welch(signal, fs=sr, nperseg=nperseg, window='hann', noverlap=nperseg // 2)


def measure_band_rms(signal: np.ndarray, sr: int, f_low: float, f_high: float) -> float:
    """RMS in a specific frequency band (e.g. 50-200Hz for bass)."""
    from scipy.signal import butter, sosfilt
    sos = butter(4, [f_low, f_high], btype='band', fs=sr, output='sos')
    filtered = sosfilt(sos, signal)
    return rms_db(filtered)


def find_spectral_peaks(
    signal: np.ndarray, sr: int,
    min_height_dB: float = -40,
    min_distance_hz: float = 100,
) -> list[tuple[float, float]]:
    """Find peaks in spectrum. Returns [(freq_Hz, mag_dB), ...]."""
    from scipy.signal import find_peaks
    freqs, magnitude = flattop_fft(signal, sr)
    mag_dB = 20 * np.log10(magnitude + 1e-30)
    freq_res = freqs[1] - freqs[0] if len(freqs) > 1 else 1.0
    min_dist_bins = max(1, int(min_distance_hz / freq_res))
    peaks, _ = find_peaks(mag_dB, height=min_height_dB, distance=min_dist_bins)
    return [(float(freqs[p]), float(mag_dB[p])) for p in peaks]


def smoothed_psd(signal: np.ndarray, sr: int, lo: float, hi: float) -> tuple[np.ndarray, np.ndarray]:
    """The power spectrum between `lo` and `hi`, averaged over segments
    (Welch, 8192 points) and smoothed over a sixth of an octave, in dB.

    For noise through formants: one FFT of noise scatters by 5 dB and more
    from bin to bin, and its peaks are the noise's, not the filter's."""
    from scipy.signal import welch
    x = np.asarray(signal, dtype=np.float64)
    if x.ndim > 1:
        x = x.mean(axis=1)
    if len(x) < 4096 or not np.any(x):
        return np.zeros(0), np.zeros(0)
    freqs, power = welch(x, sr, nperseg=8192, noverlap=4096)
    sel = (freqs >= lo / 1.06) & (freqs <= hi * 1.06)
    f, pw = freqs[sel], power[sel]
    smooth = np.array([pw[(f >= fc / 2 ** (1 / 12)) & (f <= fc * 2 ** (1 / 12))].mean() for fc in f])
    inside = (f >= lo) & (f <= hi)
    return f[inside], 10 * np.log10(smooth[inside] + 1e-300)


def formant_peaks(signal: np.ndarray, sr: int, lo: float, hi: float, prominence_db: float = 6.0) -> list[tuple[float, float]]:
    """The peaks of `smoothed_psd` that stand `prominence_db` over their surroundings: [(freq_Hz, dB), ...]."""
    from scipy.signal import find_peaks
    f, db = smoothed_psd(signal, sr, lo, hi)
    if len(f) < 3:
        return []
    peaks, _ = find_peaks(db, prominence=prominence_db)
    return [(float(f[p]), float(db[p])) for p in peaks]


def compare_spectra(signal_a: np.ndarray, signal_b: np.ndarray, sr: int) -> dict:
    """Log-magnitude (dB) spectral correlation. <0.8 = sonically different.
    Uses dB scale because human hearing is logarithmic — linear magnitude
    is dominated by the passband and hides stopband/resonance differences.
    dB-scale correlation is the audio engineering standard for comparing
    filter frequency responses."""
    _, mag_a = flattop_fft(signal_a, sr)
    _, mag_b = flattop_fft(signal_b, sr)
    min_len = min(len(mag_a), len(mag_b))
    if min_len < 2:
        return {"correlation": 0, "different": True}
    # Log magnitude (dB) — treats passband and stopband equally
    log_a = 20 * np.log10(mag_a[:min_len] + 1e-30)
    log_b = 20 * np.log10(mag_b[:min_len] + 1e-30)
    corr = float(np.corrcoef(log_a, log_b)[0, 1])
    return {"correlation": corr, "different": corr < 0.8}


# Two recordings of the same note sound different from this many dB on
# (see compare_partials). A difference of level at one partial is heard
# from about 1 dB; two takes of the same sound differ by less than 0.2 dB.
PARTIALS_DIFFERENT_DB = 2.0
# Partials further below the strongest are not compared: they are not heard beside it.
PARTIALS_FLOOR_DB = 60.0


def partial_levels_db(signal: np.ndarray, sr: int, f0: float, count: int = 20) -> np.ndarray:
    """The levels of the first `count` partials of a steady tone of the fundamental `f0`, in dB."""
    signal = np.asarray(signal, dtype=np.float64)
    if len(signal) < 16 or f0 <= 0.0:
        return np.array([])
    spectrum = np.abs(np.fft.rfft(signal * np.hanning(len(signal)))) ** 2
    hz = np.fft.rfftfreq(len(signal), 1.0 / sr)
    resolution = hz[1] - hz[0]
    levels = []
    for partial in range(1, count + 1):
        centre = partial * f0
        if centre > 0.45 * sr:
            break
        # The main lobe of the window, and what a tone a little out of tune is off by up there.
        half = max(4.0 * resolution, 0.01 * centre)
        band = (hz >= centre - half) & (hz <= centre + half)
        levels.append(10.0 * np.log10(float(spectrum[band].sum()) + 1e-30))
    return np.array(levels)


def compare_partials(signal_a: np.ndarray, signal_b: np.ndarray, sr: int, f0: float, count: int = 20, f0_b: float | None = None) -> dict:
    """How far two recordings of the same note differ in the levels of their partials.

    What a filter does to a tone is what it does to each partial. The two
    recordings are compared partial by partial, with the level of the whole
    taken out (a filter that is only louder is no other filter), and with
    what lies PARTIALS_FLOOR_DB below the strongest partial of a recording
    counted as lying there (what is not heard does not tell two sounds
    apart).

    `compare_spectra` is no measure for this: it correlates the whole
    spectra, and two recordings of the same note share their comb of
    partials and the valleys between them, whatever the filter. It called
    a low-pass and a vowel filter "the same" (0.96) whose partials differ
    by 15 dB.

    `f0_b`: the fundamental of the second recording where it is another one.
    """
    a = partial_levels_db(signal_a, sr, f0, count)
    b = partial_levels_db(signal_b, sr, f0 if f0_b is None else f0_b, count)
    partials = min(len(a), len(b))
    if partials < 2:
        return {"difference_db": 0.0, "most_db": 0.0, "partials": partials, "different": False}
    a, b = a[:partials], b[:partials]
    a = np.maximum(a, a.max() - PARTIALS_FLOOR_DB)
    b = np.maximum(b, b.max() - PARTIALS_FLOOR_DB)
    apart = a - b
    apart = apart - apart.mean()
    difference = float(np.sqrt(np.mean(apart ** 2)))
    return {"difference_db": difference, "most_db": float(np.abs(apart).max()), "partials": partials,
            "different": difference >= PARTIALS_DIFFERENT_DB}


def measure_spectral_flatness(signal: np.ndarray, sr: int) -> float:
    """Spectral flatness (0=tonal, 1=noise). Via librosa."""
    import librosa
    flatness = librosa.feature.spectral_flatness(y=signal.astype(np.float32))[0]
    return float(np.mean(flatness))


# A measure of a held sound reads only frames that lie whole in it. librosa fills up with zeros at both ends, and the edge
# this makes in a tone is wide band; how wide hangs on where in its period the take was cut: the same triangle, cut up
# to 161 samples later, had a flatness of 3e-6 to 8e-5.
HELD_FRAME = 2048


def _whole_frames(signal: np.ndarray) -> np.ndarray:
    """Magnitudes of the Hann-windowed frames that lie whole in `signal`."""
    import librosa
    if len(signal) < HELD_FRAME:
        raise ValueError(f"{len(signal)} samples are shorter than one frame of {HELD_FRAME}")
    return np.abs(librosa.stft(np.asarray(signal, dtype=np.float32), n_fft=HELD_FRAME, hop_length=HELD_FRAME // 4, center=False))


def held_flatness(signal: np.ndarray, floor_dbfs: float) -> float:
    """Spectral flatness of a held sound (0: tonal, 1: noise) over white noise at `floor_dbfs`.

    Between the partials of a clean tone there is nothing in the engine and the noise of the loop in its copy. A floor
    over both keeps the measure to the sound."""
    import librosa
    floor = 10.0 ** (floor_dbfs / 10.0) * float(np.sum(librosa.filters.get_window("hann", HELD_FRAME) ** 2))
    return float(np.mean(librosa.feature.spectral_flatness(S=_whole_frames(signal), amin=floor)[0]))


def held_centroid(signal: np.ndarray, sr: int) -> float:
    """Mean spectral centroid of a held sound, in Hz: what moves in it, and not where it was cut."""
    import librosa
    return float(np.mean(librosa.feature.spectral_centroid(S=_whole_frames(signal), sr=sr)[0]))


def held_course(signal: np.ndarray, sr: int) -> dict:
    """How a held sound lies and moves: its mean centroid, how far the centroid strays from it (as a share), its mean bandwidth."""
    import librosa
    frames = _whole_frames(signal)
    centroid = librosa.feature.spectral_centroid(S=frames, sr=sr)
    return {"centroid_hz": float(np.mean(centroid)), "centroid_cv": float(np.std(centroid) / max(1.0, np.mean(centroid))),
            "bandwidth_hz": float(np.mean(librosa.feature.spectral_bandwidth(S=frames, sr=sr, centroid=centroid)))}


def measure_spectral_centroid(signal: np.ndarray, sr: int) -> float:
    """Mean spectral centroid in Hz."""
    import librosa
    cent = librosa.feature.spectral_centroid(y=signal.astype(np.float32), sr=sr)[0]
    return float(np.mean(cent))


# Third-octave bands, 100 Hz to 16 kHz (centres 1000 * 2^(k/3)).
THIRD_OCTAVE_CENTRES_HZ = tuple(round(1000.0 * 2 ** (k / 3.0), 1) for k in range(-10, 13))


def band_levels_db(signal: np.ndarray, sr: int, nperseg: int = 8192) -> list[float]:
    """Level of each third-octave band against the whole signal, in dB.

    The shape of a sound's spectrum, independent of its level: what a
    baseline compares besides level and centroid. A centroid alone moves
    little when one band rises and another falls."""
    f, p = welch_psd(np.asarray(signal, dtype=np.float64), sr, nperseg=nperseg)
    total = float(np.sum(p)) + 1e-30
    levels = []
    for fc in THIRD_OCTAVE_CENTRES_HZ:
        inside = (f >= fc * 2 ** (-1 / 6)) & (f < fc * 2 ** (1 / 6))
        levels.append(float(10 * np.log10(float(np.sum(p[inside])) / total + 1e-30)))
    return levels


def power_centroid_hz(signal: np.ndarray, sr: int, nperseg: int = 8192) -> float:
    """Centroid of the averaged power spectrum, in Hz.

    Weighted by power: the mean of frame centroids (measure_spectral_centroid)
    counts a quiet frame between two notes, whose centroid is that of a tail
    or of the noise, as much as a loud one, and moved by 100 cents when only
    the tails changed (#538, A10)."""
    f, p = welch_psd(np.asarray(signal, dtype=np.float64), sr, nperseg=nperseg)
    total = float(np.sum(p))
    return float(np.sum(f * p) / total) if total > 0 else 0.0
