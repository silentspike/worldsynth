"""Capture layer — Engine record + UR22 + NFS + Run-IDs + Ready-Marker."""
import json
import os
import shutil
import threading
import time
from datetime import datetime
from pathlib import Path
from typing import Protocol

import numpy as np

from . import ur22_align


from .site import APPLIANCE_NFS as _APPLIANCE_NFS  # private/site.env (audio_ears/core/site.py)
NFS_DIR = Path(_APPLIANCE_NFS)
WAV_DIR = Path("quality_results/wav")
SAMPLE_RATE = 48000

_record_lock = threading.Lock()
_record_seq = 0

# UR22 persistent capture state — imported from ur22.py
_UR22_BPS = SAMPLE_RATE * 2 * 3  # S24_3LE: 48000 * 2ch * 3bytes = 288000

def _get_ur22_start_time():
    try:
        from .ur22 import get_ur22_start_time
        return get_ur22_start_time()
    except ImportError:
        return None


class WsSender(Protocol):
    def __call__(self, text: str) -> None: ...


from . import site

APPLIANCE_HOST = site.APPLIANCE_HOST
# The recordings of the engine measured (its instance's directory, see site.ears_dir).
APPLIANCE_EARS_DIR = site.ears_dir()
# With the ssh settings of whoever measures: the key for the appliance may
# be named there alone. Nobody sits there to type a password.
SSH_OPTIONS = ("-o", "BatchMode=yes")
SSH_BASE_CMD = ["ssh", *SSH_OPTIONS, APPLIANCE_HOST]
# One ready check is a fresh SSH connection plus a Python start on the
# appliance. On a slow link the handshake alone takes several seconds.
READY_CHECK_TIMEOUT_S = 12.0
# How long after its end a recording may take to get its marker.
CAPTURE_READY_DEADLINE_S = 20.0


def _is_local_appliance() -> bool:
    """Whether this run is on the appliance (see core.site)."""
    # The root, not the instance's directory: an instance makes that with
    # its first recording.
    root = APPLIANCE_EARS_DIR if APPLIANCE_EARS_DIR != site.ears_dir() else site.APPLIANCE_DIR
    return site.on_appliance(root)

class CaptureError(RuntimeError):
    """A recording that cannot be analysed: failed in the engine, never
    finished, or not copied. Raised instead of analysing what is there."""


def _capture_state(run_id: str) -> str:
    """'ready', 'failed' or 'pending': the marker the engine's capture writer
    leaves beside `{run_id}.raw` (src/io/capture_writer.zig).

    On the appliance the markers are read directly (listdir as well: ZFS can
    show a new directory entry late). From elsewhere one SSH connection runs
    a shell test; it asked a script at /srv/ears/remote_analyze.py before,
    which is not deployed there, so every check failed, every recording
    waited out its deadline and was copied as it was (#538). Raises
    CaptureError when the appliance was not asked: that was "pending" too,
    and the engine was blamed for a recording it had finished.
    """
    if _is_local_appliance():
        ears = Path(APPLIANCE_EARS_DIR)
        for marker in ("ready", "failed"):
            if (ears / f"{run_id}.{marker}").exists():
                return marker
        entries = set(os.listdir(str(ears)))
        for marker in ("ready", "failed"):
            if f"{run_id}.{marker}" in entries:
                return marker
        return "pending"

    import subprocess
    base = f"{APPLIANCE_EARS_DIR}/{run_id}"
    script = (f"if [ -e {base}.ready ]; then echo ready; "
              f"elif [ -e {base}.failed ]; then echo failed; else echo pending; fi")
    try:
        r = subprocess.run([*SSH_BASE_CMD, script], capture_output=True, text=True,
                           timeout=READY_CHECK_TIMEOUT_S)
    except subprocess.TimeoutExpired:
        raise CaptureError(f"the appliance did not answer within {READY_CHECK_TIMEOUT_S:.0f} s") from None
    state = r.stdout.strip()
    if r.returncode != 0 or state not in ("ready", "failed", "pending"):
        raise CaptureError(f"the appliance was not reached: {(r.stderr or state).strip()[-200:] or f'exit {r.returncode}'}")
    return state


def copy_from_appliance(remote: str, local: Path, attempts: int = 3) -> None:
    """Copy one file of the appliance. Raises FileNotFoundError when it is not there, CaptureError with what scp said
    when it did not arrive."""
    import subprocess
    last = ""
    for attempt in range(attempts):
        try:
            r = subprocess.run(["scp", "-q", *SSH_OPTIONS, f"{APPLIANCE_HOST}:{remote}", str(local)],
                               timeout=30, capture_output=True, text=True)
            if r.returncode == 0 and local.exists() and local.stat().st_size > 0:
                return
            last = (r.stderr or "").strip()[-200:] or f"exit {r.returncode}"
            if f"{Path(remote).name}: No such file" in last:  # of this file, not of a key ssh looked for
                raise FileNotFoundError(remote)
        except subprocess.TimeoutExpired:
            last = "timed out after 30 s"
        time.sleep(1.0 + attempt)
    raise CaptureError(f"{Path(remote).name}: copying from the appliance failed {attempts} times: {last}")


def for_the_engine(local: Path) -> str:
    """The path under which the engine measured reads `local`: the file itself where the engine runs on this machine, else
    a copy put on the appliance. Raises CaptureError with what scp said when it did not arrive."""
    if site.engine_is_here():
        return str(local)
    import subprocess
    remote = f"/tmp/{local.parent.name}-{local.name}"
    r = subprocess.run(["scp", "-q", *SSH_OPTIONS, str(local), f"{APPLIANCE_HOST}:{remote}"],
                       timeout=30, capture_output=True, text=True)
    if r.returncode != 0:
        raise CaptureError(f"{local.name}: copying to the appliance failed: {(r.stderr or '').strip()[-200:] or f'exit {r.returncode}'}")
    return remote


def remove_for_the_engine(path: str) -> None:
    """Takes a copy of for_the_engine off the appliance; a file of this machine is its owner's."""
    if not site.engine_is_here():
        import subprocess
        subprocess.run([*SSH_BASE_CMD, "rm", "-f", "--", path], timeout=30, capture_output=True)


def _copy_from_appliance(run_id: str, local_raw_path: Path) -> None:
    """Copy `{run_id}.raw` from the appliance; raises CaptureError if it does
    not arrive whole. A failed copy was passed over before, and a suite went
    on with an empty file (#538)."""
    try:
        copy_from_appliance(f"{APPLIANCE_EARS_DIR}/{run_id}.raw", local_raw_path)
    except FileNotFoundError as missing:
        raise CaptureError(f"{run_id}: marked whole, but {missing} is not on the appliance") from None


def _resolve_ur22_session_file(part: int = 1) -> Path | None:
    """The UR22 session of this run, or a later part of it: a copy, or on the appliance a link to it (core/ur22.py).
    No other place is asked: a file left in an earlier one went before this, and an old recording was judged as the
    new."""
    session = WAV_DIR / ("_ur22_session.raw" if part == 1 else f"_ur22_session.{part}.raw")
    try:
        return session if session.is_file() else None
    except OSError:
        return None


def _load_engine_f32_stereo_raw(path: Path) -> np.ndarray | None:
    """Return interleaved stereo float32 samples when engine raw uses f32.

    WorldSynth's engine capture writes raw interleaved f32 samples in --capture
    mode. Older helpers also see S24_3LE payloads, so keep this conservative:
    only accept finite, even-count float32 data with a plausible audio range.
    """
    if not path.exists() or path.stat().st_size < 8 or path.stat().st_size % 8 != 0:
        return None
    samples = np.fromfile(str(path), dtype=np.float32)
    if samples.size < 2 or samples.size % 2 != 0:
        return None
    probe = samples[: min(samples.size, 48000)]
    if not np.all(np.isfinite(probe)):
        return None
    if float(np.max(np.abs(probe))) > 4.0:
        return None
    return samples.astype(np.float64)


def _engine_capture_f32(path: Path, name: str) -> np.ndarray:
    """The engine's capture as interleaved stereo float32.

    The capture writer writes nothing else (src/io/capture_writer.zig). A
    file that did not decode as plausible f32 in its first second (NaN, Inf
    or a peak over 4) was read as S24 before, and NaN in a recording became
    noise near full scale (#538, A15). Now such a sample is an error.
    """
    size = path.stat().st_size
    if size < 8 or size % 8 != 0:
        raise CaptureError(f"recording {name}: {size} bytes is no whole number of stereo f32 frames")
    samples = np.fromfile(str(path), dtype=np.float32)
    bad = np.flatnonzero(~np.isfinite(samples))
    if bad.size:
        frame = int(bad[0]) // 2
        raise CaptureError(f"recording {name}: {bad.size} samples NaN or Inf, the first in frame "
                           f"{frame} ({frame / SAMPLE_RATE:.3f} s)")
    return samples


def _fetch_take(name: str, run_id: str) -> Path:
    """The engine's recording `run_id` as `{name}.raw`, and as the float32 file the suites load."""
    local_path, local_raw_path = WAV_DIR / f"{name}.f32raw", WAV_DIR / f"{name}.raw"
    # Never analyse a capture left over from an earlier run with this name.
    local_path.unlink(missing_ok=True)
    local_raw_path.unlink(missing_ok=True)
    if _is_local_appliance():
        shutil.copy2(str(Path(APPLIANCE_EARS_DIR) / f"{run_id}.raw"), str(local_raw_path))
    else:
        _copy_from_appliance(run_id, local_raw_path)
    _engine_capture_f32(local_raw_path, name).tofile(str(local_path))
    return local_path


def record_raw(ws_send: WsSender, name: str, duration_s: float) -> Path:
    """Record audio via engine. Serialized — only one recording at a time.

    The engine writes /srv/ears/{run_id}.raw and, when it is whole, a
    `.ready` marker (`.failed` when it is not). The marker is read on the
    appliance or with one SSH shell test; the recording is copied (scp from
    elsewhere) and converted into the local `.f32raw` cache. Raises
    CaptureError for a failed, unfinished or uncopied recording and for one
    with NaN or Inf in it.
    """
    global _record_seq

    with _record_lock:
        _record_seq += 1
        dur = max(0.5, duration_s)
        run_id = f"run_{datetime.now().strftime('%Y%m%dT%H%M%S')}_{_record_seq:04d}"
        record_started_at = time.time()

        # Send record command
        ws_send(json.dumps({"cmd": "record", "val": dur + 0.3, "id_str": run_id}))

        # Sleep for expected recording duration first
        time.sleep(dur + 0.3)

        # Wait for the engine's marker. A file without `.ready` is not a
        # recording: the capture failed (`.failed`, the engine says why in its
        # log: "capture: INCOMPLETE ... dropped N") or did not finish. Both
        # were analysed before: after 20 s whatever was there was copied, and
        # on the appliance a file whose size stood still was taken (#538).
        local_appliance = _is_local_appliance()
        deadline = time.time() + CAPTURE_READY_DEADLINE_S
        while True:
            try:
                state, unasked = _capture_state(run_id), ""
            except CaptureError as error:  # one refused connection is no verdict: asked again until the deadline
                state, unasked = "pending", str(error)
            if state != "pending" or time.time() >= deadline:
                break
            time.sleep(0.2 if local_appliance else 0.5)
        if state != "ready":
            what = ("the engine marked it failed (see 'capture: INCOMPLETE' in its log)" if state == "failed"
                    else f"whether it is whole is not known: {unasked}" if unasked
                    else f"no .ready within {CAPTURE_READY_DEADLINE_S:.0f} s of its end")
            raise CaptureError(f"recording {name} ({run_id}): {what}")

        # Store run_id→name mapping for later analysis
        WAV_DIR.mkdir(parents=True, exist_ok=True)
        meta_path = WAV_DIR / f"{name}.run_id"
        meta_path.write_text(run_id)

        local_path = _fetch_take(name, run_id)

    # Log UR22 segment timestamps
    _log_ur22_segment(name, dur, started_at=record_started_at, settle_after_s=0.5)

    n_bytes = local_path.stat().st_size if local_path.exists() else 0
    print(f"    {name}: {dur:.1f}s, {n_bytes} bytes")
    return local_path


def set_run_id(name: str, run_id: str) -> None:
    """A result kept from an earlier run of a suite goes by the recording it was measured on, and by its place in the loop."""
    (WAV_DIR / f"{name}.run_id").write_text(run_id)
    try:  # the file under this name is that of the last run: the loop would be held against another take
        _fetch_take(name, run_id)
    except (CaptureError, OSError) as error:
        (WAV_DIR / f"{name}.ur22").unlink(missing_ok=True)
        print(f"    {name}: NOT MEASURED over the UR22: the recording {run_id} is not there any more ({error})", flush=True)
        return
    place = _UR22_PLACES.get(run_id)
    if place:
        (WAV_DIR / f"{name}.ur22").write_text(place)
        if run_id in _UR22_TAKES:
            (WAV_DIR / f"{name}.ur22take").write_bytes(_UR22_TAKES[run_id])
    else:  # the loop missed it, or was not there: the place that stands there is that of a later recording
        (WAV_DIR / f"{name}.ur22").unlink(missing_ok=True)


def keep_ur22_take(name: str, place: str) -> None:
    """The loop's take of its own (ur22.Ur22Take) goes with the engine's recording made in it, for `set_run_id`."""
    if run_id := get_run_id(name):
        _UR22_PLACES[run_id], _UR22_TAKES[run_id] = place, (WAV_DIR / f"{name}.ur22take").read_bytes()


def get_run_id(name: str) -> str:
    """Get the run_id for a recording name."""
    meta_path = WAV_DIR / f"{name}.run_id"
    if meta_path.exists():
        return meta_path.read_text().strip()
    return ""

    # Log UR22 segment timestamps
    _log_ur22_segment(name, dur)

    n_bytes = local_path.stat().st_size if local_path.exists() else 0
    n_frames = n_bytes // 8
    print(f"    {name}: {n_frames / SAMPLE_RATE:.1f}s, {n_bytes} bytes")
    return local_path


def load_capture(path: Path, sr: int = SAMPLE_RATE) -> tuple[np.ndarray, np.ndarray, int]:
    """Load audio file → (left, right, sr). Supports .f32raw, .raw (S24_3LE), .wav, .cap."""
    path = Path(path)
    if path.suffix == '.f32raw':
        samples = np.fromfile(str(path), dtype=np.float32).astype(np.float64)
        if len(samples) < 2:
            return np.zeros(1), np.zeros(1), sr
        return samples[0::2], samples[1::2], sr

    elif path.suffix == '.raw':
        f32_samples = _load_engine_f32_stereo_raw(path)
        if f32_samples is not None:
            return f32_samples[0::2], f32_samples[1::2], sr

        # S24_3LE stereo
        raw_bytes = np.fromfile(str(path), dtype=np.uint8)
        if len(raw_bytes) < 6:
            return np.zeros(1), np.zeros(1), sr
        n_samples = len(raw_bytes) // 3
        raw_bytes = raw_bytes[:n_samples * 3].reshape(-1, 3)
        samples_i32 = (raw_bytes[:, 0].astype(np.int32) |
                       (raw_bytes[:, 1].astype(np.int32) << 8) |
                       (raw_bytes[:, 2].astype(np.int32) << 16))
        samples_i32[samples_i32 >= 0x800000] -= 0x1000000
        samples = samples_i32.astype(np.float64) / (2**23)
        return samples[0::2], samples[1::2], sr

    elif path.suffix == '.cap':
        seg_info = path.read_text().strip().split(',')
        start_byte, end_byte = int(seg_info[0]), int(seg_info[1])
        cap_file = NFS_DIR / "worldsynth-live.wav"
        if not cap_file.exists():
            return np.zeros(1), np.zeros(1), sr
        with open(cap_file, 'rb') as f:
            f.seek(start_byte)
            raw = f.read(end_byte - start_byte)
        if len(raw) < 8:
            return np.zeros(1), np.zeros(1), sr
        n_frames = len(raw) // 8
        samples = np.frombuffer(raw[:n_frames * 8], dtype=np.float32).astype(np.float64)
        return samples[0::2], samples[1::2], sr

    else:
        import soundfile as sf
        data, file_sr = sf.read(str(path), dtype='float64')
        if data.ndim == 2:
            return data[:, 0], data[:, 1], file_sr
        return data, data, file_sr


def record_and_load(ws_send: WsSender, name: str, duration_s: float) -> tuple[np.ndarray, int]:
    """Convenience: record + load + mono mix.

    Tries to load from local NFS cache first (for backward compat).
    If not available, returns a minimal signal and analysis should use
    remote_analyze() with the run_id instead.
    """
    path = record_raw(ws_send, name, duration_s)
    if path.exists() and path.stat().st_size > 0:
        left, right, sr = load_capture(path)
        mono = (left + right) * 0.5
        return mono.astype(np.float32), sr
    else:
        # No local file — return silence placeholder.
        # Callers should use remote_analyze(get_run_id(name), ...) for real analysis.
        return np.zeros(int(duration_s * SAMPLE_RATE), dtype=np.float32), SAMPLE_RATE


# Set while a UR22 take of its own records (core.ur22.Ur22Take, #538): the
# recording is not in the session, and the take writes its own meta file.
ur22_take_active = False


# Where in the session a recording lies, by its run id; "" for one the recorder missed.
_UR22_PLACES: dict[str, str] = {}
_UR22_TAKES: dict[str, bytes] = {}  # the same for a take of the loop's own: a few seconds at another rate
_UR22_LOST: dict[str, str] = {}


class LoopLost(str):
    """Why a recording is not in the loop although the run records it. What the engine wrote of it is good."""


def lost_to_the_loop() -> dict[str, str]:
    """The recordings since the last call that the UR22 did not record, by run id, and why."""
    lost = dict(_UR22_LOST)
    _UR22_LOST.clear()
    return lost


def _log_ur22_segment(
    name: str,
    dur: float,
    started_at: float | None = None,
    settle_after_s: float = 0.5,
) -> None:
    """Save UR22 segment byte offsets for later alignment."""
    if ur22_take_active:
        return
    _ur22_start_time = _get_ur22_start_time()
    if _ur22_start_time is None:
        return
    from . import ur22
    ur22_meta, run_id = WAV_DIR / f"{name}.ur22", get_run_id(name)
    if ur22._ended or ur22.ur22_recorder_died():
        # No recorder, no place: one of an earlier pass would be read as this one's.
        ur22_meta.unlink(missing_ok=True)
        if not ur22._ended:
            _UR22_PLACES[run_id] = ""
            _UR22_LOST[run_id or name] = LoopLost(f"{name}: the UR22 recorder had stopped")
            print(f"    {name}: NOT MEASURED over the UR22: its recorder has stopped", flush=True)
        return
    if started_at is None:
        now = time.time()
        ur22_start = max(0, now - dur - settle_after_s - _ur22_start_time)
        ur22_end = now - _ur22_start_time
    else:
        ur22_start = max(0, started_at - _ur22_start_time)
        ur22_end = max(ur22_start, ur22_start + dur + settle_after_s)
    s_byte = int(ur22_start * _UR22_BPS) // 6 * 6
    e_byte = int(ur22_end * _UR22_BPS) // 6 * 6
    ur22_meta.write_text(f"{s_byte},{e_byte}" + (f",{ur22._part}" if ur22._part > 1 else ""))
    if run_id:
        _UR22_PLACES[run_id] = ur22_meta.read_text()


_UR22_ALIGNMENTS: dict = {}
_RAW_MTIMES: dict[str, float] = {}
_RUN_ID_MAX_AGE_S = 4 * 3600


def _engine_stereo_for_alignment(name: str, sr: int) -> tuple[np.ndarray, np.ndarray] | None:
    """Left and right channel of the engine capture, used to locate it in the UR22 session."""
    path = WAV_DIR / f"{name}.f32raw"
    try:
        if not path.exists() or path.stat().st_size < 8:
            return None
    except OSError:
        return None
    left, right, _ = load_capture(path, sr)
    return left, right


def _raw_mtime_for(name: str) -> float | None:
    """End of the engine recording on the appliance clock.

    All recordings of the current run are fetched in one round trip and cached.
    """
    run_id = get_run_id(name)
    if not run_id:
        return None
    if run_id not in _RAW_MTIMES:
        metas = []
        for meta in WAV_DIR.glob("*.run_id"):
            try:
                metas.append((meta.stat().st_mtime, meta.read_text().strip()))
            except OSError:
                continue
        newest = max((mtime for mtime, _ in metas), default=0.0)
        pending = sorted({
            rid for mtime, rid in metas
            if rid and rid not in _RAW_MTIMES and mtime >= newest - _RUN_ID_MAX_AGE_S
        } | {run_id})
        host = None if _is_local_appliance() else APPLIANCE_HOST
        fetched = ur22_align.fetch_raw_mtimes(pending, ears_dir=APPLIANCE_EARS_DIR, host=host)
        for rid in pending:
            _RAW_MTIMES[rid] = fetched.get(rid, float("nan"))
    value = _RAW_MTIMES.get(run_id, float("nan"))
    return None if value != value else value


def calibration_offsets_db(calibration: dict | None) -> tuple[float, float] | None:
    """Calibrated loopback level offset per channel in dB (UR22 minus engine)."""
    if not calibration or calibration.get("ur22_ref_db", -200.0) <= -150.0:
        return None
    mono = calibration.get("gain_offset_db")
    left = calibration.get("gain_offset_l_db", mono)
    right = calibration.get("gain_offset_r_db", mono)
    if left is None or right is None:
        return None
    return float(left), float(right)


def _calibration_gains(calibration: dict | None) -> tuple[float, float] | None:
    """Linear loopback gain per channel, negative if the loopback inverts."""
    offsets = calibration_offsets_db(calibration)
    if offsets is None:
        return None
    polarity = -1.0 if calibration.get("ur22_polarity", 1) < 0 else 1.0
    return polarity * float(10.0 ** (offsets[0] / 20.0)), polarity * float(10.0 ** (offsets[1] / 20.0))


def _calibration_latency_frames(calibration: dict | None) -> int:
    latency = (calibration or {}).get("latency_samples")
    return int(latency) if isinstance(latency, (int, float)) else 0


def get_ur22_alignment(name: str):
    """Alignment found by the last load_ur22_segment(name) call, if any."""
    return _UR22_ALIGNMENTS.get(name)


def _part_of(name: str) -> int:
    """The part of the UR22 session a recording lies in."""
    try:
        place = (WAV_DIR / f"{name}.ur22").read_text().strip().split(",")
    except OSError:
        return 1
    return int(place[2]) if len(place) == 3 and place[0] != "take" else 1


def load_ur22_segment(
    name: str,
    sr: int = SAMPLE_RATE,
    calibration: dict | None = None,
) -> tuple[np.ndarray, np.ndarray, int] | None:
    """Load the UR22 segment that belongs to an engine capture.

    With a `calibration` (gain offset and latency of the session) the position
    is also exact for captures that start inside a decaying note.

    The segment is located on the appliance clock and refined by content, see
    ur22_align. It starts at the engine capture and has the same length, so
    both can be compared sample for sample. Without an engine capture the
    controller-side byte offsets from the `.ur22` meta file are used.
    """
    ur22_meta = WAV_DIR / f"{name}.ur22"
    if not ur22_meta.exists():
        return None
    seg_info = ur22_meta.read_text().strip().split(',')
    if seg_info[0] == "take":
        return _load_ur22_take(name, seg_info, calibration)
    if len(seg_info) not in (2, 3):
        return None
    start_byte, end_byte = int(seg_info[0]), int(seg_info[1])
    ur22_file = _resolve_ur22_session_file(_part_of(name))
    if ur22_file is None:
        return None
    try:
        file_size = ur22_file.stat().st_size
    except OSError:
        return None

    engine_lr = _engine_stereo_for_alignment(name, sr)
    session_start = ur22_align.read_session_start(ur22_file)
    session_clock = ur22_align.read_session_clock(ur22_file, sr)
    alignment = ur22_align.align_capture(
        engine_lr, ur22_file, sr,
        legacy_start_frame=start_byte // ur22_align.UR22_BYTES_PER_FRAME,
        session_start=session_start,
        raw_mtime=_raw_mtime_for(name) if (session_start is not None or session_clock is not None) else None,
        gain=_calibration_gains(calibration),
        latency_frames=_calibration_latency_frames(calibration),
        session_clock=session_clock,
    )
    _UR22_ALIGNMENTS[name] = alignment

    if engine_lr is not None and len(engine_lr[0]) > 0:
        n_frames = len(engine_lr[0])
    else:
        n_frames = (min(end_byte, file_size) - start_byte) // ur22_align.UR22_BYTES_PER_FRAME
    if n_frames < 1 or alignment.frame * ur22_align.UR22_BYTES_PER_FRAME >= file_size:
        return None
    left, right, _ = ur22_align.read_session_frames(ur22_file, alignment.frame, n_frames)
    if len(left) < 1:
        return None
    return left, right, sr


# How far back the pause before a recording is looked for, and the piece of it that counts: the quietest one, for the
# note before may still be fading, and this one was struck up to half a second earlier than asked for.
UR22_PAUSE_S = 2.0
UR22_PAUSE_PIECE_S = 0.2


def ur22_pause_rms_db(name: str, before_s: float) -> float | None:
    """The noise of the loop right before a recording, dBFS of the mono sum, audible band.

    `before_s` is how long before the recording its note was struck. Only for a recording whose copy has been
    loaded (load_ur22_segment finds its place); None where the capture of the loop holds no such pause.
    """
    from ..analyzers.objective.spectrum import audible_rms_db

    alignment = _UR22_ALIGNMENTS.get(name)
    session = _resolve_ur22_session_file(_part_of(name))
    if alignment is None or session is None or (WAV_DIR / f"{name}.ur22take").exists():
        return None
    # A twentieth of a second clear of the strike.
    end = alignment.frame - int((before_s + 0.05) * SAMPLE_RATE)
    start = max(0, end - int(UR22_PAUSE_S * SAMPLE_RATE))
    piece = int(UR22_PAUSE_PIECE_S * SAMPLE_RATE)
    if end - start < piece:
        return None
    left, right, _first = ur22_align.read_session_frames(session, start, end - start)
    if len(left) < end - start:
        return None
    mono = 0.5 * (left + right)
    return min(float(audible_rms_db(mono[at:at + piece], SAMPLE_RATE)) for at in range(0, len(mono) - piece + 1, piece // 4))


def _load_ur22_take(name: str, meta: list[str], calibration: dict | None):
    """The UR22 segment of a recording with a take of its own (#538).

    The meta file reads `take,<rate>,<start stamp>`; the take lies next to it
    as `<name>.ur22take` (S24_3LE stereo at that rate). Returns
    (left, right, rate) like load_ur22_segment, the rate being the take's.
    """
    if len(meta) != 3:
        return None
    try:
        rate = int(meta[1])
        take_start = float(meta[2])
    except ValueError:
        return None
    path = WAV_DIR / f"{name}.ur22take"
    try:
        take_left, take_right = ur22_align.decode_s24_stereo(path.read_bytes())
    except OSError:
        return None
    engine_lr = _engine_stereo_for_alignment(name, rate)
    if engine_lr is None or len(engine_lr[0]) == 0 or len(take_left) == 0:
        return None
    n_frames = len(engine_lr[0])
    raw_mtime = _raw_mtime_for(name)
    expected = 0 if raw_mtime is None else int(round((raw_mtime - n_frames / rate - take_start) * rate))
    alignment = ur22_align.align_take(
        engine_lr, take_left, take_right,
        expected_frame=expected,
        gain=_calibration_gains(calibration),
        latency_frames=_calibration_latency_frames(calibration),
    )
    _UR22_ALIGNMENTS[name] = alignment
    left = take_left[alignment.frame:alignment.frame + n_frames]
    right = take_right[alignment.frame:alignment.frame + n_frames]
    if len(left) < 1:
        return None
    return left, right, rate


def collect_ur22_signal_results(
    modified_after: float | None = None,
    exclude_prefixes: tuple[str, ...] = ("cal_",),
    sr: int = SAMPLE_RATE,
) -> list[dict]:
    """Collect RMS data for current-run UR22 segments."""
    results = []
    if not WAV_DIR.exists():
        return results

    for ur22_meta in sorted(WAV_DIR.glob("*.ur22")):
        stem = ur22_meta.stem
        if exclude_prefixes and any(stem.startswith(prefix) for prefix in exclude_prefixes):
            continue
        try:
            if modified_after is not None and ur22_meta.stat().st_mtime < modified_after:
                continue
        except OSError:
            continue

        segment = load_ur22_segment(stem, sr)
        if segment is None:
            continue
        left, right, _ = segment
        mono = (left + right) * 0.5
        ur22_rms = float(20 * np.log10(np.sqrt(np.mean(mono ** 2)) + 1e-30))
        results.append({"name": stem, "ur22_rms": ur22_rms})

    return results
