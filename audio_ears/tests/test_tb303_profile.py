"""The target profile tb303_acid against Stinchcombe's TB-303 ladder with
the 303's input pair (#444)."""
import numpy as np

from audio_ears.core import profiles, tb303_model


def test_without_resonance_far_under_the_cutoff_the_ladder_leaves_a_saw():
    # The ladder falls gently from far below its cutoff: 20 kHz for C2.
    fund, h2, h3 = tb303_model.partials_rel(36, 20000.0, 0.0)
    assert fund == 0.0
    assert abs(h2 - (-6.02)) < 0.1 and abs(h3 - (-9.54)) < 0.1


def test_the_input_pair_lowers_the_resonance_peak_and_leaves_the_partials_below():
    # 800 Hz, 0.85, C3: linear the peak stands 8.9 dB over the fundamental
    # of C4; the pair at the circuit's level brings it down.
    lin = tb303_model.partials_rel(60, 800.0, 0.85)
    driven = tb303_model.partials_rel_driven(60, 800.0, 0.85)
    small = tb303_model.partials_rel_driven(60, 800.0, 0.85, a=1e-3)
    assert lin[0] < driven[0] - 3.0
    # At a tiny level the pair is linear: the driven solve is the linear model.
    for a, b in zip(small, lin):
        assert abs(a - b) < 0.05
    assert abs(driven[1] - lin[1]) < 0.3  # harmonic 2 lies below the peak


def test_the_stored_reference_is_what_the_model_gives():
    ref = tb303_model.reference_for("diode_acid_lead", 800.0, 0.85)
    assert ref is not None and len(ref) >= 3
    note = min(ref)
    for stored, solved in zip(ref[note], tb303_model.partials_rel_driven(note, 800.0, 0.85)):
        assert abs(stored - solved) < 0.01
    # Other filter settings have no stored values.
    assert tb303_model.reference_for("diode_acid_lead", 3000.0, 0.85) is None


def test_every_note_is_held_against_the_model_for_that_note():
    profile = {"_model": "tb303", "per_note_partials": "model ± 1.5"}
    ref = {48: (-0.5, -5.3, -7.3), 62: (-5.0, -5.0, -6.4)}
    near = {"per_note_partials": [(48, -0.4, -5.0, -7.0), (62, -5.4, -5.0, -6.3)]}
    assert profiles.match_profile(profile, near, {"per_note_partials": ref})["match_pct"] == 100.0
    # One note without its peak (the old diode: 0 dB where the 303 gives -5) fails.
    flat = {"per_note_partials": [(48, -0.4, -5.0, -7.0), (62, 0.0, -4.4, -6.4)]}
    result = profiles.match_profile(profile, flat, {"per_note_partials": ref})
    assert result["match_pct"] == 0.0 and "note 62 fundamental" in result["failed"][0]
    # Without the model's values the rule is missing, not met.
    assert profiles.match_profile(profile, near)["missing"] == ["per_note_partials"]


def test_profile_metrics_give_each_note_alone():
    sr = 48000
    notes = [(0.0, 0.5, 48), (0.6, 1.1, 55)]
    x = np.zeros(int(1.2 * sr))
    for start, end, note in notes:
        f0 = profiles.midi_hz(note)
        t = np.arange(int((end - start) * sr)) / sr
        seg = 0.1 * np.sin(2 * np.pi * f0 * t) + 0.05 * np.sin(2 * np.pi * 2 * f0 * t)
        x[int(start * sr):int(start * sr) + len(seg)] = seg
    x[0] = 1e-3
    per = profiles.profile_metrics(x, x, sr, notes=notes)["per_note_partials"]
    assert [p[0] for p in per] == [48, 55]
    for _, fund, h2, _ in per:
        assert abs(fund) < 0.1 and abs(h2 - (-6.02)) < 0.3
