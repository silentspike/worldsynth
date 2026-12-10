"""A recording is analysed only when the engine marked it whole (#538)."""
import subprocess
from types import SimpleNamespace

import numpy as np
import pytest

from audio_ears.core import capture


@pytest.fixture
def ears(tmp_path, monkeypatch):
    """The appliance's /srv/ears in a temporary directory, the suite's cache beside it."""
    ears_dir = tmp_path / "ears"
    ears_dir.mkdir()
    monkeypatch.setattr(capture, "APPLIANCE_EARS_DIR", str(ears_dir))
    monkeypatch.setenv("WORLDSYNTH_EARS_SITE", "appliance")
    monkeypatch.setattr(capture, "WAV_DIR", tmp_path / "wav")
    monkeypatch.setattr(capture, "CAPTURE_READY_DEADLINE_S", 0.5)
    monkeypatch.setattr(capture.time, "sleep", lambda _s: None)
    monkeypatch.setattr(capture, "_log_ur22_segment", lambda *a, **k: None)
    return ears_dir


def _engine(ears_dir, marker, samples=None):
    """A stand-in engine: on the record command it writes the capture and its marker."""
    def ws_send(text):
        import json
        run_id = json.loads(text)["id_str"]
        data = np.zeros(4800, dtype=np.float32) if samples is None else samples
        data.tofile(ears_dir / f"{run_id}.raw")
        if marker:
            (ears_dir / f"{run_id}.{marker}").touch()
    return ws_send


def test_a_ready_recording_is_loaded(ears):
    tone = (0.25 * np.sin(np.arange(9600) / 10.0)).astype(np.float32)
    path = capture.record_raw(_engine(ears, "ready", tone), "tone", 0.1)
    assert np.array_equal(np.fromfile(path, dtype=np.float32), tone)


def test_a_failed_recording_is_an_error(ears):
    with pytest.raises(capture.CaptureError, match="marked it failed"):
        capture.record_raw(_engine(ears, "failed"), "dropped", 0.1)


def test_a_recording_without_a_marker_is_an_error(ears):
    # Half a file and no marker: it was copied and analysed before.
    with pytest.raises(capture.CaptureError, match="no .ready"):
        capture.record_raw(_engine(ears, None), "unfinished", 0.1)


def test_nan_in_a_recording_is_an_error_not_noise(ears):
    samples = np.zeros(9600, dtype=np.float32)
    samples[4801] = np.nan
    with pytest.raises(capture.CaptureError, match="1 samples NaN or Inf, the first in frame 2400"):
        capture.record_raw(_engine(ears, "ready", samples), "nan", 0.1)


def test_from_elsewhere_the_marker_is_one_shell_test_and_a_failed_copy_an_error(tmp_path, monkeypatch):
    monkeypatch.setattr(capture, "APPLIANCE_EARS_DIR", "/nonexistent/ears")
    monkeypatch.setenv("WORLDSYNTH_EARS_SITE", "remote")
    monkeypatch.setattr(capture.time, "sleep", lambda _s: None)
    calls = []

    def run(cmd, **kwargs):
        calls.append(cmd)
        if cmd[0] == "ssh":
            return SimpleNamespace(returncode=0, stdout="failed\n", stderr="")
        return SimpleNamespace(returncode=1, stdout="", stderr="scp: Connection closed")
    monkeypatch.setattr(subprocess, "run", run)

    assert capture._capture_state("run_x") == "failed"
    assert "python3" not in calls[0], "the check must not depend on a script on the appliance"
    with pytest.raises(capture.CaptureError, match="failed 3 times: scp: Connection closed"):
        capture._copy_from_appliance("run_x", tmp_path / "x.raw")
