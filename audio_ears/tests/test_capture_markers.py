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


def _refused(monkeypatch, refuse: int, answer="ready"):
    """The appliance turns the first `refuse` calls of ssh away, then says `answer`; every scp brings a file."""
    monkeypatch.setenv("WORLDSYNTH_EARS_SITE", "remote")
    clock = [1000.0]
    monkeypatch.setattr(capture.time, "time", lambda: clock[0])
    monkeypatch.setattr(capture.time, "sleep", lambda s: clock.__setitem__(0, clock[0] + s))
    calls = []

    def run(cmd, **_kwargs):
        calls.append(cmd)
        if cmd[0] == "scp":
            np.zeros(9600, dtype=np.float32).tofile(cmd[-1])
            return SimpleNamespace(returncode=0, stdout="", stderr="")
        if sum(c[0] == "ssh" for c in calls) <= refuse:
            return SimpleNamespace(returncode=255, stdout="", stderr="rig: Permission denied (publickey).")
        return SimpleNamespace(returncode=0, stdout=f"{answer}\n", stderr="")
    monkeypatch.setattr(subprocess, "run", run)
    return calls


def test_a_connection_turned_away_is_named_and_not_taken_for_an_unfinished_recording(ears, monkeypatch):
    _refused(monkeypatch, refuse=10**6)
    with pytest.raises(capture.CaptureError, match="not known: the appliance was not reached: .*Permission denied") as error:
        capture.record_raw(lambda _text: None, "tone", 0.1)
    assert "no .ready" not in str(error.value)


def test_one_connection_turned_away_does_not_lose_the_recording(ears, monkeypatch):
    calls = _refused(monkeypatch, refuse=1)
    assert capture.record_raw(lambda _text: None, "tone", 0.1).stat().st_size == 9600 * 4
    assert [c[0] for c in calls] == ["ssh", "ssh", "scp"]


def test_the_ssh_settings_of_the_user_hold(ears, monkeypatch):
    """`-F /dev/null` left them out: a key that only they name was not offered, and every recording was lost."""
    calls = _refused(monkeypatch, refuse=0)
    capture.record_raw(lambda _text: None, "tone", 0.1)
    assert calls and all("-F" not in c and "BatchMode=yes" in c for c in calls)
