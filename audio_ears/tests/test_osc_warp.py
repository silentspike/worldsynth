"""O13 warp: a warp is scored by the harmonics it moves and how clean it stays (#530, 2026-11-26).

The analyzer scored a warp by how little the magnitude spectra of the
warped and the unwarped saw correlated: the aliases of a warp read from the
table made them differ, and a clean warp on the naive wave scored 5.
"""
import numpy as np

from audio_ears.suites.osc_analyzers import OscWarpAnalyzer

SR = 48000
C4 = 261.6256


def _wave(f0, weights, seconds=1.5, amplitude=0.2):
    t = np.arange(int(seconds * SR)) / SR
    return amplitude * sum(w * np.sin(2 * np.pi * k * f0 * t + 0.3 * k) for k, w in weights.items())


def _saw(f0=C4):
    return _wave(f0, {k: 1.0 / k for k in range(1, int(20000 / f0) + 1)})


def _pulse(f0=C4, width=0.7):
    # The band-limited pulse of that width: what a PWM makes of a square.
    return _wave(f0, {k: abs(np.sin(np.pi * k * width)) / k for k in range(1, int(20000 / f0) + 1)})


def _score(signal, variant, path="internal"):
    return OscWarpAnalyzer().analyze_and_score(signal, SR, ref_signal=_saw(), warp_variant=variant,
                                               expected_freq=C4, path=path)


def test_a_clean_warp_that_moves_its_harmonics_scores_ten():
    got = _score(_pulse(), "pwm")
    assert got["shape_change_db"] > -14.0
    assert got["between_harmonics_db"] > 100.0
    assert got["score"] == 10.0


def test_a_warp_that_moves_its_harmonics_but_folds_back_is_held_to_the_promise_of_cleanliness():
    t = np.arange(int(1.5 * SR)) / SR
    folded = _pulse() + 0.2 * 10 ** (-60 / 20) * np.sin(2 * np.pi * 13997.0 * t)
    got = _score(folded, "pwm")
    assert got["shape_change_db"] > -14.0
    assert got["score"] < 9.0
    assert "largest line between the harmonics" in got["detail"]
    # Over the UR22 the limit is 75 dB: 60 misses it there too.
    assert _score(folded, "pwm", path="ur22")["score"] < 9.0


def test_a_warp_that_keeps_the_shape_does_not_score_and_a_later_start_is_the_same_shape():
    later = np.roll(_saw(), 37) * 1.3
    got = _score(later, "bend_pos")
    assert got["shape_change_db"] < -60.0
    assert got["score"] < 5.0


def test_a_warp_that_moves_only_the_phases_of_a_saw_is_seen():
    # A bend at half its amount: the saw's harmonics keep their levels (to
    # 0.14 dB) and change their phases.
    t = np.arange(int(1.5 * SR)) / SR
    phase = (C4 * t + 0.1) % 1.0
    # Not band-limited: the test is of the shape, the harmonics above 20 kHz do not enter it.
    bent = 0.2 * (2.0 * phase ** 2.5 - 1.0)
    got = OscWarpAnalyzer().analyze_and_score(bent, SR, ref_signal=0.2 * (2.0 * phase - 1.0), warp_variant="bitcrush",
                                              expected_freq=C4, path="internal")
    assert got["shape_change_db"] > -14.0


def test_a_lo_fi_warp_alone_is_scored_by_the_products_of_its_steps_and_behind_another_by_the_shape():
    t = np.arange(int(1.5 * SR)) / SR
    rng = np.random.default_rng(7)
    # Steps that spread: noise all over the spectrum, 10 dB under the saw.
    crushed = _saw() + 0.2 * 10 ** (-10 / 20) * rng.standard_normal(len(t))
    got = _score(crushed, "bitcrush")
    assert got["between_harmonics_db"] < 70.0
    assert got["score"] == 10.0
    # Behind a mirror: the shape, no cleanliness.
    folded = _pulse() + 0.2 * 10 ** (-40 / 20) * np.sin(2 * np.pi * 13997.0 * t)
    both = _score(folded, "dual_mirror_quantize")
    assert "between_harmonics_db" not in both
    assert both["score"] == 10.0


def _with_products(level_db, f0=C4):
    # A saw with lines between its harmonics, as the steps of a bitcrush leave them.
    rng = np.random.default_rng(11)
    t = np.arange(int(1.5 * SR)) / SR
    lines = sum(np.sin(2 * np.pi * f * t) for f in rng.uniform(500.0, 19000.0, 12))
    return _saw(f0) + 0.2 * 10 ** (level_db / 20) * lines


def test_a_bitcrush_is_judged_by_its_products_above_the_floor_of_the_path():
    # Its largest line 60 dB under the strongest harmonic, as in the engine:
    # 10 inside it, 9 over the UR22, whose floor lies higher.
    assert _score(_with_products(-60.0), "bitcrush")["score"] == 10.0
    assert _score(_with_products(-60.0), "bitcrush", path="ur22")["score"] >= 9.0
    # A "bitcrush" that leaves the saw clean does nothing.
    assert _score(_saw(), "bitcrush")["score"] < 9.0
    assert _score(_saw(), "quantize", path="ur22")["score"] < 9.0
