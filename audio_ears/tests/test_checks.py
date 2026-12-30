"""A suite built from checks, run from end to end against an engine that is a stand-in."""
import json

import numpy as np
import pytest

from audio_ears.core import capture, checks
from audio_ears.core.checks import Check, Rig, Takes, run_checks
from audio_ears.core.reading import near

SR = 48000


class StandIn:
    """What a check needs of the adapter; it notes what it was asked."""

    def __init__(self):
        self.fixture = {}
        self.asked = []

    def ws_send(self, text):
        self.asked.append(json.loads(text)["cmd"])

    def reset(self):
        self.asked.append("reset")

    def set_param(self, name_or_id, value):
        self.asked.append(("set", name_or_id, value))

    def note_on(self, note, velocity=100):
        self.asked.append(("on", note))

    def note_off(self, note):
        self.asked.append(("off", note))


@pytest.fixture
def rig_dir(tmp_path, monkeypatch):
    """Recordings land in a directory of the test; a recording is a tone at the level `LEVEL` says."""
    monkeypatch.setattr(capture, "WAV_DIR", tmp_path)
    level = {"value": 0.25}

    def record_raw(ws_send, name, duration_s):
        t = np.arange(int(duration_s * SR)) / SR
        tone = (level["value"] * np.sin(2 * np.pi * 440.0 * t)).astype(np.float32)
        np.stack([tone, tone], axis=1).tofile(str(tmp_path / f"{name}.f32raw"))
        return tmp_path / f"{name}.f32raw"

    monkeypatch.setattr(capture, "record_raw", record_raw)
    monkeypatch.setattr("audio_ears.core.ur22.get_ur22_start_time", lambda: None)
    return level


def _level_check(name="1-Level", target_db=-15.05):
    def play(rig: Rig):
        rig.set(13, 1.0)
        rig.record("take_level", 0.2, during=lambda started: rig.note_on(69))

    def judge(takes: Takes):
        mono, _sr = takes.mono("take_level")
        level_db = 10 * np.log10(np.mean(mono ** 2))
        return [near("level of the tone", level_db, target_db, nine=takes.limit(0.1, 0.5), ten=0.02, unit="dB",
                     where="src/engine/engine.zig (voice level)")]

    return Check(name, "quality", play, judge, ("take_level",), about="a tone at its level")


def test_a_check_is_played_from_the_reset_state_and_judged_on_what_it_recorded(rig_dir):
    adapter = StandIn()
    results = run_checks(adapter, {}, [_level_check()], prepare=lambda rig: rig.set(28, 1))
    assert len(results) == 1
    result = results[0]
    assert result["name"] == "1-Level" and result["passed"] is True and result["objective_score"] >= 9.0
    assert result["internal_score"] == result["objective_score"]
    assert result["readings"][0]["measured"] == pytest.approx(-15.05, abs=0.02)
    # Reset first, then the suite's own preparation, then the check; all notes off at the end.
    assert adapter.asked[:3] == ["reset", ("set", 28, 1), ("set", 13, 1.0)]
    assert adapter.asked[-1] == "midi_panic"


def test_a_check_that_misses_its_target_says_by_how_much_and_where(rig_dir):
    rig_dir["value"] = 0.125  # 6 dB down
    result = run_checks(StandIn(), {}, [_level_check()])[0]
    assert result["passed"] is False and result["objective_score"] == 0.0
    assert "off by -6.02 dB" in result["detail"]
    assert result["detail"].endswith("look in src/engine/engine.zig (voice level)")


def test_only_the_tests_named_are_run_and_what_is_not_built_is_listed():
    waiting = Check("2-Mpe", "quality", not_built=("MPE per voice is not in the engine", 541))
    results = run_checks(StandIn(), {}, [_level_check(), waiting], test_filter={"2-Mpe"})
    assert [r["name"] for r in results] == ["2-Mpe"]
    assert results[0]["informational"] is True and "#541" in results[0]["not_run"]


def test_a_recording_that_is_not_there_is_no_silence(rig_dir):
    def play(rig: Rig):
        pass  # records nothing

    check = Check("3-Nothing", "quality", play, lambda takes: [near("x", takes.mono("never_made")[0][0], 0, nine=1, ten=0.1, unit="")])
    result, after = run_checks(StandIn(), {}, [check, _level_check()])
    assert result["objective_score"] == 0.0 and result["passed"] is False
    assert result["detail"].startswith("NO VERDICT: recording 'never_made' is missing")
    assert after["passed"] is True  # the run goes on


def test_a_clipped_recording_caps_the_check(rig_dir):
    rig_dir["value"] = 1.0
    result = run_checks(StandIn(), {}, [_level_check(target_db=-3.01)])[0]
    assert result["objective_score"] == 3.0 and result["detail"].startswith("RECORDING UNHEALTHY")
