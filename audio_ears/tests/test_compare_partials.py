"""Two recordings of the same note are told apart by the levels of their partials."""
import numpy as np

from audio_ears.analyzers.objective import PARTIALS_DIFFERENT_DB, compare_partials, compare_spectra, partial_levels_db

SR = 48000
F0 = 261.63
T = np.arange(int(1.5 * SR)) / SR


def tone(levels_db) -> np.ndarray:
    """A steady tone whose partials have these levels."""
    out = np.zeros(len(T))
    for partial, level in enumerate(levels_db, start=1):
        out += 10.0 ** (level / 20.0) * np.sin(2 * np.pi * partial * F0 * T + 0.7 * partial)
    return 0.1 * out


SAW = [-20.0 * np.log10(partial) for partial in range(1, 21)]  # 6 dB an octave down


def test_the_levels_of_the_partials_are_read():
    levels = partial_levels_db(tone(SAW), SR, F0)
    assert len(levels) == 20
    assert np.allclose(levels - levels[0], np.array(SAW) - SAW[0], atol=0.05)


def test_the_same_sound_louder_is_the_same_sound():
    result = compare_partials(tone(SAW), 2.0 * tone(SAW), SR, F0)
    assert result["difference_db"] < 0.01 and not result["different"]


def test_two_takes_of_a_sound_are_the_same_sound():
    rng = np.random.default_rng(1)
    again = tone(SAW) + 1e-4 * rng.standard_normal(len(T))
    result = compare_partials(tone(SAW), again, SR, F0)
    assert result["difference_db"] < 0.2 and not result["different"]


def test_a_low_pass_and_a_vowel_are_two_sounds():
    low_pass = [level - (24.0 * np.log2(partial * F0 / 1000.0) if partial * F0 > 1000.0 else 0.0) for partial, level in enumerate(SAW, start=1)]
    vowel = [level + 18.0 * np.exp(-((partial * F0 - 2200.0) / 400.0) ** 2) - 12.0 * (partial > 1) for partial, level in enumerate(SAW, start=1)]
    result = compare_partials(tone(low_pass), tone(vowel), SR, F0)
    assert result["different"] and result["difference_db"] > 8.0
    # What stood in its place: the correlation of the whole spectra, which
    # the comb of the partials leads. It does not tell the two apart.
    assert compare_spectra(tone(low_pass), tone(vowel), SR)["correlation"] > 0.8


def test_a_difference_too_small_to_tell_is_not_one():
    # Half a decibel more on every second partial: 0.25 dB rms.
    nudged = [level + (0.5 if partial % 2 else 0.0) for partial, level in enumerate(SAW, start=1)]
    result = compare_partials(tone(SAW), tone(nudged), SR, F0)
    assert not result["different"] and 0.2 < result["difference_db"] < 0.3
    # Four decibels on every second partial: 2 dB rms, the bound.
    apart = [level + (4.0 if partial % 2 else 0.0) for partial, level in enumerate(SAW, start=1)]
    result = compare_partials(tone(SAW), tone(apart), SR, F0)
    assert result["different"] and abs(result["difference_db"] - PARTIALS_DIFFERENT_DB) < 0.1


def test_what_lies_too_low_to_be_heard_tells_no_two_sounds_apart():
    # The same five partials; the fifteen above them 70 and 110 dB down.
    one = SAW[:5] + [-70.0 - 20.0 * np.log10(partial) for partial in range(6, 21)]
    other = SAW[:5] + [-110.0 - 20.0 * np.log10(partial) for partial in range(6, 21)]
    result = compare_partials(tone(one), tone(other), SR, F0)
    assert not result["different"], result


def test_a_tone_with_one_partial_in_range_is_not_compared():
    result = compare_partials(tone(SAW[:1]), tone(SAW[:1]), SR, 15000.0)
    assert result["partials"] < 2 and not result["different"]
