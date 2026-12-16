"""A key that has to be silent is judged on its copy by what the loop can tell, and a quiet tone there is still red."""
import numpy as np

from audio_ears.core.checks import INTERNAL, UR22
from audio_ears.suites import tuning

SR = 48000
KEYS = {"tuning_map_62": tuning.C4_JUST * 9.0 / 8.0, "tuning_map_65": tuning.C4_JUST * 4.0 / 3.0}


class Copies:
    """The takes of 4-KeyboardMapping; the key left out holds `tone_db` (effective) in the noise of a loop."""

    def __init__(self, path, tone_db, noise_db, tone_hz):
        self.path, self.tone_db, self.noise_db, self.tone_hz = path, tone_db, noise_db, tone_hz

    def limit(self, internal, ur22):
        return ur22 if self.path == UR22 else internal

    def mono(self, name):
        t = np.arange(SR) / SR
        noise = 10.0 ** (self.noise_db / 20.0) * np.random.default_rng(1).standard_normal(SR) if self.noise_db else 0.0
        if name in KEYS:
            return 0.1 * np.sin(2 * np.pi * KEYS[name] * t) + noise, SR
        tone = 0.0 if self.tone_db is None else np.sqrt(2.0) * 10.0 ** (self.tone_db / 20.0) * np.sin(2 * np.pi * self.tone_hz * t)
        return tone + noise + np.zeros(SR), SR


def score(path, tone_db=None, noise_db=None, tone_hz=277.2):
    silent = [r for r in tuning.judge_mapping(Copies(path, tone_db, noise_db, tone_hz)) if "its level" in r.what]
    assert len(silent) == 1
    return silent[0].score


def test_the_loop_alone_is_silent_on_the_copy_and_would_not_be_inside_the_engine():
    assert score(UR22, noise_db=-99.5) == 10.0
    assert score(INTERNAL, noise_db=-99.5) < 9.0
    assert score(INTERNAL) == 10.0


def test_what_the_loop_wanders_below_hearing_is_no_key_that_sounds():
    assert score(UR22, -88.0, -99.5, tone_hz=4.0) == 10.0
    assert score(UR22, -85.0, -99.5, tone_hz=40.0) < 9.0
    assert score(INTERNAL, -88.0, tone_hz=4.0) < 9.0


def test_a_key_that_sounds_is_red_however_quiet():
    # A played key, and tones that stand only a little over the noise.
    for tone_db in (-20.0, -60.0, -85.0):
        assert score(UR22, tone_db, -99.5) < 9.0, tone_db
    assert score(INTERNAL, -95.0) < 9.0
