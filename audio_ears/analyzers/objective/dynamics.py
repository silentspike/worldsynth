"""Dynamics analysis — RMS, crest factor, dynamic range, noise floor."""
import numpy as np
from .spectrum import rms_db, welch_psd


def measure_noise_floor(signal: np.ndarray, sr: int) -> dict:
    """Spectral noise floor via Welch PSD median."""
    freqs, psd = welch_psd(signal, sr, nperseg=8192)
    psd_db = 10 * np.log10(psd + 1e-30)
    # Noise floor = median of PSD (peaks are signal, floor is noise)
    floor_db = float(np.median(psd_db))
    # Also measure in bands
    bands = {"low": (20, 200), "mid": (200, 5000), "high": (5000, 20000)}
    band_floors = {}
    for name, (lo, hi) in bands.items():
        mask = (freqs >= lo) & (freqs <= hi)
        if np.any(mask):
            band_floors[f"floor_{name}_db"] = float(np.median(psd_db[mask]))
    return {"noise_floor_db": floor_db, "rms_db": float(rms_db(signal)), **band_floors}


# The seven-term Blackman-Harris window: side lobes at -180 dB, so a tone at
# full level covers nothing 10 Hz beside it (a Hann window covers -127 dBFS).
_BLACKMAN_HARRIS_7 = (0.27105140069342, 0.43329793923448, 0.21812299954311, 0.06592544638803,
                      0.01081174209837, 0.00077658482522, 0.00001388721735)
TONE_WIDTH_HZ = 12.0


def measure_dynamic_range(signal: np.ndarray, sr: int) -> dict:
    """A tone's peak over the level of everything that is not the tone or its harmonics.

    The median of the spectrum stood here for the noise. It is a density (dB
    per Hz) and no level, it lies in the stopband when a lowpass follows the
    noise, and it does not see a hum: 31 dB too kind behind four poles at
    5 kHz, and more without end for a single tone.

    Takes a second of sound at least: in less, the tone's own line is wider
    than what is left out for it.
    """
    from scipy.signal.windows import general_cosine
    x = np.asarray(signal, dtype=np.float64)
    n = len(x)
    peak_db = float(20 * np.log10(np.max(np.abs(x)) + 1e-30))
    w = general_cosine(n, _BLACKMAN_HARRIS_7, sym=False)
    power = 2 * np.abs(np.fft.rfft(x * w)) ** 2 / (n * np.sum(w ** 2))  # sums to the mean square
    hz = np.fft.rfftfreq(n, 1 / sr)
    heard = hz > TONE_WIDTH_HZ  # no offset
    # Between two bins: half a bin off at the tone is 26 at its 52nd harmonic, and a width that covers it hides what folds back beside it.
    top = int(np.clip(np.flatnonzero(heard)[np.argmax(power[heard])], 1, len(hz) - 2))
    low, mid, high = np.log(power[top - 1:top + 2] + 1e-300)
    bend = low - 2 * mid + high
    tone_hz = float((top + (0.5 * (low - high) / bend if bend < 0 else 0.0)) * sr / n)
    harmonic = np.maximum(np.round(hz / tone_hz), 1) * tone_hz
    beside = heard & (np.abs(hz - harmonic) > TONE_WIDTH_HZ)
    share = max(float(np.mean(beside[heard])), 1e-9)
    noise_level_db = float(10 * np.log10(np.sum(power[beside]) / share + 1e-30))
    return {
        "dynamic_range_db": peak_db - noise_level_db,
        "peak_db": peak_db,
        "tone_hz": tone_hz,
        "noise_level_db": noise_level_db,
        "rms_db": float(rms_db(signal)),
    }


def measure_crest_factor(signal: np.ndarray) -> dict:
    """Crest factor = peak / RMS."""
    peak = float(np.max(np.abs(signal)))
    rms = float(np.sqrt(np.mean(signal ** 2)))
    crest = peak / rms if rms > 1e-20 else 0
    return {
        "crest_factor": crest,
        "crest_db": float(20 * np.log10(crest)) if crest > 0 else -200,
        "peak": peak,
        "rms": rms,
    }
