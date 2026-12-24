"""The F1 reading of the vocoder_formant suite, on noise through known formants."""
import numpy as np
from scipy.signal import iirpeak, lfilter

from audio_ears.suites.vocoder_formant import first_formant

SR = 48000


def vowel(formants, gains, seconds=1.3, seed=1):
    noise = np.random.default_rng(seed).standard_normal(int(seconds * SR))
    out = np.zeros_like(noise)
    for f, g in zip(formants, gains):
        b, a = iirpeak(f, f / (50.0 + 0.05 * f), fs=SR)
        out += g * lfilter(b, a, noise)
    return out


def test_f1_of_each_vowel_of_the_filter_within_30_hz():
    # The filter's table: F1 and F2 with their gains (formant_filter.zig).
    table = {"A": ((730, 1090, 2440), (4.0, 2.0, 0.5)), "E": ((530, 1840, 2480), (1.5, 2.0, 0.5)),
             "I": ((270, 2290, 3010), (1.2, 1.8, 0.6)), "O": ((570, 840, 2410), (3.5, 1.5, 0.4)),
             "U": ((300, 870, 2240), (3.0, 1.0, 0.3))}
    for name, (formants, gains) in table.items():
        f1 = first_formant(vowel(formants, gains), SR)
        assert abs(f1 - formants[0]) < 30, (name, f1)


def test_f1_of_a_u_whose_f2_stands_higher_is_still_its_f1():
    # U and O have F2 inside the F1 range; with F2 louder the highest point is
    # F2, the lowest peak within 6 dB of it is F1. Counter-proof: argmax reads F2.
    x = vowel((300, 870, 2240), (1.0, 1.6, 0.3))  # F2 about 4 dB over F1
    from audio_ears.analyzers.objective import smoothed_psd
    f, db = smoothed_psd(x, SR, 150.0, 1000.0)
    assert abs(f[np.argmax(db)] - 870) < 40, "the highest point is F2 here"
    assert abs(first_formant(x, SR) - 300) < 30, first_formant(x, SR)


def test_the_reading_does_not_depend_on_the_level():
    x = vowel((530, 1840, 2480), (1.5, 2.0, 0.5))
    assert abs(first_formant(x * 1e-3, SR) - first_formant(x, SR)) < 1e-6


def test_silence_reads_zero():
    assert first_formant(np.zeros(SR), SR) == 0.0


def test_every_vowel_of_the_filter_counts_two_formants_or_more():
    from audio_ears.analyzers.objective import formant_peaks
    table = {"A": ((730, 1090, 2440), (4.0, 2.0, 0.5)), "E": ((530, 1840, 2480), (1.5, 2.0, 0.5)),
             "I": ((270, 2290, 3010), (1.2, 1.8, 0.6)), "O": ((570, 840, 2410), (3.5, 1.5, 0.4)),
             "U": ((300, 870, 2240), (3.0, 1.0, 0.3))}
    for name, (formants, gains) in table.items():
        peaks = formant_peaks(vowel(formants, gains), SR, 200.0, 4000.0)
        assert len(peaks) >= 2, (name, peaks)
        # The strongest two are formants of the table, within 5 %.
        for f, _ in sorted(peaks, key=lambda p: -p[1])[:2]:
            assert min(abs(f - t) / t for t in formants) < 0.05, (name, f)


def test_white_noise_counts_no_formant():
    from audio_ears.analyzers.objective import formant_peaks
    noise = np.random.default_rng(3).standard_normal(2 * SR)
    assert formant_peaks(noise, SR, 200.0, 4000.0) == []


def test_f1_of_a_u_whose_f2_stands_10_db_higher_is_still_its_f1():
    # F2 10 dB over F1: the lowest peak within 6 dB of the highest (the rule
    # before) is F2 here; the lowest prominent peak is F1.
    x = vowel((300, 870, 2240), (1.0, 3.0, 0.3))
    from audio_ears.analyzers.objective import smoothed_psd
    f, db = smoothed_psd(x, SR, 150.0, 1000.0)
    within_6 = [f[i] for i in range(1, len(db) - 1) if db[i] >= db[i - 1] and db[i] >= db[i + 1] and db[i] >= db.max() - 6.0]
    assert abs(within_6[0] - 870) < 40, f"the rule before reads F2 here: {within_6[:3]}"
    assert abs(first_formant(x, SR) - 300) < 30, first_formant(x, SR)


def test_the_vocoder_and_the_profiles_read_f1_by_one_rule():
    import inspect
    from audio_ears.suites import vocoder_formant
    assert "lowest_prominent_peak" in inspect.getsource(vocoder_formant.first_formant)
