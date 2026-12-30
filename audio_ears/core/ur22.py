"""UR22 Loopback capture — arecord auf der Appliance (lokal oder remote via SSH)."""
import re
import shlex
import shutil
import signal
import subprocess
import time
from pathlib import Path

from audio_ears.core import site, ur22_kept, ur22_session

SAMPLE_RATE = 48000
APPLIANCE_HOST = site.APPLIANCE_HOST
UR22_REMOTE_DIR = site.APPLIANCE_DIR
# The session is recorded into memory (/tmp is a tmpfs on the appliance), not
# onto the disk of the container: a disk that stands still for a few seconds
# must not reach the recording. A session of 17 minutes is 290 MB.
UR22_SESSION_DIR = "/tmp/ears_ur22"
UR22_SESSION_NAME = "ears_ur22_session.raw"
# Where the sessions of ended runs are kept: on the disk.
UR22_KEPT_DIR = f"{site.ears_dir()}/ur22_kept"
# The session of this run, in a folder of its own in memory (ur22_kept): set when it starts, moved when the run ends.
UR22_REMOTE_PATH: str | None = None
# ALSA card id, not an index: card indices follow driver probe order and
# change across reboots, so "hw:0" is not reliably the UR22.
UR22_ALSA_DEVICE = "hw:UR22"
# Dead-man limit: arecord stops by itself after this many seconds. If a run
# aborts and the stop command cannot reach the appliance, the capture must
# not write until the disk is full (288 KB/s).
UR22_MAX_CAPTURE_S = 4 * 3600
# Start of the session on the appliance clock, written right before arecord
# starts. Segment positions are computed against it (see ur22_align).
UR22_LOCAL_SESSION = Path("quality_results/wav/_ur22_session.raw")
UR22_LOCAL_START_STAMP = Path("quality_results/wav/_ur22_session.raw.start")

# A run records in as many parts as its recorder was started: a suite that ends it after its direct recordings and
# then plays them once more needs it again, and so does a run whose recorder died. Every recording says which part it
# lies in (capture._log_ur22_segment); the parts lie side by side in the folder of the session.
_part = 1
_ended = False  # on purpose: no recording that follows is meant to be in the loop


def _of_part(path: str | Path, part: int) -> Path:
    path = Path(path)
    return path if part == 1 else path.with_name(f"{path.stem}.{part}{path.suffix}")


def _remote_start_stamp() -> str:
    return f"{UR22_REMOTE_PATH}.start"


def _local_names() -> tuple[Path, Path, Path]:
    """The session, its start stamp and its arrival log, where the readers look for them."""
    session = _of_part(UR22_LOCAL_SESSION, _part)
    stamp = UR22_LOCAL_START_STAMP if _part == 1 else Path(ur22_session.start_stamp_path(str(session)))
    return session, stamp, Path(ur22_session.clock_path(str(session)))


def session_copies() -> list[Path]:
    """The parts of this run's session, where the readers look for them."""
    return [path for path in (_of_part(UR22_LOCAL_SESSION, part) for part in range(1, _part + 1)) if path.is_file()]


def _forget_local_parts() -> None:
    """What an earlier run left of its parts goes: none of it may be taken for this one's."""
    for path in UR22_LOCAL_SESSION.parent.glob(f"{UR22_LOCAL_SESSION.stem}.[0-9]*"):
        path.unlink(missing_ok=True)


def _link_local_session() -> None:
    """On the appliance nothing is copied: the names of the local copy point into the session directory.

    Calibration, alignment and scoring read the session, its start stamp and
    its arrival log under the names a remote run copies them to. Since the
    session is recorded into the tmpfs, a run on the appliance itself found
    none of them and judged the analog path without a recording.
    """
    UR22_LOCAL_SESSION.parent.mkdir(parents=True, exist_ok=True)
    targets = (UR22_REMOTE_PATH, _remote_start_stamp(), ur22_session.clock_path(UR22_REMOTE_PATH))
    for target, link in zip(targets, _local_names()):
        link.unlink(missing_ok=True)
        link.symlink_to(target)


_ur22_proc = None
_ur22_start_time = None
_is_remote = False


def _is_local():
    """Whether this run is on the appliance (see core.site)."""
    return site.on_appliance(UR22_REMOTE_DIR)


def _capture_file_is_writing() -> bool:
    if _is_remote:
        r = subprocess.run(
            ["ssh", APPLIANCE_HOST, f"test -s {UR22_REMOTE_PATH}"],
            timeout=5,
            capture_output=True,
        )
        return r.returncode == 0
    try:
        return Path(UR22_REMOTE_PATH).stat().st_size > 0
    except OSError:
        return False


def _wait_for_capture_file(timeout_s: float = 3.0) -> bool:
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        if _ur22_proc is not None and _ur22_proc.poll() is not None:
            return False
        if _capture_file_is_writing():
            return True
        time.sleep(0.2)
    return False


def _kept_on_the_appliance(*arguments: str) -> str:
    """Runs ur22_kept where the recordings are, as a program of its own in both places; what it prints."""
    command = ["python3", "-I", "-", *arguments]
    r = subprocess.run(["ssh", APPLIANCE_HOST, shlex.join(command)] if _is_remote else command,
                       input=Path(ur22_kept.__file__).read_text(), timeout=120, capture_output=True, text=True)
    for line in r.stderr.splitlines():
        print(f"  UR22 session of an earlier run: {line}")
    if r.returncode != 0:
        raise RuntimeError(f"UR22 sessions on the appliance: {r.stderr.strip()[-200:]}")
    return r.stdout.strip()


def _new_session_folder(label: str) -> str:
    """A folder for the session on the appliance, named by its clock, what is run and the engine that plays."""
    from .engine_info import engine_info
    commit = (engine_info() or {}).get("commit") or "unknown"
    return _kept_on_the_appliance("new", UR22_SESSION_DIR, UR22_KEPT_DIR, label, commit)


def ur22_capture_start(label: str = "run"):
    """Start persistent UR22 arecord (local or remote via SSH). `label`: what is run, for the name of its folder."""
    global _is_remote, _part, UR22_REMOTE_PATH
    _kill_arecord()
    time.sleep(0.3)

    _is_remote = not _is_local()
    UR22_REMOTE_PATH = f"{_new_session_folder(label)}/{UR22_SESSION_NAME}"
    _part = 1
    _forget_local_parts()
    _start_recorder()


def ur22_recorder_died() -> bool:
    """Whether the recorder of this run stopped without being asked to."""
    return _ur22_proc is not None and _ur22_proc.poll() is not None


def ur22_capture_resume(direct: bool = True) -> bool:
    """Before a pass of a suite: the recorder runs, or runs again. After a recorder that died always; after one a
    suite has ended only where the pass plays directly (`direct`), for that suite records nothing of the window in
    the loop. Nothing without a session of this run. Whether a new part began."""
    global _part, UR22_REMOTE_PATH
    died = ur22_recorder_died()
    if _ur22_start_time is None or not (died or (_ended and direct)):
        return False
    _kill_arecord()  # the link to it may be what died
    if died:
        ur22_capture_stop()  # what it has is fetched, the recordings before are in it
    time.sleep(0.3)
    first = Path(UR22_REMOTE_PATH).with_name(UR22_SESSION_NAME)
    _part += 1
    UR22_REMOTE_PATH = str(_of_part(first, _part))
    _start_recorder()
    print(f"  UR22 recorder: started again, part {_part} of the session", flush=True)
    return True


def _start_recorder() -> None:
    global _ur22_proc, _ur22_start_time, _ended
    _ended = False

    # stdin is detached on purpose: with an inherited stdin (e.g. a script fed
    # through a pipe) ssh forwards its end-of-file and arecord stops after a
    # few milliseconds.
    if _is_remote:
        # Remote: SSH to appliance, start arecord there
        subprocess.run(
            ["ssh", APPLIANCE_HOST, ur22_session.install_copier_command(UR22_REMOTE_PATH)],
            timeout=5, capture_output=True)
        for name in _local_names():
            name.unlink(missing_ok=True)
        _ur22_proc = subprocess.Popen(
            ["ssh", APPLIANCE_HOST,
             ur22_session.capture_command(UR22_ALSA_DEVICE, SAMPLE_RATE, UR22_MAX_CAPTURE_S, UR22_REMOTE_PATH)],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    else:
        # Local: direct arecord
        Path(ur22_session.copier_path(UR22_REMOTE_PATH)).write_text(ur22_session.COPIER_SOURCE)
        _link_local_session()
        _ur22_proc = subprocess.Popen(
            ["sh", "-c",
             ur22_session.capture_command(UR22_ALSA_DEVICE, SAMPLE_RATE, UR22_MAX_CAPTURE_S, UR22_REMOTE_PATH)],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    _ur22_start_time = time.time()
    if not _wait_for_capture_file():
        if _is_remote:
            subprocess.run(
                ["ssh", APPLIANCE_HOST, ur22_session.stop_command()],
                timeout=5,
                capture_output=True,
            )
            msg = "UR22 capture failed to start — arecord not writing (remote)"
        else:
            if _ur22_proc and _ur22_proc.poll() is None:
                _ur22_proc.kill()
            msg = "UR22 capture failed to start — arecord not writing"
        _ur22_proc = None
        _ur22_start_time = None
        raise RuntimeError(msg)


def _fetch_session_start_stamp() -> None:
    """Copy the appliance-side start stamp next to the local session copy."""
    try:
        r = subprocess.run(
            ["ssh", APPLIANCE_HOST, f"cat {_remote_start_stamp()}"],
            timeout=20, capture_output=True, text=True)
    except (subprocess.TimeoutExpired, OSError):
        return
    if r.returncode == 0 and r.stdout.strip():
        _local_names()[1].parent.mkdir(parents=True, exist_ok=True)
        _local_names()[1].write_text(r.stdout.strip() + "\n")
    # Arrival log of the session: where each moment sits in the file.
    try:
        subprocess.run(
            ["scp", "-q", f"{APPLIANCE_HOST}:{ur22_session.clock_path(UR22_REMOTE_PATH)}",
             str(_local_names()[2])],
            timeout=30, capture_output=True)
    except (subprocess.TimeoutExpired, OSError):
        pass


def _record_session_log() -> None:
    """Read arecord's log of the finished session and report lost samples."""
    log_file = ur22_session.log_path(UR22_REMOTE_PATH)
    text = None
    try:
        if _is_remote:
            r = subprocess.run(["ssh", APPLIANCE_HOST, f"cat {log_file}"],
                               timeout=20, capture_output=True, text=True)
            text = r.stdout if r.returncode == 0 else None
        else:
            text = Path(log_file).read_text()
    except (subprocess.TimeoutExpired, OSError):
        text = None
    before = ur22_session.last_overruns
    overruns = ur22_session.record_log(text)
    if _part > 1:  # the count is that of the run; one part without a log leaves it unknown
        ur22_session.last_overruns = None if overruns is None or before is None else before + overruns
    if overruns is None:
        print("  UR22 session: arecord log not available — sample loss unknown")
        return
    for line in ur22_session.describe_log(text, SAMPLE_RATE):
        print(f"  UR22 {line}")
    if overruns:
        print(f"  UR22 session: {overruns} overrun(s) — samples were lost, segment positions are unreliable")


def get_ur22_overruns() -> int | None:
    """Overruns of the last stopped session; None if unknown."""
    return ur22_session.last_overruns


def ur22_capture_stop():
    """Stop UR22 arecord. If remote, copy session file to local WAV_DIR. Nothing where it was stopped before."""
    global _ur22_proc, _ended
    if _ended:
        return
    _ended = True
    if _ur22_proc and _ur22_proc.poll() is None:
        if _is_remote:
            # Remote: kill arecord on appliance via SSH (the local ssh process may linger)
            subprocess.run(
                ["ssh", APPLIANCE_HOST, ur22_session.stop_command()],
                timeout=5, capture_output=True)
            try:
                _ur22_proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                _ur22_proc.kill()
        else:
            # The process is a shell pipeline: stop arecord, the copier ends with it.
            _kill_arecord()
            try:
                _ur22_proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                _ur22_proc.kill()
    _ur22_proc = None
    _record_session_log()

    # Remote: copy session file to local WAV_DIR so analysis can read it
    if _is_remote:
        local_path = _local_names()[0]
        local_path.parent.mkdir(parents=True, exist_ok=True)
        time.sleep(0.3)  # Let arecord flush
        r = subprocess.run(
            ["scp", "-q", f"{APPLIANCE_HOST}:{UR22_REMOTE_PATH}", str(local_path)],
            timeout=120, capture_output=True)
        if r.returncode == 0:
            size_mb = local_path.stat().st_size / (1024 * 1024)
            _fetch_session_start_stamp()
            print(f"  UR22 session: copied {size_mb:.1f}MB from appliance")
        else:
            print(f"  UR22 session: SCP FAILED — {r.stderr.decode()[:200]}")


def get_ur22_start_time():
    return _ur22_start_time


def cleanup_ur22_session():
    """End of a run: the recorder is stopped if it still runs, and the recording moves from memory to the disk
    (ur22_kept). The names that led to it go, so that no later run takes it for its own."""
    global _ur22_proc, UR22_REMOTE_PATH
    if _ur22_proc is not None and _ur22_proc.poll() is None:
        # The run aborted before ur22_capture_stop(): arecord would go on
        # until its own limit and fill the memory.
        try:
            _kill_arecord(timeout_s=20.0)
        except subprocess.TimeoutExpired:
            print("  UR22 capture: stop command did not reach the appliance; "
                  f"arecord stops by itself after {UR22_MAX_CAPTURE_S // 3600} h")
        try:
            _ur22_proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            _ur22_proc.kill()
        _ur22_proc = None
    for name in UR22_LOCAL_SESSION.parent.glob(f"{UR22_LOCAL_SESSION.stem}.*"):
        if name.is_symlink():
            name.unlink()
    if UR22_REMOTE_PATH is None:
        return  # nothing was recorded, or this was done
    UR22_REMOTE_PATH = None
    try:
        for line in _kept_on_the_appliance("keep", UR22_SESSION_DIR, UR22_KEPT_DIR).splitlines():
            print(f"  UR22 session {line}")
    except (RuntimeError, subprocess.TimeoutExpired, OSError) as e:
        print(f"  UR22 session still in memory, the next run moves it to the disk: {e}")


def _kill_arecord(timeout_s: float = 5.0):
    """Kill any stale arecord."""
    if _is_remote or not _is_local():
        subprocess.run(
            ["ssh", APPLIANCE_HOST, ur22_session.stop_command()],
            timeout=timeout_s, capture_output=True)
    else:
        subprocess.run(["pkill", "-INT", "-f", ur22_session.STOP_PATTERN],
                       timeout=timeout_s, capture_output=True)


# ── Takes of their own (#538) ─────────────────────────────────────────────
# Playback and capture of the UR22 run on one clock: while a capture runs,
# the playback gets its rate and period (snd-usb-audio). With the session
# recording, a request for 32 frames left the engine at 128 and a start at
# 44.1 or 96 kHz opened the device at 48 kHz, and both were taken as done
# (O26, O27). Recordings at another rate or period run after the session,
# each with a capture of its own that starts once the engine runs at them
# and so takes them over.
UR22_TAKE_DIR = f"{UR22_SESSION_DIR}/takes"
TAKE_FILE_PREFIX = "ears_take_"
# Dead-man limit of one take, as for the session.
TAKE_MAX_S = 120
# The analog round trip ends a little after the engine capture.
TAKE_TAIL_S = 0.3

_TAKE_SETUP_RE = {
    "rate": re.compile(r"^\s*rate\s*:\s*(\d+)", re.MULTILINE),
    "period_size": re.compile(r"^\s*period_size\s*:\s*(\d+)", re.MULTILINE),
    "buffer_size": re.compile(r"^\s*buffer_size\s*:\s*(\d+)", re.MULTILINE),
}


def parse_take_setup(log_text: str) -> dict[str, int]:
    """Rate, period and buffer arecord was given, from its verbose log."""
    setup = {}
    for key, pattern in _TAKE_SETUP_RE.items():
        found = pattern.search(log_text or "")
        if found:
            setup[key] = int(found.group(1))
    return setup


class Ur22Take:
    """A UR22 capture of its own for one recording (context manager).

    Started after the engine runs at the rate and period of the recording;
    the capture takes them over (checked against arecord's log). On exit the
    take is copied next to the engine capture as `<name>.ur22take` with a
    meta file `<name>.ur22` that reads `take,<rate>,<start stamp>`, which
    load_ur22_segment understands. Overruns are counted like the session's.
    """

    def __init__(self, name: str, sample_rate: int, wav_dir: Path):
        self.name = name
        self.sample_rate = int(sample_rate)
        self.wav_dir = Path(wav_dir)
        self.remote = not _is_local()
        base = f"{UR22_TAKE_DIR}/{TAKE_FILE_PREFIX}{name}"
        self.path = f"{base}.raw"
        self.log = f"{base}.log"
        self.start_stamp_path = f"{base}.start"
        self.setup: dict[str, int] = {}
        self.overruns: int | None = None
        self._proc = None

    def _run(self, command: str, timeout: float = 10.0) -> subprocess.CompletedProcess:
        argv = ["ssh", APPLIANCE_HOST, command] if self.remote else ["sh", "-c", command]
        return subprocess.run(argv, timeout=timeout, capture_output=True, text=True)

    def _is_writing(self) -> bool:
        r = self._run(f"test -s {self.path}", timeout=5)
        return r.returncode == 0

    def __enter__(self):
        from . import capture
        prio = ur22_session.ARECORD_RT_PRIORITY
        command = (
            f"mkdir -p {UR22_TAKE_DIR} && rm -f {self.path} {self.log} {self.start_stamp_path} && "
            f"PRIO=$(chrt -f {prio} true 2>/dev/null && echo 'chrt -f {prio}'); "
            f"date +%s.%N > {self.start_stamp_path}; "
            f"exec $PRIO arecord -v -D {UR22_ALSA_DEVICE} -f S24_3LE -c 2 -r {self.sample_rate} "
            f"-d {TAKE_MAX_S} -t raw {self.path} 2> {self.log}"
        )
        argv = ["ssh", APPLIANCE_HOST, command] if self.remote else ["sh", "-c", command]
        self._proc = subprocess.Popen(argv, stdin=subprocess.DEVNULL,
                                      stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        deadline = time.time() + 3.0
        while time.time() < deadline:
            if self._proc.poll() is not None:
                break
            if self._is_writing():
                capture.ur22_take_active = True
                return self
            time.sleep(0.1)
        self._stop()
        log_text = self._run(f"cat {self.log}").stdout
        raise RuntimeError(f"UR22 take {self.name} did not start: {log_text.strip()[-300:]}")

    def _stop(self) -> None:
        if self._proc is None:
            return
        if self.remote:
            self._run(f"pkill -INT -f 'arecord.*{TAKE_FILE_PREFIX}{self.name}\\.raw'", timeout=5)
        elif self._proc.poll() is None:
            # `exec` made the shell arecord: the process is arecord itself.
            self._proc.send_signal(signal.SIGINT)
        try:
            self._proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self._proc.kill()
        self._proc = None

    def __exit__(self, exc_type, exc, tb):
        from . import capture
        try:
            time.sleep(TAKE_TAIL_S)
        finally:
            capture.ur22_take_active = False
            self._stop()
        log_text = self._run(f"cat {self.log}").stdout
        start_text = self._run(f"cat {self.start_stamp_path}").stdout.strip()
        self.setup = parse_take_setup(log_text)
        self.overruns = ur22_session.count_overruns(log_text)
        if ur22_session.last_overruns is not None:
            ur22_session.last_overruns += self.overruns
        if exc_type is not None:
            return False
        local = self.wav_dir / f"{self.name}.ur22take"
        self.wav_dir.mkdir(parents=True, exist_ok=True)
        if self.remote:
            r = subprocess.run(["scp", "-q", f"{APPLIANCE_HOST}:{self.path}", str(local)],
                               timeout=60, capture_output=True)
            if r.returncode != 0:
                raise RuntimeError(f"UR22 take {self.name}: copy failed: {r.stderr.decode()[:200]}")
        else:
            shutil.copyfile(self.path, local)
        (self.wav_dir / f"{self.name}.ur22take.log").write_text(log_text)
        try:
            start = float(start_text)
        except ValueError as e:
            raise RuntimeError(f"UR22 take {self.name}: no start stamp ({start_text!r})") from e
        rate = self.setup.get("rate")
        if rate != self.sample_rate:
            raise RuntimeError(
                f"UR22 take {self.name}: arecord ran at {rate} Hz, not {self.sample_rate} "
                "(a stream on the same clock holds its rate)")
        (self.wav_dir / f"{self.name}.ur22").write_text(f"take,{rate},{start:.6f}")
        capture.keep_ur22_take(self.name, f"take,{rate},{start:.6f}")
        self._run(f"rm -f {self.path} {self.log} {self.start_stamp_path}", timeout=5)
        return False
