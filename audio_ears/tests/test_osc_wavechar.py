"""O9 wave character: each wave against its own series, and Gate D without the references (#120, 2026-11-26).

Every take of O9 scored 8 whatever it was: the comparison was left to the
group, and a wave with the wrong partials passed as long as it differed
from the others. Gate D took the worst UR22 recording of a group, a
reference among them, although references are left out of its score.
"""
import numpy as np

from audio_ears.suites.osc_analyzers import OscSpectralCharAnalyzer
from audio_ears.suites.osc_test_registry import AGGREGATES, RECORDINGS, get_result_recording_map
from audio_ears.suites.oscillators import WAVE_FEATURES, _aggregate_to_groups

SR = 48000
C4 = 261.6256


def _wave(weights, f0=C4, seconds=1.5, amplitude=0.2):
    t = np.arange(int(seconds * SR)) / SR
    return amplitude * sum(w * np.sin(2 * np.pi * k * f0 * t) for k, w in weights.items())


def _top(f0=C4):
    return int(20000 / f0)


def _judge(signal, wave):
    return OscSpectralCharAnalyzer().analyze_and_score(signal, SR, wave=wave, expected_freq=C4)


def test_a_saw_with_the_series_of_a_saw_scores_nine_or_more():
    got = _judge(_wave({k: 1.0 / k for k in range(1, _top() + 1)}), "saw")
    assert got["score"] >= 9, got["char_detail"]


def test_a_square_and_a_triangle_by_their_odd_series():
    square = _wave({k: 1.0 / k for k in range(1, _top() + 1, 2)})
    triangle = _wave({k: (-1) ** ((k - 1) // 2) / k**2 for k in range(1, _top() + 1, 2)})
    assert _judge(square, "sq")["score"] >= 9
    assert _judge(triangle, "tri")["score"] >= 9


def test_a_wave_with_the_wrong_partials_is_marked_down():
    # A "saw" whose second partial is 3 dB too strong.
    weights = {k: 1.0 / k for k in range(1, _top() + 1)}
    weights[2] *= 10 ** (3 / 20)
    got = _judge(_wave(weights), "saw")
    assert got["score"] <= 4, got["char_detail"]
    # A square with an even partial at -40 dB.
    square = {k: 1.0 / k for k in range(1, _top() + 1, 2)}
    square[2] = 0.01
    assert _judge(_wave(square), "sq")["score"] <= 7


def test_a_sine_needs_its_second_and_third_partials_absent():
    clean = _judge(_wave({1: 1.0}), "sine")
    assert clean["score"] >= 9
    dirty = _judge(_wave({1: 1.0, 3: 10 ** (-50 / 20)}), "sine")
    assert dirty["score"] <= 7


def test_white_noise_by_its_flatness():
    rng = np.random.default_rng(7)
    got = _judge(0.2 * rng.standard_normal(int(1.5 * SR)), "noise")
    assert got["score"] >= 9, got["char_detail"]


def test_phase_distortion_is_left_to_the_group_and_silence_scores_three():
    pd = _judge(_wave({1: 1.0, 2: 0.4, 3: 0.2}), "pd")
    assert pd["char_score"] is None and pd["score"] == 0
    assert _judge(np.zeros(int(1.5 * SR)), "saw")["score"] == 3


def test_gate_d_is_not_given_the_references_of_a_group():
    mapping = get_result_recording_map()
    references = {name for name, spec in RECORDINGS.items() if spec.role == "baseline"}
    assert references, "the registry has references to leave out"
    for group, recordings in mapping.items():
        assert not references.intersection(recordings), group
    # The groups of those references keep their other recordings.
    warp = mapping.get("O13-Warp", [])
    assert warp and "osc_warp_none" not in warp


def _results_over_the_loop(pd_signal):
    """The O9 takes as the suite keeps them, each judged in the engine's capture and over the loop."""
    saw = _wave({k: 1.0 / k for k in range(1, _top() + 1)})
    square = _wave({k: 1.0 / k for k in range(1, _top() + 1, 2)})
    results = []
    for name, wave, signal in (("osc_char_saw", "saw", saw), ("osc_char_sq", "sq", square),
                               ("osc_char_pd", "pd", pd_signal)):
        got = _judge(signal, wave)
        results.append({"name": name, "group": "O9-WaveChar", "objective_score": got["score"], "passed": got["score"] >= 9,
                        "detail": got["detail"], "ur22_score": got["score"], "ur22_detail": got["detail"],
                        "ur22_wave": {k: got[k] for k in WAVE_FEATURES if k in got},
                        **{k: got[k] for k in WAVE_FEATURES if k in got}})
    return results


def _o9(results):
    group = next(g for g in _aggregate_to_groups(results, AGGREGATES) if g["name"] == "O9-WaveChar")
    return group, next(r for r in results if r["name"] == "osc_char_pd")


def test_phase_distortion_is_judged_over_the_loop_as_in_the_capture():
    # It stood at 0 there: the distance to the other waves was only taken in the engine's capture.
    group, pd = _o9(_results_over_the_loop(_wave({1: 1.0, 2: 0.4, 3: 0.2})))
    assert pd["objective_score"] == 9 and pd["ur22_score"] == 9, pd["ur22_detail"]
    assert "nearest other wave" in pd["ur22_detail"] and group["ur22_score"] >= 9
    # One that comes out as a saw is none: the same verdict on both paths.
    group, pd = _o9(_results_over_the_loop(_wave({k: 1.0 / k for k in range(1, _top() + 1)})))
    assert pd["objective_score"] == 5 and pd["ur22_score"] == 5 and group["ur22_score"] == 5
