"""Which notes of a layer with a voice limit sound, and whether one that gives way clicks.

The take: sines struck one after another and held, more of them than the
layer may sound (`voice_limit`). Two questions, each with its own number:

- After the last strike: the level of every struck note, by projection on its
  frequency. The lowest note and the newest ones stay (VoiceManager.next_to_go);
  the others are gone.
- At each strike that makes a note give way: what stands above all notes
  (high-passed at HIGH_HZ), against one note's level. The engine fades in 4 ms
  along an S; what that and the attack of the new note leave there is computed
  for the same notes at every phase (`floor_of`), so the limit follows from the
  engine's own curves and not from a recording.
"""

from __future__ import annotations

from functools import lru_cache

import numpy as np
from scipy.signal import butter, sosfiltfilt

from .chord_notes import GONE_DB, KEPT_WITHIN_DB, hz

HIGH_HZ = 3000.0
FADE_S = 0.004          # envelope.CHOKE_S
PHASES = 32
BEFORE_S, AFTER_S = 0.025, 0.035  # around a strike: the notes of a take land within 20 ms of their plan


def stays(keys: list[int], limit: int) -> set[int]:
    """The keys that sound when all of `keys` (held, struck in this order) are struck."""
    sounding: list[int] = []
    for key in keys:
        while len(sounding) >= limit:
            lowest = min([*sounding, key])
            rest = [k for k in sounding if k != lowest] or sounding
            sounding.remove(rest[0])
        sounding.append(key)
    return set(sounding)


def level(x: np.ndarray, sr: int, freq: float) -> float:
    """The amplitude of the sine at `freq`, over the whole of `x` under a Hann window."""
    w = np.hanning(len(x))
    t = np.arange(len(x)) / sr
    return float(2.0 * abs(np.sum(x * w * np.exp(-2j * np.pi * freq * t))) / np.sum(w))


def _high(x: np.ndarray, sr: int) -> np.ndarray:
    return sosfiltfilt(butter(8, HIGH_HZ, "high", fs=sr, output="sos"), x)


@lru_cache(maxsize=256)
def _leaves(freq: float, sr: int, attack_s: float | None) -> float:
    """What one note leaves above HIGH_HZ at its worst phase, of its amplitude: fading out, or coming in over `attack_s`."""
    t = np.arange(int(0.2 * sr)) / sr - 0.1
    p = np.clip(t / FADE_S, 0.0, 1.0)
    gain = 1.0 - p * p * (3.0 - 2.0 * p) if attack_s is None else np.clip(t / attack_s, 0.0, 1.0)
    mid = slice(int(0.08 * sr), int(0.13 * sr))
    return max(float(np.abs(_high(np.sin(2 * np.pi * freq * t + phase) * gain, sr)[mid]).max())
               for phase in np.linspace(0.0, np.pi, PHASES, endpoint=False))


def floor_of(old_hz: float, new_hz: float, sr: int, attack_s: float) -> float:
    """What a note fading out and one coming in at that moment leave above HIGH_HZ, at their worst phases."""
    return _leaves(old_hz, sr, None) + _leaves(new_hz, sr, attack_s)


def read(signal: np.ndarray, sr: int, strikes: list[tuple[float, int]], end_s: float, limit: int,
         attack_s: float) -> dict:
    """`strikes`: (seconds after the first, key), held until `end_s`. The take may begin before the first."""
    x = np.asarray(signal, dtype=np.float64)
    if x.ndim > 1:
        x = x.mean(axis=1)
    keys = [k for _, k in strikes]
    peak = float(np.abs(x).max()) if len(x) else 0.0
    if peak < 1e-3:
        return {"silent": True, "ok": False, "detail": "silent"}
    first = int(np.argmax(np.abs(x) > 0.01 * peak))
    last = first + int((strikes[-1][0] + 0.1) * sr)
    stop = min(len(x), first + int((end_s - 0.02) * sr))
    held = x[last:stop]
    if len(held) < int(0.3 * sr):
        return {"silent": False, "ok": False, "detail": f"only {len(held) / sr:.2f} s held after the last note"}
    expected = stays(keys, limit)
    amplitude = {k: level(held, sr, hz(k)) for k in keys}
    bass = max(amplitude[min(keys)], 1e-9)
    levels = {k: 20.0 * np.log10(max(a, 1e-9) / bass) for k, a in amplitude.items()}
    wrong = [k for k in keys
             if (abs(levels[k]) > KEPT_WITHIN_DB if k in expected else levels[k] > GONE_DB)]

    high = np.abs(_high(x, sr))
    worst, allowed_there = -200.0, 0.0
    sounding: list[int] = []
    for at, key in strikes:
        before = set(sounding)
        sounding = sorted(stays([k for s, k in strikes if s <= at], limit))
        gone = before - set(sounding)
        if not gone:
            continue
        here = first + int(at * sr)
        found = float(high[max(0, here - int(BEFORE_S * sr)):here + int(AFTER_S * sr)].max()) / bass
        # The strikes next to this one are in the same window, each with its own attack.
        near = [k for s, k in strikes if -BEFORE_S - attack_s <= s - at <= AFTER_S]
        allowed = max(floor_of(hz(old), hz(new), sr, attack_s) for old in gone for new in near)
        over = 20.0 * np.log10(max(found, 1e-9) / allowed)
        if over > worst:
            worst, allowed_there = over, 20.0 * np.log10(allowed)
    ok = not wrong and worst <= 0.0
    return {
        "silent": False, "ok": ok, "wrong_notes": wrong, "levels_db": levels, "expected": sorted(expected),
        "click_over_db": worst, "click_allowed_db": allowed_there,
        "detail": (f"sound {[k for k in keys if levels[k] > GONE_DB]}, should {sorted(expected)}; "
                   f"above {HIGH_HZ:.0f} Hz at a steal {worst:+.1f} dB against what a fade and an attack leave "
                   f"({allowed_there:.1f} dB)"),
    }
