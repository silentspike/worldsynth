"""Whether a sound follows the key: how much of it lies on the partials of the key, and how far off they are.

A sound's oscillators may stand octaves below the key: how many is read at C4 (`octaves_down`) and held for every other
key. Nothing leans towards the key: every peak that carries energy is counted, on
a partial or beside it.
"""
from __future__ import annotations

import numpy as np

OCTAVES_DOWN = 2        # an oscillator may stand this far below the key
ON_PARTIAL_CENTS = 50.0  # nearer to a partial than to any other key's
BESIDE_CENTS = 95.0     # as far as an oscillator is detuned: what stands a semitone off is another key of a chord
ALL_BUT = 0.01          # 20 dB under the rest: no partial of the sound worth asking
FLOOR_DB = -50.0        # peaks this far below the loudest are not heard beside it
CLEAR_DB = -31.0        # a peak above the highest side lobe of the window (Hann: -31.5 dB) is a tone of the sound
# How far a partial has to stand over the other keys of a chord together to be its key's own. A tone 20 dB under another
# and nearer to it than the window parts the two moves its peak by 0.14 cents and 0.9 dB at most, three of them in
# phase by 0.24 cents and 1.6 dB (worst distance and phase, at D4): an eighth of the 2 cents that are still a ten.
OVER_OTHERS_DB = 20.0
# A key is missing when its strongest partial keeps this much less than the key that keeps most, or than the chord as a
# whole (a chord an octave up keeps nothing of any key, and each is as missing as the next). What the others leave in
# the place of a missing key is 20 dB under it, 15 when three of them are in phase. A key that sounds keeps all but 1.6
# dB; the key that keeps most has 1.4 dB more at most, the whole 3 dB where two keys share a partial: 4.6 dB. Ten lies
# between the 4.6 and the 15.
MISSING_DB = 10.0


def peaks_of(signal: np.ndarray, sr: int, floor_db: float = FLOOR_DB, top_hz: float = 8000.0) -> tuple[np.ndarray, np.ndarray]:
    """Frequencies and powers of the peaks of a held sound (Hann window, a parabola through the log of three bins)."""
    x = np.asarray(signal, dtype=np.float64)
    n = len(x)
    size = 4 * (1 << int(np.ceil(np.log2(n))))
    mag = np.abs(np.fft.rfft(x * np.hanning(n), size))
    if not np.any(mag > 0):
        return np.zeros(0), np.zeros(0)
    level = np.log(mag + 1e-30)
    middle = level[1:-1]
    floor = level.max() + floor_db * np.log(10) / 20
    at = np.flatnonzero((middle > level[:-2]) & (middle >= level[2:]) & (middle > floor)) + 1
    at = at[(at * sr / size > 20.0) & (at * sr / size < top_hz)]
    a, b, c = level[at - 1], level[at], level[at + 1]
    bend = a - 2 * b + c
    shift = np.where(bend < 0, 0.5 * (a - c) / np.where(bend < 0, bend, 1.0), 0.0)
    return (at + shift) * sr / size, np.exp(2 * b)


def octaves_down(signal: np.ndarray, sr: int, key_hz: float) -> int:
    """How many octaves under the key the sound's own partials stand, read at the key it is at home on: the fewest
    with which the power on the partials is within a tenth of the most. (Allowed for every sound, two octaves down
    would hide much: the fourfold raster under a wrong note catches a fifth of it.)"""
    shares = [on_key(signal, sr, key_hz, down)["share"] for down in range(OCTAVES_DOWN + 1)]
    if not np.isfinite(shares).all():
        return 0
    return next(down for down, share in enumerate(shares) if share >= max(shares) - 0.1)


def on_key(signal: np.ndarray, sr: int, key_hz: float, down: int = 0) -> dict:
    """`share`: how much of the power of the peaks lies within 50 cents of a partial of the key (`down` octaves under
    it), `cents_off`: the middle (by power) of how far those lie from it. A silent sound has neither (nan).

    From the 17th partial on two of them stand closer than a semitone: there everything is on one, so only what lies
    below counts."""
    hz, power = peaks_of(signal, sr)
    base = key_hz / 2 ** down
    near = hz < base * 16.5
    hz, power = hz[near], power[near]
    if not len(hz) or power.sum() <= 0:
        return {"share": float("nan"), "cents_off": float("nan"), "peaks": 0}
    order = np.maximum(1, np.round(hz / base))
    off = 1200.0 * np.log2(hz / (order * base))
    on = np.abs(off) <= ON_PARTIAL_CENTS
    share = float(power[on].sum() / power.sum())
    if not on.any():
        return {"share": 0.0, "cents_off": float("nan"), "peaks": int(len(hz))}
    ranked = np.argsort(off[on])
    run = np.cumsum(power[on][ranked])
    middle = float(off[on][ranked][np.searchsorted(run, run[-1] / 2)])
    return {"share": share, "cents_off": middle, "peaks": int(len(hz))}


def has_key(signal: np.ndarray, sr: int, key_hz: float, down: int = 0) -> float:
    """How much of the power lies on the partials of the key beyond what would by chance: 1 for a tone on it, 0 for noise
    of any colour, below 0 for a tone beside it. The windows around the partials grow with the order while the distance
    between them does not: white noise lies on them with 48 % of its power up to the 16th, high noise with 80 %.

    0 also for a tone of which all partials are the third, sixth, ninth (fifth, seventh) of the key: they are on its
    partials, and it is a fifth too high."""
    hz, power = peaks_of(signal, sr)
    base = key_hz / 2 ** down
    near = hz < base * 16.5
    hz, power = hz[near], power[near]
    if not len(hz) or power.sum() <= 0:
        return float("nan")
    order = np.maximum(1, np.round(hz / base))
    on = np.abs(1200.0 * np.log2(hz / (order * base))) <= ON_PARTIAL_CENTS
    if any(power[on & (order % odd != 0)].sum() < ALL_BUT * power[on].sum() for odd in (3, 5, 7, 11, 13)):
        return 0.0
    wide = 2 ** (ON_PARTIAL_CENTS / 1200) - 2 ** (-ON_PARTIAL_CENTS / 1200)
    chance = float((power * order).sum() / power.sum()) * wide
    return (float(power[on].sum() / power.sum()) - chance) / (1.0 - chance)


def _power_around(peaks: tuple[np.ndarray, np.ndarray], at: float, reach: float) -> float:
    hz, power = peaks
    return float(power[np.abs(1200 * np.log2(np.maximum(hz, 1e-9) / at)) <= reach].sum())


def _middle_around(peaks: tuple[np.ndarray, np.ndarray], at: float, reach: float) -> tuple[float, float]:
    """The middle (by power) of the peaks within `reach` cents of `at`, in cents from it, and their power; none: nan, 0."""
    hz, power = peaks
    cents = 1200 * np.log2(np.maximum(hz, 1e-9) / at)
    near = np.abs(cents) <= reach
    total = float(power[near].sum())
    return (float((cents[near] * power[near]).sum() / total) if total > 0 else float("nan")), total


def _partials_of(peaks: tuple[np.ndarray, np.ndarray]) -> list[float]:
    """Where the partials of a sound stand (Hz). Two oscillators a few cents apart, or a vibrato, make several peaks of
    one partial: what lies within ON_PARTIAL_CENTS of the strongest is that partial, and stands at the middle of them."""
    hz, power = peaks
    out, free = [], np.ones(len(hz), dtype=bool)
    for i in np.argsort(power)[::-1]:
        if free[i]:
            one = free & (np.abs(1200 * np.log2(hz / hz[i])) <= ON_PARTIAL_CENTS)
            free &= ~one
            out.append(float(hz[i] * 2 ** (_middle_around((hz[one], power[one]), hz[i], ON_PARTIAL_CENTS)[0] / 1200)))
    return out


def on_keys(chord: np.ndarray, sr: int, keys_hz: list[float], home: np.ndarray, home_hz: float, alone: list[np.ndarray]) -> list[dict]:
    """Each key of a chord by itself: `cents`, how far (the middle by power) it stands from where the sound has its
    partials when it is played at `home_hz` (`home`), moved to the key, and `asked`, how many partials say so. Compared
    is the middle of each partial here and there: asked peak by peak, a partial of two was counted from both, at 0 and at
    the distance of the two, and the middle of that was anywhere between (28 cents, in a chord that was the sum of its keys).

    The partials are the sound's own and not the multiples of the key: a bell has none of those, and asked for them its
    keys were not there, or were a side tone of another key. `alone` holds each key played by itself, for as long as
    `home`: how loud its partials are and what the other keys put in the same place. Asked is only for partials that stand
    OVER_OTHERS_DB over the others within a semitone; a key that is missing leaves less than that there. Its strongest
    partial says whether it is there, not the sum of all: an octave up, the first partial of the wrong key makes up for
    the one that is gone. The chord may as a whole be louder or quieter than its keys, so a key is missing (nan) when
    that partial keeps MISSING_DB less of its power than the key that keeps most, or than all the power of the chord
    against that of its keys. A key with no such partial is not judged: asked 0, cents None. What sounds in the chord
    and belongs to no key of it is asked by `beside_keys`."""
    own_hz, own_power = peaks_of(home, sr)
    # What is weaker is a side lobe.
    clear = own_power > own_power.max(initial=0.0) * 10 ** (CLEAR_DB / 10)
    own = np.asarray(_partials_of((own_hz[clear], own_power[clear])))
    single = [peaks_of(one, sr) for one in alone]
    together = peaks_of(chord, sr)
    out, kept = [], []
    for k, key in enumerate(keys_hz):
        off, weight, asked, strongest, keeps = [], [], 0, 0.0, 0.0
        for at in own * key / home_hz:
            mine = _power_around(single[k], at, ON_PARTIAL_CENTS)
            theirs = sum(_power_around(one, at, BESIDE_CENTS) for j, one in enumerate(single) if j != k)
            if mine <= 0 or mine < theirs * 10 ** (OVER_OTHERS_DB / 10):
                continue
            cents, there = _middle_around(together, at, ON_PARTIAL_CENTS)
            asked += 1
            if there > 0:
                off.append(cents)
                weight.append(mine)
            if mine > strongest:
                strongest, keeps = mine, there / mine
        kept.append(keeps)
        if not asked or not off:
            out.append({"cents": float("nan") if asked else None, "asked": asked})
            continue
        ranked = np.argsort(off)
        run = np.cumsum(np.asarray(weight)[ranked])
        out.append({"cents": float(np.asarray(off)[ranked][np.searchsorted(run, run[-1] / 2)]), "asked": asked})
    whole = sum(float(one[1].sum()) for one in single)
    most = max([*kept, float(together[1].sum()) / whole if whole > 0 else 0.0])
    for one, keeps in zip(out, kept, strict=True):
        if one["asked"] and not keeps > most * 10 ** (-MISSING_DB / 10):
            one["cents"] = float("nan")
    return out


def beside_keys(chord: np.ndarray, sr: int, alone: list[np.ndarray]) -> float:
    """How much of the power of a chord its keys do not have, each played by itself (`alone`): a share. Counted is every
    peak that stands MISSING_DB over all that the keys together have within 50 cents of it, the keys taken as loud as the
    chord is as a whole. So a key that was not played, or one that went an octave down, is counted, and the noise of a
    breath is not: the keys have as much of it. Asked only for a peak of theirs near it, every tone passed in a sound with
    breath in it. (A key an octave over one of the chord has no partial of its own, and is not told from it.)"""
    hz, power = peaks_of(chord, sr)
    single = [peaks_of(one, sr) for one in alone]
    at, theirs = np.concatenate([one[0] for one in single]), np.concatenate([one[1] for one in single])
    if not len(hz) or not len(at):
        return float("nan")
    ranked = np.argsort(at)
    run = np.concatenate([[0.0], np.cumsum(theirs[ranked])])
    reach = 2 ** (ON_PARTIAL_CENTS / 1200)
    near = run[np.searchsorted(at[ranked], hz * reach, "right")] - run[np.searchsorted(at[ranked], hz / reach, "left")]
    return float(power[power > near * power.sum() / theirs.sum() * 10 ** (MISSING_DB / 10)].sum() / power.sum())


def middle_of_power(signal: np.ndarray, sr: int, key_hz: float, down: int = 0, partials: int = 4) -> float:
    """Where the sound stands around the key as a whole (cents): the mean, by power, of everything within a semitone of
    the key's first partials. Spread evenly about the key, by detuned oscillators, unison or vibrato, a sound stands at
    0; an oscillator beside it or a bend to one side moves the middle. `signal` is to hold two beats of what is in it."""
    x = np.asarray(signal, dtype=np.float64)
    size = 4 * (1 << int(np.ceil(np.log2(len(x)))))
    power = np.abs(np.fft.rfft(x * np.hanning(len(x)), size)) ** 2
    hz = np.arange(len(power)) * sr / size
    base, total, weighted = key_hz / 2 ** down, 0.0, 0.0
    for n in range(1, partials * 2 ** down + 1):
        # Up to the next semitone, less the width of a line; nearer where the next partial is.
        reach = min(BESIDE_CENTS, 600.0 * np.log2((n + 1) / n))
        at = np.flatnonzero((hz > n * base * 2 ** (-reach / 1200)) & (hz < n * base * 2 ** (reach / 1200)))
        total += power[at].sum()
        weighted += (power[at] * 1200.0 * np.log2(hz[at] / (n * base))).sum()
    return float(weighted / total) if total > 0 else float("nan")
