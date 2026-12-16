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


def _rfft_features(signal: np.ndarray, sr: int, max_samples: int = 32768) -> tuple[np.ndarray, np.ndarray]:
    seg = _steady(signal, sr, max_s=max_samples / max(1, sr))
    if seg.size > max_samples:
        seg = seg[:max_samples]
    if seg.size < 256:
        return np.zeros(1), np.zeros(1)
    seg = seg - np.mean(seg)
    win = np.hanning(seg.size)
    mag = np.abs(np.fft.rfft(seg * win)) + 1e-12
    freqs = np.fft.rfftfreq(seg.size, 1.0 / sr)
    return freqs, mag


def spectral_centroid_hz(signal: np.ndarray, sr: int) -> float:
    freqs, mag = _rfft_features(signal, sr)
    if mag.size <= 1 or float(np.sum(mag[1:])) <= 1e-12:
        return 0.0
    return float(np.sum(freqs[1:] * mag[1:]) / np.sum(mag[1:]))


def spectral_corr(a: np.ndarray, b: np.ndarray, sr: int) -> float:
    fa, ma = _rfft_features(a, sr)
    _ = fa
    _, mb = _rfft_features(b, sr)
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


def difference_score_db(signal: np.ndarray, reference: np.ndarray, sr: int) -> float:
    sig = _mono(signal)
    ref = _mono(reference)
    n = min(sig.size, ref.size)
    if n < 100:
        return 0.0
    sig = sig[:n]
    ref = ref[:n]
    rms_delta = abs(rms_db(sig) - rms_db(ref))
    corr = spectral_corr(sig, ref, sr)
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


def formant_peak_count(signal: np.ndarray, sr: int) -> int:
    freqs, mag = _rfft_features(signal, sr)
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


class AdvancedGateAnalyzer(AdvancedAnalyzer):
    """Generic gate analyzer driven by AdvancedRecordingSpec.analysis."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        analysis = dict(ctx.get("analysis") or {})
        kind = analysis.get("kind", "health")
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
            centroid = spectral_centroid_hz(arr, sr)
            min_centroid = float(analysis.get("min_centroid_hz", 500.0))
            passed = metrics["is_finite"] and metrics["rms_db"] > SOUNDS_DB and centroid > min_centroid
            metrics.update({
                "spectral_centroid_hz": centroid,
                "passed": passed,
                "detail": f"centroid={centroid:.1f}Hz rms={metrics['rms_db']:.1f}dB",
            })
            return metrics

        if kind == "formant_peaks":
            peaks = formant_peak_count(arr, sr)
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
            corr = spectral_corr(arr, ref_arr, sr)
            diff = difference_score_db(arr, ref_arr, sr)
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
