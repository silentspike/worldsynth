"""Where the repeats of a burst lie and how loud they are.

A short burst goes through a delay; the recording holds the burst and its
repeats. Each repeat is looked for as a copy of the burst: the lag at which
it fits best (between samples, from the three correlation values around
the best one) and the factor it is scaled by there.
"""
from __future__ import annotations

import numpy as np


def burst_onset(signal: np.ndarray, sr: int, search_s: float | None = None, rel_threshold: float = 0.05) -> int:
    """First sample of the burst: where the signal first exceeds a share of its peak."""
    signal = np.asarray(signal, dtype=np.float64)
    end = len(signal) if search_s is None else min(len(signal), int(search_s * sr))
    peak = float(np.max(np.abs(signal[:end]))) if end else 0.0
    if peak <= 0.0:
        raise ValueError("no burst: the recording is silent")
    return int(np.argmax(np.abs(signal[:end]) > peak * rel_threshold))


def burst_start(signal: np.ndarray, sr: int) -> int:
    """Where a template of the burst begins: a millisecond before its onset, so the attack is whole."""
    return max(0, burst_onset(signal, sr) - int(0.001 * sr))


def find_repeats(signal: np.ndarray, sr: int, delay_s: float, count: int, burst_s: float = 0.06,
                 search_s: float = 0.004, template: np.ndarray | None = None, onset: int | None = None,
                 expected_s: list[float] | None = None) -> list[dict]:
    """The first `count` repeats of the burst at the start of `signal`.

    `delay_s` is where a repeat is expected after the one before; each is
    searched within `search_s` of n times that, or of the times after the
    burst given in `expected_s` (a ping-pong puts every other repeat on
    the other side). `template` and `onset` take the burst from elsewhere
    (another channel). Returns for each repeat
    `delay_s` (after the burst), `gain` (the factor against the burst),
    `gain_db` and `fit` (1 for an exact scaled copy).
    """
    signal = np.asarray(signal, dtype=np.float64)
    if onset is None:
        onset = burst_start(signal, sr)
    length = int(burst_s * sr)
    if template is None:
        template = signal[onset:onset + length]
    template = np.asarray(template, dtype=np.float64)
    energy = float(np.dot(template, template))
    if energy <= 0.0:
        raise ValueError("no burst: its template is silent")
    reach = int(search_s * sr)
    repeats = []
    places = [n * delay_s for n in range(1, count + 1)] if expected_s is None else list(expected_s)
    for n, place in enumerate(places, 1):
        centre = onset + int(round(place * sr))
        lags = np.arange(centre - reach, centre + reach + 1)
        lags = lags[(lags >= 0) & (lags + len(template) <= len(signal))]
        if len(lags) < 3:
            break
        corr = np.array([np.dot(template, signal[lag:lag + len(template)]) for lag in lags])
        best = int(np.argmax(np.abs(corr)))
        best = min(max(best, 1), len(corr) - 2)
        left, mid, right = corr[best - 1], corr[best], corr[best + 1]
        curve = left - 2.0 * mid + right
        shift = 0.0 if curve == 0.0 else 0.5 * (left - right) / curve
        shift = float(np.clip(shift, -1.0, 1.0))
        peak = mid - 0.25 * (left - right) * shift
        lag = lags[best]
        segment = signal[lag:lag + len(template)]
        seg_energy = float(np.dot(segment, segment))
        gain = peak / energy
        repeats.append({
            "n": n,
            "delay_s": (lag + shift - onset) / sr,
            "delay_samples": lag + shift - onset,
            "gain": gain,
            "gain_db": 20.0 * np.log10(max(abs(gain), 1e-12)),
            "fit": float(abs(mid) / np.sqrt(energy * seg_energy)) if seg_energy > 0.0 else 0.0,
        })
    return repeats


def level_db(signal: np.ndarray) -> float:
    """RMS in dB re full scale; -300 for silence."""
    signal = np.asarray(signal, dtype=np.float64)
    if len(signal) == 0:
        return -300.0
    return float(10.0 * np.log10(max(float(np.mean(signal * signal)), 1e-30)))


def round_gain_db(repeats: list[dict], first: int = 1, last: int | None = None) -> float:
    """By how many dB one repeat differs from the one before: the slope of the gains over n."""
    chosen = [r for r in repeats if r["n"] >= first and (last is None or r["n"] <= last)]
    if len(chosen) < 2:
        raise ValueError("a round gain needs two repeats at least")
    n = np.array([r["n"] for r in chosen], dtype=np.float64)
    g = np.array([r["gain_db"] for r in chosen], dtype=np.float64)
    return float(np.polyfit(n, g, 1)[0])


def one_pole_lowpass_db(freq_hz: float, corner_hz: float, sr: int) -> float:
    """Level of `freq_hz` after y += a (x - y) with a = 1 - exp(-2 pi corner / sr)."""
    a = 1.0 - np.exp(-2.0 * np.pi * corner_hz / sr)
    w = 2.0 * np.pi * freq_hz / sr
    return float(20.0 * np.log10(a / np.sqrt(1.0 + (1.0 - a) ** 2 - 2.0 * (1.0 - a) * np.cos(w))))
