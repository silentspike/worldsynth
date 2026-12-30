"""OSC Analyzer classes — one per test group, reusable for INT/UR22/UI paths.

Each analyzer has:
  analyze(signal, sr, **ctx) -> dict   # Returns metrics + detail string
  score(metrics) -> int                # Returns score 0-10

OSC_ATOMIC_ANALYZERS maps group IDs (O1-O28) to analyzer instances.
"""
import numpy as np
from abc import ABC, abstractmethod

from ..core.levels import at_voice_gain, at_voice_level


def is_finite(health: dict) -> bool:
    """Whether a health check found only numbers. `audio_health_check` keeps
    that under "finite"; the suites read "is_finite" at the top, which is not
    there, and took every recording for finite."""
    return bool(health.get("finite", {}).get("is_finite", health.get("is_finite", True)))


def is_clipped(health: dict) -> bool:
    """Whether a health check found clipping (kept under "clipping", not at the top)."""
    return bool(health.get("clipping", {}).get("clipped", health.get("clipped", False)))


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


# ── Helpers ──────────────────────────────────────────────────────────

def _rms_db(signal: np.ndarray) -> float:
    r = float(np.sqrt(np.mean(np.square(signal)) + 1e-30))
    return 20 * np.log10(r) if r > 1e-20 else -200.0


def _steady(signal: np.ndarray, sr: int, skip_pct: float = 0.3) -> np.ndarray:
    skip = int(len(signal) * skip_pct)
    return signal[skip:]


def _next_pow2(n: int) -> int:
    return 1 if n <= 1 else 1 << (n - 1).bit_length()


def _parabolic_peak(log_mag: np.ndarray, idx: int) -> float:
    if idx <= 0 or idx >= len(log_mag) - 1:
        return float(idx)
    left = log_mag[idx - 1]
    center = log_mag[idx]
    right = log_mag[idx + 1]
    denom = left - (2.0 * center) + right
    if abs(float(denom)) < 1e-20:
        return float(idx)
    return float(idx) + (0.5 * float(left - right) / float(denom))


def _track_pitch_range(signal: np.ndarray, sr: int, expected_hz: float) -> dict:
    """Track fundamental drift via windowed FFT around the expected pitch.

    `librosa.pyin` is fine for steady-note mean F0, but it can collapse to
    near-zero drift on low monophonic saws. O4 needs actual drift range over
    time, so we estimate a frequency trajectory directly in a narrow band
    around the expected fundamental and then measure its cents range.
    """
    if signal.ndim == 2:
        signal = signal[:, 0]
    if len(signal) < 2048 or expected_hz <= 0:
        return {"mean_f0": 0.0, "drift_range_cents": 0.0, "voicing_pct": 0.0}

    min_window_s = 0.15
    min_cycles = 8.0
    win = _next_pow2(int(max(sr * min_window_s, sr * min_cycles / expected_hz)))
    win = max(4096, min(32768, win))
    hop = max(512, win // 8)
    lo = max(1, int(expected_hz * 0.75 * win / sr))
    hi = min((win // 2) - 1, int(expected_hz * 1.25 * win / sr))
    if hi <= lo:
        return {"mean_f0": 0.0, "drift_range_cents": 0.0, "voicing_pct": 0.0}

    window = np.hanning(win).astype(np.float64)
    freqs: list[float] = []
    total_frames = 0

    for start in range(0, len(signal) - win + 1, hop):
        total_frames += 1
        seg = signal[start:start + win].astype(np.float64)
        if float(np.max(np.abs(seg))) < 1e-6:
            continue
        spec = np.abs(np.fft.rfft(seg * window))
        band = spec[lo:hi + 1]
        if band.size == 0:
            continue
        peak_idx = lo + int(np.argmax(band))
        fine_idx = _parabolic_peak(np.log(spec + 1e-30), peak_idx)
        freqs.append(fine_idx * sr / win)

    if len(freqs) < 3:
        return {"mean_f0": 0.0, "drift_range_cents": 0.0, "voicing_pct": 0.0}

    freq_track = np.asarray(freqs, dtype=np.float64)
    mean_f0 = float(np.median(freq_track))
    cents_track = 1200.0 * np.log2(freq_track / mean_f0)
    drift_range = float(np.max(cents_track) - np.min(cents_track))
    voicing_pct = float(len(freqs) / max(1, total_frames) * 100.0)

    return {
        "mean_f0": mean_f0,
        "drift_range_cents": drift_range,
        "voicing_pct": voicing_pct,
    }


def _filtered_click_summary(
    signal: np.ndarray,
    sr: int,
    *,
    ignore_onset_only: bool = False,
    allow_periodic_spikes: bool = False,
    expected_freq: float = 0.0,
) -> dict:
    from ..analyzers.objective import detect_clicks

    result = detect_clicks(signal, sr)
    clicks = result.get("clicks", [])
    onset_clicks = [c for c in clicks if c.get("type") == "onset_unexpected"]
    hard_clicks = [c for c in clicks if c.get("type") != "onset_unexpected"]

    if ignore_onset_only:
        hard_clicks = [c for c in hard_clicks if c.get("type") != "onset_unexpected"]

    onset_only = int(len(onset_clicks))
    periodic_count = 0
    if allow_periodic_spikes:
        delta_clicks = [c for c in hard_clicks if c.get("type") == "delta_spike"]
        if len(delta_clicks) >= 4:
            samples = np.array([int(c["sample"]) for c in delta_clicks], dtype=np.int64)
            diffs = np.diff(samples)
            if diffs.size:
                if expected_freq > 1e-3:
                    # Spikes on the grid of the note's period are the wave's
                    # own edges, however many periods apart: a sweep moves
                    # their size across the detector's threshold and leaves
                    # gaps in the train. Counted against a median spacing and
                    # at most 4.5 periods apart, the folded saw of O30 gave
                    # eight "clicks" exactly on its period (#545). A click of
                    # a step lies at any phase.
                    # A spike is an edge of the wave when another spike lies a
                    # whole number of periods from it: a saw has one edge a
                    # period, a square two half a period apart, a pulse two at
                    # its width. Gaps of many periods are edges seen now and
                    # then (#545); a click has no partner on its grid.
                    expected_period = sr / expected_freq
                    periodic_mask = np.zeros(len(delta_clicks), dtype=bool)
                    periodic_mask[0] = True
                    at = samples.astype(np.float64)
                    for i in range(1, len(at)):
                        span = np.abs(at - at[i])
                        whole = np.rint(span / expected_period)
                        partner = (whole >= 1) & (np.abs(span - expected_period * whole) <= 3.0 + 0.002 * span)
                        periodic_mask[i] = bool(partner.any())
                else:
                    median_diff = float(np.median(diffs))
                    tolerance = max(3.0, median_diff * 0.08)
                    multiples = np.clip(np.rint(diffs / max(median_diff, 1.0)), 1.0, 4.0)
                    periodic_ok = np.abs(diffs - median_diff * multiples) <= (tolerance * multiples)
                    periodic_mask = np.zeros(len(delta_clicks), dtype=bool)
                    periodic_mask[0] = True
                    periodic_mask[1:] = periodic_ok
                    if len(delta_clicks) >= 8 and float(np.mean(periodic_mask.astype(np.float64))) >= 0.9:
                        # A nearly fully periodic spike train on saw/square note-on
                        # should not leave a single startup outlier behind. (Against
                        # the note's grid above an outlier is told apart exactly; this
                        # would swallow a click among ten edges.)
                        periodic_mask[:] = True
                periodic_count = int(np.sum(periodic_mask))
                periodic_times = np.array(
                    [float(c["time_s"]) for c, keep in zip(delta_clicks, periodic_mask) if keep],
                    dtype=np.float64,
                )
                hard_clicks = [
                    c for c, keep in zip(delta_clicks, ~periodic_mask) if keep
                ] + [c for c in hard_clicks if c.get("type") != "delta_spike"]
                if periodic_times.size and onset_clicks:
                    onset_clicks = [
                        c for c in onset_clicks
                        if np.all(np.abs(periodic_times - float(c["time_s"])) > 0.012)
                    ]
                    onset_only = int(len(onset_clicks))

    return {
        "click_count": int(len(hard_clicks)),
        "onset_only_count": int(onset_only),
        "periodic_count": int(periodic_count),
    }


def _harmonic_fingerprint(signal: np.ndarray, sr: int, expected_freq: float) -> dict:
    if signal.ndim == 2:
        signal = signal[:, 0]
    steady = _steady(signal, sr)
    if expected_freq <= 1e-3 or len(steady) < 2048:
        return {"odd_even_db": 0.0, "h2_h1_db": 0.0, "h3_h1_db": 0.0}

    # Each harmonic at its own frequency, k times the fundamental as found
    # in the take, under a Kaiser window. The largest FFT bin within two of
    # it, under a Hann window, lost up to 1.4 dB where a harmonic fell
    # between two bins: a saw exact to 0.001 dB read its second harmonic
    # 1.04 dB low (#120, 2026-11-26).
    from ..analyzers.objective.harmonics import KAISER_BETA, between_harmonics
    x = steady.astype(np.float64)
    window = np.kaiser(len(x), KAISER_BETA)
    t = np.arange(len(x)) / sr
    try:
        f0 = float(between_harmonics(x, sr, expected_freq)["f0_hz"])
    except ValueError:
        # Silent in the band: nothing to refine the note by.
        f0 = float(expected_freq)

    def _harm_amp(harmonic: int) -> float:
        target = f0 * harmonic
        if target >= sr * 0.5:
            return 0.0
        return float(np.abs(np.sum(x * window * np.exp(-2j * np.pi * target * t))) * 2.0 / np.sum(window))

    harmonics = [_harm_amp(i) for i in range(1, 9)]
    h1 = harmonics[0] if harmonics else 0.0
    odd = float(sum(harmonics[0::2]))
    even = float(sum(harmonics[1::2]))
    return {
        "odd_even_db": float(20.0 * np.log10((odd + 1e-30) / (even + 1e-30))),
        "h2_h1_db": float(20.0 * np.log10(((harmonics[1] if len(harmonics) > 1 else 0.0) + 1e-30) / (h1 + 1e-30))),
        "h3_h1_db": float(20.0 * np.log10(((harmonics[2] if len(harmonics) > 2 else 0.0) + 1e-30) / (h1 + 1e-30))),
    }


# ── LUFS Helpers (EBU R128 / ITU-R BS.1770-4) ───────────────────────

def _k_weight(signal: np.ndarray, sr: int) -> np.ndarray:
    """K-Weighting filter (ITU-R BS.1770-4): pre-filter (high shelf) + RLB.

    Published digital coefficients for common sample rates.
    """
    from scipy.signal import lfilter

    # ITU-R BS.1770-4 digital coefficients per sample rate
    _COEFFS = {
        44100: {
            "b1": [1.5308412300503478, -2.6509799951547297, 1.1690790799215869],
            "a1": [1.0, -1.6636551132560204, 0.7125954280732254],
            "b2": [1.0, -2.0, 1.0],
            "a2": [1.0, -1.9891696736297957, 0.9891990357870394],
        },
        48000: {
            "b1": [1.53512485958697, -2.69169618940638, 1.19839281085285],
            "a1": [1.0, -1.69065929318241, 0.73248077421585],
            "b2": [1.0, -2.0, 1.0],
            "a2": [1.0, -1.99004745483398, 0.99007225036621],
        },
        96000: {
            "b1": [1.0195588929909586, -1.9690424537498384, 0.9506655868750859],
            "a1": [1.0, -1.9690424537498384, 0.9702244798660445],
            "b2": [1.0, -2.0, 1.0],
            "a2": [1.0, -1.9950068532287808, 0.9950131068828028],
        },
    }

    coeffs = _COEFFS.get(sr)
    if coeffs is None:
        # Approximate: use nearest available rate
        nearest = min(_COEFFS.keys(), key=lambda r: abs(r - sr))
        coeffs = _COEFFS[nearest]

    y = lfilter(coeffs["b1"], coeffs["a1"], signal)
    y = lfilter(coeffs["b2"], coeffs["a2"], y)
    return y.astype(np.float64)


def _lufs_momentary(signal: np.ndarray, sr: int, window_ms: float = 400) -> float:
    """EBU R128 Momentary Loudness (400ms sliding window, max)."""
    weighted = _k_weight(signal, sr)
    window_samples = int(sr * window_ms / 1000)
    if len(weighted) < window_samples:
        ms = float(np.mean(np.square(weighted)))
        return -0.691 + 10 * np.log10(ms + 1e-30)

    # Sliding window mean-square, take max
    cumsum = np.cumsum(np.square(weighted))
    cumsum = np.insert(cumsum, 0, 0)
    window_ms_vals = (cumsum[window_samples:] - cumsum[:-window_samples]) / window_samples
    max_ms = float(np.max(window_ms_vals))
    return -0.691 + 10 * np.log10(max_ms + 1e-30)


def _lufs_short(signal: np.ndarray, sr: int, window_s: float = 3.0) -> float:
    """EBU R128 Short-term Loudness (3s window, max)."""
    weighted = _k_weight(signal, sr)
    window_samples = int(sr * window_s)
    if len(weighted) < window_samples:
        ms = float(np.mean(np.square(weighted)))
        return -0.691 + 10 * np.log10(ms + 1e-30)

    cumsum = np.cumsum(np.square(weighted))
    cumsum = np.insert(cumsum, 0, 0)
    window_ms_vals = (cumsum[window_samples:] - cumsum[:-window_samples]) / window_samples
    max_ms = float(np.max(window_ms_vals))
    return -0.691 + 10 * np.log10(max_ms + 1e-30)


def _true_peak(signal: np.ndarray, sr: int, oversample: int = 4) -> float:
    """EBU R128 True Peak (oversampled peak in dBTP)."""
    from scipy.signal import resample_poly
    upsampled = resample_poly(signal, oversample, 1)
    peak = float(np.max(np.abs(upsampled)))
    return 20 * np.log10(peak + 1e-30)


# ══════════════════════════════════════════════════════════════
# Gruppe 1: Basis-Qualität (7 Analyzer)
# ══════════════════════════════════════════════════════════════

class OscPitchAnalyzer(BaseAnalyzer):
    """Analyze pitch accuracy of an oscillator recording."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers.objective import fundamental_hz
        steady = _steady(signal, sr, skip_pct=float(ctx.get("steady_skip_pct", 0.3)))
        expected = ctx.get("expected_hz", 440)
        # The partial near the expected pitch, to a fraction of a cent. It was
        # pyin (tenths of a semitone) or a second estimate, whichever lay
        # closer to the target (#538, A5).
        found = fundamental_hz(steady, sr, expected) if expected > 0 else {"hz": 0.0, "share_db": -200.0}
        measured = found["hz"]
        if measured > 0:
            cents = abs(float(1200.0 * np.log2(measured / expected)))
            detail = f"f0={measured:.3f}Hz err={cents:.2f}¢ (exp {expected:.2f}Hz)"
        else:
            cents = 999.0
            detail = f"no partial within a quarter of {expected:.1f}Hz ({found['share_db']:.0f}dB)"
        return {"measured_hz": float(measured), "cents_error": float(cents),
                "expected_hz": float(expected), "detail": detail}

    def score(self, metrics: dict) -> int:
        # As the catalog (O1-Pitch): the engine is within 0.01 cents (#538, A5).
        c = metrics.get("cents_error", 999)
        if c < 0.1:
            return 10
        return 9 if c < 0.5 else 8 if c < 1 else 5 if c < 5 else 3


class OscTHDAnalyzer(BaseAnalyzer):
    """Analyze THD (Total Harmonic Distortion) of an oscillator."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers.objective import measure_thd
        steady = _steady(signal, sr)
        freq = ctx.get("expected_freq", 440)
        result = measure_thd(steady, sr, freq)
        thd_pct = result.get("thd_pct", 100)
        thd_db = result.get("thd_db", 0)
        return {"thd_pct": float(thd_pct), "thd_db": float(thd_db),
                "detail": f"THD={thd_pct:.4f}% ({thd_db:.1f}dB)"}

    def score(self, metrics: dict) -> int:
        t = metrics.get("thd_pct", 100)
        return 9 if t < 0.005 else 8 if t < 0.5 else 5 if t < 5 else 3


class OscAliasingAnalyzer(BaseAnalyzer):
    """Analyze aliasing rejection of an oscillator."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers.objective import measure_aliasing
        steady = _steady(signal, sr)
        freq = ctx.get("expected_freq", 2093.0)  # C7 default
        budget = ctx.get("budget_db", 65)  # default High tier
        al = measure_aliasing(steady, sr, freq)
        rejection = al.get("rejection_db", 0)
        within = rejection >= budget
        return {"rejection_db": float(rejection), "budget_db": float(budget),
                "within_budget": within,
                "detail": f"Rejection={rejection:.1f}dB (budget {budget:.0f}dB) {'OK' if within else 'OVER'}"}

    def score(self, metrics: dict) -> int:
        r = metrics.get("rejection_db", 0)
        return 9 if r > 65 else 8 if r > 40 else 5 if r > 20 else 3


class OscRateAnalyzer(OscAliasingAnalyzer):
    """O27: the aliasing within budget at each rate, and the same sound at each.

    Every harmonic below 16 kHz (the band 44.1 kHz carries with room to
    spare) is compared as an amplitude in dBFS, which does not depend on
    the rate: the largest difference.

    Internal: against the engine's take at 48 kHz, within RATE_PASS_DB.
    UR22: the loop's take minus the loop's response at its rate
    (ur22_response, measured in the same run) against the engine's take at
    the same rate, within RATE_UR22_PASS_DB. Its take at 48 kHz is no
    reference: the converters answer each rate differently. So over the
    loop this finds a take that is not what the engine sent; a synth that
    is itself louder at one rate is found by the internal path alone.
    Without a measured response the comparison is OFFEN (UR22), not judged.
    """

    # Derived, not measured plus a margin: what depends on the rate in this
    # path is the band-limited table (dsp/mip_tables.zig, each partial within
    # 0.05 dB of its series), so two rates differ by at most 2 x 0.05 dB; the
    # halfbands (pass band within 1.6e-9 dB) and the DC blocker (under 1e-5 dB
    # between rates) add nothing. The analyzer adds under 0.001 dB: 1 Hz a bin at
    # every rate (the same place of each harmonic, so the scalloping
    # cancels), the pitch's rounding 2e-4 dB, leakage and noise under
    # 1e-6 dB. Measured: 0.00063 dB at 44.1 kHz.
    RATE_PASS_DB = 0.1
    # Like O26 on the loop: the take, corrected by the loop's response,
    # is what the engine sent.
    RATE_UR22_PASS_DB = 0.1

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        out = super().analyze(signal, sr, **ctx)
        ref = ctx.get("ref_signal")
        ref_sr = int(ctx.get("ref_sr", 0) or 0)
        f0 = float(ctx.get("expected_freq", 0.0))
        loop = ctx.get("path") == "ur22"
        out["rate_bound_db"] = self.RATE_UR22_PASS_DB if loop else self.RATE_PASS_DB
        if ref is None or ref_sr <= 0:
            if not loop and ctx.get("rate_reference"):
                # The take at 48 kHz itself: the one the others compare with.
                out["rate_harmonic_diff_db"] = 0.0
                out["detail"] = out["detail"] + " (the reference take)"
                return out
            # A take to compare with that is missing is a failure with its
            # reason, never a pass: without the 48 kHz take the others came
            # out 0.0.
            out["rate_harmonic_diff_db"] = None
            out["rate_error"] = (f"no engine take at {sr} Hz to compare with" if loop
                                 else "the reference take at 48 kHz is missing")
            out["detail"] = out["detail"] + f" FEHLER: {out['rate_error']}, not compared"
            return out
        a = _harmonic_levels_db(signal, sr, f0, amplitude=True)
        b = _harmonic_levels_db(ref, ref_sr, f0, amplitude=True)
        m = min(len(a), len(b))
        if m == 0:
            out["rate_harmonic_diff_db"] = 99.0
            out["detail"] = out["detail"] + " (too short to compare)"
            return out
        what = "harmonics_vs_48k"
        if loop:
            from ..core.ur22_response import gain_at
            response = ctx.get("loop_response")
            gain = gain_at(response, f0 * np.arange(1, m + 1)) if response else np.full(m, np.nan)
            if np.isnan(gain).any():
                out["rate_harmonic_diff_db"] = None
                out["detail"] = out["detail"] + (
                    f" OFFEN (UR22): the loop's response at {sr} Hz "
                    f"{'not measured' if not response else 'not trusted at every harmonic'}")
                return out
            a = a[:m] - gain
            what = "harmonics_vs_engine_same_rate (loop response removed)"
        diff = np.abs(a[:m] - b[:m])
        worst = int(np.argmax(diff))
        out["rate_harmonic_diff_db"] = float(diff[worst])
        out["detail"] = out["detail"] + (
            f" {what}={diff[worst]:.4f}dB (bound {out['rate_bound_db']}, largest at harmonic {worst + 1}, "
            f"{m} harmonics below 16 kHz)")
        return out

    def score(self, metrics: dict) -> int:
        aliasing = super().score(metrics)
        if metrics.get("rate_error"):
            return 1
        diff = metrics.get("rate_harmonic_diff_db", 99.0)
        if diff is None:
            # Not compared (OFFEN): the aliasing alone, the detail says why.
            return aliasing
        if diff > metrics.get("rate_bound_db", self.RATE_PASS_DB):
            return min(aliasing, 5)
        return aliasing


class OscDCOffsetAnalyzer(BaseAnalyzer):
    """Analyze DC offset of an oscillator output."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        steady = _steady(signal, sr)
        dc = float(np.mean(steady))
        dc_db = 20 * np.log10(abs(dc) + 1e-30)
        return {"dc_offset": abs(dc), "dc_db": float(dc_db),
                "detail": f"DC={dc:.6f} ({dc_db:.1f}dB)"}

    def score(self, metrics: dict) -> int:
        dc = metrics.get("dc_offset", 1)
        # Ceilings on a DC offset: they move with the voice (#444), or they would be 9 dB easier.
        return 9 if dc < at_voice_gain(0.0005) else 8 if dc < at_voice_gain(0.005) else 5 if dc < at_voice_gain(0.01) else 3


# A step of one hundredth of the peak has to be red, and so has one wrong sample of that size. Half of it is the limit:
# at an unlucky phase either reads smaller than it is (0.83 %), and a held note alone reads up to 0.27 %
# (tests/test_off_course.py).
STEP_LIMIT = 0.005


def _step_in_held_note(sides: np.ndarray, sr: int, hz: float, beside: str = "", moved: bool = False,
                       stairs: float | None = None, capture: np.ndarray | None = None, how: str = "",
                       attack_s: float = 0.0) -> dict:
    """The largest step or spike in a held note that has edges of its own, as a share of its peak, and the score of it.

    `sides`: the take, left and right. Each is asked alone and the worse one counts: in their mean a fault on one of them
    is half as large. What cannot be read in such a take is named, and the take is not passed: it needs another measure.
    `capture`, for a copy over the loop of a note on stairs: the engine's own take. It is held to its stairs and the copy
    to it. `how`: "glides", the pitch moves under the note, "ends", it is let go in the take, or "begins", it is judged
    from its first sample on, with the attack it was given, `attack_s`; a copy of these is held to its capture too."""
    skip = 0 if how == "begins" else int(0.3 * sr)  # the attack fills the middle between the partials as a step does
    takes = [sides] if sides.ndim == 1 else list(sides.T)
    captures = [None] * len(takes) if capture is None else list(capture.T)
    found = [_step_on_one_side(take, sr, hz, beside, moved, stairs, own, how, skip, side, attack_s)
             for side, (take, own) in enumerate(zip(takes, captures, strict=True))]
    worst = int(np.argmax([one["step_share"] for one in found]))
    where = f" on the {('left', 'right')[worst]}" if len(takes) == 2 else ""
    share = found[worst]["step_share"]
    if not found[worst]["read"]:
        return {"step_score": 5, "step_detail": found[worst]["step_detail"] + where}
    return {"step_share": share, "step_score": 10 if share <= STEP_LIMIT else 8 if share <= 2 * STEP_LIMIT else 5,
            "step_detail": f"{found[worst]['step_detail']}{where} (limit {100 * STEP_LIMIT:g} %)"}


def _step_on_one_side(take: np.ndarray, sr: int, hz: float, beside: str, moved: bool, stairs: float | None,
                      capture: np.ndarray | None, how: str, skip: int, side: int, attack_s: float) -> dict:
    """`_step_in_held_note` of one channel, its attack, `skip` samples, not judged. `read`: the measure applies; if not, the share is infinite."""
    from ..analyzers.off_copy import off_copy
    from ..analyzers.off_course import off_course, off_stairs
    from ..analyzers.off_glide import off_beginning, off_ending, off_glide
    if (stairs or how) and not (beside or moved):
        own = (take if capture is None else capture)[skip:]
        found = (off_stairs(own, sr, hz, stairs) if stairs else
                 off_beginning(own, sr, hz, attack_s) if how == "begins" else {"glides": off_glide, "ends": off_ending}[how](own, sr, hz))
        share = found["worst"]
        at = f"{100 * share:.2f} % of the peak at {found['at_s'] + skip / sr:.3f} s"
        detail = (f"a sample {100 * share:.2f} % of the peak off its stair at {found['at_s'] + 0.3:.3f} s, {stairs:g} stairs" if stairs else
                  f"largest step on the glide {at}, the phase jumps by {found['jump']:.2f} samples at most" if how == "glides" else
                  f"largest step in the note and its {'attack' if how == 'begins' else 'release'} {at}" if np.isfinite(share) else
                  f"no attack that can be read from {found['at_s']:.3f} s on" if how == "begins" else
                  f"no release that can be read before the take is silent at {found['at_s'] + 0.3:.3f} s")
        if capture is not None:
            copy = off_copy(take, capture, sr, side, skip)
            short = (copy["from_s"] > (found["start_s"] if how == "begins" else 0.01)
                     or copy["to_s"] < (min(len(take), len(capture)) - skip) / sr - 0.02)
            share = float("inf") if short else max(share, copy["worst"])
            detail = (f"no verdict, the path of the loop does not fit, learn it again (analyzers/off_copy.py): the copy is "
                      f"off from beginning to end, {100 * copy['worst']:.2f} % of the peak" if copy["worst"] > STEP_LIMIT and not copy["fits"] and not copy["quiet"] else
                      f"no verdict, the copy can be read from {copy['from_s'] + skip / sr:.3f} to {copy['to_s'] + skip / sr:.3f} s only" if short else
                      f"no verdict, too quiet for the noise of the loop: the copy is {100 * copy['worst']:.2f} % of the peak off"
                      if copy["quiet"] and copy["worst"] > STEP_LIMIT else
                      f"the copy {100 * copy['worst']:.2f} % of the peak off its capture at {copy['at_s'] + skip / sr:.3f} s, "
                      f"in the capture {detail}")
        return {"read": True, "step_share": float(share), "step_detail": detail}
    found = off_course(take[skip:], sr, hz, beside, moved)
    if found["spike"] is None:
        step = "" if found["worst"] is None else f"largest step {100 * found['worst']:.2f} % of the peak, "
        return {"read": False, "step_share": float("inf"),
                "step_detail": f"{step}{'steps and spikes' if not step else 'spikes'} not applicable: {found['why']}"}
    return {"read": True, "step_share": float(max(found["worst"], found["spike"])),
            "step_detail": (f"largest step {100 * found['worst']:.2f} % of the peak at {found['at_s'] + 0.3:.3f} s, "
                            f"largest spike {100 * found['spike']:.2f} % at {found['spike_at_s'] + 0.3:.3f} s")}


class OscClickAnalyzer(BaseAnalyzer):
    """Analyze click-freedom of an oscillator recording."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        if ctx.get("held_hz"):
            found = _step_in_held_note(ctx.get("held_sides", signal), sr, ctx["held_hz"], *ctx.get("held_with", ()),
                                       stairs=ctx.get("held_stairs"), capture=ctx.get("held_capture"), how=ctx.get("held_how", ""),
                                       attack_s=ctx.get("held_attack_s", 0.0))
            return {**found, "detail": found["step_detail"]}
        windows = ctx.get("analysis_windows_s") or []
        if windows:
            filtered = {"click_count": 0, "onset_only_count": 0, "periodic_count": 0}
            for lo_s, hi_s in windows:
                lo = max(0, int(lo_s * sr))
                hi = min(len(signal), int(hi_s * sr))
                if hi <= lo:
                    continue
                sub = _filtered_click_summary(
                    signal[lo:hi],
                    sr,
                    ignore_onset_only=bool(ctx.get("ignore_onset_only")),
                    allow_periodic_spikes=bool(ctx.get("allow_periodic_spikes")),
                    expected_freq=float(ctx.get("expected_freq", 0.0)),
                )
                filtered["click_count"] += int(sub["click_count"])
                filtered["onset_only_count"] += int(sub["onset_only_count"])
                filtered["periodic_count"] += int(sub["periodic_count"])
        else:
            filtered = _filtered_click_summary(
                signal,
                sr,
                ignore_onset_only=bool(ctx.get("ignore_onset_only")),
                allow_periodic_spikes=bool(ctx.get("allow_periodic_spikes")),
                expected_freq=float(ctx.get("expected_freq", 0.0)),
            )
        if ctx.get("ignore_onset_only"):
            return {
                "click_count": filtered["click_count"],
                "onset_count": filtered["onset_only_count"],
                "periodic_count": filtered["periodic_count"],
                "detail": (
                    f"hard_clicks={filtered['click_count']} "
                    f"onset_only={filtered['onset_only_count']} periodic={filtered['periodic_count']}"
                ),
            }
        return {"click_count": filtered["click_count"],
                "detail": f"clicks={filtered['click_count']}"}

    def score(self, metrics: dict) -> int:
        if "step_score" in metrics:
            return metrics["step_score"]
        c = metrics.get("click_count", 99)
        return 9 if c == 0 else 8 if c <= 1 else 5 if c <= 3 else 3


def _harmonic_levels_db(signal: np.ndarray, sr: int, f0: float, skip_s: float = 0.3, span_s: float = 1.0,
                        top_hz: float = 16000.0, amplitude: bool = False) -> np.ndarray:
    """Level of every harmonic of f0 below top_hz, in dB, from a steady stretch of the signal.

    Blackman-Harris over span_s seconds after skip_s; each harmonic is the
    largest bin within 3 bins of k * f0. With `amplitude` each is the
    sine's amplitude in dBFS (the bin divided by half the window's sum),
    which does not depend on the rate: takes at different rates compare.
    """
    lo = int(skip_s * sr)
    hi = min(len(signal), lo + int(span_s * sr))
    x = np.asarray(signal[lo:hi], dtype=np.float64)
    if len(x) < 4096 or f0 <= 0:
        return np.zeros(0)
    n = len(x)
    i = np.arange(n) / (n - 1)
    w = 0.35875 - 0.48829 * np.cos(2 * np.pi * i) + 0.14128 * np.cos(4 * np.pi * i) - 0.01168 * np.cos(6 * np.pi * i)
    mag = np.abs(np.fft.rfft(x * w))
    if amplitude:
        mag = mag / (0.5 * w.sum())
    bin_hz = sr / n
    levels = []
    k = 1
    while k * f0 < min(top_hz, sr / 2 - 4 * bin_hz):
        c = int(round(k * f0 / bin_hz))
        levels.append(mag[max(0, c - 3):c + 4].max())
        k += 1
    return 20.0 * np.log10(np.maximum(np.array(levels), 1e-12))


class OscBufSizeAnalyzer(OscClickAnalyzer):
    """O26: no clicks at any period, and the same sound as at 128 frames (#359 AC-ROB-4).

    The suite sets the engine's period for each take (set_buffer_size,
    checked through engine_info); until 2026-11-25 it sent `buffer_size` as
    parameter 900 and every take ran at 128. The sound is compared with the
    take at 128: the level of every harmonic within 60 dB of the strongest
    (largest difference, dB) and the overall level.
    """

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        out = super().analyze(signal, sr, **ctx)
        ref = ctx.get("ref_signal")
        f0 = float(ctx.get("expected_freq", 0.0))
        if ref is None:
            out["harmonic_diff_db"] = 0.0
            out["level_diff_db"] = 0.0
            out["detail"] = out["detail"] + " (the reference take)"
            return out
        a = _harmonic_levels_db(signal, sr, f0)
        b = _harmonic_levels_db(ref, sr, f0)
        m = min(len(a), len(b))
        if m == 0:
            out["harmonic_diff_db"] = 99.0
            out["level_diff_db"] = 99.0
            out["detail"] = out["detail"] + " (too short to compare)"
            return out
        a, b = a[:m], b[:m]
        keep = b >= b.max() - 60.0
        diff = float(np.max(np.abs(a[keep] - b[keep])))
        level = float(_rms_db(signal) - _rms_db(ref))
        out["harmonic_diff_db"] = diff
        out["level_diff_db"] = level
        out["detail"] = out["detail"] + f" harmonics_vs_128={diff:.2f}dB level_vs_128={level:+.2f}dB ({int(keep.sum())} harmonics)"
        return out

    # As the catalog (O26-BufSizeSens): measured on 2026-11-25, harmonics
    # 0.00 dB internal and 0.02 dB over the UR22, level 0.00 dB; the bounds
    # leave five times that.
    HARMONIC_PASS_DB = 0.1
    HARMONIC_HARD_FAIL_DB = 1.0
    LEVEL_PASS_DB = 0.1

    def score(self, metrics: dict) -> int:
        clicks = super().score(metrics)
        harmonics = metrics.get("harmonic_diff_db", 99.0)
        level = abs(metrics.get("level_diff_db", 99.0))
        if harmonics > self.HARMONIC_HARD_FAIL_DB:
            return min(clicks, 3)
        if harmonics > self.HARMONIC_PASS_DB or level > self.LEVEL_PASS_DB:
            return min(clicks, 5)
        return clicks


class OscNoiseFloorAnalyzer(BaseAnalyzer):
    """Analyze noise floor of an oscillator (silent or sub-only)."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers.objective import measure_noise_floor
        nf = measure_noise_floor(signal, sr)
        nf_db = min(nf.get("noise_floor_db", 0), -20)  # cap sanity
        is_digital = nf_db <= -140
        label = "f64 precision limit" if is_digital else f"NF={nf_db:.1f}dB"
        return {"nf_db": float(nf_db), "is_digital": is_digital,
                "detail": label}

    def score(self, metrics: dict) -> int:
        if metrics.get("is_digital"):
            # Below the numerical floor there is no measurable analog-like noise left.
            # Treat this as best-case, not as an informational partial pass.
            return 9
        nf = metrics.get("nf_db", 0)
        return 9 if nf < at_voice_level(-120) else 8 if nf < at_voice_level(-80) else 5


# White noise at this level is the floor under the flatness of a wave (O9), the same on every path. The loop at rest has
# -91 dBFS on each side; with noise of -75 on, a clean wave reads as another one. How quiet a path is, O8 judges.
WAVE_FLOOR_DBFS = -80.0


class OscSpectralCharAnalyzer(BaseAnalyzer):
    """Analyze spectral character (centroid + flatness) of a waveform."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers.objective import held_flatness, power_centroid_hz
        steady = _steady(signal, sr)
        # By power and without the ends of the take: a sine reads its own frequency, over the loop's noise too.
        centroid = power_centroid_hz(steady, sr)
        flatness = held_flatness(steady, WAVE_FLOOR_DBFS)
        rms = _rms_db(steady)
        fp = _harmonic_fingerprint(steady, sr, float(ctx.get("expected_freq", 0.0)))
        wave = str(ctx.get("wave", ""))
        out = {
            "wave": wave,
            "centroid_hz": float(centroid),
            "flatness": float(flatness),
            "rms_db": float(rms),
            "odd_even_db": float(fp["odd_even_db"]),
            "h2_h1_db": float(fp["h2_h1_db"]),
            "h3_h1_db": float(fp["h3_h1_db"]),
        }
        judged = self._judge(out)
        out.update(judged)
        out["detail"] = (
            f"centroid={centroid:.1f}Hz flat={flatness:.1e} "
            f"odd/even={fp['odd_even_db']:.1f}dB RMS={rms:.1f}dB | {judged['char_detail']}"
        )
        return out

    # What each basic wave has by its series: the second and third partial
    # against the first (saw 1/k, square odd 1/k, triangle odd 1/k^2, sine
    # none), and for white noise the flatness of its periodogram, e^-gamma.
    # A partial a wave does not have is "absent": under -60 dB a 9, -80 a 10.
    IDEAL = {
        "saw": {"h2_h1_db": -6.0206, "h3_h1_db": -9.5424},
        "sq": {"h2_h1_db": None, "h3_h1_db": -9.5424},
        "tri": {"h2_h1_db": None, "h3_h1_db": -19.0849},
        "sine": {"h2_h1_db": None, "h3_h1_db": None},
    }
    WHITE_FLATNESS = 0.5615

    def _judge(self, m: dict) -> dict:
        """The wave against its series. Before, every take scored 8 whatever
        it was (the comparison was left to the group): a wave with the wrong
        partials passed as long as it differed from the others (#120)."""
        wave = m.get("wave", "")
        if m.get("rms_db", -200) < -60:
            return {"char_score": 3, "char_detail": "no signal"}
        if wave == "noise":
            off = abs(m["flatness"] - self.WHITE_FLATNESS)
            score = 10 if off <= 0.02 else 9 if off <= 0.05 else 7 if off <= 0.1 else 4
            return {"char_score": score, "char_detail": f"flatness {m['flatness']:.3f}, white noise {self.WHITE_FLATNESS} (off {off:.3f}: 9 within 0.05, 10 within 0.02)"}
        ideal = self.IDEAL.get(wave)
        if ideal is None:
            # Phase distortion: its partials depend on its settings; it is
            # judged by how far it lies from the other waves (the group).
            return {"char_score": None, "char_detail": "judged by the group's distinctness"}
        scores = []
        parts = []
        for key, want in ideal.items():
            got = m[key]
            if want is None:
                score = 10 if got <= -80.0 else 9 if got <= -60.0 else 7 if got <= -45.0 else 4
                parts.append(f"{key} {got:.1f} dB (absent: 9 under -60, 10 under -80)")
            else:
                off = abs(got - want)
                score = 10 if off <= 0.1 else 9 if off <= 0.5 else 7 if off <= 1.5 else 4
                parts.append(f"{key} {got:.2f} dB, series {want:.2f} (off {off:.2f}: 9 within 0.5, 10 within 0.1)")
            scores.append(score)
        return {"char_score": min(scores), "char_detail": "; ".join(parts)}

    def score(self, metrics: dict) -> int:
        score = metrics.get("char_score")
        if score is None:
            # Set with the group (its distance to the nearest other wave).
            return 0 if metrics.get("rms_db", -200) >= -60 else 3
        return int(score)


# ══════════════════════════════════════════════════════════════
# Gruppe 2: Feature-spezifisch (6 Analyzer)
# ══════════════════════════════════════════════════════════════

class OscUnisonAnalyzer(BaseAnalyzer):
    """Every voice of a unison on its own: level, pitch and side against the law of the unison.

    The width and the loss in mono, by which these takes were scored, are told
    and decide nothing: a stack of eight without one of its voices, on another
    curve or at twice the detune kept its 9 points, and a narrow one as it has
    to be could get 5, by the phases its voices started at (WP-470)."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        steady = _steady(signal, sr)

        # Stereo: split L/R if interleaved or 2D
        if signal.ndim == 2 and signal.shape[1] >= 2:
            left = _steady(signal[:, 0], sr)
            right = _steady(signal[:, 1], sr)
        elif signal.ndim == 1 and len(signal) > 1:
            # Mono signal — measure what we can
            left = steady
            right = steady
        else:
            left = steady
            right = steady

        # Stereo width via correlation
        min_len = min(len(left), len(right))
        left, right = left[:min_len], right[:min_len]
        if min_len > 0 and np.std(left) > 1e-10 and np.std(right) > 1e-10:
            corr = float(np.corrcoef(left, right)[0, 1])
        else:
            corr = 1.0
        width = max(0.0, 1.0 - abs(corr))

        # Mono compatibility: sum L+R, measure loss
        mono = (left + right) * 0.5
        mono_rms = _rms_db(mono)
        stereo_rms = _rms_db(left) if np.std(left) > 1e-10 else -200
        mono_loss = mono_rms - stereo_rms

        from ..analyzers.unison_voices import read
        read_voices = read(signal, sr, ctx["voice_hz"], ctx["voices"], ctx["voice_gain"], relative=ctx.get("path") == "ur22")
        return {**read_voices, "stereo_width": float(width), "mono_loss_db": float(mono_loss), "correlation": float(corr),
                "detail": f"{read_voices['voices_detail']}; width={width:.2f} mono_loss={mono_loss:.1f}dB (told, not scored)"}

    def score(self, metrics: dict) -> int:
        if not metrics["voices_ok"]:
            return 3
        return 10 if metrics["voices_top"] else 9


# Warps whose steps are what they are for: a quantized phase and a bitcrush
# alias by design. Alone, at half their amount, they work through the
# products of their steps, above the first harmonics (a quantize of 130
# steps a cycle moves harmonics 1 to 16 by -51 dB): they are judged by those
# products, the largest line between the harmonics, which has to stand
# LO_FI_OVER_CLEAN_DB over what a clean oscillator may leave on the same
# path (CLEAN_DB): a line that high is the warp's, not the path's. Inside
# the engine a bitcrush leaves its largest 60 dB under the strongest
# harmonic, a quantize 41, the clean saw 123 (2026-11-26). They were judged
# by a correlation of log spectra up to half the rate, floor and all: over
# the UR22 the floor lies 40 dB higher and the bitcrush scored 8 (#120).
# Behind another warp they are held to the shape, not to cleanliness.
LO_FI_SPREAD = {"quantize", "bitcrush"}
LO_FI_OVER_CLEAN_DB = (10.0, 20.0)
LO_FI_WARPS = {"quantize", "bitcrush", "dual_mirror_quantize"}

# The shape of a wave is its harmonics, each in level and in phase. A warp
# on a saw changes mostly the phases: a bend at half its amount moves no
# harmonic by more than 0.14 dB, a PWM by 1.6 dB (a model in numpy agrees
# with the rig to the hundredth of a dB, 2026-11-26), and both bend the saw
# out of its straight line. So the warp is measured as the distance of the
# warped wave's harmonics 1 to WARP_HARMONICS from the unwarped saw's, both
# taken with the phase of their own fundamental as zero (a take that starts
# a few samples later is the same shape) and to the same power: under the
# saw's own, -20 dB for a 9 (the shape moves by a tenth of its level) and
# -14 dB for a 10. A wave that keeps its shape scores 0.
WARP_HARMONICS = 16
WARP_SHAPE_DB = (-20.0, -14.0)


def _shape_of(signal: np.ndarray, sr: int, f0_hz: float, count: int) -> np.ndarray:
    """Harmonics 1..count of a held note as complex amplitudes, the fundamental's phase made 0, of unit power."""
    from ..analyzers.objective.harmonics import KAISER_BETA
    x = signal.astype(np.float64)
    n = len(x)
    window = np.kaiser(n, KAISER_BETA)
    t = np.arange(n) / sr
    c = np.zeros(count, dtype=complex)
    for k in range(1, count + 1):
        if k * f0_hz >= min(20000.0, sr / 2):
            break
        c[k - 1] = np.sum(x * window * np.exp(-2j * np.pi * k * f0_hz * t)) * 2.0 / np.sum(window)
    phase = np.angle(c[0])
    c = c * np.exp(-1j * phase * np.arange(1, count + 1))
    power = np.sqrt(np.sum(np.abs(c) ** 2))
    return c / max(power, 1e-300)


class OscWarpAnalyzer(BaseAnalyzer):
    """What a warp does to a saw: how far it moves its harmonics, and that it stays clean.

    Until 2026-11-26 it scored the warp by how little the magnitude spectra
    of the warped and the unwarped saw correlated. Read from the table, a
    warp folded back far over the audible band and the spread of those
    aliases made the spectra differ; on the naive wave with band-limited
    edges (#530) the same warps differed by 0.6 to 1.0 dB there and scored
    5, while their waveforms differed by about their whole level. A warp
    is heard in the harmonics it moves; what lies between the harmonics is
    held to the oscillators' promise of cleanliness (O3, CLEAN_DB).
    """

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers.objective import compare_spectra
        from ..analyzers.objective.distortion import measure_aliasing
        from ..analyzers.objective.harmonics import between_harmonics, folded_partial
        from ..core.reading import at_least

        steady = _steady(signal, sr)
        ref = ctx.get("ref_signal")
        variant = ctx.get("warp_variant", "")
        expected_freq = float(ctx.get("expected_freq", 0.0))
        clean_diff_rms = 0.0
        clean_fp_max_delta_db = 0.0
        clean_rms_delta_db = 0.0
        diff_db = 0.0
        shape_db = -300.0
        if ref is not None:
            ref_steady = _steady(ref, sr) if len(ref) > len(steady) * 0.5 else ref
            result = compare_spectra(steady, ref_steady, sr)
            diff_db = float(-20 * np.log10(max(result.get("correlation", 1.0), 1e-6)))
            min_len = min(len(steady), len(ref_steady))
            if min_len > 0:
                clean_diff_rms = float(np.sqrt(np.mean(np.square(steady[:min_len] - ref_steady[:min_len]))))
            if ctx.get("return_to_clean"):
                fp = _harmonic_fingerprint(steady, sr, expected_freq)
                ref_fp = _harmonic_fingerprint(ref_steady, sr, expected_freq)
                clean_fp_max_delta_db = float(max(
                    abs(fp["odd_even_db"] - ref_fp["odd_even_db"]),
                    abs(fp["h2_h1_db"] - ref_fp["h2_h1_db"]),
                    abs(fp["h3_h1_db"] - ref_fp["h3_h1_db"]),
                ))
                clean_rms_delta_db = float(abs(_rms_db(steady) - _rms_db(ref_steady)))
            elif expected_freq > 1e-3:
                f0 = between_harmonics(ref_steady, sr, expected_freq)["f0_hz"]
                moved = _shape_of(steady, sr, f0, WARP_HARMONICS) - _shape_of(ref_steady, sr, f0, WARP_HARMONICS)
                shape_db = float(20.0 * np.log10(max(np.sqrt(np.sum(np.abs(moved) ** 2)), 1e-15)))

        alias_rejection_db = 0.0
        alias_budget_db = float(ctx.get("alias_budget_db", 0.0))
        if alias_budget_db > 0.0 and expected_freq > 1e-3:
            alias = measure_aliasing(steady, sr, expected_freq)
            alias_rejection_db = float(alias.get("rejection_db", 0.0))

        rms = _rms_db(steady)
        out = {
            "spectral_diff_db": float(diff_db),
            "shape_change_db": shape_db,
            "clean_diff_rms": float(clean_diff_rms),
            "clean_fp_max_delta_db": float(clean_fp_max_delta_db),
            "clean_rms_delta_db": float(clean_rms_delta_db),
            "alias_rejection_db": float(alias_rejection_db),
            "alias_budget_db": float(alias_budget_db),
            "warp_variant": variant,
            "rms_db": float(rms),
        }
        if variant in LO_FI_SPREAD and expected_freq > 1e-3:
            from ..core.reading import at_most
            found = between_harmonics(steady, sr, expected_freq)
            clean_nine = CLEAN_DB[ctx.get("path", "internal")][0]
            over_nine, over_ten = LO_FI_OVER_CLEAN_DB
            out["between_harmonics_db"] = found["distance_db"]
            out.update(_score_of([at_most(
                "largest line between the harmonics, under the strongest (20 Hz to 20 kHz): the products of the steps",
                found["distance_db"], nine=clean_nine - over_nine, ten=clean_nine - over_ten, unit="dB",
                where="src/dsp/warp.zig (quantize, bitcrush)",
                hint=f"the largest line lies at {found['at_hz']:.0f} Hz; a clean oscillator may leave one "
                     f"{clean_nine:.0f} dB under on this path")], "warp"))
            return out
        if ref is None or variant in ("none", "dual_return_clean", "dual_alias_eco") or ctx.get("return_to_clean"):
            parts = [f"diff={diff_db:.1f}dB", f"RMS={rms:.1f}dB"]
            if ctx.get("return_to_clean"):
                parts += [f"clean_diff={clean_diff_rms:.5f}", f"clean_fp_max={clean_fp_max_delta_db:.2f}dB",
                          f"clean_rms_delta={clean_rms_delta_db:.2f}dB"]
            if alias_budget_db > 0.0:
                parts.append(f"alias_rej={alias_rejection_db:.1f}dB")
            out["detail"] = " ".join(parts)
            return out

        nine, ten = WARP_SHAPE_DB
        readings = [at_least(f"change of the shape (harmonics 1 to {WARP_HARMONICS} in level and phase) against the saw unwarped",
                             max(shape_db, -150.0), nine=nine, ten=ten, unit="dB",
                             where="src/dsp/warp.zig, src/dsp/warp_edges.zig",
                             hint="a warp that keeps the saw's shape does nothing")]
        if variant not in LO_FI_WARPS:
            found = between_harmonics(steady, sr, expected_freq)
            clean_nine, clean_ten = CLEAN_DB[ctx.get("path", "internal")]
            folded = folded_partial(found["at_hz"], found["f0_hz"], sr)
            readings.append(at_least("largest line between the harmonics, under the strongest (20 Hz to 20 kHz)",
                                     found["distance_db"], nine=clean_nine, ten=clean_ten, unit="dB",
                                     where="src/dsp/warp_edges.zig (the warps on the naive wave)",
                                     hint=f"the largest line lies at {found['at_hz']:.0f} Hz"
                                          + (f", where partial {folded} folds to" if folded else "")))
            out["between_harmonics_db"] = found["distance_db"]
        out.update(_score_of(readings, "warp"))
        return out

    def score(self, metrics: dict) -> float:
        if "reading_score" in metrics:
            return metrics["reading_score"]
        if metrics.get("rms_db", -200) <= -60:
            return 5
        d = metrics.get("spectral_diff_db", 0)
        variant = metrics.get("warp_variant", "")
        if variant == "dual_return_clean":
            fp_delta = metrics.get("clean_fp_max_delta_db", 99.0)
            rms_delta = metrics.get("clean_rms_delta_db", 99.0)
            if fp_delta <= 3.0 and rms_delta <= 0.5:
                return 9
            if fp_delta <= 4.5 and rms_delta <= 1.0:
                return 8
            return 5
        if variant == "dual_alias_eco":
            alias_rej = metrics.get("alias_rejection_db", 0.0)
            alias_budget = metrics.get("alias_budget_db", 25.0)
            if d >= 5.0 and alias_rej >= alias_budget - 0.25:
                return 9
            if d > 2.0 and alias_rej >= alias_budget - 5.0:
                return 8
            return 5
        # The bypass itself: informational.
        return 5


def _score_of(readings: list, name: str) -> dict:
    """Score, detail and the readings themselves, for an analyzer that judges by readings (core/reading.py)."""
    from ..core.reading import judge
    result = judge(name, "quality", readings)
    return {"reading_score": result["objective_score"], "detail": result["detail"],
            "readings": result["readings"], "where": result["where"]}


# How far under the strongest harmonic the largest line between the
# harmonics may lie. Inside the engine: 90 dB for a 9, 100 dB for a 10. A
# line 90 dB under a full-scale tone is at the level of the noise of a
# 16-bit master; nothing a listener can turn up makes it heard. (65 dB, the
# limit until 2026-11-25, is about 30 dB SPL when the tone plays at 95, and
# an alias falls where the tone does not mask it.) Over the UR22 the
# converters' hum and idle tones lie between the harmonics as well; their
# distortion does not (what distorts a periodic sound stays periodic).
CLEAN_DB = {"internal": (90.0, 100.0), "ur22": (75.0, 85.0)}


# How far a line of cross modulation may lie from the level computed for it.
LINE_WITHIN_DB, LINE_TOP_DB = 0.5, 0.1


class OscSyncAnalyzer(BaseAnalyzer):
    """Hard sync: the slave repeats with the master, and what its resets fold back.

    A slave in sync has the master's period, so the whole sound lies on the
    master's harmonics, whatever the slave's own pitch. What lies between
    them is a slave that is not in sync (its partials at k times its own
    pitch), or the aliases of the jumps at each reset. Until 2026-11-25
    this analyzer counted clicks: a sync switch that did nothing gave two
    saws without clicks and a 9 (audit, K4).
    """

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers.objective.harmonics import between_harmonics, folded_partial
        from ..core.reading import at_least

        steady = _steady(signal, sr)
        master = float(ctx.get("master_freq", 440.0))
        found = between_harmonics(steady, sr, master)
        nine, ten = CLEAN_DB[ctx.get("path", "internal")]
        folded = folded_partial(found["at_hz"], found["f0_hz"], sr)
        hint = (f"the largest line lies at {found['at_hz']:.0f} Hz"
                + (f", where partial {folded} of the master folds to" if folded else ", on no fold of a partial of the master")
                + "; a slave out of sync shows at its own pitch, a reset that is not band-limited as folds")
        reading = at_least("largest line between the master's harmonics, under the strongest (20 Hz to 20 kHz)",
                           found["distance_db"], nine=nine, ten=ten, unit="dB",
                           where="src/dsp/oscillator.zig, src/dsp/blep.zig (the slave's reset)", hint=hint)
        return {
            "between_harmonics_db": found["distance_db"], "between_at_hz": found["at_hz"],
            "between_sum_db": found["sum_db"], "master_hz": found["f0_hz"],
            "rms_db": float(_rms_db(steady)),
            **_score_of([reading], "sync"),
        }

    def score(self, metrics: dict) -> float:
        return metrics["reading_score"]


# How far a sweep may lie off the course computed from warp.zig (analyzers/warp_course.py), at the piece of 100 ms that is
# furthest off. Folding: the engine 5.5 to 6.1 % (at the sharp dips where the jump of the saw is gone), a way in 12 steps
# for 60 30 %, one that stands still 41 %. Width of the pulse: the engine 0.01 to 0.03 %, a way up to 0.9 only 1.9 %.
OFF_COURSE_AT_MOST = {"warp": 0.18, "pwm": 0.01}


class OscMotionAnalyzer(BaseAnalyzer):
    """A warp that goes from 0 to 1 while a note is held: free of clicks, and the sound takes the course the warp's formula says.

    Until 2026-12-24 the folding was scored by how little its centroid strayed: a sound that stood still was perfect, and a
    whole way, which moves the most, fell short of the nine."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers import warp_course
        from ..analyzers.objective import held_centroid

        steady = _steady(signal, sr, skip_pct=0.15)
        rms = _rms_db(steady)
        filtered = _filtered_click_summary(
            signal,
            sr,
            ignore_onset_only=bool(ctx.get("ignore_onset_only", True)),
            allow_periodic_spikes=bool(ctx.get("allow_periodic_spikes", True)),
            expected_freq=float(ctx.get("expected_freq", 0.0)),
        )

        kind = ctx.get("motion_kind", "warp")
        piece = int(round(warp_course.HOP_S * sr))
        pieces = len(steady) // piece
        course = {"off": float("inf")}
        if pieces >= 3 and rms >= -60:
            centroids = [held_centroid(steady[i * piece:(i + 1) * piece], sr) for i in range(pieces)]
            starts = (len(signal) - len(steady)) / sr + warp_course.HOP_S * np.arange(pieces)
            course = warp_course.off(centroids, starts, kind, float(ctx["expected_freq"]), ctx["sent_s"])

        return {
            "click_count": filtered["click_count"],
            "onset_only_count": filtered["onset_only_count"],
            "periodic_count": filtered["periodic_count"],
            "off_course": course["off"],
            "rms_db": float(rms),
            "motion_kind": kind,
            "detail": (
                f"clicks={filtered['click_count']} onset_only={filtered['onset_only_count']} "
                f"periodic={filtered['periodic_count']} "
                f"off its course by {100 * course['off']:.2f} % at the most (limit {100 * OFF_COURSE_AT_MOST[kind]:g} %"
                f"{', at %.2f s' % course['at_s'] if 'at_s' in course else ''}) RMS={rms:.1f}dB"
            ),
        }

    def score(self, metrics: dict) -> int:
        if metrics.get("rms_db", -200) < -60 or not metrics["off_course"] <= OFF_COURSE_AT_MOST[metrics["motion_kind"]]:
            return 3
        clicks = metrics.get("click_count", 99)
        return 9 if clicks == 0 else 8 if clicks <= 1 else 5


class OscCrossModAnalyzer(BaseAnalyzer):
    """Cross modulation of two sines: each line at its computed level, and nothing beside them.

    Until 2026-12-16 this analyzer asked whether some peak lay near where a
    sideband should be. Two saws whose pitches are a simple ratio have a
    partial at every one of those places: it gave a modulation that did
    nothing a 9, and the takes asked for a fifth the control cannot reach.
    """

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers import cross_mod_lines as cm
        from ..core.reading import at_least, at_most

        nine, ten = CLEAN_DB[ctx.get("path", "internal")]
        got = cm.measure(signal, sr, ctx["xmod_mode"], ctx["xmod_amount"], ctx["carrier_hz"], ctx["modulator_hz"],
                         ctx["voice_gain"], foreign_limit_db=nine, relative=ctx.get("path") == "ur22")
        worst = got["worst"]
        where = "src/dsp/cross_mod.zig, src/engine/engine.zig (the cross modulation of oscillators 2 and 3)"
        readings = [
            at_most(f"line furthest from its computed level, of {len(got['lines'])} ({cm.MODES[ctx['xmod_mode']]} modulation)",
                    abs(worst["off_db"]), nine=LINE_WITHIN_DB, ten=LINE_TOP_DB, unit="dB", where=where,
                    hint=f"at {worst['hz']:.1f} Hz: {worst['off_db']:+.3f} dB, due at {worst['due_db']:.1f} dB"),
            at_least("largest line the modulation does not make, under the strongest (20 Hz to 20 kHz)",
                     got["foreign_db"], nine=nine, ten=ten, unit="dB", where=where,
                     hint=f"at {got['foreign_hz']:.1f} Hz; the modulator itself lies at {ctx['modulator_hz']:.1f} Hz"),
        ]
        return {
            "line_off_db": abs(worst["off_db"]), "line_off_hz": worst["hz"],
            # Over the UR22 the level of the loop, taken off every line; told, not scored.
            "level_off_db": got["level_db"],
            "foreign_db": got["foreign_db"], "foreign_hz": got["foreign_hz"],
            **_score_of(readings, "cross modulation"),
        }

    def score(self, metrics: dict) -> float:
        return metrics["reading_score"]


# ══════════════════════════════════════════════════════════════
# Gruppe 3: Fortgeschritten (6 Analyzer)
# ══════════════════════════════════════════════════════════════

class OscMultiOscAnalyzer(BaseAnalyzer):
    """Analyze multi-oscillator mix clarity and band balance."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers.objective import measure_band_rms, measure_spectral_flatness
        steady = _steady(signal, sr)
        bass = measure_band_rms(steady, sr, 50, 300)
        mid = measure_band_rms(steady, sr, 300, 3000)
        treble = measure_band_rms(steady, sr, 3000, 15000)
        flatness = measure_spectral_flatness(steady, sr)
        rms = _rms_db(steady)
        band_target = float(ctx.get("band_spread_target_db", 12.0))

        # Band balance: no single band should dominate by >12dB
        bands = [bass, mid, treble]
        valid_bands = [b for b in bands if b > -100]
        spread = (max(valid_bands) - min(valid_bands)) if len(valid_bands) >= 2 else 0
        balance_ok = spread < band_target

        click_metrics = None
        if ctx.get("ignore_onset_only") or ctx.get("allow_periodic_spikes"):
            click_metrics = _filtered_click_summary(
                signal,
                sr,
                ignore_onset_only=bool(ctx.get("ignore_onset_only")),
                allow_periodic_spikes=bool(ctx.get("allow_periodic_spikes")),
                expected_freq=float(ctx.get("expected_freq", 0.0)),
            )

        result = {
            "bass_db": float(bass),
            "mid_db": float(mid),
            "treble_db": float(treble),
            "flatness": float(flatness),
            "band_spread_db": float(spread),
            "band_spread_target_db": float(band_target),
            "band_balance_ok": balance_ok,
            "rms_db": float(rms),
        }
        if click_metrics is not None:
            result.update(
                {
                    "click_count": int(click_metrics["click_count"]),
                    "onset_only_count": int(click_metrics["onset_only_count"]),
                    "periodic_count": int(click_metrics["periodic_count"]),
                    "detail": (
                        f"B={bass:.0f} M={mid:.0f} T={treble:.0f}dB spread={spread:.1f}dB "
                        f"clicks={click_metrics['click_count']} onset_only={click_metrics['onset_only_count']} "
                        f"periodic={click_metrics['periodic_count']} flat={flatness:.3f}"
                    ),
                }
            )
        else:
            result["detail"] = f"B={bass:.0f} M={mid:.0f} T={treble:.0f}dB spread={spread:.1f}dB flat={flatness:.3f}"
        return result

    def score(self, metrics: dict) -> int:
        rms = metrics.get("rms_db", -200)
        if rms < -60:
            return 3
        clicks = metrics.get("click_count")
        if clicks is not None:
            if clicks > 1:
                return 5
            if clicks == 1:
                return 8
        return 9 if metrics.get("band_balance_ok") else 8 if metrics.get("band_spread_db", 99) < 18 else 5


class OscMixAnalyzer(BaseAnalyzer):
    """Every oscillator of a mix on its own, against the level and the series the mixer's law gives it.

    The spread of three bands that stood here gave 9 points to most mixes with an oscillator missing."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers.mix_parts import read
        metrics = read(signal, sr, ctx["mix_hz"], ctx["mix"], ctx["mix_gain"], ctx.get("loop_saw"))
        return {**metrics, "detail": metrics["parts_detail"]}

    def score(self, metrics: dict) -> int:
        from ..analyzers.mix_parts import TOP_DB
        if not metrics["parts_ok"]:
            return 3
        return 10 if metrics["parts_off_db"] <= TOP_DB else 9


class OscChordPolyAnalyzer(OscMultiOscAnalyzer):
    """Chords by their notes, each at the level it has to have, and by their balance; a take with a voice
    limit by the notes that sound and how the others leave.

    The balance alone gave 8 or 9 points to a chord with any one of its notes missing."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        if "legato" in ctx:
            return _readings(self._legato(signal, sr, ctx["legato"], ctx.get("path") == "ur22"))
        if "voice_limit" in ctx:
            from ..analyzers.note_steal import read
            first = ctx["strikes"][0][0]
            strikes = [(at - first, key) for at, key in ctx["strikes"]]
            return {"steal": True, **read(signal, sr, strikes, ctx["held_until"] - first, ctx["voice_limit"], ctx["attack_s"])}
        metrics = super().analyze(signal, sr, **ctx)
        if "chord" in ctx:
            from ..analyzers.chord_notes import read
            metrics.update(read(signal, sr, ctx["chord"], ctx["held_s"], ctx["voice_cents"], ctx.get("engine_signal"),
                                ctx.get("note_level")))
            metrics["detail"] = f"{metrics['notes_detail']}; {metrics['detail']}"
        return metrics

    def score(self, metrics: dict) -> int:
        if "readings" in metrics:
            return metrics["reading_score"]
        if "steal" in metrics:
            # The wrong notes: the limit does not do what it is for. The right ones, one leaving with a click: 5.
            return 10 if metrics["ok"] else 5 if not metrics.get("wrong_notes", True) else 3
        if not metrics.get("notes_ok", True):
            return 3
        from ..analyzers.chord_notes import LEVEL_TOP_DB
        score = super().score(metrics)
        return 10 if score == 9 and max(metrics.get("notes_off_db", 99.0), metrics.get("loop_bent_db", 0.0)) <= LEVEL_TOP_DB else score

    @staticmethod
    def _legato(signal: np.ndarray, sr: int, strikes: list[tuple[float, int]], loop: bool) -> list:
        """Each key on its pitch; at a change the level stays, the envelope goes on at its sustain.

        The limits are those of voice_range's 9-LegatoMono, for the same requirement.
        """
        from ..analyzers import expression
        from ..core.reading import at_most, near
        where = "src/engine/mono.zig (Layer.key: retrigger)"
        onset = expression.onset_of(signal)
        levels, readings = [], []
        for i, (at, key) in enumerate(strikes):
            begin = at - strikes[0][0]
            end = strikes[i + 1][0] - strikes[0][0] if i + 1 < len(strikes) else begin + 0.6
            hz = 440.0 * 2.0 ** ((key - 69) / 12.0)
            # The sustain of the first key (attack 50 ms, decay 200 ms); from 30 ms after the strike of the others.
            piece = signal[onset + int((begin + (0.35 if i == 0 else 0.03)) * sr):onset + int((end - 0.03) * sr)] \
                if onset is not None else signal[:0]
            cents, tops = expression.one_note(piece, sr, hz) if len(piece) > sr // 10 else (float("nan"), [])
            readings.append(near(f"key {key}", cents, 0.0, nine=3.0 if loop else 2.0, ten=1.0 if loop else 0.5, unit="ct",
                                 where=where, hint="a key struck over a held one is the one heard"))
            levels.append(tops)
        held = float(np.median(levels[0])) if len(levels[0]) else 0.0
        for (_, key), tops in zip(strikes[1:], levels[1:]):
            off = float(np.max(np.abs(20.0 * np.log10(np.maximum(tops, 1e-12) / held)))) if held > 0.0 and len(tops) else float("nan")
            readings.append(at_most(f"the level after key {key}, off the one before the change", off, nine=0.4 if loop else 0.2,
                                    ten=0.2 if loop else 0.08, unit="dB", where=where,
                                    hint="legato starts nothing again while a key is held"))
        return readings


def _readings(readings: list) -> dict:
    """The metrics of a take that is judged by readings (core/reading.py): as good as the worst of them."""
    from ..core.reading import judge
    result = judge("", "", readings)
    return {"readings": result["readings"], "reading_score": result["objective_score"], "detail": result["detail"]}


class OscDriftAnalyzer(BaseAnalyzer):
    """Analyze analog drift quality: controlled range and rate."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers.objective import pitch_track
        steady = _steady(signal, sr)
        drift_enabled = ctx.get("drift_enabled", True)
        expected = ctx.get("expected_hz", 440)
        pt = pitch_track(steady, sr, expected)
        fft_track = _track_pitch_range(steady, sr, expected)
        drift_cents = fft_track.get("drift_range_cents", 0.0)
        mean_f0 = fft_track.get("mean_f0") or pt.get("mean_f0", expected)
        voicing = max(pt.get("voicing_pct", 0), fft_track.get("voicing_pct", 0))

        return {"drift_range_cents": float(drift_cents), "drift_enabled": drift_enabled,
                "mean_f0_hz": float(mean_f0), "voicing_pct": float(voicing),
                "detail": f"range={drift_cents:.1f}¢ f0={mean_f0:.1f}Hz voicing={voicing:.0f}%"}

    def score(self, metrics: dict) -> int:
        enabled = metrics.get("drift_enabled", True)
        d = metrics.get("drift_range_cents", 0)
        if not enabled:
            # Drift disabled: should be very stable
            return 9 if d < 1 else 8 if d < 5 else 5
        # Drift enabled: should be controlled (5-50¢)
        if 2 <= d <= 80:
            return 9
        if d < 2:
            return 5  # too rigid
        return 5  # too chaotic (>80¢)


class OscNoiseColorAnalyzer(BaseAnalyzer):
    """Noise colour by its slope over octave bands, and for stereo noise the
    decorrelation of its channels (#120, 2026-11-26).

    The slope was read from one Welch bin an octave (each wobbles by about
    0.7 dB) and held to R² >= 0.7: for white noise, flat, a line explains
    nothing and R² measured only the wobble (0.68 on a clean take). The
    stereo take was judged by its left channel alone; whether the channels
    were decorrelated, its purpose, was never measured.
    """

    # Density in dB an octave: white 0, pink 1/f, brown 1/f^2.
    SLOPES = {0: 0.0, -3: -10 * np.log10(2.0), -6: -20 * np.log10(2.0)}
    BANDS_FROM_HZ = 250.0
    BANDS = 6  # 250 Hz to 16 kHz

    @classmethod
    def band_levels(cls, x: np.ndarray, sr: int) -> tuple[np.ndarray, np.ndarray]:
        """The mean density of each octave band in dB, at the band's middle (log2 Hz)."""
        from scipy.signal import welch
        nperseg = min(4096, max(256, len(x) // 8))
        freqs, psd = welch(x, fs=sr, nperseg=nperseg, window="hann")
        centres, levels = [], []
        lo = cls.BANDS_FROM_HZ
        for _ in range(cls.BANDS):
            hi = 2.0 * lo
            if hi > sr / 2:
                break
            band = (freqs >= lo) & (freqs < hi)
            if np.count_nonzero(band) >= 2:
                centres.append(np.log2(lo * np.sqrt(2.0)))
                levels.append(10 * np.log10(float(np.mean(psd[band])) + 1e-30))
            lo = hi
        return np.array(centres), np.array(levels)

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        stereo = signal.ndim == 2 and signal.shape[1] >= 2
        left = signal[:, 0] if signal.ndim == 2 else signal
        steady = _steady(left, sr, skip_pct=0.15)
        rms = _rms_db(steady)
        nominal = int(ctx.get("expected_slope", 0))
        expected = float(self.SLOPES.get(nominal, float(nominal)))
        if rms < -60:
            return {"slope_db_oct": 0.0, "expected_slope": expected, "slope_error": 99.0,
                    "line_residual_db": 99.0, "color_ok": False, "rms_db": float(rms),
                    "has_signal": False, "detail": f"no signal RMS={rms:.1f}dB"}
        centres, levels = self.band_levels(steady, sr)
        coeffs = np.polyfit(centres, levels, 1)
        slope = float(coeffs[0])
        residual = float(np.max(np.abs(levels - np.polyval(coeffs, centres))))
        error = abs(slope - expected)
        out = {
            "slope_db_oct": slope, "expected_slope": expected, "slope_error": float(error),
            "line_residual_db": residual, "rms_db": float(rms), "has_signal": True,
            "color_ok": error <= 0.3 and residual <= 0.5,
        }
        detail = (f"slope {slope:.2f} dB/oct (series {expected:.2f}, off {error:.2f}: 9 within 0.3, 10 within 0.1), "
                  f"bands off the line by {residual:.2f} dB at most (9 within 0.5, 10 within 0.25)")
        corner_hz = ctx.get("keytrack_corner_hz")
        if corner_hz:
            ref = ctx.get("ref_signal")
            if ref is None:
                out["keytrack_corner_found_hz"] = None
                detail = "keytrack: no recording of the noise without it to compare"
            else:
                found, level = self.keytrack_corner(steady, _steady(ref, sr, skip_pct=0.15), sr)
                octaves = float(np.log2(found / corner_hz)) if found else 99.0
                out.update({"keytrack_corner_found_hz": found, "keytrack_corner_off_oct": octaves,
                            "keytrack_level_db": level})
                found_text = f"{found:.0f} Hz" if found else "none"
                detail = (f"keytrack: -3 dB at {found_text} against the noise without it, 16 times the note "
                          f"{corner_hz:.0f} Hz (off {octaves:+.3f} oct: 9 within 0.05, 10 within 0.02); "
                          f"level {level:+.2f} dB against it (9 within 0.5, 10 within 0.25)")
        if ctx.get("expect_decorrelated"):
            if not stereo:
                out["decorrelation"] = None
                detail += " | stereo expected, mono recording"
            else:
                right = _steady(signal[:, 1], sr, skip_pct=0.15)
                n = min(len(steady), len(right))
                rho = float(np.corrcoef(steady[:n], right[:n])[0, 1])
                balance = float(_rms_db(steady[:n]) - _rms_db(right[:n]))
                out["decorrelation"] = rho
                out["channel_balance_db"] = balance
                detail += (f" | channels correlate by {rho:+.3f} (9 within 0.05, 10 within 0.02), "
                           f"left against right {balance:+.2f} dB (9 within 0.5)")
        out["detail"] = detail
        return out

    @classmethod
    def keytrack_corner(cls, x: np.ndarray, ref: np.ndarray, sr: int) -> tuple[float | None, float]:
        """Where the noise falls 3 dB under the same noise without keytrack,
        against its own level in the low band (twelfth-octave bands from 100
        Hz), and its whole level against that noise's, in dB. The crossing
        is found as colored_noise's keytrack test finds it (#605).

        The engine gives the filtered noise the power of the white one. A
        sixth of the white noise lies over 20 kHz, where a converter at 48
        kHz ends and the filtered noise has nothing: over the loop the white
        noise lost 0.6 dB and the filtered one seemed that much too loud. So
        both are read to 20 kHz, and what the white noise has over it, flat
        to half the rate, is added from there (`sr` is the engine's rate as
        well as the recording's: the suite runs at 48 kHz). What the filtered one has over
        it is 0.00002 dB in the engine's capture (C4) and is left out."""
        from scipy.signal import welch
        from .colored_noise import _crossing_hz
        freqs, p = welch(x, fs=sr, nperseg=4096, window="hann")
        _, q = welch(ref, fs=sr, nperseg=4096, window="hann")
        edges = 100.0 * 2.0 ** (np.arange(0, 12 * 7.6) / 12.0)
        centres, ratio = [], []
        for lo, hi in zip(edges[:-1], edges[1:]):
            band = (freqs >= lo) & (freqs < hi)
            if np.count_nonzero(band) >= 2:
                centres.append(np.sqrt(lo * hi))
                ratio.append(10 * np.log10(np.mean(p[band]) / max(np.mean(q[band]), 1e-30)))
        centres, ratio = np.array(centres), np.array(ratio)
        plateau = float(np.mean(ratio[centres < 400.0]))
        found = _crossing_hz(centres, ratio, plateau - 3.0)
        def up_to(top: float, density) -> float:
            return float(np.sum(density[(freqs > 0.0) & (freqs <= top)]))

        top = min(20000.0, 0.5 * sr)
        level = 10.0 * float(np.log10(max(up_to(top, p), 1e-30) / max(up_to(top, q) * 0.5 * sr / top, 1e-30)))
        return (None if found != found else found), level

    def score(self, metrics: dict) -> int:
        if not metrics.get("has_signal", True):
            return 3
        if "keytrack_corner_found_hz" in metrics:
            if metrics["keytrack_corner_found_hz"] is None:
                return 3
            off = abs(metrics.get("keytrack_corner_off_oct", 99.0))
            level = abs(metrics.get("keytrack_level_db", 99.0))
            if off <= 0.02 and level <= 0.25:
                return 10
            if off <= 0.05 and level <= 0.5:
                return 9
            return 7 if off <= 0.15 and level <= 1.5 else 4
        err = metrics.get("slope_error", 99.0)
        line = metrics.get("line_residual_db", 99.0)
        if err <= 0.1 and line <= 0.25:
            score = 10
        elif err <= 0.3 and line <= 0.5:
            score = 9
        elif err <= 1.0:
            score = 8
        elif err < 3.0:
            score = 5
        else:
            score = 3
        if "decorrelation" in metrics:
            rho = metrics["decorrelation"]
            if rho is None:
                return min(score, 3)
            balance = abs(metrics.get("channel_balance_db", 99.0))
            wide = 10 if abs(rho) <= 0.02 and balance <= 0.25 else 9 if abs(rho) <= 0.05 and balance <= 0.5 \
                else 7 if abs(rho) <= 0.2 else 4
            score = min(score, wide)
        return score


class OscPhaseAnalyzer(BaseAnalyzer):
    """Analyze phase retrigger accuracy via cross-correlation between takes."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        def _peak_lag(corr: np.ndarray, chunk: int) -> tuple[int, float]:
            peak = int(np.argmax(corr))
            lag = peak - (chunk - 1)
            frac = 0.0
            if 0 < peak < len(corr) - 1:
                y0 = float(corr[peak - 1])
                y1 = float(corr[peak])
                y2 = float(corr[peak + 1])
                denom = y0 - 2.0 * y1 + y2
                if abs(denom) > 1e-12:
                    frac = 0.5 * (y0 - y2) / denom
            return lag, lag + frac

        if ctx.get("compare_two_takes"):
            if signal.ndim == 2:
                signal = signal[:, 0]

            abs_sig = np.abs(signal.astype(np.float64))
            if abs_sig.size < 512:
                return {"retrigger_samples": 0, "retrigger_ok": False,
                        "detail": "signal too short for phase analysis"}

            windows_s = ctx.get("retrigger_windows_s")
            if not windows_s or len(windows_s) != 2:
                return {"retrigger_samples": 0, "retrigger_ok": False,
                        "detail": "missing retrigger windows"}

            searches: list[tuple[int, np.ndarray]] = []
            for lo_s, hi_s in windows_s:
                lo = max(0, int(lo_s * sr))
                hi = min(len(signal), int(hi_s * sr))
                search = signal[lo:hi]
                if len(search) < 64:
                    return {"retrigger_samples": 0, "retrigger_ok": False,
                            "detail": "retrigger search window too short"}
                searches.append((lo, search))

            def _pos_anchor(lo: int, search: np.ndarray) -> int:
                clip = np.flatnonzero(search >= 0.99)
                return lo + (int(clip[0]) if clip.size else int(np.argmax(search)))

            def _neg_anchor(lo: int, search: np.ndarray) -> int:
                clip = np.flatnonzero(search <= -0.99)
                return lo + (int(clip[0]) if clip.size else int(np.argmin(search)))

            candidates: list[tuple[float, int, float]] = []
            for anchor_fn in (_pos_anchor, _neg_anchor):
                start1 = anchor_fn(*searches[0])
                start2 = anchor_fn(*searches[1])
                if len(signal) - max(start1, start2) < 256:
                    continue

                chunk = min(2048, len(signal) - start1, len(signal) - start2)
                if chunk < 256:
                    continue

                seg1 = signal[start1:start1 + chunk].astype(np.float64)
                seg2 = signal[start2:start2 + chunk].astype(np.float64)
                corr = np.correlate(seg2, seg1, mode='full')
                best, lag_f = _peak_lag(corr, chunk)
                candidates.append((abs(lag_f), best, lag_f))

            if not candidates:
                return {"retrigger_samples": 0, "retrigger_ok": False,
                        "detail": "note regions too short for retrigger analysis"}

            _, best, lag_f = min(candidates, key=lambda item: item[0])
            retrigger_ok = abs(lag_f) <= 5.0

            return {
                "retrigger_samples": abs(int(best)),
                "retrigger_lag_samples": abs(float(lag_f)),
                "retrigger_ok": retrigger_ok,
                "detail": f"offset={lag_f:.2f} samples {'OK' if retrigger_ok else 'JITTER'}",
            }

        ref = ctx.get("ref_signal")
        if ref is None:
            # Single take: just check signal health
            rms = _rms_db(signal)
            return {"retrigger_samples": 0, "retrigger_ok": True, "rms_db": float(rms),
                    "detail": f"single take, RMS={rms:.1f}dB"}

        # Cross-correlate to find best alignment
        min_len = min(len(signal), len(ref))
        # Use first 2048 samples after transient
        skip = int(min_len * 0.1)
        chunk = min(2048, min_len - skip)
        if chunk < 256:
            return {"retrigger_samples": 0, "retrigger_ok": False,
                    "detail": "signal too short for phase analysis"}

        s1 = signal[skip:skip + chunk].astype(np.float64)
        s2 = ref[skip:skip + chunk].astype(np.float64)

        corr = np.correlate(s1, s2, mode='full')
        best, lag_f = _peak_lag(corr, chunk)
        retrigger_ok = abs(lag_f) <= 5.0

        return {
            "retrigger_samples": abs(int(best)),
            "retrigger_lag_samples": abs(float(lag_f)),
            "retrigger_ok": retrigger_ok,
            "detail": f"offset={lag_f:.2f} samples {'OK' if retrigger_ok else 'JITTER'}",
        }

    def score(self, metrics: dict) -> int:
        s = metrics.get("retrigger_lag_samples", metrics.get("retrigger_samples", 99))
        return 9 if s < 1 else 8 if s < 5 else 5 if s < 10 else 3


class OscWTMorphAnalyzer(BaseAnalyzer):
    """Analyze wavetable morph smoothness: click-free + spectral continuity."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers.objective import detect_clicks, held_centroid
        clicks = detect_clicks(signal, sr).get("click_count", 0)

        # Spectral continuity: centroid variance across time chunks
        chunk_size = max(2048, sr // 10)  # 100ms chunks
        n_chunks = len(signal) // chunk_size
        if n_chunks >= 3:
            centroids = []
            for i in range(n_chunks):
                chunk = signal[i * chunk_size:(i + 1) * chunk_size]
                c = held_centroid(chunk, sr)
                centroids.append(c)
            centroid_std = float(np.std(centroids))
            centroid_mean = float(np.mean(centroids))
            # Smoothness: low std relative to mean = smooth morph
            smoothness = 1.0 - min(centroid_std / max(centroid_mean, 1), 1.0)
        else:
            smoothness = 0.5
            centroid_std = 0

        return {"click_count": int(clicks), "morph_smoothness": float(smoothness),
                "centroid_std_hz": float(centroid_std),
                "detail": f"clicks={clicks} smooth={smoothness:.2f} centroid_std={centroid_std:.0f}Hz"}

    def score(self, metrics: dict) -> int:
        c = metrics.get("click_count", 99)
        s = metrics.get("morph_smoothness", 0)
        if c == 0 and s > 0.7:
            return 9
        if c <= 1 and s > 0.3:
            return 8
        return 5 if c <= 3 else 3


def partial_levels_db(signal: np.ndarray, sr: int, hz: float, count: int = 16, floor_db: float = -80.0) -> np.ndarray:
    """Level of partials 2 .. count against the fundamental, in dB, not below `floor_db`.

    Each partial is the power within 3 % of its frequency (unison voices lie
    a few cents apart), from one Hann-windowed spectrum.
    """
    x = np.asarray(signal, dtype=np.float64)
    spectrum = np.abs(np.fft.rfft(x * np.hanning(len(x)))) ** 2
    freqs = np.fft.rfftfreq(len(x), 1.0 / sr)

    def power(k: int) -> float:
        band = (freqs >= k * hz * 0.97) & (freqs <= k * hz * 1.03)
        return float(spectrum[band].sum())

    fundamental = max(power(1), 1e-30)
    return np.array([max(floor_db, 10.0 * np.log10(max(power(k), 1e-30) / fundamental)) for k in range(2, count + 1)])


class OscWTShapeAnalyzer(BaseAnalyzer):
    """How far a setting moves the partials of a wavetable sound against its reference (#409).

    The measure of the warp tests (the correlation of two spectra) read 2.3 dB
    for a fold in the engine capture and 13.8 dB for the same sound through
    the loopback. Here every partial is held against the same partial of the
    reference recording: the largest change, in dB.
    """

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        steady = _steady(signal, sr)
        hz = float(ctx.get("expected_freq", 261.63))
        rms = float(_rms_db(steady))
        ref = ctx.get("ref_signal")
        if ref is None:
            return {"partial_shift_db": 0.0, "rms_db": rms, "is_reference": True, "detail": f"reference RMS={rms:.1f}dB"}
        ref_steady = _steady(ref, sr) if len(ref) > len(steady) * 0.5 else ref
        mine = partial_levels_db(steady, sr, hz)
        theirs = partial_levels_db(ref_steady, sr, hz)
        shifts = np.abs(mine - theirs)
        at = int(np.argmax(shifts))
        return {
            "partial_shift_db": float(shifts[at]),
            "shifted_partial": at + 2,
            "rms_db": rms,
            "detail": f"partial {at + 2} moved by {shifts[at]:.1f}dB against the reference ({theirs[at]:.1f} -> {mine[at]:.1f}dB re fundamental) RMS={rms:.1f}dB",
        }

    def score(self, metrics: dict) -> int:
        if metrics.get("rms_db", -200) < -60:
            return 3
        if metrics.get("is_reference"):
            return 9
        shift = metrics.get("partial_shift_db", 0.0)
        return 10 if shift > 20 else 9 if shift > 12 else 8 if shift > 6 else 5 if shift > 3 else 3


class OscWTAliasAnalyzer(BaseAnalyzer):
    """How far what folds back lies below the tone, for a wavetable note high up (#409)."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers.objective.distortion import measure_aliasing
        steady = _steady(signal, sr)
        expected = float(ctx.get("expected_freq", 0.0))
        alias = measure_aliasing(steady, sr, expected if expected > 1e-3 else None)
        rejection = float(alias.get("rejection_db", 0.0))
        rms = float(_rms_db(steady))
        return {
            "aliasing_rejection_db": rejection,
            "rms_db": rms,
            "detail": f"alias rejection={rejection:.1f}dB RMS={rms:.1f}dB",
        }

    def score(self, metrics: dict) -> int:
        # The hard limit of #409: more than 75 dB, or the test fails.
        r = metrics.get("aliasing_rejection_db", 0)
        return 10 if r > 90 else 9 if r > 75 else 5 if r > 60 else 3


class OscWTStabilityAnalyzer(BaseAnalyzer):
    """Analyze wavetable spectral stability for harsh waveforms (saw/square blends).

    WP-185: OscWTMorphAnalyzer uses detect_clicks() which flags periodic steep
    slopes (Gibbs phenomenon) in band-limited saw/square as "clicks". This analyzer
    measures what actually matters for harsh WT blends:
    - Spectral stability over time (centroid std)
    - Cycle-to-cycle consistency (no non-periodic anomalies)
    - Signal presence (RMS > threshold)

    Does NOT use detect_clicks() — periodic waveform steepness is expected, not a bug.
    """

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers.objective import held_centroid
        steady = _steady(signal, sr)

        # 1. Spectral stability: centroid variance across time chunks
        chunk_size = max(2048, sr // 10)
        n_chunks = len(steady) // chunk_size
        if n_chunks >= 3:
            centroids = []
            for i in range(n_chunks):
                chunk = steady[i * chunk_size:(i + 1) * chunk_size]
                centroids.append(held_centroid(chunk, sr))
            centroid_std = float(np.std(centroids))
            centroid_mean = float(np.mean(centroids))
            smoothness = 1.0 - min(centroid_std / max(centroid_mean, 1), 1.0)
        else:
            smoothness = 0.5
            centroid_std = 0
            centroid_mean = 0

        # 2. Cycle-to-cycle RMS consistency (detect non-periodic anomalies)
        rms_db = float(_rms_db(steady))
        cycle_rms_values = []
        carrier = ctx.get("carrier_freq", 261.63)
        cycle_len = int(sr / carrier) if carrier > 0 else 512
        for i in range(0, len(steady) - cycle_len, cycle_len):
            cycle = steady[i:i + cycle_len]
            cycle_rms_values.append(float(np.sqrt(np.mean(cycle ** 2))))
        cycle_rms_std = float(np.std(cycle_rms_values)) if len(cycle_rms_values) >= 3 else 0
        cycle_rms_mean = float(np.mean(cycle_rms_values)) if cycle_rms_values else 1e-10
        cycle_consistency = 1.0 - min(cycle_rms_std / max(cycle_rms_mean, 1e-10), 1.0)

        return {
            "morph_smoothness": float(smoothness),
            "centroid_std_hz": float(centroid_std),
            "cycle_consistency": float(cycle_consistency),
            "rms_db": float(rms_db),
            "detail": f"smooth={smoothness:.2f} cycle_cons={cycle_consistency:.3f} rms={rms_db:.1f}dB",
        }

    def score(self, metrics: dict) -> int:
        s = metrics.get("morph_smoothness", 0)
        cc = metrics.get("cycle_consistency", 0)
        rms = metrics.get("rms_db", -200)
        if rms < -60:
            return 3  # No signal
        if s > 0.7 and cc > 0.95:
            return 9
        if s > 0.3 and cc > 0.8:
            return 8
        return 5 if s > 0.1 else 3


FM_LINES = (1, 3, 5)  # at a ratio of 2 to 1 the lines are the odd multiples of the note


def fm_lines(signal: np.ndarray, sr: int, hz: float) -> list[float]:
    """The amplitudes of the lines FM_LINES of a held FM note at `hz`."""
    from ..analyzers.objective.harmonics import KAISER_BETA
    x = signal.astype(np.float64)
    window = np.kaiser(len(x), KAISER_BETA)
    turn = -2j * np.pi * hz * np.arange(len(x)) / sr
    return [2.0 * float(abs(np.sum(x * window * np.exp(k * turn)))) / float(np.sum(window)) for k in FM_LINES]


class OscFMAnalyzer(BaseAnalyzer):
    """Analyze FM synthesis ratio accuracy via sideband analysis; two oscillators of it each against the other."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        if ctx.get("fm_pair"):
            return self._pair(_steady(signal, sr), sr, float(ctx["carrier_freq"]), float(ctx["fm_pair"]))
        from ..analyzers.objective import find_spectral_peaks
        steady = _steady(signal, sr)
        carrier = ctx.get("carrier_freq", 440)
        mod_ratio = ctx.get("mod_ratio", 2.0)
        mod_freq = carrier * mod_ratio

        peaks = find_spectral_peaks(steady, sr, min_height_dB=at_voice_level(-40), min_distance_hz=30)
        peak_freqs = sorted([p[0] for p in peaks])

        # Find carrier peak
        carrier_found = any(abs(pf - carrier) < 20 for pf in peak_freqs)

        # Check expected sidebands at carrier ± n*mod_freq
        expected_sb = []
        for n in range(1, 5):
            expected_sb.append(carrier + n * mod_freq)
            expected_sb.append(carrier - n * mod_freq)
        expected_sb = [f for f in expected_sb if 20 < f < sr / 2]

        found = 0
        tolerance = max(20, mod_freq * 0.03)
        for ef in expected_sb[:6]:
            for pf in peak_freqs:
                if abs(pf - ef) < tolerance:
                    found += 1
                    break

        ratio_error = 0.0
        if len(peak_freqs) >= 2 and carrier_found:
            # WP-185: Use sideband position accuracy instead of median peak spacing.
            # Median spacing fails for integer ratios >= 3 because PM reflections
            # create a full harmonic series (spacing = carrier freq, not mod_freq).
            position_errors = []
            for ef in expected_sb[:6]:
                best_dist = min((abs(pf - ef) for pf in peak_freqs), default=ef)
                if best_dist < tolerance:
                    position_errors.append(best_dist / mod_freq * 100 if mod_freq > 0 else 0)
            if position_errors:
                ratio_error = float(np.mean(position_errors))
            elif found == 0:
                # No sidebands found — fall back to median spacing
                spacings = np.diff(peak_freqs)
                if len(spacings) > 0:
                    median_spacing = float(np.median(spacings))
                    actual_ratio = median_spacing / carrier if carrier > 0 else 0
                    ratio_error = abs(actual_ratio - mod_ratio) / mod_ratio * 100
                else:
                    ratio_error = 100.0

        return {"ratio_error_pct": float(ratio_error), "carrier_found": carrier_found,
                "sideband_count": int(found), "expected_sidebands": int(min(len(expected_sb), 6)),
                "detail": f"ratio_err={ratio_error:.1f}% carrier={'OK' if carrier_found else 'MISS'} sb={found}/{min(len(expected_sb), 6)}"}

    @staticmethod
    def _pair(steady: np.ndarray, sr: int, carrier: float, apart: float) -> dict:
        """The same operators on two oscillators, `apart` in pitch: each line of the one has its like at the other."""
        from ..core.reading import at_most
        ones, twos = (fm_lines(steady, sr, hz) for hz in (carrier, apart * carrier))
        off = [20.0 * float(np.log10(max(two, 1e-12) / max(one, 1e-12))) for one, two in zip(ones, twos)]
        worst = max(off, key=abs)
        reading = at_most("a line of oscillator 2 against the same one of oscillator 1", abs(worst), nine=1.0, ten=0.5, unit="dB",
                          where="src/engine/engine.zig (the operators of each oscillator), src/dsp/engines/fm_engine.zig",
                          hint="lines " + ", ".join(f"{k}: {db:+.2f} dB" for k, db in zip(FM_LINES, off))
                          + "; far down, oscillator 2 does not play at its own pitch")
        return {"pair_off_db": worst, "loudest_line": max(ones), **_score_of([reading], "two oscillators of FM")}

    def score(self, metrics: dict) -> float:
        if "pair_off_db" in metrics:
            return metrics["reading_score"] if metrics["loudest_line"] > 1e-3 else 0
        if not metrics.get("carrier_found"):
            return 3
        err = metrics.get("ratio_error_pct", 100)
        return 9 if err < 1 else 8 if err < 5 else 5 if err < 15 else 3


# ══════════════════════════════════════════════════════════════
# Gruppe 4: Messinfrastruktur + Robustheit (4 Analyzer)
# ══════════════════════════════════════════════════════════════

class OscLoudnessAnalyzer(BaseAnalyzer):
    """Measure LUFS loudness (EBU R128) — for A/B normalization."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        lufs_mom = _lufs_momentary(signal, sr)
        lufs_sh = _lufs_short(signal, sr)
        tp = _true_peak(signal, sr)
        return {"lufs_momentary": float(lufs_mom), "lufs_short": float(lufs_sh),
                "true_peak_dbtp": float(tp),
                "detail": f"LUFS mom={lufs_mom:.1f} short={lufs_sh:.1f} peak={tp:.1f}dBTP"}

    def score(self, metrics: dict) -> int:
        # Measurement analyzer — always 8 (no pass/fail, used for normalization)
        lufs = metrics.get("lufs_momentary", -100)
        if lufs < -60:
            return 3  # no signal
        return 8


class OscEngineSwitchAnalyzer(BaseAnalyzer):
    """An oscillator's engine switched under a held note: what the switch does to the sound.

    The switch falls in the middle of the take (oscillators.rec_engine_switch).
    Measured there: a burst above 6 kHz (a jump of the wave), a dip or a
    spike of the level, and a step of the mean. Until 2026-11-25 the
    engine was switched before the note began; the take held one engine
    throughout and this analyzer found a 9 in it (audit, K1).
    """

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from scipy.signal import butter, sosfiltfilt

        from ..core.reading import at_least, at_most

        x = np.asarray(signal, dtype=np.float64)
        f0 = float(ctx.get("expected_hz", 261.6256))
        mid = len(x) // 2
        around = int(0.2 * sr)            # the switch is sent to a few hundredths of a second
        if mid - around - int(0.3 * sr) < 0:
            raise ValueError("the take is too short to hold a switch in its middle")
        signal_rms = float(np.sqrt(np.mean(x ** 2) + 1e-30))
        where = "src/engine/engine.zig (the engine of an oscillator changing under a note)"

        # 1: the loudest millisecond above 6 kHz around the switch that
        # stands out of the sound before and after it.
        hp = sosfiltfilt(butter(6, 6000.0, btype="high", fs=sr, output="sos"), x)
        win = int(0.001 * sr)
        count = len(hp) // win
        level = np.sqrt(np.mean(hp[:count * win].reshape(count, win) ** 2, axis=1) + 1e-30)
        lo, hi = (mid - around) // win, (mid + around) // win
        before = float(np.median(level[lo - 100:lo]))
        after = float(np.median(level[hi:hi + 100]))
        context = max(before, after)
        top = float(level[lo:hi].max())
        # A window that does not stand out of the sound around it is that sound, not a burst.
        burst_db = 20.0 * np.log10(top / signal_rms) if top > 2.0 * context else -200.0

        # 2: the level in windows of four periods (their level does not
        # depend on where in the period they begin), a millisecond apart.
        span = int(round(4.0 * sr / f0))
        power = np.convolve(x ** 2, np.ones(span) / span, mode="valid")
        rms_db = 10.0 * np.log10(power + 1e-30)
        centre = mid - span // 2
        zone = rms_db[centre - around:centre + around]
        side_before = float(np.median(rms_db[centre - around - int(0.3 * sr):centre - around]))
        side_after = float(np.median(rms_db[centre + around:centre + around + int(0.3 * sr)]))
        dip_db = float(zone.min() - min(side_before, side_after))
        spike_db = float(zone.max() - max(side_before, side_after))

        # 3: a step of the mean across the switch.
        half = int(0.3 * sr) // span * span
        mean_before = float(np.mean(x[mid - around - half:mid - around]))
        mean_after = float(np.mean(x[mid + around:mid + around + half]))
        dc_step_db = 20.0 * np.log10(max(abs(mean_after - mean_before), 1e-12) / signal_rms)

        readings = [
            # 60 dB under a sound heard at 80 dB SPL is 20 dB SPL between 6
            # and 20 kHz, near the threshold of hearing there (transient.py).
            at_most("loudest millisecond above 6 kHz at the switch, against the sound", burst_db,
                    nine=-60.0, ten=-80.0, unit="dB", where=where,
                    hint="the wave jumps where one engine takes over from the other: cross-fade them"),
            # A change of level of 1 dB is about what is just heard.
            at_least("lowest level at the switch, against the quieter side of it", dip_db,
                     nine=-1.0, ten=-0.3, unit="dB", where=where, hint="a gap between the two engines"),
            at_most("highest level at the switch, against the louder side of it", spike_db,
                    nine=1.0, ten=0.3, unit="dB", where=where, hint="both engines sound at once, at full level"),
            at_most("step of the mean across the switch, against the sound", dc_step_db,
                    nine=-40.0, ten=-60.0, unit="dB", where=where),
        ]
        return {"burst_db": burst_db, "dip_db": dip_db, "spike_db": spike_db, "dc_step_db": dc_step_db,
                "level_change_db": side_after - side_before, **_score_of(readings, "engine switch")}

    def score(self, metrics: dict) -> float:
        return metrics["reading_score"]


class OscDCTrapAnalyzer(BaseAnalyzer):
    """Analyze DC offset and low-frequency buildup from asymmetric operations."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        steady = _steady(signal, sr)
        dc = abs(float(np.mean(steady)))

        # LF buildup: energy below 30Hz relative to total
        from ..analyzers.objective import measure_band_rms
        lf_rms = measure_band_rms(steady, sr, 1, 30)
        total_rms = _rms_db(steady)
        lf_buildup = lf_rms - total_rms if total_rms > -100 else 0

        return {"dc_offset": float(dc), "lf_buildup_db": float(lf_buildup),
                "total_rms_db": float(total_rms),
                "detail": f"DC={dc:.5f} LF_buildup={lf_buildup:.1f}dB RMS={total_rms:.1f}dB"}

    def score(self, metrics: dict) -> int:
        dc = metrics.get("dc_offset", 1)
        lf = metrics.get("lf_buildup_db", 0)
        if dc < at_voice_gain(0.001) and lf < -40:
            return 9
        if dc < at_voice_gain(0.01) and lf < -20:
            return 8
        return 5 if dc < at_voice_gain(0.05) else 3


class OscMPEAnalyzer(BaseAnalyzer):
    """The note played with expression on the pitch and level it asks for, the other one left alone.

    Until 2026-12-10 these takes sent no expression, and were asked for a
    steady pitch and no clicks: an engine deaf to MPE passed. The limits are
    those of voice_range 11 to 13 over the loop, for the same requirement;
    they hold on both paths, as three voices that beat and a moving filter
    leave the reading itself 0.6 ct and 0.05 dB (analyzers/expression.py).
    """

    OWN = {"ct": (3.0, 1.0), "dB": (0.15, 0.05)}
    OTHER = {"ct": (2.0, 0.5), "dB": (0.1, 0.03)}
    WHERE = "src/engine/mpe.zig, src/engine/voice_mod.zig (a member channel's bend, pressure and slide)"
    WHEN = ("before", "after the first change", "after the second")

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers import expression
        from ..analyzers.chord_notes import KEPT_WITHIN_DB, LEVEL_TOP_DB
        from ..core.reading import near
        plain = ctx.get("ref_signal")
        if plain is None:
            # The measure itself (any other take without it does not come here): both notes have to be there.
            found = expression.read(signal, signal, sr, ctx["hz"], ctx["detune_ct"], ctx["played"])
        else:
            found = expression.read(signal, plain, sr, ctx["hz"], ctx["detune_ct"], ctx["played"])
        if not found["ok"]:
            return {"readings": [], "reading_score": 0.0, "detail": found["why"]}
        apart = max((row["apart_db"] for row in found["stretches"]), key=abs)
        # As for the notes of a chord of one velocity: without it, a note too soft in both takes would be as it should.
        readings = [near("without expression: the upper note against the lower", apart, 0.0, nine=KEPT_WITHIN_DB, ten=LEVEL_TOP_DB,
                         unit="dB", where="src/dsp/voice_manager.zig (two notes struck alike)")]
        for when, row, (cents, db) in zip(self.WHEN, found["stretches"], ctx["played"]):
            for note, limits, asked in ((0, self.OWN, (cents, db)), (1, self.OTHER, (0.0, 0.0))):
                for unit, off, target in (("ct", row["cents"][note], asked[0]), ("dB", row["db"][note], asked[1])):
                    nine, ten = limits[unit]
                    readings.append(near(f"{when}: {'the note played' if note == 0 else 'the other note'}", target + off, target,
                                         nine=nine, ten=ten, unit=unit, where=self.WHERE,
                                         hint="a member channel's expression is its note's, and no other's"))
        return _readings(readings)

    def score(self, metrics: dict) -> float:
        return metrics["reading_score"]


# ══════════════════════════════════════════════════════════════
# Gruppe 4: Phase 5 Analyzer (O18, O20, O21)
# ══════════════════════════════════════════════════════════════

class OscSubOscAnalyzer(BaseAnalyzer):
    """Analyze sub-oscillator: signal presence + frequency tracking."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers.objective import measure_spectral_centroid
        steady = _steady(signal, sr)
        rms = _rms_db(steady)
        centroid = measure_spectral_centroid(steady, sr)
        expected_freq = ctx.get("expected_sub_freq", 130.81)
        has_signal = rms > at_voice_level(-50)
        # The sub is the lowest partial of the mix, and it has to sit on its
        # frequency. This used to be judged by the spectral centroid (below
        # 50 times the sub frequency), which says nothing about where the sub
        # is, and which only held because the suite measured through a
        # lowpass: a square below a saw has its centroid at 60 times the sub
        # frequency without one.
        sub_hz, sub_rel_db = self._lowest_partial(steady, sr, expected_freq)
        off_cents = 1200.0 * float(np.log2(sub_hz / expected_freq)) if sub_hz > 0 else 9999.0
        freq_ok = bool(has_signal and abs(off_cents) <= 20.0 and sub_rel_db >= -30.0)
        return {
            "rms_db": float(rms), "centroid_hz": float(centroid),
            "expected_sub_freq": float(expected_freq),
            "sub_hz": float(sub_hz), "sub_off_cents": float(off_cents), "sub_rel_db": float(sub_rel_db),
            "has_signal": has_signal, "freq_ok": freq_ok,
            "detail": (
                f"RMS={rms:.1f}dB sub={sub_hz:.1f}Hz ({off_cents:+.0f}ct of {expected_freq:.1f}Hz, "
                f"{sub_rel_db:.0f}dB below the strongest partial) centroid={centroid:.0f}Hz"
            ),
        }

    @staticmethod
    def _lowest_partial(steady: np.ndarray, sr: int, expected_freq: float) -> tuple[float, float]:
        """Frequency of the lowest partial that stands out, and its level against the strongest one.

        Everything from 60 % of the expected frequency upwards is looked at,
        so a sub an octave too high is found where it is, and one that is
        missing shows the oscillator above it instead.
        """
        mono = steady if steady.ndim == 1 else steady.mean(axis=1)
        n = len(mono)
        if n < 4096:
            return 0.0, -200.0
        spectrum = np.abs(np.fft.rfft(mono * np.hanning(n)))
        log_mag = 20.0 * np.log10(spectrum + 1e-12)
        strongest = float(np.max(log_mag))
        hz_per_bin = sr / n
        first = max(2, int(0.6 * expected_freq / hz_per_bin))
        for idx in range(first, len(log_mag) - 1):
            is_peak = log_mag[idx] >= log_mag[idx - 1] and log_mag[idx] > log_mag[idx + 1]
            if is_peak and log_mag[idx] >= strongest - 40.0:
                return _parabolic_peak(log_mag, idx) * hz_per_bin, float(log_mag[idx]) - strongest
        return 0.0, -200.0

    def score(self, metrics: dict) -> int:
        if not metrics.get("has_signal"):
            return 3
        return 9 if metrics.get("freq_ok") else 5


class OscStereoAnalyzer(BaseAnalyzer):
    """Analyze stereo behavior: pan law, width, mono compatibility, decorrelation."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        if signal.ndim == 2 and signal.shape[1] >= 2:
            left = _steady(signal[:, 0], sr)
            right = _steady(signal[:, 1], sr)
        else:
            left = right = _steady(signal, sr)

        min_len = min(len(left), len(right))
        left, right = left[:min_len], right[:min_len]

        if min_len > 0 and np.std(left) > 1e-10 and np.std(right) > 1e-10:
            corr = float(np.corrcoef(left, right)[0, 1])
        else:
            corr = 1.0
        width = max(0.0, 1.0 - abs(corr))

        mono = (left + right) * 0.5
        mono_rms = _rms_db(mono)
        stereo_rms = max(_rms_db(left), _rms_db(right))
        mono_loss = mono_rms - stereo_rms

        l_rms = _rms_db(left)
        r_rms = _rms_db(right)
        lr_diff = r_rms - l_rms

        test_type = ctx.get("test_type", "generic")
        return {
            "stereo_width": float(width), "mono_loss_db": float(mono_loss),
            "lr_diff_db": float(lr_diff), "correlation": float(corr),
            "test_type": test_type,
            "detail": f"width={width:.2f} mono_loss={mono_loss:.1f}dB LR={lr_diff:+.1f}dB corr={corr:.3f}",
        }

    def score(self, metrics: dict) -> int:
        tt = metrics.get("test_type", "generic")
        ml = metrics.get("mono_loss_db", -99)
        w = metrics.get("stereo_width", 0)
        corr = metrics.get("correlation", 1.0)
        lr = abs(metrics.get("lr_diff_db", 0))

        if tt == "pan_law":
            return 9 if 1 < lr < 20 else 8 if lr > 0.5 else 5
        elif tt == "mono":
            return 9 if ml > -1 else 8 if ml > -3 else 5
        elif tt == "wide":
            return 9 if w > 0.3 and ml > -3 else 8 if w > 0.1 else 5
        elif tt == "decorr":
            return 9 if corr < 0.3 else 8 if corr < 0.7 else 5
        return 8 if ml > -3 else 5


class OscPerfAnalyzer(BaseAnalyzer):
    """Analyze performance: health, clicks, stability, CPU timing, denormal check."""

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers.objective import detect_clicks, audio_health_check
        from pathlib import Path
        steady = _steady(signal, sr)
        rms = _rms_db(steady)
        health = audio_health_check(signal, sr)
        click_result = detect_clicks(steady, sr)
        click_events = click_result.get("clicks", [])
        hard_clicks = [c for c in click_events if c.get("type") != "onset_unexpected"]
        periodic_count = 0
        if ctx.get("allow_periodic_spikes"):
            delta_clicks = [c for c in hard_clicks if c.get("type") == "delta_spike"]
            if len(delta_clicks) >= 4:
                samples = np.array([int(c["sample"]) for c in delta_clicks], dtype=np.int64)
                diffs = np.diff(samples)
                if diffs.size:
                    median_diff = float(np.median(diffs))
                    multiples = np.clip(np.rint(diffs / max(median_diff, 1.0)), 1.0, 4.0)
                    periodic_ok = np.abs(diffs - median_diff * multiples) <= 3.0
                    expected_hz = float(ctx.get("expected_freq", 0.0))
                    if expected_hz > 1e-3:
                        expected_period = sr / expected_hz
                        periodic_ok = np.logical_and(
                            periodic_ok,
                            np.logical_and(diffs >= expected_period * 0.5, diffs <= expected_period * 4.5),
                        )
                    periodic_mask = np.zeros(len(delta_clicks), dtype=bool)
                    periodic_mask[0] = True
                    periodic_mask[1:] = periodic_ok
                    periodic_count = int(np.sum(periodic_mask))
                    hard_clicks = [
                        c for c, keep in zip(delta_clicks, ~periodic_mask) if keep
                    ] + [c for c in hard_clicks if c.get("type") != "delta_spike"]
        onset_only = max(0, click_result.get("click_count", len(click_events)) - len(hard_clicks))
        has_nan = not is_finite(health)
        is_denormal = ctx.get("denormal_check", False)

        if is_denormal:
            tail = signal[int(len(signal) * 0.7):]
            tail_rms = _rms_db(tail)
            # What is left of a note after it was let go: a ceiling, 9 dB lower with the voice.
            stable = tail_rms < at_voice_level(-60)
        else:
            stable = rms > -60 and not has_nan

        # Load CPU timing from capture phase (saved as JSON); the latency is
        # what is queued in front of the converter, it was shown as "cpu" (#538).
        latency_ms = 0.0
        cpu_load = 0.0
        rec_name = ctx.get("perf_rec_name", "")
        try:
            import json
            from ..core.capture import WAV_DIR
            from ..core.window_takes import file_name
            cpu_file = WAV_DIR / f"{file_name(rec_name)}_cpu.json"
            if cpu_file.exists():
                cpu_data = json.loads(cpu_file.read_text())
                latency_ms = cpu_data.get("latency_ms_avg", 0.0)
                cpu_load = cpu_data.get("cpu_load_avg", 0.0)
        except Exception:
            pass

        detail = (
            f"RMS={rms:.1f}dB clicks={len(hard_clicks)} onset_only={onset_only} periodic={periodic_count} "
            f"NaN={has_nan} stable={stable}"
        )
        if latency_ms > 0:
            detail += f" load={cpu_load:.1%} latency={latency_ms:.2f}ms"
        found = {}
        if ctx.get("held_hz"):
            found = _step_in_held_note(ctx.get("held_sides", signal), sr, ctx["held_hz"], *ctx.get("held_with", ()))
        if found:
            detail += f" {found['step_detail']}"

        return {
            "rms_db": float(rms), "click_count": int(len(hard_clicks)),
            "onset_only_count": int(onset_only),
            "periodic_count": int(periodic_count),
            "has_nan": has_nan, "stable": stable,
            "latency_ms": float(latency_ms), "cpu_load": float(cpu_load),
            "detail": detail, **found,
        }

    def score(self, metrics: dict) -> int:
        if metrics.get("has_nan"):
            return 3
        if not metrics.get("stable"):
            return 5
        if "step_score" in metrics:
            return metrics["step_score"]
        c = metrics.get("click_count", 99)
        return 9 if c == 0 else 8 if c <= 1 else 5


class _Computed(BaseAnalyzer):
    """Takes of a wavetable whose sound is known before (a series set, the position on its way) against it; the others as before."""

    def __init__(self, others: BaseAnalyzer):
        self.others = others

    def analyze(self, signal: np.ndarray, sr: int, **ctx) -> dict:
        from ..analyzers import expression, wt_takes
        if "series" in ctx:
            return _readings(wt_takes.read_series(signal, sr, ctx["hz"], ctx["series"]))
        if "course" in ctx:
            onset = expression.onset_of(signal)
            if onset is None:
                return {"readings": [], "reading_score": 0.0, "detail": "silent"}
            try:
                return _readings(wt_takes.read_course(signal, sr, ctx["hz"], onset / sr, *ctx["course"]))
            except wt_takes.CutShort as why:
                return {"readings": [], "reading_score": 0.0, "detail": str(why)}
        return self.others.analyze(signal, sr, **ctx)

    def score(self, metrics: dict) -> float:
        return metrics["reading_score"] if "reading_score" in metrics else self.others.score(metrics)


# ══════════════════════════════════════════════════════════════
# OSC_ATOMIC_ANALYZERS — maps group IDs to analyzer instances
# ══════════════════════════════════════════════════════════════

OSC_ATOMIC_ANALYZERS = {
    # Phase 0 Basis (O1-O9)
    "O1-Pitch": OscPitchAnalyzer(),
    "O2-SineTHD": OscTHDAnalyzer(),
    "O3-Aliasing": OscAliasingAnalyzer(),
    "O4-Drift": OscDriftAnalyzer(),
    "O5-DCOffset": OscDCOffsetAnalyzer(),
    "O6-Supersaw": OscUnisonAnalyzer(),
    "O7-ClickFree": OscClickAnalyzer(),
    "O8-NoiseFloor": OscNoiseFloorAnalyzer(),
    "O9-WaveChar": OscSpectralCharAnalyzer(),
    # Phase 1 Features (O10-O13)
    "O10-HardSync": OscSyncAnalyzer(),
    "O11-CrossMod": OscCrossModAnalyzer(),
    "O12-MultiOsc": OscMixAnalyzer(),
    "O13-Warp": OscWarpAnalyzer(),
    # Phase 3 Unison (O14)
    "O14-Unison": OscUnisonAnalyzer(),
    # Phase 4 WT+FM (O15-O16)
    "O15-Wavetable": _Computed(OscWTMorphAnalyzer()),
    "O15b-WTStability": _Computed(OscWTStabilityAnalyzer()),
    "O15c-WTShape": OscWTShapeAnalyzer(),
    "O15d-WTAlias": OscWTAliasAnalyzer(),
    "O16-FM": OscFMAnalyzer(),
    # Phase 5 Noise/Sub/Phase/Stereo/Perf (O17-O21)
    "O17-Noise": OscNoiseColorAnalyzer(),
    "O18-SubOsc": OscSubOscAnalyzer(),
    "O19-Phase": OscPhaseAnalyzer(),
    "O20-Stereo": OscStereoAnalyzer(),
    "O21-Perf": OscPerfAnalyzer(),
    # Phase 7 Robustheit (O22-O28)
    "O22-ChordPoly": OscChordPolyAnalyzer(),
    "O23-EngineSwitch": OscEngineSwitchAnalyzer(),
    "O24-MPECombo": OscMPEAnalyzer(),
    "O25-DCTrap": OscDCTrapAnalyzer(),
    "O26-BufSizeSens": OscBufSizeAnalyzer(),
    "O27-SampleRateSens": OscRateAnalyzer(),
    "O28-QuantizeMotion": OscClickAnalyzer(),
    "O29-MotionPWM": OscMotionAnalyzer(),
    "O30-MotionWarp": OscMotionAnalyzer(),
}


def get_osc_analyzer_for_group(group_name: str) -> BaseAnalyzer | None:
    """Get the analyzer for an OSC test group."""
    return OSC_ATOMIC_ANALYZERS.get(group_name)


# The level from which on the suites take a capture of the engine for silent (path_scoring.UR22_SILENT_ENGINE_DB).
SILENT_REFERENCE_DB = -80.0


def analyze_osc_recording(rec_name: str, signal: np.ndarray, sr: int,
                          group: str, **ctx) -> dict:
    """Analyze an OSC recording using the appropriate analyzer for its group.

    Returns metrics dict with 'score' and 'detail' keys. `reference`: the take this one is compared with; without
    it nothing was measured, on no path. (Several analyzers took a take without one for the reference itself, 0 dB
    from itself.)
    """
    against = ctx.pop("reference", None)
    if against is not None:
        ref = ctx.get("ref_signal")
        if ref is None or _rms_db(ref) <= SILENT_REFERENCE_DB:
            return {"score": 0.0, "detail": f"not measured: {against}, the take to compare with, is {'missing' if ref is None else 'silent'}"}
    analyzer = get_osc_analyzer_for_group(group)
    if analyzer is None:
        rms = _rms_db(signal)
        return {"rms_db": rms, "score": 8 if rms > -60 else 3,
                "detail": f"RMS={rms:.1f}dB (no analyzer for {group})"}
    return analyzer.analyze_and_score(signal, sr, **ctx)
