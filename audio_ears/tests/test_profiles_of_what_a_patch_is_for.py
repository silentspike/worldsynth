"""Four target profiles written from what their patches are for, and the
measures they need: the formants of a vowel, the highs, every note of a chord,
the peak, the series of a saw. Each with a sound that must miss its profile."""
import numpy as np
import pytest

from audio_ears.core import profiles
from audio_ears.core.patch_engine import load_pack
from audio_ears.stimuli.speech import synthetic_vowel
from audio_ears.suites import golden_runner

SR = 48000
NEW = {"vocal_stab": "vocal_vowel", "sallenkey_airy_chord": "chord_airy",
       "topology_shootout": "saw_open_lowpass", "abuse_automation": "stack_full"}


def patch_named(name):
    return next(p for p in load_pack()["patches"] if p["id"] == name)


def saw(note, seconds=1.0, level=0.2):
    """1/n up to Nyquist, no aliases."""
    t, hz = np.arange(int(seconds * SR)) / SR, profiles.midi_hz(note)
    return level * sum(np.sin(2 * np.pi * n * hz * t) / n for n in range(1, int(SR / 2 / hz) + 1))


def svf_low_pass(x, cutoff_hz, resonance):
    """The recurrence of src/dsp/filter.zig, sample by sample."""
    g, k = np.tan(np.pi * cutoff_hz / SR), 2.0 - 2.0 * resonance
    a1 = 1.0 / (1.0 + g * (g + k))
    s1 = s2 = 0.0
    out = np.empty_like(x)
    for i, v in enumerate(x):
        v3 = v - s2
        v1 = a1 * s1 + g * a1 * v3
        v2 = s2 + g * a1 * s1 + g * g * a1 * v3
        s1, s2 = 2 * v1 - s1, 2 * v2 - s2
        out[i] = v2
    return out


def held(profile, x, notes, expected=None):
    return profiles.match_named(profile, profiles.profile_metrics(x, x, SR, notes=notes), expected)


def test_each_of_the_four_patches_names_its_profile():
    for patch, profile in NEW.items():
        assert patch_named(patch)["target_profile"] == profile
        assert profile in profiles.load_target_profiles()


def test_the_vowels_along_the_morph_are_the_ones_of_the_filter():
    for morph, want in ((0.0, (730, 1090)), (0.25, (530, 1840)), (0.5, (270, 2290)), (0.75, (570, 840)), (1.0, (300, 870))):
        assert profiles.vowel_formants(morph, 1000.0) == pytest.approx(want)
    # Halfway from A to E geometrically; twice the cutoff, the cube root of two higher.
    assert profiles.vowel_formants(0.125, 1000.0) == pytest.approx(((730 * 530) ** 0.5, (1090 * 1840) ** 0.5))
    assert profiles.vowel_formants(0.0, 2000.0) == pytest.approx((730 * 2 ** (1 / 3), 1090 * 2 ** (1 / 3)))


def test_an_a_is_found_at_the_pitches_of_the_stab_and_another_vowel_is_none():
    want = golden_runner.expected_of("vowel", patch_named("vocal_stab"), {}, 60, SR)
    assert want == pytest.approx({"formant_1_hz": 730, "formant_2_hz": 1090})
    rules = {k: v for k, v in profiles.load_target_profiles()["vocal_vowel"].items() if k.startswith("formant")}
    # An O on D4 is left out: its harmonics nearest to the formants, 587 and 881 Hz, lie within the limits of an A.
    # On C4, three of the four notes of the stab, it does not pass, and the median of the notes decides.
    for note, vowels in ((60, "aeiou"), (62, "aeiu")):
        for vowel in vowels:
            x = synthetic_vowel(vowel, 0.6, profiles.midi_hz(note), SR).astype(np.float64)
            m = profiles.profile_metrics(x, x, SR, notes=[(0.0, 0.5, note)])
            result = profiles.match_profile(rules, m, want)
            assert result["missing"] == []
            assert (result["match_pct"] == 100.0) == (vowel == "a"), (note, vowel, result)


def voiced(f0, formants, gains, bandwidth=50.0):
    """A held note whose harmonics follow resonances at `formants`."""
    t = np.arange(int(0.6 * SR)) / SR
    out = sum(sum(g / (1 + ((h * f0 - fc) / bandwidth) ** 2) for fc, g in zip(formants, gains)) * np.sin(2 * np.pi * h * f0 * t)
              for h in range(1, int(4000 / f0)))
    return 0.3 * out / np.max(np.abs(out))


def test_f1_is_the_lower_formant_also_where_f2_is_louder():
    f0 = profiles.midi_hz(48)
    for f1, f2 in ((570.0, 840.0), (300.0, 870.0)):  # O and U, F2 6 dB over F1
        x = voiced(f0, (f1, f2, 2410.0), (1.0, 2.0, 0.3))
        m = profiles.profile_metrics(x, x, SR, notes=[(0.0, 0.6, 48)])
        assert abs(m["formant_1_hz"] - f1) <= 0.5 * f0 + 50, m["formant_1_hz"]
        assert abs(m["formant_2_hz"] - f2) <= 0.5 * f0 + 50, m["formant_2_hz"]


def test_the_series_behind_the_low_pass_is_what_the_filter_gives():
    """The formula against the filter's own recurrence, a saw through it."""
    for cutoff, resonance in ((2000.0, 0.5), (800.0, 0.0), (6000.0, 0.8)):
        x = svf_low_pass(saw(60, 0.6), cutoff, resonance)
        m = profiles.profile_metrics(x, x, SR, notes=[(0.0, 0.6, 60)])
        want = profiles.saw_through_svf(profiles.midi_hz(60), cutoff, resonance, SR)
        assert (m["harmonic_2_db_rel"], m["harmonic_3_db_rel"]) == pytest.approx(want, abs=0.05), (cutoff, resonance)


def test_a_saw_behind_the_open_filter_keeps_its_series_a_square_or_a_shut_filter_does_not():
    want = golden_runner.expected_of("saw_through_svf", patch_named("topology_shootout"), {}, 60, SR)
    assert (want["harmonic_2_db_rel"], want["harmonic_3_db_rel"]) == pytest.approx((-5.8, -9.0), abs=0.05)
    notes, x = [(0.0, 0.6, 60)], saw(60, 0.6)
    assert held("saw_open_lowpass", svf_low_pass(x, 2000.0, 0.5), notes, want)["match_pct"] == 100.0
    assert held("saw_open_lowpass", svf_low_pass(x, 400.0, 0.0), notes, want)["match_pct"] < 100.0
    square = 0.2 * np.sign(np.sin(2 * np.pi * profiles.midi_hz(60) * np.arange(len(x)) / SR))
    assert held("saw_open_lowpass", svf_low_pass(square, 2000.0, 0.5), notes, want)["match_pct"] < 100.0


def test_a_model_says_nothing_about_a_variant_that_moves_the_filter():
    pack = load_pack()
    for patch, model in (("vocal_stab", "vowel"), ("topology_shootout", "saw_through_svf")):
        for name, variant in pack["render_variants"].items():
            got = golden_runner.expected_of(model, patch_named(patch), variant, 60, SR)
            assert (got is not None) == (name == "dry"), (patch, name)
    # Its rules are missing then, not met.
    m = {"fundamental_db_rel": 0.0, "harmonic_2_db_rel": -5.8, "harmonic_3_db_rel": -9.0}
    result = profiles.match_named("saw_open_lowpass", m, None)
    assert result["missing"] == ["harmonic_2_db_rel", "harmonic_3_db_rel"] and len(result["met"]) == 1


def chord_of(patch):
    pack = load_pack()
    return golden_runner.note_spans(pack["midi_patterns"][patch_named(patch)["midi_pattern_id"]])


def test_only_the_notes_nothing_else_stands_in_for_are_asked():
    assert profiles.notes_of_their_own([48, 55, 60, 64]) == [48, 55, 64]
    assert profiles.notes_of_their_own([n for _, _, n in chord_of("abuse_automation")]) == [36, 40, 43]


def test_each_note_of_its_own_is_missed_when_it_is_not_there():
    for patch, level in (("sallenkey_airy_chord", 0.1), ("abuse_automation", 0.03)):
        notes = [(0.0, 1.0, n) for _, _, n in chord_of(patch)]
        chord = [n for _, _, n in notes]
        full = sum(saw(n, 1.0, level) for n in chord)
        assert profiles.profile_metrics(full, full, SR, notes=notes)["weakest_note_db"] >= -12.0
        for gone in profiles.notes_of_their_own(chord):
            gap = full - saw(gone, 1.0, level)
            assert profiles.profile_metrics(gap, gap, SR, notes=notes)["weakest_note_db"] < -20.0, (patch, gone)


def test_open_highs_are_told_from_a_closed_filter():
    notes = [(0.0, 1.0, n) for _, _, n in chord_of("sallenkey_airy_chord")]
    chord = sum(saw(n, 1.0, 0.1) for _, _, n in notes)
    air = {hz: profiles.profile_metrics(x, x, SR, notes=notes)["air_ratio_db"]
           for hz in (6000.0, 1000.0) for x in [svf_low_pass(chord, hz, 0.1)]}
    assert air[6000.0] >= -40.0 > air[1000.0], air


def test_the_attack_of_the_two_envelopes_is_what_the_profiles_say():
    """Straight lines, up in `attack`, down to `sustain` in `decay`, as the comments of the profiles have them."""
    def ratio(attack, decay, sustain, seconds):
        t = np.arange(int(seconds * SR)) / SR
        env = np.interp(t, [0.0, attack, attack + decay], [0.0, 1.0, sustain])
        x = env * np.sin(2 * np.pi * 1000.0 * t)
        return profiles.profile_metrics(x, x, SR, notes=[(0.0, seconds, 83)])["attack_sustain_ratio"]
    assert ratio(0.01, 0.4, 0.5, 0.25) == pytest.approx(1.2, abs=0.2)
    assert ratio(0.2, 0.5, 0.6, 8.0) == pytest.approx(-12.0, abs=1.5)
    assert ratio(0.01, 0.5, 0.6, 8.0) > 3.0


def test_the_peak_is_that_of_the_louder_channel_and_one_over_the_packs_limit_fails():
    left, right = np.zeros(SR), np.zeros(SR)
    left[100], right[200] = 0.5, -0.96
    peak = profiles.profile_metrics(left, right, SR)["peak_dbfs"]
    assert peak == pytest.approx(20 * np.log10(0.96))
    limit = profiles.load_target_profiles()["stack_full"]["peak_dbfs"]
    assert profiles.match_profile({"peak_dbfs": limit}, {"peak_dbfs": peak})["match_pct"] == 0.0
    assert profiles.match_profile({"peak_dbfs": limit}, {"peak_dbfs": 20 * np.log10(0.94)})["match_pct"] == 100.0
