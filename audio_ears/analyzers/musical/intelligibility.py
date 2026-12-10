"""Intelligibility — vocoder speech clarity proxy. RAW VALUES ONLY.

True speech intelligibility requires human listeners (BS.1534/MUSHRA).
This provides objective proxies: formant clarity, spectral contrast,
temporal modulation depth.
"""
import numpy as np
from ..objective.spectrum import formant_peaks, measure_band_rms, rms_db


def measure_intelligibility(signal: np.ndarray, sr: int) -> dict:
    """Objective intelligibility proxies for vocoder/formant output.

    Not a real intelligibility score — that requires human listeners.
    """
    # Spectral contrast: clear formants = high contrast between peaks and valleys
    import librosa
    contrast = librosa.feature.spectral_contrast(
        y=signal.astype(np.float32), sr=sr, n_bands=6, fmin=100
    )
    mean_contrast = float(np.mean(contrast))

    # Temporal modulation: speech has strong 4-8 Hz modulation
    rms_env = librosa.feature.rms(y=signal.astype(np.float32), frame_length=2048, hop_length=512)[0]
    if len(rms_env) > 10:
        env_fft = np.abs(np.fft.rfft(rms_env - np.mean(rms_env)))
        env_freqs = np.fft.rfftfreq(len(rms_env), d=512 / sr)
        # Energy in speech modulation band (2-8 Hz)
        speech_band = (env_freqs >= 2) & (env_freqs <= 8)
        total_mod = np.sum(env_fft ** 2)
        speech_mod = np.sum(env_fft[speech_band] ** 2) if np.any(speech_band) else 0
        mod_ratio = float(speech_mod / (total_mod + 1e-30))
    else:
        mod_ratio = 0

    # Formant peak count in speech range (200-4000 Hz): peaks of the averaged,
    # smoothed spectrum that stand 6 dB over their surroundings. (Counted as
    # bins of one FFT over an absolute level, the noise's own scatter and a
    # level of earlier days decided: the vowel A's F1 and F2 read as one.)
    speech_peaks = formant_peaks(signal, sr, 200.0, 4000.0)

    # Band energy distribution
    low = measure_band_rms(signal, sr, 200, 800)
    mid = measure_band_rms(signal, sr, 800, 2500)
    high = measure_band_rms(signal, sr, 2500, 5000)

    return {
        "spectral_contrast": mean_contrast,
        "speech_mod_ratio": mod_ratio,
        "formant_peak_count": len(speech_peaks),
        "band_low_db": float(low),
        "band_mid_db": float(mid),
        "band_high_db": float(high),
        "label": "objective proxy — real intelligibility requires human listeners",
    }
