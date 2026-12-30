"""Helpers for merging internal/UI runs and attaching UR22 path scores."""
from __future__ import annotations

from pathlib import Path

import numpy as np

from audio_ears.core import ur22_align

from .capture import (
    SAMPLE_RATE, WAV_DIR, calibration_offsets_db, get_ur22_alignment, load_capture, load_ur22_segment,
)
from ..analyzers.objective import audio_health_check, detect_clicks


# The loopback level is calibrated per session and per channel. Over four runs
# of the advanced-engine suite the difference after calibration stayed within
# 0.31 dB (median 0.07 dB); 1.5 dB leaves room for level-dependent converter
# behaviour without accepting a wrong signal. The value used to be 25 dB,
# which only said "some signal is there".
UR22_LEVEL_TOLERANCE_DB = 1.5
# The analog signal has to be the engine signal: normalised correlation at the
# located position. Lowest value measured for audible captures: 0.984.
UR22_MIN_CORR = 0.9
# A bright capture (a comb or a noise patch with half of its energy above
# 10 kHz) correlates with its own loopback recording at only 0.82 to 0.88:
# the converter filters turn the phase of the top octaves, which no shift in
# time undoes. Such a recording is still the capture if it is a linearly
# filtered copy of it (coherence) and the loop passed it with a flat
# response. Measured on those recordings: coherence 0.9995, response within
# 0.6 dB from 100 Hz to 16 kHz.
UR22_FLAT_RESPONSE_DB = 3.0
# Below this engine level the loopback noise floor (about -90 dBFS) dominates
# the correlation, so it is not judged.
UR22_CORR_MIN_LEVEL_DB = -60.0
UR22_SILENT_ENGINE_DB = -80.0
# A capture on which the engine itself is silent (noise-floor tests, "no model
# loaded") is verified as silence: the loopback has to stay near its own noise
# floor. More than this above the calibrated floor means the analog output
# carries something the engine did not produce.
UR22_SILENCE_MARGIN_DB = 10.0
# Fallback and upper bound for that limit; a noise-floor calibration that
# caught a note tail must not make "silence" loud.
UR22_SILENCE_FALLBACK_DB = -75.0


# The calibration's floors above 20 Hz: of the mean of both sides, and of each side. The noise of the two is not the
# same noise: each has 3 dB more than their mean (-96.4 and -96.6 against -99.4 dB).
FLOORS = {"mean": "ur22_noise_floor_db", "left": "ur22_noise_floor_l_db", "right": "ur22_noise_floor_r_db"}


def unmeasured_floors(calibration: dict) -> list[str]:
    """Which floors of the loop the calibration does not hold. One without a recorded silence writes -200 for each."""
    return [key for key in FLOORS.values() if not isinstance(calibration.get(key), (int, float)) or calibration[key] < -120.0]


def _silence_limit_db(calibration: dict, floor_of: str = "ur22_noise_floor_db") -> float:
    floor = calibration.get(floor_of)
    if not isinstance(floor, (int, float)) or floor < -120.0 or floor > -40.0:
        return UR22_SILENCE_FALLBACK_DB
    return min(float(floor) + UR22_SILENCE_MARGIN_DB, UR22_SILENCE_FALLBACK_DB)


def loop_least_db(calibration: dict) -> float:
    """What a loop at rest is never under: the other side of _silence_limit_db, as far below the calibrated floor.

    Quieter than that nothing was recorded, a gap in the capture reads -200 dBFS. Without a floor to go by,
    what no calibration takes for one.
    """
    floor = calibration.get("ur22_noise_floor_db")
    if not isinstance(floor, (int, float)) or floor < -120.0 or floor > -40.0:
        return -120.0
    return float(floor) - UR22_SILENCE_MARGIN_DB
# The UR22 stream lost at least this much while a capture ran: the analog
# copy of that capture is damaged by the rig (USB/IP stall), not by the engine.
UR22_STREAM_LOSS_MS = 2.0


# The band the loop carries: what the converters cut above 20 kHz is no
# foreign part.
UR22_RESIDUAL_BAND_HZ = (20.0, 20000.0)


def channel_residual(engine: np.ndarray, ur22: np.ndarray, sr: int) -> dict | None:
    """What of one channel's copy is not the engine's channel, and its polarity.

    `residual_db`: the power of the copy that the best linear path from the
    engine channel does not explain (one minus the coherence, weighted with
    the copy's spectrum, 20 Hz to 20 kHz), against the copy's whole. Weighted
    with the engine's spectrum instead, a hum where the engine has nothing
    counted for nothing (-31 dB for a hum 10 dB under the signal). A part 10 dB
    under the signal that the engine did not make (hum, a stuck note) is
    -10 dB here; the normalised correlation of 0.9 the comparison asked for
    let it through at 0.953 (#538, A9). `polarity`: +1 if the copy is in
    phase below 4 kHz, -1 if inverted. None for less than 0.35 s.
    """
    from scipy.signal import coherence, csd, welch

    n = min(len(engine), len(ur22))
    segment = 4096
    if n < 4 * segment:
        return None
    e = np.asarray(engine[:n], dtype=np.float64)
    u = np.asarray(ur22[:n], dtype=np.float64)
    freqs, coh = coherence(e, u, fs=sr, nperseg=segment)
    _, power = welch(e, fs=sr, nperseg=segment)
    _, copy_power = welch(u, fs=sr, nperseg=segment)
    band = (freqs >= UR22_RESIDUAL_BAND_HZ[0]) & (freqs <= UR22_RESIDUAL_BAND_HZ[1])
    total = float(copy_power[band].sum())
    if total <= 0.0 or float(power[band].sum()) <= 0.0:
        return None
    explained = float(np.sum(copy_power[band] * np.clip(coh[band], 0.0, 1.0)) / total)
    _, cross = csd(e, u, fs=sr, nperseg=segment)
    low = band & (freqs <= 4000.0) & (power > 1e-4 * power[band].max())
    if np.any(low):
        phase = np.real(cross[low]) / (np.abs(cross[low]) + 1e-30)
        polarity = 1 if float(np.sum(power[low] * phase)) >= 0.0 else -1
    else:
        polarity = 1
    return {"residual_db": float(10.0 * np.log10(max(1.0 - explained, 1e-12))), "polarity": polarity}


# What of a channel's copy may be foreign: the worst of 624 channels of the
# oscillator and filter suites on 2026-11-23 was -25.7 dB (pink noise, whose
# lowest bands the loop does not carry), the median -69 dB. A part 20 dB
# under the signal or louder (hum, a stuck note) is not the engine's.
UR22_RESIDUAL_LIMIT_DB = -20.0
# A quiet channel's own noise leaves the loop's floor against its level: this
# much above that is still the loop.
UR22_RESIDUAL_NOISE_MARGIN_DB = 6.0


def residual_limit_db(ur22_level_db: float, calibration: dict) -> float:
    """The residual a channel at this level may have."""
    floor = calibration.get("ur22_noise_floor_db")
    if isinstance(floor, (int, float)) and -140.0 < floor < -40.0:
        return max(UR22_RESIDUAL_LIMIT_DB, float(floor) - ur22_level_db + UR22_RESIDUAL_NOISE_MARGIN_DB)
    return UR22_RESIDUAL_LIMIT_DB


def channel_faults(residuals: list[dict | None] | None, calibration: dict) -> list[str]:
    """What is wrong with each channel's copy: a foreign part, an inverted channel."""
    faults: list[str] = []
    expected = -1 if calibration.get("ur22_polarity", 1) < 0 else 1
    for channel, found in zip("LR", residuals or []):
        if found is None:
            continue
        limit = residual_limit_db(found["ur22_level_db"], calibration)
        if found["residual_db"] > limit:
            faults.append(f"{channel} {found['residual_db']:.1f}dB not the engine's (limit {limit:.1f}dB)")
        if found["polarity"] != expected:
            faults.append(f"{channel} inverted")
    return faults


def channel_residuals(name: str, ur22_left, ur22_right, sr: int) -> list[dict | None] | None:
    """`channel_residual` for L and R of a recording, both skipping 0.3 s
    like the other comparisons; None for a channel the engine leaves silent."""
    path = WAV_DIR / f"{name}.f32raw"
    if not path.exists():
        return None
    engine_left, engine_right, _ = load_capture(path, sr)
    skip = int(sr * 0.3)
    out: list[dict | None] = []
    for engine_ch, ur22_ch in ((engine_left, ur22_left), (engine_right, ur22_right)):
        n = min(len(engine_ch), len(ur22_ch))
        if n <= skip or _rms_db(np.asarray(engine_ch[skip:n], dtype=np.float64)) <= UR22_CORR_MIN_LEVEL_DB:
            out.append(None)
            continue
        found = channel_residual(engine_ch[skip:n], ur22_ch[skip:n], sr)
        if found is not None:
            found["ur22_level_db"] = _rms_db(np.asarray(ur22_ch[skip:n], dtype=np.float64))
        out.append(found)
    return out


def _channel_level_check(name: str, ur22_left, ur22_right, calibration: dict, sr: int):
    """Largest per-channel level difference to the engine capture, or None.

    Both signals skip their first 0.3 s, like the mono comparison.
    """
    offsets = calibration_offsets_db(calibration)
    path = WAV_DIR / f"{name}.f32raw"
    if offsets is None or not path.exists():
        return None
    engine_left, engine_right, _ = load_capture(path, sr)
    skip = int(sr * 0.3)
    n = min(len(engine_left), len(ur22_left))
    if n <= skip:
        skip = 0
    if n < 1:
        return None
    diffs = ur22_align.channel_level_diffs(
        (engine_left[skip:n], engine_right[skip:n]),
        (ur22_left[skip:n], ur22_right[skip:n]),
        offsets,
    )
    if not diffs:
        return None
    return max(diffs, key=lambda item: abs(item[1]))


from audio_ears.analyzers.objective.spectrum import audible_rms_db  # noqa: E402


def _rms_db(signal: np.ndarray) -> float:
    return float(20 * np.log10(np.sqrt(np.mean(signal ** 2)) + 1e-30))


def _steady_sides_from_capture(name: str, sr: int = SAMPLE_RATE) -> tuple[np.ndarray, np.ndarray] | None:
    path = WAV_DIR / f"{name}.f32raw"
    if not path.exists() or path.stat().st_size == 0:
        return None
    left, right, capture_sr = load_capture(path, sr)
    skip = int(capture_sr * 0.3)
    if skip < len(left):
        left, right = left[skip:], right[skip:]
    return (left, right) if len(left) > 0 else None


def _steady_mono_from_capture(name: str, sr: int = SAMPLE_RATE) -> np.ndarray | None:
    sides = _steady_sides_from_capture(name, sr)
    return None if sides is None else ((sides[0] + sides[1]) * 0.5).astype(np.float32)


def engine_is_silent(sides: tuple[np.ndarray, np.ndarray]) -> bool:
    """Both sides: what sounds on one leaks into the other on the way, and one against the other is no silence."""
    return max(_rms_db(side) for side in sides) <= UR22_SILENT_ENGINE_DB


def heard_in_silence(engine: tuple[np.ndarray, np.ndarray], copy: tuple[np.ndarray, np.ndarray], sr: int, calibration: dict) -> str:
    """What the loop plays that a silent engine did not send, in words; "" if it is its own noise.

    `engine`, `copy`: the same stretch of both, left and right. Each side is
    asked, and the mean: a tone on one side is 6 dB lower in the mean and one
    against the other is none there, while one on both is 3 dB further above
    the noise there. What the engine does send may arrive beside the noise: a
    tone at -81 dB comes back over the limit, and is right. From about -79 dB
    on it covers the noise: its level counts, with the tolerance it has
    everywhere over the loop. A foreign part 4 dB under it or less is not seen.
    """
    from .capture import calibration_offsets_db
    if missing := unmeasured_floors(calibration):
        return f"the calibration holds no {', '.join(missing)}: silence over the loop cannot be judged, calibrate again"
    mean_offset = calibration.get("ur22_level_offset", calibration.get("gain_offset_db", -5.0))
    offsets = calibration_offsets_db(calibration) or (mean_offset, mean_offset)
    asked = {"mean": ((engine[0] + engine[1]) * 0.5, (copy[0] + copy[1]) * 0.5, mean_offset),
             "left": (engine[0], copy[0], offsets[0]), "right": (engine[1], copy[1], offsets[1])}
    over = []
    for where, (sent, came, offset) in asked.items():
        # What can be heard, as the floors are measured: the loop wanders below 20 Hz, the engine does not.
        heard, limit = audible_rms_db(came, sr), _silence_limit_db(calibration, FLOORS[where])
        level = _rms_db(sent)
        may = max(10.0 * float(np.log10(10.0 ** (limit / 10.0) + 10.0 ** ((level + offset) / 10.0))), level + offset + UR22_LEVEL_TOLERANCE_DB)
        if not heard <= may:
            engine_is = "silent" if engine_is_silent(engine) else f"at {level:.1f}dB"
            over.append((heard - may, f"{heard:.1f}dB above 20 Hz on the loopback while the engine is {engine_is} "
                                      f"({'mean of both sides' if where == 'mean' else where}, limit {may:.1f}dB)"))
    return max(over)[1] if over else ""


def fail_silent_copies(results: list[dict], result_recording_map: dict[str, list[str]], calibration: dict, sr: int = SAMPLE_RATE) -> int:
    """Score 0 over the loop for each result whose copy is silent on a side where the capture sounds, or sounds where the engine is silent.

    For the suites that judge their copies by their own analysis alone. One
    that looks for a fault (a click, a partial too many) finds none in
    silence. And one that expects silence has the engine's limits: a tone at
    -71 dB on the loop, with the engine silent, passed all of them. Returns
    how many results it changed.
    """
    limit_db, failed = _silence_limit_db(calibration), 0
    for result in results:
        if result.get("ur22_score") is None:
            continue
        silent, loud = [], []
        for name in result_recording_map.get(result.get("name", ""), [result.get("name", "")]):
            engine = _steady_sides_from_capture(name, sr)
            # Under this level a side of the copy is near the loop's own floor anyway. (A sound on one side is one.)
            sounds = [] if engine is None else [k for k in (0, 1) if _rms_db(engine[k]) > UR22_CORR_MIN_LEVEL_DB]
            still = engine is not None and not sounds
            copy = load_ur22_segment(name, sr, calibration) if sounds or still else None
            if copy is None:
                continue
            gone = [k for k in sounds if audible_rms_db(copy[k], copy[2]) <= limit_db]  # an empty copy wanders below 20 Hz too
            if gone:
                silent.append(name if len(gone) == 2 else f"{name} ({('left', 'right')[gone[0]]} side)")
            if still:
                # From where the capture is read: before it, the note of the take before may still ring.
                skip = int(copy[2] * 0.3)
                heard = heard_in_silence(engine, tuple(side[skip:] if skip < len(side) else side for side in copy[:2]), copy[2], calibration)
                if heard:
                    loud.append(f"{name}: {heard}")
        said = [f"loopback recording silent: {', '.join(silent)}"] if silent else []
        if said or loud:
            result["ur22_score"] = 0.0
            result["ur22_detail"] = "; ".join(said + loud)
            failed += 1
    return failed


def linear_copy(engine: np.ndarray, ur22: np.ndarray, sr: int) -> tuple[float, float]:
    """Whether `ur22` is `engine` passed through a linear path.

    Returns (similarity, response spread in dB). The similarity is the root
    of the coherence weighted with the spectrum of the capture: 1 for a
    filtered copy whatever the phase of the filter, about 0.1 for unrelated
    signals of this length. The spread is how far the response of the path
    departs from its own level between 50 Hz and 16 kHz, where the capture
    carries energy; a path that loses its highs is not a faithful copy even
    though it is a coherent one.
    """
    from scipy.signal import coherence, csd, welch

    n = min(len(engine), len(ur22))
    if n < 16384:
        return 0.0, 0.0
    e = np.asarray(engine[:n], dtype=np.float64)
    u = np.asarray(ur22[:n], dtype=np.float64)
    segment = 2048
    freqs, coh = coherence(e, u, fs=sr, nperseg=segment)
    _, power = welch(e, fs=sr, nperseg=segment)
    total = float(power.sum())
    if total <= 0.0:
        return 0.0, 0.0
    similarity = float(np.sqrt(np.sum(power / total * coh)))
    _, cross = csd(e, u, fs=sr, nperseg=segment)
    carrying = (freqs >= 50.0) & (freqs <= 16000.0) & (power > 1e-4 * power.max())
    if not np.any(carrying):
        return similarity, 0.0
    response_db = 20.0 * np.log10(np.abs(cross[carrying]) / power[carrying] + 1e-30)
    weights = power[carrying] / power[carrying].sum()
    level = float(np.sum(weights * response_db))
    return similarity, float(np.max(np.abs(response_db - level)))


# The path from the engine to its copy, as a filter: this many samples before and after the sample itself. The converters
# ring for about 40, their high pass turns the lowest octaves over a few milliseconds.
UR22_PATH_REACH = 256
# With fewer samples than this the 513 unknowns of the path begin to take a click in as a part of it.
UR22_CLICK_MIN_SAMPLES = 10000
# As much is added to the power of the engine's recording before the filter is solved for: a pure tone leaves the filter
# open everywhere but at its own frequency. 90 dB under the sound: at 70 dB the beginnings and ends of short notes, whose
# energy beside the tone is as little as that, were left over as clicks (6 in twelve notes).
UR22_PATH_LOADING = 1e-9
# The high pass of the interface is not one capacitor of exactly 12.3 Hz. What it does otherwise goes on for longer than
# the filter reaches: cut off there, the end of a loud note left a step 256 samples before and after it (3 "clicks" at
# -63 dBFS in a take of nine notes). So the lows of the engine's recording are unknowns of their own, below these corners.
UR22_LOWS_HZ = (30.0, 12.3, 3.0)
# What is left at a place that fits as well as the best one: up to 3 dB more.
UR22_FITS = 2.0
# So many places on either side of it, half a reach apart, are asked whether a click is there as well, and how much of its
# height has to be.
UR22_NEIGHBOURS = 4
UR22_STAYS = 0.5
# A click of this height (dBFS) has to be one that would be counted, or the copy was not looked at for clicks: what the
# loop left is too loud then. In three of 880 takes it was, and ten of -50 dBFS put into them were found 0, 0
# and 1 time. In all the others one counts from -51 dBFS on, in half of them from -63.
UR22_CLICK_DB = -50.0
# Such a copy is looked at a second time, with what was too loud taken out as well. In two of the three it was the
# harmonics the interface itself makes of a tone at full scale (-76 dB, the third), in one what it does with a filter
# that whistles at 20 kHz, where its own response rings on for longer than the +-5 ms of the first look.
UR22_LONG_REACH = 2048
UR22_HARMONICS = (2, 3, 4, 5)
# The interface's own high pass, first order: 12.3 Hz by the phase between 25 and 100 Hz in twelve recordings of nine
# suites. It rings on for more than 600 samples, longer than the filter below reaches.
UR22_HIGH_PASS_HZ = 12.3


# How long the two ends are that are laid over the copy, and how far their place is looked for.
UR22_END_S = 0.25
UR22_JUMP_REACH = 4096


def _through_the_high_pass(engine: np.ndarray, sr: int) -> np.ndarray:
    from scipy.signal import butter, sosfilt
    return sosfilt(butter(1, UR22_HIGH_PASS_HZ, "highpass", fs=sr, output="sos"), np.asarray(engine, dtype=np.float64))


def _products_with_itself(e: np.ndarray, first: int, last: int, reach: int) -> np.ndarray:
    """The recording times itself, moved by -reach to reach samples each, summed over the samples first to last.

    The first row, and each further one from the one before: a sample enters
    and one leaves. Only samples that are there: over the cut ends as well
    (the quick way, by the autocorrelation) what is missing weighs more than
    a click of the engine, and 6 % of such a click was left over.
    """
    taps = 2 * reach + 1
    own = np.empty((taps, taps))
    newest = e[first + reach: last + reach]
    own[0] = [np.dot(newest, e[first + reach - j: last + reach - j]) for j in range(taps)]
    own[:, 0] = own[0]
    enters, leaves = e[first - reach: first + reach][::-1], e[last - reach: last + reach][::-1]
    for i in range(1, taps):
        own[i, 1:] = own[i - 1, :-1] + e[first + reach - i] * enters - e[last + reach - i] * leaves
    own[np.diag_indices(taps)] += UR22_PATH_LOADING * own[0, 0]
    return own


def _products_with_the_copy(e: np.ndarray, u: np.ndarray, first: int, last: int, reach: int) -> np.ndarray:
    part = u[first:last]
    return np.array([np.dot(part, e[first + reach - i: last + reach - i]) for i in range(2 * reach + 1)])


def moved_against(engine: np.ndarray, copy: np.ndarray, sr: int, reach: int = UR22_PATH_REACH) -> int:
    """How much later the copy has to be cut, in samples, so that the least is left of it without the engine's recording.

    A steady note looks the same one period on: the place found by its content
    was off by whole periods, which changes nothing in the note and which left
    everything that changes in it (-67 dB at each step of a wavetable, -96 dB
    between them). Asked every `reach` / 2 samples, the filter covers what lies
    between. One move for the whole recording: a click, a step or a lost block
    stays what it is, wherever the two are laid.

    All moves are compared over the middle, which each of them leaves in both
    recordings. A chord that stands still there fits as well 4096 samples on,
    and only its beginning, 70 ms of notes that give way, tells the places
    apart (13 "clicks"). So of those that fit there the nearest is taken that
    fits the whole recording as well, or else the one that fits it best.
    """
    from scipy.linalg import cho_factor, cho_solve
    from scipy.signal import correlate

    n = min(len(engine), len(copy))
    e, u = np.asarray(engine[:n], dtype=np.float64), np.asarray(copy[:n], dtype=np.float64)
    step = reach // 2
    far = min(UR22_JUMP_REACH, n // 8) // step * step
    if far < step or not np.any(e):
        return 0
    x = _through_the_high_pass(e, sr)
    first, last = far + 2 * reach, n - far - 2 * reach
    known = cho_factor(_products_with_itself(x, first, last, reach))
    # The products with the copy at every move by one correlation, the sums over x from first to last; those the filter
    # needs run from first + d to last + d (d from reach to -reach). What enters and leaves at both ends is put right.
    every = correlate(u[first - far - reach: last + far + reach], x[first:last], mode="valid", method="fft")
    d = reach - np.arange(2 * reach + 1)[:, None]
    near = np.arange(-reach, reach)
    moves = np.where((near < 0) & (near >= d), 1.0, 0.0) - np.where((near >= 0) & (near < d), 1.0, 0.0)
    at_first, at_last = moves * x[first + near], -moves * x[last + near]

    def left(moved: int) -> float:
        lag = moved - d
        with_copy = every[(lag + far + reach)[:, 0]] + np.sum(at_first * u[first + near + lag] + at_last * u[last + near + lag], axis=1)
        return float(np.sum(u[first + moved: last + moved] ** 2) - np.dot(cho_solve(known, with_copy), with_copy))

    in_the_middle = {moved: left(moved) / (last - first) for moved in sorted(range(-far, far + 1, step), key=abs)}
    fits = UR22_FITS * min(in_the_middle.values())
    whole = {}
    for moved in (moved for moved, power in in_the_middle.items() if power <= fits):
        rest = what_the_loop_adds(*_moved_by(e, u, moved), sr)[reach:-reach]
        whole[moved] = float(np.mean(rest ** 2))
        if whole[moved] <= fits:
            return moved
    return min(whole, key=whole.get)


def _moved_by(engine: np.ndarray, copy: np.ndarray, moved: int) -> tuple[np.ndarray, np.ndarray]:
    n = engine.shape[-1]
    return (engine[..., : n - moved], copy[..., moved:]) if moved >= 0 else (engine[..., -moved:], copy[..., : n + moved])


def laid_over(engine: np.ndarray, copy: np.ndarray, sr: int) -> tuple[np.ndarray, np.ndarray]:
    """Both recordings, one side or left and right, cut so that they lie over each other: see `moved_against`."""
    n = min(np.shape(engine)[-1], np.shape(copy)[-1])
    e, u = np.asarray(engine, dtype=np.float64)[..., :n], np.asarray(copy, dtype=np.float64)[..., :n]
    louder = int(np.argmax(np.sum(np.atleast_2d(e) ** 2, axis=1)))  # not the mean: a wide sound can cancel itself there
    return _moved_by(e, u, moved_against(np.atleast_2d(e)[louder], np.atleast_2d(u)[louder], sr))


def _low(signal: np.ndarray, hz: float, sr: int) -> np.ndarray:
    from scipy.signal import lfilter

    keeps = np.exp(-2.0 * np.pi * hz / sr)
    return lfilter([1.0 - keeps], [1.0, -keeps], signal)


def what_the_loop_adds(engine: np.ndarray, copy: np.ndarray, sr: int, reach: int = UR22_PATH_REACH) -> np.ndarray:
    """The copy without the engine's recording: the noise of the loop, and whatever else came in on the way.

    The path is fitted as one linear filter to the whole recording (least
    squares), so a click does not become a part of it: the filter is the same
    at every sample. Both have to lie over each other to `reach` samples, see
    `laid_over`. The high pass of the interface is put on the engine's
    recording first: fitted without it, the end of a loud note left a step of
    the lows that was taken for a click. Without a sound of the engine the
    copy comes back as it is.

    The first and the last `reach` samples of what comes back say nothing.
    """
    from scipy.linalg import solve
    from scipy.signal import fftconvolve

    n = min(len(engine), len(copy))
    u = np.asarray(copy[:n], dtype=np.float64)
    if n <= 6 * reach or not np.any(engine[:n]):
        return u
    e = _through_the_high_pass(engine[:n], sr)
    # The interface was in the middle of the sound when the recording began, our high pass starts from nothing: what it
    # would still have held dies away, and is one unknown more. Left out, it bent the whole filter.
    held = np.exp(-2.0 * np.pi * UR22_HIGH_PASS_HZ / sr * np.arange(n))
    more = np.stack([held, *(_low(e, hz, sr) for hz in UR22_LOWS_HZ)])
    first, last, taps = reach, n - reach, 2 * reach + 1
    count = taps + len(more)
    own, with_copy = np.empty((count, count)), np.empty(count)
    own[:taps, :taps] = _products_with_itself(e, first, last, reach)
    own[taps:, :taps] = [_products_with_the_copy(e, one, first, last, reach) for one in more]
    own[:taps, taps:] = own[taps:, :taps].T
    own[taps:, taps:] = more[:, first:last] @ more[:, first:last].T
    with_copy[:taps] = _products_with_the_copy(e, u, first, last, reach)
    with_copy[taps:] = more[:, first:last] @ u[first:last]
    own[np.diag_indices(count)] *= 1.0 + 1e-12  # the lows are nearly a sum of each other
    size = np.sqrt(np.diag(own))  # both kinds of unknowns brought to one measure
    found = solve(own / np.outer(size, size), with_copy / size, assume_a="sym") / size
    return u - fftconvolve(e, found[:taps])[reach: reach + n] - found[taps:] @ more


def _without_harmonics(left: np.ndarray, copy: np.ndarray, taps: int = 8) -> np.ndarray:
    """What is left of the copy, without the harmonics the interface makes of what it plays.

    The powers of the copy as the path was fitted to it (the copy less what is
    left), made at four times the rate so that nothing folds back, each with a
    short filter fitted to the whole recording: a click has no part in it.
    """
    from scipy.linalg import cho_factor, cho_solve
    from scipy.signal import resample_poly

    played = resample_poly(copy - left, 4, 1)
    made = []
    for power in UR22_HARMONICS:
        one = resample_poly(played ** power, 1, 4)[:len(left)]
        size = float(np.sqrt(np.mean(one ** 2)))
        if size > 0.0:
            one = np.pad(one / size, taps)
            made += [one[taps + lag: taps + lag + len(left)] for lag in range(-taps, taps + 1)]
    if not made:
        return left
    made = np.stack(made)
    own = made @ made.T
    own[np.diag_indices(len(made))] += 1e-9 * len(left)
    return left - cho_solve(cho_factor(own), made @ left) @ made


def clicks_of_the_loop(engine: np.ndarray, copy: np.ndarray, sr: int) -> int:
    """How many clicks came in on the way: looked for in what is left of the copy without the engine's recording.

    One side, or left and right one above the other.

    The detector used to run on both recordings, and the numbers were
    subtracted. It takes the steep edges of a wave for clicks, by the
    hundred, and how many depends on the median of the whole recording: a
    copy that held its engine to -64 dB had "69 clicks more" (586 against
    518), and one sample 40 dB under full scale put into it changed
    neither number. In the difference no edge is left.

    Left and right each by itself, and the larger number counts. In their
    mean a click on one side was half as high, and one that is upside down on
    the other side was gone: 0 of 30 at -60 dBFS, 30 of 30 on the side. The
    two sides of the interface are 0.2 dB apart as well, and of a wide sound
    that much of the mean was left over (-46 dB under a detuned saw).

    Without the search for the beginnings of notes: it measures against the
    loudest place of what it is given. In a recording that is a note, in what
    is left it is noise, and every noise has a loudest place: 6 "clicks" at
    -95 dBFS, and 20 where 12 had been put in.

    Where the engine sounds, as before: against the noise of a rest what the
    converters add to a loud note would be a click. Without the first and the
    last 256 samples: what the engine played before and after the recording
    is not known, and rings into them.
    """
    return max(clicks_by_side(engine, copy, sr))


def clicks_by_side(engine: np.ndarray, copy: np.ndarray, sr: int) -> list[int]:
    """`clicks_of_the_loop` for each side of the copy."""
    return look_for_clicks_of_the_loop(engine, copy, sr)[0]


def look_for_clicks_of_the_loop(engine: np.ndarray, copy: np.ndarray, sr: int) -> tuple[list[int], float]:
    """`clicks_of_the_loop` for each side of the copy, and from which height (dBFS) on one would be counted on both.

    The height is that of the first part of `detect_clicks`: 50 times the
    median step of what is left, on the side with more of it.

    What came in on the way lies at its sample of the copy, as high as it is,
    wherever the two are laid over each other. What the filter could not take
    along does not: in 3 of 880 takes something was counted at the place that
    was taken (once 45 times, with the main tap of the path at the edge of the
    filter, once at the first sample looked at). At the places beside, no more
    than 11 % of its height was left, and 95 % or more of clicks put in. So of
    what is found, half has to be there at every place beside it that fits as
    well and looks at that sample, and at one of them at least. Where none
    beside fits there is nobody to ask, and what is found counts.

    Where a click of UR22_CLICK_DB would not be counted, a second look goes
    further: a filter of UR22_LONG_REACH, and without the harmonics the
    interface makes. The first look stays what it is for all the others, and
    ten times as fast. It counts from half the height of such a click on
    (UR22_STAYS): a filter this long is known only where the sound has
    something, and where a tone changes for 2 ms (the output stage of the
    engine comes in or goes out) it left steps of -62 dBFS that were no click.
    """
    engine, copy = (np.atleast_2d(np.asarray(both, dtype=np.float64)) for both in (engine, copy))
    n = min(engine.shape[-1], copy.shape[-1])
    engine, copy = engine[:, :n], copy[:, :n]
    place = moved_against(*(both[int(np.argmax(np.sum(engine ** 2, axis=1)))] for both in (engine, copy)), sr)
    if n - abs(place) < UR22_CLICK_MIN_SAMPLES:
        raise ValueError(f"the {n - abs(place)} samples laid over each other are too few to look for clicks in: the path would be fitted to them")
    first = _looked_at(engine, copy, place, sr, UR22_PATH_REACH)
    if first[1] <= UR22_CLICK_DB or n - abs(place) < 8 * UR22_LONG_REACH:
        return first
    return min(first, _looked_at(engine, copy, place, sr, UR22_LONG_REACH), key=lambda look: look[1])


def _looked_at(engine: np.ndarray, copy: np.ndarray, place: int, sr: int, reach: int) -> tuple[list[int], float]:
    """`look_for_clicks_of_the_loop` with the two laid over each other at `place`, by a filter of `reach`."""
    n = engine.shape[-1]
    inside = slice(max(0, place) + reach, n + min(0, place) - reach)
    louder = int(np.argmax(np.sum(copy ** 2, axis=1)))  # not the mean: a sound against itself has no rests there
    sounding = sounding_frames(copy[louder][inside], sr)
    # The rests are cut out before the detector: which sample of the copy each of those is that it gets.
    of_the_copy = only_sounding(np.arange(inside.start, inside.stop), sounding, sr)
    counts, seen_from = [], -300.0
    for sent, came in zip(engine, copy):
        left = _left_of_the_copy(sent, came, place, sr, reach)
        looked_at = only_sounding(left[inside], sounding, sr)
        seen_from = max(seen_from, 20.0 * float(np.log10(50.0 * np.median(np.abs(np.diff(looked_at))) + 1e-15)))
        found = detect_clicks(looked_at, sr, notes=False)
        clicks = [int(of_the_copy[click["sample"]]) for click in found.get("clicks", [])]
        # More than the detector lists cannot be asked for one by one.
        whole = len(clicks) == found.get("click_count", 0)
        if reach > UR22_PATH_REACH:
            least = UR22_STAYS * 10.0 ** (UR22_CLICK_DB / 20.0)
            seen_from = max(seen_from, 20.0 * float(np.log10(least)))
            clicks = [at for at in clicks if np.nanmax(np.abs(np.diff(left[_around(at, sr)]))) >= least]
        counts.append(len(_there_beside_as_well(clicks, left, sent, came, place, sr, reach)) if whole else int(found["click_count"]))
    return counts, seen_from


def _left_of_the_copy(sent: np.ndarray, came: np.ndarray, moved: int, sr: int, reach: int = UR22_PATH_REACH) -> np.ndarray:
    """What the loop adds, sample for sample of the copy, laid over the engine's recording like this. NaN where it says nothing."""
    left = np.full(len(came), np.nan)
    over, under = _moved_by(sent, came, moved)
    rest = what_the_loop_adds(over, under, sr, reach)[reach:-reach]
    if reach > UR22_PATH_REACH:
        rest = _without_harmonics(rest, np.asarray(under, dtype=np.float64)[reach: reach + len(rest)])
    start = max(0, moved) + reach
    left[start: start + len(rest)] = rest
    return left


def _around(at: int, sr: int) -> slice:
    """Where a click is that the detector names at `at`: it tells of the first of what lies within 5 ms."""
    return slice(max(0, at - 4), at + int(0.005 * sr) + 4)


def _there_beside_as_well(clicks: list[int], left: np.ndarray, sent: np.ndarray, came: np.ndarray, place: int, sr: int, reach: int = UR22_PATH_REACH) -> list[int]:
    """Those of `clicks` that are there at the places beside `place` as well: see `look_for_clicks_of_the_loop`."""
    asked, sure = False, set()
    for beside in (place + sign * i * UR22_PATH_REACH // 2 for i in range(1, UR22_NEIGHBOURS + 1) for sign in (-1, 1)):
        if not clicks:
            break
        if abs(beside) > len(came) // 8:
            continue
        there = _left_of_the_copy(sent, came, beside, sr, reach)
        if np.nanmean(there ** 2) > UR22_FITS * np.nanmean(left ** 2):
            continue
        asked = True
        stays = []
        for at in clicks:
            around = _around(at, sr)
            here, other = np.abs(np.diff(left[around])), np.abs(np.diff(there[around]))
            both = ~np.isnan(here) & ~np.isnan(other)
            if not np.any(both):
                stays.append(at)
            elif np.max(other[both]) >= UR22_STAYS * np.max(here[both]):
                stays.append(at)
                sure.add(at)
        clicks = stays
    return [at for at in clicks if at in sure or not asked]


def _place_in_the_copy(piece: np.ndarray, copy: np.ndarray, at: int, reach: int = UR22_JUMP_REACH) -> tuple[int, float, bool]:
    """How many samples from `at` the piece lies in the copy, how alike they are there (1: the same but for the level),
    and whether it fits there only."""
    lo, hi = max(0, at - reach), min(len(copy), at + len(piece) + reach)
    around = np.asarray(copy[lo:hi], dtype=np.float64)
    if len(around) < len(piece):
        return 0, 0.0, False
    size = 1 << int(np.ceil(np.log2(len(around) + len(piece))))
    dots = np.fft.irfft(np.fft.rfft(around, size) * np.conj(np.fft.rfft(piece, size)), size)[: len(around) - len(piece) + 1]
    power = np.concatenate([[0.0], np.cumsum(around ** 2)])
    # Silence is like nothing: what the rounding of the sums leaves there would be a peak.
    heard = np.maximum(power[len(piece):] - power[: -len(piece)], 1e-9 * power[-1] + 1e-30)
    alike = dots / np.sqrt(heard * max(float(np.sum(piece ** 2)), 1e-30))
    # A wave that repeats fits at every turn of it, and which turn fits best by a hair is chance (its length is no whole
    # number of samples): of the peaks about as good as the best, the one nearest to `at`.
    padded = np.concatenate([[-np.inf], alike, [-np.inf]])
    peak = (alike >= padded[:-2]) & (alike >= padded[2:])
    good = np.flatnonzero(peak & (alike >= float(alike.max()) - 0.05))
    place = int(good[np.argmin(np.abs(good + lo - at))])
    return place + lo - at, float(alike[place]), len(good) == 1


def samples_lost_between(engine: np.ndarray, copy: np.ndarray, sr: int) -> tuple[int, bool]:
    """By how much the end of the copy lies elsewhere than its beginning, against the engine's recording, and whether
    that number is sure: a wave that repeats fits at every turn of it, and 128 samples lost of one with a period of 218
    look like 90 too many.

    A block that one of the two lost (a dropout) moves everything after it.
    Neither correlation nor the residual says so: both only say that the copy
    is not the engine's. 0 if both ends lie alike, or if one of them is not
    in the copy at all: then it is another sound.
    """
    n = min(len(engine), len(copy))
    length = int(UR22_END_S * sr)
    e = np.asarray(engine[:n], dtype=np.float64)
    keep = sounding_frames(e, sr)
    frame = max(1, int(SOUNDING_FRAME_S * sr))
    first, last = (0, n) if keep is None else (int(np.flatnonzero(keep)[0]) * frame, (int(np.flatnonzero(keep)[-1]) + 1) * frame)
    # Room to look for them to both sides.
    first, last = max(first, UR22_JUMP_REACH), min(last, n - UR22_JUMP_REACH)
    if last - first < 3 * length:
        return 0, True
    places = [_place_in_the_copy(e[at: at + length], copy[:n], at) for at in (first, last - length)]
    if min(alike for _, alike, _ in places) < UR22_MIN_CORR:
        return 0, True
    moved = places[1][0] - places[0][0]
    return moved if abs(moved) > 2 else 0, places[0][2] and places[1][2]


SOUNDING_FRAME_S = 0.010


def sounding_frames(signal: np.ndarray, sr: int, below_db: float = -40.0) -> np.ndarray | None:
    """Which frames of 10 ms are within 40 dB of the loudest one; None for a sound without rests."""
    signal = np.asarray(signal)
    frame = max(1, int(SOUNDING_FRAME_S * sr))
    count = len(signal) // frame
    if count < 2:
        return None
    levels = np.sqrt(np.mean(signal[: count * frame].reshape(count, frame).astype(np.float64) ** 2, axis=1))
    top = float(levels.max())
    if top <= 0.0:
        return None
    keep = levels >= top * 10.0 ** (below_db / 20.0)
    return None if keep.all() else keep


def only_sounding(signal: np.ndarray, keep: np.ndarray | None, sr: int) -> np.ndarray:
    """The frames of `sounding_frames`, one after the other; without rests the signal as it is."""
    if keep is None:
        return signal
    frame = max(1, int(SOUNDING_FRAME_S * sr))
    return signal[: len(keep) * frame].reshape(len(keep), frame)[keep].reshape(-1)


def dropouts_the_loopback_adds(engine: np.ndarray, ur22: np.ndarray, sr: int, loop_offset_db: float = 0.0) -> int:
    """Windows of silence in the loopback recording beyond those of the engine capture.

    A sound with rests in it has them in both recordings. The two are not cut
    at the same sample, so a few windows more or less are the same rests.

    `loop_offset_db`: the level of the loop against the capture (the session
    calibration, about -6 dB). The two are compared at the level of the
    capture: the check for silence has a fixed threshold, and a note that
    rings out crosses it that much earlier in the quieter loop. Without it,
    a layer switched off under a held note (suite layers, Off-Rings) had 11
    windows "added by the loop" with nothing of the stream lost.
    """
    from ..analyzers.objective.health import check_dropout
    at_capture_level = np.asarray(ur22, dtype=np.float64) * 10.0 ** (-loop_offset_db / 20.0)
    in_loop = check_dropout(at_capture_level, sr)["dropout_count"]
    in_engine = check_dropout(np.asarray(engine, dtype=np.float64), sr)["dropout_count"]
    added = in_loop - in_engine
    return int(added) if added > max(3, 0.15 * in_engine) else 0


def _source_floor_score(result: dict) -> float | None:
    """Return the strongest cap UR22 is allowed to claim against source paths."""
    candidates: list[float] = []
    internal_score = result.get("internal_score", result.get("objective_score"))
    if internal_score is not None:
        candidates.append(float(internal_score))
    ui_score = result.get("ui_score")
    if ui_score is not None:
        candidates.append(float(ui_score))
    if not candidates:
        return None
    return min(candidates)


def merge_path_results(base_results: list[dict], ui_results: list[dict]) -> list[dict]:
    """Merge UI rerun scores into the canonical internal result set."""
    ui_by_name = {result.get("name"): result for result in ui_results}
    for result in base_results:
        result.setdefault("internal_score", result.get("objective_score"))
        ui_result = ui_by_name.get(result.get("name"))
        if not ui_result:
            result.setdefault("ui_score", None)
            continue
        if why := ui_result.get("not_checked"):
            # Open there: no score to count. What failed inside stays a fail.
            result["ui_score"] = None
            result["ui_detail"] = ui_result.get("detail", "")
            if result.get("passed"):
                result["not_checked"] = f"through the window: {why}"
            continue
        # A suite that plays all its paths in one call (filters,
        # oscillators) says what the UI scored in `ui_score`; its
        # `objective_score` is the internal path once more, and was taken
        # for the UI's (audit 2026-11-25, K2). A suite that plays one path
        # a call has only `objective_score`, and that is the UI's then.
        if "ui_score" in ui_result:
            result["ui_score"] = ui_result.get("ui_score")
            ui_score = ui_result.get("ui_score")
            result["ui_passed"] = ui_result.get("ui_passed", ui_score is not None and float(ui_score) >= UI_PASS_SCORE)
            result["ui_detail"] = ui_result.get("ui_detail", "")
        else:
            result["ui_score"] = ui_result.get("objective_score")
            result["ui_passed"] = ui_result.get("passed")
            result["ui_detail"] = ui_result.get("detail", "")
    return base_results


# The target of every test, on this path too (it was 8, the functional pass).
UI_PASS_SCORE = 9.0


def ui_path_summary(results: list[dict], why_unmeasured=lambda result: None) -> dict | None:
    """What the pass through the UI found, for the closing lines of a run.

    A run with the UI plays every suite twice, on the engine alone and
    through the UI, and the closing line counted the first pass only: a test
    that failed through the UI left the run green (`1-ADSR` of `lfo_env`
    did, for as long as the run was read by that line). None when no test
    went through the UI.

    `why_unmeasured`: says of a result why it is none (UiLedger), because it
    had no good recording. It has a score all the same, of the spoilt
    recording: it counts neither as passed nor as failed. A test that had no
    baseline to be compared with is none either (gate E holds on it), nor one
    that was not checked there (`merge_path_results`). One that was not
    checked inside and has a verdict from here keeps it.

    A test the pass was asked for and gave no score (`ui_passed` False, its
    recording is missing) is among the failed ones: left out, as it was, a
    run ended green on the rest.
    """
    through = [r for r in results if isinstance(r, dict) and not r.get("informational")
               and (r.get("ui_passed") is not None or (r.get("ui_score") is not None and not r.get("not_checked")))]
    if not through:
        return None
    void = [str(r.get("name")) for r in through if why_unmeasured(r) is not None]
    through = [r for r in through if why_unmeasured(r) is None]

    def passed(result: dict) -> bool:
        # The suites that score the UI themselves (filters, oscillators) give a score and no verdict.
        if result.get("ui_passed") is not None:
            return bool(result["ui_passed"])
        return float(result["ui_score"]) >= UI_PASS_SCORE

    def score(result: dict) -> float:
        return float(result["ui_score"] or 0.0)

    failed = [r for r in through if not passed(r)]
    return {
        "count": len(through),
        "passed": len(through) - len(failed),
        "points": float(sum(score(r) for r in through)),
        "max": 10 * len(through),
        "judged": [(str(r.get("name")), score(r), passed(r)) for r in through],
        "failed": [{"name": r.get("name"), "score": r.get("ui_score"), "detail": r.get("ui_detail", "")} for r in failed],
        "unmeasured": void,
    }


def ui_path_line(summary: dict) -> str:
    """The summary in a line, with the names of what failed."""
    line = f"{summary['passed']}/{summary['count']} passed through the UI"
    if summary["failed"]:
        names = ", ".join(f"{f['name']} ({'no verdict' if f['score'] is None else f['score']})" for f in summary["failed"][:8])
        more = len(summary["failed"]) - 8
        line += f"; failed: {names}" + (f" and {more} more" if more > 0 else "")
    if summary.get("unmeasured"):
        line += f"; not measured: {len(summary['unmeasured'])}"
    return line


def score_ur22_recording(name: str, calibration: dict, sr: int = SAMPLE_RATE) -> dict | None:
    """Score a single UR22 recording — full analysis, not just level check.

    Runs the SAME quality checks on the UR22 signal as on the engine capture:
    - RMS level plausibility
    - Clipping / limiter engagement (peak >= 0.95)
    - Click / transient detection
    - Dropout detection
    - NaN/Inf check
    """
    engine_signal = _steady_mono_from_capture(name, sr)
    ur22_segment = load_ur22_segment(name, sr, calibration)
    if engine_signal is None or ur22_segment is None:
        return None

    left, right, _ = ur22_segment
    ur22_signal = ((left + right) * 0.5).astype(np.float32)
    if len(ur22_signal) == 0:
        return None
    # The same stretch as the engine signal (_steady_mono_from_capture): its
    # first 0.3 s skipped whenever there is more. This side skipped only
    # above 0.5 s, so a recording of 0.3 to 0.5 s compared two different
    # stretches; the appliance's copy of this file had it right (#514).
    skip = int(sr * 0.3)
    ur22_steady = ur22_signal[skip:] if skip < len(ur22_signal) else ur22_signal

    engine_rms = _rms_db(engine_signal)
    ur22_rms = _rms_db(ur22_steady)
    level_offset = calibration.get("ur22_level_offset", calibration.get("gain_offset_db", -5.0))
    expected_rms = engine_rms + level_offset
    level_diff = abs(ur22_rms - expected_rms)
    # Stereo loopback: judge each channel against its own calibrated offset.
    channel_check = _channel_level_check(name, left, right, calibration, sr)
    if channel_check is not None:
        level_diff = abs(channel_check[1])
    alignment = get_ur22_alignment(name)
    mismatch = (
        alignment is not None
        and engine_rms > UR22_CORR_MIN_LEVEL_DB
        and (not alignment.located or alignment.corr < UR22_MIN_CORR)
    )
    residuals = channel_residuals(name, left, right, sr) if alignment is not None and alignment.located else None
    copy_similarity, response_spread_db = None, None
    if mismatch and alignment.located:
        copy_similarity, response_spread_db = linear_copy(engine_signal, ur22_steady, sr)
        if copy_similarity >= UR22_MIN_CORR and response_spread_db <= UR22_FLAT_RESPONSE_DB:
            mismatch = False
    stream_lost_ms = alignment.stream_lost_ms if alignment is not None else 0.0
    rig_fault = (
        f" — the UR22 stream lost {stream_lost_ms:.0f} ms during this capture (rig fault, measure again)"
        if stream_lost_ms >= UR22_STREAM_LOSS_MS else ""
    )

    different = channel_faults(residuals, calibration)
    if mismatch or different:
        moved, sure = samples_lost_between(engine_signal, ur22_steady, sr)
        if moved:
            by = f"goes on {abs(moved)} samples {'late' if moved > 0 else 'early'}" if sure else "lies elsewhere against the engine's"
            rig_fault = f" — a dropout: from somewhere on the copy {by}{rig_fault}"

    # Health check on UR22 signal (clipping, dropout, NaN)
    health = audio_health_check(ur22_steady, sr, f"UR22:{name}")
    health_issues = health.get("issues", [])
    # Only rests the loopback adds are dropouts: an arpeggio or a gated note
    # has its rests in the engine capture too (an arpeggio of eighths was
    # "DROPOUT 54 gaps" and its run invalid).
    if health.get("dropout", {}).get("has_dropout") and dropouts_the_loopback_adds(engine_signal, ur22_steady, sr, level_offset) == 0:
        health_issues = [issue for issue in health_issues if not issue.startswith("DROPOUT")]
        sound = health.get("finite", {}).get("is_finite", True) and not health.get("clipping", {}).get("clipped", False)
        health = {**health, "healthy": bool(sound), "issues": health_issues}

    # Only clicks the loopback adds count: what the engine plays is taken out first.
    sent_sides = _steady_sides_from_capture(name, sr)
    came_sides = [side[skip:] if skip < len(side) else side for side in (left, right)]
    try:
        by_side, seen_from = look_for_clicks_of_the_loop(np.stack(sent_sides), np.stack(came_sides), sr)
        ur22_clicks = max(by_side)
        not_looked = "" if seen_from <= UR22_CLICK_DB else (
            f"clicks not checkable: what the loop left is so loud that one counts from {seen_from:.1f} dBFS on, and {UR22_CLICK_DB:.0f} is asked for")
    except ValueError as short:
        ur22_clicks, seen_from, not_looked = 0, None, str(short)

    # Scoring: start at 10, deduct for issues
    score = 10.0
    issues = []

    engine_sides = _steady_sides_from_capture(name, sr)
    engine_silent = engine_is_silent(engine_sides)
    copy_sides = tuple(side[skip:] if skip < len(side) else side for side in (left, right))
    # The louder side: a tone on one against the other is none in the mean, and does arrive.
    sent = max(_rms_db(side) for side in engine_sides)
    heard = heard_in_silence(engine_sides, copy_sides, sr, calibration) if sent <= UR22_CORR_MIN_LEVEL_DB else ""
    if heard:
        score = 0.0
        issues.append(heard)
    elif engine_silent:
        pass  # silent like the engine
    elif (louder := max(audible_rms_db(side, sr) for side in copy_sides)) < min(-80.0, sent + level_offset - UR22_LEVEL_TOLERANCE_DB):
        # A sound of -79 dB comes back at -85 and is right: silent is what is under the level it was sent at.
        score = 0.0
        issues.append(f"silent {louder:.1f}dB")
    elif level_diff > UR22_LEVEL_TOLERANCE_DB:
        score = min(score, 5.0)
        issues.append(f"level off by {level_diff:.1f}dB ({ur22_rms:.1f}dB exp~{expected_rms:.1f}dB)")
    elif mismatch:
        score = min(score, 5.0)
        issues.append(f"does not match the engine capture (corr {alignment.corr:.2f}){rig_fault}")
    elif different:
        score = min(score, 5.0)
        issues.append(f"not the engine capture: {', '.join(different)}{rig_fault}")

    if not health["healthy"] and not engine_silent:
        score = min(score, 3.0)
        issues.extend(health_issues)

    if not_looked:  # not looked at is not good
        score = min(score, 5.0)
        issues.append(not_looked)
    if ur22_clicks > 20:
        score = min(score, 5.0)
        issues.append(f"{ur22_clicks} clicks the engine did not make")
    elif ur22_clicks:
        # No limit above 0: what is counted is no edge of the sound any more, but came in on the way.
        score = min(score, 7.0)
        issues.append(f"{ur22_clicks} click{'s' if ur22_clicks > 1 else ''} the engine did not make")

    detail = f"{name}: {ur22_rms:.1f}dB"
    if issues:
        detail += f" | {', '.join(issues)}"
    else:
        detail += " ok"

    return {
        "name": name,
        "engine_rms": engine_rms,
        "ur22_rms": ur22_rms,
        "level_diff_db": float(channel_check[1]) if channel_check is not None else float(ur22_rms - expected_rms),
        "level_diff_channel": ("L", "R")[channel_check[0]] if channel_check is not None else "mono",
        "align_located": bool(alignment.located) if alignment else None,
        "align_corr": float(alignment.corr) if alignment else None,
        "linear_copy": copy_similarity,
        "response_spread_db": response_spread_db,
        "channel_residual_db": [None if r is None else round(r["residual_db"], 1) for r in residuals] if residuals else None,
        "channel_polarity": [None if r is None else r["polarity"] for r in residuals] if residuals else None,
        "channel_ur22_level_db": [None if r is None else round(r["ur22_level_db"], 1) for r in residuals] if residuals else None,
        "align_lag_ms": float(alignment.lag_frames() / sr * 1000.0) if alignment else None,
        "align_clock": alignment.clock if alignment else None,
        "ur22_stream_lost_ms": float(stream_lost_ms),
        "ur22_clicks": ur22_clicks,
        "click_seen_from_db": None if seen_from is None else round(seen_from, 1),
        "ur22_peak": health.get("clipping", {}).get("peak", 0),
        "ur22_healthy": health["healthy"],
        "score": score,
        "detail": detail,
    }


def attach_ur22_scores(
    results: list[dict],
    result_recording_map: dict[str, list[str]],
    calibration: dict,
    sr: int = SAMPLE_RATE,
    capture_prefix: str = "",
) -> list[dict]:
    """Attach averaged UR22 verification to per-test results.

    The raw UR22 verification is a presence/level check, not a full analog
    re-analysis of the test metric. For the matrix we therefore cap the
    displayed UR22 score to the score of the corresponding digital/UI path,
    so analog verification can confirm but not outscore the source path.
    """
    for result in results:
        capture_names = result_recording_map.get(result.get("name", ""), [])
        if not capture_names:
            continue
        existing_score = result.get("ur22_score")
        existing_detail = result.get("ur22_detail")
        plain_names = capture_names
        if capture_prefix:
            capture_names = [
                name if name.startswith(capture_prefix) else f"{capture_prefix}{name}"
                for name in capture_names
            ]
        scored = [score_ur22_recording(name, calibration, sr) for name in capture_names]
        scored = [entry for entry in scored if entry is not None]
        if not scored and capture_prefix:
            # Only the suites built on the two-phase runner record the UI path
            # under prefixed names. The others (mix_context, colored_noise,
            # quality_tiers) use the same names on both paths; without this
            # their UI runs found no recording and Gate D counted 0 of N.
            scored = [score_ur22_recording(name, calibration, sr) for name in plain_names]
            scored = [entry for entry in scored if entry is not None]
        if not scored:
            if existing_score is None:
                result["ur22_score"] = None
                result["ur22_detail"] = "N/A"
            continue

        # What each comparison found, kept with the result: the summary held
        # only the score, and no threshold could be set from data (#538, A9).
        result["ur22_recordings"] = [
            {key: entry.get(key) for key in ("name", "align_corr", "linear_copy", "response_spread_db",
                                             "level_diff_db", "level_diff_channel", "engine_rms", "score", "ur22_clicks", "click_seen_from_db",
                                             "channel_residual_db", "channel_polarity", "channel_ur22_level_db")}
            for entry in scored
        ]
        avg_verify_score = sum(entry["score"] for entry in scored) / len(scored)
        good = sum(1 for entry in scored if entry["score"] >= 10)
        reference_score = _source_floor_score(result)

        display_score = avg_verify_score
        if reference_score is not None:
            display_score = min(avg_verify_score, float(reference_score))

        result["ur22_verify_score"] = round(avg_verify_score, 1)
        # The average hides a single bad recording inside a group (four at 10
        # and one at 5 still average 9), so the worst one is reported as well.
        judged = scored
        if judged:
            worst = min(judged, key=lambda entry: entry["score"])
            result["ur22_verify_min"] = float(worst["score"])
            result["ur22_verify_worst"] = worst.get("detail", "")
        if reference_score is not None and display_score < avg_verify_score:
            verify_detail = (
                f"{good}/{len(scored)} ok | verify {avg_verify_score:.1f} | capped to source floor {display_score:.1f}"
            )
        else:
            verify_detail = f"{good}/{len(scored)} ok | verify {avg_verify_score:.1f}"
        result["ur22_verify_detail"] = verify_detail
        if result.get("not_over_the_loop"):
            continue  # not measured over the loop, and its suite says why
        if existing_score is not None:
            result["ur22_detail"] = existing_detail or result.get("ur22_detail", "")
            continue
        result["ur22_score"] = round(display_score, 1)
        result["ur22_detail"] = verify_detail
    return results
