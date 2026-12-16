"""A step in a note that glides or ends is found, and the note alone is not taken for one."""
import numpy as np
import pytest

from audio_ears.analyzers.off_copy import COUPLED_HZ
from audio_ears.analyzers.off_glide import off_beginning, off_ending, off_glide
from audio_ears.suites import osc_analyzers, oscillators
from audio_ears.suites.osc_analyzers import STEP_LIMIT
from audio_ears.tests.test_off_copy import both, over_loop

SR = 48_000
C4 = 261.6256
START = 1056  # where a note begins in its take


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


ATTACK_S = 0.005


def _beginning(shape: str) -> np.ndarray:
    """1.5 s of a note that rises out of 22 ms of silence on a straight line of 5 ms."""
    n = np.arange(int(1.5 * SR)) - START
    return _wave(shape, np.full(len(n), C4), 84) * np.clip(n / 240, 0.0, 1.0)


@pytest.mark.parametrize("shape", ["saw", "square"])
def test_a_note_begins_clean_and_a_fault_is_found_from_its_first_sample_on(shape):
    x = _beginning(shape)
    peak = np.max(np.abs(x))
    assert off_beginning(x, SR, C4, ATTACK_S)["worst"] < 0.8 * STEP_LIMIT
    for after in (-200, 10, 60, 150, 239, 250, 2000, 14300, 14500, 15400, 19100, 19300, 20200, 40000):
        for until in (START + after + 1, None):
            y = x.copy()
            y[START + after:until] += 0.01 * peak
            assert off_beginning(y, SR, C4, ATTACK_S)["worst"] > STEP_LIMIT, (after, until)


@pytest.mark.parametrize("hz", [65.4, C4, 1046.5])
@pytest.mark.parametrize("shape", ["saw", "square"])
def test_a_note_that_jumps_up_or_rises_in_another_time_does_not_pass(shape, hz):
    n = np.arange(int(1.5 * SR)) - START
    wave = _wave(shape, np.full(len(n), hz), int(22000 / hz))
    line = np.clip(n / 240, 0.0, 1.0)
    for share in (0.02, 0.05, 0.1, 0.5, 0.8):
        # Of the wave where it begins: that is the step there is, but for the one sample a line may begin earlier.
        step = (share - 1 / 240) * abs(wave[START]) / np.max(np.abs(wave))
        found = off_beginning(wave * np.where(n < 0, 0.0, np.minimum(share + line, 1.0)), SR, hz, ATTACK_S)["worst"]
        assert found > 0.9 * step and (found > STEP_LIMIT or step < 1.1 * STEP_LIMIT), (share, step, found)
    curves = {f"rises in {rise}": np.clip(n / rise, 0.0, 1.0) for rise in (1, 12, 24, 120, 220, 260, 480)}
    curves |= {"from half to full at once": np.where(n < 120, line, 1.0), "bent": line ** 2}
    for what, curve in curves.items():
        assert off_beginning(wave * curve, SR, hz, ATTACK_S)["worst"] > STEP_LIMIT, what
    assert not np.isfinite(off_beginning(np.zeros(SR), SR, hz, ATTACK_S)["worst"])


def test_silence_and_a_note_that_never_ends_do_not_pass():
    still = _wave("saw", np.full(SR, C4), 84)
    for measure in (off_glide, off_ending):
        assert measure(np.zeros(SR), SR, C4)["worst"] > STEP_LIMIT
        assert measure(np.full(SR, np.nan), SR, C4)["worst"] > STEP_LIMIT
    assert off_ending(still, SR, C4)["worst"] > STEP_LIMIT


def _of(name: str) -> np.ndarray:
    return _beginning("saw") if "noteon" in name else np.r_[_ending("square"), np.zeros(SR // 4)]


def _scored(name: str, sides: np.ndarray, capture: np.ndarray | None = None) -> dict:
    ctx = {**oscillators._build_context(name), "held_sides": sides, "held_capture": capture}
    return osc_analyzers.analyze_osc_recording(name, sides.mean(axis=1), SR, "O7-ClickFree", **ctx)


@pytest.mark.parametrize("name", ["osc_click_noteon_saw", "osc_click_noteoff_sq"])
def test_the_suite_fails_a_take_for_a_fault_on_one_side_alone(name):
    mono = _of(name)
    sides = np.stack([mono, mono], axis=1)
    assert _scored(name, sides)["score"] >= 9
    for side in (0, 1):
        for at in (int(0.7 * SR),) + (START + 60, START + 2000) * ("noteon" in name):
            faulty = sides.copy()
            faulty[at, side] += 0.01 * np.max(np.abs(mono))
            found = _scored(name, faulty)
            assert found["score"] < 9 and ("left", "right")[side] in found["detail"], (at, found)


@pytest.mark.parametrize("name", ["osc_click_noteon_saw", "osc_click_noteoff_sq"])
def test_the_suite_fails_a_copy_for_a_fault_on_one_side_alone(name):
    """The capture is clean, its copy went through the loop and is wrong on one side: by one sample in
    the sound, by a step where the note begins or ends, or by 10 ms of silence."""
    mono = _of(name)
    capture = np.stack([mono, mono], axis=1)
    copy = both(mono)
    found = _scored(name, copy, capture)
    assert found["score"] >= 9, found
    end, one = START + 60 if "noteon" in name else int(0.75 * SR) + 37, 0.01 * np.max(np.abs(mono))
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
