"""A file the engine is to read is where the engine runs, or the test says why not."""
import subprocess
from pathlib import Path

import pytest

from audio_ears.core import capture


def test_on_this_machine_it_is_the_file_itself(monkeypatch, tmp_path):
    monkeypatch.setattr(capture.site, "engine_is_here", lambda: True)
    monkeypatch.setattr(subprocess, "run", lambda *a, **k: pytest.fail("nothing to copy"))
    assert capture.for_the_engine(tmp_path / "voice.wav") == str(tmp_path / "voice.wav")
    capture.remove_for_the_engine(str(tmp_path / "voice.wav"))


def test_on_another_machine_a_copy_is_put_there_and_taken_away(monkeypatch, tmp_path):
    asked = []
    monkeypatch.setattr(capture.site, "engine_is_here", lambda: False)
    monkeypatch.setattr(subprocess, "run", lambda cmd, **k: asked.append(cmd) or subprocess.CompletedProcess(cmd, 0, "", ""))
    there = capture.for_the_engine(tmp_path / "voice.wav")
    assert Path(there).name.endswith("voice.wav") and there != str(tmp_path / "voice.wav")
    assert asked[0][0] == "scp" and asked[0][-1].endswith(f":{there}")
    capture.remove_for_the_engine(there)
    assert asked[1][0] == "ssh" and asked[1][-1] == there


def test_a_copy_that_fails_says_so(monkeypatch, tmp_path):
    monkeypatch.setattr(capture.site, "engine_is_here", lambda: False)
    monkeypatch.setattr(subprocess, "run", lambda cmd, **k: subprocess.CompletedProcess(cmd, 1, "", "no space left"))
    with pytest.raises(capture.CaptureError, match="no space left"):
        capture.for_the_engine(tmp_path / "voice.wav")


def test_a_window_test_that_makes_a_file_for_the_engine_puts_it_there():
    """A path of this machine says nothing to an engine on another one: it answers `no such file`."""
    makes = [path.name for path in sorted(Path(__file__).resolve().parents[2].glob("test_ui_*.py"))
             if "tempfile" in (text := path.read_text()) and ('"sample_file"' in text or '"audio_in_file"' in text)]
    assert {"test_ui_sample.py", "test_ui_vocoder.py"} <= set(makes)
    here = {name: "for_the_engine(" in (Path(__file__).resolve().parents[2] / name).read_text() for name in makes}
    assert all(here.values()), here
