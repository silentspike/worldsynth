"""2-Retrigger asks for the attack peak of each note over its sustain (#538, A13)."""
import numpy as np

from audio_ears.suites.lfo_env import retrigger_judged, retrigger_shape

SR = 48_000


def _note(restarts=True, sustain=0.5, held=0.6):
    """A sine under an envelope: 10 ms attack, decay to `sustain`, from 0.1 s on."""
    t = np.arange(int(0.9 * SR)) / SR
    env = np.zeros_like(t)
    on = (t >= 0.1) & (t < 0.1 + held)
    rel = t - 0.1
    if restarts:
        shape = np.where(rel < 0.01, rel / 0.01, sustain + (1 - sustain) * np.exp(-(rel - 0.01) / 0.03))
    else:
        shape = np.full_like(t, sustain)  # an envelope that never starts again
    env[on] = shape[on]
    return 0.5 * env * np.sin(2 * np.pi * 261.6 * t)


def test_two_notes_that_start_again_pass():
    ok, detail = retrigger_judged([retrigger_shape(_note(), SR), retrigger_shape(_note(), SR)])
    assert ok, detail


def test_a_second_note_that_does_not_start_again_fails():
    ok, detail = retrigger_judged([retrigger_shape(_note(), SR), retrigger_shape(_note(restarts=False), SR)])
    assert not ok, detail
