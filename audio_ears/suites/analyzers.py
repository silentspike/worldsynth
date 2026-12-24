"""Analyzer classes — one per test group, reusable for INT/UR22/UI paths.

Each analyzer has:
  analyze(signal, sr, **ctx) -> dict   # Returns metrics + detail string
  score(metrics) -> int                # Returns score 0-10

ANALYZER_MAP maps group IDs to analyzer instances.
"""
import numpy as np

from ..core.levels import at_voice_level
from abc import ABC, abstractmethod


class BaseAnalyzer(ABC):
    """Base class for all test group analyzers."""

    @abstractmethod
    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        """Analyze signal and return metrics dict. Must include 'detail' key."""
        ...

    @abstractmethod
    def score(self, metrics: dict) -> int:
        """Score metrics and return 0-10."""
        ...

    def analyze_and_score(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        """Convenience: analyze + score in one call."""
        m = self.analyze(signal, sr, **ctx)
        m["score"] = self.score(m)
        return m


def _rms_db(signal: np.ndarray) -> float:
    r = float(np.sqrt(np.mean(np.square(signal)) + 1e-30))
    return 20 * np.log10(r) if r > 1e-20 else -200.0


def _steady(signal: np.ndarray, sr: int, skip_pct: float = 0.3) -> np.ndarray:
    skip = int(len(signal) * skip_pct)
    return signal[skip:]


# ══════════════════════════════════════════════════════════════
# Atomic analyzers — analyze a SINGLE recording
# ══════════════════════════════════════════════════════════════

class DispatchAtomicAnalyzer(BaseAnalyzer):
    """Analyze a single dispatch recording (one filter type)."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        steady = _steady(signal, sr)
        rms = _rms_db(steady)
        return {"rms_db": rms, "has_signal": rms > -60,
                "detail": f"RMS={rms:.1f}dB {'OK' if rms > -60 else 'SILENT'}"}

    def score(self, metrics: dict) -> int:
        if not metrics.get("has_signal"):
            return 3
        # Atomic dispatch: distinct is group-level, atomic just checks signal
        return 8


class SlopeAtomicAnalyzer(BaseAnalyzer):
    """Analyze slope of a single filter recording."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers.objective import measure_slope
        steady = _steady(signal, sr)
        # On a path with a noise floor (the loop through the interface) the
        # fit ends where the stopband reaches it; see measure_slope.
        sl = measure_slope(steady, sr, 1000, floor=ctx.get("path_floor"))
        slope_val = abs(sl["slope_db_oct"])
        expected = ctx.get("expected_slope", 12)
        tol = ctx.get("tolerance", 4)
        ok = abs(slope_val - expected) < tol and sl["fit_r2"] > 0.85
        fitted = f", {sl.get('points', 0)} points above the floor of the path" if sl.get("ended_at_floor") else ""
        return {"slope_db_oct": slope_val, "expected_slope": expected, "tolerance": tol,
                "fit_r2": sl["fit_r2"], "slope_ok": ok,
                "detail": f"{slope_val:.1f}dB/oct (exp {expected}±{tol}) R²={sl['fit_r2']:.2f}{fitted}"}

    def score(self, metrics: dict) -> int:
        r2 = metrics.get("fit_r2", 0)
        return 9 if r2 > 0.95 else 8 if metrics.get("slope_ok") else 5


class SelfOscAtomicAnalyzer(BaseAnalyzer):
    """Analyze self-oscillation of a single filter."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers.objective import pitch_track, measure_thd
        steady = _steady(signal, sr)
        rms = _rms_db(steady)
        oscillates = rms > -60
        pt = pitch_track(steady, sr)
        f0 = pt.get("mean_f0", 0)
        drift = pt.get("drift_cents", 999)
        thd_result = measure_thd(steady, sr, f0 if f0 > 50 else 1000)
        thd = thd_result.get("thd_pct", 100)
        return {"f0_hz": f0, "pitch_drift_cents": drift, "thd_percent": thd,
                "oscillates": oscillates, "stable": oscillates and drift < 50 and f0 > 50,
                "detail": f"f0={f0:.0f}Hz ±{drift:.0f}¢ THD={thd:.1f}%"}

    def score(self, metrics: dict) -> int:
        if not metrics.get("oscillates"):
            return 3
        d = metrics.get("pitch_drift_cents", 999)
        t = metrics.get("thd_percent", 100)
        return 9 if d < 5 and t < 0.5 else 8 if d < 20 and t < 2 else 5


class CutoffAccAtomicAnalyzer(BaseAnalyzer):
    """Analyze cutoff accuracy of a single recording."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers.objective import fit_svf_lowpass, measure_cutoff_freq
        steady = _steady(signal, sr)
        is_ref = ctx.get("is_reference", False)
        if is_ref:
            rms = _rms_db(steady)
            return {"rms_db": rms, "is_reference": True, "detail": f"Reference RMS={rms:.1f}dB"}
        ref_signal = ctx.get("ref_signal")
        if ref_signal is not None and len(ref_signal) > 8192:
            # Fitted over the whole transfer function (#538, A6).
            measured = fit_svf_lowpass(steady, sr, ref_signal, ref_cutoff_hz=ctx.get("ref_cutoff_hz", 20000.0))["minus3db_hz"]
        else:
            measured = measure_cutoff_freq(steady, sr, ref_signal=ref_signal)
        expected = ctx.get("expected_hz", 0)
        err = abs(measured - expected) / expected * 100 if expected > 0 and measured > 0 else 100
        # 5 % (85 cents) passes; 15 % did, about 240 cents (#538, A6).
        ok = err < 5
        return {"measured_hz": measured, "expected_hz": expected, "error_pct": err, "cutoff_ok": ok,
                "detail": f"fc={measured:.0f}Hz (exp {expected:.0f}Hz) err={err:.1f}%"}

    def score(self, metrics: dict) -> int:
        if metrics.get("is_reference"):
            return 8
        if not metrics.get("cutoff_ok"):
            return 5
        err = metrics.get("error_pct", 99)
        return 10 if err < 2 else 9 if err < 3.5 else 8


class CombPitchAtomicAnalyzer(BaseAnalyzer):
    """Analyze comb filter pitch accuracy."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers.objective import comb_pitch_hz
        steady = _steady(signal, sr)
        expected_hz = ctx.get("expected_hz", 440)
        found = comb_pitch_hz(steady, sr, expected_hz)
        fund = found["hz"]
        cent_err = abs(found["cents_off"]) if fund > 0 else 999.0
        ok = fund > 0 and cent_err < 5
        return {"fundamental_hz": fund, "cents_error": cent_err, "pitch_ok": ok,
                "detail": f"f0={fund:.1f}Hz err={cent_err:.0f}¢"}

    def score(self, metrics: dict) -> int:
        c = abs(metrics.get("cents_error", 999))
        if not metrics.get("pitch_ok"):
            return 3 if metrics.get("fundamental_hz", 0) > 0 else 0
        return 10 if c < 1 else 9 if c < 2 else 8 if c < 5 else 5


class FormantAtomicAnalyzer(BaseAnalyzer):
    """Analyze formant peaks for a single vowel."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers.objective import find_spectral_peaks
        steady = _steady(signal, sr)
        f1_target = ctx.get("f1_target", 730)
        f2_target = ctx.get("f2_target", 1100)
        # Peaks within 30 dB of the strongest, not above a fixed level: a
        # formant stands out of its own spectrum, whatever the level of the
        # path (the UR22 sits 5.8 dB lower, a quiet vowel lower still) (#529).
        all_peaks = find_spectral_peaks(steady, sr, min_height_dB=-120.0, min_distance_hz=100)
        top = max((a for _, a in all_peaks), default=-120.0)
        peaks = [(f, a) for f, a in all_peaks if a >= max(top - 30.0, at_voice_level(-60))]
        f1_cands = [(f, a) for f, a in peaks if abs(f - f1_target) < 300 and f > 150]
        f1, f1_amp = max(f1_cands, key=lambda x: x[1]) if f1_cands else ((peaks[0][0], peaks[0][1]) if peaks else (0, -99))
        f1_ok = abs(f1 - f1_target) < 200 if f1 > 0 else False
        f2_cands = [(f, a) for f, a in peaks if abs(f - f2_target) < 400 and f > f1 + 100]
        f2, f2_amp = max(f2_cands, key=lambda x: x[1]) if f2_cands else (0, -99)
        f2_ok = abs(f2 - f2_target) < 300 if f2 > 0 else False
        return {"f1_hz": f1, "f1_target_hz": f1_target, "f1_ok": f1_ok,
                "f2_hz": f2, "f2_target_hz": f2_target, "f2_ok": f2_ok,
                "f1_error_hz": abs(f1 - f1_target) if f1 > 0 else 999,
                "detail": f"F1={f1:.0f}Hz (tgt {f1_target}) F2={f2:.0f}Hz {'OK' if f1_ok else 'FAIL'}"}

    def score(self, metrics: dict) -> int:
        return 9 if metrics.get("f1_ok") else 5


class StabilityAtomicAnalyzer(BaseAnalyzer):
    """Analyze stability (health check) for a single recording."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        peak = float(np.max(np.abs(signal))) if len(signal) > 0 else 0
        rms = _rms_db(signal)
        has_nan = bool(np.any(np.isnan(signal)))
        has_inf = bool(np.any(np.isinf(signal)))
        # Silence is expected at extreme low cutoff + zero reso
        silence_expected = ctx.get("silence_expected", False)
        if has_nan or has_inf:
            ok, detail = False, "NaN/Inf"
        elif peak >= 0.99:
            ok, detail = False, f"CLIP peak={peak:.4f}"
        elif rms < -60 and not silence_expected:
            ok, detail = False, f"SILENT rms={rms:.1f}dB"
        elif rms < -60 and silence_expected:
            ok, detail = True, f"SILENT OK rms={rms:.1f}dB (silence expected)"
        else:
            ok, detail = True, f"rms={rms:.1f}dB peak={peak:.3f}"
        return {"rms_db": rms, "peak": peak, "health_ok": ok, "health_detail": detail,
                "detail": detail}

    def score(self, metrics: dict) -> int:
        return 9 if metrics.get("health_ok") else 3


class DualRoutingAtomicAnalyzer(BaseAnalyzer):
    """Analyze dual routing band shape: LP 3 kHz and HP 500 Hz in series leave
    the mids; beside each other (parallel, and split heard in mono) the bass
    of the LP stays ahead of the mids (#529)."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers.objective import measure_band_rms
        steady = _steady(signal, sr)
        bass = measure_band_rms(steady, sr, 50, 300)
        mid = measure_band_rms(steady, sr, 500, 3000)
        treble = measure_band_rms(steady, sr, 5000, 15000)
        name = str(ctx.get("recording_name", ""))
        if name.endswith(("parallel", "split")):
            ok = bass > mid
            shape = "bass ahead of the mids"
        else:
            ok = mid > bass and mid > treble
            shape = "mids ahead"
        return {"bass_db": bass, "mid_db": mid, "treble_db": treble,
                "bandshape_correct": ok, "mid_dominant": ok,
                "detail": f"bass={bass:.1f}dB mid={mid:.1f}dB treble={treble:.1f}dB ({shape})"}

    def score(self, metrics: dict) -> int:
        if not metrics.get("bandshape_correct"):
            return 3
        margin = min(metrics.get("mid_db", 0) - metrics.get("bass_db", 0),
                     metrics.get("mid_db", 0) - metrics.get("treble_db", 0))
        return 9 if margin > 6 else 8


class ResoCharAtomicAnalyzer(BaseAnalyzer):
    """Analyze resonance character (THD) for a single filter."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers.objective import measure_thd
        steady = _steady(signal, sr)
        cal_thd = ctx.get("cal_thd", 0)
        thd = measure_thd(steady, sr, 440.0)
        thd_val = max(0, thd.get("thd_pct", 0) - cal_thd)
        return {"thd_percent": thd_val, "thd_raw": thd.get("thd_pct", 0),
                "detail": f"THD={thd_val:.2f}%"}

    def score(self, metrics: dict) -> int:
        return 8  # THD ordering is group-level


class BassCompAtomicAnalyzer(BaseAnalyzer):
    """Analyze bass retention for a single recording."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers.objective import measure_band_rms
        steady = _steady(signal, sr)
        bass = measure_band_rms(steady, sr, 50, 200)
        is_ref = "r0" in ctx.get("recording_name", ctx.get("rec_name", ""))
        return {"bass_band_db": bass, "is_reference": is_ref,
                "detail": f"Bass(50-200Hz)={bass:.1f}dB"}

    def score(self, metrics: dict) -> int:
        d = metrics.get("bass_diff_db", 0)
        if metrics.get("is_reference"):
            return 8
        # The group's limits (tests_catalog.yaml, 5-BassComp).
        return 10 if d > -1 else 9 if d > -2 else 8 if d > -3 else 5


class DriveAtomicAnalyzer(BaseAnalyzer):
    """Analyze drive/saturation for a single recording."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers.objective import measure_thd
        steady = _steady(signal, sr)
        thd = measure_thd(steady, sr, 440.0).get("thd_pct", 0)
        return {"thd_percent": thd, "detail": f"THD={thd:.2f}%"}

    def score(self, metrics: dict) -> int:
        r = metrics.get("thd_ratio", 0)
        return 9 if r > 3 else 8 if r > 1.5 else 5


class MorphAtomicAnalyzer(BaseAnalyzer):
    """Analyze spectral centroid for a morph position."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        import librosa
        steady = _steady(signal, sr)
        cent = librosa.feature.spectral_centroid(y=steady, sr=sr)[0]
        centroid = float(np.mean(cent))
        return {"spectral_centroid_hz": centroid,
                "detail": f"Centroid={centroid:.0f}Hz"}

    def score(self, metrics: dict) -> int:
        return 8  # Monotonic check is group-level


class KeyTrackAtomicAnalyzer(BaseAnalyzer):
    """Analyze key tracking for a single MIDI note."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        import librosa
        from ..analyzers.objective import measure_cutoff_freq
        steady = _steady(signal, sr)
        cent = librosa.feature.spectral_centroid(y=steady, sr=sr)[0]
        centroid = float(np.mean(cent))
        cutoff = measure_cutoff_freq(steady, sr)
        return {"spectral_centroid_hz": centroid, "cutoff_hz": cutoff,
                "detail": f"Centroid={centroid:.0f}Hz cutoff={cutoff:.0f}Hz"}

    def score(self, metrics: dict) -> int:
        return 8  # Ratio is group-level


class VowelMorphAtomicAnalyzer(BaseAnalyzer):
    """Analyze vowel morph F1 for a single step."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers.objective import find_spectral_peaks
        steady = _steady(signal, sr)
        exp_f1 = ctx.get("expected_f1", 500)
        peaks = find_spectral_peaks(steady, sr, min_height_dB=at_voice_level(-30), min_distance_hz=100)
        candidates = [(f, a) for f, a in peaks if abs(f - exp_f1) < 400 and f > 100]
        if candidates:
            f1, _ = max(candidates, key=lambda x: x[1])
        else:
            f1 = peaks[0][0] if peaks else 0
        return {"f1_hz": f1, "f1_target_hz": exp_f1,
                "f1_error_hz": abs(f1 - exp_f1) if f1 > 0 else 999,
                "detail": f"F1={f1:.0f}Hz (exp ~{exp_f1}) err={abs(f1 - exp_f1):.0f}Hz"}

    def score(self, metrics: dict) -> int:
        return 8  # Distinctness is group-level


class CombCharAtomicAnalyzer(BaseAnalyzer):
    """Analyze comb character (spectral flatness)."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers.objective.spectrum import measure_spectral_flatness
        steady = _steady(signal, sr)
        rms = _rms_db(steady)
        flatness = measure_spectral_flatness(steady, sr)
        return {"rms_db": rms, "spectral_flatness": flatness,
                "detail": f"RMS={rms:.1f}dB flatness={flatness:.3f}"}

    def score(self, metrics: dict) -> int:
        return 8  # Flatness diff is group-level


class TransientAtomicAnalyzer(BaseAnalyzer):
    """Analyze transient crest factor for a single filter."""

    CREST_TARGETS = {
        "SVF": {"min": 4.0, "good": 6.0, "world": 8.0},
        "Ladder": {"min": 5.0, "good": 8.0, "world": 10.0},
        "K35": {"min": 3.0, "good": 4.5, "world": 6.0},
    }

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        # Use attack window (first 120ms after skip)
        attack = signal[:int(sr * 0.12)] if len(signal) > sr * 0.12 else signal
        peak = float(np.max(np.abs(attack)))
        rms_val = float(np.sqrt(np.mean(attack**2)))
        crest = 20 * np.log10(peak / max(rms_val, 1e-30)) if rms_val > 1e-10 else 0
        filter_name = ctx.get("filter_name", "SVF")
        t = self.CREST_TARGETS.get(filter_name, self.CREST_TARGETS["SVF"])
        level = "W" if crest >= t["world"] else "G" if crest >= t["good"] else "P" if crest >= t["min"] else "F"
        return {"crest_factor_db": crest, "peak": peak, "rms": rms_val,
                "level": level, "target_min": t["min"], "target_good": t["good"], "target_world": t["world"],
                "detail": f"Crest={crest:.1f}dB [{level}] (min={t['min']} good={t['good']})"}

    def score(self, metrics: dict) -> int:
        # The type's targets, as the group (filters_v2, 16-Transient) judges.
        c = metrics.get("crest_factor_db", 0)
        return (10 if c >= metrics["target_world"] else 9 if c >= metrics["target_good"]
                else 8 if c >= metrics["target_min"] else 5)


def _swept(signal: np.ndarray, sr: int, beside_s: float | None = None) -> dict:
    """A sine under a moving control: its sharpest bend against its own, and how far its level went.

    The click detector looks for a step of 50 times the usual one. In a sine of
    261 Hz that is a jump of about its whole height, so every one of these
    tests found 0 clicks whatever the filter did. A jump of a hundredth bends
    the sine eight times as sharply as it bends by itself.
    """
    from ..analyzers.objective import level_swing_db, swept_without_step
    swept = swept_without_step(signal, sr, beside_s=beside_s)
    swing = level_swing_db(signal, sr)
    return {"worst_bend": swept["worst"], "bend_at_s": swept["at_s"], "swing_db": swing,
            "detail": f"sharpest bend {swept['worst']:.2f} times the sine's own (at {swept['at_s']:.2f} s), level swings by {swing:.1f} dB"}


class ZipperAtomicAnalyzer(BaseAnalyzer):
    """The cutoff in 80 steps under a held sine: no step of it is in the sound."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        # The level falls by 6 dB on the way, and where it is low the floor of an interface loop bends the sine more:
        # against the middle of the whole recording that read 1.84 (8) over the loop, beside 1.02 in the engine.
        return _swept(signal, sr, beside_s=0.05)

    def score(self, metrics: dict) -> int:
        from ..analyzers.objective import step_score
        # A level that stands still says the cutoff never moved: nothing was tested.
        return step_score(metrics.get("worst_bend", float("inf"))) if metrics.get("swing_db", 0.0) >= 1.0 else 0


class GainMatchAtomicAnalyzer(BaseAnalyzer):
    """Analyze gain level for a single filter."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        steady = _steady(signal, sr)
        rms = _rms_db(steady)
        return {"rms_db": rms, "detail": f"RMS={rms:.1f}dB"}

    def score(self, metrics: dict) -> int:
        return 8  # Spread is group-level


class StereoAtomicAnalyzer(BaseAnalyzer):
    """Analyze stereo width from a stereo recording (needs left+right)."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        # Signal is mono sum by default. For stereo we need left/right from ctx.
        left = ctx.get("left", signal)
        right = ctx.get("right", signal)
        n = min(len(left), len(right))
        skip = int(n * 0.3)
        left = left[skip:n].astype(np.float32)
        right = right[skip:n].astype(np.float32)
        if n - skip < 128:
            return {"corr": 0, "width": 0, "side_db": -120, "decorrelation": 0,
                    "detail": "too short"}
        corr = float(np.corrcoef(left, right)[0, 1])
        corr = float(np.nan_to_num(corr, nan=0.0))
        mid = (left + right) * 0.5
        side = (left - right) * 0.5
        mid_rms = float(np.sqrt(np.mean(mid**2) + 1e-30))
        side_rms = float(np.sqrt(np.mean(side**2) + 1e-30))
        width = side_rms / max(mid_rms, 1e-30)
        side_db = float(20 * np.log10(side_rms / max(mid_rms, 1e-30) + 1e-30))
        decorrelation = max(0.0, 1.0 - abs(corr))
        return {"corr": corr, "width": float(width), "side_db": side_db,
                "decorrelation": float(decorrelation),
                "detail": f"corr={corr:.3f} width={width:.3f} side={side_db:.1f}dB"}

    def score(self, metrics: dict) -> int:
        w = metrics.get("width", 0)
        corr = metrics.get("corr", 1.0)
        # corr > 0.999 = effectively mono → score 5 with label
        if corr > 0.999 and w < 0.005:
            return 5  # mono by design
        return 9 if w > 0.3 else 8 if w > 0.01 else 5


class CutModAtomicAnalyzer(BaseAnalyzer):
    """Analyze cutoff modulation quality."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        swept = _swept(signal, sr)
        rms = _rms_db(_steady(signal, sr))
        return {**swept, "rms_db": rms, "detail": f"{swept['detail']}, RMS={rms:.1f}dB"}

    def score(self, metrics: dict) -> int:
        from ..analyzers.objective import step_score
        if metrics.get("rms_db", -200.0) <= -30 or metrics.get("swing_db", 0.0) < 1.0:
            return 0  # silent, or the LFO never reached the cutoff
        return step_score(metrics.get("worst_bend", float("inf")))


class NoiseFloorAtomicAnalyzer(BaseAnalyzer):
    """Analyze noise floor for a single filter."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers.objective import measure_noise_floor
        nf = measure_noise_floor(signal, sr)
        nf_db = max(nf["noise_floor_db"], -140)
        is_digital = nf_db <= -120
        label = "f64 precision limit (digital-only)" if is_digital else f"NF={nf_db:.1f}dB"
        return {"noise_floor_db": nf_db, "is_digital": is_digital, "detail": label}

    def score(self, metrics: dict) -> int:
        if metrics.get("is_digital"):
            return 7  # digital: informational only
        nf = metrics.get("noise_floor_db", 0)
        return 8 if nf < -90 else 5


class JitterAtomicAnalyzer(BaseAnalyzer):
    """Analyze timing jitter for a single filter."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers.objective import measure_jitter
        steady = _steady(signal, sr, skip_pct=0.5)
        j = measure_jitter(steady, sr, 1000)
        jitter = j.get("jitter_us", 0)
        return {"jitter_us": jitter, "detail": f"Jitter={jitter:.1f}us"}

    def score(self, metrics: dict) -> int:
        j = metrics.get("jitter_us", 999)
        return 8 if j < 50 else 5


class DynRangeAtomicAnalyzer(BaseAnalyzer):
    """Analyze dynamic range for a single filter."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers.objective import measure_dynamic_range
        dr = measure_dynamic_range(signal, sr)
        dr_db = min(dr["dynamic_range_db"], 144)
        is_digital = dr_db >= 140
        label = "f64 precision limit (digital-only)" if is_digital else f"DR={dr_db:.1f}dB"
        return {"dynamic_range_db": dr_db, "is_digital": is_digital, "detail": label}

    def score(self, metrics: dict) -> int:
        if metrics.get("is_digital"):
            return 7  # digital: informational only
        return 8


class AliasingAtomicAnalyzer(BaseAnalyzer):
    """Analyze aliasing rejection for a single filter."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers.objective import measure_aliasing
        steady = _steady(signal, sr)
        al = measure_aliasing(steady, sr, 1047.0)
        return {"rejection_db": al["rejection_db"],
                "detail": f"Rejection={al['rejection_db']:.1f}dB"}

    def score(self, metrics: dict) -> int:
        r = metrics.get("rejection_db", 0)
        return 9 if r > 80 else 8 if r > 60 else 5


class SmoothnessAtomicAnalyzer(BaseAnalyzer):
    """A control swept under a held sine: no steps, and how much the level varies."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        # Drive and resonance change the waveform on the way: a window is held against its neighbours.
        swept = _swept(signal, sr, beside_s=0.05)
        steady = _steady(signal, sr)
        chunks = np.array_split(steady, 10)
        rms_chunks = [_rms_db(c) for c in chunks if len(c) > 100]
        spread = (max(rms_chunks) - min(rms_chunks)) if rms_chunks else 0
        return {**swept, "rms_spread_db": spread, "detail": f"{swept['detail']}, var={spread:.1f}dB"}

    def score(self, metrics: dict) -> int:
        from ..analyzers.objective import step_score
        v = metrics.get("rms_spread_db", 99)
        return min(step_score(metrics.get("worst_bend", float("inf"))), 10 if v < 1 else 9 if v < 2 else 8 if v < 4 else 5)


class BassRetainAtomicAnalyzer(BaseAnalyzer):
    """Analyze bass retention for a single condition."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers.objective import measure_band_rms
        steady = _steady(signal, sr)
        bass = measure_band_rms(steady, sr, 30, 200)
        is_ref = ctx.get("is_reference", False)
        return {"bass_band_db": bass, "is_reference": is_ref,
                "detail": f"Bass={bass:.1f}dB" + (" (reference)" if is_ref else "")}

    def score(self, metrics: dict) -> int:
        if metrics.get("is_reference"):
            return 8
        d = metrics.get("bass_loss_db", -99)
        return 9 if d >= -1.5 else 8 if d >= -3 else 5


class ResoBeautyAtomicAnalyzer(BaseAnalyzer):
    """Analyze resonance beauty (harshness vs warmth)."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers.objective import measure_band_rms
        steady = _steady(signal, sr)
        total = _rms_db(steady)
        harsh = measure_band_rms(steady, sr, 4000, 10000) - total
        bass = measure_band_rms(steady, sr, 40, 200) - total
        return {"harsh_db": harsh, "bass_db": bass, "rms_db": total,
                "detail": f"harsh={harsh:+.1f}dB bass={bass:+.1f}dB"}

    def score(self, metrics: dict) -> int:
        h = metrics.get("harsh_db", 99)
        return 9 if h < -3 else 8 if h < 3 else 5


class ChordStabAtomicAnalyzer(BaseAnalyzer):
    """The tilt a filter gives a chord against its design's (chord_balance.py),
    for the UR22 and UI copies: ctx carries the take of the open chord."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from .chord_balance import judge
        open_take = ctx.get("open")
        filter_name = ctx.get("filter_name", "SVF")
        if open_take is None:
            return {"filter_name": filter_name, "detail": "no take of the open chord to compare with"}
        j = judge(_steady(signal, sr), _steady(open_take, sr), sr, filter_name, 3000.0, 0.3)
        return {**j, "filter_name": filter_name,
                "detail": f"tilt {j['tilt_db']:+.2f} dB, design {j['model_tilt_db']:+.2f} dB, off {j['off_db']:+.2f} dB"}

    def score(self, metrics: dict) -> int:
        from .chord_balance import score
        if "off_db" not in metrics:
            return 3
        return score(metrics["off_db"])


class SweetSpotAtomicAnalyzer(BaseAnalyzer):
    """Analyze sweet spot for a single parameter combination."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers.objective import measure_band_rms
        steady = _steady(signal, sr)
        rms = _rms_db(steady)
        harsh = measure_band_rms(steady, sr, 2000, 6000) - rms if rms > at_voice_level(-50) else 99
        sweet = rms > at_voice_level(-40) and rms < at_voice_level(-2) and harsh < 6
        return {"rms_db": rms, "harsh_db": harsh, "sweet": sweet,
                "detail": f"RMS={rms:.1f}dB harsh={harsh:+.1f}dB {'OK' if sweet else 'FAIL'}"}

    def score(self, metrics: dict) -> int:
        return 9 if metrics.get("sweet") else 5


class TopoMorphAtomicAnalyzer(BaseAnalyzer):
    """Analyze topology morph (loudness per topology)."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        steady = _steady(signal, sr)
        rms = _rms_db(steady)
        return {"rms_db": rms, "detail": f"RMS={rms:.1f}dB"}

    def score(self, metrics: dict) -> int:
        return 8  # Spread is group-level


class VocalQualAtomicAnalyzer(BaseAnalyzer):
    """Analyze vocal quality (spectral peaks + prominence)."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers.objective import find_spectral_peaks
        steady = _steady(signal, sr)
        peaks = find_spectral_peaks(steady, sr, min_height_dB=at_voice_level(-40), min_distance_hz=150)
        n_peaks = len(peaks)
        if n_peaks >= 2:
            sorted_peaks = sorted(peaks, key=lambda p: p[1], reverse=True)
            top_amp = sorted_peaks[0][1]
            valley_amps = [p[1] for p in sorted_peaks[max(1, n_peaks // 2):]]
            valley = np.median(valley_amps) if valley_amps else top_amp - 3
            prom = top_amp - valley
        elif n_peaks == 1:
            prom = 3.0
        else:
            prom = 0.0
        top_freq = peaks[0][0] if peaks else 0
        return {"peak_count": n_peaks, "prominence_db": prom,
                "detail": f"{n_peaks} peaks prom={prom:.1f}dB" + (f" top@{top_freq:.0f}Hz" if peaks else "")}

    def score(self, metrics: dict) -> int:
        p = metrics.get("peak_count", 0)
        pr = metrics.get("prominence_db", 0)
        return 9 if p >= 3 and pr > 5 else 8 if p >= 2 else 5


class PerformanceAtomicAnalyzer(BaseAnalyzer):
    """Analyze performance under polyphonic load."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers.objective import audio_health_check, hf_bursts
        steady = _steady(signal, sr)
        h = audio_health_check(signal, sr, "perf")
        rms = _rms_db(steady)
        # A chord of sines, the highest at 784 Hz: above 2 kHz there is nothing
        # but what a jump or a step of the cutoff puts there. The step detector
        # sees neither; above 6 kHz a cutoff in steps is 70 dB under the chord.
        clicks = len(hf_bursts(signal, sr, hp_hz=2000.0))
        min_rms = ctx.get("min_rms", -40)
        ok = h["healthy"] and rms > min_rms and clicks < 3
        return {"rms_db": rms, "peak": h["clipping"]["peak"], "click_count": clicks,
                "healthy": h["healthy"], "perf_ok": ok,
                "detail": f"RMS={rms:.1f}dB peak={h['clipping']['peak']:.3f} clicks={clicks}"}

    def score(self, metrics: dict) -> int:
        # A click is a click: one of them and it is no 9 any more.
        return 3 if not metrics.get("perf_ok") else 10 if metrics.get("click_count") == 0 else 8


class VoiceCharAtomicAnalyzer(BaseAnalyzer):
    """Analyze voice character (spectral richness)."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        import librosa
        steady = _steady(signal, sr)
        rms = _rms_db(steady)
        cent = librosa.feature.spectral_centroid(y=steady, sr=sr)[0]
        cent_cv = float(np.std(cent) / max(1, np.mean(cent)))
        flatness = librosa.feature.spectral_flatness(y=steady)[0]
        avg_flatness = float(np.mean(flatness))
        bw = librosa.feature.spectral_bandwidth(y=steady, sr=sr)[0]
        avg_bw = float(np.mean(bw))
        return {"spectral_bandwidth_hz": avg_bw, "centroid_cv": cent_cv,
                "spectral_flatness": avg_flatness, "rms_db": rms,
                "detail": f"bw={avg_bw:.0f}Hz cv={cent_cv:.4f} flat={avg_flatness:.3f}"}

    def score(self, metrics: dict) -> int:
        bw = metrics.get("spectral_bandwidth_hz", 0)
        cv = metrics.get("centroid_cv", 0)
        flat = metrics.get("spectral_flatness", 1)
        rms = metrics.get("rms_db", -200)
        if rms < -20:
            return 3
        if bw > 2000 and cv > 0.01 and flat < 0.5:
            return 10
        if bw > 1000 and cv > 0.005 and flat < 0.5:
            return 9
        if bw > 500 and cv > 0.005 and flat < 0.5:
            return 8
        return 5


# ══════════════════════════════════════════════════════════════
# ANALYZER_MAP — maps group/recording names to analyzer instances
# ══════════════════════════════════════════════════════════════

# Atomic analyzers (per-recording)
ATOMIC_ANALYZERS = {
    "1-Dispatch": DispatchAtomicAnalyzer(),
    "2-Slope": SlopeAtomicAnalyzer(),
    "3-SelfOsc": SelfOscAtomicAnalyzer(),
    "9-CutoffAcc": CutoffAccAtomicAnalyzer(),
    "10-CombPitch": CombPitchAtomicAnalyzer(),
    "11-Formant": FormantAtomicAnalyzer(),
    "12-Stability": StabilityAtomicAnalyzer(),
    "15-DualRouting": DualRoutingAtomicAnalyzer(),
    "4-ResoChar": ResoCharAtomicAnalyzer(),
    "5-BassComp": BassCompAtomicAnalyzer(),
    "6-Drive": DriveAtomicAnalyzer(),
    "7-Morph": MorphAtomicAnalyzer(),
    "8-KeyTrack": KeyTrackAtomicAnalyzer(),
    "13-VowelMorph": VowelMorphAtomicAnalyzer(),
    "14-CombChar": CombCharAtomicAnalyzer(),
    "16-Transient": TransientAtomicAnalyzer(),
    "17-Zipper": ZipperAtomicAnalyzer(),
    "18-GainMatch": GainMatchAtomicAnalyzer(),
    "19-Stereo": StereoAtomicAnalyzer(),
    "20-CutMod": CutModAtomicAnalyzer(),
    "22-NoiseFloor": NoiseFloorAtomicAnalyzer(),
    "23-Jitter": JitterAtomicAnalyzer(),
    "24-DynRange": DynRangeAtomicAnalyzer(),
    "25-Aliasing": AliasingAtomicAnalyzer(),
    "P1-Smoothness": SmoothnessAtomicAnalyzer(),
    "P2-BassRetain": BassRetainAtomicAnalyzer(),
    "P3-ResoBeauty": ResoBeautyAtomicAnalyzer(),
    "P4-ChordStab": ChordStabAtomicAnalyzer(),
    "P5-SweetSpot": SweetSpotAtomicAnalyzer(),
    "P6-TopoMorph": TopoMorphAtomicAnalyzer(),
    "P7-VoiceChar": VoiceCharAtomicAnalyzer(),
    "P8-VocalQual": VocalQualAtomicAnalyzer(),
    "21-Performance": PerformanceAtomicAnalyzer(),
}


def get_analyzer_for_group(group_name: str) -> BaseAnalyzer | None:
    """Get the analyzer for a test group."""
    return ATOMIC_ANALYZERS.get(group_name)


def analyze_recording(rec_name: str, signal: np.ndarray, sr: int, group: str, **ctx) -> dict:
    """Analyze a recording using the appropriate analyzer for its group.

    Returns metrics dict with 'score' and 'detail' keys.
    """
    analyzer = get_analyzer_for_group(group)
    if analyzer is None:
        rms = _rms_db(signal)
        return {"rms_db": rms, "score": 8 if rms > -60 else 3,
                "detail": f"RMS={rms:.1f}dB (no analyzer for {group})"}
    ctx.setdefault("recording_name", rec_name)
    return analyzer.analyze_and_score(signal, sr, **ctx)
