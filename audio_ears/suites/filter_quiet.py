"""22-NoiseFloor and 24-DynRange: what a filter gives of its own, and what it puts beside a soft tone.

The engine's own recordings are held against the threshold of hearing
(core/quiet.py). The UR22 copies cannot get there, as the loop's own noise
stands 20 to 30 dB over it: they are held against the loop at rest, recorded
in the same run. A dB more than that means a noise of the filter 6 dB under
the loop's.
"""
from __future__ import annotations

from collections.abc import Callable, Mapping, Sequence

import numpy as np

from ..core.quiet import HEARD_DBFS_A, beside_tone_dbfs_a, level_dbfs_a
from .filter_limits import SILENCE_S, SOUNDING_DB, SOUNDING_S

Take = tuple[np.ndarray, int]

TONE_MIDI = 83
TONE_HZ = 987.77
# The range of a converter is read beside a tone at -60 dBFS. The oscillator's
# level for it; a comb and a formant filter give the tone their own level.
TONE_LEVEL = 0.0083
TONE_BETWEEN_DBFS = (-72.0, -48.0)
OVER_THE_LOOP_DB = 1.0
# A bound of 1 dB over the loop at rest means something only while the loop
# itself stands still by half of that.
REST_SCATTER_DB = 0.5
RESTS = 5


def is_rest(name: str) -> bool:
    """Whether a recording is one of the loop at rest: no note, nothing to hear."""
    return "_rest_" in name


def among(takes: Sequence[str], prefix: str) -> list[str]:
    """The takes with the loop at rest before, among and after them: it is known to stand still for all of them."""
    order: list[str] = []
    for k in range(RESTS):
        order.append(f"{prefix}_rest_{k + 1}")
        order += takes[k * len(takes) // (RESTS - 1):(k + 1) * len(takes) // (RESTS - 1)]
    return order


def _bound(rests: Sequence[Take] | None, read: Callable[[np.ndarray, int], float]) -> tuple[float | None, str]:
    """The level that may be reached, and where it comes from; None where the loop at rest gives none.

    `read` is the measure of the takes: in another band the rest would stand higher or lower by itself."""
    if rests is None:
        return HEARD_DBFS_A, "the threshold of hearing"
    levels = [read(x, sr) for x, sr in rests]
    each = ", ".join(f"{v:.2f}" for v in levels) or "no recording"
    if len(levels) < RESTS or max(levels) - min(levels) > REST_SCATTER_DB:
        return None, f"the loop at rest is not steady: {each} dBFS(A)"
    return float(np.median(levels)) + OVER_THE_LOOP_DB, f"1 dB over the middle of the loop at rest, {each}"


def _verdict(levels: Mapping[str, float], faults: list[str], rests: Sequence[Take] | None, what: str,
             read: Callable[[np.ndarray, int], float] = level_dbfs_a) -> dict:
    bound, source = _bound(rests, read)
    if faults or not levels:
        return {"detail": "; ".join(faults) or "no recording"}
    if bound is None:
        # Nothing is wrong with the filter, and nothing is known of it: no pass, and no fault either.
        return {"not_checked": source, "detail": f"NOT CHECKED: {source}"}
    name, worst = max(levels.items(), key=lambda item: item[1])
    return {"excess_db": worst - bound, "levels_dbfs_a": dict(levels),
            "detail": f"{what} at most {max(worst, -200.0):.2f} dBFS(A) ({name}), may be {bound:.2f} ({source})"}


def louder_side(judged: Mapping[str, dict]) -> dict:
    """Of the two sides the one that decides: a fault, then a side that gave no bound, then the more over its bound."""
    def order(side: str) -> float:
        its = judged[side]
        return its.get("excess_db", 1e6 if "not_checked" in its else 1e9)
    side = max(judged, key=order)
    return {**judged[side], "detail": f"{side}: {judged[side]['detail']}"}


def judge_noise_floor(takes: Mapping[str, Take], rests: Sequence[Take]) -> dict:
    """Over the loop: what each filter gives once the oscillator of its note is down (filter_limits.py has the engine's own)."""
    silent, faults = {}, []
    for name, (x, sr) in takes.items():
        level = level_dbfs_a(x[:int((SOUNDING_S - 0.1) * sr)], sr)
        if level < SOUNDING_DB:
            faults.append(f"{name} does not sound with the oscillator up ({level:.1f} dBFS(A))")
        silent[name] = level_dbfs_a(x[-int(SILENCE_S * sr):], sr)
    return _verdict(silent, faults, rests, "a silent oscillator")


def judge_dynamic_range(tones: Mapping[str, Take], rests: Sequence[Take] | None = None) -> dict:
    """What stands beside a tone at about -60 dBFS through each filter."""
    beside, faults = {}, []
    for name, (x, sr) in tones.items():
        tone, beside[name] = beside_tone_dbfs_a(x, sr, TONE_HZ)
        if not TONE_BETWEEN_DBFS[0] <= tone <= TONE_BETWEEN_DBFS[1]:
            faults.append(f"{name}: the tone stands at {tone:.1f} dBFS instead of about -60")
    return _verdict(beside, faults, rests, "beside a tone at -60 dBFS", lambda x, sr: beside_tone_dbfs_a(x, sr, TONE_HZ)[1])
