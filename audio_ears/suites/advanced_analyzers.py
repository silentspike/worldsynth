"""Advanced Engine analyzers (WP-191).

The suite uses gate-based scoring:
- 9 means the hard gate passed.
- 3 means the hard gate failed.
- 8 is reserved for explicit diagnostic soft-passes.

No analyzer may return 10 for mere signal presence.
"""
from __future__ import annotations

from abc import ABC, abstractmethod

import numpy as np

from ..core import genome_model
from ..core.levels import LOOP_SILENT_DB, at_voice_level

# From here a recording of a single voice holds a sound (and from the second, a faint one).
# Both stood at -60 and -70 dBFS and moved with the level of a voice (#444).
SOUNDS_DB = at_voice_level(-60.0)
SOUNDS_FAINTLY_DB = at_voice_level(-70.0)


class AdvancedAnalyzer(ABC):
    """Base class for advanced-engine atomic analyzers."""

    @abstractmethod
    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        """Return metrics and a detail string."""
        ...

    @abstractmethod
    def score(self, metrics: dict) -> int:
        """Return an objective score in the project 3-10 scale."""
        ...

    def analyze_and_score(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        metrics = self.analyze(signal, sr, **ctx)
        metrics["score"] = self.score(metrics)
        return metrics


def rms_db(signal: np.ndarray) -> float:
    rms = float(np.sqrt(np.mean(np.square(signal.astype(np.float64))) + 1e-30))
    return 20.0 * np.log10(rms) if rms > 1e-20 else -200.0


def peak_abs(signal: np.ndarray) -> float:
    if signal.size == 0:
        return 0.0
    return float(np.max(np.abs(signal)))


def is_finite_signal(signal: np.ndarray) -> bool:
    return bool(np.all(np.isfinite(signal)))


def gate_score(passed: bool, *, soft_pass: bool = False) -> int:
    if passed:
        return 8 if soft_pass else 9
    return 3


ADVANCED_ANALYZERS: dict[str, AdvancedAnalyzer] = {}


def _mono(signal: np.ndarray) -> np.ndarray:
    arr = np.asarray(signal, dtype=np.float64)
    if arr.ndim > 1:
        arr = np.mean(arr, axis=1)
    return arr[np.isfinite(arr)] if arr.size else np.zeros(1, dtype=np.float64)


def _steady(signal: np.ndarray, sr: int, start_s: float = 0.05, max_s: float = 1.0) -> np.ndarray:
    arr = _mono(signal)
    start = min(arr.size, int(start_s * sr))
    stop = min(arr.size, start + int(max_s * sr))
    if stop - start < 512:
        return arr
    return arr[start:stop]


# The loudest of 16384 bins of white noise lies 10 dB over their mean (ln 16384 = 9.7 in power).
OVER_NOISE_DB = 12.0


def _rfft_features(signal: np.ndarray, sr: int, max_samples: int = 32768, noise_rms: float = 0.0) -> tuple[np.ndarray, np.ndarray]:
    """Frequencies and magnitudes of a windowed second. What lies in the noise of a loop (`noise_rms`) stands at one level:

    most bins of a tone hold nothing but that noise, and it is another one in every take. Only what is heard counts
    there, 20 Hz to 20 kHz: under and over that the noise of an interface is not white.
    """
    seg = _steady(signal, sr, max_s=max_samples / max(1, sr))
    if seg.size > max_samples:
        seg = seg[:max_samples]
    if seg.size < 256:
        return np.zeros(1), np.zeros(1)
    seg = seg - np.mean(seg)
    win = np.hanning(seg.size)
    mag = np.maximum(np.abs(np.fft.rfft(seg * win)) + 1e-12, noise_line(noise_rms, win))
    freqs = np.fft.rfftfreq(seg.size, 1.0 / sr)
    if noise_rms > 0.0:
        heard = (freqs >= 20.0) & (freqs <= 20_000.0)
        return freqs[heard], mag[heard]
    return freqs, mag


def noise_line(noise_rms: float, win: np.ndarray) -> float:
    return noise_rms * float(np.sqrt(np.sum(win ** 2))) * 10.0 ** (OVER_NOISE_DB / 20.0)


def range_over_noise_db(signal: np.ndarray, sr: int, noise_rms: float) -> float:
    """How far the loudest line of the spectrum stands over the level at which the noise of the loop hides one."""
    _, mag = _rfft_features(signal, sr, noise_rms=noise_rms)
    return 20.0 * float(np.log10(np.max(mag) / np.min(mag))) if mag.size > 1 else 0.0


def spectral_centroid_hz(signal: np.ndarray, sr: int, noise_rms: float = 0.0) -> float:
    freqs, mag = _rfft_features(signal, sr, noise_rms=noise_rms)
    if noise_rms > 0.0:
        # 16000 bins of noise weigh as much as a quiet tone and pull the middle up.
        mag = mag - np.min(mag)
    if mag.size <= 1 or float(np.sum(mag[1:])) <= 1e-12:
        return 0.0
    return float(np.sum(freqs[1:] * mag[1:]) / np.sum(mag[1:]))


def spectral_corr(a: np.ndarray, b: np.ndarray, sr: int, noise_rms: float = 0.0) -> float:
    _, ma = _rfft_features(a, sr, noise_rms=noise_rms)
    _, mb = _rfft_features(b, sr, noise_rms=noise_rms)
    n = min(ma.size, mb.size)
    if n < 8:
        return 0.0
    va = np.log(ma[:n])
    vb = np.log(mb[:n])
    va -= np.mean(va)
    vb -= np.mean(vb)
    denom = float(np.linalg.norm(va) * np.linalg.norm(vb))
    if denom <= 1e-12:
        return 0.0
    return float(np.clip(np.dot(va, vb) / denom, -1.0, 1.0))


def difference_score_db(signal: np.ndarray, reference: np.ndarray, sr: int, noise_rms: float = 0.0) -> float:
    """How far two takes are apart: in level, and 20 for spectra that have nothing in common.

    Two copies of a loop (`noise_rms`) are compared by their spectra alone. Each stands at the level of its capture, so
    their difference in level is that of the captures, and says nothing of the copies.
    """
    sig = _mono(signal)
    ref = _mono(reference)
    n = min(sig.size, ref.size)
    if n < 100:
        return 0.0
    sig = sig[:n]
    ref = ref[:n]
    if noise_rms > 0.0:
        return max(0.0, 1.0 - spectral_corr(sig, ref, sr, noise_rms)) * 20.0
    rms_delta = abs(rms_db(sig) - rms_db(ref))
    corr = spectral_corr(sig, ref, sr, noise_rms)
    spectral_delta = max(0.0, 1.0 - corr) * 20.0
    return float(rms_delta + spectral_delta)


def _refined_peak(corr: np.ndarray, lag: int) -> float:
    """Position of the maximum next to `lag`, between the samples (parabola through three points)."""
    if lag <= 0 or lag >= corr.size - 1:
        return float(lag)
    left, mid, right = corr[lag - 1], corr[lag], corr[lag + 1]
    curvature = left - 2.0 * mid + right
    if curvature >= 0.0:
        return float(lag)
    return float(lag + 0.5 * (left - right) / curvature)


def estimate_pitch_hz(signal: np.ndarray, sr: int, expected_hz: float) -> float:
    """Fundamental frequency from the autocorrelation, searched within an octave of `expected_hz`.

    The period is not a whole number of samples: C5 at 48 kHz is 91.74 samples,
    and the nearest whole lag (92) is 5 cents off. The peak is therefore
    interpolated, and the estimate is refined on later peaks (2, 4, 8 …
    periods), where the same error in samples is a smaller error in pitch.
    """
    seg = _steady(signal, sr, start_s=0.02, max_s=0.65)
    if seg.size < 1024 or expected_hz <= 0:
        return 0.0
    seg = seg - np.mean(seg)
    peak = np.max(np.abs(seg))
    if peak <= 1e-8:
        return 0.0
    seg = seg / peak
    window = np.hanning(seg.size)
    n_fft = 1 << int(np.ceil(np.log2(seg.size * 2 - 1)))
    spec = np.fft.rfft(seg * window, n=n_fft)
    corr = np.fft.irfft(np.abs(spec) ** 2, n=n_fft)[: seg.size]
    # The window lets the autocorrelation fall off towards long lags, which
    # pulls every peak to a shorter lag. Dividing by the autocorrelation of
    # the window itself removes that slope.
    window_spec = np.fft.rfft(window, n=n_fft)
    window_corr = np.fft.irfft(np.abs(window_spec) ** 2, n=n_fft)[: seg.size]
    usable = int(seg.size * 0.5)  # beyond that the window leaves too little signal
    corr = corr[:usable] / window_corr[:usable]
    corr[0] = 0.0

    min_lag = max(1, int(sr / (expected_hz * 2.0)))
    max_lag = min(corr.size - 1, int(sr / (expected_hz * 0.5)))
    if max_lag <= min_lag:
        return 0.0

    lag = min_lag + int(np.argmax(corr[min_lag:max_lag]))
    if lag <= 0:
        return 0.0
    period = _refined_peak(corr, lag)

    multiple = 2
    while True:
        centre = int(round(period * multiple))
        reach = max(2, int(period * 0.2))
        lo, hi = centre - reach, centre + reach + 1
        if lo < 1 or hi >= corr.size - 1:
            break
        local = lo + int(np.argmax(corr[lo:hi]))
        # Only follow a peak that is a clear periodic repeat, not noise.
        if corr[local] < 0.5 * corr[lag]:
            break
        period = _refined_peak(corr, local) / multiple
        multiple *= 2
    return float(sr / period) if period > 0 else 0.0


def cents_error(actual_hz: float, expected_hz: float) -> float:
    if actual_hz <= 0 or expected_hz <= 0:
        return 9999.0
    return float(abs(1200.0 * np.log2(actual_hz / expected_hz)))


def decay_drop_db(signal: np.ndarray, sr: int) -> float:
    arr = _mono(signal)
    if arr.size < int(0.5 * sr):
        return 0.0
    early_start = int(0.03 * sr)
    early_stop = min(arr.size, early_start + int(0.18 * sr))
    late_start = max(0, arr.size - int(0.35 * sr))
    early = rms_db(arr[early_start:early_stop])
    late = rms_db(arr[late_start:])
    return float(early - late)


def formant_peak_count(signal: np.ndarray, sr: int, noise_rms: float = 0.0) -> int:
    freqs, mag = _rfft_features(signal, sr, noise_rms=noise_rms)
    if mag.size < 32:
        return 0
    band = (freqs >= 250.0) & (freqs <= 5000.0)
    if not np.any(band):
        return 0
    f = freqs[band]
    db = 20.0 * np.log10(mag[band] + 1e-12)
    if db.size < 16:
        return 0
    kernel = np.ones(9) / 9.0
    smooth = np.convolve(db, kernel, mode="same")
    floor = float(np.percentile(smooth, 55))
    threshold = floor + 4.0
    peaks: list[float] = []
    for i in range(1, smooth.size - 1):
        if smooth[i] <= threshold:
            continue
        if smooth[i] >= smooth[i - 1] and smooth[i] >= smooth[i + 1]:
            freq = float(f[i])
            if not peaks or abs(freq - peaks[-1]) >= 180.0:
                peaks.append(freq)
    return len(peaks)


def stability_metrics(signal: np.ndarray, sr: int, min_rms_db: float = SOUNDS_DB) -> dict:
    arr = _mono(signal)
    rdb = rms_db(arr)
    peak = peak_abs(arr)
    window = max(128, int(0.05 * sr))
    dropouts = 0
    for start in range(0, max(0, arr.size - window), window):
        if rms_db(arr[start:start + window]) < min_rms_db:
            dropouts += 1
    stable = is_finite_signal(arr) and rdb > min_rms_db and peak < 0.95 and dropouts == 0
    return {"rms_db": rdb, "peak": peak, "dropout_windows": dropouts, "stable": stable}


# The material the spectral oscillator plays by itself breathes: its level goes 0.85 + 0.15 sin once in 4096 samples
# (seed_granular_source), by 17.6 % of itself, and the engine plays it so.
BREATH_SAMPLES = 4096
BREATH_OF_MATERIAL = 0.15 / 0.85
# Without a freeze half of that has to arrive: 1.5 dB between the loudest and the softest, a movement one hears.
FREE_LEAST = 0.5 * BREATH_OF_MATERIAL
# A held frame has none. 1 % is 0.17 dB between the two, less than one hears.
HELD_MOST = 0.01


def breath(signal: np.ndarray, sr: int, partial_hz: float) -> float:
    """How far the level of a partial goes up and down with the material, as a share of the level."""
    from scipy.signal import butter, sosfiltfilt

    arr = _mono(signal).astype(np.float64)
    t = np.arange(arr.size) / sr
    down = arr * np.exp(-2j * np.pi * partial_hz * t)
    low = butter(4, 40.0, fs=sr, output="sos")
    edge, period = int(0.15 * sr), BREATH_SAMPLES
    if arr.size < 2 * edge + 4 * period:
        return 0.0
    level = np.abs(sosfiltfilt(low, down.real) + 1j * sosfiltfilt(low, down.imag))[edge:-edge]
    level = level[:level.size // period * period]
    window, mean = np.hanning(level.size), float(np.mean(level))
    if mean <= 1e-9:
        return 0.0
    turn = np.exp(-2j * np.pi * np.arange(level.size) / period)
    return 2.0 * float(np.abs(np.sum((level - mean) * window * turn))) / float(np.sum(window)) / mean


# The spectral oscillator at its key's pitch: less than one hears between two sounds after one another.
PARTIAL_CENTS = 6.0


def partial_lines(signal: np.ndarray, sr: int, partials_hz: list[float]) -> list[dict]:
    """For each partial the strongest line within three semitones of it: where it lies and its level in dBFS.

    Three semitones, because the faults looked for here are that large: frames read 440 samples apart and played 512
    apart put every partial 2.6 under its place.
    """
    arr = _mono(signal).astype(np.float64)
    window = np.hanning(arr.size)
    mag = np.abs(np.fft.rfft(arr * window)) * 2.0 / np.sum(window)
    step, reach = sr / arr.size, 2.0 ** (3.0 / 12.0)
    lines = []
    for partial in partials_hz:
        lo, hi = max(1, int(partial / reach / step)), min(mag.size - 2, int(np.ceil(partial * reach / step)))
        k = lo + int(np.argmax(mag[lo:hi + 1]))
        # Between the bins, from the larger neighbour of a line under a Hann window.
        side = 1 if mag[k + 1] > mag[k - 1] else -1
        ratio = mag[k + side] / max(mag[k], 1e-30)
        hz = (k + side * (2.0 * ratio - 1.0) / (ratio + 1.0)) * step
        lines.append({"hz": float(hz), "cents": float(1200.0 * np.log2(hz / partial)), "db": float(20.0 * np.log10(mag[k] + 1e-12))})
    return lines


def lines_text(lines: list[dict]) -> str:
    return ", ".join(f"{line['hz']:.1f} Hz ({line['cents']:+.1f} cents, {line['db']:.1f} dB)" for line in lines)


def unsteady(signal: np.ndarray, sr: int, partials_hz: list[float]) -> tuple[float, dict]:
    """How far the level of a held sound goes up and down, as a share of the level, and the strongest line beside its partials.

    Slowly: the level of the first partial from its highest to its lowest. From 6 Hz on such a movement puts a line
    of half its share beside every partial, and nothing else belongs there. The two are told apart: a line can as well
    be a partial at a wrong pitch, and as a movement of the level that read "200 %".
    """
    from scipy.signal import butter, sosfiltfilt

    arr = _mono(signal).astype(np.float64)
    edge = int(0.15 * sr)
    nothing = {"hz": 0.0, "share": 1.0}
    if arr.size < 4 * edge:
        return 1.0, nothing
    arr = arr - np.mean(arr)
    down = arr * np.exp(-2j * np.pi * partials_hz[0] * np.arange(arr.size) / sr)
    low = butter(4, 40.0, fs=sr, output="sos")
    level = np.abs(sosfiltfilt(low, down.real) + 1j * sosfiltfilt(low, down.imag))[edge:-edge]
    mag = np.abs(np.fft.rfft(arr * np.hanning(arr.size)))
    freqs = np.fft.rfftfreq(arr.size, 1.0 / sr)
    beside = freqs > 20.0
    for partial in partials_hz:
        beside &= np.abs(freqs - partial) > 6.0
    if np.max(mag) <= 1e-9 or np.mean(level) <= 1e-9:
        return 1.0, nothing
    at = int(np.argmax(np.where(beside, mag, 0.0)))
    return 0.5 * float((np.max(level) - np.min(level)) / np.mean(level)), {"hz": float(freqs[at]), "share": float(mag[at] / np.max(mag))}


class AdvancedGateAnalyzer(AdvancedAnalyzer):
    """Generic gate analyzer driven by AdvancedRecordingSpec.analysis."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        analysis = dict(ctx.get("analysis") or {})
        kind = analysis.get("kind", "health")
        noise_rms = float(ctx.get("noise_rms") or 0.0)
        arr = _mono(signal)
        metrics = {
            "rms_db": rms_db(arr),
            "peak": peak_abs(arr),
            "is_finite": is_finite_signal(arr),
            "analysis_kind": kind,
        }

        if kind == "health":
            passed = metrics["is_finite"] and metrics["rms_db"] > SOUNDS_DB and metrics["peak"] < 0.95
            metrics["passed"] = passed
            metrics["detail"] = f"health rms={metrics['rms_db']:.1f}dB peak={metrics['peak']:.3f}"
            return metrics

        if kind == "pitch":
            expected = float(analysis.get("expected_hz", 0.0))
            actual = estimate_pitch_hz(arr, sr, expected)
            cents = cents_error(actual, expected)
            max_cents = float(analysis.get("max_cents", 80.0))
            passed = metrics["is_finite"] and metrics["rms_db"] > SOUNDS_DB and cents < max_cents
            metrics.update({
                "expected_hz": expected,
                "pitch_hz": actual,
                "pitch_cents_error": cents,
                "passed": passed,
                "detail": f"pitch={actual:.1f}Hz expected={expected:.1f}Hz err={cents:.1f}ct rms={metrics['rms_db']:.1f}dB",
            })
            return metrics

        if kind == "partials":
            lines = partial_lines(arr, sr, [float(hz) for hz in analysis["partials_hz"]])
            off = max(abs(line["cents"]) for line in lines)
            metrics.update({
                "partials": lines,
                "partials_cents_error": off,
                "passed": bool(metrics["is_finite"] and metrics["rms_db"] > SOUNDS_DB and metrics["peak"] < 0.95 and off <= PARTIAL_CENTS),
                "detail": f"partials at {lines_text(lines)}, at most {PARTIAL_CENTS:.0f} cents off; rms={metrics['rms_db']:.1f}dB",
            })
            return metrics

        if kind == "decay":
            drop = decay_drop_db(arr, sr)
            min_drop = float(analysis.get("min_drop_db", 6.0))
            passed = metrics["is_finite"] and metrics["rms_db"] > SOUNDS_FAINTLY_DB and drop > min_drop
            metrics.update({
                "decay_drop_db": drop,
                "passed": passed,
                "detail": f"decay_drop={drop:.1f}dB rms={metrics['rms_db']:.1f}dB",
            })
            return metrics

        if kind == "harmonic_character":
            centroid = spectral_centroid_hz(arr, sr, noise_rms)
            min_centroid = float(analysis.get("min_centroid_hz", 500.0))
            passed = metrics["is_finite"] and metrics["rms_db"] > SOUNDS_DB and centroid > min_centroid
            metrics.update({
                "spectral_centroid_hz": centroid,
                "passed": passed,
                "detail": f"centroid={centroid:.1f}Hz rms={metrics['rms_db']:.1f}dB",
            })
            return metrics

        if kind == "formant_peaks":
            peaks = formant_peak_count(arr, sr, noise_rms)
            min_peaks = int(analysis.get("min_peaks", 2))
            passed = metrics["is_finite"] and metrics["rms_db"] > SOUNDS_DB and peaks >= min_peaks
            metrics.update({
                "formant_peak_count": peaks,
                "passed": passed,
                "detail": f"formant_peaks={peaks} rms={metrics['rms_db']:.1f}dB",
            })
            return metrics

        if kind == "stability":
            min_rms = float(analysis.get("min_rms_db", SOUNDS_DB))
            metrics.update(stability_metrics(arr, sr, min_rms))
            metrics["passed"] = bool(metrics["stable"])
            metrics["detail"] = (
                f"stable={metrics['stable']} rms={metrics['rms_db']:.1f}dB "
                f"peak={metrics['peak']:.3f} dropouts={metrics['dropout_windows']}"
            )
            return metrics

        if kind == "freeze":
            # The same note without it has to move, or nothing was there to be held.
            metrics.update(stability_metrics(arr, sr, float(analysis.get("min_rms_db", SOUNDS_DB))))
            ref = ctx.get("reference_signal")
            partials_hz = [float(hz) for hz in analysis["partials_hz"]]
            held, beside = unsteady(arr, sr, partials_hz)
            lines = partial_lines(arr, sr, partials_hz)
            off = max(abs(line["cents"]) for line in lines)
            free = breath(ref, sr, partials_hz[0]) if ref is not None else 0.0
            metrics.update({
                "breath_held": held,
                "breath_free": free,
                "beside_hz": beside["hz"],
                "beside_share": beside["share"],
                "partials": lines,
                "partials_cents_error": off,
                # A movement puts lines of half its share beside the partials.
                "passed": bool(metrics["stable"] and held <= HELD_MOST and 2.0 * beside["share"] <= HELD_MOST and free >= FREE_LEAST
                               and off <= PARTIAL_CENTS),
                "detail": (f"partials with freeze at {lines_text(lines)}, at most {PARTIAL_CENTS:.0f} cents off; "
                           f"strongest line beside them {beside['hz']:.1f} Hz, {20 * np.log10(beside['share'] + 1e-12):.1f} dB "
                           f"(at most {20 * np.log10(0.5 * HELD_MOST):.1f}); level of the first moves by {100 * held:.2f}% with freeze "
                           f"(at most {100 * HELD_MOST:.0f}%), by {100 * free:.2f}% without (at least {100 * FREE_LEAST:.1f}%); "
                           f"stable={metrics['stable']} rms={metrics['rms_db']:.1f}dB"),
            })
            return metrics

        if kind == "compare":
            ref = ctx.get("reference_signal")
            if ref is None or np.asarray(ref).size < 100:
                metrics.update({
                    "passed": False,
                    "spectral_corr": 0.0,
                    "diff_db": 0.0,
                    "detail": f"missing reference {analysis.get('reference', '?')}",
                })
                return metrics
            ref_arr = _mono(ref)
            corr = spectral_corr(arr, ref_arr, sr, noise_rms)
            diff = difference_score_db(arr, ref_arr, sr, noise_rms)
            min_corr = analysis.get("min_corr")
            min_diff = analysis.get("min_diff_db")
            if min_corr is not None:
                passed = metrics["is_finite"] and metrics["rms_db"] > SOUNDS_DB and corr > float(min_corr)
            else:
                passed = metrics["is_finite"] and metrics["rms_db"] > SOUNDS_FAINTLY_DB and diff > float(min_diff or 1.0)
            metrics.update({
                "spectral_corr": corr,
                "diff_db": diff,
                "passed": passed,
                "detail": f"compare corr={corr:.3f} diff={diff:.2f} rms={metrics['rms_db']:.1f}dB",
            })
            return metrics

        if kind == "genome":
            expected = float(analysis.get("expected_hz", 0.0))
            # At the pitch the note has to have; another note has no partials there.
            steady = _steady(arr, sr)
            apart, at, compared = genome_model.farthest(steady, sr, expected)
            beside, beside_hz = genome_model.loudest_beside(steady, sr, expected)
            passed = (metrics["is_finite"] and metrics["rms_db"] > SOUNDS_DB and apart <= genome_model.APART_DB
                      and beside < genome_model.ABSENT_DB)
            metrics.update({
                "partial_apart_db": apart,
                "partial_apart_at": at,
                "beside_db": beside,
                "passed": passed,
                "detail": f"genome: of {compared} partials the {at}. lies farthest, {apart:.2f}dB; "
                          f"beside them {beside:.1f}dB at {beside_hz:.0f}Hz; rms={metrics['rms_db']:.1f}dB",
            })
            return metrics

        if kind == "expected_silence":
            max_rms = float(analysis.get("max_rms_db", LOOP_SILENT_DB))
            no_va_fallback = metrics["is_finite"] and metrics["rms_db"] < max_rms and metrics["peak"] < 0.002
            metrics.update({
                "no_va_fallback": no_va_fallback,
                "passed": no_va_fallback,
                "detail": f"expected_silence rms={metrics['rms_db']:.1f}dB peak={metrics['peak']:.6f}",
            })
            return metrics

        metrics["passed"] = False
        metrics["detail"] = f"unknown analysis kind {kind}"
        return metrics

    def score(self, metrics: dict) -> int:
        return gate_score(bool(metrics.get("passed", False)))


for _group in (
    "AE1-Physical",
    "AE2-PhaseDist",
    "AE3-Formant",
    "AE4-Granular",
    "AE5-Spectral",
    "AE6-Neural",
    "AE7-Genetic",
):
    ADVANCED_ANALYZERS[_group] = AdvancedGateAnalyzer()


def analyze_advanced_recording(rec_name: str, signal: np.ndarray, sr: int, group: str, **ctx) -> dict:
    analyzer = ADVANCED_ANALYZERS.get(group)
    if analyzer is None:
        return {
            "score": 3,
            "detail": f"no analyzer registered for {group}",
            "rms_db": rms_db(signal),
            "peak": peak_abs(signal),
            "is_finite": is_finite_signal(signal),
        }
    return analyzer.analyze_and_score(signal, sr, recording_name=rec_name, **ctx)


def get_analyzer(group_name: str) -> AdvancedAnalyzer | None:
    return ADVANCED_ANALYZERS.get(group_name)
