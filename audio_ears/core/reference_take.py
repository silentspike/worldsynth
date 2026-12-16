"""Takes of a held note, at rest and with a control moving: both have to hold the note, or nothing is judged by them.

Tests of a control that moves under a held note compare what lies beside the
tone with the same note at rest, and allow what lies there at rest and a
little more. A take at rest without its tone is all "beside the tone": the
limit moved up with it, and a suite that looked for the note at the wrong
pitch gave four tests a 10. So the takes are looked at first, here, for
every suite that has such a test.
"""
from __future__ import annotations

import numpy as np

# The quietest tone that counts, RMS in dBFS. The takes at rest of these
# suites lie between -20 and -50; the noise of a loopback near -97.
AUDIBLE_DB = -70.0
# A tone belongs to the note within half a semitone either way.
HALF_SEMITONE = 2.0 ** (0.5 / 12.0) - 1.0
# The share of the power within that of the strongest line. Noise has less
# than 0.02 there, a sine through a chorus or a saturation more than half.
TONE_SHARE = 0.1
# The most that may lie beside the tone at rest, in dB against the whole. The
# tests allow what lies there at rest and a little more: up to here that is
# still 57 dB under the tone, what a step of 3 dB in a gain leaves at the least
# (43 to 58 dB, by where in the period it falls). Takes over the loop lie
# between -72 and -82; noise or a second note lies above.
AT_REST_MOST_DB = -60.0
# How far the note itself may lie under its strongest harmonic.
NOTE_UNDER_DB = 40.0


def fault(signal: np.ndarray, sr: int, hz: float) -> str | None:
    """Why this take is no reference for a tone at `hz`, or None if it holds that tone."""
    x = np.asarray(signal, dtype=np.float64)
    if len(x) < sr // 10 or not np.all(np.isfinite(x)):
        return "is too short or broken"
    turn = 2.0 * np.pi * np.arange(len(x)) / len(x)
    window = 0.355768 - 0.487396 * np.cos(turn) + 0.144232 * np.cos(2 * turn) - 0.012604 * np.cos(3 * turn)
    power = 2.0 * np.abs(np.fft.rfft(x * window)) ** 2 / (len(x) * np.sum(window ** 2))
    freqs = np.fft.rfftfreq(len(x), 1.0 / sr)
    power[freqs <= 20.0] = 0.0
    whole = float(power.sum())
    level_db = 10.0 * np.log10(whole + 1e-30)
    if level_db < AUDIBLE_DB:
        return f"is silent ({level_db:.0f} dBFS)"
    strongest = float(freqs[int(np.argmax(power))])

    def about(centre: float) -> float:
        reach = max(centre * HALF_SEMITONE, 4.0 * sr / len(x))
        return float(power[np.abs(freqs - centre) <= reach].sum())

    line = about(strongest)
    if line < TONE_SHARE * whole:
        return f"holds no tone, only noise ({level_db:.0f} dBFS)"
    harmonic = round(strongest / hz)
    if harmonic < 1 or abs(strongest / (harmonic * hz) - 1.0) > HALF_SEMITONE or about(hz) < line * 10.0 ** (-NOTE_UNDER_DB / 10.0):
        return f"holds a tone at {strongest:.0f} Hz, not at {hz:.0f} Hz"
    return None


def blind(at_rest: list[tuple[np.ndarray, int]], moving: tuple[np.ndarray, int], hz: float, at_rest_db: float) -> str | None:
    """Why a take with a moving control cannot be held against those at rest, or None. Each is (signal, rate).

    `at_rest_db` is what lies beside the tone at rest by the suite's own
    measure, the highest of them: with noise or another note under the tone
    the tone is there, and the limit would still move up with the rest.

    The moving take is looked at too: in one that is silent nothing lies
    beside the tone, which reads as a control without a fault.
    """
    for which, (signal, sr) in [("at rest", take) for take in at_rest] + [("with the control moving", moving)]:
        why = fault(signal, sr, hz)
        if why:
            return f"the take {which} {why}"
    if not at_rest_db <= AT_REST_MOST_DB:
        return f"at rest {at_rest_db:.1f} dB already lie beside the tone, more than {AT_REST_MOST_DB:.0f} dB"
    return None


def not_judged(name: str, why: str) -> dict:
    """The result of a test that has no tone to judge by."""
    return {"name": name, "objective_score": 0, "passed": False, "gate": "quality",
            "detail": f"NOT JUDGED: {why}", "reference_fault": why}


def moved_score(beside_db: float, at_rest_db: float) -> int:
    """What lies beside the tone while a control moves: 70 dB under it, or no more than at rest."""
    if beside_db <= max(at_rest_db + 3.0, -70.0):
        return 10
    if beside_db <= max(at_rest_db + 10.0, -60.0):
        return 7
    return 3
