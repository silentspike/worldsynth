"""One core of the measuring chain for the laptop and the appliance (#514)."""
import os
import pathlib
from unittest import mock

import pytest

ROOT = pathlib.Path(__file__).resolve().parents[2]
APPLIANCE = ROOT / "audio_ears_appliance"


def test_no_file_of_the_core_is_copied_into_the_appliance_package_again():
    # The appliance package was a second copy of the chain: 73 files of the
    # same name, 34 of them different by 2026-11-22. It is the start file now.
    ears = {p.relative_to(ROOT / "audio_ears") for p in (ROOT / "audio_ears").rglob("*") if p.is_file() and "__pycache__" not in p.parts}
    appliance = {p.relative_to(APPLIANCE) for p in APPLIANCE.rglob("*") if p.is_file() and "__pycache__" not in p.parts}
    twice = sorted(str(p) for p in ears & appliance if p.name not in ("__init__.py", "__main__.py"))
    assert twice == [], f"in audio_ears and in audio_ears_appliance: {twice}"
    assert sorted(str(p) for p in appliance) == ["__init__.py", "__main__.py"]


def test_a_run_on_the_appliance_leaves_the_ui_out_unless_asked():
    from audio_ears_appliance.__main__ import appliance_argv

    assert appliance_argv(["--suite", "delay"]) == ["--suite", "delay", "--no-ui"]
    assert appliance_argv(["--suite", "delay", "--via-ui"]) == ["--suite", "delay", "--via-ui"]
    assert appliance_argv(["--suite", "delay", "--path", "ur22"]) == ["--suite", "delay", "--path", "ur22"]
    assert appliance_argv(["--suite", "delay", "--path=internal"]) == ["--suite", "delay", "--path=internal"]
    assert appliance_argv(["--suite", "delay", "--no-ui"]) == ["--suite", "delay", "--no-ui"]


def test_the_site_is_the_appliance_when_its_directory_is_there_or_it_is_said(tmp_path):
    from audio_ears.core import site

    with mock.patch.dict(os.environ, {"WORLDSYNTH_EARS_SITE": "", "WORLDSYNTH_WS_HOST": "127.0.0.1"}):
        assert site.on_appliance(str(tmp_path)) is True
        assert site.on_appliance(str(tmp_path / "missing")) is False
    # The directory alone is not the appliance: the engine measured is elsewhere
    # (192.0.2.1 is an address for documentation, no machine has it).
    with mock.patch.dict(os.environ, {"WORLDSYNTH_EARS_SITE": "", "WORLDSYNTH_WS_HOST": "192.0.2.1"}):
        assert site.engine_is_here() is False
        assert site.on_appliance(str(tmp_path)) is False
        assert site.appliance_command("arecord -l")[0] in ("sh", "ssh")
    with mock.patch.dict(os.environ, {"WORLDSYNTH_EARS_SITE": "remote"}):
        assert site.on_appliance(str(tmp_path)) is False
        assert site.appliance_command("arecord -l", ("-o", "BatchMode=yes")) == [
            "ssh", "-o", "BatchMode=yes", site.APPLIANCE_HOST, "arecord -l"]
    with mock.patch.dict(os.environ, {"WORLDSYNTH_EARS_SITE": "appliance"}):
        assert site.on_appliance(str(tmp_path / "missing")) is True
        assert site.appliance_command("arecord -l") == ["sh", "-c", "arecord -l"]


def test_capture_and_ur22_ask_the_one_site():
    from audio_ears.core import capture, site, ur22

    with mock.patch.dict(os.environ, {"WORLDSYNTH_EARS_SITE": "appliance"}):
        assert capture._is_local_appliance() and ur22._is_local()
    with mock.patch.dict(os.environ, {"WORLDSYNTH_EARS_SITE": "remote"}):
        assert not capture._is_local_appliance() and not ur22._is_local()
    assert capture.APPLIANCE_HOST == ur22.APPLIANCE_HOST == site.APPLIANCE_HOST


def test_an_instance_of_the_engine_records_into_its_own_directory():
    from audio_ears.core import site

    with mock.patch.dict(os.environ, {"WORLDSYNTH_INSTANCE": ""}):
        assert site.ears_dir() == "/srv/ears"
    with mock.patch.dict(os.environ, {"WORLDSYNTH_INSTANCE": "ui"}):
        assert site.ears_dir() == "/srv/ears/ui"
    for bad in ("../x", "a/b", "x" * 33):
        with mock.patch.dict(os.environ, {"WORLDSYNTH_INSTANCE": bad}), pytest.raises(ValueError):
            site.ears_dir()


def test_the_suite_restarts_no_engine_but_the_appliances():
    # The restart ends every worldsynth of its machine: on a development desktop
    # the engines and windows of every session (#536).
    from audio_ears.suites import oscillators
    from audio_ears.core import ws

    with mock.patch.dict(os.environ, {"WORLDSYNTH_INSTANCE": "ui"}):
        assert "instance" in oscillators._why_no_engine_restart()
    from audio_ears.core import site
    # The appliance as the site names it (private/site.env): an address of the documentation range here.
    # Without a site it is this machine, and the test says nothing about that.
    with mock.patch.dict(os.environ, {"WORLDSYNTH_INSTANCE": ""}), mock.patch.object(ws, "WS_HOST", "127.0.0.1"), \
            mock.patch.object(site, "APPLIANCE_ENGINE_HOST", "192.0.2.73"):
        assert "127.0.0.1" in oscillators._why_no_engine_restart()
    with mock.patch.dict(os.environ, {"WORLDSYNTH_INSTANCE": ""}), mock.patch.object(ws, "WS_HOST", "192.0.2.73"), \
            mock.patch.object(site, "APPLIANCE_ENGINE_HOST", "192.0.2.73"):
        assert oscillators._why_no_engine_restart() is None
    with mock.patch.dict(os.environ, {"WORLDSYNTH_INSTANCE": "ui"}), pytest.raises(RuntimeError, match="instance"):
        oscillators._restart_remote_engine(None, 44100)


def test_midi_reaches_the_engine_that_was_started_again(monkeypatch):
    # The MIDI connection is opened once a run. After the suite had started the engine again for another rate it led
    # to the engine that was gone, and the next take with MIDI in it ended the run with a broken pipe.
    import socket
    from types import SimpleNamespace

    from audio_ears.core import engine_info, engine_status, midi_wire, site, ws
    from audio_ears.suites import oscillators

    engines = []

    def connect():
        ours, engine = socket.socketpair()
        engine.settimeout(5)
        engines.append(engine)
        return ours

    def run(command, **_):
        if "pkill" in str(command):
            while engines:
                engines.pop().close()
        return SimpleNamespace(returncode=0, stdout="")

    monkeypatch.setenv("WORLDSYNTH_INSTANCE", "")
    monkeypatch.setattr(ws, "WS_HOST", "192.0.2.73")
    monkeypatch.setattr(site, "APPLIANCE_ENGINE_HOST", "192.0.2.73")
    monkeypatch.setattr(site, "appliance_command", lambda command: command)
    monkeypatch.setattr(ws, "ws_connect", connect)
    monkeypatch.setattr(ws, "start_drain", lambda sock: None)
    monkeypatch.setattr(engine_status, "note_restart", lambda: None)
    monkeypatch.setattr(engine_info, "engine_info", lambda: {"sample_rate": 44100, "period_frames": 128})
    monkeypatch.setattr(oscillators.subprocess, "run", run)
    monkeypatch.setattr(oscillators.time, "sleep", lambda _: None)
    midi_wire.use(None)
    try:
        midi_wire.shared().send(midi_wire.note_on(2, 60, 100))
        assert len(engines[-1].recv(64)) == 9  # two bytes of header, four of mask, three of MIDI
        assert oscillators._restart_remote_engine(SimpleNamespace(), 44100) == 44100
        midi_wire.shared().send(midi_wire.note_on(2, 60, 100))
        assert len(engines[-1].recv(64)) == 9
        # Within a take a connection that breaks stays an error.
        engines[-1].close()
        with pytest.raises(OSError):
            midi_wire.shared().send(midi_wire.note_on(2, 60, 100))
    finally:
        midi_wire.use(None)


def test_a_run_of_the_internal_path_alone_has_gate_d_not_measured_not_failed():
    from audio_ears.core.gates import evaluate_gate_d

    tests = [{"name": "Q1", "gate": "quality", "passed": True, "objective_score": 10}]
    gate = evaluate_gate_d({"ur22_ref_db": -200.0}, [], tests, analog_path=False)
    assert gate.passed and gate.blocker == ""
    assert "not measured" in gate.summary
    # With the analog path asked for, the same run without a UR22 fails as before.
    assert not evaluate_gate_d({"ur22_ref_db": -200.0}, [], tests).passed
