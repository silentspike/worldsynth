"""O9 wave character: each wave against its own series, and Gate D without the references (#120, 2026-11-26).

Every take of O9 scored 8 whatever it was: the comparison was left to the
group, and a wave with the wrong partials passed as long as it differed
from the others. Gate D took the worst UR22 recording of a group, a
reference among them, although references are left out of its score.
"""
import numpy as np
import pytest

from audio_ears.analyzers.objective import held_centroid, held_course, held_flatness
from audio_ears.suites.osc_analyzers import OscMotionAnalyzer, OscSpectralCharAnalyzer, OscWTMorphAnalyzer, OscWTStabilityAnalyzer
from audio_ears.suites.osc_test_registry import AGGREGATES, RECORDINGS, get_result_recording_map
from audio_ears.suites.oscillators import WAVE_FEATURES, _aggregate_to_groups, _wave_distance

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
    white = rng.standard_normal(int(1.5 * SR))
    got = _judge(0.2 * white, "noise")
    assert got["score"] >= 9, got["char_detail"]
    # Pink noise passed off as white: 3 dB less with every octave.
    spectrum = np.fft.rfft(white)
    spectrum[1:] /= np.sqrt(np.arange(1, spectrum.size))
    pink = np.fft.irfft(spectrum, white.size)
    got = _judge(0.2 * pink / np.std(pink), "noise")
    assert got["score"] < 9, got["char_detail"]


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


def _results_over_the_loop(pd_signal, pd_copy=None):
    """The O9 takes as the suite keeps them, each judged in the engine's capture and over the loop (`pd_copy`: what
    comes back for the phase distortion, else the same)."""
    saw = _wave({k: 1.0 / k for k in range(1, _top() + 1)})
    square = _wave({k: 1.0 / k for k in range(1, _top() + 1, 2)})
    results = []
    for name, wave, signal in (("osc_char_saw", "saw", saw), ("osc_char_sq", "sq", square),
                               ("osc_char_pd", "pd", pd_signal)):
        got = _judge(signal, wave)
        copy = _judge(pd_copy, wave) if name == "osc_char_pd" and pd_copy is not None else got
        results.append({"name": name, "group": "O9-WaveChar", "objective_score": got["score"], "passed": got["score"] >= 9,
                        "detail": got["detail"], "ur22_score": copy["score"], "ur22_detail": copy["detail"],
                        "ur22_wave": {k: copy[k] for k in WAVE_FEATURES if k in copy},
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


def test_a_copy_far_from_the_other_waves_has_to_be_the_wave_of_its_capture():
    # Judged only by how far it lies from the other copies, a hum was a 9.
    pd = _wave({1: 1.0, 2: 0.3, 3: 0.15, 4: 0.08, 5: 0.04, 6: 0.02, 7: 0.01})
    wrong = {"partials 1, 2, 4 and 8": _wave({1: 1.0, 2: 0.4, 4: 0.2, 8: 0.1}), "the second one loudest": _wave({1: 0.1, 2: 1.0}),
             "a hum": _wave({1: 1.0}, f0=50.0)}
    for what, copy in wrong.items():
        group, judged = _o9(_results_over_the_loop(pd, copy))
        assert judged["objective_score"] == 9, judged["detail"]
        assert judged["ur22_score"] == 5 and group["ur22_score"] == 5, (what, judged["ur22_detail"])
        assert "another wave than the capture" in judged["ur22_detail"]


def _bent_cosine(knee, f0=C4, seconds=1.5):
    """Phase distortion: a cosine whose first half takes `knee` of the period (0.5: an even one)."""
    phase = np.mod(np.arange(int(seconds * SR)) / SR * f0, 1.0)
    bent = np.where(phase < knee, 0.5 * phase / knee, 0.5 + 0.5 * (phase - knee) / (1.0 - knee))
    return -0.2 * np.cos(2 * np.pi * bent)


def test_a_copy_of_another_phase_distortion_and_a_silent_one_are_not_the_capture():
    pd = _bent_cosine(0.3)
    for what, copy in {"bent further": _bent_cosine(0.08), "hardly bent": _bent_cosine(0.48), "silence": np.zeros(pd.size),
                       "the noise of the loop": 1e-5 * np.random.default_rng(3).standard_normal(pd.size)}.items():
        group, judged = _o9(_results_over_the_loop(pd, copy))
        print(what, judged["ur22_detail"])
        assert judged["objective_score"] == 9, judged["detail"]
        assert judged["ur22_score"] <= 5 and group["ur22_score"] <= 5, (what, judged["ur22_detail"])
    _, judged = _o9(_results_over_the_loop(pd, pd))
    assert judged["ur22_score"] == 9, judged["ur22_detail"]


def test_a_copy_with_the_loops_band_and_noise_is_the_wave_of_its_capture():
    from scipy.signal import butter, sosfilt
    pd = _wave({1: 1.0, 2: 0.3, 3: 0.15, 4: 0.08, 5: 0.04, 6: 0.02, 7: 0.01})
    noise = np.random.default_rng(5).standard_normal(pd.size)
    for floor_db in (-99.0, -85.0):
        copy = sosfilt(butter(6, 21000.0, fs=SR, output="sos"), 0.99 * pd) + 10.0 ** (floor_db / 20.0) * noise
        _, judged = _o9(_results_over_the_loop(pd, copy))
        print(floor_db, judged["ur22_detail"])
        assert judged["ur22_score"] == 9, judged["ur22_detail"]


PD = {1: 1.0, 2: 0.295, 3: 0.149, 4: 0.06, 5: 0.02}
# The partials of the six waves but noise, by what each is made of.
TONES = {"sine": {1: 1.0}, "tri": {k: (-1) ** ((k - 1) // 2) / k**2 for k in range(1, _top() + 1, 2)}, "pd": PD,
         "saw": {k: 1.0 / k for k in range(1, _top() + 1)}, "sq": {k: 1.0 / k for k in range(1, _top() + 1, 2)}}


LOOP_DBFS = -91.0   # the loop at rest, each side


def _noisy(signal, dbfs, seed=3):
    """`signal` with white noise of that level."""
    return signal + 10 ** (dbfs / 20) * np.random.default_rng(seed).standard_normal(signal.size)


def _cuts(weights, count=200):
    """The same held tone, cut at `count` places over its period."""
    long = _wave(weights, seconds=1.51)
    return [long[k:k + int(1.5 * SR)] for k in np.linspace(0, SR / C4, count).astype(int)]


def test_a_sine_reads_its_own_frequency_in_the_engine_through_the_window_and_over_the_loop():
    # 341, 311 and 376 Hz it read: zeros at the ends of the take, and every bin of the loop's noise counted by its height.
    sine = _wave({1: 1.0})
    for what, take in {"engine": sine, "window": sine[77:], "loop": _noisy(sine, LOOP_DBFS)}.items():
        got = _judge(take, "sine")
        assert got["centroid_hz"] == pytest.approx(C4, abs=1.0), (what, got["centroid_hz"])


def test_the_same_wave_is_the_same_wave_wherever_in_its_period_it_was_cut():
    for name, weights in TONES.items():
        read = [_judge(take, name) for take in _cuts(weights)]
        centroid, flatness = ([r[key] for r in read] for key in ("centroid_hz", "flatness"))
        assert max(centroid) - min(centroid) < 0.1, (name, min(centroid), max(centroid))
        assert max(flatness) / min(flatness) < 1.01, (name, min(flatness), max(flatness))
        # The one that is judged by its distance: up to 2.96 between two of 40 cuts before, where 1.0 makes another wave.
        assert name != "pd" or max(_wave_distance(read[0], r) for r in read) < 0.01


def test_the_six_waves_lie_apart_and_a_copy_over_the_loop_lies_by_its_own():
    noise = 0.1 * np.random.default_rng(11).standard_normal(int(1.5 * SR))
    takes = {**{name: _wave(weights) for name, weights in TONES.items()}, "noise": noise}
    read = {name: _judge(take, name) for name, take in takes.items()}
    loop = {name: _judge(_noisy(take, LOOP_DBFS), name) for name, take in takes.items()}
    for path in (read, loop):
        for a in path:
            for b in path:
                assert a == b or _wave_distance(path[a], path[b]) >= 1.0, (a, b, _wave_distance(path[a], path[b]))
    # The noise of the loop is no property of the wave.
    assert _wave_distance(read["pd"], loop["pd"]) < 0.1


def test_a_noisy_copy_of_the_phase_distortion_is_another_wave_than_its_capture():
    pd = _wave(PD)
    group, judged = _o9(_results_over_the_loop(pd, _noisy(pd, LOOP_DBFS)))
    assert judged["ur22_score"] == 9 and group["ur22_score"] >= 9, judged["ur22_detail"]
    for db in (-70.0, -60.0, -40.0):
        group, judged = _o9(_results_over_the_loop(pd, _noisy(pd, db)))
        assert judged["ur22_score"] == 5 and group["ur22_score"] == 5, (db, judged["ur22_detail"])


def test_the_measures_of_a_held_sound_need_one_whole_frame():
    for measure in (lambda x: held_flatness(x, -80.0), lambda x: held_centroid(x, SR)):
        with pytest.raises(ValueError, match="shorter than one frame"):
            measure(np.zeros(2047, dtype=np.float32))
        assert measure(_wave({1: 1.0})[:2048]) >= 0.0


@pytest.mark.parametrize("analyzer", [OscWTMorphAnalyzer, OscWTStabilityAnalyzer, OscMotionAnalyzer])
def test_a_wave_that_stands_still_is_still_in_its_centroid(analyzer):
    # 0.85 to 0.90 it read: the ends of every 100 ms piece, each cut elsewhere in the period.
    still = analyzer().analyze(_wave(TONES["tri"]), SR, carrier_freq=C4)
    assert still["morph_smoothness"] > 0.999, still["detail"]
    # One that jumps between dark and bright is not smooth: under the 0.7 a nine asks for.
    dark, bright = _wave({1: 1.0}), _wave({12: 1.0})
    jumps = np.where((np.arange(dark.size) // (SR // 5)) % 2 == 0, dark, bright)
    rough = analyzer().analyze(jumps, SR, carrier_freq=C4)
    assert rough["morph_smoothness"] < 0.6 and analyzer().score(rough) < 9, rough["detail"]


def test_a_sound_that_stands_still_does_not_stray_and_one_that_opens_does():
    still = [held_course(take, SR) for take in _cuts(TONES["tri"], count=20)]
    assert max(c["centroid_cv"] for c in still) < 1e-3, still
    assert max(c["bandwidth_hz"] for c in still) - min(c["bandwidth_hz"] for c in still) < 1.0, still
    share = np.linspace(0.0, 1.0, _wave({1: 1.0}).size)
    opens = held_course((1 - share) * _wave({1: 1.0}) + share * _wave(TONES["saw"]), SR)
    assert opens["centroid_cv"] > 0.1 and opens["bandwidth_hz"] > still[0]["bandwidth_hz"], opens
