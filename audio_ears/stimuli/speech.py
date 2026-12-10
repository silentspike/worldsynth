"""Speech stimuli — vowels, words, phrases for vocoder/formant testing.

Uses synthetic vowels (formant synthesis) since real speech recordings
would require additional licensing/copyright management.
"""
import numpy as np

# Formant frequencies for standard vowels (Hz): F1, F2, F3
VOWEL_FORMANTS = {
    "a": (730, 1090, 2440),
    "e": (530, 1840, 2480),
    "i": (270, 2290, 3010),
    "o": (570, 840, 2410),
    "u": (300, 870, 2240),
}


def synthetic_vowel(vowel: str = "a", duration_s: float = 1.0, f0: float = 120.0,
                    sr: int = 48000, amplitude: float = 0.5) -> np.ndarray:
    """Generate synthetic vowel using additive formant synthesis.

    Not realistic enough for production vocoder testing,
    but sufficient for formant-band analysis validation.
    """
    formants = VOWEL_FORMANTS.get(vowel.lower(), VOWEL_FORMANTS["a"])
    t = np.arange(int(sr * duration_s)) / sr
    # Glottal pulse train (fundamental)
    sig = np.zeros(len(t), dtype=np.float64)
    # Add harmonics shaped by formants
    for h in range(1, 40):
        freq = f0 * h
        if freq > sr / 2:
            break
        # Amplitude shaped by formant resonances (simplified)
        amp = 0
        for fi, (fc, bw) in enumerate(zip(formants, [80, 70, 60])):
            amp += 1.0 / (1 + ((freq - fc) / bw) ** 2)
        sig += amp * np.sin(2 * np.pi * freq * t)
    # Normalize
    peak = np.max(np.abs(sig))
    if peak > 0:
        sig *= amplitude / peak
    return sig.astype(np.float32)


def vowel_sequence(vowels: str = "aeiou", vowel_dur: float = 0.5,
                   f0: float = 120.0, sr: int = 48000) -> np.ndarray:
    """Generate sequence of synthetic vowels with crossfade."""
    segments = []
    for v in vowels:
        seg = synthetic_vowel(v, vowel_dur, f0, sr)
        segments.append(seg)
    # Simple concatenation with short crossfade
    fade = int(sr * 0.02)
    result = []
    for i, seg in enumerate(segments):
        if i > 0 and fade > 0 and len(seg) > fade:
            seg[:fade] *= np.linspace(0, 1, fade)
        if i < len(segments) - 1 and fade > 0 and len(seg) > fade:
            seg[-fade:] *= np.linspace(1, 0, fade)
        result.append(seg)
    return np.concatenate(result)
