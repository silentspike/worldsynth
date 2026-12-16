"""Every UR22 session in a folder of its own: two runs leave two recordings, and only the oldest go when room is needed."""
import subprocess
import sys
import time
from pathlib import Path
from unittest import mock

import pytest

from audio_ears.core import capture, ur22, ur22_kept, ur22_session

RAW = ur22.UR22_SESSION_NAME


def session(root: Path, name: str, size: int = 1000, pid: str = "999999999 1") -> Path:
    folder = root / name
    folder.mkdir(parents=True)
    (folder / RAW).write_bytes(b"\0" * size)
    (folder / (RAW + ur22_kept.COPIER_PID)).write_text(pid)
    return folder


@pytest.fixture
def desk(tmp_path, monkeypatch):
    """A run on the machine of the UR22, with a recorder that only writes a file."""
    monkeypatch.setattr(ur22, "UR22_SESSION_DIR", str(tmp_path / "memory"))
    monkeypatch.setattr(ur22, "UR22_KEPT_DIR", str(tmp_path / "disk"))
    monkeypatch.setattr(ur22, "UR22_REMOTE_PATH", None)
    monkeypatch.setattr(ur22, "UR22_LOCAL_SESSION", tmp_path / "wav" / "_ur22_session.raw")
    monkeypatch.setattr(ur22, "UR22_LOCAL_START_STAMP", tmp_path / "wav" / "_ur22_session.raw.start")
    monkeypatch.setattr(capture, "WAV_DIR", tmp_path / "wav")
    for name, value in (("_is_local", lambda: True), ("_kill_arecord", lambda **_: None), ("_wait_for_capture_file", lambda: True),
                        ("_is_remote", False), ("_ur22_proc", None), ("_ur22_start_time", None)):
        monkeypatch.setattr(ur22, name, value)
    monkeypatch.setattr(ur22.time, "sleep", lambda _s: None)
    monkeypatch.setattr("audio_ears.core.engine_info.engine_info", lambda *a, **k: {"commit": "abc1234"})
    # What the folders lie on here is not the question of these tests (test_memory_is_no_place_to_keep_them asks it).
    script = tmp_path / "ur22_kept.py"
    script.write_text(Path(ur22_kept.__file__).read_text().replace('return kind in ("tmpfs", "ramfs")', "return False")
                      .replace("FREE_BYTES = 10**9", "FREE_BYTES = 0"))
    monkeypatch.setattr(ur22.ur22_kept, "__file__", str(script))
    return tmp_path


def one_run(label: str, sound: bytes) -> str:
    """The session as a run has it, with the copier as it is behind the pipe; the name of its folder."""
    started = subprocess.Popen
    with mock.patch.object(ur22.subprocess, "Popen", lambda *a, **k: mock.Mock(poll=lambda: 0) if "arecord" in str(a) else started(*a, **k)):
        ur22.ur22_capture_start(label)
    path = Path(ur22.UR22_REMOTE_PATH)
    subprocess.run([sys.executable, ur22_session.copier_path(str(path)), str(path)], input=sound, check=True)
    assert capture._resolve_ur22_session_file().read_bytes() == sound
    ur22.cleanup_ur22_session()
    return path.parent.name


def test_two_runs_leave_two_recordings_on_the_disk_and_none_in_memory(desk):
    first, second = one_run("lfo_env", b"first!"), one_run("golden", b"second")
    assert (desk / "disk" / first / RAW).read_bytes() == b"first!"
    assert (desk / "disk" / second / RAW).read_bytes() == b"second"
    assert (desk / "disk" / second / (RAW + ".clock")).is_file()
    assert first.endswith("-lfo_env-abc1234") and second.endswith("-golden-abc1234")
    assert list((desk / "memory").iterdir()) == []


def test_after_a_run_no_reader_finds_its_session(desk):
    one_run("golden", b"first!")
    assert capture._resolve_ur22_session_file() is None


def test_the_same_suite_twice_in_one_second_has_two_folders(tmp_path):
    a, b = (ur22_kept.new_folder(tmp_path, "golden", "abc1234", now=1_800_000_000.0) for _ in range(2))
    assert a != b and ur22_kept.sessions(tmp_path) == [a, b]


def test_a_name_is_made_of_what_a_folder_may_be_called():
    assert ur22_kept.folder_name(0.0, "lfo env/+x", "abc1234-dirty").endswith("-lfo-env-x-abc1234-dirty")
    assert ur22_kept.folder_name(0.0, "../..", "").endswith("-unknown-unknown")


def test_the_oldest_go_until_the_rest_is_within_the_limit(tmp_path):
    names = [f"20261210-12000{n}-golden-abc1234" for n in range(4)]
    for name in names:
        session(tmp_path, name, 1000 - 11)
    (tmp_path / "takes").mkdir()
    assert ur22_kept.make_room(tmp_path, 4000, 0) == []
    assert ur22_kept.make_room(tmp_path, 2500, 0) == names[:2]
    free = lambda: 5000 - 1000 * len(ur22_kept.sessions(tmp_path))
    assert ur22_kept.make_room(tmp_path, 10**9, 4000, free_now=free) == names[2:3]
    assert sorted(p.name for p in tmp_path.iterdir()) == [names[3], "takes"]


def test_what_is_being_recorded_stays_in_memory(tmp_path):
    memory, disk = tmp_path / "memory", tmp_path / "disk"
    running = session(memory, "20261210-120000-golden-abc1234")
    ended = session(memory, "20261210-120001-golden-abc1234")
    copier = running / "copier.py"
    copier.write_text(ur22_session.COPIER_SOURCE)
    (running / (RAW + ur22_kept.COPIER_PID)).unlink()
    recorder = subprocess.Popen([sys.executable, str(copier), str(running / RAW)], stdin=subprocess.PIPE)
    try:
        recorder.stdin.write(b"\0" * 600)
        recorder.stdin.flush()
        while not (running / (RAW + ur22_kept.COPIER_PID)).exists() or not (running / (RAW + ur22_kept.COPIER_PID)).read_text():
            assert recorder.poll() is None
        with mock.patch.object(ur22_kept, "FREE_BYTES", 0):
            said = ur22_kept.keep_ended(memory, disk, on_disk=lambda _p: True)
        assert said == [f"still being recorded, the next run moves it to the disk: {running.name}", f"kept: {disk / ended.name}"] and ur22_kept.sessions(memory) == [running]
        # The number alone is not enough: another process may have got it since.
        pid, began = (running / (RAW + ur22_kept.COPIER_PID)).read_text().split()
        (running / (RAW + ur22_kept.COPIER_PID)).write_text(f"{pid} {int(began) - 1}")
        assert not ur22_kept.recording(running)
        (running / (RAW + ur22_kept.COPIER_PID)).write_text(f"{pid} {began}")
        assert ur22_kept.recording(running)
    finally:
        recorder.communicate()
    assert not ur22_kept.recording(running)


def test_a_folder_a_run_is_just_setting_up_is_left_alone(tmp_path):
    folder = ur22_kept.new_folder(tmp_path, "golden", "abc1234")
    assert ur22_kept.recording(folder)
    with mock.patch.object(ur22_kept.time, "time", return_value=folder.stat().st_mtime + 61.0):
        assert not ur22_kept.recording(folder)


def test_memory_is_no_place_to_keep_them(tmp_path):
    mounts = tmp_path / "mounts"
    mounts.write_text("1 0 0:1 / / rw - zfs pool rw\n2 1 0:2 / /tmp rw shared:5 - tmpfs tmpfs rw\n3 2 0:3 / /tmp/d rw - ext4 /dev/x rw\n")
    assert [ur22_kept.in_memory(Path(p), str(mounts)) for p in ("/srv/a", "/tmp", "/tmp/a", "/tmpa", "/tmp/d/a")] == \
        [False, True, True, False, False]
    ended = session(tmp_path / "memory", "20261210-120000-golden-abc1234")
    said = ur22_kept.keep_ended(tmp_path / "memory", tmp_path / "disk", on_disk=lambda _p: False)
    assert said[0].startswith(f"NOT KEPT, the recording is gone: {ended.name}") and not ended.exists() and ur22_kept.sessions(tmp_path / "disk") == []


def test_a_copy_that_breaks_off_leaves_nothing_on_the_disk(tmp_path):
    memory, disk = tmp_path / "memory", tmp_path / "disk"
    ended = session(memory, "20261210-120000-golden-abc1234")

    def full(_folder, part):
        part.mkdir()
        (part / RAW).write_bytes(b"\0" * 10)
        raise OSError("No space left on device")

    with mock.patch.object(ur22_kept.shutil, "copytree", full), mock.patch.object(ur22_kept, "FREE_BYTES", 0):
        (said,) = ur22_kept.keep_ended(memory, disk, on_disk=lambda _p: True)
    assert said.startswith("NOT KEPT, the recording is gone") and "No space left" in said
    assert list(disk.iterdir()) == [] and not ended.exists()
    # A run that was killed while it copied could not tidy up: the next does, an hour later.
    (disk / f"{ur22_kept.PART}old").mkdir()
    ur22_kept.keep_ended(memory, disk)
    assert [p.name for p in disk.iterdir()] == [f"{ur22_kept.PART}old"]
    with mock.patch.object(ur22_kept.time, "time", return_value=time.time() + 3700.0):
        ur22_kept.keep_ended(memory, disk)
    assert list(disk.iterdir()) == []


def test_half_a_copy_of_the_same_session_does_not_cost_the_recording(tmp_path):
    memory, disk = tmp_path / "memory", tmp_path / "disk"
    ended = session(memory, "20261210-120000-golden-abc1234")
    whole = (ended / RAW).read_bytes()
    half = disk / f"{ur22_kept.PART}{ended.name}"  # killed while it copied, a moment ago
    half.mkdir(parents=True)
    (half / RAW).write_bytes(whole[:10])
    assert ur22_kept.keep_ended(memory, disk, on_disk=lambda _p: True) == [f"kept: {disk / ended.name}"]
    assert (disk / ended.name / RAW).read_bytes() == whole and not half.exists() and len(whole) > 10
