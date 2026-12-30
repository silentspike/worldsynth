"""The reading of a take with a voice limit (analyzers/note_steal.py), on takes computed as the engine plays them."""
import numpy as np
import pytest

from audio_ears.analyzers import note_steal
from audio_ears.suites.osc_analyzers import analyze_osc_recording
from audio_ears.suites.osc_test_registry import RECORDINGS
from audio_ears.suites.oscillators import _build_context

SR = 48000
TAKES = ["osc_voicesteal", "osc_chord_steal_fast"]


def take(name, limit, leave="fade", seed=0):
    """The take `name` with sines at any phase; `leave`: how a note that gives way ends."""
    spec = RECORDINGS[name]
    attack = spec.extra_setup["env_attack"]
    rng = np.random.default_rng(seed)
    t = np.arange(int(spec.dur * SR)) / SR
    x = np.zeros(len(t))
    strikes = [(at, key) for at, _, key in spec.steps]
    for i, (at, key) in enumerate(strikes):
        end = next((later for later, _ in strikes[i + 1:]
                    if limit and key not in note_steal.stays([k for s, k in strikes if s <= later], limit)), None)
        gain = np.clip((t - at) / attack, 0.0, 1.0)
        if end is not None and leave == "fade":
            p = np.clip((t - end) / note_steal.FADE_S, 0.0, 1.0)
            gain = gain * (1.0 - p * p * (3.0 - 2.0 * p))
        elif end is not None:
            gain = gain * (t < end)
        x += 0.1 * np.sin(2 * np.pi * note_steal.hz(key) * (t - at) + rng.uniform(0, 2 * np.pi)) * gain
    return x


def judged(name, x):
    return analyze_osc_recording(name, x, SR, RECORDINGS[name].group, **_build_context(name))


def test_which_notes_stay():
    assert note_steal.stays([60, 64, 67, 72, 76, 79], 4) == {60, 72, 76, 79}
    assert note_steal.stays([60, 64, 48], 2) == {48, 64}  # a new bass: the one before it is the oldest
    assert note_steal.stays([60, 64, 67], 1) == {67}


@pytest.mark.parametrize("name", TAKES)
def test_the_take_as_it_should_be_passes_at_any_phase(name):
    for seed in range(6):
        result = judged(name, take(name, 4, seed=seed))
        assert result["score"] == 10, result["detail"]


@pytest.mark.parametrize("name", TAKES)
@pytest.mark.parametrize("limit", [0, 3, 5])
def test_without_the_limit_or_with_another_it_fails(name, limit):
    result = judged(name, take(name, limit))
    assert result["score"] == 3 and result["wrong_notes"], result["detail"]


@pytest.mark.parametrize("name", TAKES)
def test_a_note_that_is_cut_fails_by_its_click(name):
    for seed in range(6):
        result = judged(name, take(name, 4, leave="cut", seed=seed))
        assert result["score"] == 5 and result["click_over_db"] > 12.0, result["detail"]


@pytest.mark.parametrize("name", TAKES)
def test_silence_and_a_take_that_ends_too_soon_fail(name):
    assert judged(name, np.zeros(SR))["score"] == 3
    assert judged(name, take(name, 4)[: int(0.6 * SR)])["score"] == 3
