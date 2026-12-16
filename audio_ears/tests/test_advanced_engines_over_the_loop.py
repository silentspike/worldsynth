"""The single tests of advanced_engines are judged on their copies too: by the analysis of the capture, and as strict."""
import numpy as np
import pytest

import audio_ears.core.capture as capture
from audio_ears.core import genome_model
from audio_ears.suites import advanced_engines as suite
from audio_ears.suites.advanced_test_registry import AGGREGATES, RECORDINGS

SR = 48000
# The gain and the noise of a loop, as calibrated in a run of this suite.
CALIBRATION = {"gain_offset_db": -5.92, "ur22_noise_floor_db": -99.5}
SINGLE = [name for name, spec in RECORDINGS.items() if spec.role != "baseline" and not AGGREGATES[spec.group].informational]


def copy_of(x: np.ndarray, seed: int = 3, gain_db: float = -5.92) -> np.ndarray:
    """What the loop makes of a take: later by a quarter of a sample, nothing from 22 kHz on, lower, with its noise."""
    n = 2 * len(x)
    f = np.fft.rfftfreq(n, 1.0 / SR)
    response = 10.0 ** (gain_db / 20.0) * np.clip((22000.0 - f) / 2000.0, 0.0, 1.0) * np.exp(-0.5j * np.pi * f / SR)
    noise = 10.0 ** (-99.5 / 20.0) * np.random.default_rng(seed).standard_normal(len(x))
    return np.fft.irfft(np.fft.rfft(x, n) * response, n)[:len(x)] + noise


def saw(hz: float, seconds: float = 1.8, level: float = 0.03, phase: float = 0.0) -> np.ndarray:
    t = np.arange(int(seconds * SR)) / SR
    return level * sum(np.sin(2 * np.pi * k * hz * t + phase * k) / k for k in range(1, int(20000 / hz) + 1))


def judged(name: str, takes: dict[str, np.ndarray], monkeypatch, prefix: str = "", **result) -> dict:
    def load(recording, calibration=None):
        take = takes.get(recording.removeprefix(prefix)) if recording.startswith(prefix) else None
        return None if take is None else (take, take, SR)

    monkeypatch.setattr(capture, "load_ur22_segment", load)
    found = {"name": name, "objective_score": 9, **result}
    suite.score_ur22_semantic([found], CALIBRATION)
    return found


def test_every_single_test_has_its_own_recordings_and_a_verdict(monkeypatch):
    assert len(SINGLE) == 16
    recordings = suite.get_result_recording_map()
    for name in SINGLE:
        assert recordings[name][0] == name
        found = judged(name, {}, monkeypatch)
        assert found["ur22_score"] == 0.0 and name in found["ur22_detail"]
        quiet = judged(name, {r: np.random.default_rng(1).standard_normal(2 * SR) * 1e-5 for r in recordings[name]}, monkeypatch)
        assert quiet["ur22_score"] == 0.0 and "silent" in quiet["ur22_detail"]


def test_the_pitch_and_the_decay_of_a_string_on_the_copy(monkeypatch):
    t = np.arange(int(1.4 * SR)) / SR
    for name, hz in (("ae_physical_pitch_c4", 261.626), ("ae_physical_pitch_c5", 523.251)):
        string = np.exp(-2.0 * t) * saw(hz, 1.4)
        assert judged(name, {name: copy_of(string)}, monkeypatch)["ur22_score"] == 9.0
        sharp = np.exp(-2.0 * t) * saw(hz * 2 ** (4.0 / 1200.0), 1.4)
        assert judged(name, {name: copy_of(sharp)}, monkeypatch)["ur22_score"] == 3.0
    held = saw(261.626, 2.2)
    fading = np.exp(-1.0 * np.arange(len(held)) / SR) * held
    assert judged("ae_physical_decay", {"ae_physical_decay": copy_of(fading)}, monkeypatch)["ur22_score"] == 9.0
    assert judged("ae_physical_decay", {"ae_physical_decay": copy_of(held)}, monkeypatch)["ur22_score"] == 3.0


def test_a_warp_that_changes_the_sound_is_heard_on_the_copy_and_a_bypassed_one_is_not(monkeypatch):
    name = "ae_pd_warp_bypass"
    plain, warped = saw(261.626), np.tanh(60.0 * saw(261.626)) * 0.03
    good = judged(name, {name: copy_of(plain, 3), "ae_pd_reference": copy_of(plain, 4)}, monkeypatch)
    assert good["ur22_score"] == 9.0, good["ur22_detail"]
    assert judged(name, {name: copy_of(warped, 3), "ae_pd_reference": copy_of(plain, 4)}, monkeypatch)["ur22_score"] == 3.0


@pytest.mark.parametrize("name", [n for n in SINGLE if (RECORDINGS[n].analysis or {}).get("min_diff_db")])
def test_a_control_without_effect_is_red_on_the_copy(name, monkeypatch):
    reference = RECORDINGS[name].analysis["reference"]
    plain = saw(261.626)
    # The noise of the loop is another one in each take: it must not count as the effect.
    still = judged(name, {name: copy_of(plain, 3), reference: copy_of(plain, 4)}, monkeypatch)
    assert still["ur22_score"] == 3.0, still["ur22_detail"]
    moved = judged(name, {name: copy_of(saw(523.251), 3), reference: copy_of(plain, 4)}, monkeypatch)
    assert moved["ur22_score"] == 9.0, moved["ur22_detail"]


def test_the_genome_on_the_copy(monkeypatch):
    name, hz = "ae_genetic_partials", 440.0 * 2.0 ** (-9.0 / 12.0)
    tone = 0.03 * genome_model.tone(hz, SR, 1.0)
    assert judged(name, {name: copy_of(tone)}, monkeypatch)["ur22_score"] == 9.0
    bent = tone + 0.003 * np.sin(2 * np.pi * 5.0 * hz * np.arange(len(tone)) / SR)
    assert judged(name, {name: copy_of(bent)}, monkeypatch)["ur22_score"] == 3.0


def test_the_copy_of_a_run_over_the_ui_is_found_and_the_lower_verdict_stands(monkeypatch):
    name = "ae_pd_signal"
    takes = {name: copy_of(saw(261.626))}
    found = judged(name, takes, monkeypatch, prefix="ui_", ur22_recordings=[{"name": "ui_" + name}], ur22_verify_score=7.5)
    assert found["ur22_score"] == 7.5 and "health" in found["ur22_detail"]
