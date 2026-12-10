"""Locate engine captures inside the UR22 loopback session.

The UR22 loopback is recorded as one long session file on the appliance.
Every engine capture has to be found inside it. Two things make that exact:

1. The nominal position comes from the appliance clock only: the start stamp
   of the session and the modification time of the engine's raw file (its last
   write, i.e. the end of the recording). Timestamps of the controlling machine
   are not used; they shift with network delay and SSH connection setup.
2. The nominal position is refined by normalised cross-correlation between the
   engine capture and the session, so the analog round trip latency and the
   start-up time of arecord drop out.

Without appliance timing the legacy controller-side position is used with a
wide search window.
"""
from __future__ import annotations

import subprocess
from dataclasses import dataclass
from pathlib import Path

import numpy as np

UR22_BYTES_PER_FRAME = 6  # S24_3LE, stereo
ENGINE_BYTES_PER_FRAME = 8  # float32, stereo

# Search window around an appliance-clock position. Covers arecord start-up,
# ALSA buffering and the analog round trip with a wide margin.
REFINE_WINDOW_S = 0.35
# Search window around a controller-clock position: the session starts later
# than the controller believes (SSH connection setup, seconds on a slow link).
LEGACY_WINDOW_BEFORE_S = 4.0
LEGACY_WINDOW_AFTER_S = 1.0
# Engine captures quieter than this cannot be located by content.
MIN_LOCATE_RMS = 1e-4  # -80 dBFS
# Below this correlation the content match is not trusted.
MIN_LOCATE_CORR = 0.3
# Matched-filter maxima within this fraction of the strongest one count as
# equally good (steady periodic signals); the one nearest to the nominal
# position wins. A decaying tone loses more than this per period.
PEAK_TIE_FRACTION = 0.999
# With a known gain, positions whose residual energy differs by less than this
# fraction of the expected signal energy count as equally good.
RESIDUAL_TIE_FRACTION = 2e-4
SESSION_START_SUFFIX = ".start"
SESSION_CLOCK_SUFFIX = ".clock"
# Arrival times are logged by a normal-priority process and can be late by a
# few milliseconds. A delay is gone again within this time; a loss stays.
CLOCK_ENVELOPE_S = 0.2
# Start and end of the log are left out when the clock rate is estimated.
CLOCK_EDGE_S = 2.0
# A jump of the deficit by this many frames between two entries (1 ms at
# 48 kHz) is a loss; clock drift moves it by a fraction of a frame.
LOSS_STEP_FRAMES = 48.0


@dataclass
class Alignment:
    """Where an engine capture was found in the UR22 session."""

    frame: int  # first frame of the capture in the session
    nominal_frame: int  # position predicted from timestamps
    corr: float  # normalised cross-correlation at `frame` (0 if not located)
    located: bool  # True if the position was confirmed by content
    clock: str  # "appliance", "controller" or "take": source of the nominal position
    polarity: int = 1  # -1 if the loopback inverts the signal
    channel: int | None = None  # 0 = left, 1 = right: the channel that was matched; None = mono mix
    stream_lost_ms: float = 0.0  # milliseconds the UR22 stream lost while this capture ran

    def lag_frames(self) -> int:
        return self.frame - self.nominal_frame


def decode_s24_stereo(raw: bytes | np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """Decode interleaved S24_3LE stereo into two float64 arrays in [-1, 1)."""
    data = np.frombuffer(raw, dtype=np.uint8) if isinstance(raw, (bytes, bytearray)) else raw
    n_samples = len(data) // 3
    n_samples -= n_samples % 2
    if n_samples < 2:
        return np.zeros(0), np.zeros(0)
    triplets = data[: n_samples * 3].reshape(-1, 3)
    values = (
        triplets[:, 0].astype(np.int32)
        | (triplets[:, 1].astype(np.int32) << 8)
        | (triplets[:, 2].astype(np.int32) << 16)
    )
    values[values >= 0x800000] -= 0x1000000
    samples = values.astype(np.float64) / float(1 << 23)
    return samples[0::2], samples[1::2]


def read_session_frames(session_file: Path, start_frame: int, n_frames: int) -> tuple[np.ndarray, np.ndarray, int]:
    """Read frames from the session file, clipped to its size.

    Returns (left, right, first_frame_actually_read).
    """
    total_frames = session_file.stat().st_size // UR22_BYTES_PER_FRAME
    first = max(0, min(start_frame, total_frames))
    last = max(first, min(start_frame + n_frames, total_frames))
    if last <= first:
        return np.zeros(0), np.zeros(0), first
    with open(session_file, "rb") as handle:
        handle.seek(first * UR22_BYTES_PER_FRAME)
        raw = handle.read((last - first) * UR22_BYTES_PER_FRAME)
    left, right = decode_s24_stereo(raw)
    return left, right, first


def locate(
    engine: np.ndarray,
    region: np.ndarray,
    expected_index: int,
    gain: float | None = None,
) -> tuple[int, float, bool, int]:
    """Find `engine` inside `region`.

    `expected_index` is where the capture is expected to start within the
    region; `gain` is the calibrated linear gain of the loopback (UR22 over
    engine, negative if the loopback inverts), if known.
    Returns (index, normalised correlation, located, polarity).

    Three cases have to be told apart:

    * A steady tone that sounds before and after the capture matches equally
      well at every period. All such positions are equivalent; the one nearest
      to the expected position is taken.
    * Without a known gain the position is the maximum of the plain
      cross-correlation (matched filter), and the polarity is taken from its
      strongest response. The normalised correlation cannot be used for the
      position: a decaying periodic signal is self-similar and its normalised
      correlation barely changes when shifted by whole periods. This mode is
      meant for the broadband calibration burst.
    * A capture that starts in the middle of a decaying note defeats the
      matched filter as well: the earlier, louder part of the same note
      correlates even more strongly. With a known gain the position is the
      one with the smallest residual |region - gain * engine|^2, which
      penalises a window that is too loud just like one that is too quiet.
    """
    from scipy.signal import fftconvolve

    n = len(engine)
    fallback = max(0, min(expected_index, max(0, len(region) - n)))
    if n < 64 or len(region) < n:
        return fallback, 0.0, False, 1

    template = np.asarray(engine, dtype=np.float64) - float(np.mean(engine))
    template_energy = float(np.dot(template, template))
    if np.sqrt(template_energy / n) < MIN_LOCATE_RMS:
        return fallback, 0.0, False, 1

    signal = np.asarray(region, dtype=np.float64) - float(np.mean(region))
    matched = fftconvolve(signal, template[::-1], mode="valid")
    cumulative = np.concatenate(([0.0], np.cumsum(signal * signal)))
    window_energy = cumulative[n:] - cumulative[:-n]

    if gain is None:
        polarity = -1 if matched[int(np.argmax(np.abs(matched)))] < 0 else 1
        score = matched * polarity
        tolerance = float(np.max(score)) * (1.0 - PEAK_TIE_FRACTION)
    else:
        polarity = -1 if gain < 0 else 1
        # gain^2 * E_template - residual energy, up to a constant: larger is better.
        score = 2.0 * float(gain) * matched - window_energy
        tolerance = float(gain) ** 2 * template_energy * RESIDUAL_TIE_FRACTION

    best_score = float(np.max(score))
    is_local_max = np.ones(len(score), dtype=bool)
    is_local_max[1:] &= score[1:] >= score[:-1]
    is_local_max[:-1] &= score[:-1] >= score[1:]
    candidates = np.flatnonzero(is_local_max & (score >= best_score - tolerance))
    best = int(candidates[np.argmin(np.abs(candidates - expected_index))])

    if window_energy[best] < template_energy * 1e-6:
        return fallback, 0.0, False, polarity
    corr = float(polarity * matched[best] / np.sqrt(window_energy[best] * template_energy))
    corr = max(corr, _between_samples_corr(signal[best:best + n], template, polarity))
    if corr < MIN_LOCATE_CORR:
        return fallback, corr, False, polarity
    return best, corr, True, polarity


def _between_samples_corr(window: np.ndarray, template: np.ndarray, polarity: int) -> float:
    """Normalised correlation at the best position within a sample of `window`.

    The loopback delays by a fraction of a sample (converter filters), so the
    capture never lies exactly on the sample grid of the recording. For a tone
    that costs nothing; for a bright, noise-like signal half a sample is a
    phase error of 90 degrees at 12 kHz, and the correlation of a perfect copy
    at the best whole sample drops to 0.64 for white noise. The template is
    shifted in the frequency domain instead, in steps of 0.05 samples.
    """
    n = min(len(window), len(template))
    if n < 64:
        return 0.0
    w = np.asarray(window[:n], dtype=np.float64)
    t = np.asarray(template[:n], dtype=np.float64)
    energy = float(np.dot(w, w)) * float(np.dot(t, t))
    if energy <= 0.0:
        return 0.0
    cross = np.fft.rfft(w) * np.conj(np.fft.rfft(t))
    turns = np.fft.rfftfreq(n)  # cycles per sample
    weight = np.full(len(cross), 2.0)
    weight[0] = 1.0
    if n % 2 == 0:
        weight[-1] = 1.0
    best = 0.0
    for shift in np.arange(-1.0, 1.0001, 0.05):
        value = float(np.sum(weight * (cross * np.exp(2j * np.pi * turns * shift)).real)) / n
        best = max(best, polarity * value)
    return best / float(np.sqrt(energy))


def fetch_raw_mtimes(
    run_ids: list[str],
    *,
    ears_dir: str,
    host: str | None,
    timeout_s: float = 30.0,
) -> dict[str, float]:
    """Modification times of the engine raw files, on the appliance clock.

    `host=None` means the code runs on the appliance itself.
    """
    if not run_ids:
        return {}
    if host is None:
        result: dict[str, float] = {}
        for run_id in run_ids:
            try:
                result[run_id] = (Path(ears_dir) / f"{run_id}.raw").stat().st_mtime
            except OSError:
                continue
        return result

    files = " ".join(f"{ears_dir}/{run_id}.raw" for run_id in run_ids)
    try:
        completed = subprocess.run(
            ["ssh", host, f"stat -c '%n %.9Y' {files} 2>/dev/null"],
            capture_output=True, text=True, timeout=timeout_s,
        )
    except (subprocess.TimeoutExpired, OSError):
        return {}
    result = {}
    for line in completed.stdout.splitlines():
        parts = line.rsplit(" ", 1)
        if len(parts) != 2:
            continue
        try:
            result[Path(parts[0]).stem] = float(parts[1])
        except ValueError:
            continue
    return result


def read_session_start(session_file: Path) -> float | None:
    """Start stamp of the session (appliance clock), written next to the file."""
    stamp = session_file.with_name(session_file.name + SESSION_START_SUFFIX)
    try:
        return float(stamp.read_text().strip())
    except (OSError, ValueError):
        return None


@dataclass
class SessionClock:
    """Which frame of the UR22 session was recorded at which wall-clock time.

    Built from the arrival log of the capture ("<time> <bytes received>"). The
    stream is not gapless: the USB/IP link to the interface stalls now and
    then and the recording misses that time. `deficit` is the number of
    frames the stream is behind the wall clock, with short logging delays
    removed.
    """

    times: np.ndarray
    frames: np.ndarray
    deficit: np.ndarray
    sr: int

    @classmethod
    def from_text(cls, text: str, sr: int) -> "SessionClock | None":
        rows = []
        for line in text.splitlines():
            parts = line.split()
            if len(parts) != 2:
                continue
            try:
                rows.append((float(parts[0]), int(parts[1]) / UR22_BYTES_PER_FRAME))
            except ValueError:
                continue
        if len(rows) < 2:
            return None
        times = np.array([row[0] for row in rows], dtype=np.float64)
        frames = np.array([row[1] for row in rows], dtype=np.float64)
        raw = (times - times[0]) * sr - (frames - frames[0])
        # A late log entry shows a deficit that the next entries take back;
        # frames that were lost never come back. So the lowest value of the
        # next CLOCK_ENVELOPE_S is the real one.
        step = float(np.median(np.diff(times))) or 0.02
        width = max(1, int(round(CLOCK_ENVELOPE_S / step)))
        # The last entries have no successors that could take a delay back
        # (the entry written when the capture stops is usually late), so they
        # are judged by the lowest value among themselves.
        padded = np.concatenate([raw, np.full(width, raw[-width:].min())])
        windows = np.lib.stride_tricks.sliding_window_view(padded, width + 1)
        deficit = windows.min(axis=1)
        return cls(times, frames, deficit, sr)

    def _index(self, t: float) -> int:
        return int(np.clip(np.searchsorted(self.times, t, side="right") - 1, 0, len(self.times) - 1))

    def frame_at(self, t: float) -> int:
        """Index of the frame that was recorded at wall-clock time `t`."""
        i = self._index(t)
        return int(round(self.frames[0] + (t - self.times[0]) * self.sr - self.deficit[i]))

    def lost_ms_between(self, t0: float, t1: float) -> float:
        """Milliseconds the stream fell behind the wall clock between two times."""
        return float((self.deficit[self._index(t1)] - self.deficit[self._index(t0)]) / self.sr * 1000.0)

    def total_lost_ms(self) -> float:
        return float((self.deficit[-1] - self.deficit[0]) / self.sr * 1000.0)

    def _step_losses(self) -> np.ndarray:
        """Frames lost in steps up to each entry."""
        steps = np.diff(self.deficit)
        steps[steps < LOSS_STEP_FRAMES] = 0.0
        return np.concatenate([[0.0], np.cumsum(steps)])

    def step_loss_ms(self) -> float:
        """Milliseconds lost in steps, without the steady drift of the clocks."""
        return float(self._step_losses()[-1] / self.sr * 1000.0)

    def rate_offset_ppm(self) -> float:
        """How fast the converter clock of the interface runs against the
        clock of the computer, from a line through the steady part of the log.
        A crystal a few ppm off makes the stream fall behind (or get ahead of)
        the wall clock steadily; that is not a loss."""
        if self.times[-1] - self.times[0] < 3 * CLOCK_EDGE_S:
            return 0.0
        steady = (self.times >= self.times[0] + CLOCK_EDGE_S) & (self.times <= self.times[-1] - CLOCK_EDGE_S)
        # Lost frames are added back, a step would bend the line.
        received = (self.frames - self.frames[0]) + self._step_losses()
        slope = np.polyfit(self.times[steady] - self.times[0], received[steady], 1)[0]
        return float((slope / self.sr - 1.0) * 1e6)

    def loss_events(self, min_ms: float = 3.0) -> list[tuple[float, float]]:
        """`(seconds since the first entry, lost ms)` for every step of at least `min_ms`."""
        steps = np.diff(self.deficit) / self.sr * 1000.0
        return [(float(self.times[i + 1] - self.times[0]), float(steps[i])) for i in np.where(steps >= min_ms)[0]]


_CLOCK_CACHE: dict[str, tuple[float, "SessionClock | None"]] = {}


def read_session_clock(session_file: Path, sr: int) -> "SessionClock | None":
    """Arrival log of the session, written next to the session file; None if there is none."""
    path = session_file.with_name(session_file.name + SESSION_CLOCK_SUFFIX)
    try:
        mtime = path.stat().st_mtime
    except OSError:
        return None
    cached = _CLOCK_CACHE.get(str(path))
    if cached is not None and cached[0] == mtime:
        return cached[1]
    try:
        clock = SessionClock.from_text(path.read_text(), sr)
    except OSError:
        clock = None
    _CLOCK_CACHE[str(path)] = (mtime, clock)
    return clock


def _pick_channel(engine) -> tuple[np.ndarray | None, int | None]:
    """Template and channel index for the alignment.

    The loopback is stereo (engine left -> UR22 input 1, right -> input 2), so
    a stereo capture is matched on its louder channel against the same UR22
    channel. A mono array is matched against the mono mix of the session.
    """
    if engine is None:
        return None, None
    if isinstance(engine, tuple):
        left, right = engine
        if len(left) == 0:
            return None, None
        energy_l = float(np.dot(left, left))
        energy_r = float(np.dot(right, right))
        return (left, 0) if energy_l >= energy_r else (right, 1)
    return (engine if len(engine) else None), None


def align_take(
    engine,
    take_left: np.ndarray,
    take_right: np.ndarray,
    *,
    expected_frame: int,
    gain=None,
    latency_frames: int = 0,
) -> Alignment:
    """Where an engine capture sits in a UR22 take of its own (#538).

    A take is a short capture for one recording at another rate or period
    than the session's (see core.ur22.Ur22Take); the whole take is searched.
    `expected_frame` is the start of the engine capture in the take from the
    two clocks (the take's start stamp and the end of the engine recording);
    it decides only between equivalent positions of a steady tone.
    """
    template, channel = _pick_channel(engine)
    if template is None:
        return Alignment(max(0, expected_frame), expected_frame, 0.0, False, "take")
    if channel is None:
        region = (take_left + take_right) * 0.5
    else:
        region = take_left if channel == 0 else take_right
    channel_gain = gain[channel if channel is not None else 0] if isinstance(gain, tuple) else gain
    index, corr, located, polarity = locate(template, region, expected_frame + latency_frames, channel_gain)
    frame = index if located else max(0, expected_frame)
    return Alignment(frame, expected_frame, corr, located, "take", polarity, channel)


def align_capture(
    engine,
    session_file: Path,
    sr: int,
    *,
    legacy_start_frame: int,
    session_start: float | None,
    raw_mtime: float | None,
    gain=None,
    latency_frames: int = 0,
    session_clock: SessionClock | None = None,
) -> Alignment:
    """Determine where an engine capture sits in the UR22 session.

    `engine` is a mono array or a `(left, right)` tuple. `gain` (linear, a
    float or a `(left, right)` tuple) and `latency_frames` come from the
    session calibration once it exists. The latency shifts the expected
    position inside the search window; the reported lag stays relative to the
    timestamp-based position.

    With a `session_clock` the timestamp-based position comes from the arrival
    log of the session, which stays right after the stream has lost samples;
    without it the session is assumed to run gapless from `session_start`.
    """
    template, channel = _pick_channel(engine)
    n_engine = 0 if template is None else len(template)
    stream_lost_ms = 0.0
    if session_clock is not None and raw_mtime is not None and n_engine > 0:
        recording_start = raw_mtime - n_engine / sr
        nominal = session_clock.frame_at(recording_start)
        # The analog round trip ends a little after the engine capture.
        stream_lost_ms = session_clock.lost_ms_between(recording_start, raw_mtime + 0.1)
        before = after = int(REFINE_WINDOW_S * sr)
        clock = "appliance"
    elif session_start is not None and raw_mtime is not None and n_engine > 0:
        recording_start = raw_mtime - n_engine / sr
        nominal = int(round((recording_start - session_start) * sr))
        before = after = int(REFINE_WINDOW_S * sr)
        clock = "appliance"
    else:
        nominal = legacy_start_frame
        before = int(LEGACY_WINDOW_BEFORE_S * sr)
        after = int(LEGACY_WINDOW_AFTER_S * sr)
        clock = "controller"

    if n_engine == 0:
        return Alignment(max(0, nominal), nominal, 0.0, False, clock)

    region_start = nominal - before
    left, right, first = read_session_frames(session_file, region_start, before + after + n_engine)
    if channel is None:
        region = (left + right) * 0.5
    else:
        region = left if channel == 0 else right
    channel_gain = gain[channel if channel is not None else 0] if isinstance(gain, tuple) else gain
    index, corr, located, polarity = locate(template, region, nominal + latency_frames - first, channel_gain)
    frame = first + index if located else max(0, nominal)
    return Alignment(frame, nominal, corr, located, clock, polarity, channel, stream_lost_ms)


def rms_db(signal: np.ndarray) -> float:
    return float(20.0 * np.log10(np.sqrt(np.mean(np.asarray(signal, dtype=np.float64) ** 2)) + 1e-30))


def channel_level_diffs(
    engine_lr: tuple[np.ndarray, np.ndarray],
    ur22_lr: tuple[np.ndarray, np.ndarray],
    offsets_db: tuple[float, float],
    floor_db: float = -80.0,
) -> list[tuple[int, float]]:
    """Level difference per channel between the loopback and the engine.

    Returns `(channel, diff_db)` for every channel on which the engine carries
    signal above `floor_db`; `diff_db` is UR22 minus (engine + calibrated
    offset). Comparing per channel keeps hard-panned and decorrelated stereo
    material exact; a mono mix would weight the channels by the (unequal)
    input gains of the interface.
    """
    diffs: list[tuple[int, float]] = []
    for channel in (0, 1):
        engine_db = rms_db(engine_lr[channel])
        if engine_db < floor_db:
            continue
        diffs.append((channel, rms_db(ur22_lr[channel]) - (engine_db + offsets_db[channel])))
    return diffs
