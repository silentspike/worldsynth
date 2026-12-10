"""What lies between the harmonics of a note: the measure of aliasing and of a slave that is not in sync."""
import numpy as np
import pytest

from audio_ears.analyzers.objective.harmonics import between_harmonics, folded_partial

SR = 48000
C4 = 261.6256


def _saw(f0, seconds=1.5, top_hz=20000.0, amplitude=0.2):
    """A saw made of its harmonics up to `top_hz`: nothing folds."""
    t = np.arange(int(seconds * SR)) / SR
    out = np.zeros(len(t))
    k = 1
    while k * f0 <= top_hz:
        out += np.sin(2 * np.pi * k * f0 * t) / k
        k += 1
    return amplitude * out


def test_a_sound_made_of_harmonics_alone_has_nothing_between_them():
    found = between_harmonics(_saw(C4), SR, C4)
    assert found["distance_db"] > 130.0
    assert found["f0_hz"] == pytest.approx(C4, abs=0.01)
    assert found["strongest_db"] == pytest.approx(20 * np.log10(0.2), abs=0.1)


def test_a_line_between_the_harmonics_is_found_at_its_level_and_place():
    t = np.arange(int(1.5 * SR)) / SR
    # Half way between harmonics 53 and 54 (13866 and 14128 Hz).
    line = 0.2 * 10 ** (-76.4 / 20) * np.sin(2 * np.pi * 13997.0 * t)
    found = between_harmonics(_saw(C4) + line, SR, C4)
    assert found["distance_db"] == pytest.approx(76.4, abs=0.3)
    assert found["at_hz"] == pytest.approx(13997.0, abs=1.0)


def test_a_line_within_six_hertz_of_a_harmonic_counts_as_that_harmonic():
    # The limit of the measure: what lies inside the lobe of a harmonic
    # cannot be told from it (13871 Hz is 5 Hz above harmonic 53).
    t = np.arange(int(1.5 * SR)) / SR
    close = 0.2 * 10 ** (-76.4 / 20) * np.sin(2 * np.pi * 13871.0 * t)
    assert between_harmonics(_saw(C4) + close, SR, C4)["distance_db"] > 110.0


def test_the_note_is_found_when_it_is_a_little_off_and_when_its_second_harmonic_is_stronger():
    found = between_harmonics(_saw(C4 * 2 ** (20 / 1200)), SR, C4)      # 20 cents sharp
    assert found["distance_db"] > 130.0
    t = np.arange(int(1.5 * SR)) / SR
    hollow = 0.01 * np.sin(2 * np.pi * C4 * t) + 0.2 * np.sin(2 * np.pi * 2 * C4 * t)
    assert between_harmonics(hollow, SR, C4)["distance_db"] > 130.0


def test_a_second_saw_that_runs_free_lies_between_the_harmonics():
    # A slave at 2.119 times the master, not in sync: its partials are no harmonics of the master.
    found = between_harmonics(_saw(C4) + _saw(C4 * 2.119), SR, C4)
    assert found["distance_db"] < 3.0
    assert found["at_hz"] == pytest.approx(C4 * 2.119, abs=2.0)


def test_a_saw_drawn_without_band_limit_folds_and_the_partial_that_folded_is_named():
    t = np.arange(int(1.5 * SR)) / SR
    f0 = 2093.0  # C7
    naive = 0.2 * (2.0 * ((t * f0) % 1.0) - 1.0)
    found = between_harmonics(naive, SR, f0)
    assert found["distance_db"] < 40.0
    k = folded_partial(found["at_hz"], found["f0_hz"], SR)
    assert k is not None and k * f0 > SR / 2


def test_hum_under_the_note_counts_only_inside_the_band():
    t = np.arange(int(1.5 * SR)) / SR
    rumble = 0.01 * np.sin(2 * np.pi * 8.0 * t)
    assert between_harmonics(_saw(C4) + rumble, SR, C4)["distance_db"] > 130.0          # under 20 Hz
    hum = 0.2 * 10 ** (-70 / 20) * np.sin(2 * np.pi * 50.0 * t)
    assert between_harmonics(_saw(C4) + hum, SR, C4)["distance_db"] == pytest.approx(70.0, abs=0.3)


def test_silence_and_a_scrap_are_refused():
    with pytest.raises(ValueError, match="too short"):
        between_harmonics(np.zeros(1000), SR, C4)
    with pytest.raises(ValueError):
        between_harmonics(np.zeros(SR), SR, C4)
