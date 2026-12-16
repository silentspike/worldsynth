"""A step in a note that glides or ends is found, and the note alone is not taken for one."""
import numpy as np
import pytest

from audio_ears.analyzers.off_copy import COUPLED_HZ
from audio_ears.analyzers.off_glide import off_ending, off_glide
from audio_ears.suites import osc_analyzers, oscillators
from audio_ears.suites.osc_analyzers import STEP_LIMIT
from audio_ears.tests.test_off_copy import both, over_loop

SR = 48_000
C4 = 261.6256


def _wave(shape: str, hz: np.ndarray, top: int) -> np.ndarray:
    """A saw or square summed from its partials up to `top`, at the pitch of every sample."""
    phase = np.cumsum(np.r_[0.0, hz[:-1] / SR]) + 0.1
    return sum(np.sin(2 * np.pi * k * phase) / k for k in range(1, top + 1, 2 if shape == "square" else 1)) * 0.2


def _glide(seconds: float = 1.2) -> np.ndarray:
    """A semitone up in 48 steps, each on a block."""
    n = int(seconds * SR)
    cents = np.repeat(np.linspace(0.0, 100.0, 48), int(np.ceil(n / 48 / 128)) * 128)[:n]
    return C4 * 2 ** (cents / 1200)


@pytest.fixture(scope="module", params=["saw", "square"])
def glide(request):
    return _wave(request.param, _glide(), 84)


PLACES = [int(p) for p in np.linspace(0.12, 0.88, 12) * 1.2 * SR]


def test_a_glide_alone_is_clean(glide):
    found = off_glide(glide, SR, C4)
    assert found["worst"] < 0.8 * STEP_LIMIT, found


@pytest.mark.parametrize("at", PLACES)
def test_a_step_and_a_wrong_sample_of_one_percent_are_found_on_a_glide(glide, at):
    peak = np.max(np.abs(glide))
    for upto in (None, at + 1):
        x = glide.copy()
        x[at:upto] += 0.01 * peak
        assert off_glide(x, SR, C4)["worst"] > STEP_LIMIT, (at, upto)


@pytest.mark.parametrize("at", PLACES)
def test_a_sample_missing_or_doubled_is_found_though_the_phase_is_bent_straight(glide, at):
    for x in (np.delete(glide, at), np.insert(glide, at, glide[at])):
        assert off_glide(x, SR, C4)["worst"] > STEP_LIMIT, at


def test_partials_that_go_from_one_sample_to_the_next_are_a_step():
    # What the engine's tables did at the limit of a level: 76 partials below 265.165 Hz stayed, the ones above left.
    hz = _glide()
    full, less = _wave("square", hz, 90), _wave("square", hz, 76)
    x = np.where(hz < 265.165, full, less)
    assert off_glide(x, SR, C4)["worst"] > STEP_LIMIT
    t = np.clip((np.arange(len(hz)) - np.argmax(hz >= 265.165)) / 128, 0, 1)
    share = t * t * (3 - 2 * t)
    assert off_glide(full + share * (less - full), SR, C4)["worst"] < STEP_LIMIT


def _ending(shape: str) -> np.ndarray:
    n = np.arange(int(1.2 * SR))
    let_go = int(0.75 * SR) + 37
    curve = np.where(n < let_go, 1.0, np.exp(-np.maximum(n - let_go, 0) / (0.00022 * SR)))
    return _wave(shape, np.full(len(n), C4), 84) * curve * (curve > 1e-5)


@pytest.mark.parametrize("shape", ["saw", "square"])
def test_a_note_let_go_is_clean_and_a_fault_around_its_end_is_found(shape):
    x = _ending(shape)
    peak = np.max(np.abs(x))
    assert off_ending(x, SR, C4)["worst"] < 0.8 * STEP_LIMIT
    let_go = int(0.75 * SR) + 37
    for at in (let_go - 9000, let_go - 700, let_go - 60, let_go + 25, let_go + 90, let_go + 4000):
        y = x.copy()
        y[at] += 0.01 * peak
        assert off_ending(y, SR, C4)["worst"] > STEP_LIMIT, at - let_go


def test_silence_and_a_note_that_never_ends_do_not_pass():
    still = _wave("saw", np.full(SR, C4), 84)
    for measure in (off_glide, off_ending):
        assert measure(np.zeros(SR), SR, C4)["worst"] > STEP_LIMIT
        assert measure(np.full(SR, np.nan), SR, C4)["worst"] > STEP_LIMIT
    assert off_ending(still, SR, C4)["worst"] > STEP_LIMIT


def _scored(name: str, sides: np.ndarray, capture: np.ndarray | None = None) -> dict:
    ctx = {**oscillators._build_context(name), "held_sides": sides, "held_capture": capture}
    return osc_analyzers.analyze_osc_recording(name, sides.mean(axis=1), SR, "O7-ClickFree", **ctx)


@pytest.mark.parametrize("name", ["osc_click_noteon_saw", "osc_click_noteoff_sq", "osc_click_sweep_saw"])
def test_the_suite_fails_a_take_for_a_fault_on_one_side_alone(name):
    n = np.arange(int(1.5 * SR))
    mono = (_wave("saw", _glide(1.5), 84) if "sweep" in name else np.r_[_ending("square"), np.zeros(SR // 4)] if "noteoff" in name
            else _wave("saw", np.full(len(n), C4), 84))
    sides = np.stack([mono, mono], axis=1)
    assert _scored(name, sides)["score"] >= 9
    for side in (0, 1):
        faulty = sides.copy()
        faulty[int(0.7 * SR), side] += 0.01 * np.max(np.abs(mono))
        found = _scored(name, faulty)
        assert found["score"] < 9 and ("left", "right")[side] in found["detail"], found


@pytest.mark.parametrize("name", ["osc_click_noteoff_sq", "osc_click_sweep_saw"])
def test_the_suite_fails_a_copy_for_a_fault_on_one_side_alone(name):
    """The capture is clean, its copy went through the loop and is wrong on one side: by one sample in
    the sound, by a step where the note ends, or by 10 ms of silence."""
    mono = _wave("saw", _glide(1.5), 84) if "sweep" in name else np.r_[_ending("square"), np.zeros(SR // 4)]
    capture = np.stack([mono, mono], axis=1)
    copy = both(mono)
    found = _scored(name, copy, capture)
    assert found["score"] >= 9, found
    end, one = int(0.75 * SR) + 37, 0.01 * np.max(np.abs(mono))
    for side in (0, 1):
        for at, until, wrong in ((int(0.6 * SR), int(0.6 * SR) + 1, one), (end, None, one), (int(0.6 * SR), int(0.61 * SR), None)):
            faulty = copy.copy()
            faulty[at:until, side] = 0.0 if wrong is None else faulty[at:until, side] + wrong
            found = _scored(name, faulty, capture)
            assert found["score"] < 9 and ("left", "right")[side] in found["detail"], (at, found)


def test_a_copy_over_another_loop_is_no_click_and_red_all_the_same():
    mono = np.r_[_ending("square"), np.zeros(SR // 4)]
    other = np.column_stack([over_loop(mono, side=side, couplings=[1.2 * hz for hz in COUPLED_HZ]) for side in (0, 1)])
    found = _scored("osc_click_noteoff_sq", other, np.stack([mono, mono], axis=1))
    assert found["score"] < 9 and "no verdict, the path of the loop does not fit, learn it again" in found["detail"], found
