"""A chord, a mix or a take at another rate that comes back over the loop 20 dB too soft fails the run.

The suite's own reading of the copy takes the level of the whole out: the notes
of a chord are held against the engine's capture, the parts of a mix against a
lone saw over the same loop, the takes of the sample rates against noise over it. What is left to see a copy that is too soft is the
comparison with the capture (UR22_LEVEL_TOLERANCE_DB), so this goes the whole
way, from the takes to Gate D.
"""
import numpy as np
import pytest

from audio_ears.core import calibrate, capture, path_scoring
from audio_ears.core.gates import evaluate_gate_d
from audio_ears.suites import oscillators
from audio_ears.tests.test_chord_notes import SR, TAKES, chord
from audio_ears.tests.test_mix_parts import MIXES, mix
from audio_ears.tests.test_rate_consistency import _noise, _saw

RATES = {f"osc_sr_{rate}": rate for rate in (44100, 48000, 96000)}

CALIBRATION = {"ur22_level_offset": 0.0, "ur22_noise_floor_db": -90.0}


def _over_the_loop(monkeypatch, name, gain_db):
    """The result of the take `name` and Gate D, when the loop gives every take back `gain_db` off its level."""
    rate = RATES.get(name, SR)
    if name in RATES:
        takes = {name: _saw(rate), f"cal_resp_{rate}": _noise(rate)}
    else:
        takes = {n: (chord(n) if n in TAKES else mix(n)).astype(np.float32) for n in {name, "osc_mix_1osc"}}

    def copy(n, sr=SR, calibration=None):
        if n not in takes:
            return None
        back = takes[n] * np.float32(10.0 ** (gain_db / 20.0))
        return back, back, rate

    monkeypatch.setattr(oscillators, "_load", lambda n: (takes.get(n, np.zeros(0, np.float32)), rate))
    monkeypatch.setattr(calibrate, "recalibrate_ur22", lambda calibration: None)
    monkeypatch.setattr(capture, "load_ur22_segment", copy)
    monkeypatch.setattr(path_scoring, "load_ur22_segment", copy)
    monkeypatch.setattr(path_scoring, "_steady_sides_from_capture", lambda n, sr=SR: (takes[n][int(0.3 * sr):],) * 2)
    monkeypatch.setattr(path_scoring, "get_ur22_alignment", lambda n: None)
    result = {"name": name, "suite": "oscillators", "gate": "quality", "objective_score": 10, "passed": True}
    calibration = dict(CALIBRATION)
    oscillators._add_ur22_scores([result], calibration)
    path_scoring.fail_silent_copies([result], {}, calibration)
    path_scoring.attach_ur22_scores([result], {name: [name]}, calibration)
    return result, evaluate_gate_d(calibration, [], [result])


@pytest.mark.parametrize("name", [*TAKES, *MIXES, *RATES])
def test_a_copy_20_db_too_soft_fails_and_one_at_its_level_passes(monkeypatch, name):
    result, gate = _over_the_loop(monkeypatch, name, 0.0)
    assert gate.passed and result["ur22_score"] >= 9, (result, gate.summary)
    result, gate = _over_the_loop(monkeypatch, name, -20.0)
    assert not gate.passed, (result, gate.summary)
    assert "level off by 20.0dB" in result["ur22_verify_worst"], result
