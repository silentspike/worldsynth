"""SCN1 of scene_morph: a step of the morph on one side alone is found, in the engine's recording and in the UR22 copy."""
import numpy as np
import pytest

from audio_ears.suites import scene_morph
from audio_ears.suites.scene_morph import swept_on_each_side
from audio_ears.tests.test_held_sines import SR, jump, morph
from audio_ears.tests.test_loop_verdicts import _copy

PLACES = [0.31, 0.777, 1.2, 1.9001, 2.3]
SIDES = [0, 1]


def takes(side=None, at_s=0.0):
    """The sweep on both sides, with a jump of a hundredth on one of them."""
    both = [morph(), morph()]
    if side is not None:
        both[side] = jump(both[side], at_s)
    return both


def test_a_morph_that_glides_passes_on_both_sides():
    found = swept_on_each_side(*takes(), SR)
    assert found["objective_score"] >= 9 and {s["score"] for s in found["sides"].values()} == {found["objective_score"]}


@pytest.mark.parametrize("side", SIDES)
@pytest.mark.parametrize("at_s", PLACES)
def test_a_jump_of_a_hundredth_on_one_side_fails(side, at_s):
    found = swept_on_each_side(*takes(side, at_s), SR)
    assert found["objective_score"] < 9
    clean = found["sides"]["right" if side == 0 else "left"]
    assert clean["score"] >= 9, "the other side is clean, and says so"


@pytest.mark.parametrize("side", SIDES)
@pytest.mark.parametrize("dead", [np.zeros(int(2.6 * SR)), 0.2 * np.sin(2 * np.pi * 523.25 * np.arange(int(2.6 * SR)) / SR)], ids=["silent", "not moved"])
def test_a_side_the_morph_is_not_heard_on_is_zero(side, dead):
    both = takes()
    both[side] = dead
    assert swept_on_each_side(*both, SR)["objective_score"] == 0


def judged(monkeypatch, both, verify=10.0):
    monkeypatch.setattr(scene_morph, "load_ur22_segment", lambda name, calibration=None: both and (*both, SR))
    results = [{"name": "SCN1-MorphClickFree", "ur22_verify_score": verify}, {"name": "SCN2-BilinearSpectrum", "ur22_score": 10.0}]
    scene_morph.score_ur22_semantic(results, {})
    assert results[1] == {"name": "SCN2-BilinearSpectrum", "ur22_score": 10.0}
    return results[0]


@pytest.mark.parametrize("shift", [0.0, 0.25, 0.5])
def test_the_copy_of_a_morph_that_glides_passes(monkeypatch, shift):
    assert judged(monkeypatch, [_copy(x, shift=shift) for x in takes()])["ur22_score"] >= 9


@pytest.mark.parametrize("side", SIDES)
@pytest.mark.parametrize("shift", [0.0, 0.25, 0.5])
def test_a_jump_on_one_side_is_found_in_the_copy_wherever_it_lies(monkeypatch, side, shift):
    # Drawn, not chosen: at some places the copy's own samples straddle the corner of the jump.
    for at_s in [2.3, *np.random.default_rng(1).uniform(0.25, 2.4, 8)]:
        assert judged(monkeypatch, [_copy(x, shift=shift) for x in takes(side, at_s)])["ur22_score"] < 9, at_s


def test_a_copy_that_is_missing_or_no_match_does_not_pass(monkeypatch):
    assert judged(monkeypatch, None)["ur22_score"] == 0
    assert judged(monkeypatch, [_copy(x) for x in takes()], verify=4.0)["ur22_score"] == 4.0
