"""The target profiles are read and counted against a recording's metrics (#535)."""
import numpy as np
import pytest

from audio_ears.core import profiles


def test_each_constraint_is_counted_and_a_missing_metric_is_listed_not_met():
    profile = {"_description": "x", "crest_factor": ">= 6", "harsh_ratio_db": "<= 3", "overall_coherence": "<= 0.7"}
    result = profiles.match_profile(profile, {"crest_factor": 7.0, "harsh_ratio_db": 4.5})
    assert result["match_pct"] == 50.0
    assert result["missing"] == ["overall_coherence"]
    assert len(result["met"]) == 1 and len(result["failed"]) == 1


def test_a_constraint_that_is_not_a_comparison_is_refused():
    with pytest.raises(ValueError):
        profiles.match_profile({"crest_factor": "loud"}, {"crest_factor": 1.0})


def test_every_profile_of_the_file_is_well_formed_and_known_by_name():
    for name, profile in profiles.load_target_profiles().items():
        result = profiles.match_named(name, {})
        assert result["match_pct"] is None  # nothing measured, nothing counted
        assert len(result["missing"]) == len([k for k in profile if not k.startswith("_")])
    with pytest.raises(KeyError):
        profiles.match_named("no_such_profile", {})


def test_the_played_fundamental_is_measured_where_it_is_not_the_strongest_partial():
    sr = 48000
    t = np.arange(sr) / sr
    f0 = profiles.midi_hz(45)  # A2, 110 Hz
    # The second harmonic 6 dB over the fundamental: the strongest peak is not f0.
    x = 0.25 * np.sin(2 * np.pi * f0 * t) + 0.5 * np.sin(2 * np.pi * 2 * f0 * t)
    m = profiles.profile_metrics(x, x, sr, f0_hz=f0)
    assert abs(m["fundamental_db_rel"] - (-6.02)) < 0.3
    assert abs(m["harmonic_2_db_rel"] - 6.02) < 0.3
    assert m["overall_coherence"] is not None


def _tone(f0, seconds, sr, h2_db=-6.0):
    t = np.arange(int(seconds * sr)) / sr
    return 0.4 * np.sin(2 * np.pi * f0 * t) + 0.4 * 10 ** (h2_db / 20) * np.sin(2 * np.pi * 2 * f0 * t)


def _line(order, sr):
    notes, parts, at = [], [], 0.0
    for note in order:
        parts.append(_tone(profiles.midi_hz(note), 0.75, sr))
        notes.append((at, at + 0.75, note))
        at += 0.75
    return np.concatenate([np.zeros(int(0.3 * sr)), *parts, np.zeros(int(0.2 * sr))]), notes


def test_a_bass_line_has_its_fundamental_measured_note_by_note():
    # C2 three times and G1 once, every note's fundamental the strongest of
    # its partials. Over the whole line the lowest note's fundamental
    # depends on where in the line it falls (the window weighs the middle):
    # the same notes in another order gave another value.
    sr = 48000
    for order in ((36, 36, 31, 36), (31, 36, 36, 36)):
        x, notes = _line(order, sr)
        m = profiles.profile_metrics(x, x, sr, notes=notes)
        assert m["notes_measured"] == 4
        assert abs(m["fundamental_db_rel"]) < 0.3
        assert abs(m["harmonic_2_db_rel"] - (-6.0)) < 0.3
    whole = [profiles.profile_metrics(x, x, sr, f0_hz=profiles.midi_hz(31))["fundamental_db_rel"]
             for x, _ in (_line((36, 36, 31, 36), sr), _line((31, 36, 36, 36), sr))]
    assert abs(whole[0] - whole[1]) > 1.0, whole


def test_the_attack_is_taken_from_the_onset_and_the_crest_factor_is_in_db():
    # A plucked sine after 0.3 s of silence: decaying with 20 ms.
    sr = 48000
    t = np.arange(int(0.5 * sr)) / sr
    pluck = np.sin(2 * np.pi * 440.0 * t) * np.exp(-t / 0.02)
    x = np.concatenate([np.zeros(int(0.3 * sr)), pluck])
    m = profiles.profile_metrics(x, x, sr, notes=[(0.0, 0.5, 69)])
    assert m["attack_sustain_ratio"] > 20.0  # the sustain from 100 ms on is 5 time constants down
    # Steady sine: peak over RMS is sqrt(2), 3.01 dB.
    s = np.concatenate([np.zeros(int(0.3 * sr)), np.sin(2 * np.pi * 440.0 * np.arange(sr) / sr)])
    m = profiles.profile_metrics(s, s, sr, notes=[(0.0, 1.0, 69)])
    assert abs(m["crest_factor_db"] - 3.01) < 0.1
    assert abs(m["attack_sustain_ratio"]) < 0.1


def test_a_patch_an_octave_down_has_its_fundamental_where_it_sounds():
    from audio_ears.suites.golden_runner import _profile_match
    sr = 48000
    # Played C2, sounding C1: a saw-like tone on 32.7 Hz.
    t = np.arange(int(0.75 * sr)) / sr
    f0 = profiles.midi_hz(24)
    tone = sum(np.sin(2 * np.pi * k * f0 * t) / k for k in range(1, 12))
    x = np.concatenate([np.zeros(int(0.3 * sr)), tone, np.zeros(int(0.2 * sr))])
    patch = {"target_profile": "bass_massive", "synth": {"oscillators": [{"level": 1.0, "octave": -1}]}}
    pattern = {"notes": [{"bar": 1, "beat": 1, "note": 36, "length_beats": 1.5}]}
    prof = _profile_match(patch, pattern, x, x, sr)
    assert not any(f.startswith("fundamental_db_rel") for f in prof["failed"]), prof
