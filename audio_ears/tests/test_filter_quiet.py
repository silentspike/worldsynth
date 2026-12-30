"""22-NoiseFloor and 24-DynRange read what a filter adds, and nothing else: the faults they are there for turn them red."""
import numpy as np
import pytest

from audio_ears.core.quiet import beside_tone_dbfs_a
from audio_ears.suites.filter_quiet import RESTS, TONE_HZ, is_rest, judge_dynamic_range, judge_noise_floor
from audio_ears.suites.test_registry import AGGREGATES, FILTER_NAMES, RECORDINGS

SR = 48000
T = np.arange(2 * SR) / SR


def _noise(dbfs, seed):
    return np.random.default_rng(seed).standard_normal(len(T)) * 10.0 ** (dbfs / 20.0) / np.sqrt(2.0)


def _tone(dbfs=-60.0, hz=TONE_HZ):
    return 10.0 ** (dbfs / 20.0) * np.sin(2 * np.pi * hz * T)


def _rests(levels=(-92.0,) * 5):
    return [(_noise(level, 100 + k), SR) for k, level in enumerate(levels)]


def _fallen(added, sounding=-18.0):
    """A note that sounds, then two seconds of what its filter gives without an oscillator."""
    return np.concatenate([_tone(sounding)[:int(0.7 * SR)], added]), SR


def _silent(added):
    return {"SVF": _fallen(np.zeros(len(T))), "Comb": _fallen(added)}


def _passes(judged):
    return judged.get("excess_db", 1.0) <= 0.0


@pytest.mark.parametrize("added, passes", [
    (_noise(-92.0, 2), True),
    # A filter as loud as the loop doubles the noise: 3 dB.
    (_noise(-92.0, 3) + _noise(-92.0, 4), False),
])
def test_a_filter_that_is_heard_over_the_loop_fails(added, passes):
    judged = judge_noise_floor(_silent(added), _rests())
    assert _passes(judged) == passes and "excess_db" in judged, judged["detail"]


@pytest.mark.parametrize("under, passes", [(7.0, True), (5.0, False)])
def test_a_db_over_the_loop_is_a_filter_six_db_under_it(under, passes):
    """Powers add: 10 log10(1 + x) = 1 dB at x = 0.259, a noise 5.9 dB under the loop's."""
    assert -10.0 * np.log10(10.0 ** 0.1 - 1.0) == pytest.approx(5.87, abs=0.01)
    judged = judge_noise_floor(_silent(_noise(-92.0, 5) + _noise(-92.0 - under, 6)), _rests())
    assert _passes(judged) == passes and "excess_db" in judged, judged["detail"]


def test_silence_of_a_patch_that_never_sounds_counts_for_nothing():
    judged = judge_noise_floor({**_silent(_noise(-92.0, 2)), "Comb": _fallen(_noise(-92.0, 2), sounding=-90.0)}, _rests())
    assert "excess_db" not in judged and "Comb does not sound" in judged["detail"]


def test_a_loop_that_does_not_stand_still_gives_no_bound():
    judged = judge_noise_floor(_silent(_noise(-92.0, 2)), _rests((-92.0, -92.0, -91.0, -92.0, -92.0)))
    assert "excess_db" not in judged and "not steady" in judged["not_checked"]
    assert judged["detail"].startswith("NOT CHECKED")
    assert "excess_db" not in judge_noise_floor(_silent(_noise(-92.0, 2)), _rests()[:4])


@pytest.mark.parametrize("take, passes", [
    (_tone().astype(np.float32), True),
    (np.round(_tone() * 32768.0) / 32768.0, False),
    (_tone() + _tone(-110.0, 1500.0), False),
])
def test_what_stands_beside_a_soft_tone(take, passes):
    judged = judge_dynamic_range({"SVF": (take, SR)})
    assert _passes(judged) == passes, judged["detail"]


@pytest.mark.parametrize("take", [np.zeros(len(T)), _tone(-20.0)])
def test_without_the_tone_at_its_level_nothing_is_measured(take):
    assert "excess_db" not in judge_dynamic_range({"SVF": (take, SR)})


def test_every_filter_is_recorded_for_both():
    for group, prefix in (("22-NoiseFloor", "nf"), ("24-DynRange", "dr_soft")):
        takes = AGGREGATES[group].recordings
        assert all(f"{prefix}_{name}" in takes for name in FILTER_NAMES)
        assert all(name in RECORDINGS for name in takes) and not AGGREGATES[group].informational


@pytest.mark.parametrize("sr", [44100, 48000, 96000])
def test_beside_a_tone_the_bound_is_one_db_over_the_rest_in_the_same_band(sr):
    """The rest read over the whole band stood up to 0.3 dB higher, and so did the bound."""
    t = np.arange(2 * sr) / sr
    noise = [np.random.default_rng(k).standard_normal(len(t)) * 10.0 ** (-92.0 / 20.0) for k in range(RESTS)]
    tone = 1e-3 * np.sin(2 * np.pi * TONE_HZ * t)
    judged = judge_dynamic_range({"SVF": (tone + noise[0], sr)}, [(x, sr) for x in noise])
    beside = [beside_tone_dbfs_a(x, sr, TONE_HZ)[1] for x in noise]
    assert judged["levels_dbfs_a"]["SVF"] - judged["excess_db"] == pytest.approx(np.median(beside) + 1.0, abs=1e-6)


@pytest.mark.parametrize("group", ["22-NoiseFloor", "24-DynRange"])
def test_the_loop_is_heard_at_rest_before_among_and_after_the_filters(group):
    """All at the end they said nothing of a loop that drifts while the filters are recorded."""
    takes = AGGREGATES[group].recordings
    rests = [i for i, name in enumerate(takes) if is_rest(name)]
    assert len(rests) == RESTS and rests[0] == 0 and rests[-1] == len(takes) - 1
    assert max(np.diff(rests)) <= 4 and len(set(takes)) == len(takes)
