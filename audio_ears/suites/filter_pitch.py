"""23-SelfPitch: a filter that sounds by itself is an instrument: it stands on the cutoff that is set.

Judged in windows of 200 ms against the cutoff itself, with nothing shifted or
fitted: whole cycles between the first and the last time the wave rises
through its mean. The bound is the difference of pitch that can be told
between two tones of that length (Moore 1974, as quoted in Mathias, Micheyl
and Bailey, J. Acoust. Soc. Am. 127(5), 2010: 1.8 Hz at 1 kHz).

The cutoff that moves is tested in the engine itself
(src/engine/tests/filter_pitch.zig): over a connection a value arrives some
milliseconds late, and one of them is 5 cents at four octaves a second.
"""
from __future__ import annotations

from collections.abc import Mapping

import numpy as np

Take = tuple[np.ndarray, int]

HEARD_CT = 3.0
# What trembles faster than a window averages out in it. Listeners hear a 1 kHz
# tone move from a deviation of 2.3 Hz on (Moore, Mariathasan and Sek 2019,
# table 1, 2 Hz rate): 4.0 cents to either side, 2.8 as the deviation from the mean.
TREMBLE_CT = 2.8
WINDOW_S, STEP_S = 0.2, 0.05
# A filter that fell silent has no pitch.
SOUNDS_DBFS = -40.0
# The types that sound by themselves at full resonance, as the engine's test finds them.
SINGING = ("SVF", "Ladder", "Diode", "K35")
CUTOFFS_HZ = (110.0, 440.0, 1760.0, 7040.0)


def recording(name: str, hz: float) -> str:
    return f"pitch_{name}_{int(hz)}"


RECORDINGS = tuple(recording(name, hz) for name in SINGING for hz in CUTOFFS_HZ)


def cents_off(x: np.ndarray, sr: int, hz: float) -> tuple[np.ndarray, float]:
    """Each window's pitch against `hz` in cents (nan without a cycle), and the quietest window in dBFS."""
    x = np.asarray(x, float)
    size, step = int(WINDOW_S * sr), int(STEP_S * sr)
    cents, quietest = [], 200.0
    for at in range(0, len(x) - size + 1, step):
        part = x[at:at + size] - np.mean(x[at:at + size])
        quietest = min(quietest, 20.0 * np.log10(max(float(np.sqrt(np.mean(part ** 2))), 1e-10)))
        rises = np.nonzero((part[:-1] < 0.0) & (part[1:] >= 0.0))[0]
        if len(rises) < 2:
            cents.append(np.nan)
            continue
        ends = rises[[0, -1]]
        when = ends - part[ends] / (part[ends + 1] - part[ends])
        cents.append(1200.0 * np.log2((len(rises) - 1) * sr / (when[1] - when[0]) / hz))
    return np.array(cents), quietest if cents else -200.0


def tremble_ct(x: np.ndarray, sr: int, hz: float) -> float:
    """How far the pitch strays from its mean from sample to sample, in cents rms.

    Over what lies within 30 % of `hz`, falling to nothing at 40 %: a tremble of
    300 Hz at 1 kHz is in it, the harmonics and the mean are not.
    """
    x = np.asarray(x, float)
    n, settle = len(x), int(0.2 * sr)
    if n < 3 * settle:
        return float("nan")
    # What ends all at once would bend the phase at both ends of the transform.
    fade = np.sin(0.5 * np.pi * np.minimum(1.0, np.minimum(np.arange(n), np.arange(n)[::-1]) / (0.1 * sr))) ** 2
    beside = np.abs(np.fft.fftfreq(n, 1.0 / sr) - hz) / hz
    band = np.sin(0.5 * np.pi * np.clip((0.4 - beside) / 0.1, 0.0, 1.0)) ** 2
    phase = np.unwrap(np.angle(np.fft.ifft(np.fft.fft((x - np.mean(x)) * fade) * band)))
    now = np.diff(phase)[settle:-settle]
    return float(1200.0 / np.log(2.0) * np.std(now) / np.mean(now))


def judge_pitch(takes: Mapping[str, Take]) -> dict:
    """`off_ct`: the window farthest from its cutoff, `tremble_ct`: the least steady tone, over every type and cutoff.

    A type that is silent, missing or cut short gives neither.
    """
    rows, faults = {}, []
    for name in SINGING:
        for hz in CUTOFFS_HZ:
            key = recording(name, hz)
            if key not in takes:
                faults.append(f"{name} at {hz:g} Hz: no recording")
                continue
            cents, quietest = cents_off(*takes[key], hz)
            if quietest < SOUNDS_DBFS or not len(cents) or np.isnan(cents).any():
                faults.append(f"{name} at {hz:g} Hz does not sound all along (a window at {quietest:.1f} dBFS)")
                continue
            tremble = tremble_ct(*takes[key], hz)
            if not np.isfinite(tremble):
                # max() over the recordings would lose it, and a cut one pass by its pitch alone.
                faults.append(f"{name} at {hz:g} Hz: too short to judge ({len(takes[key][0]) / takes[key][1]:.2f} s)")
                continue
            offset = float(np.mean(cents))
            rows[key] = {"offset_ct": offset, "sway_ct": float(np.abs(cents - offset).max()),
                         "worst_ct": float(cents[np.argmax(np.abs(cents))]), "tremble_ct": tremble}
    if faults:
        return {"detail": "; ".join(faults), "rows": rows}
    key, worst = max(rows.items(), key=lambda item: abs(item[1]["worst_ct"]))
    sway = max(row["sway_ct"] for row in rows.values())
    least_steady, trembles = max(((k, row["tremble_ct"]) for k, row in rows.items()), key=lambda item: item[1])
    return {"off_ct": abs(worst["worst_ct"]), "sway_ct": sway, "tremble_ct": trembles, "rows": rows,
            "detail": f"at most {worst['worst_ct']:+.2f} ct off its cutoff ({key}), the steadiness within {sway:.2f} ct; may be {HEARD_CT:g}; "
                      f"trembles by {trembles:.2f} ct rms ({least_steady}), may be {TREMBLE_CT:g}"}


def by_recording(left: Mapping, right: Mapping) -> dict[str, dict]:
    """What each recording measured, of its two channels the greater of each value: the numbers its rule asks for.

    One that does not sound all along on both has none, and so no verdict.
    """
    found = {}
    for key in RECORDINGS:
        rows = [side["rows"][key] for side in (left, right) if key in side["rows"]]
        if len(rows) < 2:
            found[key] = {"detail": "does not sound all along on both channels"}
            continue
        off = max((row["worst_ct"] for row in rows), key=abs)
        tremble = max(row["tremble_ct"] for row in rows)
        found[key] = {"off_ct": abs(off), "tremble_ct": tremble,
                      "detail": f"at most {off:+.2f} ct off its cutoff, trembles by {tremble:.2f} ct rms"}
    return found


def in_tune(judged: Mapping) -> bool:
    return judged.get("off_ct", np.inf) <= HEARD_CT and judged.get("tremble_ct", np.inf) <= TREMBLE_CT


def worse_side(left: Mapping, right: Mapping) -> dict:
    """Both channels as one verdict: of each value the greater, and none that one channel does not give.

    Their sum would halve a tremble of one of them, and hide one that is silent.
    """
    off = [side.get("off_ct", np.inf) for side in (left, right)]
    found = dict(left if off[0] >= off[1] else right)
    for metric in ("off_ct", "sway_ct", "tremble_ct"):
        values = [side.get(metric) for side in (left, right)]
        if None in values:
            found.pop(metric, None)
        else:
            found[metric] = max(values)
    if left["detail"] != right["detail"]:
        found["detail"] = f"left: {left['detail']} | right: {right['detail']}"
    return found
