"""The tests that say "no clicks" of a sound under a moving control, on the sines they play: clean they pass, a jump of a hundredth of the peak is seen wherever it lies."""
import numpy as np
import pytest
from scipy.signal import lfilter

from audio_ears.analyzers.objective import hf_bursts, level_swing_db, step_score, swept_without_step

SR = 48000
NOTES = {"stress, 16 voices": [36, 39, 43, 48, 51, 55, 60, 63, 67, 72, 75, 79, 84, 87, 91, 96],
         "performance, 48 voices": list(range(36, 84))}


def sine(note, seconds, level):
    return level * np.sin(2 * np.pi * 440.0 * 2 ** ((note - 69) / 12) * np.arange(int(seconds * SR)) / SR)


def glided(values, every_s, seconds):
    """A control set every `every_s`, as the engine's level glides to it."""
    at = np.repeat(values, int(every_s * SR))
    at = np.concatenate([np.full(int(0.2 * SR), values[0]), at, np.full(int(seconds * SR), at[-1])])[:int(seconds * SR)]
    a = np.exp(-1.0 / (0.005 * SR))
    return lfilter([1 - a], [1, -a], at, zi=[a * at[0]])[0]


def volume():
    up = 0.1 * 10.0 ** np.linspace(0.0, 1.0, 21)
    return sine(72, 2.5, 0.25 * glided(np.concatenate([up, up[::-1]]), 0.05, 2.5))


def morph():
    return sine(72, 2.6, 0.25 * glided(np.linspace(0.55, 0.75, 100), 0.02, 2.6))


def jump(x, at_s):
    """A hundredth of the peak, gone again after a millisecond or two, as a filter lets it ring out."""
    x, at = x.copy(), int(at_s * SR)
    x[at:at + 400] += 0.01 * np.max(np.abs(x)) * np.exp(-np.arange(400) / 40.0)
    return x


@pytest.mark.parametrize("sound", [volume, morph])
def test_a_control_that_glides_is_heard_and_leaves_no_step(sound):
    assert level_swing_db(sound(), SR) >= 1.0
    assert step_score(swept_without_step(sound(), SR, beside_s=0.05)["worst"]) >= 9


@pytest.mark.parametrize("sound", [volume, morph])
@pytest.mark.parametrize("at_s", [0.31, 0.777, 1.2, 1.9001, 2.3])
def test_a_jump_under_one_sine_fails(sound, at_s):
    assert step_score(swept_without_step(jump(sound(), at_s), SR, beside_s=0.05)["worst"]) < 9


@pytest.mark.parametrize("name", NOTES)
def test_a_chord_of_sines_is_free_of_bursts_and_a_jump_in_it_is_one(name):
    rng = np.random.default_rng(3)
    t = np.arange(2 * SR) / SR
    chord = sum(np.sin(2 * np.pi * 440.0 * 2 ** ((n - 69) / 12) * t + rng.uniform(0, 2 * np.pi)) for n in NOTES[name])
    chord *= 0.25 / np.max(np.abs(chord))
    assert hf_bursts(chord, SR) == []
    for at_s in (0.31, 0.777, 1.2, 1.7001):
        assert hf_bursts(jump(chord, at_s), SR), at_s
