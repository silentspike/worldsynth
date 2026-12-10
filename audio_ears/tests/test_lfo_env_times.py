"""lfo_env 1-ADSR: each control is read back from the recording by itself
(adsr_times), against the envelope src/dsp/envelope.zig makes."""
import numpy as np

from audio_ears.suites.lfo_env import adsr_against_model, adsr_model, adsr_times, time_score

SR = 48000


def _note(attack, decay, sustain, release, held, lead=0.3, total=1.9):
    t = np.arange(int(total * SR)) / SR - lead
    env = adsr_model(t, attack, decay, sustain, release, held)
    return (env * np.sin(2 * np.pi * 1046.5 * t)).astype(np.float64)


def test_the_controls_come_back_from_an_envelope_as_specified():
    sig = _note(0.1, 0.2, 0.5, 0.3, 0.7)
    shape = adsr_against_model(sig, SR, 0.1, 0.2, 0.5, 0.3, 0.7)
    times = adsr_times(sig, SR, shape["began_s"], shape["held_s"], 0.5)
    assert abs(times["attack_s"] - 0.1) / 0.1 < 0.02
    assert abs(times["decay_s"] - 0.2) / 0.2 < 0.02
    assert abs(times["sustain"] - 0.5) / 0.5 < 0.02
    assert abs(times["release_s"] - 0.3) / 0.3 < 0.02


def test_a_decay_half_as_long_shows_in_the_decay_alone():
    sig = _note(0.1, 0.1, 0.5, 0.3, 0.7)
    shape = adsr_against_model(sig, SR, 0.1, 0.2, 0.5, 0.3, 0.7)
    times = adsr_times(sig, SR, shape["began_s"], shape["held_s"], 0.5)
    assert time_score(times["decay_s"], 0.2) == 5
    assert time_score(times["release_s"], 0.3) >= 9
