"""A phrase's centroid is weighed by power: its quiet frames do not move it (#538, A10)."""
import numpy as np

from audio_ears.analyzers.objective import measure_spectral_centroid, power_centroid_hz

SR = 48000


def _phrase(bright_tail):
    t = np.arange(int(SR * 0.25)) / SR
    note = 0.15 * np.sign(np.sin(2 * np.pi * 220 * t))
    # What sounds between the notes, 60 dB under them: a bright tail or a dark one.
    tail_hz = 6000.0 if bright_tail else 300.0
    gap = 1.5e-4 * np.sin(2 * np.pi * tail_hz * np.arange(int(SR * 0.25)) / SR)
    return np.concatenate([note, gap, note, gap]).astype(np.float32)


def test_a_change_of_a_faint_tail_moves_the_frame_mean_and_not_the_power_centroid():
    a, b = _phrase(True), _phrase(False)
    frame_mean = abs(1200 * np.log2(measure_spectral_centroid(b, SR) / measure_spectral_centroid(a, SR)))
    weighted = abs(1200 * np.log2(power_centroid_hz(b, SR) / power_centroid_hz(a, SR)))
    assert frame_mean > 50.0, frame_mean   # the old measure: past the bound of 50 cents
    assert weighted < 1.0, weighted


def test_the_power_centroid_of_a_sine_is_its_frequency():
    t = np.arange(SR) / SR
    assert abs(power_centroid_hz(np.sin(2 * np.pi * 1000 * t), SR) - 1000) < 5
