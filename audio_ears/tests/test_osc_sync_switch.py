"""O10 hard sync and O23 engine switch: analyzers that can fail (audit 2026-11-25, K1, K3, K4, K8)."""
import numpy as np
import pytest

from audio_ears.suites.osc_analyzers import OscEngineSwitchAnalyzer, OscSyncAnalyzer
from audio_ears.suites.osc_test_registry import NOT_BUILT, RECORDINGS

SR = 48000
C4 = 261.6256


def _harmonic(f0, seconds, weights):
    t = np.arange(int(seconds * SR)) / SR
    return sum(w * np.sin(2 * np.pi * k * f0 * t) for k, w in weights.items())


def _saw(f0, seconds=2.0, amplitude=0.2):
    return amplitude * _harmonic(f0, seconds, {k: 1.0 / k for k in range(1, int(20000 / f0) + 1)})


# ── O10 ──

def test_a_slave_in_sync_scores_and_one_that_runs_free_does_not():
    analyzer = OscSyncAnalyzer()
    # In sync the sound has the master's period: any set of the master's harmonics.
    synced = 0.2 * _harmonic(C4, 2.0, {k: 1.0 / (1 + abs(k - 2.119 * 2)) for k in range(1, 70)})
    locked = analyzer.analyze_and_score(synced, SR, master_freq=C4)
    assert locked["score"] == 10.0 and locked["between_harmonics_db"] > 100.0

    free = analyzer.analyze_and_score(_saw(C4) + _saw(C4 * 2.119), SR, master_freq=C4)
    assert free["score"] < 1.0
    assert "largest line between the master's harmonics" in free["detail"]
    assert "look in src/dsp/oscillator.zig" in free["detail"]


def test_a_reset_that_folds_at_76_db_misses_the_nine_inside_the_engine_and_meets_it_over_the_loop():
    t = np.arange(2 * SR) / SR
    folded = _saw(C4) + 0.2 * 10 ** (-76.4 / 20) * np.sin(2 * np.pi * 13997.0 * t)
    inside = OscSyncAnalyzer().analyze_and_score(folded, SR, master_freq=C4)
    assert inside["score"] == pytest.approx(7.64, abs=0.1)
    assert inside["between_at_hz"] == pytest.approx(13997.0, abs=1.0)
    over_loop = OscSyncAnalyzer().analyze_and_score(folded, SR, master_freq=C4, path="ur22")
    assert over_loop["score"] == pytest.approx(9.14, abs=0.1)


def test_the_sync_takes_stay_inside_what_the_controls_reach():
    takes = {name: spec for name, spec in RECORDINGS.items() if spec.group == "O10-HardSync"}
    assert len(takes) == 8
    for name, spec in takes.items():
        assert abs(spec.extra_setup["osc2_detune"]) <= 100.0, name      # param.zig: osc2_detune ±100 ct
        assert spec.extra_setup["osc2_octave"] in (-3, -2, -1, 0, 1, 2, 3), name
    assert RECORDINGS["osc_sync_off"].role == "baseline" and RECORDINGS["osc_sync_off"].extra_setup["osc2_sync"] == 0
    # All but the plain octave are no whole multiple of the master: only a sync that works makes them harmonic.
    odd = [n for n, spec in takes.items() if spec.extra_setup["osc2_detune"] != 0.0]
    assert len(odd) == 7


# ── O23 ──

def _switched(kind):
    """A sine that becomes a brighter wave in the middle of three seconds."""
    seconds = 3.0
    n = int(seconds * SR)
    sine = 0.2 * _harmonic(C4, seconds, {1: 1.0})
    bright = 0.2 * _harmonic(C4, seconds, {1: 1.0, 2: 0.5, 3: 0.33})
    mid = n // 2 + 137
    if kind == "crossfade":
        fade = np.clip((np.arange(n) - mid) / (0.01 * SR) + 0.5, 0.0, 1.0)
        return sine * (1 - fade) + bright * fade
    out = np.concatenate([sine[:mid], bright[mid:]])
    if kind == "jump":
        out[mid:] = 0.2 * _harmonic(C4, seconds, {1: 1.0, 2: 0.5, 3: 0.33})[:n - mid]  # the phase starts anew: a jump
        out[mid] += 0.1
    elif kind == "gap":
        out[mid:mid + int(0.03 * SR)] = 0.0
    return out


def test_an_engine_that_is_faded_over_scores_a_ten():
    result = OscEngineSwitchAnalyzer().analyze_and_score(_switched("crossfade"), SR, expected_hz=C4)
    assert result["score"] >= 9.5, result["detail"]


def test_a_jump_of_the_wave_at_the_switch_is_found():
    result = OscEngineSwitchAnalyzer().analyze_and_score(_switched("jump"), SR, expected_hz=C4)
    # A burst 20 dB under the sound, 40 dB over what a 9 allows: two points down.
    assert result["score"] < 8.0
    assert "loudest millisecond above 6 kHz at the switch" in result["detail"]
    assert result["burst_db"] > -40.0


def test_a_gap_at_the_switch_is_found():
    result = OscEngineSwitchAnalyzer().analyze_and_score(_switched("gap"), SR, expected_hz=C4)
    assert result["score"] < 3.0
    assert "lowest level at the switch" in result["detail"]


def test_a_take_without_a_switch_shows_none():
    # What O23 recorded until 2026-11-25: one engine from the first sample to the last.
    result = OscEngineSwitchAnalyzer().analyze_and_score(0.2 * _harmonic(C4, 3.0, {1: 1.0}), SR, expected_hz=C4)
    assert result["score"] == 10.0 and result["level_change_db"] == pytest.approx(0.0, abs=0.01)


# ── what the engine does not do yet ──

def test_takes_of_what_is_not_built_are_marked_with_their_reason():
    # 9: osc_noise_keytrack is built and measured (O17), so are the two takes of a voice limit (O22).
    assert len(NOT_BUILT) == 9
    assert not {"osc_voicesteal", "osc_chord_steal_fast"} & set(NOT_BUILT)
    assert "osc_noise_keytrack" not in NOT_BUILT and RECORDINGS["osc_noise_keytrack"].not_built is None
    for name, (why, issue) in NOT_BUILT.items():
        assert RECORDINGS[name].not_built == (why, issue)
        assert why and (issue is None or issue > 0)
    assert all(RECORDINGS[f"osc_mpe_{s}"].not_built[1] == 541 for s in ("pressure", "slide", "bend", "combo"))
